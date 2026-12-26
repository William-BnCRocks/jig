//! Reads what the scanner needs from a repo on disk.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const contract = @import("contract.zig");
const scan = @import("scan.zig");
const static_check = @import("../static_check.zig");

/// Largest `AGENTS.md`, contract, package manifest or allowance file read.
pub const MAX_TEXT_BYTES: usize = 1024 * 1024;
/// Most files, and most directories, below one root.
pub const MAX_ENTRIES: usize = 256 * 1024;
/// Most paths given to one `git check-ignore`.
pub const MAX_GIT_PATHS: usize = 128;

/// Reads a contract, which still has to be proved. Writes to `log` why it could
/// not be read.
pub fn readConfig(gpa: Allocator, io: Io, arena: Allocator, path: []const u8, log: *Io.Writer) !contract.Config {
    return readConfigIn(gpa, io, arena, .cwd(), path, log);
}

/// Like `readConfig`, with a path from `dir`.
pub fn readConfigIn(gpa: Allocator, io: Io, arena: Allocator, dir: Io.Dir, path: []const u8, log: *Io.Writer) !contract.Config {
    const source = dir.readFileAllocOptions(io, path, arena, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| {
        try log.print("placement: cannot read the contract {s}; name another one with --config\n", .{path});
        return err;
    };
    return parseZon(contract.Config, gpa, arena, source, path, log);
}

/// Writes to `log` where `source` is wrong.
pub fn parseZon(comptime T: type, gpa: Allocator, arena: Allocator, source: [:0]const u8, path: []const u8, log: *Io.Writer) !T {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            try log.print("{f}", .{diagnostics.fmt(path)});
            return error.InvalidZon;
        },
    };
}

/// The package name of the repo in `dir`.
pub fn packageName(io: Io, arena: Allocator, dir: Io.Dir) !?[]const u8 {
    const manifest = dir.readFileAllocOptions(io, scan.manifest_name, arena, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return static_check.packageName(manifest);
}

/// What the repo in `dir` may still have.
pub fn readAllowances(gpa: Allocator, io: Io, arena: Allocator, dir: Io.Dir, log: *Io.Writer) ![]const scan.Allowance {
    const source = dir.readFileAllocOptions(io, scan.allowance_file, arena, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    return (try parseZon(scan.AllowanceList, gpa, arena, source, scan.allowance_file, log)).allow;
}

/// Tool state and fetched packages.
pub fn isSkippedDir(name: []const u8) bool {
    if (name[0] == '.') return true;
    for ([_][]const u8{ "zig-out", "zig-pkg", "zig-cache", "node_modules" }) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    }
    return false;
}

/// Removes findings in files that git ignores, such as build output. Without
/// git, outside a repo, or when git takes longer than `timeout`, all of them stay.
pub fn dropIgnored(gpa: Allocator, io: Io, arena: Allocator, dir: Io.Dir, findings: []scan.Finding, timeout: Io.Timeout) ![]scan.Finding {
    var ignored: std.StringHashMapUnmanaged(void) = .empty;
    var argv: std.ArrayList([]const u8) = .empty;
    const command = [_][]const u8{ "git", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false", "check-ignore", "--" };
    try argv.appendSlice(arena, &command);
    for (findings, 0..) |finding, index| {
        // Findings of one file follow each other.
        const is_last = index + 1 == findings.len;
        if (is_last or !std.mem.eql(u8, finding.path, findings[index + 1].path)) {
            // Without the `./`, a path such as `:a` has a meaning of its own.
            try argv.append(arena, try std.mem.concat(arena, u8, &.{ "./", finding.path }));
        }
        if (!is_last and argv.items.len < command.len + MAX_GIT_PATHS) continue;
        const result = std.process.run(gpa, io, .{ .argv = argv.items, .cwd = .{ .dir = dir }, .timeout = timeout }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return findings,
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        var paths = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        while (paths.next()) |path| {
            const plain = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
            try ignored.put(arena, try arena.dupe(u8, plain), {});
        }
        argv.shrinkRetainingCapacity(command.len);
    }
    var kept: usize = 0;
    for (findings) |finding| {
        if (ignored.contains(finding.path)) continue;
        findings[kept] = finding;
        kept += 1;
    }
    return findings[0..kept];
}

pub const Checked = struct { files: usize, problems: []const scan.Problem };

/// Holds the repo in `dir` to a contract that has been proved. `dir` must be open
/// for iteration. Writes to `log` what could not be read.
pub fn check(gpa: Allocator, io: Io, arena: Allocator, config: *const contract.Config, dir: Io.Dir, timeout: Io.Timeout, log: *Io.Writer) !Checked {
    var scanner: scan.Scanner = .{
        .gpa = gpa,
        .arena = arena,
        .rules = config.rules,
        .repo = try packageName(io, arena, dir),
    };
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (try collectFiles(gpa, io, arena, config.rules, dir)) |file| {
        defer _ = scratch.reset(.retain_capacity);
        const text: [:0]const u8 = if (!scan.needsText(file)) "" else dir.readFileAllocOptions(io, file, scratch.allocator(), .limited(scan.MAX_SOURCE_BYTES + 1), .of(u8), 0) catch |err| switch (err) {
            error.StreamTooLong => {
                try scanner.skipped(file, 1, 1, "file is larger than MAX_SOURCE_BYTES");
                continue;
            },
            else => {
                try log.print("placement: cannot read {s}\n", .{file});
                return err;
            },
        };
        try scanner.file(file, text);
    }
    const findings = try dropIgnored(gpa, io, arena, dir, scanner.findings.items, timeout);
    return .{
        .files = scanner.files,
        .problems = try scan.judge(arena, config.rules, findings, try readAllowances(gpa, io, arena, dir, log)),
    };
}

/// All files that can matter, as paths from `root` in a fixed order. Links are
/// not followed. A copied package is reported once, by its manifest, so its other
/// files are left out.
fn collectFiles(gpa: Allocator, io: Io, arena: Allocator, rules: []const contract.Rule, root: Io.Dir) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    try pending.append(arena, "");
    var next: usize = 0;
    while (next < pending.items.len) : (next += 1) {
        const parent = pending.items[next];
        var dir = try root.openDir(io, if (parent.len == 0) "." else parent, .{ .iterate = true });
        defer dir.close(io);
        if (try copiedManifest(gpa, io, arena, rules, dir, parent)) |manifest| {
            try files.append(arena, manifest);
            continue;
        }
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            const kind = if (entry.kind != .unknown) entry.kind else (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind;
            const list = switch (kind) {
                .directory => if (isSkippedDir(entry.name)) continue else &pending,
                .file => &files,
                else => continue,
            };
            if (list.items.len == MAX_ENTRIES) return error.TooManyEntries;
            try list.append(arena, try joined(arena, parent, entry.name));
        }
    }
    std.mem.sort([]const u8, files.items, {}, lessThanPath);
    return files.items;
}

fn copiedManifest(gpa: Allocator, io: Io, arena: Allocator, rules: []const contract.Rule, dir: Io.Dir, parent: []const u8) !?[]const u8 {
    if (parent.len == 0) return null;
    const text = dir.readFileAllocOptions(io, scan.manifest_name, gpa, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| switch (err) {
        // The scan reads it again and reports any other trouble.
        error.FileNotFound, error.StreamTooLong, error.IsDir => return null,
        else => return err,
    };
    defer gpa.free(text);
    const path = try joined(arena, parent, scan.manifest_name);
    return if (scan.vendoredPackage(rules, path, text) != null) path else null;
}

fn joined(arena: Allocator, parent: []const u8, name: []const u8) ![]const u8 {
    return if (parent.len == 0) arena.dupe(u8, name) else std.mem.concat(arena, u8, &.{ parent, "/", name });
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
