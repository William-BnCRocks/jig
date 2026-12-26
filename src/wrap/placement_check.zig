//! Looks for misplaced code in the few files that matter right now: the ones
//! the compiler names and the ones git sees as changed.
//!
//! It is a reminder next to a build, not the check itself. `placement check`
//! reads the whole repo. This gives up on files that are large, and on the rest
//! of the files at the deadline.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const placement = @import("../placement/root.zig");
const contract = placement.contract;
const scan = placement.scan;

/// Most files scanned.
pub const MAX_FILES: usize = 64;
/// Larger files are left to `placement check`.
pub const MAX_FILE_BYTES: usize = 512 * 1024;
/// Largest list of changed files read from git.
const MAX_STATUS_BYTES: usize = 1024 * 1024;
/// Most parent directories searched.
const MAX_PARENTS: usize = 64;

pub const Request = struct {
    /// Absolute path of the working directory.
    cwd: []const u8,
    /// The contract, or null for the closest one in or above `cwd`.
    config: ?[]const u8 = null,
    /// Files that the compiler named, as it wrote them.
    mentioned: []const []const u8 = &.{},
    deadline: Io.Clock.Timestamp,
};

/// Returns a line for each rule and file that is broken, or for the reason why
/// a contract cannot be used. No contract, no lines.
pub fn run(gpa: Allocator, arena: Allocator, io: Io, request: Request) ![]const []const u8 {
    const project = findProject(io, request.cwd, request.config != null) orelse return &.{};
    const path = request.config orelse try std.fs.path.join(arena, &.{ project.root, scan.config_file });
    var log: Io.Writer.Allocating = .init(arena);
    const config = placement.repo.readConfig(gpa, io, arena, path, &log.writer) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return oneLine(arena, "placement: {s} cannot be used: {s}", .{ path, firstLine(log.written(), @errorName(err)) }),
    };
    if (!try placement.prove.proveConfig(gpa, &config, &log.writer)) {
        return oneLine(arena, "placement: {s} is not proved, so it is not used: {s}", .{ path, firstLine(log.written(), "run `placement prove`") });
    }

    var root = try Io.Dir.cwd().openDir(io, project.root, .{});
    defer root.close(io);
    var files: std.array_hash_map.String(void) = .empty;
    for (request.mentioned) |file| {
        const relative = try insideRoot(arena, io, root, project.root, request.cwd, file) orelse continue;
        if (files.count() < MAX_FILES) try files.put(arena, relative, {});
    }
    // A slow git must leave time for the files that are known without it.
    const left = request.deadline.durationFromNow(io);
    const git_time: Io.Clock.Duration = .{ .raw = .fromNanoseconds(@divTrunc(left.raw.nanoseconds, 2)), .clock = left.clock };
    if (left.raw.nanoseconds > 0) try addChanged(gpa, arena, io, project, .{ .duration = git_time }, &files);
    if (files.count() == 0) return &.{};

    var scanner: scan.Scanner = .{
        .gpa = gpa,
        .arena = arena,
        .rules = config.rules,
        .repo = try placement.repo.packageName(io, arena, root),
    };
    for (files.keys()) |file| {
        if (request.deadline.untilNow(io).raw.nanoseconds >= 0) break;
        const text: [:0]const u8 = if (!scan.needsText(file)) "" else root.readFileAllocOptions(io, file, arena, .limited(MAX_FILE_BYTES), .of(u8), 0) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            // Deleted since, too large, or not readable.
            else => continue,
        };
        try scanner.file(file, text);
    }
    if (scanner.findings.items.len == 0) return &.{};

    const allowances = placement.repo.readAllowances(gpa, io, arena, root, &log.writer) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return oneLine(arena, "placement: {s} cannot be used: {s}", .{ scan.allowance_file, firstLine(log.written(), @errorName(err)) }),
    };
    const findings = try placement.repo.dropIgnored(gpa, io, arena, root, scanner.findings.items, .{ .deadline = request.deadline });
    var lines: std.ArrayList([]const u8) = .empty;
    for (try scan.judge(arena, config.rules, findings, allowances)) |problem| {
        // Allowances of files that were not scanned look unused here. A file that
        // does not parse is what the compiler just said.
        if (problem.kind != .violation) continue;
        const rule = contract.findRule(&config, problem.rule) orelse continue;
        const first = problem.findings[0];
        var line: Io.Writer.Allocating = .init(arena);
        const shown = try shownPath(arena, request.cwd, project.root, first.path);
        try line.writer.print("{s}:{d}:{d}: {s} does not belong here; use ", .{ shown, first.line, first.column, first.subject });
        try placement.render.writeUse(&line.writer, &config, rule, .full);
        if (problem.allowed > 0) try line.writer.print(" ({d} found, {d} allowed)", .{ problem.found, problem.allowed });
        try line.writer.print(" [{s}]", .{rule.id});
        try lines.append(arena, line.written());
    }
    return lines.items;
}

const Project = struct {
    /// Where the paths of the contract start.
    root: []const u8,
    /// The top of the git repo that holds `root`, if there is one.
    git_root: ?[]const u8,
};

/// Returns null when there is no contract. With `is_given`, there is one
/// elsewhere, and the project is the git repo or the closest package.
fn findProject(io: Io, cwd: []const u8, is_given: bool) ?Project {
    var root: ?[]const u8 = null;
    var package: ?[]const u8 = null;
    var git_root: ?[]const u8 = null;
    var dir = cwd;
    for (0..MAX_PARENTS) |_| {
        if (root == null and !is_given and has(io, dir, scan.config_file)) root = dir;
        if (package == null and has(io, dir, "build.zig")) package = dir;
        if (has(io, dir, ".git")) {
            git_root = dir;
            break;
        }
        dir = std.fs.path.dirname(dir) orelse break;
    }
    if (is_given) root = git_root orelse package orelse cwd;
    return .{ .root = root orelse return null, .git_root = git_root };
}

fn has(io: Io, dir: []const u8, name: []const u8) bool {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&buffer, "{s}{c}{s}", .{ dir, std.fs.path.sep, name }) catch return false;
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Turns a path of the compiler, which can be relative to the working directory
/// or to the build root, into one that is relative to `root_path`.
fn insideRoot(arena: Allocator, io: Io, root: Io.Dir, root_path: []const u8, cwd: []const u8, file: []const u8) !?[]const u8 {
    const relative = relativeTo(root_path, try std.fs.path.resolve(arena, &.{ cwd, file })) orelse return null;
    const found = if (exists(io, root, relative)) relative else if (exists(io, root, file)) file else return null;
    const slashed = try arena.dupe(u8, found);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    var parts = std.mem.tokenizeScalar(u8, std.fs.path.dirnamePosix(slashed) orelse "", '/');
    while (parts.next()) |part| if (placement.repo.isSkippedDir(part)) return null;
    return slashed;
}

fn exists(io: Io, dir: Io.Dir, path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) return false;
    dir.access(io, path, .{}) catch return false;
    return true;
}

/// Returns null unless `path` is below `root`.
fn relativeTo(root: []const u8, path: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, path, std.mem.trimEnd(u8, root, "/\\")) orelse return null;
    if (rest.len < 2 or !std.fs.path.isSep(rest[0])) return null;
    return rest[1..];
}

/// Adds what is changed or new in git. Without git, there is nothing to add.
fn addChanged(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    project: Project,
    timeout: Io.Timeout,
    files: *std.array_hash_map.String(void),
) !void {
    const git_root = project.git_root orelse return;
    const result = std.process.run(gpa, io, .{
        .argv = &.{
            "git",                   "--no-optional-locks", "-c", "core.fsmonitor=false", "status", "--porcelain", "-z",
            "--untracked-files=all", "--no-renames",        "--", ".",
        },
        .cwd = .{ .path = project.root },
        .stdout_limit = .limited(MAX_STATUS_BYTES),
        .stderr_limit = .limited(MAX_STATUS_BYTES),
        .timeout = timeout,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return,
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) return;
    // Paths start at the top of the repo, whatever the working directory is.
    const prefix = if (relativeTo(git_root, project.root)) |sub_path| try arena.print("{s}/", .{sub_path}) else "";
    std.mem.replaceScalar(u8, @constCast(prefix), '\\', '/');
    var entries = std.mem.tokenizeScalar(u8, result.stdout, 0);
    while (entries.next()) |entry| {
        // Two letters for the state, and a space.
        if (entry.len < 4 or entry[0] == 'D' or entry[1] == 'D') continue;
        const path = std.mem.cutPrefix(u8, entry[3..], prefix) orelse continue;
        if (files.count() >= MAX_FILES) return;
        try files.put(arena, try arena.dupe(u8, path), {});
    }
}

/// The path as it is from the working directory, when it is below that.
fn shownPath(arena: Allocator, cwd: []const u8, root: []const u8, file: []const u8) ![]const u8 {
    const full = try std.fs.path.resolve(arena, &.{ root, file });
    return relativeTo(cwd, full) orelse full;
}

fn oneLine(arena: Allocator, comptime format: []const u8, args: anytype) ![]const []const u8 {
    return arena.dupe([]const u8, &.{try arena.print(format, args)});
}

fn firstLine(text: []const u8, otherwise: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return if (end == 0) otherwise else text[0..end];
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var fixture: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator) };
        errdefer fixture.deinit();
        try fixture.git(&.{ "init", "-q" });
        try fixture.write(scan.config_file, @embedFile("../placement/fixture.zon"));
        try fixture.write("src/old.zig", client_file);
        try fixture.write("src/clean.zig", "const a = 1;\n");
        try fixture.commit();
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirnamePosix(path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn git(self: *Fixture, args: []const []const u8) !void {
        const identity = [_][]const u8{ "git", "-c", "user.name=t", "-c", "user.email=t@localhost", "-c", "commit.gpgsign=false" };
        const argv = try std.mem.concat(testing.allocator, []const u8, &.{ &identity, args });
        defer testing.allocator.free(argv);
        const result = std.process.run(testing.allocator, testing.io, .{ .argv = argv, .cwd = .{ .dir = self.tmp.dir } }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expect(result.term.success());
    }

    fn commit(self: *Fixture) !void {
        try self.git(&.{ "add", "-A" });
        try self.git(&.{ "commit", "-q", "-m", "x" });
    }

    fn expect(self: *Fixture, sub_dir: []const u8, config: ?[]const u8, mentioned: []const []const u8, expected: []const []const u8) !void {
        const arena = self.arena.allocator();
        const lines = try run(testing.allocator, arena, testing.io, .{
            .cwd = try self.tmp.dir.realPathFileAlloc(testing.io, sub_dir, arena),
            .config = config,
            .mentioned = mentioned,
            .deadline = .fromNow(testing.io, .{ .raw = .fromSeconds(30), .clock = .awake }),
        });
        errdefer for (lines) |line| std.debug.print("got: {s}\n", .{line});
        try testing.expectEqual(expected.len, lines.len);
        for (expected, lines) |want, have| {
            errdefer std.debug.print("want: {s}\n", .{want});
            // Paths come out the way the compiler writes them on this platform.
            const plain = try arena.dupe(u8, have);
            std.mem.replaceScalar(u8, plain, std.fs.path.sep, '/');
            try testing.expect(std.mem.find(u8, plain, want) != null);
        }
    }
};

const client_file = "const c = @import(\"std\").http.Client;\n";
const said = ":1:11: std.http.Client does not belong here; use `acme_net.client.request`, `acme_vault.signedRequest` (with a stored key) [http.client]";

test "only files that changed or that the compiler names are checked" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.expect(".", null, &.{}, &.{});
    try fixture.expect(".", null, &.{"src/clean.zig"}, &.{});
    try fixture.expect(".", null, &.{"src/old.zig"}, &.{"src/old.zig" ++ said});
    // Below the root, as zig writes it and as the build runner does.
    try fixture.expect("src", null, &.{"old.zig"}, &.{"old.zig" ++ said});
    try fixture.expect("src", null, &.{"src/old.zig"}, &.{"old.zig" ++ said});
    try fixture.expect(".", null, &.{ "/opt/zig/lib/std/http/Client.zig", "none.zig", "../x.zig" }, &.{});

    try fixture.write("src/new file.zig", client_file);
    try fixture.write("web/app.js", "1");
    try fixture.expect(".", null, &.{}, &.{ "src/new file.zig" ++ said, "web/app.js:1:1: .js does not belong here; use `acme_ui.html` [lang.script]" });
    try fixture.git(&.{ "add", "-A" });
    try fixture.write("src/clean.zig", client_file);
    try fixture.git(&.{ "rm", "-q", "--cached", "web/app.js" });
    try fixture.tmp.dir.deleteFile(testing.io, "web/app.js");
    try fixture.expect(".", null, &.{}, &.{ "src/clean.zig" ++ said, "src/new file.zig" ++ said });
}

test "allowed and ignored code gets no line" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.write(scan.allowance_file,
        \\.{ .allow = .{
        \\    .{ .rule = "http.client", .path = "src/old.zig", .count = 1, .reason = "waits for a release" },
        \\    .{ .rule = "http.client", .path = "src/other.zig", .count = 9, .reason = "not looked at" },
        \\} }
    );
    try fixture.write(".gitignore", "/gen/\n");
    try fixture.write("gen/a.zig", client_file);
    try fixture.write("zig-pkg/a.zig", client_file);
    try fixture.commit();
    try fixture.expect(".", null, &.{ "src/old.zig", "gen/a.zig", "zig-pkg/a.zig" }, &.{});
    try fixture.write("src/old.zig", client_file ++ "const d = c;\n");
    try fixture.expect(".", null, &.{}, &.{"(2 found, 1 allowed) [http.client]"});
    try fixture.write(scan.allowance_file, ".{");
    try fixture.expect(".", null, &.{}, &.{"placement: placement.allow.zon cannot be used: placement.allow.zon:1:"});
}

test "a contract can be elsewhere, below the top of the repo, or missing" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.write("app/placement.zon", @embedFile("../placement/fixture.zon"));
    try fixture.commit();
    try fixture.write("app/src/a.zig", client_file);
    try fixture.write("src/clean.zig", client_file);
    try fixture.expect("app/src", null, &.{}, &.{"a.zig" ++ said});
    try fixture.tmp.dir.deleteFile(testing.io, "app/placement.zon");
    try fixture.write("shared.zon", @embedFile("../placement/fixture.zon"));
    try fixture.tmp.dir.deleteFile(testing.io, scan.config_file);
    try fixture.expect("app", null, &.{}, &.{});
    const shared = try fixture.tmp.dir.realPathFileAlloc(testing.io, "shared.zon", fixture.arena.allocator());
    try fixture.expect("app", shared, &.{}, &.{ "src/a.zig" ++ said, "src/clean.zig" ++ said });
}

test "a contract that cannot be trusted says so in one line" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.write(scan.config_file, ".{ .rules = .{} }");
    try fixture.expect(".", null, &.{"src/old.zig"}, &.{"placement.zon is not proved, so it is not used: config: has no rules"});
    try fixture.write(scan.config_file, ".{ .rulez = 1 }");
    try fixture.expect(".", null, &.{"src/old.zig"}, &.{"placement.zon cannot be used: "});
}
