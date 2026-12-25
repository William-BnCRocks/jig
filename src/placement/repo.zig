//! Reads what the scanner needs from a repo on disk.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const contract = @import("contract.zig");
const scan = @import("scan.zig");
const static_check = @import("../static_check.zig");

/// Largest `AGENTS.md`, contract, package manifest or allowance file read.
pub const MAX_TEXT_BYTES: usize = 1024 * 1024;
/// Most paths given to one `git check-ignore`.
pub const MAX_GIT_PATHS: usize = 128;

/// Reads a contract, which still has to be proved. Writes to `log` why it could
/// not be read.
pub fn readConfig(gpa: Allocator, io: Io, arena: Allocator, path: []const u8, log: *Io.Writer) !contract.Config {
    const source = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| {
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
