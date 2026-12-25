//! Contained `zig build` runner.
//!
//! Builds run inside `bwrap` with no network, a cleared environment, and only
//! the project and a private cache writable. There is no unsandboxed path:
//! if the sandbox cannot be proven to have started the build, `run` returns
//! `EXIT_SANDBOX_FAILURE`.
//!
//! The caches used inside the sandbox are never the user's regular ones.
//! Both hold build runner executables that a later uncontained `zig build`
//! would execute.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const linux = std.os.linux;
const policy_mod = @import("policy.zig");
const dep_audit = @import("dep_audit.zig");
const Report = dep_audit.Report;
const Policy = policy_mod.Policy;

/// Returned whenever the sandbox is missing or fails before the build starts.
pub const EXIT_SANDBOX_FAILURE: u8 = 125;

pub const MAX_ZIG_ARGS: usize = 1024;
pub const MAX_ARGV: usize = 4096;
pub const MAX_INPUTS: usize = 512;
pub const MAX_PACKAGES_SCANNED: usize = 512;
pub const MAX_PATH_ENTRIES: usize = 256;
pub const MAX_PARENT_WALK: usize = 128;
pub const MAX_STATUS_BYTES: usize = 16 * 1024;

const SANDBOX_HOME = "/tmp/zbox-home";
const SANDBOX_PATH = "/usr/bin:/bin";
const LOCAL_CACHE_BASENAME = ".zig-cache";
const PACKAGE_DIR_BASENAME = "zig-pkg";

/// Host paths visible read-only when present.
const system_paths = [_][]const u8{
    "/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc/ld.so.cache", "/etc/alternatives",
};

/// Project files a build must not alter, because tools outside the sandbox
/// act on them later.
const protected_basenames = [_][]const u8{
    "build.zig", "build.zig.zon", policy_mod.DEFAULT_POLICY_BASENAME, ".git", PACKAGE_DIR_BASENAME, LOCAL_CACHE_BASENAME,
};

/// Everything needed to describe one sandbox. All paths are absolute and free
/// of symbolic links.
pub const Sandbox = struct {
    bwrap_path: []const u8,
    zig_path: []const u8,
    toolchain_dir: []const u8,
    project_root: []const u8,
    working_dir: []const u8,
    cache_dir: []const u8,
    /// Dependencies outside the project, bound before it.
    dependency_dirs: []const []const u8 = &.{},
    /// Existing paths inside the project, bound over it.
    protected_paths: []const []const u8 = &.{},
    status_fd: i32,
    zig_args: []const []const u8,
};

/// Builds the complete `bwrap` command line. Later mounts shadow earlier
/// ones, so the order below is significant.
pub fn buildArgv(arena: Allocator, sandbox: Sandbox) error{ OutOfMemory, TooManyArguments }![]const []const u8 {
    if (sandbox.zig_args.len > MAX_ZIG_ARGS) return error.TooManyArguments;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        sandbox.bwrap_path,
        "--unshare-user",
        "--unshare-net",
        "--unshare-pid",
        "--unshare-ipc",
        "--unshare-uts",
        "--die-with-parent",
        "--new-session",
        "--cap-drop",
        "ALL",
        "--json-status-fd",
        try std.fmt.allocPrint(arena, "{d}", .{sandbox.status_fd}),
        "--clearenv",
        "--setenv",
        "PATH",
        SANDBOX_PATH,
        "--setenv",
        "HOME",
        SANDBOX_HOME,
        "--setenv",
        "ZIG_GLOBAL_CACHE_DIR",
        try path.join(arena, &.{ sandbox.cache_dir, "global" }),
    });
    for (system_paths) |system_path| try argv.appendSlice(arena, &.{ "--ro-bind-try", system_path, system_path });
    try argv.appendSlice(arena, &.{ "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--dir", SANDBOX_HOME });
    for (sandbox.dependency_dirs) |dir| try argv.appendSlice(arena, &.{ "--ro-bind", dir, dir });
    try argv.appendSlice(arena, &.{ "--bind", sandbox.project_root, sandbox.project_root });
    for (sandbox.protected_paths) |input| try argv.appendSlice(arena, &.{ "--ro-bind", input, input });
    try argv.appendSlice(arena, &.{
        "--ro-bind", sandbox.toolchain_dir, sandbox.toolchain_dir,
        "--bind",    sandbox.cache_dir,     sandbox.cache_dir,
        "--chdir",   sandbox.working_dir,   "--",
    });
    try argv.appendSlice(arena, &.{
        sandbox.zig_path, "build", "--cache-dir", try path.join(arena, &.{ sandbox.cache_dir, "local" }),
    });
    try argv.appendSlice(arena, sandbox.zig_args);
    if (argv.items.len > MAX_ARGV) return error.TooManyArguments;
    return argv.items;
}

pub const Options = struct {
    /// Absolute directory the user invoked the tool from.
    working_dir: []const u8,
    /// Host `PATH`, used only to locate `bwrap` and `zig`.
    path_env: []const u8,
    /// Host home directory, never exposed as a whole.
    home_dir: ?[]const u8 = null,
    cache_dir: ?[]const u8 = null,
    /// Policy file in use, if any. Protected when inside the project.
    policy_path: ?[]const u8 = null,
    policy: Policy = .default_deny,
    zig_args: []const []const u8 = &.{},
};

/// Audits dependency build scripts, then runs `zig build` in the sandbox.
/// Returns the build's own exit code, 1 for audit findings, or
/// `EXIT_SANDBOX_FAILURE`. Diagnostics go to `log`.
pub fn run(gpa: Allocator, io: Io, log: *Io.Writer, options: Options) error{ OutOfMemory, WriteFailed }!u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var report: Report = .{ .arena = arena_state.allocator() };
    return runInner(gpa, arena_state.allocator(), io, log, options, &report) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.WriteFailed => |e| return e,
        else => {
            try log.print("zbox: sandbox setup failed: {t}; refusing to build without a sandbox\n", .{err});
            return EXIT_SANDBOX_FAILURE;
        },
    };
}

fn runInner(gpa: Allocator, arena: Allocator, io: Io, log: *Io.Writer, options: Options, report: *Report) !u8 {
    const started = Io.Timestamp.now(io, .awake);
    const bwrap_path = (try findExecutable(arena, io, options.path_env, "bwrap")) orelse {
        try log.writeAll("zbox: bwrap not found in PATH; refusing to build without a sandbox\n");
        return EXIT_SANDBOX_FAILURE;
    };
    const zig_link = (try findExecutable(arena, io, options.path_env, "zig")) orelse return error.ZigNotFound;
    const zig_path = try Io.Dir.realPathFileAbsoluteAlloc(io, zig_link, arena);
    const toolchain_dir = try findToolchain(arena, io, zig_path);

    const working_dir = try Io.Dir.realPathFileAbsoluteAlloc(io, options.working_dir, arena);
    const project_root = try findProjectRoot(io, working_dir);
    const cache_dir = try planCache(arena, io, working_dir, project_root, options.cache_dir);
    try checkLayout(.{
        .project_root = project_root,
        .cache_dir = cache_dir,
        .toolchain_dir = toolchain_dir,
        .home_dir = options.home_dir,
    });
    try createCache(arena, io, project_root, cache_dir);

    const dependency_dirs = try build_graph_audit.scanDependencies(report, gpa, arena, io, project_root, options.policy);
    if (!report.isClean()) {
        try report.write(log);
        try log.writeAll("zbox: dependency build scripts need grants; build not started\n");
        return 1;
    }
    for (dependency_dirs) |dir| {
        if (isInside(project_root, dir)) return error.DependencyContainsProject;
        if (options.home_dir) |home| if (isInside(home, dir)) return error.DependencyContainsHome;
    }

    var protected: std.ArrayList([]const u8) = .empty;
    for (protected_basenames) |basename| {
        const candidate = try path.join(arena, &.{ project_root, basename });
        if (try exists(io, candidate)) try protected.append(arena, candidate);
    }
    if (options.policy_path) |policy_path| {
        const real = try Io.Dir.realPathFileAbsoluteAlloc(io, policy_path, arena);
        if (isInside(real, project_root)) try protected.append(arena, real);
    }

    const pipe = try openPipe();
    const reader: Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    defer reader.close(io);
    const writer: Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    var writer_open = true;
    defer if (writer_open) writer.close(io);

    const argv = try buildArgv(arena, .{
        .bwrap_path = bwrap_path,
        .zig_path = zig_path,
        .toolchain_dir = toolchain_dir,
        .project_root = project_root,
        .working_dir = working_dir,
        .cache_dir = cache_dir,
        .dependency_dirs = dependency_dirs,
        .protected_paths = protected.items,
        .status_fd = pipe[1],
        .zig_args = options.zig_args,
    });
    try log.flush();
    const spawned = Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{ .argv = argv, .inherit_files = &.{writer} });
    defer child.kill(io);
    writer.close(io);
    writer_open = false;

    var status_buffer: [MAX_STATUS_BYTES]u8 = undefined;
    const status = try readStatus(io, reader, &status_buffer);
    _ = try child.wait(io);
    const finished = Io.Timestamp.now(io, .awake);

    const exit_code = parseExitCode(gpa, status) orelse {
        try log.writeAll("zbox: bwrap could not start the sandbox; refusing to build without a sandbox\n");
        return EXIT_SANDBOX_FAILURE;
    };
    try log.print("zbox: contained build exited {d} (preflight {d} ms, sandboxed {d} ms)\n", .{
        exit_code,
        started.durationTo(spawned).toMilliseconds(),
        spawned.durationTo(finished).toMilliseconds(),
    });
    return exit_code;
}

fn openPipe() ![2]linux.fd_t {
    var fds: [2]linux.fd_t = undefined;
    return switch (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true }))) {
        .SUCCESS => fds,
        else => error.PipeFailed,
    };
}

/// Drains the pipe to its end so the child never blocks, keeping only what
/// fits in `buffer`.
fn readStatus(io: Io, file: Io.File, buffer: []u8) ![]const u8 {
    var length: usize = 0;
    var overflow: [512]u8 = undefined;
    while (true) {
        const target = if (length < buffer.len) buffer[length..] else &overflow;
        const count = file.readStreaming(io, &.{target}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (length < buffer.len) length += count;
    }
    return buffer[0..length];
}

/// `bwrap` reports `exit-code` only once the command was actually executed,
/// which separates a failing build from a sandbox that never started.
fn parseExitCode(gpa: Allocator, status: []const u8) ?u8 {
    const Record = struct { @"exit-code": ?u8 = null };
    var lines = std.mem.tokenizeScalar(u8, status, '\n');
    while (lines.next()) |line| {
        const parsed = std.json.parseFromSlice(Record, gpa, line, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        if (parsed.value.@"exit-code") |code| return code;
    }
    return null;
}

/// Relative `PATH` entries are ignored: they would resolve inside the project.
fn findExecutable(arena: Allocator, io: Io, path_env: []const u8, name: []const u8) !?[]const u8 {
    var entries = std.mem.tokenizeScalar(u8, path_env, path.delimiter);
    var count: usize = 0;
    while (entries.next()) |entry| {
        count += 1;
        if (count > MAX_PATH_ENTRIES) return null;
        if (!path.isAbsolute(entry)) continue;
        const candidate = try path.join(arena, &.{ entry, name });
        const stat = Io.Dir.cwd().statFile(io, candidate, .{}) catch continue;
        if (stat.kind != .file) continue;
        Io.Dir.accessAbsolute(io, candidate, .{ .execute = true }) catch continue;
        // `jig` stands in for the compiler here, which comes later in the path.
        const real = Io.Dir.realPathFileAbsoluteAlloc(io, candidate, arena) catch continue;
        if (std.mem.eql(u8, name, "zig") and std.mem.eql(u8, path.stem(real), "jig")) continue;
        return candidate;
    }
    return null;
}

/// Finds the smallest directory holding both the executable and its library.
fn findToolchain(arena: Allocator, io: Io, zig_path: []const u8) ![]const u8 {
    const exe_dir = path.dirname(zig_path) orelse return error.ToolchainNotFound;
    if (try exists(io, try path.join(arena, &.{ exe_dir, "lib", "std", "std.zig" }))) return exe_dir;
    const prefix = path.dirname(exe_dir) orelse return error.ToolchainNotFound;
    for ([_][]const u8{ "lib/zig/std/std.zig", "lib/std/std.zig" }) |probe| {
        if (try exists(io, try path.join(arena, &.{ prefix, probe }))) return prefix;
    }
    return error.ToolchainNotFound;
}

/// Nearest directory at or above `working_dir` with a build script, which is
/// also the one `zig build` picks.
pub fn findProjectRoot(io: Io, working_dir: []const u8) ![]const u8 {
    var current = working_dir;
    var steps: usize = 0;
    while (steps < MAX_PARENT_WALK) : (steps += 1) {
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const candidate = std.fmt.bufPrint(&buffer, "{s}/build.zig", .{current}) catch return error.NameTooLong;
        if (try exists(io, candidate)) return current;
        current = path.dirname(current) orelse break;
    }
    return error.BuildScriptNotFound;
}

/// Decides where the private cache goes without touching the file system, so
/// that a rejected location is left exactly as it was.
fn planCache(
    arena: Allocator,
    io: Io,
    working_dir: []const u8,
    project_root: []const u8,
    requested: ?[]const u8,
) ![]const u8 {
    const project_cache = try path.join(arena, &.{ project_root, LOCAL_CACHE_BASENAME });
    const cache_dir = if (requested) |dir| dir: {
        var components = std.mem.tokenizeScalar(u8, dir, '/');
        while (components.next()) |component| {
            if (std.mem.eql(u8, component, "..")) return error.CachePathTraversal;
        }
        break :dir try path.resolve(arena, &.{ working_dir, dir });
    } else try path.join(arena, &.{ project_cache, "zbox" });

    try checkCreatable(io, project_cache);
    for (cache_basenames) |basename| {
        try checkCreatable(io, try path.join(arena, &.{ cache_dir, basename }));
    }
    return cache_dir;
}

const cache_basenames = [_][]const u8{ "global", "local" };

/// Requires every existing component of a normalized absolute path to be a
/// real directory, so creating the rest cannot land anywhere else.
fn checkCreatable(io: Io, absolute_path: []const u8) !void {
    var components: usize = 0;
    for (1..absolute_path.len + 1) |end| {
        if (end < absolute_path.len and absolute_path[end] != '/') continue;
        components += 1;
        if (components > MAX_PARENT_WALK) return error.CachePathTooDeep;
        const stat = Io.Dir.cwd().statFile(io, absolute_path[0..end], .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        switch (stat.kind) {
            .directory => {},
            .sym_link => return error.CachePathHasSymlink,
            else => return error.CachePathNotDirectory,
        }
    }
}

/// Creates a planned and validated cache. The project's own `.zig-cache` is
/// always created too, so that it exists to be mounted read-only.
fn createCache(arena: Allocator, io: Io, project_root: []const u8, cache_dir: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, try path.join(arena, &.{ project_root, LOCAL_CACHE_BASENAME }));
    for (cache_basenames) |basename| {
        try cwd.createDirPath(io, try path.join(arena, &.{ cache_dir, basename }));
    }
    const real = try Io.Dir.realPathFileAbsoluteAlloc(io, cache_dir, arena);
    if (!std.mem.eql(u8, real, cache_dir)) return error.CachePathHasSymlink;
}

const Layout = struct {
    project_root: []const u8,
    cache_dir: []const u8,
    toolchain_dir: []const u8,
    home_dir: ?[]const u8,
};

/// Rejects layouts where a writable mount would cover something protected.
fn checkLayout(layout: Layout) !void {
    if (isInside("/", layout.project_root)) return error.ProjectIsFilesystemRoot;
    if (isInside(layout.project_root, layout.toolchain_dir)) return error.ProjectInsideToolchain;
    if (isInside(layout.project_root, layout.cache_dir)) return error.CacheContainsProject;
    if (isInside(layout.toolchain_dir, layout.cache_dir)) return error.CacheContainsToolchain;
    if (isInside(layout.cache_dir, layout.toolchain_dir)) return error.CacheInsideToolchain;
    if (layout.home_dir) |home| {
        if (isInside(home, layout.project_root)) return error.ProjectContainsHome;
        if (isInside(home, layout.cache_dir)) return error.CacheContainsHome;
    }
    for (protected_basenames) |basename| {
        if (std.mem.eql(u8, basename, LOCAL_CACHE_BASENAME)) continue;
        if (!isInside(layout.cache_dir, layout.project_root)) continue;
        const relative = std.mem.trimStart(u8, layout.cache_dir[layout.project_root.len..], "/");
        if (isInside(relative, basename)) return error.CacheInsideProtectedPath;
    }
    // Mounting the cache at `.zig-cache` itself would expose the regular one.
    if (std.mem.eql(u8, path.basename(layout.cache_dir), LOCAL_CACHE_BASENAME)) return error.CacheIsRegularCache;
}

/// Whether `child` equals `parent` or lies below it. Both are normalized.
fn isInside(child: []const u8, parent: []const u8) bool {
    if (!std.mem.startsWith(u8, child, parent)) return false;
    if (child.len == parent.len) return true;
    return std.mem.endsWith(u8, parent, "/") or child[parent.len] == '/';
}

fn exists(io: Io, absolute_path: []const u8) !bool {
    Io.Dir.accessAbsolute(io, absolute_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// Static scan of dependency `build.zig` files for steps that compile C, link
/// native code, or run programs. It executes nothing, so it can run before
/// the sandbox exists. It is a review aid with readable diagnostics; the
/// sandbox is what contains a script that hides its intent.
pub const build_graph_audit = struct {
    const native_names = [_][]const u8{
        "addAssemblyFile", "addCSourceFile",     "addCSourceFiles",      "addLibraryPath",
        "addObjectFile",   "addTranslateC",      "addWin32ResourceFile", "linkFramework",
        "linkLibC",        "linkLibCpp",         "linkSystemLibrary",    "link_libc",
        "link_libcpp",     "linkSystemLibrary2",
    };
    const run_names = [_][]const u8{ "addSystemCommand", "findProgram", "runAllowFail" };
    const MAX_TEST_ARTIFACTS: usize = 64;

    /// Scans one build script. A `native` grant permits everything here.
    pub fn scanSource(
        report: *Report,
        gpa: Allocator,
        display_path: []const u8,
        source: [:0]const u8,
        grants: policy_mod.Grants,
    ) Allocator.Error!void {
        report.files_audited += 1;
        if (grants.native) return;
        var tree = (try dep_audit.parseBounded(report, gpa, display_path, source)) orelse return;
        defer tree.deinit(gpa);

        // Running a package's own unit tests is routine and never part of a
        // consumer's build, so `addRunArtifact` on an `addTest` is permitted
        // while the artifact's declaration is in scope. Zig forbids shadowing,
        // so a name in scope cannot refer to anything else.
        var tests: [MAX_TEST_ARTIFACTS]TestArtifact = undefined;
        var test_count: usize = 0;
        var depth: usize = 0;
        for (0..tree.tokens.len) |index| {
            const token: std.zig.Ast.TokenIndex = @intCast(index);
            switch (tree.tokenTag(token)) {
                .l_brace => depth += 1,
                .r_brace => {
                    depth -|= 1;
                    while (test_count > 0 and tests[test_count - 1].depth > depth) test_count -= 1;
                },
                else => {},
            }
            if (testArtifactName(&tree, token)) |name| {
                // An artifact that does not fit is reported when it is run.
                if (test_count < MAX_TEST_ARTIFACTS) {
                    tests[test_count] = .{ .name = name, .depth = depth };
                    test_count += 1;
                }
            }
            if (!isMember(&tree, token)) continue;
            const name = memberName(&tree, token);
            const rule: dep_audit.Rule = rule: {
                if (contains(&native_names, name)) {
                    if (isDisabled(&tree, token)) continue;
                    break :rule .build_native;
                }
                if (contains(&run_names, name)) break :rule .build_run;
                if (std.mem.eql(u8, name, "addRunArtifact")) {
                    if (isTestArtifact(&tree, token, tests[0..test_count])) continue;
                    break :rule .build_run;
                }
                continue;
            };
            const loc = std.zig.findLineColumn(source, tree.tokenStart(token));
            try report.add(display_path, loc.line + 1, loc.column + 1, rule, "'{s}' needs a native grant", .{name});
        }
    }

    /// An `addTest` result and the brace depth of the scope declaring it.
    const TestArtifact = struct { name: []const u8, depth: usize };

    /// The declared name when `token` is `addTest` in `const NAME = b.addTest`.
    /// A `var` could be reassigned to something other than a test.
    fn testArtifactName(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) ?[]const u8 {
        if (token < 5 or !isMember(tree, token)) return null;
        if (!std.mem.eql(u8, memberName(tree, token), "addTest")) return null;
        if (tree.tokenTag(token - 3) != .equal or tree.tokenTag(token - 4) != .identifier) return null;
        if (tree.tokenTag(token - 5) != .keyword_const) return null;
        return tree.tokenSlice(token - 4);
    }

    fn isMember(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) bool {
        return token > 0 and tree.tokenTag(token) == .identifier and tree.tokenTag(token - 1) == .period;
    }

    fn memberName(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) []const u8 {
        const raw = tree.tokenSlice(token);
        if (std.mem.startsWith(u8, raw, "@\"") and raw.len >= 3) return raw[2 .. raw.len - 1];
        return raw;
    }

    /// `.link_libc = false` and `.link_libc = null` ask for nothing.
    fn isDisabled(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) bool {
        if (token + 3 >= tree.tokens.len or tree.tokenTag(token + 1) != .equal) return false;
        switch (tree.tokenTag(token + 3)) {
            .comma, .semicolon, .r_brace => {},
            else => return false,
        }
        const value = tree.tokenSlice(token + 2);
        return std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "null");
    }

    fn isTestArtifact(tree: *const std.zig.Ast, token: std.zig.Ast.TokenIndex, tests: []const TestArtifact) bool {
        // addRunArtifact ( NAME )
        if (token + 3 >= tree.tokens.len) return false;
        if (tree.tokenTag(token + 1) != .l_paren or tree.tokenTag(token + 2) != .identifier) return false;
        if (tree.tokenTag(token + 3) == .r_paren) {
            for (tests) |artifact| if (std.mem.eql(u8, artifact.name, tree.tokenSlice(token + 2))) return true;
            return false;
        }
        // addRunArtifact ( b . addTest (
        return token + 5 < tree.tokens.len and tree.tokenTag(token + 3) == .period and
            tree.tokenTag(token + 5) == .l_paren and std.mem.eql(u8, tree.tokenSlice(token + 4), "addTest");
    }

    fn contains(names: []const []const u8, wanted: []const u8) bool {
        for (names) |name| if (std.mem.eql(u8, name, wanted)) return true;
        return false;
    }

    /// Scans the build script of the package in `dir`, if it has one.
    pub fn scanPackage(
        report: *Report,
        gpa: Allocator,
        io: Io,
        dir: Io.Dir,
        display_path: []const u8,
        grants: policy_mod.Grants,
    ) !void {
        dir.access(io, "build.zig", .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => {},
        };
        const script_path = try path.join(report.arena, &.{ display_path, "build.zig" });
        const source = (try dep_audit.readSource(report, gpa, io, dir, "build.zig", script_path)) orelse return;
        defer gpa.free(source);
        try scanSource(report, gpa, script_path, source, grants);
    }

    const Pending = struct {
        dir: []const u8,
        /// Whether `.path` dependencies may point outside the project. Only
        /// local packages may; fetched ones are self-contained.
        is_local: bool,
    };

    /// Scans every package reachable from the project's manifest, fetched or
    /// local. Fetched packages nothing refers to never take part in the build
    /// and are ignored. Returns the path dependencies outside the project,
    /// which the sandbox must mount.
    pub fn scanDependencies(
        report: *Report,
        gpa: Allocator,
        arena: Allocator,
        io: Io,
        project_root: []const u8,
        policy: Policy,
    ) ![]const []const u8 {
        var worklist: std.ArrayList(Pending) = .empty;
        var outside: std.ArrayList([]const u8) = .empty;
        try worklist.append(arena, .{ .dir = project_root, .is_local = true });

        var index: usize = 0;
        while (index < worklist.items.len) : (index += 1) {
            const pending = worklist.items[index];
            var dir = Io.Dir.openDirAbsolute(io, pending.dir, .{ .iterate = true }) catch |err| {
                try report.add(pending.dir, 1, 1, .io_error, "cannot open dependency: {t}", .{err});
                continue;
            };
            defer dir.close(io);
            if (index > 0) try scanPackage(report, gpa, io, dir, pending.dir, try grantsForDir(gpa, arena, io, dir, policy));

            const manifest = readManifest(gpa, arena, io, dir) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => {
                    try report.add(pending.dir, 1, 1, .parse_error, "cannot read build.zig.zon: {t}", .{err});
                    continue;
                },
            };
            for (manifest.package_hashes) |hash| {
                try queueFetched(report, arena, io, project_root, pending.dir, hash, &worklist);
            }
            for (manifest.path_dependencies) |relative| {
                const joined = try path.resolve(arena, &.{ pending.dir, relative });
                const real = Io.Dir.realPathFileAbsoluteAlloc(io, joined, arena) catch |err| {
                    try report.add(pending.dir, 1, 1, .io_error, "cannot resolve a path dependency: {t}", .{err});
                    continue;
                };
                const is_outside = !isInside(real, project_root);
                if (is_outside and !pending.is_local) {
                    try report.add(pending.dir, 1, 1, .io_error, "fetched package depends on a path outside the project", .{});
                    continue;
                }
                if (isQueued(worklist.items, real)) continue;
                if (worklist.items.len >= MAX_PACKAGES_SCANNED) return error.TooManyDependencies;
                try worklist.append(arena, .{ .dir = real, .is_local = pending.is_local });
                if (!is_outside) continue;
                if (outside.items.len >= MAX_INPUTS) return error.TooManyDependencies;
                try outside.append(arena, real);
            }
        }
        return outside.items;
    }

    fn isQueued(items: []const Pending, dir: []const u8) bool {
        for (items) |item| if (std.mem.eql(u8, item.dir, dir)) return true;
        return false;
    }

    /// Queues the fetched package `hash`, which `parent` depends on. A package
    /// that is not there is skipped: lazy dependencies may be absent, and Zig
    /// itself reports the others.
    fn queueFetched(
        report: *Report,
        arena: Allocator,
        io: Io,
        project_root: []const u8,
        parent: []const u8,
        hash: []const u8,
        worklist: *std.ArrayList(Pending),
    ) !void {
        if (!policy_mod.isPackageDirName(hash)) {
            return report.add(parent, 1, 1, .parse_error, "dependency hash '{s}' is malformed", .{hash});
        }
        const dir = try path.join(arena, &.{ project_root, PACKAGE_DIR_BASENAME, hash });
        if (isQueued(worklist.items, dir)) return;
        const stat = Io.Dir.cwd().statFile(io, dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return report.add(dir, 1, 1, .io_error, "cannot inspect dependency: {t}", .{e}),
        };
        switch (stat.kind) {
            .directory => {},
            .sym_link => return report.add(dir, 1, 1, .symlink, "symbolic link in the package directory", .{}),
            else => return report.add(dir, 1, 1, .special_file, "package is not a directory", .{}),
        }
        if (worklist.items.len >= MAX_PACKAGES_SCANNED) return error.TooManyDependencies;
        try worklist.append(arena, .{ .dir = dir, .is_local = false });
    }

    fn readManifest(gpa: Allocator, arena: Allocator, io: Io, dir: Io.Dir) !policy_mod.Manifest {
        const limit: Io.Limit = .limited(policy_mod.MAX_MANIFEST_BYTES);
        const source = dir.readFileAllocOptions(io, "build.zig.zon", gpa, limit, .of(u8), 0) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => |e| return e,
        };
        defer gpa.free(source);
        return policy_mod.parseManifest(gpa, arena, source);
    }

    /// A package whose identity cannot be computed gets no grants. Hashing is
    /// skipped when no grant could match.
    fn grantsForDir(gpa: Allocator, arena: Allocator, io: Io, dir: Io.Dir, policy: Policy) !policy_mod.Grants {
        if (policy.packages.len == 0) return policy.baseGrants();
        const identity = policy_mod.identifyPackage(gpa, arena, io, dir) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return policy.baseGrants(),
        };
        // An uncovered build script is not what the hash vouches for.
        if (!identity.covers("build.zig")) return policy.baseGrants();
        return policy.grantsFor(identity.hash);
    }
};

const testing = std.testing;

/// Index of `needle` as a consecutive run of arguments.
fn findArgs(argv: []const []const u8, needle: []const []const u8) ?usize {
    if (needle.len > argv.len) return null;
    for (0..argv.len - needle.len + 1) |start| {
        for (needle, argv[start..][0..needle.len]) |wanted, actual| {
            if (!std.mem.eql(u8, wanted, actual)) break;
        } else return start;
    }
    return null;
}

test "bwrap argv isolates and orders mounts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const argv = try buildArgv(arena_state.allocator(), .{
        .bwrap_path = "/usr/bin/bwrap",
        .zig_path = "/opt/zig/zig",
        .toolchain_dir = "/opt/zig",
        .project_root = "/w/p",
        .working_dir = "/w/p/sub",
        .cache_dir = "/w/p/.zig-cache/zbox",
        .dependency_dirs = &.{"/w/dep"},
        .protected_paths = &.{ "/w/p/build.zig", "/w/p/.zig-cache" },
        .status_fd = 7,
        .zig_args = &.{ "test", "--", "--unshare-none" },
    });
    try testing.expectEqualStrings("/usr/bin/bwrap", argv[0]);
    const separator = findArgs(argv, &.{ "--", "/opt/zig/zig", "build" }).?;
    const options = argv[0..separator];
    for ([_][]const u8{
        "--unshare-user", "--unshare-net", "--unshare-pid", "--unshare-ipc", "--die-with-parent", "--new-session", "--clearenv",
    }) |flag| try testing.expect(findArgs(options, &.{flag}) != null);
    try testing.expect(findArgs(options, &.{ "--json-status-fd", "7" }) != null);
    try testing.expect(findArgs(options, &.{ "--chdir", "/w/p/sub" }) != null);
    try testing.expect(findArgs(options, &.{ "--ro-bind-try", "/usr", "/usr" }) != null);

    // The environment is exactly PATH, HOME, and the global cache.
    var variables: usize = 0;
    for (options) |option| {
        if (std.mem.eql(u8, option, "--setenv")) variables += 1;
    }
    try testing.expectEqual(@as(usize, 3), variables);
    try testing.expect(findArgs(options, &.{ "--setenv", "PATH", "/usr/bin:/bin" }) != null);
    try testing.expect(findArgs(options, &.{ "--setenv", "HOME", SANDBOX_HOME }) != null);
    try testing.expect(findArgs(options, &.{ "--setenv", "ZIG_GLOBAL_CACHE_DIR", "/w/p/.zig-cache/zbox/global" }) != null);

    // Only the project and the cache are writable.
    var writable: usize = 0;
    for (options) |option| {
        if (std.mem.eql(u8, option, "--bind")) writable += 1;
        try testing.expect(!std.mem.eql(u8, option, "--share-net"));
        try testing.expect(!std.mem.eql(u8, option, "--dev-bind"));
    }
    try testing.expectEqual(@as(usize, 2), writable);

    const order = [_]usize{
        findArgs(options, &.{ "--tmpfs", "/tmp" }).?,
        findArgs(options, &.{ "--ro-bind", "/w/dep", "/w/dep" }).?,
        findArgs(options, &.{ "--bind", "/w/p", "/w/p" }).?,
        findArgs(options, &.{ "--ro-bind", "/w/p/build.zig", "/w/p/build.zig" }).?,
        findArgs(options, &.{ "--ro-bind", "/w/p/.zig-cache", "/w/p/.zig-cache" }).?,
        findArgs(options, &.{ "--ro-bind", "/opt/zig", "/opt/zig" }).?,
        findArgs(options, &.{ "--bind", "/w/p/.zig-cache/zbox", "/w/p/.zig-cache/zbox" }).?,
    };
    for (order[0 .. order.len - 1], order[1..]) |earlier, later| try testing.expect(earlier < later);

    const command = argv[separator + 1 ..];
    try testing.expectEqual(@as(usize, 7), command.len);
    try testing.expectEqualStrings("/w/p/.zig-cache/zbox/local", command[3]);
    try testing.expectEqualStrings("--unshare-none", command[6]);
}

test "argument count is bounded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const args: [MAX_ZIG_ARGS + 1][]const u8 = @splat("x");
    try testing.expectError(error.TooManyArguments, buildArgv(arena_state.allocator(), .{
        .bwrap_path = "",
        .zig_path = "",
        .toolchain_dir = "",
        .project_root = "",
        .working_dir = "",
        .cache_dir = "",
        .status_fd = 0,
        .zig_args = &args,
    }));
}

test "exit code parsing requires an executed command" {
    const gpa = testing.allocator;
    try testing.expectEqual(@as(?u8, null), parseExitCode(gpa, ""));
    try testing.expectEqual(@as(?u8, null), parseExitCode(gpa, "{ \"child-pid\": 12 }\n"));
    try testing.expectEqual(@as(?u8, null), parseExitCode(gpa, "garbage\n{ \"exit-code\": 999 }"));
    try testing.expectEqual(@as(?u8, 0), parseExitCode(gpa, "{ \"child-pid\": 12 }\n{ \"exit-code\": 0 }\n"));
    try testing.expectEqual(@as(?u8, 3), parseExitCode(gpa, "{ \"child-pid\": 12, \"x\": {} }\n{ \"exit-code\": 3 }"));
}

test "unsafe layouts are rejected" {
    const good: Layout = .{
        .project_root = "/h/me/p",
        .cache_dir = "/h/me/p/.zig-cache/zbox",
        .toolchain_dir = "/h/me/zig",
        .home_dir = "/h/me",
    };
    try checkLayout(good);
    var layout = good;
    layout.project_root = "/";
    try testing.expectError(error.ProjectIsFilesystemRoot, checkLayout(layout));
    layout = good;
    layout.project_root = "/h/me";
    try testing.expectError(error.ProjectContainsHome, checkLayout(layout));
    layout = good;
    layout.cache_dir = "/h/me/p";
    try testing.expectError(error.CacheContainsProject, checkLayout(layout));
    layout.cache_dir = "/h/me/p/.git/x";
    try testing.expectError(error.CacheInsideProtectedPath, checkLayout(layout));
    layout.cache_dir = "/h/me/p/.zig-cache";
    try testing.expectError(error.CacheIsRegularCache, checkLayout(layout));
    layout.cache_dir = "/h/me/zig/cache";
    try testing.expectError(error.CacheInsideToolchain, checkLayout(layout));
    layout.cache_dir = "/h/me/zig";
    try testing.expectError(error.CacheContainsToolchain, checkLayout(layout));
}

fn expectScan(source: [:0]const u8, native: bool, expected: []const dep_audit.Rule) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var report: Report = .{ .arena = arena_state.allocator() };
    var grants = Policy.default_deny.baseGrants();
    grants.native = native;
    try build_graph_audit.scanSource(&report, testing.allocator, "build.zig", source, grants);
    try testing.expectEqual(expected.len, report.findings.items.len);
    for (expected, report.findings.items) |rule, finding| try testing.expectEqual(rule, finding.rule);
}

test "build scripts with native or run steps need a grant" {
    const native_script =
        \\pub fn build(b: *std.Build) void {
        \\    const m = b.createModule(.{ .link_libc = true });
        \\    m.addCSourceFile(.{ .file = b.path("x.c") });
        \\    m.linkSystemLibrary("z", .{});
        \\    _ = b.addSystemCommand(&.{"true"});
        \\    _ = b.addRunArtifact(exe);
        \\    m.@"addObjectFile"(b.path("x.o"));
        \\}
    ;
    try expectScan(native_script, false, &.{ .build_native, .build_native, .build_native, .build_run, .build_run, .build_native });
    try expectScan(native_script, true, &.{});
}

test "pure build scripts pass" {
    try expectScan(
        \\pub fn build(b: *std.Build) void {
        \\    // m.linkLibC();
        \\    const m = b.addModule("dep", .{ .root_source_file = b.path("root.zig"), .link_libc = false });
        \\    const t = b.addTest(.{ .root_module = m });
        \\    b.step("test", "addSystemCommand").dependOn(&b.addRunArtifact(t).step);
        \\    _ = b.addRunArtifact(b.addTest(.{ .root_module = m }));
        \\}
    , false, &.{});
}

test "test artifact exemptions end with their scope" {
    // The same name denotes a test in one function and a program in another.
    try expectScan(
        \\fn checks(b: *std.Build) void {
        \\    const t = b.addTest(.{});
        \\    if (true) { _ = b.addRunArtifact(t); }
        \\}
        \\pub fn build(b: *std.Build) void {
        \\    const t = b.addExecutable(.{});
        \\    _ = b.addRunArtifact(t);
        \\}
    , false, &.{.build_run});
    try expectScan(
        \\pub fn build(b: *std.Build) void {
        \\    { const t = b.addTest(.{}); _ = b.addRunArtifact(t); }
        \\    { const t = b.addExecutable(.{}); _ = b.addRunArtifact(t); }
        \\    { const t = b.addTest(.{}); _ = b.addRunArtifact(t); }
        \\}
    , false, &.{.build_run});
    // Neither a use before the declaration nor a mutable name is exempt.
    try expectScan(
        \\fn run(b: *std.Build, t: *std.Build.Step.Compile) void { _ = b.addRunArtifact(t); }
        \\fn checks(b: *std.Build) void { const t = b.addTest(.{}); _ = t; }
    , false, &.{.build_run});
    try expectScan(
        \\fn f(b: *std.Build) void { var t = b.addTest(.{}); t = exe; _ = b.addRunArtifact(t); }
    , false, &.{.build_run});
    // The bound applies to artifacts in scope at once, not to the whole file.
    try expectScan(policy_mod.repeat("fn f() void { const t = b.addTest(.{}); _ = b.addRunArtifact(t); }\n", 100), false, &.{});
}

/// A project, a stub toolchain, and a stub `bwrap` in a temporary directory.
/// The stubs are scripts, so these tests cover process handling without
/// depending on what the host kernel permits.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    log: Io.Writer.Allocating,

    fn init(fixture: *Fixture) !void {
        const io = testing.io;
        fixture.tmp = testing.tmpDir(.{ .iterate = true });
        fixture.arena = .init(testing.allocator);
        fixture.log = .init(testing.allocator);
        errdefer fixture.deinit();
        const dir = fixture.tmp.dir;
        for ([_][]const u8{ "bin", "zig/lib/std", "project" }) |sub_path| try dir.createDirPath(io, sub_path);
        try dir.writeFile(io, .{ .sub_path = "zig/lib/std/std.zig", .data = "" });
        try dir.writeFile(io, .{ .sub_path = "project/build.zig", .data = "" });
        fixture.root = try dir.realPathFileAlloc(io, ".", fixture.arena.allocator());
        // Running the stub compiler at all leaves a marker behind.
        try fixture.script("zig/zig", "touch \"$(dirname \"$0\")/../zig-ran\"\n");
    }

    fn deinit(fixture: *Fixture) void {
        fixture.log.deinit();
        fixture.arena.deinit();
        fixture.tmp.cleanup();
    }

    fn script(fixture: *Fixture, sub_path: []const u8, body: []const u8) !void {
        const text = try std.fmt.allocPrint(fixture.arena.allocator(), "#!/bin/sh\n{s}", .{body});
        try fixture.tmp.dir.writeFile(testing.io, .{
            .sub_path = sub_path,
            .data = text,
            .flags = .{ .permissions = .fromMode(0o755) },
        });
    }

    fn join(fixture: *Fixture, sub_path: []const u8) ![]const u8 {
        return path.join(fixture.arena.allocator(), &.{ fixture.root, sub_path });
    }

    fn run(fixture: *Fixture, policy: Policy) !u8 {
        return fixture.runWithCache(policy, null);
    }

    fn runWithCache(fixture: *Fixture, policy: Policy, cache_dir: ?[]const u8) !u8 {
        const path_env = try std.fmt.allocPrint(fixture.arena.allocator(), "relative:{s}/bin:{s}/zig", .{ fixture.root, fixture.root });
        return runner_run(testing.allocator, testing.io, &fixture.log.writer, .{
            .working_dir = try fixture.join("project"),
            .path_env = path_env,
            .cache_dir = cache_dir,
            .policy = policy,
        });
    }

    fn expectLog(fixture: *Fixture, needle: []const u8) !void {
        if (std.mem.find(u8, fixture.log.written(), needle) != null) return;
        std.debug.print("log: {s}\n", .{fixture.log.written()});
        return error.TestUnexpectedResult;
    }

    fn expectZigNeverRan(fixture: *Fixture) !void {
        try testing.expect(!try exists(testing.io, try fixture.join("zig-ran")));
    }
};

const runner_run = run;

test "missing bwrap fails closed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expectEqual(EXIT_SANDBOX_FAILURE, try fixture.run(.default_deny));
    try fixture.expectLog("bwrap not found");
    try fixture.expectZigNeverRan();
}

test "non-executable bwrap fails closed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/bwrap", .data = "#!/bin/sh\nexit 0\n" });
    try testing.expectEqual(EXIT_SANDBOX_FAILURE, try fixture.run(.default_deny));
    try fixture.expectZigNeverRan();
}

test "sandbox that never starts the build fails closed whatever it exits with" {
    for ([_][]const u8{ "exit 1\n", "exit 0\n", "kill -9 $$\n" }) |body| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.script("bin/bwrap", body);
        try testing.expectEqual(EXIT_SANDBOX_FAILURE, try fixture.run(.default_deny));
        try fixture.expectLog("could not start the sandbox");
        try fixture.expectZigNeverRan();
    }
}

/// Reports a started command the way `bwrap` does, then exits with `code`.
const reporting_stub =
    \\while [ "$1" != "--json-status-fd" ]; do shift; done
    \\echo '{ "child-pid": 1 }' > /proc/self/fd/$2
    \\echo '{ "exit-code": CODE }' > /proc/self/fd/$2
    \\exit CODE
    \\
;

test "build exit codes pass through once the sandbox started" {
    inline for (.{ "0", "1", "3" }) |code| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const body = try std.mem.replaceOwned(u8, fixture.arena.allocator(), reporting_stub, "CODE", code);
        try fixture.script("bin/bwrap", body);
        try testing.expectEqual(try std.fmt.parseInt(u8, code, 10), try fixture.run(.default_deny));
        try fixture.expectLog("contained build exited " ++ code);
        try fixture.expectZigNeverRan();
    }
}

test "ungranted dependency build steps stop the build before the sandbox" {
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const dir = fixture.tmp.dir;
    try fixture.script("bin/bwrap", try std.mem.replaceOwned(u8, arena, reporting_stub, "CODE", "0"));
    try dir.writeFile(io, .{
        .sub_path = "project/build.zig.zon",
        .data = ".{ .name = .p, .version = \"0.0.0\", .dependencies = .{ .a = .{ .path = \"../a\" } }, .paths = .{\"\"} }",
    });
    for ([_][]const u8{ "a", "b" }) |sub_path| try dir.createDirPath(io, sub_path);
    try dir.writeFile(io, .{ .sub_path = "a/build.zig", .data = "" });
    try dir.writeFile(io, .{
        .sub_path = "a/build.zig.zon",
        .data = ".{ .name = .a, .version = \"0.0.0\", .dependencies = .{ .b = .{ .path = \"../b\" } }, .paths = .{\"\"} }",
    });
    try dir.writeFile(io, .{ .sub_path = "b/build.zig", .data = "pub fn build(b: anytype) void { b.linkLibC(); }" });

    // The finding is in a transitive path dependency.
    try testing.expectEqual(@as(u8, 1), try fixture.run(.default_deny));
    try fixture.expectLog("/b/build.zig:1:35: [build_native]");

    var package = try dir.openDir(io, "b", .{ .iterate = true });
    defer package.close(io);
    const identity = try policy_mod.identifyPackage(testing.allocator, arena, io, package);
    const granted: Policy = .{ .version = 1, .packages = &.{.{ .hash = identity.hash, .native = true }} };
    try testing.expectEqual(@as(u8, 0), try fixture.run(granted));

    try dir.writeFile(io, .{ .sub_path = "b/build.zig", .data = "pub fn build(b: anytype) void { b.linkLibC(); } " });
    try testing.expectEqual(@as(u8, 1), try fixture.run(granted));
}

test "only fetched packages in the dependency graph are audited" {
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const dir = fixture.tmp.dir;
    try fixture.script("bin/bwrap", try std.mem.replaceOwned(u8, arena, reporting_stub, "CODE", "0"));

    const direct = "direct-0.1.0-UvyQKgECAABdXEtv5qco95o1BghlcIIMux0dmoFoPBDn";
    const stale = "stale-0.1.0-UvyQKgECAABdXEtv5qco95o1BghlcIIMux0dmoFoPBDn";
    const absent = "absent-0.1.0-UvyQKgECAABdXEtv5qco95o1BghlcIIMux0dmoFoPBDn";
    try dir.createDirPath(io, "project/zig-pkg/" ++ direct);
    try dir.createDirPath(io, "project/zig-pkg/" ++ stale);
    try dir.writeFile(io, .{ .sub_path = "project/zig-pkg/" ++ direct ++ "/build.zig", .data = "" });
    try dir.writeFile(io, .{
        .sub_path = "project/zig-pkg/" ++ stale ++ "/build.zig",
        .data = "pub fn build(b: anytype) void { b.linkLibC(); }",
    });
    const project_manifest = ".{ .dependencies = .{ .d = .{ .url = \"u\", .hash = \"" ++ direct ++ "\" }, " ++
        ".l = .{ .url = \"u\", .hash = \"" ++ absent ++ "\", .lazy = true } } }";

    // Neither without a manifest nor with an unrelated dependency.
    try testing.expectEqual(@as(u8, 0), try fixture.run(.default_deny));
    try dir.writeFile(io, .{ .sub_path = "project/build.zig.zon", .data = project_manifest });
    try testing.expectEqual(@as(u8, 0), try fixture.run(.default_deny));

    // The same package counts once a dependency refers to it.
    try dir.writeFile(io, .{
        .sub_path = "project/zig-pkg/" ++ direct ++ "/build.zig.zon",
        .data = ".{ .dependencies = .{ .s = .{ .url = \"u\", .hash = \"" ++ stale ++ "\" } } }",
    });
    try testing.expectEqual(@as(u8, 1), try fixture.run(.default_deny));
    try fixture.expectLog(stale ++ "/build.zig:1:35: [build_native]");
    try fixture.expectZigNeverRan();
}

test "fetched packages cannot escape the package directory" {
    const io = testing.io;
    const tail = "UvyQKgECAABdXEtv5qco95o1BghlcIIMux0dmoFoPBDn";
    const cases = [_]struct { hash: []const u8, log: []const u8 }{
        .{ .hash = "../x-0.1.0-" ++ tail, .log = "is malformed" },
        .{ .hash = "link-0.1.0-" ++ tail, .log = "[symlink]" },
    };
    for (cases) |case| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const dir = fixture.tmp.dir;
        try fixture.script("bin/bwrap", try std.mem.replaceOwned(u8, fixture.arena.allocator(), reporting_stub, "CODE", "0"));
        try dir.createDirPath(io, "project/zig-pkg");
        try dir.symLink(io, "/etc", "project/zig-pkg/link-0.1.0-" ++ tail, .{});
        try dir.writeFile(io, .{ .sub_path = "project/build.zig.zon", .data = try std.fmt.allocPrint(
            fixture.arena.allocator(),
            ".{{ .dependencies = .{{ .d = .{{ .url = \"u\", .hash = \"{s}\" }} }} }}",
            .{case.hash},
        ) });
        try testing.expectEqual(@as(u8, 1), try fixture.run(.default_deny));
        try fixture.expectLog(case.log);
    }
}

test "rejected cache paths are left untouched" {
    const io = testing.io;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try fixture.script("bin/bwrap", try std.mem.replaceOwned(u8, fixture.arena.allocator(), reporting_stub, "CODE", "0"));
    for ([_][]const u8{ "outside", "project/.git" }) |sub_path| try dir.createDirPath(io, sub_path);
    try dir.symLink(io, "../outside", "project/link", .{});
    try dir.writeFile(io, .{ .sub_path = "project/file", .data = "" });

    const cases = [_]struct { cache: []const u8, reason: []const u8, untouched: []const u8 }{
        .{ .cache = ".git/cache", .reason = "CacheInsideProtectedPath", .untouched = "project/.git/cache" },
        .{ .cache = "zig-pkg", .reason = "CacheInsideProtectedPath", .untouched = "project/zig-pkg" },
        .{ .cache = "link/cache", .reason = "CachePathHasSymlink", .untouched = "outside/cache" },
        .{ .cache = "link", .reason = "CachePathHasSymlink", .untouched = "outside/global" },
        .{ .cache = "../outside/up", .reason = "CachePathTraversal", .untouched = "outside/up" },
        .{ .cache = "file/cache", .reason = "CachePathNotDirectory", .untouched = "project/file/cache" },
        .{ .cache = try fixture.join("zig/cache"), .reason = "CacheInsideToolchain", .untouched = "zig/cache" },
        .{ .cache = ".", .reason = "CacheContainsProject", .untouched = "project/global" },
    };
    for (cases) |case| {
        try testing.expectEqual(EXIT_SANDBOX_FAILURE, try fixture.runWithCache(.default_deny, case.cache));
        try fixture.expectLog(case.reason);
        fixture.log.clearRetainingCapacity();
        const untouched = dir.statFile(io, case.untouched, .{});
        if (untouched) |_| return error.TestUnexpectedResult else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => |e| return e,
        }
        try testing.expect(!try exists(io, try fixture.join("project/.zig-cache")));
    }

    try testing.expectEqual(@as(u8, 0), try fixture.runWithCache(.default_deny, "own/cache"));
    try testing.expect(try exists(io, try fixture.join("project/own/cache/global")));

    // The default location is held to the same rules.
    try dir.deleteTree(io, "project/.zig-cache");
    try dir.symLink(io, "../outside", "project/.zig-cache", .{});
    try testing.expectEqual(EXIT_SANDBOX_FAILURE, try fixture.run(.default_deny));
    try testing.expect(!try exists(io, try fixture.join("outside/zbox")));
}
