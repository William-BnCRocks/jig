//! `zbox` command line.
//!
//! Exit codes: 0 success, 1 findings or a failed build, 2 usage or policy
//! error, 125 sandbox unavailable. `zbox build` otherwise returns the exit
//! code of the contained build.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const policy_mod = @import("policy.zig");
const dep_audit = @import("dep_audit.zig");
const runner = @import("runner.zig");

pub const EXIT_OK: u8 = 0;
pub const EXIT_FINDINGS: u8 = 1;
pub const EXIT_USAGE: u8 = 2;

pub const MAX_ARGS: usize = runner.MAX_ZIG_ARGS + 16;
pub const MAX_DEP_DIRS: usize = 256;

const usage =
    \\Usage:
    \\  zbox build [--policy deps.policy.zon] [--cache-dir <dir>] -- <zig build args...>
    \\  zbox audit-deps [--policy deps.policy.zon] <dep-dir...>
    \\  zbox check-policy <deps.policy.zon>
    \\
    \\Exit codes: 0 ok, 1 findings or failed build, 2 usage or policy error,
    \\125 sandbox unavailable (the build is never run without one).
    \\
;

pub const Context = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    /// Findings and requested output.
    out: *Io.Writer,
    /// Errors and progress.
    err: *Io.Writer,
    /// Absolute path that relative arguments resolve against.
    working_dir: []const u8,
    path_env: []const u8,
    home_dir: ?[]const u8,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var err = Io.File.stderr().writerStreaming(init.io, &err_buffer);
    const code = try run(.{
        .gpa = init.gpa,
        .arena = arena,
        .io = init.io,
        .out = &out.interface,
        .err = &err.interface,
        .working_dir = try std.process.currentPathAlloc(init.io, arena),
        .path_env = init.environ_map.get("PATH") orelse "",
        .home_dir = init.environ_map.get("HOME"),
    }, args[@min(1, args.len)..]);
    try out.interface.flush();
    try err.interface.flush();
    return code;
}

pub fn run(context: Context, args: []const []const u8) !u8 {
    if (args.len == 0) return usageError(context, "missing command");
    if (args.len > MAX_ARGS) return usageError(context, "too many arguments");
    const command = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, command, "build")) return runBuild(context, rest);
    if (std.mem.eql(u8, command, "audit-deps")) return runAudit(context, rest);
    if (std.mem.eql(u8, command, "check-policy")) return runCheckPolicy(context, rest);
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try context.out.writeAll(usage);
        return EXIT_OK;
    }
    return usageError(context, "unknown command");
}

fn usageError(context: Context, message: []const u8) !u8 {
    try context.err.print("zbox: {s}\n{s}", .{ message, usage });
    return EXIT_USAGE;
}

fn runBuild(context: Context, args: []const []const u8) !u8 {
    var policy_path: ?[]const u8 = null;
    var cache_dir: ?[]const u8 = null;
    var zig_args: []const []const u8 = &.{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) {
            zig_args = args[index + 1 ..];
            break;
        }
        const target = if (std.mem.eql(u8, arg, "--policy"))
            &policy_path
        else if (std.mem.eql(u8, arg, "--cache-dir"))
            &cache_dir
        else
            return usageError(context, "unexpected argument before '--'");
        index += 1;
        if (index == args.len or args[index].len == 0) return usageError(context, "option needs a value");
        target.* = args[index];
    }
    const loaded = (try loadBuildPolicy(context, policy_path)) orelse return EXIT_USAGE;
    return runner.run(context.gpa, context.io, context.err, .{
        .working_dir = context.working_dir,
        .path_env = context.path_env,
        .home_dir = context.home_dir,
        .cache_dir = cache_dir,
        .policy_path = loaded.path,
        .policy = loaded.policy,
        .zig_args = zig_args,
    });
}

fn runAudit(context: Context, args: []const []const u8) !u8 {
    var policy_path: ?[]const u8 = null;
    var dirs = args;
    if (dirs.len > 0 and std.mem.eql(u8, dirs[0], "--policy")) {
        if (dirs.len < 2 or dirs[1].len == 0) return usageError(context, "option needs a value");
        policy_path = dirs[1];
        dirs = dirs[2..];
    }
    if (dirs.len == 0) return usageError(context, "missing dependency directory");
    if (dirs.len > MAX_DEP_DIRS) return usageError(context, "too many dependency directories");
    for (dirs) |dir| if (std.mem.startsWith(u8, dir, "-")) return usageError(context, "unexpected option");
    const loaded = (try loadPolicy(context, policy_path)) orelse return EXIT_USAGE;

    var report: dep_audit.Report = .{ .arena = context.arena };
    for (dirs) |dir_path| try auditDir(context, &report, loaded.policy, dir_path);
    try report.write(context.out);
    try context.err.print("zbox: audited {d} files in {d} packages, {d} findings\n", .{
        report.files_audited, dirs.len, report.findings.items.len,
    });
    return if (report.isClean()) EXIT_OK else EXIT_FINDINGS;
}

fn auditDir(context: Context, report: *dep_audit.Report, policy: policy_mod.Policy, dir_path: []const u8) !void {
    const absolute = try std.fs.path.resolve(context.arena, &.{ context.working_dir, dir_path });
    var dir = Io.Dir.openDirAbsolute(context.io, absolute, .{ .iterate = true }) catch |err| {
        return report.add(dir_path, 1, 1, .io_error, "cannot open directory: {t}", .{err});
    };
    defer dir.close(context.io);

    const identity: ?policy_mod.PackageIdentity = identity: {
        if (policy_mod.identifyPackage(context.gpa, context.arena, context.io, dir)) |identity| {
            break :identity identity;
        } else |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                try context.err.print("zbox: {s}: no package hash ({t}), grants do not apply\n", .{ dir_path, err });
                break :identity null;
            },
        }
    };
    if (identity) |id| try context.err.print("zbox: {s}: {s}\n", .{ dir_path, id.hash });
    try dep_audit.auditPackage(report, context.gpa, context.io, dir, dir_path, policy, identity);

    const covered = if (identity) |id| id.covers("build.zig") else false;
    const grants = if (covered) policy.grantsFor(identity.?.hash) else policy.baseGrants();
    try runner.build_graph_audit.scanPackage(report, context.gpa, context.io, dir, dir_path, grants);
}

fn runCheckPolicy(context: Context, args: []const []const u8) !u8 {
    if (args.len != 1 or args[0].len == 0) return usageError(context, "check-policy takes one file");
    const loaded = (try loadPolicy(context, args[0])) orelse return EXIT_USAGE;
    try context.out.print("{s}: ok, {d} default std namespaces, {d} package grants\n", .{
        args[0], loaded.policy.defaults.std.len, loaded.policy.packages.len,
    });
    return EXIT_OK;
}

const LoadedPolicy = struct {
    policy: policy_mod.Policy,
    path: ?[]const u8,
};

/// Like `loadPolicy`, but looks for the default policy next to the build script
/// that will run, wherever in the project the command was invoked. Policies
/// above that directory belong to something else and are not picked up.
fn loadBuildPolicy(context: Context, requested: ?[]const u8) !?LoadedPolicy {
    if (requested != null) return loadPolicy(context, requested);
    const none: LoadedPolicy = .{ .policy = .default_deny, .path = null };
    // Without a project the runner refuses to build and says why.
    const working_dir = Io.Dir.realPathFileAbsoluteAlloc(context.io, context.working_dir, context.arena) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return none,
    };
    var root_context = context;
    root_context.working_dir = runner.findProjectRoot(context.io, working_dir) catch return none;
    return loadPolicy(root_context, null);
}

/// Returns null after printing an error. A missing file is only acceptable
/// when it was not named explicitly; the default policy then grants nothing.
fn loadPolicy(context: Context, requested: ?[]const u8) !?LoadedPolicy {
    const name = requested orelse policy_mod.DEFAULT_POLICY_BASENAME;
    const absolute = try std.fs.path.resolve(context.arena, &.{ context.working_dir, name });
    const limit: Io.Limit = .limited(policy_mod.MAX_POLICY_BYTES);
    const source = Io.Dir.cwd().readFileAllocOptions(context.io, absolute, context.arena, limit, .of(u8), 0) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.FileNotFound and requested == null) return .{ .policy = .default_deny, .path = null };
        try context.err.print("zbox: cannot read policy {s}: {t}\n", .{ name, err });
        return null;
    };
    var message: []const u8 = "";
    const policy = policy_mod.parse(context.gpa, context.arena, name, source, &message) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidPolicy => {
            try context.err.print("{s}\n", .{message});
            return null;
        },
    };
    return .{ .policy = policy, .path = absolute };
}

const testing = std.testing;

const TestCli = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,
    /// Invocation directory, relative to `tmp`.
    working_dir: []const u8,

    fn init(cli: *TestCli) void {
        cli.tmp = testing.tmpDir(.{});
        cli.arena = .init(testing.allocator);
        cli.out = .init(testing.allocator);
        cli.err = .init(testing.allocator);
        cli.working_dir = ".";
    }

    fn deinit(cli: *TestCli) void {
        cli.err.deinit();
        cli.out.deinit();
        cli.arena.deinit();
        cli.tmp.cleanup();
    }

    fn write(cli: *TestCli, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| try cli.tmp.dir.createDirPath(testing.io, parent);
        try cli.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }

    fn expectExit(cli: *TestCli, expected: u8, args: []const []const u8) !void {
        cli.out.clearRetainingCapacity();
        cli.err.clearRetainingCapacity();
        const code = try run(.{
            .gpa = testing.allocator,
            .arena = cli.arena.allocator(),
            .io = testing.io,
            .out = &cli.out.writer,
            .err = &cli.err.writer,
            .working_dir = try cli.tmp.dir.realPathFileAlloc(testing.io, cli.working_dir, cli.arena.allocator()),
            .path_env = "",
            .home_dir = null,
        }, args);
        if (code == expected) return;
        std.debug.print("exit {d}, expected {d}\n{s}{s}", .{ code, expected, cli.out.written(), cli.err.written() });
        return error.TestUnexpectedResult;
    }
};

test "usage errors" {
    var cli: TestCli = undefined;
    cli.init();
    defer cli.deinit();
    try cli.expectExit(EXIT_USAGE, &.{});
    try cli.expectExit(EXIT_USAGE, &.{"nope"});
    try cli.expectExit(EXIT_USAGE, &.{ "build", "test" });
    try cli.expectExit(EXIT_USAGE, &.{ "build", "--policy" });
    try cli.expectExit(EXIT_USAGE, &.{ "build", "--policy", "absent.zon", "--" });
    try cli.expectExit(EXIT_USAGE, &.{"audit-deps"});
    try cli.expectExit(EXIT_USAGE, &.{"check-policy"});
    try cli.expectExit(EXIT_OK, &.{"--help"});
}

test "build without bwrap exits 125" {
    var cli: TestCli = undefined;
    cli.init();
    defer cli.deinit();
    try cli.write("build.zig", "");
    try cli.expectExit(125, &.{ "build", "--", "-l" });
    try cli.expectExit(125, &.{"build"});
}

test "build finds the project policy from subdirectories" {
    var cli: TestCli = undefined;
    cli.init();
    defer cli.deinit();
    try cli.write("p/build.zig", "");
    try cli.write("p/src/deep/a.zig", "");
    try cli.write("p/nested/build.zig", "");
    // A broken policy proves which file was read.
    try cli.write("p/deps.policy.zon", "broken");
    for ([_][]const u8{ "p", "p/src", "p/src/deep" }) |working_dir| {
        cli.working_dir = working_dir;
        try cli.expectExit(EXIT_USAGE, &.{"build"});
        try testing.expect(std.mem.find(u8, cli.err.written(), "deps.policy.zon:1:") != null);
    }
    // A nested project does not inherit grants from the one around it.
    cli.working_dir = "p/nested";
    try cli.expectExit(125, &.{"build"});

    cli.working_dir = "p/src/deep";
    try cli.write("p/deps.policy.zon", ".{ .version = 1 }");
    try cli.expectExit(125, &.{"build"});
    // An explicit path still resolves against the invocation directory.
    try cli.expectExit(EXIT_USAGE, &.{ "build", "--policy", "deps.policy.zon" });
    try cli.expectExit(125, &.{ "build", "--policy", "../../deps.policy.zon" });
}

test "check-policy" {
    var cli: TestCli = undefined;
    cli.init();
    defer cli.deinit();
    try cli.write("good.zon", ".{ .version = 1 }");
    try cli.write("bad.zon", ".{ .version = 1, .packages = .{ .{ .hash = \"dep-*\" } } }");
    try cli.expectExit(EXIT_OK, &.{ "check-policy", "good.zon" });
    try cli.expectExit(EXIT_USAGE, &.{ "check-policy", "bad.zon" });
    try cli.expectExit(EXIT_USAGE, &.{ "check-policy", "absent.zon" });
}

test "audit-deps reports sources and build scripts" {
    var cli: TestCli = undefined;
    cli.init();
    defer cli.deinit();
    try cli.write("clean/src/root.zig", "const std = @import(\"std\");\npub const eql = std.mem.eql;\n");
    try cli.write("clean/build.zig", "const std = @import(\"std\");\npub fn build(b: *std.Build) void { _ = b; }\n");
    try cli.expectExit(EXIT_OK, &.{ "audit-deps", "clean" });
    try testing.expectEqualStrings("", cli.out.written());

    try cli.write("bad/src/root.zig", "const std = @import(\"std\");\nconst S = std;\nconst o = S.posix.open;\n");
    try cli.write("bad/build.zig", "pub fn build(b: anytype) void { b.linkLibC(); }\n");
    try cli.expectExit(EXIT_FINDINGS, &.{ "audit-deps", "clean", "bad" });
    try testing.expectEqualStrings(
        \\bad/src/root.zig:2:1: [std_alias] 'S' aliases std
        \\bad/src/root.zig:3:13: [std_namespace] std.posix is not allowlisted
        \\bad/build.zig:1:35: [build_native] 'linkLibC' needs a native grant
        \\
    , cli.out.written());
    try cli.expectExit(EXIT_FINDINGS, &.{ "audit-deps", "absent" });
    try cli.write("deps.policy.zon", "broken");
    try cli.expectExit(EXIT_USAGE, &.{ "audit-deps", "clean" });
}
