//! `zloopd`: keeps one incremental compiler warm per worktree.
//!
//! A pass is only reported with evidence. The build that produced it must
//! have started after a fresh nonce was published, every compile step must
//! have taken part in it, the compiler processes must have stayed alive from
//! before the nonce until after the build, and the inputs must be the same
//! before and after. Everything else is a failure with diagnostics, a retry,
//! a plain `zig build`, or `unsettled`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const compact_errors = @import("compact_errors.zig");
const log = @import("log.zig");
const Request = protocol.Request;
const VerdictRecord = protocol.VerdictRecord;
const BuildServer = std.zig.Server.Message;
const Configuration = std.Build.Configuration;

pub const MAX_LIVE_DAEMONS: usize = 4;
pub const MAX_UPDATES: u32 = 500;
pub const MAX_ATTEMPTS: u32 = 2;
pub const IDLE_EXIT_MS: i64 = 15 * std.time.ms_per_min;
pub const WARM_DEADLINE_MS: i64 = 2 * std.time.ms_per_s;
/// The first build after a start compiles everything.
pub const COLD_DEADLINE_MS: i64 = 3 * std.time.ms_per_min;
pub const ONESHOT_DEADLINE_MS: i64 = 10 * std.time.ms_per_min;
/// Upper bound for one check, including the retry.
pub const MAX_CHECK_MS: i64 = MAX_ATTEMPTS * (COLD_DEADLINE_MS + 2 * ONESHOT_DEADLINE_MS);
pub const MAX_ERROR_TEXT_BYTES: usize = 1024 * 1024;

pub const Deadlines = struct {
    warm_ms: i64 = WARM_DEADLINE_MS,
    cold_ms: i64 = COLD_DEADLINE_MS,
    oneshot_ms: i64 = ONESHOT_DEADLINE_MS,
};

pub const MAX_COMPILE_STEPS: usize = 64;
pub const MAX_INPUT_FILES: usize = 65536;
/// With more build files than this, every edit restarts the build process.
pub const MAX_BUILD_FILES: usize = 1024;
/// Larger files are identified by their metadata instead of their content.
pub const MAX_HASHED_FILE_BYTES: u64 = 8 * 1024 * 1024;

const MAX_MESSAGE_BYTES: usize = 32 * 1024 * 1024;
const MAX_CONFIGURATION_STEPS: usize = 65536;
const MAX_CONFIGURATION_BYTES: u64 = 64 * 1024 * 1024;
const MAX_COMPILERS: usize = 2 * MAX_COMPILE_STEPS;
/// The watcher installs its marks shortly after a build completes. A nonce
/// published in between goes unnoticed, so it is published again.
const RENUDGE_MS: i64 = 25;
const MAX_ARM_NUDGES: u32 = 80;
const POLL_STEP_MS: i64 = RENUDGE_MS;
const IDLE_TICK_MS: i64 = 5 * std.time.ms_per_s;
const PEER_TIMEOUT_MS: i64 = 2 * std.time.ms_per_s;
/// File systems stamp files with a coarse clock. A file modified this
/// recently can change again without a visible change of its metadata.
const RACY_NS: i96 = 50 * std.time.ns_per_ms;

fn nowMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn nowUs(io: Io) u64 {
    return @intCast(@divTrunc(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_us));
}

// Settling a verdict

pub const Evidence = struct {
    outcome: enum {
        pass,
        fail,
        /// The build claims success, but part of its output was lost.
        unverified,
        /// The attempt broke down before it produced an outcome.
        none,
    },
    /// The published nonce is still in place, so no other writer interfered.
    nonce_intact: bool,
    /// Every compiler survived the whole build.
    compilers_alive: bool,
    inputs_unchanged: bool,
};

pub const Decision = enum { pass, fail, retry, unsettled };

/// The only place that turns observations into a verdict.
pub fn settle(e: Evidence, attempt: u32) Decision {
    assert(attempt >= 1 and attempt <= MAX_ATTEMPTS);
    const trusted = e.nonce_intact and e.inputs_unchanged and switch (e.outcome) {
        .pass => e.compilers_alive,
        // Diagnostics cannot come from a compiler that died silently.
        .fail => true,
        // Another build could pass without the lost diagnostics.
        .unverified => true,
        .none => false,
    };
    if (trusted) return switch (e.outcome) {
        .pass => .pass,
        .fail => .fail,
        .unverified => .unsettled,
        .none => unreachable,
    };
    return if (attempt < MAX_ATTEMPTS) .retry else .unsettled;
}

// Compiler process guard

pub const Compilers = struct {
    pub const Identity = struct { pid: posix.pid_t, start_time: u64 };

    alive: [MAX_COMPILERS]Identity = undefined,
    alive_len: usize = 0,
    dead: usize = 0,
    /// False where process inspection is unavailable or incomplete.
    known: bool = false,

    pub const none: Compilers = .{};

    fn slice(c: *const Compilers) []const Identity {
        return c.alive[0..c.alive_len];
    }

    pub fn eql(a: *const Compilers, b: *const Compilers) bool {
        if (a.alive_len != b.alive_len) return false;
        for (a.slice()) |x| {
            for (b.slice()) |y| {
                if (x.pid == y.pid and x.start_time == y.start_time) break;
            } else return false;
        }
        return true;
    }

    pub fn complete(c: *const Compilers, expected: usize) bool {
        return c.known and c.dead == 0 and c.alive_len == expected;
    }

    /// Lists the direct children of the build process. A compiler that was
    /// killed stays behind as a zombie until the build process notices.
    fn sample(io: Io, parent: posix.pid_t) Compilers {
        if (builtin.os.tag != .linux) return .none;
        return sampleLinux(io, parent) catch .none;
    }

    fn sampleLinux(io: Io, parent: posix.pid_t) !Compilers {
        var result: Compilers = .{ .known = true };
        var path_buffer: [64]u8 = undefined;
        const tasks_path = try std.mem.print(&path_buffer, "/proc/{d}/task", .{parent});
        var tasks = try Io.Dir.cwd().openDir(io, tasks_path, .{ .iterate = true });
        defer tasks.close(io);
        var it = tasks.iterate();
        while (try it.next(io)) |entry| {
            // Children are listed under the thread that spawned them.
            var children_path: [64]u8 = undefined;
            const path = try std.mem.print(&children_path, "{s}/children", .{entry.name});
            var children_buffer: [4096]u8 = undefined;
            const text = readProcFile(io, tasks, path, &children_buffer) catch |err| switch (err) {
                error.FileNotFound => {
                    // The thread may have ended, but not the kernel interface.
                    tasks.access(io, entry.name, .{}) catch continue;
                    return .none;
                },
                else => |e| return e,
            };
            if (text.len == children_buffer.len) return error.TooManyCompilers;
            var pids = std.mem.tokenizeAny(u8, text, " \n");
            while (pids.next()) |pid_text| {
                const pid = try std.fmt.parseUnsigned(posix.pid_t, pid_text, 10);
                var stat_path: [64]u8 = undefined;
                var stat_buffer: [1024]u8 = undefined;
                const stat_text = readProcFile(
                    io,
                    Io.Dir.cwd(),
                    try std.mem.print(&stat_path, "/proc/{d}/stat", .{pid}),
                    &stat_buffer,
                ) catch {
                    result.dead += 1;
                    continue;
                };
                const start_time = parseLiveStartTime(stat_text) orelse {
                    result.dead += 1;
                    continue;
                };
                if (result.alive_len == MAX_COMPILERS) return error.TooManyCompilers;
                result.alive[result.alive_len] = .{ .pid = pid, .start_time = start_time };
                result.alive_len += 1;
            }
        }
        return result;
    }

    fn readProcFile(io: Io, dir: Io.Dir, path: []const u8, buffer: []u8) ![]const u8 {
        const file = try dir.openFile(io, path, .{});
        defer file.close(io);
        var len: usize = 0;
        while (len < buffer.len) {
            const n = file.readStreaming(io, &.{buffer[len..]}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => |e| return e,
            };
            if (n == 0) break;
            len += n;
        }
        return buffer[0..len];
    }

    /// Set by the kernel as the first step of ending a process.
    const PF_EXITING: u64 = 0x4;

    /// Returns null for dead and dying processes. The kernel closes the pipes
    /// of a killed process before it turns the process into a zombie, so the
    /// build process can see the end of a stream while the state still says
    /// running. The exiting flag is set before the pipes are closed.
    ///
    /// The command name may contain anything, so fields are counted from its
    /// closing parenthesis.
    fn parseLiveStartTime(stat: []const u8) ?u64 {
        const name_end = std.mem.findScalarLast(u8, stat, ')') orelse return null;
        var fields = std.mem.tokenizeScalar(u8, stat[name_end + 1 ..], ' ');
        const state = fields.next() orelse return null;
        if (state[0] == 'Z' or state[0] == 'X' or state[0] == 'x') return null;
        // The state is field 3, the flags are field 9, the start time is 22.
        for (4..9) |_| _ = fields.next() orelse return null;
        const flags = std.fmt.parseUnsigned(u64, fields.next() orelse return null, 10) catch return null;
        if (flags & PF_EXITING != 0) return null;
        for (10..22) |_| _ = fields.next() orelse return null;
        return std.fmt.parseUnsigned(u64, fields.next() orelse return null, 10) catch null;
    }
};

// Input snapshot

/// A content hash over the worktree. Unchanged files are not read again.
pub const Inputs = struct {
    files: std.array_hash_map.String(Entry) = .empty,
    generation: u32 = 0,
    hash: u64 = 0,
    /// Covers `build.zig`, `build.zig.zon`, and all files they import. The
    /// build process watches these as well, but it can lose the race against
    /// a check, so an edit here always leads to a new process.
    config_hash: u64 = 0,
    /// Some file changed without a change that the compiler can see. Sticky.
    invisible_edit: bool = false,
    changed_buffer: [256]u8 = undefined,
    changed_len: usize = 0,

    const Entry = struct {
        stat: Fingerprint,
        content: u64,
        racy: bool,
        generation: u32,
    };

    const Fingerprint = struct {
        size: u64,
        mtime: i96,
        ctime: i96,
        inode: u64,

        /// What the compiler compares to decide whether to read a file again.
        fn looksSame(a: Fingerprint, b: Fingerprint) bool {
            return a.size == b.size and a.mtime == b.mtime and a.inode == b.inode;
        }
    };

    const ignored_dirs = [_][]const u8{
        ".git", ".hg", ".jj", ".svn", protocol.LOOP_DIR, ".zig-cache", "zig-cache", "zig-out", "zig-pkg", "node_modules",
    };

    pub const empty: Inputs = .{};

    pub fn deinit(in: *Inputs, gpa: Allocator) void {
        for (in.files.keys()) |path| gpa.free(path);
        in.files.deinit(gpa);
        in.* = undefined;
    }

    /// The file that the last scan found changed, or the path that made it
    /// return `error.IncompleteInputs`. For messages only.
    pub fn changedPath(in: *const Inputs) []const u8 {
        return in.changed_buffer[0..in.changed_len];
    }

    /// `root` must be open for iteration. The compiler can open files below a
    /// directory that cannot be listed, so such a directory is an error.
    pub fn scan(in: *Inputs, gpa: Allocator, io: Io, root: Io.Dir) !void {
        in.generation +%= 1;
        in.changed_len = 0;
        var hash: u64 = 0;
        var walker = try root.walkSelectively(gpa);
        defer walker.deinit();
        errdefer while (walker.stack.items.len > 1) walker.leave(io);
        while (try walker.next(io)) |entry| {
            if (entry.kind == .directory) {
                if (isIgnored(entry.basename)) continue;
                walker.enter(io, entry) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => {},
                    error.AccessDenied, error.PermissionDenied => return in.incomplete(entry.path),
                    else => |e| return e,
                };
                continue;
            }
            // Sockets and pipes cannot be sources, and opening one can hang.
            if (entry.kind != .file and entry.kind != .sym_link and entry.kind != .unknown) continue;
            const content = try in.hashFile(gpa, io, entry) orelse continue;
            // Order-independent, because directory order is not stable.
            hash +%= mix(entry.path, content);
        }
        in.dropMissing(gpa);
        in.hash = hash;
        in.config_hash = try in.hashBuildFiles(gpa, io, root) orelse hash;
    }

    /// Returns null if there are too many build files to follow.
    fn hashBuildFiles(in: *const Inputs, gpa: Allocator, io: Io, root: Io.Dir) !?u64 {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // The keys double as the worklist.
        var found: std.array_hash_map.String(void) = .empty;
        for (in.files.keys()) |path| {
            const name = std.fs.path.basename(path);
            if (std.mem.eql(u8, name, "build.zig") or std.mem.eql(u8, name, "build.zig.zon")) try found.put(arena, path, {});
        }
        var hash: u64 = 0;
        var next: usize = 0;
        while (next < found.count()) : (next += 1) {
            if (found.count() > MAX_BUILD_FILES) return null;
            const path = found.keys()[next];
            // Creating a missing file counts as an edit, too.
            hash +%= mix(path, if (in.files.get(path)) |entry| entry.content else 0);
            if (!std.mem.endsWith(u8, path, ".zig")) continue;
            const source = root.readFileAlloc(io, path, arena, .limited(MAX_HASHED_FILE_BYTES)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            var imports: ImportIterator = .{ .source = source };
            while (imports.next()) |import| {
                const target = try std.fs.path.resolvePosix(arena, &.{ std.fs.path.dirname(path) orelse "", import });
                try found.put(arena, target, {});
            }
        }
        return hash;
    }

    /// Finds imported files, but not modules, which are imported by name.
    const ImportIterator = struct {
        source: []const u8,
        index: usize = 0,

        fn next(it: *ImportIterator) ?[]const u8 {
            while (std.mem.findPos(u8, it.source, it.index, "@import(")) |at| {
                it.index = at + "@import(".len;
                const rest = std.mem.trimStart(u8, it.source[it.index..], " \t\r\n");
                if (rest.len == 0 or rest[0] != '"') continue;
                const end = std.mem.findScalarPos(u8, rest, 1, '"') orelse return null;
                const path = rest[1..end];
                if (std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".zon")) return path;
            }
            return null;
        }
    };

    fn mix(path: []const u8, content: u64) u64 {
        var h = std.hash.Wyhash.init(path.len);
        h.update(path);
        h.update(std.mem.asBytes(&content));
        return h.final();
    }

    fn isIgnored(name: []const u8) bool {
        for (ignored_dirs) |ignored| if (std.mem.eql(u8, name, ignored)) return true;
        return false;
    }

    fn hashFile(in: *Inputs, gpa: Allocator, io: Io, entry: Io.Dir.Walker.Entry) !?u64 {
        const stat = entry.dir.statFile(io, entry.basename, .{}) catch |err| switch (err) {
            // Deleted just now, or a link that leads nowhere.
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
            error.Canceled => return error.Canceled,
            else => return in.incomplete(entry.path),
        };
        if (stat.kind != .file) return null;
        const seen: Fingerprint = .{
            .size = stat.size,
            .mtime = stat.mtime.nanoseconds,
            .ctime = stat.ctime.nanoseconds,
            .inode = @intCast(stat.inode),
        };
        const known = in.files.getPtr(entry.path);
        if (known) |k| {
            if (!k.racy and std.meta.eql(k.stat, seen)) {
                k.generation = in.generation;
                return k.content;
            }
        }
        const now = Io.Clock.real.now(io).nanoseconds;
        const content = hashContent(io, entry, seen);
        const racy = now - seen.mtime < RACY_NS or now - seen.ctime < RACY_NS;
        const next: Entry = .{ .stat = seen, .content = content, .racy = racy, .generation = in.generation };
        if (known) |k| {
            if (k.content != content) {
                in.noteChanged(entry.path);
                if (k.stat.looksSame(seen)) in.invisible_edit = true;
            }
            k.* = next;
            return content;
        }
        if (in.files.count() >= MAX_INPUT_FILES) return error.TooManyInputs;
        const path = try gpa.dupe(u8, entry.path);
        errdefer gpa.free(path);
        try in.files.put(gpa, path, next);
        in.noteChanged(path);
        return content;
    }

    fn hashContent(io: Io, entry: Io.Dir.Walker.Entry, stat: Fingerprint) u64 {
        var h = std.hash.Wyhash.init(0);
        if (stat.size > MAX_HASHED_FILE_BYTES) return hashMetadata(&h, stat);
        const file = entry.dir.openFile(io, entry.basename, .{}) catch return hashMetadata(&h, stat);
        defer file.close(io);
        var buffer: [64 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (offset <= MAX_HASHED_FILE_BYTES) {
            const n = file.readPositionalAll(io, &buffer, offset) catch return hashMetadata(&h, stat);
            h.update(buffer[0..n]);
            offset += n;
            if (n < buffer.len) break;
        }
        return h.final();
    }

    fn hashMetadata(h: *std.hash.Wyhash, stat: Fingerprint) u64 {
        for ([_]u64{ stat.size, @truncate(@as(u96, @bitCast(stat.mtime))), @truncate(@as(u96, @bitCast(stat.ctime))), stat.inode }) |v|
            h.update(std.mem.asBytes(&v));
        return h.final();
    }

    fn incomplete(in: *Inputs, path: []const u8) error{IncompleteInputs} {
        in.changed_len = 0;
        in.noteChanged(path);
        return error.IncompleteInputs;
    }

    fn noteChanged(in: *Inputs, path: []const u8) void {
        if (in.changed_len != 0) return;
        in.changed_len = @min(path.len, in.changed_buffer.len);
        @memcpy(in.changed_buffer[0..in.changed_len], path[0..in.changed_len]);
    }

    fn dropMissing(in: *Inputs, gpa: Allocator) void {
        var i: usize = 0;
        while (i < in.files.count()) {
            if (in.files.values()[i].generation == in.generation) {
                i += 1;
                continue;
            }
            const path = in.files.keys()[i];
            in.noteChanged(path);
            in.files.swapRemoveAt(i);
            gpa.free(path);
        }
    }
};

// Nonce and runner

/// `.loop/runner.zig` is the test runner of every resident compile step.
/// Replacing it makes the compiler look at all of its inputs again.
const runner_body =
    \\const builtin = @import("builtin");
    \\const std = @import("std");
    \\
    \\const nonce = @embedFile("nonce.txt");
    \\
    \\comptime {
    \\    if (nonce.len == 0) @compileError("empty nonce");
    \\}
    \\
    \\pub fn main(init: std.process.Init.Minimal) void {
    \\    var failed: usize = 0;
    \\    for (builtin.test_functions) |test_fn| {
    \\        std.testing.environ = init.environ;
    \\        std.testing.allocator_instance = .init(std.heap.page_allocator, .{});
    \\        std.testing.io_instance = .init(std.testing.allocator, .{
    \\            .argv0 = .init(init.args),
    \\            .environ = init.environ,
    \\        });
    \\        const result = test_fn.func();
    \\        std.testing.io_instance.deinit();
    \\        const leaks = std.testing.allocator_instance.deinit();
    \\        if (result) |_| {} else |err| if (err != error.SkipZigTest) {
    \\            std.debug.print("error: '{s}' failed: {t}\n", .{ test_fn.name, err });
    \\            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
    \\            failed += 1;
    \\            continue;
    \\        }
    \\        if (leaks != 0) {
    \\            std.debug.print("error: '{s}' leaked memory\n", .{test_fn.name});
    \\            failed += 1;
    \\        }
    \\    }
    \\    if (failed != 0) std.process.exit(1);
    \\}
    \\
;

pub const Nonce = struct {
    value: u64 = 0,

    const TEXT_BYTES = 17;
    const RUNNER_BYTES = "// rescan ".len + TEXT_BYTES + runner_body.len;

    fn text(n: Nonce) [TEXT_BYTES]u8 {
        var buffer: [TEXT_BYTES]u8 = undefined;
        _ = std.mem.print(&buffer, "{x:0>16}\n", .{n.value}) catch unreachable;
        return buffer;
    }

    fn runner(n: Nonce, buffer: *[RUNNER_BYTES]u8) []const u8 {
        return std.mem.print(buffer, "// rescan {s}{s}", .{ &n.text(), runner_body }) catch unreachable;
    }

    /// Both files are replaced atomically. The runner goes last, so a build
    /// that sees the new runner also sees the new nonce.
    pub fn publish(n: *Nonce, io: Io, loop_dir: Io.Dir) !void {
        // Different processes must not publish the same value.
        var random: [8]u8 = undefined;
        io.random(&random);
        n.value = std.mem.readInt(u64, &random, .little);
        try replaceFile(io, loop_dir, protocol.NONCE_NAME, &n.text());
        var buffer: [RUNNER_BYTES]u8 = undefined;
        try replaceFile(io, loop_dir, protocol.RUNNER_NAME, n.runner(&buffer));
    }

    pub fn isIntact(n: Nonce, io: Io, loop_dir: Io.Dir) bool {
        var nonce_buffer: [TEXT_BYTES + 1]u8 = undefined;
        const nonce_text = loop_dir.readFile(io, protocol.NONCE_NAME, &nonce_buffer) catch return false;
        if (!std.mem.eql(u8, nonce_text, &n.text())) return false;
        var expected: [RUNNER_BYTES]u8 = undefined;
        var actual: [RUNNER_BYTES + 1]u8 = undefined;
        const runner_text = loop_dir.readFile(io, protocol.RUNNER_NAME, &actual) catch return false;
        return std.mem.eql(u8, runner_text, n.runner(&expected));
    }
};

fn replaceFile(io: Io, dir: Io.Dir, name: []const u8, data: []const u8) !void {
    var buffer: [64]u8 = undefined;
    // The random part keeps concurrent writers apart.
    var random: [4]u8 = undefined;
    io.random(&random);
    const temporary = std.mem.print(&buffer, "{s}.{x}.tmp", .{ name, &random }) catch unreachable;
    errdefer dir.deleteFile(io, temporary) catch {};
    try dir.writeFile(io, .{ .sub_path = temporary, .data = data });
    try dir.rename(temporary, dir, name, io);
}

// Step planning

pub const Node = struct {
    tag: Configuration.Step.Tag,
    /// Whether a compile step keeps its compiler alive between builds.
    resident: bool = false,
    /// Whether a compile step is wired to the generated test runner.
    uses_runner: bool = false,
    deps: []const Configuration.Step.Index = &.{},
};

pub const Plan = struct {
    compile_steps: [MAX_COMPILE_STEPS]u32 = undefined,
    compile_len: usize = 0,
    /// Compiler processes that stay alive between builds.
    resident_len: usize = 0,
    /// The requested step does more than compile. A plain `zig build` runs
    /// that part once compilation succeeds.
    finish: bool = false,

    pub fn steps(plan: *const Plan) []const u32 {
        return plan.compile_steps[0..plan.compile_len];
    }
};

pub const PlanError = error{ NoCompileSteps, TooManyCompileSteps, NeedsTools, NoRunner, OutOfMemory };

/// Selects the compile steps below `root`. Steps that run programs are never
/// kept resident: their outputs retrigger the watcher without end. Every
/// compile step needs the runner, or nothing would force it to look again.
pub fn planSteps(gpa: Allocator, nodes: []const Node, root: u32) PlanError!Plan {
    var plan: Plan = .{};
    var reachable = try std.DynamicBitSetUnmanaged.initEmpty(gpa, nodes.len);
    defer reachable.deinit(gpa);
    try markReachable(gpa, nodes, &.{root}, &reachable);
    for (nodes, 0..) |node, i| {
        if (node.tag != .compile or !reachable.isSet(i)) continue;
        if (!node.uses_runner) return error.NoRunner;
        if (plan.compile_len == MAX_COMPILE_STEPS) return error.TooManyCompileSteps;
        plan.compile_steps[plan.compile_len] = @intCast(i);
        plan.compile_len += 1;
        plan.resident_len += @intFromBool(node.resident);
    }
    if (plan.compile_len == 0) return error.NoCompileSteps;

    var compiled = try std.DynamicBitSetUnmanaged.initEmpty(gpa, nodes.len);
    defer compiled.deinit(gpa);
    try markReachable(gpa, nodes, plan.steps(), &compiled);
    for (nodes, 0..) |node, i| {
        if (compiled.isSet(i)) switch (node.tag) {
            .compile, .options, .write_file, .config_header, .translate_c, .top_level => {},
            else => return error.NeedsTools,
        } else if (reachable.isSet(i) and node.tag != .top_level) {
            plan.finish = true;
        }
    }
    return plan;
}

fn markReachable(gpa: Allocator, nodes: []const Node, roots: []const u32, set: *std.DynamicBitSetUnmanaged) Allocator.Error!void {
    var worklist: std.ArrayList(u32) = .empty;
    defer worklist.deinit(gpa);
    // Each node enters the list at most once.
    try worklist.ensureTotalCapacity(gpa, nodes.len);
    for (roots) |root| {
        if (set.isSet(root)) continue;
        set.set(root);
        worklist.appendAssumeCapacity(root);
    }
    while (worklist.pop()) |i| {
        for (nodes[i].deps) |dep_index| {
            const dep = @backingInt(dep_index);
            if (set.isSet(dep)) continue;
            set.set(dep);
            worklist.appendAssumeCapacity(dep);
        }
    }
}

const LoadPlanError = PlanError || error{ UnknownStep, Unwatchable, ConfigurationTooLarge, ConfigurationUnreadable };

fn loadPlan(gpa: Allocator, io: Io, path: []const u8, step_name: []const u8) LoadPlanError!Plan {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return error.ConfigurationUnreadable;
    defer file.close(io);
    const length = file.length(io) catch return error.ConfigurationUnreadable;
    if (length > MAX_CONFIGURATION_BYTES) return error.ConfigurationTooLarge;
    const conf = Configuration.loadFile(arena, io, file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ConfigurationUnreadable,
    };
    if (conf.steps.len > MAX_CONFIGURATION_STEPS) return error.ConfigurationTooLarge;
    // Zig evaluates such a build script again for every build.
    if (conf.poisoned) return error.Unwatchable;
    const nodes = try arena.alloc(Node, conf.steps.len);
    var root: ?u32 = null;
    for (conf.steps, nodes, 0..) |*step, *node, i| {
        const tag = step.flags(&conf).tag;
        node.* = .{ .tag = tag, .deps = step.deps.slice(&conf) };
        switch (tag) {
            .compile => {
                const compile = step.extended.get(conf.extra).compile;
                node.resident = compile.flags4.incremental.toBool() orelse true;
                node.uses_runner = switch (compile.test_runner.u) {
                    .default => false,
                    .simple, .server => |runner| switch (runner.get(&conf)) {
                        .source_path => |source| source.owner == .root and
                            std.mem.eql(u8, source.sub_path.slice(&conf), protocol.LOOP_DIR ++ "/" ++ protocol.RUNNER_NAME),
                        .relative, .generated => false,
                    },
                };
            },
            .top_level => {
                if (step.owner == .root and std.mem.eql(u8, step.name.slice(&conf), step_name)) root = @intCast(i);
            },
            else => {},
        }
    }
    return planSteps(gpa, nodes, root orelse return error.UnknownStep);
}

// Child processes

fn killGroup(io: Io, child: *std.process.Child) void {
    if (child.id) |pid| posix.kill(-pid, .KILL) catch {};
    child.kill(io);
}

/// Zig can store a stale build configuration in its cache: a file imported by
/// `build.zig` that changes while the build script compiles is recorded with
/// its new content and the old result. Every later build then accepts the old
/// result. A cache key that was never used before rules that out.
///
/// `--color` is part of that key each time it occurs, but only the last one
/// has an effect, so a random series of them makes the key unique. Unlike
/// `--cache-poison=poisoned`, this keeps the watch on the build files.
fn freshConfigurationArgs(random: u32) [33][]const u8 {
    var args: [33][]const u8 = undefined;
    for (args[0..32], 0..) |*arg, bit| {
        arg.* = if (random >> @intCast(bit) & 1 == 1) "--color=on" else "--color=off";
    }
    args[32] = "--color=off";
    return args;
}

/// `argv_buffer` must have `MAX_ARGV` elements.
fn buildCommand(argv_buffer: [][]const u8, request: Request, target_buffer: []u8, extra: []const []const u8) []const []const u8 {
    var len: usize = 0;
    for ([_][]const []const u8{ &.{ request.zig_exe, "build" }, extra, request.options }) |part| {
        @memcpy(argv_buffer[len..][0..part.len], part);
        len += part.len;
    }
    if (request.target.len != 0) {
        argv_buffer[len] = std.mem.print(target_buffer, "-Dtarget={s}", .{request.target}) catch unreachable;
        len += 1;
    }
    return argv_buffer[0..len];
}

const MAX_ARGV = protocol.MAX_OPTIONS + 48;
const TARGET_BYTES = "-Dtarget=".len + protocol.MAX_OPTION_BYTES;

pub const OneShot = struct {
    outcome: enum { pass, fail, unverified, broken },
    /// Diagnostics for a failure, or the reason for `unverified` and `broken`.
    text: []const u8,
    /// Whether the build printed more than `MAX_ERROR_TEXT_BYTES`.
    truncated: bool = false,
    /// Whether `text` may contain JSON diagnostics.
    json_compact: bool = false,
};

const json_compact_flag = "--error-format=json-compact";

/// Like `runOneShotWithDeadline`, with a deadline of `ONESHOT_DEADLINE_MS`.
pub fn runOneShot(arena: Allocator, io: Io, request: Request) Allocator.Error!OneShot {
    return runOneShotWithDeadline(arena, io, request, ONESHOT_DEADLINE_MS);
}

/// Runs a plain `zig build` in the current directory. The deadline covers the
/// whole life of the process, even after it closed its standard error.
pub fn runOneShotWithDeadline(arena: Allocator, io: Io, request: Request, deadline_ms: i64) Allocator.Error!OneShot {
    return runBuild(arena, io, request, deadline_ms, &.{});
}

/// Like `runOneShotWithDeadline`, but asks for JSON diagnostics, an optional
/// compiler flag that is probed at run time. Returns null only if the toolchain
/// rejected it, which happens before it reads the build files. Any other build has run its steps,
/// so its result stands.
fn runOneShotJson(arena: Allocator, io: Io, request: Request, deadline_ms: i64) Allocator.Error!?OneShot {
    var result = try runBuild(arena, io, request, deadline_ms, &.{json_compact_flag});
    result.json_compact = true;
    switch (result.outcome) {
        .fail => if (try rejectsJson(arena, result.text)) return null,
        // Success must not contradict its own diagnostics.
        .pass => if (try compact_errors.reportsErrors(arena, result.text)) {
            result.outcome = .fail;
        } else if (result.truncated) {
            result.outcome = .unverified;
            result.text = lost_output;
        },
        .unverified, .broken => {},
    }
    return result;
}

const lost_output = "zig build succeeded, but printed too much to rule out errors";

/// Everything that stock Zig prints when it does not know the option.
const json_rejection = "info: to access the help menu: zig build -h\n" ++
    "error: unrecognized argument: " ++ json_compact_flag;

/// Compares the whole output, because a build step can print similar lines.
fn rejectsJson(arena: Allocator, text: []const u8) Allocator.Error!bool {
    // Zig reads `--color` too late for this message, so the environment can
    // still turn colors on.
    var plain: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, "\x1b[")) |at| {
        try plain.appendSlice(arena, rest[0..at]);
        const end = std.mem.findScalarPos(u8, rest, at, 'm') orelse return false;
        rest = rest[end + 1 ..];
    }
    try plain.appendSlice(arena, rest);
    return std.mem.eql(u8, std.mem.trimEnd(u8, plain.items, "\n"), json_rejection);
}

fn runBuild(arena: Allocator, io: Io, request: Request, deadline_ms: i64, extra: []const []const u8) Allocator.Error!OneShot {
    var extra_buffer: [16][]const u8 = undefined;
    var args: std.ArrayList([]const u8) = .initBuffer(&extra_buffer);
    args.appendSliceAssumeCapacity(&.{
        request.step, "--error-style", "minimal",                 "--multiline-errors", "newline", "--summary",
        "none",       "--color=off",   "--cache-poison=poisoned",
    });
    args.appendSliceAssumeCapacity(extra);
    var argv_buffer: [MAX_ARGV][]const u8 = undefined;
    var target_buffer: [TARGET_BYTES]u8 = undefined;
    const argv = buildCommand(&argv_buffer, request, &target_buffer, args.items);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| return .{
        .outcome = .broken,
        .text = try std.fmt.allocPrint(arena, "cannot run zig build: {t}", .{err}),
    };
    defer killGroup(io, &child);

    var text: std.ArrayList(u8) = .empty;
    var truncated = false;
    const deadline = nowMs(io) + deadline_ms;
    const fd = child.stderr.?.handle;
    while (true) {
        const remaining = deadline - nowMs(io);
        if (remaining <= 0) return .{ .outcome = .broken, .text = missed_deadline };
        if (!waitReadable(fd, remaining)) continue;
        var buffer: [16 * 1024]u8 = undefined;
        const n = posix.read(fd, &buffer) catch return .{ .outcome = .broken, .text = "cannot read the output of zig build" };
        if (n == 0) break;
        // Keep draining after the limit so that the build can finish.
        const keep = @min(n, MAX_ERROR_TEXT_BYTES - text.items.len);
        truncated = truncated or keep < n;
        try text.appendSlice(arena, buffer[0..keep]);
    }
    const term = waitUntil(io, &child, deadline) catch |err| return .{ .outcome = .broken, .text = switch (err) {
        error.DeadlineMissed => missed_deadline,
        error.WaitFailed => "cannot wait for zig build",
    } };
    return switch (term) {
        .exited => |code| .{ .outcome = if (code == 0) .pass else .fail, .text = text.items, .truncated = truncated },
        else => .{ .outcome = .broken, .text = try std.fmt.allocPrint(arena, "zig build {f}", .{term}) },
    };
}

const missed_deadline = "zig build missed its deadline";

/// Like `Child.wait`, but leaves a child that is still running at `deadline`
/// to the caller. Standard error must be the only open stream.
fn waitUntil(io: Io, child: *std.process.Child, deadline: i64) error{ DeadlineMissed, WaitFailed }!std.process.Child.Term {
    var step_ms: i64 = 1;
    while (true) {
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        const rc = posix.system.waitpid(child.id.?, &status, posix.W.NOHANG);
        const err = posix.errno(rc);
        if (err != .INTR and (err != .SUCCESS or rc != 0)) {
            // The process is gone, so its id must not be used again.
            child.stderr.?.close(io);
            child.stderr = null;
            child.id = null;
            return if (err == .SUCCESS) Io.Threaded.statusToTerm(@bitCast(status)) else error.WaitFailed;
        }
        const remaining = deadline - nowMs(io);
        if (remaining <= 0) return error.DeadlineMissed;
        io.sleep(.fromMilliseconds(@min(step_ms, remaining)), .awake) catch return error.DeadlineMissed;
        step_ms = @min(2 * step_ms, POLL_STEP_MS);
    }
}

fn waitReadable(fd: posix.fd_t, timeout_ms: i64) bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const n = posix.poll(&fds, @intCast(std.math.clamp(timeout_ms, 0, std.math.maxInt(i32)))) catch return false;
    return n != 0;
}

/// A `zig build --listen=-` process and what it has reported so far.
const Resident = struct {
    process: std.process.Child,
    pid: posix.pid_t,
    step_name: []const u8,
    /// The `Checker.request_key` that this process was started for.
    request_key: u64,
    config_hash: u64,
    /// The inputs before this process read any of them.
    start_hash: u64,
    watch: Watch = .unproven,
    /// Nonces published to prove the watch, and the build that answers them.
    arm_nudges: u32 = 0,
    arm_wanted: u32 = 0,
    nudged_ms: i64 = 0,
    inbox: std.ArrayList(u8) = .empty,
    phase: Phase = .configuring,
    plan: Plan = .{},
    /// Builds are strictly sequential, so ordinals identify them.
    started: u32 = 0,
    completed: u32 = 0,
    results: [MAX_COMPILE_STEPS]Result = undefined,
    /// Hash of the output paths that each step reported last.
    outputs: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    /// Diagnostics of a failed configuration.
    config_text: std.ArrayList(u8) = .empty,
    /// The last build in which a step other than a compile step failed.
    other_failure: u32 = 0,
    unsupported: []const u8 = "",

    /// The build process alone tracks files that `build.zig` imports or
    /// copies, and it loses edits made before its watch is in place.
    const Watch = enum {
        unproven,
        /// No input changed between the start and a build that was triggered
        /// through the watch, so no edit was lost and none will be.
        proven,
        /// Only valid for the inputs that the process was started with.
        failed,
    };

    const Phase = enum {
        configuring,
        building,
        /// `build.zig` does not compile or its evaluation failed.
        config_failed,
        /// Step indexes or compiler arguments are stale.
        outdated,
        /// This build graph cannot be kept resident. See `unsupported`.
        unsupported,
        dead,
    };

    const Result = struct {
        /// The last build in which this step finished.
        build: u32 = 0,
        failed: bool = false,
        text: std.ArrayList(u8) = .empty,
    };

    fn start(gpa: Allocator, io: Io, loop_dir: Io.Dir, request: Request, request_key: u64, inputs: *const Inputs) !*Resident {
        var argv_buffer: [MAX_ARGV][]const u8 = undefined;
        var target_buffer: [TARGET_BYTES]u8 = undefined;
        var random: [4]u8 = undefined;
        io.random(&random);
        const fresh = freshConfigurationArgs(std.mem.readInt(u32, &random, .little));
        const fixed = [_][]const u8{ "--listen=-", "-fincremental", "--debounce", "1" };
        const argv = buildCommand(&argv_buffer, request, &target_buffer, &(fixed ++ fresh));
        const r = try gpa.create(Resident);
        errdefer gpa.destroy(r);
        const step_name = try gpa.dupe(u8, request.step);
        errdefer gpa.free(step_name);
        const stderr = try loop_dir.createFile(io, "child.err", .{});
        defer stderr.close(io);
        const process = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .{ .file = stderr },
            .pgid = 0,
        });
        r.* = .{
            .process = process,
            .pid = process.id.?,
            .step_name = step_name,
            .request_key = request_key,
            .config_hash = inputs.config_hash,
            .start_hash = inputs.hash,
        };
        @memset(&r.results, .{});
        return r;
    }

    fn stop(r: *Resident, gpa: Allocator, io: Io) void {
        killGroup(io, &r.process);
        r.inbox.deinit(gpa);
        r.outputs.deinit(gpa);
        r.config_text.deinit(gpa);
        for (&r.results) |*result| result.text.deinit(gpa);
        gpa.free(r.step_name);
        gpa.destroy(r);
    }

    fn fd(r: *const Resident) posix.fd_t {
        return r.process.stdout.?.handle;
    }

    fn isIdle(r: *const Resident) bool {
        return r.started == r.completed;
    }

    /// Whether every compile step finished in a build that started at or
    /// after `ordinal`.
    fn allFinishedSince(r: *const Resident, ordinal: u32) bool {
        for (r.results[0..r.plan.compile_len]) |*result| if (result.build < ordinal) return false;
        return true;
    }

    /// Waits up to `timeout_ms` for output, then handles all that is there.
    fn pump(r: *Resident, gpa: Allocator, io: Io, timeout_ms: i64) Allocator.Error!void {
        var timeout = timeout_ms;
        while (r.phase == .configuring or r.phase == .building) {
            if (!waitReadable(r.fd(), timeout)) return;
            timeout = 0;
            try r.inbox.ensureUnusedCapacity(gpa, 64 * 1024);
            const n = posix.read(r.fd(), r.inbox.unusedCapacitySlice()) catch 0;
            if (n == 0) {
                r.phase = .dead;
                return;
            }
            r.inbox.items.len += n;
            try r.handleInbox(gpa, io);
        }
    }

    fn handleInbox(r: *Resident, gpa: Allocator, io: Io) Allocator.Error!void {
        var offset: usize = 0;
        while (r.phase == .configuring or r.phase == .building) {
            const rest = r.inbox.items[offset..];
            const header_len = @sizeOf(BuildServer.Header);
            if (rest.len < header_len) break;
            const tag: BuildServer.Tag = @fromBackingInt(std.mem.readInt(u32, rest[0..4], .little));
            const body_len = std.mem.readInt(u32, rest[4..8], .little);
            if (body_len > MAX_MESSAGE_BYTES) return r.giveUp("the build server sent an oversized message");
            if (rest.len - header_len < body_len) break;
            r.handleMessage(gpa, io, tag, rest[header_len..][0..body_len]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Malformed => r.giveUp("the build server sent a malformed message"),
            };
            offset += header_len + body_len;
        }
        const left = r.inbox.items.len - offset;
        @memmove(r.inbox.items[0..left], r.inbox.items[offset..]);
        r.inbox.items.len = left;
    }

    fn giveUp(r: *Resident, reason: []const u8) void {
        r.phase = .unsupported;
        r.unsupported = reason;
    }

    fn handleMessage(r: *Resident, gpa: Allocator, io: Io, tag: BuildServer.Tag, body: []const u8) error{ OutOfMemory, Malformed }!void {
        var reader: Io.Reader = .fixed(body);
        switch (tag) {
            .bsp_handshake => {
                const handshake = reader.takeStruct(BuildServer.Handshake, .little) catch return error.Malformed;
                if (handshake.version != std.zig.Server.build_system_version or
                    !handshake.flags.file_system_watch_supported)
                    r.giveUp("the build server cannot watch files");
            },
            .bsp_configuration => {
                // A second request would crash the build server while it
                // watches, so a new configuration needs a new process.
                if (r.phase != .configuring) {
                    r.phase = .outdated;
                    return;
                }
                r.plan = loadPlan(gpa, io, body, r.step_name) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unwatchable => return r.giveUp("build.zig depends on state that cannot be watched"),
                    error.UnknownStep => return r.giveUp("the build has no such step"),
                    error.NoCompileSteps => return r.giveUp("the step compiles nothing"),
                    error.TooManyCompileSteps => return r.giveUp("the step has too many compile steps"),
                    error.NoRunner => return r.giveUp("a compile step does not use " ++ protocol.LOOP_DIR ++ "/" ++ protocol.RUNNER_NAME ++ " as its test runner"),
                    error.NeedsTools => return r.giveUp("compilation depends on steps that run programs"),
                    error.ConfigurationTooLarge => return r.giveUp("the build graph is too large"),
                    error.ConfigurationUnreadable => return r.giveUp("the build configuration is unreadable"),
                };
                r.requestBuild(io) catch {
                    r.phase = .dead;
                    return;
                };
                r.phase = .building;
            },
            .bsp_configuration_failed => {
                const header = reader.takeStruct(BuildServer.ErrorBundle, .little) catch return error.Malformed;
                try renderBundle(gpa, &reader, header, &r.config_text);
                r.phase = .config_failed;
            },
            .bsp_build_started => r.started += 1,
            .bsp_build_completed => r.completed += 1,
            .bsp_step_completed => {
                const step = reader.takeStruct(BuildServer.BuildStepCompleted, .little) catch return error.Malformed;
                const diagnostics_len = @as(u64, step.error_bundle.extra_len) * 4 + step.error_bundle.string_bytes_len;
                if (diagnostics_len > reader.bufferedLen()) return error.Malformed;
                const outputs = reader.buffered()[@intCast(diagnostics_len)..];
                if (try r.outputsMoved(gpa, @backingInt(step.step_index), step.generated_files_len, outputs)) {
                    r.phase = .outdated;
                    return;
                }
                const index = std.mem.findScalar(u32, r.plan.steps(), @backingInt(step.step_index)) orelse {
                    if (step.status != .success) r.other_failure = r.started;
                    return;
                };
                const result = &r.results[index];
                result.build = r.started;
                result.failed = step.status != .success;
                result.text.clearRetainingCapacity();
                if (result.failed) try renderBundle(gpa, &reader, step.error_bundle, &result.text);
            },
            else => {},
        }
    }

    /// Resident compilers keep the arguments they were started with. When a
    /// generated file moves to a new path, they go on reading the old one.
    fn outputsMoved(r: *Resident, gpa: Allocator, step: u32, count: u32, paths: []const u8) Allocator.Error!bool {
        if (count == 0) return false;
        const hash = std.hash.Wyhash.hash(count, paths);
        const known = try r.outputs.getOrPut(gpa, step);
        defer known.value_ptr.* = hash;
        return known.found_existing and known.value_ptr.* != hash;
    }

    /// Sent exactly once per process.
    fn requestBuild(r: *Resident, io: Io) !void {
        assert(r.phase == .configuring);
        var buffer: [16 + 4 * MAX_COMPILE_STEPS]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        const steps = r.plan.steps();
        w.writeStruct(std.zig.Client.Message.Header{
            .tag = .bsp_build_steps,
            .bytes_len = @intCast(@sizeOf(std.zig.Client.Message.BuildSteps) + 4 * steps.len),
        }, .little) catch unreachable;
        w.writeStruct(std.zig.Client.Message.BuildSteps{
            .step_count = @intCast(steps.len),
            .flags = .{ .watch = true },
        }, .little) catch unreachable;
        for (steps) |step| w.writeInt(u32, step, .little) catch unreachable;
        try r.process.stdin.?.writeStreamingAll(io, w.buffered());
    }
};

fn renderBundle(gpa: Allocator, reader: *Io.Reader, header: BuildServer.ErrorBundle, out: *std.ArrayList(u8)) error{ OutOfMemory, Malformed }!void {
    if (header.extra_len == 0) return;
    if (@as(u64, header.extra_len) * 4 + header.string_bytes_len > reader.bufferedLen()) return error.Malformed;
    var bundle = std.zig.ErrorBundle.readAlloc(reader, gpa, header.extra_len, header.string_bytes_len) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    defer bundle.deinit(gpa);
    // Rendering stops at the limit. The first diagnostics matter most.
    const buffer = try gpa.alloc(u8, MAX_ERROR_TEXT_BYTES);
    defer gpa.free(buffer);
    var w: Io.Writer = .fixed(buffer);
    bundle.renderToWriter(.{}, &w) catch {};
    out.clearRetainingCapacity();
    try out.appendSlice(gpa, w.buffered());
}

// Checks

/// Produces verdicts for one worktree, which must be the current directory.
pub const Checker = struct {
    gpa: Allocator,
    io: Io,
    root: Io.Dir,
    loop_dir: Io.Dir,
    worktree: []const u8,
    /// False in a client that found no daemon: every verdict is one-shot.
    allow_resident: bool,
    inputs: Inputs = .empty,
    nonce: Nonce = .{},
    resident: ?*Resident = null,
    /// Compilers behind the last trusted verdict.
    verified: Compilers = .none,
    request_key: u64 = 0,
    zig_stamp: u64 = 0,
    /// Whether the last check ran to its end. Otherwise `request_key` and
    /// `inputs` may describe an earlier request.
    concluded: bool = false,
    deadlines: Deadlines = .{},
    zig_version_buffer: [64]u8 = undefined,
    zig_version_len: usize = 0,
    /// Set when the build graph turned out not to support a resident
    /// compiler. Holds until the configuration changes.
    disabled: ?Disabled = null,
    restarts: u32 = 0,
    last_hash: ?u64 = null,
    /// Every `zig build` rewrites files that make a watching build process in
    /// the same worktree load its configuration again.
    displaced: bool = false,
    /// Set when this toolchain does not support JSON diagnostics.
    stock_errors: bool = false,

    pub fn deinit(c: *Checker) void {
        c.stopResident();
        c.inputs.deinit(c.gpa);
        c.* = undefined;
    }

    fn stopResident(c: *Checker) void {
        if (c.resident) |r| r.stop(c.gpa, c.io);
        c.resident = null;
        c.verified = .none;
    }

    fn restartResident(c: *Checker) void {
        c.stopResident();
        c.restarts += 1;
    }

    /// Stops the resident compiler if it was started for something else.
    fn adopt(c: *Checker, arena: Allocator, request: Request) !void {
        if (c.zig_version_len == 0 or c.zig_stamp != request.zig_stamp) {
            const result = try std.process.run(arena, c.io, .{
                .argv = &.{ request.zig_exe, "version" },
                .stdout_limit = .limited(4096),
                .stderr_limit = .limited(4096),
            });
            const version = std.mem.trim(u8, result.stdout, " \r\n");
            if (!result.term.success() or version.len == 0 or version.len > c.zig_version_buffer.len)
                return error.NoZigVersion;
            @memcpy(c.zig_version_buffer[0..version.len], version);
            c.zig_version_len = version.len;
        }
        const daemon_key: protocol.DaemonKey = .{
            .worktree = c.worktree,
            .zig_version = c.zig_version_buffer[0..c.zig_version_len],
            .target = request.target,
            .options = request.options,
        };
        // A resident process accepts one build request, so the step counts.
        var h = std.hash.Wyhash.init(daemon_key.hash());
        h.update(request.step);
        h.update(std.mem.asBytes(&request.zig_stamp));
        const key = h.final();
        if (c.resident) |r| if (r.request_key != key) c.restartResident();
        if (key == c.request_key) return;
        c.request_key = key;
        if (c.zig_stamp != request.zig_stamp) c.stock_errors = false;
        c.zig_stamp = request.zig_stamp;
        c.disabled = null;
    }

    pub const Outcome = struct {
        record: VerdictRecord,
        /// Diagnostics, allocated in the arena. Empty unless the check failed.
        text: []const u8 = "",
        json_compact: bool = false,
    };

    const Disabled = struct {
        /// The state of the worktree that ruled out a resident compiler.
        hash: u64,
        scope: enum {
            /// Trying again is slow, so wait for an edit of the build files.
            config,
            /// Trying again is cheap, and the cause may be in any file that
            /// `build.zig` imports.
            any_input,
        },
        reason: []const u8,

        fn holds(d: Disabled, in: *const Inputs) bool {
            return d.hash == switch (d.scope) {
                .config => in.config_hash,
                .any_input => in.hash,
            };
        }
    };

    const Attempt = struct {
        evidence: Evidence,
        mode: protocol.Mode,
        text: []const u8 = "",
        json_compact: bool = false,
        reason: []const u8 = "",
        build_us: u64 = 0,
        run_us: u64 = 0,

        fn applyOneShot(a: *Attempt, result: OneShot) void {
            switch (result.outcome) {
                .pass => a.evidence.outcome = .pass,
                .fail => {
                    a.evidence.outcome = .fail;
                    a.text = result.text;
                    a.json_compact = result.json_compact;
                },
                .unverified => {
                    a.evidence.outcome = .unverified;
                    a.reason = result.text;
                },
                .broken => {
                    a.evidence.outcome = .none;
                    a.reason = result.text;
                },
            }
        }
    };

    pub fn check(c: *Checker, arena: Allocator, request: Request) !Outcome {
        const began = nowUs(c.io);
        var outcome = c.checkInner(arena, request) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| Outcome{ .record = .{
                .verdict = .unsettled,
                .mode = .oneshot,
                .reason = if (e == error.IncompleteInputs)
                    try std.fmt.allocPrint(arena, "cannot read all inputs: {s}", .{c.inputs.changedPath()})
                else
                    try std.fmt.allocPrint(arena, "check could not run: {t}", .{e}),
            } },
        };
        outcome.record.wall_us = nowUs(c.io) - began;
        outcome.record.restarts = c.restarts;
        c.restarts = 0;
        return outcome;
    }

    fn checkInner(c: *Checker, arena: Allocator, request: Request) !Outcome {
        c.concluded = false;
        try c.adopt(arena, request);
        try c.inputs.scan(c.gpa, c.io, c.root);
        const edited = c.last_hash == null or c.last_hash.? != c.inputs.hash;
        var number: u32 = 1;
        var was_cold = false;
        while (true) : (number += 1) {
            const before = c.inputs.hash;
            var attempt = try c.attemptOnce(arena, request);
            try c.inputs.scan(c.gpa, c.io, c.root);
            attempt.evidence.inputs_unchanged = c.inputs.hash == before;
            was_cold = was_cold or attempt.mode != .warm;
            const verdict: protocol.Verdict = switch (settle(attempt.evidence, number)) {
                .retry => continue,
                .pass => .pass,
                .fail => .fail,
                .unsettled => .unsettled,
            };
            c.last_hash = c.inputs.hash;
            c.concluded = true;
            return .{
                .record = .{
                    .verdict = verdict,
                    // A retry on a compiler that was just started is not warm.
                    .mode = if (was_cold and attempt.mode == .warm) .cold else attempt.mode,
                    .reason = if (verdict == .unsettled)
                        try c.explain(arena, attempt)
                    else
                        attempt.reason,
                    .build_us = attempt.build_us,
                    .run_us = attempt.run_us,
                    .edited = edited,
                },
                .text = if (verdict == .fail) attempt.text else "",
                .json_compact = attempt.json_compact,
            };
        }
    }

    fn explain(c: *const Checker, arena: Allocator, attempt: Attempt) Allocator.Error![]const u8 {
        const e = attempt.evidence;
        if (!e.inputs_unchanged)
            return std.fmt.allocPrint(arena, "inputs kept changing during the check: {s}", .{c.inputs.changedPath()});
        if (!e.nonce_intact) return "another process replaced files in " ++ protocol.LOOP_DIR;
        if (e.outcome == .pass or e.outcome == .fail) return "the compiler died during the check";
        return if (attempt.reason.len != 0) attempt.reason else "the check broke down";
    }

    fn attemptOnce(c: *Checker, arena: Allocator, request: Request) !Attempt {
        const began = nowUs(c.io);
        const reason = switch (try c.attemptResident(arena, request)) {
            .fallback => |reason| reason,
            .done => |done| {
                var attempt = done;
                attempt.build_us = nowUs(c.io) - began;
                const r = c.resident orelse return attempt;
                if (attempt.evidence.outcome != .pass or !attempt.evidence.compilers_alive or !r.plan.finish) return attempt;
                // Compilation is clean. Run the rest of the requested step.
                const run_began = nowUs(c.io);
                c.displaced = true;
                const result = try c.oneShot(arena, request);
                attempt.run_us = nowUs(c.io) - run_began;
                attempt.applyOneShot(result);
                attempt.evidence.nonce_intact = c.nonce.isIntact(c.io, c.loop_dir);
                return attempt;
            },
        };
        try c.nonce.publish(c.io, c.loop_dir);
        const one_shot_began = nowUs(c.io);
        const result = try c.oneShot(arena, request);
        var attempt: Attempt = .{
            .evidence = .{
                .outcome = .none,
                // The build process reports the death of its compiler.
                .compilers_alive = true,
                .nonce_intact = c.nonce.isIntact(c.io, c.loop_dir),
                .inputs_unchanged = false,
            },
            .mode = .oneshot,
            .reason = reason,
            .build_us = nowUs(c.io) - one_shot_began,
        };
        attempt.applyOneShot(result);
        return attempt;
    }

    /// Prefers JSON diagnostics until the toolchain turns out not to support
    /// them. Both builds share one deadline.
    fn oneShot(c: *Checker, arena: Allocator, request: Request) Allocator.Error!OneShot {
        const deadline = nowMs(c.io) + c.deadlines.oneshot_ms;
        if (!c.stock_errors) {
            const maybe_result = try runOneShotJson(arena, c.io, request, c.deadlines.oneshot_ms);
            if (maybe_result) |result| {
                // The option may be to blame, so the retry goes without it.
                c.stock_errors = result.outcome == .broken;
                return result;
            }
            c.stock_errors = true;
        }
        return runOneShotWithDeadline(arena, c.io, request, deadline - nowMs(c.io));
    }

    const ResidentAttempt = union(enum) {
        done: Attempt,
        /// Why a plain `zig build` has to decide.
        fallback: []const u8,
    };

    fn attemptResident(c: *Checker, arena: Allocator, request: Request) !ResidentAttempt {
        if (!c.allow_resident) return .{ .fallback = "no daemon available" };
        if (c.disabled) |disabled| {
            if (disabled.holds(&c.inputs)) return .{ .fallback = disabled.reason };
            c.disabled = null;
        }

        var before: Compilers = .none;
        if (c.resident) |r| {
            try r.pump(c.gpa, c.io, 0);
            before = .sample(c.io, r.pid);
            const usable = switch (r.phase) {
                .configuring => true,
                // Compilers are only all present between builds.
                .building => !r.isIdle() or r.completed == 0 or before.complete(r.plan.resident_len),
                .config_failed, .outdated, .dead, .unsupported => false,
            };
            const missed_edit = r.watch != .proven and r.start_hash != c.inputs.hash;
            if (!usable or missed_edit or r.config_hash != c.inputs.config_hash or c.inputs.invisible_edit) {
                c.restartResident();
                before = .none;
            }
        }

        try c.nonce.publish(c.io, c.loop_dir);
        const r = c.resident orelse r: {
            c.inputs.invisible_edit = false;
            c.resident = try .start(c.gpa, c.io, c.loop_dir, request, c.request_key, &c.inputs);
            break :r c.resident.?;
        };
        try r.pump(c.gpa, c.io, 0);
        // The build process picks the steps to run before it announces a
        // build, so the next one announced can still miss the latest edit.
        // The one after that cannot. While the watch is unproven, no input
        // has changed since the process started, and any build will do.
        const wanted = r.started + @as(u32, if (r.watch == .proven) 2 else 1);
        const cold = r.completed == 0;
        // Compilers that replaced dead ones start from nothing as well.
        const slow = cold or !before.eql(&c.verified);
        const replaced = c.verified.known and !before.eql(&c.verified);
        const mode: protocol.Mode = if (cold or replaced) .cold else .warm;
        const deadline = nowMs(c.io) + if (slow) c.deadlines.cold_ms else c.deadlines.warm_ms;
        var nudged = nowMs(c.io);
        var followed_up = false;

        while (true) {
            switch (r.phase) {
                .configuring, .building => {},
                .unsupported => {
                    c.disabled = .{ .hash = c.inputs.hash, .scope = .any_input, .reason = r.unsupported };
                    c.stopResident();
                    return .{ .fallback = c.disabled.?.reason };
                },
                // The build process loads an edited configuration again. Only a
                // failure of the first one is known to match the inputs.
                .config_failed => if (r.plan.compile_len != 0 or r.start_hash != c.inputs.hash) {
                    return .{ .done = .{
                        .evidence = c.evidence(.none, false),
                        .mode = mode,
                        .reason = "the build configuration changed",
                    } };
                } else {
                    if (r.config_text.items.len == 0) return .{ .fallback = "the configuration failed without diagnostics" };
                    return .{ .done = .{
                        .evidence = c.evidence(.fail, false),
                        .mode = mode,
                        .text = try arena.dupe(u8, r.config_text.items),
                    } };
                },
                // The next attempt starts a new process.
                .outdated, .dead => if (r.plan.compile_len == 0) {
                    c.restartResident();
                    return .{ .fallback = "the configuration failed without diagnostics" };
                } else return .{ .done = .{
                    .evidence = c.evidence(.none, false),
                    .mode = mode,
                    .reason = "the build process ended early",
                } },
            }
            // Proving the watch takes more builds, and those can stall as well.
            const now = nowMs(c.io);
            if (now >= deadline) {
                c.restartResident();
                return .{ .fallback = "the resident compiler missed its deadline" };
            }
            if (r.completed >= wanted and r.allFinishedSince(wanted)) {
                if (!before.known) {
                    // These compilers did the first build, provided that no
                    // other build has begun. More builds follow to prove the
                    // watch, and they must be done by the same compilers.
                    const builds = r.started;
                    const first: Compilers = .sample(c.io, r.pid);
                    try r.pump(c.gpa, c.io, 0);
                    if (first.complete(r.plan.resident_len) and r.started == builds and r.completed == builds) before = first;
                }
                try c.proveWatch(r);
                if (r.watch != .unproven) return c.judge(arena, r, before, wanted, mode);
                try r.pump(c.gpa, c.io, @min(POLL_STEP_MS, deadline - now));
                continue;
            }

            if (r.phase == .building and r.completed >= wanted and r.isIdle()) {
                c.restartResident();
                return .{ .fallback = "a compile step did not take part in the build" };
            }
            const next_due = !followed_up and r.started + 1 == wanted and r.watch == .proven;
            if (next_due) followed_up = true;
            if (next_due or (r.completed != 0 and r.completed < wanted and r.isIdle() and now - nudged >= RENUDGE_MS)) {
                try c.nonce.publish(c.io, c.loop_dir);
                nudged = now;
            }
            try r.pump(c.gpa, c.io, @min(POLL_STEP_MS, deadline - now));
        }
    }

    /// Advances the proof that the watch of `r` is in place. Call repeatedly
    /// until `r.watch` is settled.
    fn proveWatch(c: *Checker, r: *Resident) !void {
        if (r.watch != .unproven or r.phase != .building or r.completed == 0 or !r.isIdle()) return;
        if (r.arm_wanted != 0 and r.completed >= r.arm_wanted) {
            if (!r.allFinishedSince(r.arm_wanted)) {
                r.watch = .failed;
                return;
            }
            // The watch was complete before this build started.
            c.inputs.scan(c.gpa, c.io, c.root) catch |err| {
                r.watch = .failed;
                return err;
            };
            r.watch = if (c.inputs.hash == r.start_hash) .proven else .failed;
            return;
        }
        const now = nowMs(c.io);
        if (r.arm_wanted != 0 and now - r.nudged_ms < RENUDGE_MS) return;
        if (r.arm_nudges == MAX_ARM_NUDGES) {
            r.watch = .failed;
            return;
        }
        if (r.arm_wanted == 0) r.arm_wanted = r.started + 1;
        r.arm_nudges += 1;
        r.nudged_ms = now;
        try c.nonce.publish(c.io, c.loop_dir);
    }

    fn evidence(c: *const Checker, outcome: @FieldType(Evidence, "outcome"), compilers_alive: bool) Evidence {
        return .{
            .outcome = outcome,
            .compilers_alive = compilers_alive,
            .nonce_intact = c.nonce.isIntact(c.io, c.loop_dir),
            .inputs_unchanged = false,
        };
    }

    fn judge(c: *Checker, arena: Allocator, r: *Resident, before: Compilers, wanted: u32, mode: protocol.Mode) !ResidentAttempt {
        const builds = r.started;
        const after: Compilers = .sample(c.io, r.pid);
        if (!after.known) {
            c.disabled = .{ .hash = r.config_hash, .scope = .config, .reason = "compiler processes cannot be inspected here" };
            c.stopResident();
            return .{ .fallback = c.disabled.?.reason };
        }
        try r.pump(c.gpa, c.io, 0);
        // Alive now means alive during the build, unless a later build
        // already replaced the compiler. Known identities rule that out, and
        // so does the absence of a later build.
        const alive = after.complete(r.plan.resident_len) and
            ((before.known and before.eql(&after)) or (r.started == builds and r.completed == builds));

        var text: std.ArrayList(u8) = .empty;
        var failed = r.other_failure >= wanted;
        for (r.results[0..r.plan.compile_len]) |*result| {
            failed = failed or result.failed;
            if (result.failed) try text.appendSlice(arena, result.text.items);
        }
        if (failed and text.items.len == 0)
            return .{ .fallback = "a step failed without diagnostics" };
        if (alive) c.verified = after;
        return .{ .done = .{
            .evidence = c.evidence(if (failed) .fail else .pass, alive),
            .mode = mode,
            .text = text.items,
        } };
    }

    /// Work that must not delay the reply.
    pub fn afterReply(c: *Checker, request: Request) void {
        if (!c.allow_resident or c.disabled != null) return;
        if (c.resident) |r| {
            if (r.completed >= MAX_UPDATES or c.displaced) c.restartResident();
        }
        c.displaced = false;
        if (!c.concluded) return;
        // Have the next check find a warm compiler. A failure here shows up
        // again, with a reason, in that check.
        if (c.resident != null or c.inputs.config_hash == 0) return;
        c.nonce.publish(c.io, c.loop_dir) catch return;
        c.inputs.invisible_edit = false;
        c.resident = Resident.start(c.gpa, c.io, c.loop_dir, request, c.request_key, &c.inputs) catch null;
    }

    /// Keeps the output pipe of the resident process empty between checks.
    fn onIdle(c: *Checker) !void {
        const r = c.resident orelse return;
        try r.pump(c.gpa, c.io, 0);
        try c.proveWatch(r);
        // Nobody is asking. The next check starts over.
        if (r.completed >= MAX_UPDATES) c.restartResident();
    }
};

/// Parses diagnostics, stores details, and renders the reply text in the arena.
pub fn finishReply(arena: Allocator, io: Io, loop_dir: Io.Dir, request: Request, outcome: *Checker.Outcome) !protocol.Reply {
    var report: ?*compact_errors.Report = null;
    if (outcome.record.verdict == .fail) {
        report = try arena.create(compact_errors.Report);
        if (outcome.json_compact)
            try compact_errors.parseJsonCompact(arena, report.?, outcome.text)
        else
            compact_errors.parse(report.?, outcome.text);
        outcome.record.fp = report.?.fingerprint();
        outcome.record.errors = report.?.errors;
        outcome.record.causes = report.?.causes_len;
        // Details are a convenience and must not cost the verdict.
        compact_errors.storeDetails(io, loop_dir, report.?) catch {};
    }
    const text = switch (request.format) {
        .compact => compact_errors.renderCompact(try arena.alloc(u8, compact_errors.MAX_COMPACT_BYTES), outcome.record, report),
        .json => try compact_errors.renderJson(try arena.alloc(u8, compact_errors.MAX_JSON_BYTES), outcome.record, report),
    };
    return .{ .record = outcome.record, .text = text };
}

// Server

pub const ServeError = error{ AlreadyRunning, TooManyDaemons };

/// Opens the worktree's `.loop` directory. Its own ignore file keeps it out
/// of version control without touching the project.
pub fn openLoopDir(io: Io, root: Io.Dir) !Io.Dir {
    root.createDir(io, protocol.LOOP_DIR, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
    const dir = try root.openDir(io, protocol.LOOP_DIR, .{ .iterate = true });
    errdefer dir.close(io);
    dir.access(io, ".gitignore", .{}) catch try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*\n" });
    return dir;
}

/// One lock file per live daemon, shared by all worktrees of a user.
fn acquireSlot(io: Io) !Io.File {
    var path_buffer: [64]u8 = undefined;
    const path = std.mem.print(&path_buffer, "/tmp/zloop-{d}", .{posix.system.getuid()}) catch unreachable;
    Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => |e| return e,
    };
    var dir = try Io.Dir.openDirAbsolute(io, path, .{});
    defer dir.close(io);
    for (0..MAX_LIVE_DAEMONS) |i| {
        var name_buffer: [16]u8 = undefined;
        const name = std.mem.print(&name_buffer, "slot.{d}", .{i}) catch unreachable;
        return tryLock(io, dir, name) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => |e| return e,
        };
    }
    return error.TooManyDaemons;
}

/// Racy by nature. The daemon itself enforces the limit.
pub fn hasFreeSlot(io: Io) bool {
    const slot = acquireSlot(io) catch return false;
    slot.close(io);
    return true;
}

fn tryLock(io: Io, dir: Io.Dir, name: []const u8) !Io.File {
    return dir.createFile(io, name, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = .fromMode(0o600),
    });
}

/// Runs until idle or told to stop. The current directory must be `worktree`.
pub fn serve(gpa: Allocator, io: Io, worktree: []const u8) !void {
    var root = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var loop_dir = try openLoopDir(io, root);
    defer loop_dir.close(io);

    const lock = tryLock(io, loop_dir, protocol.LOCK_NAME) catch |err| switch (err) {
        error.WouldBlock => return error.AlreadyRunning,
        else => |e| return e,
    };
    defer lock.close(io);
    const slot = try acquireSlot(io);
    defer slot.close(io);
    detach();
    catchBrokenPipes();

    // The directory mode protects the socket until its own mode is set.
    try loop_dir.setPermissions(io, .fromMode(0o700));
    loop_dir.deleteFile(io, protocol.SOCKET_NAME) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    const address = Io.net.UnixAddress.init(protocol.SOCKET_PATH) catch unreachable;
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    defer if (ownsLock(io, root, lock)) loop_dir.deleteFile(io, protocol.SOCKET_NAME) catch {};
    try loop_dir.setFilePermissions(io, protocol.SOCKET_NAME, .fromMode(0o600), .{});

    var checker: Checker = .{
        .gpa = gpa,
        .io = io,
        .root = root,
        .loop_dir = loop_dir,
        .worktree = worktree,
        .allow_resident = true,
    };
    defer checker.deinit();

    var last_request = nowMs(io);
    while (nowMs(io) - last_request < IDLE_EXIT_MS) {
        var fds = [_]posix.pollfd{
            .{ .fd = server.socket.handle, .events = posix.POLL.IN, .revents = 0 },
            // Negative descriptors are skipped.
            .{ .fd = -1, .events = posix.POLL.IN, .revents = 0 },
        };
        if (checker.resident) |r| if (r.phase == .configuring or r.phase == .building) {
            fds[1].fd = r.fd();
        };
        const proving = if (checker.resident) |r| r.phase == .building and r.watch == .unproven and r.completed != 0 else false;
        _ = try posix.poll(&fds, @intCast(if (proving) POLL_STEP_MS else IDLE_TICK_MS));
        // Clients can no longer find a daemon whose files were deleted.
        if (!ownsLock(io, root, lock)) return;
        if (fds[1].revents != 0 or proving) checker.onIdle() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // The next check runs into the same problem and reports it.
            else => {},
        };
        if (fds[0].revents == 0) continue;
        const stream = server.accept(io) catch continue;
        const next = handleConnection(&checker, stream) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A broken peer is its own problem.
            else => .keep_running,
        };
        last_request = nowMs(io);
        if (next == .stop) return;
    }
}

fn detach() void {
    // Fails harmlessly for a daemon that already leads its session.
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.setsid();
    } else {
        _ = struct {
            extern "c" fn setsid() posix.pid_t;
        }.setsid();
    }
}

/// Writing to a peer that is gone must fail with `EPIPE`, not end the daemon.
/// Child processes would inherit an ignored signal, but not a handler.
fn catchBrokenPipes() void {
    const handler = struct {
        fn handle(_: posix.SIG) callconv(.c) void {}
    }.handle;
    posix.sigaction(.PIPE, &.{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, null);
}

fn ownsLock(io: Io, root: Io.Dir, lock: Io.File) bool {
    const mine = lock.stat(io) catch return false;
    const current = root.statFile(io, protocol.LOOP_DIR ++ "/" ++ protocol.LOCK_NAME, .{}) catch return false;
    return mine.inode == current.inode;
}

const AfterConnection = enum { keep_running, stop };

fn handleConnection(checker: *Checker, stream: Io.net.Stream) !AfterConnection {
    const io = checker.io;
    var open = true;
    defer if (open) stream.close(io);
    var arena_state: std.heap.ArenaAllocator = .init(checker.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const frame = try receiveFrame(arena, io, stream.socket.handle);
    var reader: Io.Reader = .fixed(frame);
    const request = try protocol.readFrame(Request, arena, &reader, protocol.MAX_REQUEST_BYTES);
    protocol.validateRequest(request) catch {
        // Most likely another zloop version. Make room for its daemon.
        try sendReply(arena, io, stream.socket.handle, .{
            .record = .{ .verdict = .unsettled, .mode = .oneshot },
            .text = "unsettled: the daemon rejected the request and stopped; try again\n",
        });
        return .stop;
    };
    if (request.command == .stop) {
        try sendReply(arena, io, stream.socket.handle, .{
            .record = .{ .verdict = .pass, .mode = .warm },
            .text = "stopped\n",
        });
        return .stop;
    }

    var outcome = try checker.check(arena, request);
    const reply = try finishReply(arena, io, checker.loop_dir, request, &outcome);
    const sent = sendReply(arena, io, stream.socket.handle, reply);
    stream.close(io);
    open = false;
    // Logging and restarts happen after the client has its answer.
    log.append(io, checker.loop_dir, .init(wallClockMs(io), request.session, request.command, reply.record)) catch {};
    checker.afterReply(request);
    try sent;
    return .keep_running;
}

pub fn wallClockMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

/// Reads one frame without letting a stalled peer block the daemon.
fn receiveFrame(arena: Allocator, io: Io, fd: posix.fd_t) ![]const u8 {
    const deadline = nowMs(io) + PEER_TIMEOUT_MS;
    var frame: std.ArrayList(u8) = .empty;
    var wanted: usize = 4;
    while (frame.items.len < wanted) {
        const remaining = deadline - nowMs(io);
        if (remaining <= 0) return error.PeerTimeout;
        if (!waitReadable(fd, remaining)) continue;
        try frame.ensureTotalCapacity(arena, wanted);
        const n = try posix.read(fd, frame.allocatedSlice()[frame.items.len..wanted]);
        if (n == 0) return error.EndOfStream;
        frame.items.len += n;
        if (wanted == 4 and frame.items.len == 4) {
            const len = std.mem.readInt(u32, frame.items[0..4], .little);
            if (len > protocol.MAX_REQUEST_BYTES) return error.FrameTooLong;
            wanted += len;
        }
    }
    return frame.items;
}

fn sendReply(arena: Allocator, io: Io, fd: posix.fd_t, reply: protocol.Reply) !void {
    const scratch = try arena.alloc(u8, protocol.MAX_REPLY_BYTES);
    const wire = try arena.alloc(u8, protocol.MAX_REPLY_BYTES + 4);
    var w: Io.Writer = .fixed(wire);
    try protocol.writeFrame(&w, reply, scratch);
    var rest: []const u8 = w.buffered();
    const deadline = nowMs(io) + PEER_TIMEOUT_MS;
    while (rest.len != 0) {
        const rc = posix.system.sendto(fd, rest.ptr, rest.len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0);
        switch (posix.errno(rc)) {
            .SUCCESS => rest = rest[@intCast(rc)..],
            .INTR => {},
            .AGAIN => {
                const remaining = deadline - nowMs(io);
                if (remaining <= 0) return error.PeerTimeout;
                var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
                _ = try posix.poll(&fds, @intCast(remaining));
            },
            else => return error.PeerGone,
        }
    }
}

const testing = std.testing;

test "only complete evidence settles as pass" {
    const bools = [_]bool{ false, true };
    for (bools) |nonce| for (bools) |alive| for (bools) |unchanged| for (1..MAX_ATTEMPTS + 1) |attempt| {
        const e: Evidence = .{ .outcome = .pass, .nonce_intact = nonce, .compilers_alive = alive, .inputs_unchanged = unchanged };
        const expected: Decision = if (nonce and alive and unchanged)
            .pass
        else if (attempt < MAX_ATTEMPTS) .retry else .unsettled;
        try testing.expectEqual(expected, settle(e, @intCast(attempt)));
    };
}

test "failures need current inputs and broken attempts never settle" {
    const fail: Evidence = .{ .outcome = .fail, .nonce_intact = true, .compilers_alive = false, .inputs_unchanged = true };
    try testing.expectEqual(Decision.fail, settle(fail, 1));
    var stale = fail;
    stale.inputs_unchanged = false;
    try testing.expectEqual(Decision.retry, settle(stale, 1));
    try testing.expectEqual(Decision.unsettled, settle(stale, 2));
    var broken = fail;
    broken.outcome = .none;
    try testing.expectEqual(Decision.retry, settle(broken, 1));
    try testing.expectEqual(Decision.unsettled, settle(broken, 2));
    var unverified = fail;
    unverified.outcome = .unverified;
    try testing.expectEqual(Decision.unsettled, settle(unverified, 1));
    unverified.inputs_unchanged = false;
    try testing.expectEqual(Decision.retry, settle(unverified, 1));
}

test "compiler guard notices death and replacement" {
    var before: Compilers = .{ .known = true, .alive_len = 2 };
    before.alive[0] = .{ .pid = 10, .start_time = 1 };
    before.alive[1] = .{ .pid = 11, .start_time = 1 };
    var after: Compilers = .{ .known = true, .alive_len = 2 };
    after.alive[0] = .{ .pid = 11, .start_time = 1 };
    after.alive[1] = .{ .pid = 10, .start_time = 1 };
    try testing.expect(before.eql(&after) and after.complete(2));
    after.alive[1].start_time = 2;
    try testing.expect(!before.eql(&after));
    after.alive_len = 1;
    after.dead = 1;
    try testing.expect(!after.complete(2) and !after.complete(1) and !before.eql(&after));
    try testing.expect(!Compilers.none.complete(0));
}

test "process status lines" {
    const tail = " 1 2 3 4 5 4194560 7 8 9 10 11 12 13 14 15 16 17 18 987 0 0\n";
    const exiting = " 1 2 3 4 5 4194564 7 8 9 10 11 12 13 14 15 16 17 18 987 0 0\n";
    try testing.expectEqual(@as(?u64, null), Compilers.parseLiveStartTime("42 (zig) R" ++ exiting));
    try testing.expectEqual(@as(?u64, 987), Compilers.parseLiveStartTime("42 (zig) S" ++ tail));
    try testing.expectEqual(@as(?u64, 987), Compilers.parseLiveStartTime("42 (a) Z (b) R" ++ tail));
    try testing.expectEqual(@as(?u64, null), Compilers.parseLiveStartTime("42 (zig) Z" ++ tail));
    try testing.expectEqual(@as(?u64, null), Compilers.parseLiveStartTime("42 (zig) S 1"));
}

test "a killed child shows up as dead" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "30" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    const self = std.os.linux.getpid();
    const before: Compilers = .sample(io, self);
    try testing.expect(before.complete(1));
    try posix.kill(child.id.?, .KILL);
    var after: Compilers = .sample(io, self);
    for (0..200) |_| {
        if (after.dead != 0) break;
        try io.sleep(.fromMilliseconds(5), .awake);
        after = .sample(io, self);
    }
    try testing.expectEqual(@as(usize, 1), after.dead);
    try testing.expect(!after.complete(1));
}

test "input hash follows content, not timestamps" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const gpa = testing.allocator;
    var in: Inputs = .empty;
    defer in.deinit(gpa);
    try tmp.dir.createDirPath(io, "src/deep");
    try tmp.dir.createDirPath(io, ".zig-cache");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/a.zig", .data = "one" });
    try in.scan(gpa, io, tmp.dir);
    const first = in.hash;
    const config = in.config_hash;
    try testing.expect(config != 0);

    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/a.zig", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache/x", .data = "noise" });
    try in.scan(gpa, io, tmp.dir);
    try testing.expectEqual(first, in.hash);
    try testing.expectEqualStrings("", in.changedPath());

    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/a.zig", .data = "two" });
    try in.scan(gpa, io, tmp.dir);
    try testing.expect(first != in.hash);
    try testing.expectEqual(config, in.config_hash);
    try testing.expectEqualStrings("src/deep/a.zig", in.changedPath());

    try tmp.dir.writeFile(io, .{ .sub_path = "src/new.zig", .data = "" });
    try in.scan(gpa, io, tmp.dir);
    const with_new = in.hash;
    try tmp.dir.rename("src/new.zig", tmp.dir, "src/renamed.zig", io);
    try in.scan(gpa, io, tmp.dir);
    try testing.expect(with_new != in.hash);
    try tmp.dir.deleteFile(io, "src/renamed.zig");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/deep/a.zig", .data = "one" });
    try in.scan(gpa, io, tmp.dir);
    try testing.expectEqual(first, in.hash);

    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "c" });
    try in.scan(gpa, io, tmp.dir);
    try testing.expect(config != in.config_hash);
}

test "files imported by the build script belong to the configuration" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tools");
    try tmp.dir.createDirPath(io, "src");
    const files = [_][2][]const u8{
        .{ "build.zig", "const std = @import(\"std\");\nconst a = @import(\"tools/a.zig\");\nconst p = \"src/root.zig\";" },
        .{ "tools/a.zig", "const b = @import( \"../b.zig\");\nconst self = @import(\"a.zig\");" },
        .{ "b.zig", "" },
        .{ "src/root.zig", "" },
    };
    for (files) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

    var in: Inputs = .empty;
    defer in.deinit(testing.allocator);
    try in.scan(testing.allocator, io, tmp.dir);
    const original = in.config_hash;
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data = "const x = 1;" });
    try in.scan(testing.allocator, io, tmp.dir);
    try testing.expectEqual(original, in.config_hash);
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = "const x = 1;" });
    try in.scan(testing.allocator, io, tmp.dir);
    try testing.expect(original != in.config_hash);
}

test "edits hidden behind identical metadata are detected" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const gpa = testing.allocator;
    var in: Inputs = .empty;
    defer in.deinit(gpa);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "one" });
    const stat = try tmp.dir.statFile(io, "a.zig", .{});
    try in.scan(gpa, io, tmp.dir);
    const first = in.hash;
    try testing.expect(!in.invisible_edit);
    const file = try tmp.dir.createFile(io, "a.zig", .{ .truncate = false });
    defer file.close(io);
    try file.writePositionalAll(io, "two", 0);
    try file.setTimestamps(io, .{ .modify_timestamp = .init(stat.mtime) });
    try in.scan(gpa, io, tmp.dir);
    try testing.expect(first != in.hash);
    try testing.expect(in.invisible_edit);
}

test "nonce is fresh, matches the runner, and notices interference" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var nonce: Nonce = .{};
    try testing.expect(!nonce.isIntact(io, tmp.dir));
    try nonce.publish(io, tmp.dir);
    const first = nonce;
    try testing.expect(nonce.isIntact(io, tmp.dir));
    try nonce.publish(io, tmp.dir);
    try testing.expect(first.value != nonce.value);
    try testing.expect(nonce.isIntact(io, tmp.dir));
    try testing.expect(!first.isIntact(io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = protocol.RUNNER_NAME, .data = "pub fn main() void {}" });
    try testing.expect(!nonce.isIntact(io, tmp.dir));
}

test "the embedded runner parses" {
    var buffer: [Nonce.RUNNER_BYTES:0]u8 = undefined;
    const nonce: Nonce = .{ .value = 7 };
    const len = nonce.runner(buffer[0..Nonce.RUNNER_BYTES]).len;
    try testing.expectEqual(buffer.len, len);
    buffer[len] = 0;
    var ast = try std.zig.Ast.parse(testing.allocator, &buffer, .{ .mode = .zig });
    defer ast.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ast.errors.len);
}

test "moved outputs are noticed" {
    const gpa = testing.allocator;
    var r: Resident = undefined;
    r.outputs = .empty;
    defer r.outputs.deinit(gpa);
    try testing.expect(!try r.outputsMoved(gpa, 1, 1, "o/a/gen.zig"));
    try testing.expect(!try r.outputsMoved(gpa, 1, 1, "o/a/gen.zig"));
    try testing.expect(!try r.outputsMoved(gpa, 2, 1, "o/b/gen.zig"));
    // A failed step reports nothing, which says nothing about its outputs.
    try testing.expect(!try r.outputsMoved(gpa, 1, 0, ""));
    try testing.expect(try r.outputsMoved(gpa, 1, 1, "o/b/gen.zig"));
}

fn testDeps(comptime deps: []const u32) []const Configuration.Step.Index {
    return @ptrCast(deps);
}

test "plans keep only compile steps resident" {
    const gpa = testing.allocator;
    const compile_only = [_]Node{
        .{ .tag = .top_level, .deps = testDeps(&.{ 1, 2 }) },
        .{ .tag = .compile, .uses_runner = true, .resident = true, .deps = testDeps(&.{3}) },
        .{ .tag = .compile, .uses_runner = true, .deps = testDeps(&.{3}) },
        .{ .tag = .options },
        .{ .tag = .run },
    };
    const plan = try planSteps(gpa, &compile_only, 0);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, plan.steps());
    try testing.expectEqual(@as(usize, 1), plan.resident_len);
    try testing.expect(!plan.finish);

    const with_run = [_]Node{
        .{ .tag = .top_level, .deps = testDeps(&.{1}) },
        .{ .tag = .run, .deps = testDeps(&.{2}) },
        .{ .tag = .compile, .uses_runner = true, .resident = true },
    };
    try testing.expect((try planSteps(gpa, &with_run, 0)).finish);

    const generated = [_]Node{
        .{ .tag = .top_level, .deps = testDeps(&.{1}) },
        .{ .tag = .compile, .uses_runner = true, .deps = testDeps(&.{2}) },
        .{ .tag = .run },
    };
    try testing.expectError(error.NeedsTools, planSteps(gpa, &generated, 0));
    const unwired = [_]Node{ .{ .tag = .top_level, .deps = testDeps(&.{1}) }, .{ .tag = .compile } };
    try testing.expectError(error.NoRunner, planSteps(gpa, &unwired, 0));
    try testing.expectError(error.NoCompileSteps, planSteps(gpa, &.{.{ .tag = .top_level }}, 0));
    const many: [MAX_COMPILE_STEPS + 1]Node = @splat(.{ .tag = .compile, .uses_runner = true, .deps = testDeps(&.{0}) });
    const all = comptime blk: {
        var deps: [MAX_COMPILE_STEPS]u32 = undefined;
        for (&deps, 1..) |*dep, i| dep.* = i;
        break :blk deps;
    };
    var too_many = many;
    too_many[0].deps = testDeps(&all);
    try testing.expectError(error.TooManyCompileSteps, planSteps(gpa, &too_many, 0));
}

test "fresh configuration arguments differ and end with the real color" {
    const a = freshConfigurationArgs(0b01);
    const b = freshConfigurationArgs(0b10);
    try testing.expectEqualStrings("--color=on", a[0]);
    try testing.expectEqualStrings("--color=off", b[0]);
    try testing.expectEqualStrings("--color=on", b[1]);
    try testing.expectEqualStrings("--color=off", freshConfigurationArgs(std.math.maxInt(u32))[32]);
}

test "commands carry the step, options, and target" {
    var argv: [MAX_ARGV][]const u8 = undefined;
    var target: [TARGET_BYTES]u8 = undefined;
    const command = buildCommand(&argv, .{
        .command = .check,
        .zig_exe = "/z",
        .target = "wasm32-wasi",
        .options = &.{"-Da=b"},
    }, &target, &.{"check"});
    const expected = [_][]const u8{ "/z", "build", "check", "-Da=b", "-Dtarget=wasm32-wasi" };
    try testing.expectEqual(expected.len, command.len);
    for (expected, command) |e, a| try testing.expectEqualStrings(e, a);
}

/// A worktree with a stand-in for `zig`. Scripts live in `.loop`, which is
/// not an input.
const MockWorktree = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    checker: Checker,

    /// Leaves `mock` in place, because the checker must not move.
    fn init(mock: *MockWorktree) !void {
        mock.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer mock.tmp.cleanup();
        mock.arena_state = .init(testing.allocator);
        errdefer mock.arena_state.deinit();
        try mock.tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig", .data = "" });
        mock.checker = .{
            .gpa = testing.allocator,
            .io = testing.io,
            .root = mock.tmp.dir,
            .loop_dir = try openLoopDir(testing.io, mock.tmp.dir),
            .worktree = "/mock",
            .allow_resident = false,
        };
    }

    fn deinit(mock: *MockWorktree) void {
        const loop_dir = mock.checker.loop_dir;
        mock.checker.deinit();
        loop_dir.close(testing.io);
        mock.arena_state.deinit();
        mock.tmp.cleanup();
    }

    /// Returns the absolute path of a script that runs in `.loop`.
    fn script(mock: *MockWorktree, name: []const u8, body: []const u8) ![]const u8 {
        const arena = mock.arena_state.allocator();
        const dir = try mock.checker.loop_dir.realPathFileAlloc(testing.io, ".", arena);
        try mock.checker.loop_dir.writeFile(testing.io, .{
            .sub_path = name,
            .data = try std.fmt.allocPrint(arena, "#!/bin/sh\ncd '{s}' || exit 99\n{s}", .{ dir, body }),
            .flags = .{ .permissions = .fromMode(0o755) },
        });
        return std.fs.path.join(arena, &.{ dir, name });
    }

    /// Whether the process whose id was written to `name` ends soon.
    fn isGone(mock: *MockWorktree, name: []const u8) !bool {
        const io = testing.io;
        var buffer: [32]u8 = undefined;
        const text = try mock.checker.loop_dir.readFile(io, name, &buffer);
        const pid = try std.fmt.parseUnsigned(posix.pid_t, std.mem.trim(u8, text, "\n"), 10);
        var path_buffer: [64]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "/proc/{d}/stat", .{pid});
        for (0..400) |_| {
            var stat_buffer: [1024]u8 = undefined;
            const stat = Compilers.readProcFile(io, Io.Dir.cwd(), path, &stat_buffer) catch return true;
            if (Compilers.parseLiveStartTime(stat) == null) return true;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        return false;
    }
};

fn writeServerMessage(w: *Io.Writer, tag: BuildServer.Tag, body: []const u8) !void {
    try w.writeStruct(BuildServer.Header{ .tag = tag, .bytes_len = @intCast(body.len) }, .little);
    try w.writeAll(body);
}

test "a stalled watch proof ends at the deadline" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const c = &mock.checker;
    c.allow_resident = true;
    c.deadlines.cold_ms = 1000;

    var body_buffer: [64]u8 = undefined;
    var body: Io.Writer = .fixed(&body_buffer);
    try body.writeStruct(BuildServer.BuildStepCompleted{
        .step_index = @fromBackingInt(0),
        .status = .success,
        .error_bundle = .{ .extra_len = 0, .string_bytes_len = 0 },
        .generated_files_len = 0,
    }, .little);
    var wire_buffer: [256]u8 = undefined;
    var wire: Io.Writer = .fixed(&wire_buffer);
    try writeServerMessage(&wire, .bsp_build_started, "");
    try c.loop_dir.writeFile(io, .{ .sub_path = "started.bin", .data = wire.buffered() });
    try writeServerMessage(&wire, .bsp_step_completed, body.buffered());
    try writeServerMessage(&wire, .bsp_build_completed, "");
    try c.loop_dir.writeFile(io, .{ .sub_path = "build.bin", .data = wire.buffered() });
    const server = try mock.script("server",
        \\while [ ! -f runner.zig ]; do sleep 0.01; done
        \\first=$(cat nonce.txt)
        \\cat build.bin
        \\while [ "$(cat nonce.txt)" = "$first" ]; do sleep 0.01; done
        \\cat started.bin
        \\sleep 60 &
        \\echo $! > stalled.pid
        \\wait
        \\
    );
    const request: Request = .{ .command = .check, .zig_exe = try mock.script("zig", "echo 0.17.1\n"), .zig_stamp = 1 };

    // The mock skips the configuration, so the process is set up by hand.
    const arena = mock.arena_state.allocator();
    try c.adopt(arena, request);
    try c.inputs.scan(gpa, io, c.root);
    const process = try std.process.spawn(io, .{ .argv = &.{server}, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore, .pgid = 0 });
    const r = try gpa.create(Resident);
    r.* = .{
        .process = process,
        .pid = process.id.?,
        .step_name = try gpa.dupe(u8, request.step),
        .request_key = c.request_key,
        .config_hash = c.inputs.config_hash,
        .start_hash = c.inputs.hash,
        .phase = .building,
        .plan = .{ .compile_len = 1, .resident_len = 1 },
    };
    @memset(&r.results, .{});
    r.plan.compile_steps[0] = 0;
    c.resident = r;

    const outcome = try c.check(arena, request);
    try testing.expectEqualStrings("the resident compiler missed its deadline", outcome.record.reason);
    try testing.expectEqual(protocol.Mode.oneshot, outcome.record.mode);
    try testing.expectEqual(protocol.Verdict.pass, outcome.record.verdict);
    try testing.expectEqual(@as(u32, 1), outcome.record.restarts);
    try testing.expect(outcome.record.wall_us < 20 * std.time.us_per_s);
    try testing.expect(c.resident == null);
    // The pid file proves that the second build had started.
    try testing.expect(try mock.isGone("stalled.pid"));
}

test "a one-shot build that closed stderr still has a deadline" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const c = &mock.checker;
    const arena = mock.arena_state.allocator();
    const zig = try mock.script("zig",
        \\[ "$1" = version ] && { echo 0.17.1; exit 0; }
        \\exec 2>&-
        \\[ "$2" = late ] && { sleep 0.1; exit 3; }
        \\sleep 60 &
        \\echo $! > sleeper.pid
        \\wait
        \\
    );
    // An exit after the end of the stream still counts. This call also pins
    // the public signature with three arguments.
    const late = try runOneShot(arena, testing.io, .{ .command = .check, .zig_exe = zig, .step = "late" });
    try testing.expect(late.outcome == .fail);

    c.deadlines.oneshot_ms = 500;
    const outcome = try c.check(arena, .{ .command = .check, .zig_exe = zig, .zig_stamp = 1 });
    try testing.expectEqual(protocol.Verdict.unsettled, outcome.record.verdict);
    try testing.expectEqualStrings(missed_deadline, outcome.record.reason);
    try testing.expect(outcome.record.wall_us >= MAX_ATTEMPTS * 500 * std.time.us_per_ms);
    try testing.expect(outcome.record.wall_us < 20 * std.time.us_per_s);
    try testing.expect(try mock.isGone("sleeper.pid"));
}

test "a rejected toolchain is never warmed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const c = &mock.checker;
    c.allow_resident = true;
    const arena = mock.arena_state.allocator();
    const a: Request = .{
        .command = .check,
        .step = "step-a",
        .options = &.{"-Dname=a"},
        .zig_stamp = 1,
        .zig_exe = try mock.script("zig-a", "[ \"$1\" = version ] && { echo 0.17.1; exit 0; }\necho \"a $*\" >> calls\n"),
    };
    const b: Request = .{
        .command = .check,
        .step = "step-b",
        .options = &.{"-Dname=b"},
        .zig_stamp = 2,
        .zig_exe = try mock.script("zig-b", "[ \"$1\" = version ] && exit 1\necho \"b $*\" >> calls\n"),
    };
    try testing.expectEqual(protocol.Verdict.pass, (try c.check(arena, a)).record.verdict);
    c.afterReply(a);
    try testing.expectEqualStrings("step-a", c.resident.?.step_name);
    // What `onIdle` does after too many updates.
    c.restartResident();

    try testing.expectEqual(protocol.Verdict.unsettled, (try c.check(arena, b)).record.verdict);
    c.afterReply(b);
    try testing.expect(c.resident == null);

    try c.loop_dir.deleteFile(io, "calls");
    try testing.expectEqual(protocol.Verdict.pass, (try c.check(arena, a)).record.verdict);
    c.afterReply(a);
    try testing.expectEqualStrings("step-a", c.resident.?.step_name);
    try testing.expectEqual(c.request_key, c.resident.?.request_key);
    const calls = try c.loop_dir.readFileAlloc(io, "calls", arena, .limited(64 * 1024));
    try testing.expect(std.mem.find(u8, calls, "a build step-a ") != null);
    var lines = std.mem.tokenizeScalar(u8, calls, '\n');
    while (lines.next()) |line| {
        try testing.expect(std.mem.startsWith(u8, line, "a build "));
        try testing.expect(std.mem.find(u8, line, "-Dname=a") != null);
    }

    // A resident of another configuration is not reused, whatever the last
    // adopted key says.
    c.resident.?.request_key +%= 1;
    try c.adopt(arena, a);
    try testing.expect(c.resident == null);
}

test "inputs that cannot be listed never settle as pass" {
    // Permissions do not stop root.
    if (posix.system.getuid() == 0) return error.SkipZigTest;
    const io = testing.io;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const c = &mock.checker;
    const arena = mock.arena_state.allocator();
    const request: Request = .{ .command = .check, .zig_exe = try mock.script("zig", "echo 0.17.1\n"), .zig_stamp = 1 };
    try c.root.createDirPath(io, "src/hidden");
    try c.root.writeFile(io, .{ .sub_path = "src/hidden/a.zig", .data = "one" });
    try testing.expectEqual(protocol.Verdict.pass, (try c.check(arena, request)).record.verdict);

    {
        try c.root.setFilePermissions(io, "src/hidden", .fromMode(0o111), .{});
        defer c.root.setFilePermissions(io, "src/hidden", .fromMode(0o755), .{}) catch {};
        // The compiler could still open the file by name.
        try c.root.access(io, "src/hidden/a.zig", .{ .read = true });
        try testing.expectError(error.IncompleteInputs, c.inputs.scan(testing.allocator, io, c.root));
        const outcome = try c.check(arena, request);
        try testing.expectEqual(protocol.Verdict.unsettled, outcome.record.verdict);
        try testing.expectEqualStrings("cannot read all inputs: src/hidden", outcome.record.reason);

        // Listable, but nothing in it can be inspected.
        try c.root.setFilePermissions(io, "src/hidden", .fromMode(0o444), .{});
        try testing.expectError(error.IncompleteInputs, c.inputs.scan(testing.allocator, io, c.root));
        try testing.expectEqualStrings("src/hidden/a.zig", c.inputs.changedPath());
    }
    // A link that leads nowhere is not a source.
    try c.root.symLink(io, "missing", "src/dangling.zig", .{});
    try testing.expectEqual(protocol.Verdict.pass, (try c.check(arena, request)).record.verdict);
}

/// `Io.Threaded` handles the signal as well, which would hide a mistake here.
fn restoreDefaultSigpipe(old: *posix.Sigaction) void {
    posix.sigaction(.PIPE, &.{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, old);
}

test "a reply to a closed peer raises no signal" {
    var old: posix.Sigaction = undefined;
    restoreDefaultSigpipe(&old);
    defer posix.sigaction(.PIPE, &old, null);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds)));
    defer _ = posix.system.close(fds[0]);
    _ = posix.system.close(fds[1]);
    try testing.expectError(error.PeerGone, sendReply(arena_state.allocator(), testing.io, fds[0], .{
        .record = .{ .verdict = .pass, .mode = .warm },
        .text = "",
    }));
}

fn connectAndSend(arena: Allocator, io: Io, request: Request) !Io.net.Stream {
    const address = try Io.net.UnixAddress.init(protocol.SOCKET_PATH);
    const stream = try address.connect(io);
    errdefer stream.close(io);
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try protocol.writeFrame(&writer.interface, request, try arena.alloc(u8, protocol.MAX_REQUEST_BYTES));
    return stream;
}

fn exchange(arena: Allocator, io: Io, request: Request) !protocol.Reply {
    const stream = try connectAndSend(arena, io, request);
    defer stream.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    return protocol.readFrame(protocol.Reply, arena, &reader.interface, protocol.MAX_REPLY_BYTES);
}

test "the daemon survives a client that disconnects early" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const arena = mock.arena_state.allocator();
    // The build outlasts the first client. There is no resident to talk to.
    const request: Request = .{ .command = .check, .zig_stamp = 1, .zig_exe = try mock.script("zig",
        \\[ "$1" = version ] && { echo 0.17.1; exit 0; }
        \\[ "$2" = --listen=- ] && exit 1
        \\while [ ! -f closed ]; do sleep 0.01; done
        \\
    ) };

    var old_action: posix.Sigaction = undefined;
    restoreDefaultSigpipe(&old_action);
    defer posix.sigaction(.PIPE, &old_action, null);
    // The socket path is relative to the worktree.
    var old_dir = try Io.Dir.cwd().openDir(io, ".", .{});
    defer old_dir.close(io);
    try std.process.setCurrentDir(io, mock.tmp.dir);
    defer std.process.setCurrentDir(io, old_dir) catch {};

    const Server = struct {
        result: anyerror!void = {},
        done: std.atomic.Value(bool) = .init(false),

        fn run(server: *@This()) void {
            server.result = serve(testing.allocator, testing.io, "/mock");
            server.done.store(true, .release);
        }
    };
    var server: Server = .{};
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    {
        defer thread.join();
        // Ends the daemon on failure, too.
        defer if (exchange(arena, io, .{ .command = .stop })) |_| {} else |_| {};
        const stream = for (0..1000) |_| {
            if (server.done.load(.acquire)) break null;
            if (connectAndSend(arena, io, request)) |stream| break stream else |_| {}
            try io.sleep(.fromMilliseconds(5), .awake);
        } else return error.DaemonDidNotStart;
        if (stream) |s| {
            s.close(io);
            try mock.checker.loop_dir.writeFile(io, .{ .sub_path = "closed", .data = "" });
            const reply = try exchange(arena, io, request);
            try testing.expectEqual(protocol.Verdict.pass, reply.record.verdict);
            try testing.expect(!server.done.load(.acquire));
        }
    }
    server.result catch |err| switch (err) {
        // Other worktrees of this user occupy every slot.
        error.TooManyDaemons => return error.SkipZigTest,
        else => |e| return e,
    };
}

test "stock zig rejects compact json once and then keeps its own format" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const c = &mock.checker;
    const arena = mock.arena_state.allocator();
    // The messages of stock Zig 0.17.1.
    const zig = try mock.script("zig",
        \\[ "$1" = version ] && { echo 0.17.1; exit 0; }
        \\echo "$*" >> calls
        \\case "$*" in *--error-format*)
        \\  echo "info: to access the help menu: zig build -h" >&2
        \\  echo "error: unrecognized argument: --error-format=json-compact" >&2
        \\  exit 1;;
        \\esac
        \\[ -f broken ] || exit 0
        \\echo "a.zig:1:2: error: bad" >&2
        \\exit 1
        \\
    );
    var request: Request = .{ .command = .check, .zig_exe = zig, .zig_stamp = 1 };
    try testing.expectEqual(protocol.Verdict.pass, (try c.check(arena, request)).record.verdict);
    try c.loop_dir.writeFile(io, .{ .sub_path = "broken", .data = "" });
    var outcome = try c.check(arena, request);
    try testing.expectEqual(protocol.Verdict.fail, outcome.record.verdict);
    const reply = try finishReply(arena, io, c.loop_dir, request, &outcome);
    try testing.expect(std.mem.find(u8, reply.text, "error-format") == null);
    try testing.expect(std.mem.find(u8, reply.text, "a.zig:1:2") != null);
    const calls = try c.loop_dir.readFileAlloc(io, "calls", arena, .limited(64 * 1024));
    try testing.expectEqual(@as(usize, 3), std.mem.countScalar(u8, calls, '\n'));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, calls, json_compact_flag));

    // Another toolchain is asked again.
    request.zig_stamp = 2;
    _ = try c.check(arena, request);
    const more = try c.loop_dir.readFileAlloc(io, "calls", arena, .limited(64 * 1024));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, more, json_compact_flag));
}

test "compact json diagnostics reach the reply" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const c = &mock.checker;
    const arena = mock.arena_state.allocator();
    const request: Request = .{ .command = .check, .zig_stamp = 1, .zig_exe = try mock.script("zig",
        \\[ "$1" = version ] && { echo 0.17.1; exit 0; }
        \\case "$*" in *--error-format=json-compact*) ;; *) exit 0;; esac
        \\echo '{"errors":[{"file":"main.zig","line":6,"col":12,"code":"arg_count","cause":"expected 2 argument(s), found 1","locs":[[6,12],[9,12]]}]}' >&2
        \\echo "error: process exited with code 1" >&2
        \\exit 1
        \\
    ) };
    for (0..2) |_| {
        var outcome = try c.check(arena, request);
        const reply = try finishReply(arena, io, c.loop_dir, request, &outcome);
        try testing.expectEqual(protocol.Verdict.fail, reply.record.verdict);
        try testing.expectEqual(@as(u32, 2), reply.record.errors);
        try testing.expect(std.mem.find(u8, reply.text, "x2 expected 2 argument(s), found 1\n  main.zig:6:12 9:12\n") != null);
    }
}

/// Checks once with a stand-in for `zig` that runs `flagged` when it is asked
/// for JSON diagnostics and `plain` otherwise. Each build adds a line to `calls`.
fn checkJsonMock(mock: *MockWorktree, flagged: []const u8, plain: []const u8) !Checker.Outcome {
    const arena = mock.arena_state.allocator();
    const zig = try mock.script("zig", try std.fmt.allocPrint(arena,
        \\[ "$1" = version ] && {{ echo 0.17.1; exit 0; }}
        \\echo "$*" >> calls
        \\case "$*" in *--error-format*)
        \\  {s}
        \\  ;;
        \\esac
        \\{s}
        \\
    , .{ flagged, plain }));
    return mock.checker.check(arena, .{ .command = .check, .zig_exe = zig, .zig_stamp = 1 });
}

fn expectCalls(mock: *MockWorktree, expected: usize) !void {
    const calls = try mock.checker.loop_dir.readFileAlloc(testing.io, "calls", mock.arena_state.allocator(), .limited(64 * 1024));
    try testing.expectEqual(expected, std.mem.countScalar(u8, calls, '\n'));
}

test "a crash with compact json defers to the stock format" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const outcome = try checkJsonMock(&mock, "kill -SEGV $$", "echo 'a.zig:1:2: error: from stock' >&2; exit 1");
    try testing.expectEqual(protocol.Verdict.fail, outcome.record.verdict);
    try testing.expect(!outcome.json_compact);
    try testing.expect(std.mem.find(u8, outcome.text, "from stock") != null);
    try testing.expect(mock.checker.stock_errors);
}

test "success that contradicts its json diagnostics fails" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const cases = [_][]const u8{
        "echo '{\"errors\":[{\"file\":\"a.zig\",\"line\":1,\"col\":1,\"cause\":\"m\"}]}' >&2; exit 0",
        "echo '{\"errors\":[{\"file' >&2; exit 0",
    };
    for (cases) |flagged| {
        var mock: MockWorktree = undefined;
        try mock.init();
        defer mock.deinit();
        var outcome = try checkJsonMock(&mock, flagged, "exit 0");
        try testing.expectEqual(protocol.Verdict.fail, outcome.record.verdict);
        const reply = try finishReply(mock.arena_state.allocator(), testing.io, mock.checker.loop_dir, .{ .command = .check }, &outcome);
        try testing.expectEqual(@as(u32, 1), reply.record.errors);
        try testing.expect(std.mem.find(u8, reply.text, "a.zig:1:1") != null or std.mem.find(u8, reply.text, "{\"errors\"") != null);
        try testing.expect(!mock.checker.stock_errors);
        try expectCalls(&mock, 1);
    }
}

test "a failed step is not repeated in search of another format" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const cases = [_][]const u8{
        "",
        "echo 'error: the tool does not know --error-format' >&2",
        // A nested build with stock Zig, reported by the outer one.
        "printf 'info: to access the help menu: zig build -h\\nerror: unrecognized argument: --error-format=json-compact\\nerror: process exited with code 1\\n' >&2",
    };
    for (cases) |print| {
        var mock: MockWorktree = undefined;
        try mock.init();
        defer mock.deinit();
        const step = try std.fmt.allocPrint(mock.arena_state.allocator(),
            \\echo run >> counter
            \\[ "$(wc -l < counter)" -gt 1 ] && exit 0
            \\{s}
            \\exit 1
        , .{print});
        var outcome = try checkJsonMock(&mock, "", step);
        try testing.expectEqual(protocol.Verdict.fail, outcome.record.verdict);
        try testing.expect(!mock.checker.stock_errors);
        try expectCalls(&mock, 1);
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings("run\n", try mock.checker.loop_dir.readFile(testing.io, "counter", &buffer));
        const reply = try finishReply(mock.arena_state.allocator(), testing.io, mock.checker.loop_dir, .{ .command = .check }, &outcome);
        try testing.expect(reply.record.errors != 0);
    }
}

test "a colored rejection still selects the stock format" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    // The output of Zig 0.17.1 with `CLICOLOR_FORCE=1`.
    const outcome = try checkJsonMock(&mock,
        \\printf '\033[32m\033[1minfo\033[0m\033[2m\033[1m: \033[0mto access the help menu: zig build -h\n' >&2
        \\printf '\033[31m\033[1merror\033[0m\033[2m\033[1m: \033[0munrecognized argument: --error-format=json-compact\n' >&2
        \\exit 1
    , "exit 0");
    try testing.expectEqual(protocol.Verdict.pass, outcome.record.verdict);
    try testing.expect(mock.checker.stock_errors);
    try expectCalls(&mock, 2);
}

test "success with a cut off json diagnostic does not pass" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const flagged = [_][]const u8{
        "printf '{\"errors' >&2; exit 0",
        "echo '{\"errors' >&2; exit 0",
        "printf '{' >&2; exit 0",
    };
    const plain = [_][]const u8{ "echo 'a.zig:1:2: error: real' >&2; exit 1", "exit 0" };
    for (flagged) |f| for (plain) |p| {
        var mock: MockWorktree = undefined;
        try mock.init();
        defer mock.deinit();
        const outcome = try checkJsonMock(&mock, f, p);
        try testing.expectEqual(protocol.Verdict.fail, outcome.record.verdict);
        try testing.expect(std.mem.startsWith(u8, outcome.text, "{"));
        try expectCalls(&mock, 1);
    };
}

test "success with unrelated multiline json passes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var mock: MockWorktree = undefined;
    try mock.init();
    defer mock.deinit();
    const outcome = try checkJsonMock(&mock, "printf '{\"errors_total\": [\\n0\\n]}\\n' >&2; exit 0", "exit 1");
    try testing.expectEqual(protocol.Verdict.pass, outcome.record.verdict);
    try testing.expect(!mock.checker.stock_errors);
    try expectCalls(&mock, 1);
}

test "success with output beyond the capture limit does not pass" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const json = "{\"errors\":[{\"file\":\"a.zig\",\"line\":1,\"col\":1,\"cause\":\"m\"}]}";
    const Case = struct { padding: usize, verdict: protocol.Verdict };
    for ([_]Case{
        // The limit cuts the diagnostic after `{"errors`, or hides all of it.
        .{ .padding = MAX_ERROR_TEXT_BYTES - "\n{\"errors".len, .verdict = .fail },
        .{ .padding = MAX_ERROR_TEXT_BYTES, .verdict = .unsettled },
    }) |case| {
        var mock: MockWorktree = undefined;
        try mock.init();
        defer mock.deinit();
        const flagged = try std.fmt.allocPrint(
            mock.arena_state.allocator(),
            "head -c {d} /dev/zero | tr '\\0' x >&2; printf '\\n%s\\n' '{s}' >&2; exit 0",
            .{ case.padding, json },
        );
        const outcome = try checkJsonMock(&mock, flagged, "exit 0");
        try testing.expectEqual(case.verdict, outcome.record.verdict);
        if (case.verdict == .unsettled) try testing.expectEqualStrings(lost_output, outcome.record.reason);
        try expectCalls(&mock, 1);
    }
}
