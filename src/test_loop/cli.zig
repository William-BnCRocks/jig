//! `ztest` command line: skip test commands whose inputs already passed, list
//! tests, run one test, and check that tests catch mutations of changed lines.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cache = @import("cache.zig");
const compiler_ns = @import("compiler.zig");
const failure_record = @import("failure_record.zig");
const runner = @import("runner.zig");
const witness = @import("witness.zig");
const Format = failure_record.Format;

pub const MAX_ARGS: usize = 256;
pub const MAX_RANGE_ARGS: usize = 64;
/// Most parent directories searched for a `build.zig`.
const MAX_ANCESTORS: usize = 64;
/// The project, the working directory, and the parents of all outputs.
const MAX_WATCHED: usize = cache.MAX_ROOTS + 2;
/// Reads of the event queue after a command, which hold far more events than
/// the kernel queues by default.
const MAX_WATCH_READS: usize = 1024;

const usage =
    \\usage:
    \\  ztest cached [--input <path>]... [--output <path>]... [--force] -- <test-cmd...>
    \\  ztest list --runner <test-binary>
    \\  ztest run-one --index <n> --runner <test-binary>
    \\                [--seed <n>] [--timeout-ms <n>] [--format text|json]
    \\  ztest witness (--range <file:start-end>... | --diff <file|->) --cmd <test-cmd>
    \\                [--max-mutants <n>] [--timeout-ms <n>] [--format text|json]
    \\
    \\cached runs <test-cmd> unless it already passed with the same command line,
    \\environment, tools, and project files, by content.
    \\  --input   also hash this file or directory outside of the project
    \\  --output  do not hash this path: the command writes it
    \\  --force   run even if a pass is recorded
    \\
    \\exit status:
    \\  cached exits like <test-cmd>, or with 0 when it is skipped. Otherwise:
    \\  0  success; for witness, no mutant survived or timed out, and at least one
    \\     was killed unless there was nothing to mutate
    \\  1  test failure; for witness, a mutant survived or timed out, or none of
    \\     the tested mutants was killed
    \\  2  error, including a test command that fails before any mutation or
    \\     cannot be executed (exit 126 or 127) or ends abnormally
    \\
;

const exit_ok: u8 = 0;
const exit_failed: u8 = 1;
const exit_error: u8 = 2;

const RunOne = struct { options: runner.Options, index: u32, format: Format };

const Witness = struct {
    range_storage: [MAX_RANGE_ARGS]witness.LineRange,
    range_count: usize,
    diff: ?[]const u8,
    command: []const u8,
    max_mutations: u32,
    timeout_ms: u32,
    format: Format,
};

const Cached = struct {
    path_storage: [cache.MAX_ROOTS]Path = undefined,
    path_count: usize = 0,
    force: bool = false,
    argv: []const [:0]const u8 = &.{},

    const Path = struct { text: []const u8, is_output: bool };
};

const Command = union(enum) {
    help,
    cached: Cached,
    list: runner.Options,
    run_one: RunOne,
    witness: Witness,
};

const ParseError = error{
    MissingCommand,
    UnknownCommand,
    UnknownOption,
    MissingValue,
    InvalidValue,
    MissingOption,
    ConflictingOptions,
    TooManyArguments,
};

const Flag = enum {
    @"--runner",
    @"--index",
    @"--seed",
    @"--timeout-ms",
    @"--format",
    @"--range",
    @"--diff",
    @"--cmd",
    @"--max-mutants",
};

fn allowed(verb: []const u8) ?[]const Flag {
    if (std.mem.eql(u8, verb, "list")) return &.{.@"--runner"};
    if (std.mem.eql(u8, verb, "run-one")) {
        return &.{ .@"--runner", .@"--index", .@"--seed", .@"--timeout-ms", .@"--format" };
    }
    if (std.mem.eql(u8, verb, "witness")) return &.{
        .@"--range",       .@"--diff",       .@"--cmd",
        .@"--max-mutants", .@"--timeout-ms", .@"--format",
    };
    return null;
}

/// Parses arguments after the program name. Strings are borrowed.
fn parse(args: []const [:0]const u8) ParseError!Command {
    if (args.len == 0) return error.MissingCommand;
    if (args.len > MAX_ARGS) return error.TooManyArguments;
    const verb = args[0];
    if (std.mem.eql(u8, verb, "--help") or std.mem.eql(u8, verb, "help")) return .help;
    if (std.mem.eql(u8, verb, "cached")) return parseCached(args[1..]);
    const flags = allowed(verb) orelse return error.UnknownCommand;

    var binary: ?[]const u8 = null;
    var index: ?u32 = null;
    var seed: u32 = 0;
    var timeout_ms: u32 = runner.DEFAULT_TIMEOUT_MS;
    var format: Format = .text;
    var mutants: Witness = .{
        .range_storage = undefined,
        .range_count = 0,
        .diff = null,
        .command = "",
        .max_mutations = witness.MAX_MUTATIONS,
        .timeout_ms = 0,
        .format = .text,
    };

    var position: usize = 1;
    while (position < args.len) : (position += 2) {
        if (std.mem.eql(u8, args[position], "--help")) return .help;
        const flag = std.meta.stringToEnum(Flag, args[position]) orelse return error.UnknownOption;
        if (std.mem.findScalar(Flag, flags, flag) == null) return error.UnknownOption;
        if (position + 1 >= args.len) return error.MissingValue;
        const value = args[position + 1];
        switch (flag) {
            .@"--runner" => binary = value,
            .@"--index" => index = try parseInt(value, 0, runner.MAX_TESTS - 1),
            .@"--seed" => seed = try parseInt(value, 0, std.math.maxInt(u32)),
            .@"--timeout-ms" => timeout_ms = try parseInt(value, 1, runner.MAX_TIMEOUT_MS),
            .@"--format" => format = std.meta.stringToEnum(Format, value) orelse
                return error.InvalidValue,
            .@"--range" => {
                if (mutants.range_count >= MAX_RANGE_ARGS) return error.TooManyArguments;
                mutants.range_storage[mutants.range_count] = witness.parseRange(value) catch
                    return error.InvalidValue;
                mutants.range_count += 1;
            },
            .@"--diff" => mutants.diff = value,
            .@"--cmd" => mutants.command = value,
            .@"--max-mutants" => {
                mutants.max_mutations = try parseInt(value, 1, witness.MAX_MUTATIONS_LIMIT);
            },
        }
    }

    if (std.mem.eql(u8, verb, "witness")) {
        if (mutants.command.len == 0) return error.MissingOption;
        if (mutants.diff == null and mutants.range_count == 0) return error.MissingOption;
        if (mutants.diff != null and mutants.range_count > 0) return error.ConflictingOptions;
        mutants.timeout_ms = timeout_ms;
        mutants.format = format;
        return .{ .witness = mutants };
    }
    const options: runner.Options = .{
        .runner = binary orelse return error.MissingOption,
        .seed = seed,
        .timeout_ms = timeout_ms,
    };
    if (std.mem.eql(u8, verb, "list")) return .{ .list = options };
    return .{ .run_one = .{
        .options = options,
        .index = index orelse return error.MissingOption,
        .format = format,
    } };
}

fn parseCached(args: []const [:0]const u8) ParseError!Command {
    var request: Cached = .{};
    var position: usize = 0;
    while (position < args.len) : (position += 1) {
        const arg = args[position];
        if (std.mem.eql(u8, arg, "--help")) return .help;
        if (std.mem.eql(u8, arg, "--force")) {
            request.force = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            request.argv = args[position + 1 ..];
            break;
        }
        const is_output = std.mem.eql(u8, arg, "--output");
        if (!is_output and !std.mem.eql(u8, arg, "--input")) return error.UnknownOption;
        position += 1;
        if (position == args.len) return error.MissingValue;
        if (args[position].len == 0) return error.InvalidValue;
        if (request.path_count == request.path_storage.len) return error.TooManyArguments;
        request.path_storage[request.path_count] = .{ .text = args[position], .is_output = is_output };
        request.path_count += 1;
    }
    if (request.argv.len == 0) return error.MissingOption;
    return .{ .cached = request };
}

fn parseInt(text: []const u8, min: u32, max: u32) error{InvalidValue}!u32 {
    const value = std.fmt.parseUnsigned(u32, text, 0) catch return error.InvalidValue;
    if (value < min or value > max) return error.InvalidValue;
    return value;
}

var interrupt_flag: std.atomic.Value(bool) = .init(false);

fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    interrupt_flag.store(true, .release);
}

/// Turns termination requests into a flag so mutated files get restored.
fn catchSignals() void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |signal| {
        std.posix.sigaction(signal, &action, null);
    }
}

pub fn main(init: std.process.Init) u8 {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    const status = dispatch(init, &stdout.interface) catch |err| {
        std.debug.print("ztest: {t}\n", .{err});
        return exit_error;
    };
    stdout.interface.flush() catch |err| {
        std.debug.print("ztest: cannot write output: {t}\n", .{err});
        return exit_error;
    };
    return status;
}

fn dispatch(init: std.process.Init, out: *Io.Writer) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const command = parse(args[@min(1, args.len)..]) catch |err| {
        std.debug.print("ztest: {t}\n{s}", .{ err, usage });
        return exit_error;
    };
    switch (command) {
        .help => {
            try out.writeAll(usage);
            return exit_ok;
        },
        .cached => |request| {
            var buffer: [1024]u8 = undefined;
            var stderr = Io.File.stderr().writerStreaming(init.io, &buffer);
            defer stderr.interface.flush() catch {};
            const cwd = try std.process.currentPathAlloc(init.io, init.arena.allocator());
            return runCached(init.arena.allocator(), init.io, cwd, init.environ_map, &request, &stderr.interface);
        },
        .list => |options| return list(init.gpa, init.io, options, out),
        .run_one => |options| return runOne(init.gpa, init.io, options, out),
        .witness => |options| {
            var buffer: [1024]u8 = undefined;
            var stderr = Io.File.stderr().writerStreaming(init.io, &buffer);
            defer stderr.interface.flush() catch {};
            return checkMutants(init.gpa, init.io, options, out, &stderr.interface);
        },
    }
}

/// Runs the command in `cwd`, or skips it when it is known to pass.
fn runCached(
    arena: Allocator,
    io: Io,
    cwd_path: []const u8,
    environ: *const std.process.Environ.Map,
    request: *const Cached,
    errors: *Io.Writer,
) !u8 {
    const dir = Io.Dir.cwd();
    const cwd = try dir.realPathFileAlloc(io, cwd_path, arena);
    var paths: [2]std.ArrayList([]const u8) = @splat(.empty);
    for (request.path_storage[0..request.path_count]) |path| {
        const full = try std.fs.path.resolveAlloc(arena, &.{ cwd, path.text });
        try paths[@intFromBool(path.is_output)].append(arena, full);
    }
    var child_environ = try environ.clone(arena);
    for (cache.removed_variables) |name| _ = child_environ.swapRemove(name);
    const argv = try arena.alloc([]const u8, request.argv.len);
    for (argv, request.argv) |*to, from| to.* = from;

    var tools: std.ArrayList([]const u8) = .empty;
    // Scripts usually start the compiler, so it counts for every command.
    var problem: []const u8 = "";
    var cwd_dir = try dir.openDir(io, cwd, .{});
    defer cwd_dir.close(io);
    for ([_][]const u8{ argv[0], "zig" }) |name| {
        const path = try findCommand(arena, io, cwd, environ.get("PATH") orelse "", name) orelse continue;
        try tools.append(arena, try dir.realPathFileAlloc(io, path, arena));
        if (!std.mem.eql(u8, std.fs.path.basename(path), "zig")) continue;
        // This may be a wrapper around a compiler that changes on its own.
        const compiler = compiler_ns.locate(arena, io, .{ .zig = path, .dir = cwd_dir, .environ = &child_environ }) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => {
                problem = try std.fmt.allocPrint(arena, "cannot identify the compiler {s}: {t}", .{ path, err });
                break;
            },
        };
        try tools.appendSlice(arena, &.{ compiler.exe, compiler.lib_dir });
    }
    var input: cache.Request = .{
        .root = try findProject(arena, io, cwd),
        .cwd = cwd,
        .argv = argv,
        .environ = &child_environ,
        .tools = tools.items,
        .inputs = paths[0].items,
        .outputs = paths[1].items,
    };
    const fallback_root: ?[]const u8 = fallback: {
        if (environ.get("XDG_STATE_HOME")) |dir_path| {
            if (dir_path.len > 0) break :fallback try std.fs.path.join(arena, &.{ dir_path, "jig-ztest-invalidated" });
        }
        if (environ.get("HOME")) |home| {
            if (home.len > 0) break :fallback try std.fs.path.join(arena, &.{ home, ".local/state/jig-ztest-invalidated" });
        }
        if (environ.get("TMPDIR")) |tmp| {
            if (tmp.len > 0) break :fallback try std.fs.path.join(arena, &.{ tmp, "jig-ztest-invalidated" });
        }
        break :fallback "/tmp/jig-ztest-invalidated";
    };
    const store: cache.Store = .{ .arena = arena, .io = io, .dir = dir, .root = input.root, .fallback_root = fallback_root };

    // Started before the first look at the files, so nothing happens in between.
    var watch: Watch = .{};
    defer watch.close();
    try watch.open(arena, &input);
    input.watched = watch.paths[0..watch.count];
    var before: ?cache.Fingerprint = if (problem.len != 0) null else cache.fingerprint(arena, io, dir, &input, &problem) catch |err| switch (err) {
        error.Uncacheable => null,
        else => |e| return e,
    };
    if (before) |found| {
        if (isRecorded(&store, &found.key, request.force)) |is_recorded| {
            if (is_recorded) {
                try errors.print("ztest: cached pass {x} ({d} files unchanged)\n", .{ found.key[0..6], found.file_count });
                return exit_ok;
            }
        } else |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => {
                const removed = blk: {
                    store.remove(&found.key) catch break :blk false;
                    break :blk true;
                };
                if (!removed) {
                    store.markInvalidated(&found.key) catch |mark_err| {
                        if (request.force or !cacheDirIsNonDir(&store)) {
                            try errors.print("ztest: cannot invalidate prior pass ({t} / {t}); refusing run\n", .{ err, mark_err });
                            return exit_error;
                        }
                        try errors.print("ztest: could not mark invalidation: {t}\n", .{mark_err});
                    };
                }
                try errors.print("ztest: cache storage is unavailable, running uncached: {t}\n", .{err});
                before = null;
            },
        }
    } else try errors.print("ztest: not cacheable: {s}\n", .{problem});
    try errors.flush();

    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = &child_environ,
    }) catch |err| {
        try errors.print("ztest: cannot start {s}: {t}\n", .{ argv[0], err });
        return exit_error;
    };
    const term = try child.wait(io);
    if (!term.success()) {
        if (term == .exited) return term.exited;
        try errors.print("ztest: the test command {f}\n", .{term});
        return exit_error;
    }

    const passed = before orelse return exit_ok;
    const after = cache.fingerprint(arena, io, dir, &input, &problem) catch |err| switch (err) {
        error.Uncacheable => {
            try errors.print("ztest: pass not recorded: {s}\n", .{problem});
            return exit_ok;
        },
        else => |e| return e,
    };
    if (!std.mem.eql(u8, &passed.key, &after.key) or !std.mem.eql(u8, &passed.stamp, &after.stamp) or
        try watch.sawInput(arena, io, &input))
    {
        try errors.writeAll("ztest: pass not recorded: an input changed during the run\n");
        return exit_ok;
    }
    store.put(&passed.key) catch |err| {
        try errors.print("ztest: pass not recorded: {t}\n", .{err});
        return exit_ok;
    };
    try errors.print("ztest: recorded pass {x} ({d} files)\n", .{ passed.key[0..6], passed.file_count });
    return exit_ok;
}

/// Whether the command can be skipped. If not, the record is removed: until the
/// command passes again there is no evidence for a pass.
fn cacheDirIsNonDir(store: *const cache.Store) bool {
    const path = std.fs.path.join(store.arena, &.{ store.root, ".jig-cache" }) catch return false;
    const stat = store.dir.statFile(store.io, path, .{}) catch return false;
    return stat.kind != .directory;
}

fn isRecorded(store: *const cache.Store, key: *const cache.Digest, force: bool) !bool {
    if (force) {
        try store.remove(key);
        return false;
    }
    if (try store.isInvalidated(key)) {
        try store.remove(key);
        return false;
    }
    if (try store.contains(key)) return true;
    try store.remove(key);
    return false;
}

/// Names the entries created, deleted, or renamed in the directories where
/// outputs and build state appear. The times of such a directory cannot tell
/// them from an input that existed only while the command ran. Without inotify
/// nothing is watched, and any change of a directory counts.
const Watch = struct {
    descriptor: ?i32 = null,
    paths: [MAX_WATCHED][]const u8 = undefined,
    ids: [MAX_WATCHED]i32 = undefined,
    count: usize = 0,

    const linux = std.os.linux;
    const is_supported = @import("builtin").os.tag == .linux;
    const mask: u32 = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVE | linux.IN.ATTRIB |
        linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.ONLYDIR;

    fn open(watch: *Watch, arena: Allocator, input: *const cache.Request) Allocator.Error!void {
        if (!is_supported) return;
        const opened = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
        if (linux.errno(opened) != .SUCCESS) return;
        watch.descriptor = @intCast(opened);
        try watch.add(arena, input.root);
        try watch.add(arena, input.cwd);
        for (input.outputs) |output| try watch.add(arena, std.fs.path.dirname(output) orelse continue);
    }

    /// Leaves out a directory that cannot be watched, so its times count.
    fn add(watch: *Watch, arena: Allocator, path: []const u8) Allocator.Error!void {
        if (watch.count == MAX_WATCHED) return;
        const added = linux.inotify_add_watch(watch.descriptor.?, try arena.dupeSentinel(u8, path, 0), mask);
        if (linux.errno(added) != .SUCCESS) return;
        const id: i32 = @intCast(added);
        if (std.mem.findScalar(i32, watch.ids[0..watch.count], id) != null) return;
        watch.paths[watch.count] = path;
        watch.ids[watch.count] = id;
        watch.count += 1;
    }

    fn close(watch: *Watch) void {
        if (watch.descriptor) |descriptor| _ = linux.close(descriptor);
        watch.descriptor = null;
    }

    /// Whether anything but outputs and build state changed so far. Doubt, such
    /// as a full event queue, counts as a change.
    fn sawInput(watch: *const Watch, arena: Allocator, io: Io, input: *const cache.Request) Allocator.Error!bool {
        if (!is_supported or watch.count == 0) return false;
        var buffer: [16 * 1024]u8 align(@alignOf(linux.inotify_event)) = undefined;
        for (0..MAX_WATCH_READS) |_| {
            const len = linux.read(watch.descriptor.?, &buffer, buffer.len);
            switch (linux.errno(len)) {
                .SUCCESS => {},
                .AGAIN => return false,
                .INTR => continue,
                else => return true,
            }
            var offset: usize = 0;
            while (offset < len) {
                const event: *const linux.inotify_event = @ptrCast(@alignCast(&buffer[offset]));
                offset += @sizeOf(linux.inotify_event) + event.len;
                const index = std.mem.findScalar(i32, watch.ids[0..watch.count], event.wd) orelse return true;
                const name = event.getName() orelse return true;
                const is_directory = event.mask & linux.IN.ISDIR != 0;
                if (!try input.isIgnored(arena, io, Io.Dir.cwd(), watch.paths[index], name, is_directory)) return true;
            }
        }
        return true;
    }
};

/// The closest directory at or above `cwd` with a `build.zig`, which is where
/// `zig build` looks too, or `cwd` itself.
fn findProject(arena: Allocator, io: Io, cwd: []const u8) ![]const u8 {
    var current = cwd;
    for (0..MAX_ANCESTORS) |_| {
        const script = try std.fs.path.join(arena, &.{ current, "build.zig" });
        if (Io.Dir.cwd().access(io, script, .{})) |_| return current else |_| {}
        current = std.fs.path.dirname(current) orelse return cwd;
    }
    return cwd;
}

/// Resolves `name` as process creation does. Null when nothing matches. Links
/// are kept, because a command can depend on the name it is started by.
fn findCommand(arena: Allocator, io: Io, cwd: []const u8, search_path: []const u8, name: []const u8) !?[]const u8 {
    const has_directory = std.mem.findScalar(u8, name, '/') != null;
    var directories = std.mem.tokenizeScalar(u8, if (has_directory) "." else search_path, ':');
    while (directories.next()) |directory| {
        const path = try std.fs.path.resolveAlloc(arena, &.{ cwd, directory, name });
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch continue;
        const stat = Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        if (stat.kind != .file) continue;
        return path;
    }
    return null;
}

fn list(gpa: Allocator, io: Io, options: runner.Options, out: *Io.Writer) !u8 {
    var session: runner.Session = undefined;
    try session.open(gpa, io, options);
    defer session.close();
    var tests = try session.list();
    defer tests.deinit(gpa);
    try tests.write(out);
    return exit_ok;
}

fn runOne(gpa: Allocator, io: Io, request: RunOne, out: *Io.Writer) !u8 {
    const options = request.options;
    var session: runner.Session = undefined;
    try session.open(gpa, io, options);
    defer session.close();
    var tests = try session.list();
    defer tests.deinit(gpa);
    const name = try tests.name(request.index);
    const outcome = try session.runOne(request.index);
    if (outcome.ok()) {
        try writePassed(out, name, outcome.status, request.format);
        return exit_ok;
    }

    var replay: Io.Writer.Allocating = .init(gpa);
    defer replay.deinit();
    try writeReplay(&replay.writer, request.index, options);
    const stderr = session.stderr.tail();
    const record = runner.describeFailure(name, outcome, stderr, options.seed, replay.written());
    try record.write(out, request.format);
    return exit_failed;
}

/// Writes the command that repeats a run with the same options.
fn writeReplay(w: *Io.Writer, index: u32, options: runner.Options) Io.Writer.Error!void {
    try w.print("ztest run-one --index {d} --seed 0x{x}", .{ index, options.seed });
    if (options.timeout_ms != runner.DEFAULT_TIMEOUT_MS) {
        try w.print(" --timeout-ms {d}", .{options.timeout_ms});
    }
    try w.writeAll(" --runner ");
    try writeShellQuoted(w, options.runner);
}

fn writePassed(
    out: *Io.Writer,
    name: []const u8,
    status: runner.Status,
    format: Format,
) Io.Writer.Error!void {
    switch (format) {
        .text => {
            try out.print("{t}: ", .{status});
            try failure_record.writeTextEscaped(out, name);
            try out.writeByte('\n');
        },
        .json => {
            try out.print("{{\"status\":\"{t}\",\"test_name\":", .{status});
            try failure_record.writeJsonString(out, name);
            try out.writeAll("}\n");
        },
    }
}

fn writeShellQuoted(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try w.writeByte('\'');
    for (text) |byte| {
        if (byte == '\'') try w.writeAll("'\\''") else try w.writeByte(byte);
    }
    try w.writeByte('\'');
}

fn checkMutants(
    gpa: Allocator,
    io: Io,
    request: Witness,
    out: *Io.Writer,
    errors: *Io.Writer,
) !u8 {
    var diff: []const u8 = "";
    defer gpa.free(diff);
    var diff_ranges: std.ArrayList(witness.LineRange) = .empty;
    defer diff_ranges.deinit(gpa);
    if (request.diff) |path| {
        diff = try readDiff(gpa, io, path);
        witness.parseDiff(gpa, diff, &diff_ranges) catch |err| switch (err) {
            error.AmbiguousDiffPath => {
                try errors.writeAll(
                    "ztest: AmbiguousDiffPath: the diff adds a file under `b/`, which may be a " ++
                        "prefix or a directory; use a diff with `diff --git` headers or --range\n",
                );
                return exit_error;
            },
            else => return err,
        };
    }
    const ranges = if (request.diff == null)
        request.range_storage[0..request.range_count]
    else
        diff_ranges.items;

    catchSignals();
    var current_path: []const u8 = "";
    var current_mutation: ?witness.Mutation = null;
    var failure: witness.CommandFailure = .{};
    var report = witness.run(gpa, io, .{
        .ranges = ranges,
        .command = request.command,
        .max_mutations = request.max_mutations,
        .timeout_ms = request.timeout_ms,
        .interrupt = &interrupt_flag,
        .current_path = &current_path,
        .current_mutation = &current_mutation,
        .command_failure = &failure,
    }) catch |err| {
        switch (err) {
            error.BaselineFailed => try errors.print(
                "ztest: the test command fails before any mutation\n",
                .{},
            ),
            error.BaselineTimeout => try errors.print(
                "ztest: the test command exceeds --timeout-ms before any mutation\n",
                .{},
            ),
            error.RestoreFailed => try errors.print(
                "ztest: COULD NOT RESTORE {s}: it may still contain a mutation\n",
                .{current_path},
            ),
            error.RestoreConflict => {
                const mutation = current_mutation.?;
                try errors.print(
                    "ztest: CONFLICT: {s} was edited while a mutant ran; the edit was kept and " ++
                        "the file was not restored. Check line {d}, column {d}: the mutation " ++
                        "`{s}` may still be there\n",
                    .{ current_path, mutation.line, mutation.column, mutation.replacement },
                );
            },
            error.CommandNotExecutable, error.CommandTerminated => {
                const problem = if (err == error.CommandNotExecutable)
                    "could not be executed"
                else
                    "ended abnormally";
                try errors.print("ztest: COMMAND ERROR: the test command {s} ({f}) ", .{
                    problem, failure.term,
                });
                if (current_mutation) |mutation| {
                    try errors.print("on the mutant at {s}:{d}:{d} (`{s}`)\n", .{
                        current_path, mutation.line, mutation.column, mutation.replacement,
                    });
                } else {
                    try errors.writeAll("before any mutation\n");
                }
                try failure.writeOutput(errors);
            },
            else => try errors.print("ztest: {s}: {t}\n", .{ current_path, err }),
        }
        return exit_error;
    };
    defer report.deinit();
    try report.write(out, request.format);
    return witnessStatus(&report);
}

/// A timeout is inconclusive, and mutants that merely failed to compile prove
/// nothing about the tests, so neither counts as success.
fn witnessStatus(report: *const witness.Report) u8 {
    if (report.tested() == 0) return exit_ok;
    if (report.counts.get(.survived) > 0 or report.counts.get(.timeout) > 0) return exit_failed;
    return if (report.counts.get(.killed) > 0) exit_ok else exit_failed;
}

fn readDiff(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    const limit: Io.Limit = .limited(witness.MAX_DIFF_BYTES);
    if (!std.mem.eql(u8, path, "-")) return Io.Dir.cwd().readFileAlloc(io, path, gpa, limit);
    var buffer: [4096]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buffer);
    return stdin.interface.allocRemaining(gpa, limit);
}

const testing = std.testing;

test "list and run-one arguments" {
    const listed = try parse(&.{ "list", "--runner", "./t" });
    try testing.expectEqualStrings("./t", listed.list.runner);
    const one = try parse(&.{ "run-one", "--index", "4", "--runner", "t", "--seed", "0x10" });
    try testing.expectEqual(4, one.run_one.index);
    try testing.expectEqual(16, one.run_one.options.seed);
    try testing.expectEqual(Format.text, one.run_one.format);
}

test "cached arguments" {
    const command = try parse(&.{ "cached", "--input", "../lib", "--force", "--output", "out", "--", "zig", "test", "--", "--force" });
    const request = command.cached;
    try testing.expectEqual(2, request.path_count);
    try testing.expect(!request.path_storage[0].is_output);
    try testing.expectEqualStrings("out", request.path_storage[1].text);
    try testing.expect(request.path_storage[1].is_output);
    try testing.expect(request.force);
    try testing.expectEqual(4, request.argv.len);
    try testing.expectError(error.MissingOption, parse(&.{ "cached", "--" }));
    try testing.expectError(error.MissingOption, parse(&.{ "cached", "--force" }));
    try testing.expectError(error.UnknownOption, parse(&.{ "cached", "zig", "test" }));
    try testing.expectError(error.MissingValue, parse(&.{ "cached", "--input" }));
}

test "cached skips a command only after a settled pass of the same inputs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("PATH", "/usr/bin:/bin");
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const log = try std.fs.path.join(arena, &.{ std.fs.path.dirname(cwd).?, try std.fmt.allocPrint(arena, "{s}.log", .{&tmp.sub_path}) });
    defer Io.Dir.cwd().deleteFile(testing.io, log) catch {};

    // Marks the project, which would otherwise be the one around this directory.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig", .data = "" });
    // Every run adds a line to a file that is declared as an output.
    const script = "echo ran >> \"$1\"; . ./hook.sh; grep -qs good a.txt";
    const argv = [_][:0]const u8{ "sh", "-c", script, "sh", try arena.dupeSentinel(u8, log, 0) };
    var request: Cached = .{ .argv = &argv, .path_count = 1 };
    request.path_storage[0] = .{ .text = log, .is_output = true };
    const Step = struct { file: []const u8, data: []const u8, status: u8, runs: usize };
    const revert_during_run = "echo bad > a.txt; sleep 0.05; echo good > a.txt";
    const steps = [_]Step{
        .{ .file = "hook.sh", .data = ":", .status = 2, .runs = 1 }, // a.txt is missing
        .{ .file = "a.txt", .data = "bad", .status = 1, .runs = 2 },
        .{ .file = "a.txt", .data = "bad", .status = 1, .runs = 3 }, // failures are not cached
        .{ .file = "a.txt", .data = "good", .status = 0, .runs = 4 },
        .{ .file = "a.txt", .data = "good", .status = 0, .runs = 4 },
        .{ .file = "a.txt", .data = "gone", .status = 1, .runs = 5 },
        .{ .file = "a.txt", .data = "good", .status = 0, .runs = 5 },
        .{ .file = "hook.sh", .data = revert_during_run, .status = 0, .runs = 6 },
        .{ .file = "a.txt", .data = "good\n", .status = 0, .runs = 7 }, // still unsettled
        .{ .file = "hook.sh", .data = "exit 7", .status = 7, .runs = 8 },
        .{ .file = "hook.sh", .data = "kill -9 $$", .status = exit_error, .runs = 9 },
    };
    for (steps) |step| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = step.file, .data = step.data });
        var discarded: Io.Writer.Allocating = .init(arena);
        try testing.expectEqual(step.status, try runCached(arena, testing.io, cwd, &environ, &request, &discarded.writer));
        const runs = try Io.Dir.cwd().readFileAlloc(testing.io, log, arena, .limited(4096));
        try testing.expectEqual(step.runs, std.mem.countScalar(u8, runs, '\n'));
    }

    // A forced run that fails takes back the recorded pass. The log is not
    // hashed, so it can make the same inputs fail.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "hook.sh", .data = "! grep -q broken \"$1\" || exit 3" });
    var discarded: Io.Writer.Allocating = .init(arena);
    try testing.expectEqual(exit_ok, try runCached(arena, testing.io, cwd, &environ, &request, &discarded.writer));
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = log, .data = "broken\n" });
    try testing.expectEqual(exit_ok, try runCached(arena, testing.io, cwd, &environ, &request, &discarded.writer));
    request.force = true;
    try testing.expectEqual(3, try runCached(arena, testing.io, cwd, &environ, &request, &discarded.writer));
    request.force = false;
    try testing.expectEqual(3, try runCached(arena, testing.io, cwd, &environ, &request, &discarded.writer));
}

/// A project of its own in a temporary directory, for whole `cached` runs.
const CachedTree = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    environ: std.process.Environ.Map,
    cwd: []const u8,

    fn init(tree: *CachedTree) !void {
        tree.* = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .environ = .init(testing.allocator), .cwd = "" };
        try tree.environ.put("PATH", "/usr/bin:/bin");
        try tree.write("build.zig", "");
        tree.cwd = try tree.tmp.dir.realPathFileAlloc(testing.io, ".", tree.arena.allocator());
    }

    fn deinit(tree: *CachedTree) void {
        tree.environ.deinit();
        tree.arena.deinit();
        tree.tmp.cleanup();
    }

    fn write(tree: *CachedTree, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try tree.tmp.dir.createDirPath(testing.io, parent);
        try tree.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn expectRun(tree: *CachedTree, args: []const [:0]const u8, status: u8, message: []const u8) !void {
        const request = try parse(args);
        var errors: Io.Writer.Allocating = .init(tree.arena.allocator());
        const result = try runCached(tree.arena.allocator(), testing.io, tree.cwd, &tree.environ, &request.cached, &errors.writer);
        errdefer std.debug.print("exit {d}: {s}", .{ result, errors.written() });
        try testing.expectEqual(status, result);
        try testing.expect(std.mem.find(u8, errors.written(), message) != null);
    }
};

test "cached runs again when a wrapper starts another compiler of the same version" {
    var tree: CachedTree = undefined;
    try tree.init();
    defer tree.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const arena = tree.arena.allocator();
    const bin = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    for ([_][]const u8{ "stock", "patched", "zig" }) |name| {
        // Standard output of the command is that of this process, which the
        // build system reads, so only `env` may print.
        const script = if (std.mem.eql(u8, name, "zig"))
            try std.fmt.allocPrint(arena, "#!/bin/sh\nread name < {s}/current\nexec {s}/$name \"$@\"\n", .{ bin, bin })
        else
            try std.fmt.allocPrint(arena, "#!/bin/sh\n[ \"$1\" != env ] || echo '.{{ .version = \"1.0.0\", .zig_exe = \"{s}/{s}\", .lib_dir = \"{s}\" }}'\n", .{ bin, name, "/usr" });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = script });
        try tmp.dir.setFilePermissions(testing.io, name, .fromMode(0o755), .{});
    }
    try tree.environ.put("PATH", try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{bin}));
    const command = [_][:0]const u8{ "cached", "--", "sh", "-c", "zig build test" };
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "current", .data = "stock\n" });
    try tree.expectRun(&command, exit_ok, "recorded pass");
    try tree.expectRun(&command, exit_ok, "cached pass");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "current", .data = "patched\n" });
    try tree.expectRun(&command, exit_ok, "recorded pass");
    try tree.expectRun(&command, exit_ok, "cached pass");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "current", .data = "stock\n" });
    try tree.expectRun(&command, exit_ok, "cached pass");
    // A compiler that cannot be told from others vouches for nothing.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "stock", .data = "#!/bin/sh\n[ \"$1\" != env ] || echo 1.0.0\n" });
    try tree.expectRun(&command, exit_ok, "not cacheable: cannot identify the compiler");
}

test "cached runs again after an edit to an excluded file whose path has a space" {
    const path = ".zig-cache/test data.txt";
    for ([_][]const [:0]const u8{
        &.{ "grep", "-q", "good", path },
        &.{ "grep", "-q", "--regexp=good", "--", path },
        &.{ "sh", "-c", "grep -q good '" ++ path ++ "'" },
        &.{ "sh", "-c", "grep -q good \"" ++ path ++ "\"" },
        &.{ "sh", "-c", "grep -q good .zig-cache/test\\ data.txt" },
        &.{ "sh", "-c", "sh -c \"grep -q good '" ++ path ++ "'\"" },
        &.{ "sh", "-c", "grep -q good \"${1#*=}\"", "sh", "--file=" ++ path },
        &.{ "sh", "-c", "grep -q good \"${1#-I}\"", "sh", "-I" ++ path },
    }) |command| {
        var tree: CachedTree = undefined;
        try tree.init();
        defer tree.deinit();
        const arena = tree.arena.allocator();
        errdefer std.debug.print("command: {s}\n", .{command[command.len - 1]});
        const undeclared = try std.mem.concat(arena, [:0]const u8, &.{ &.{ "cached", "--" }, command });
        const declared = try std.mem.concat(arena, [:0]const u8, &.{ &.{ "cached", "--input", path, "--" }, command });
        try tree.write(path, "good\n");
        try tree.expectRun(undeclared, 0, "not cacheable: the command refers to ");
        try tree.expectRun(declared, 0, "recorded pass");
        try tree.expectRun(declared, 0, "cached pass");
        try tree.write(path, "bad\n");
        try tree.expectRun(undeclared, 1, "not cacheable");
        try tree.expectRun(declared, 1, "");
    }
}

test "cached runs again after an edit to an excluded file that the build script reads" {
    const path = ".zig-cache/fixture.txt";
    var tree: CachedTree = undefined;
    try tree.init();
    defer tree.deinit();
    // Stands in for `zig build`: the command itself does not name the file.
    try tree.write("step.sh", "read -r name < step.txt; grep -q good \"$name\"\n");
    try tree.write("step.txt", path ++ "\n");
    const undeclared = [_][:0]const u8{ "cached", "--", "sh", "step.sh" };
    const declared = [_][:0]const u8{ "cached", "--input", path, "--", "sh", "step.sh" };
    for ([_][]const u8{
        "const run = b.addSystemCommand(&.{ \"grep\", \"-q\", \"good\", \"" ++ path ++ "\" });\n",
        "const file = b.path(\"./src/../" ++ path ++ "\");\n",
    }) |script| {
        try tree.write("build.zig", script);
        try tree.write(path, "good\n");
        try tree.expectRun(&undeclared, 0, "build.zig refers to ");
        try tree.expectRun(&declared, 0, "recorded pass");
        try tree.expectRun(&declared, 0, "cached pass");
        try tree.write(path, "bad\n");
        try tree.expectRun(&undeclared, 1, "build.zig refers to ");
        try tree.expectRun(&declared, 1, "");
    }
    // Names completed at run time need the directory around them declared.
    try tree.write("build.zig", "const file = b.path(b.fmt(\".zig-cache/{s}.txt\", .{name}));\n");
    try tree.write(path, "good\n");
    try tree.expectRun(&declared, 0, "build.zig refers to ");
    const directory = [_][:0]const u8{ "cached", "--input", ".zig-cache", "--", "sh", "step.sh" };
    try tree.expectRun(&directory, 0, "recorded pass");
    try tree.write(path, "bad\n");
    try tree.expectRun(&directory, 1, "");
}

test "cached does not record a pass that saw a file which is gone again" {
    var tree: CachedTree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.write("src/a.txt", "a");
    // The file appears while the command waits for it, and is removed before
    // the command exits.
    const script =
        \\(sleep 0.05; echo x > "$1") &
        \\tries=0
        \\while [ ! -e "$1" ]; do
        \\  tries=$((tries + 1)); [ $tries -lt 500 ] || exit 9
        \\  sleep 0.01
        \\done
        \\wait
        \\rm "$1"
    ;
    // In a tracked directory, beside declared outputs, and outside of the walk.
    for ([_][:0]const u8{ "src/fixture", "fixture", ".zig-cache/fixture" }) |path| {
        errdefer std.debug.print("fixture: {s}\n", .{path});
        try tree.tmp.dir.createDirPath(testing.io, ".zig-cache");
        const args = [_][:0]const u8{ "cached", "--output", "out.txt", "--", "sh", "-c", script, "sh", path };
        for (0..2) |_| try tree.expectRun(&args, 0, "pass not recorded: an input changed");
        try testing.expectError(error.FileNotFound, tree.tmp.dir.access(testing.io, path, .{}));
    }
}

test "cached records a pass that only replaces outputs and build state" {
    var tree: CachedTree = undefined;
    try tree.init();
    defer tree.deinit();
    const script = "rm -f out.txt; echo x > out.txt; mkdir -p .zig-cache/o zig-out gen/a; echo y > gen/a/b";
    try tree.write("step.sh", script);
    const command = [_][:0]const u8{ "cached", "--force", "--output", "out.txt", "--output", "gen", "--", "sh", "step.sh" };
    // Linux names what changed, other systems only that something did.
    const want = if (@import("builtin").os.tag == .linux) "recorded pass" else "";
    for (0..2) |_| {
        try tree.expectRun(&command, 0, want);
        try testing.expect((try tree.tmp.dir.statFile(testing.io, "out.txt", .{})).size == 2);
    }
}

test "cached runs the command when its storage is unavailable" {
    const args = [_][:0]const u8{ "cached", "--output", "out.txt", "--", "sh", "-c", "echo ran >> out.txt; exit $(cat status)" };
    const forced = [_][:0]const u8{ "cached", "--force", "--output", "out.txt" } ++ args[3..].*;
    // A file in place of the directory, or of the one inside it.
    for ([_][]const u8{ ".jig-cache", ".jig-cache/ztest" }) |blocker| {
        var tree: CachedTree = undefined;
        try tree.init();
        defer tree.deinit();
        try tree.write(blocker, "in the way");
        try tree.write("status", "7");
        try tree.expectRun(&args, 7, "cache storage is unavailable");
        try tree.expectRun(&forced, 7, "cache storage is unavailable");
        try tree.write("status", "0");
        try tree.expectRun(&args, 0, "cache storage is unavailable");
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings("ran\nran\nran\n", try tree.tmp.dir.readFile(testing.io, "out.txt", &buffer));
        try testing.expectEqualStrings("in the way", try tree.tmp.dir.readFile(testing.io, blocker, &buffer));
    }
}

test "witness arguments" {
    const command = try parse(&.{
        "witness",       "--range", "a.zig:1-2", "--range", "b.zig:3", "--cmd", "zig build test",
        "--max-mutants", "5",       "--format",  "json",
    });
    const options = command.witness;
    try testing.expectEqual(2, options.range_count);
    try testing.expectEqualStrings("b.zig", options.range_storage[1].path);
    try testing.expectEqualStrings("zig build test", options.command);
    try testing.expectEqual(5, options.max_mutations);
    try testing.expectEqual(runner.DEFAULT_TIMEOUT_MS, options.timeout_ms);
    try testing.expectEqual(Format.json, options.format);
}

test "invalid arguments are rejected" {
    const Case = struct { anyerror, []const [:0]const u8 };
    const cases = [_]Case{
        .{ error.MissingCommand, &.{} },
        .{ error.UnknownCommand, &.{"nope"} },
        .{ error.UnknownOption, &.{ "list", "--index", "1" } },
        .{ error.MissingValue, &.{ "list", "--runner" } },
        .{ error.MissingOption, &.{"list"} },
        .{ error.MissingOption, &.{ "run-one", "--runner", "t" } },
        .{ error.MissingOption, &.{ "witness", "--cmd", "true" } },
        .{ error.MissingOption, &.{ "witness", "--diff", "-" } },
        .{ error.InvalidValue, &.{ "witness", "--range", "a.zig" } },
        .{ error.InvalidValue, &.{ "witness", "--max-mutants", "0" } },
        .{ error.InvalidValue, &.{ "witness", "--max-mutants", "1025" } },
        .{
            error.ConflictingOptions,
            &.{ "witness", "--cmd", "true", "--diff", "-", "--range", "a.zig:1" },
        },
    };
    for (cases) |case| try testing.expectError(case[0], parse(case[1]));
}

test "witness succeeds only when mutants are killed and none escape" {
    const Case = struct { u8, []const witness.Verdict };
    const cases = [_]Case{
        .{ exit_ok, &.{} },
        .{ exit_ok, &.{.killed} },
        .{ exit_ok, &.{ .killed, .compile_error } },
        .{ exit_failed, &.{ .timeout, .timeout } },
        .{ exit_failed, &.{ .killed, .timeout } },
        .{ exit_failed, &.{ .killed, .survived } },
        .{ exit_failed, &.{.compile_error} },
    };
    for (cases) |case| {
        var report: witness.Report = .{ .arena = .init(testing.allocator) };
        defer report.deinit();
        for (case[1]) |verdict| report.counts.getPtr(verdict).* += 1;
        try testing.expectEqual(case[0], witnessStatus(&report));
    }
}

test "a command that breaks on a mutant is reported and exits with an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const ok = 1 == 1;\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = source });
    const Case = struct { []const u8, []const u8 };
    const cases = [_]Case{
        .{ "./ztest-missing-tool", "could not be executed (exited with code 127)" },
        .{ "kill -ABRT $$", "ended abnormally (terminated with signal ABRT)" },
    };
    for (cases) |case| {
        var path_buffer: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/a.zig", .{&tmp.sub_path});
        var command_buffer: [512]u8 = undefined;
        const command = try std.fmt.bufPrintSentinel(
            &command_buffer,
            "grep -q '1 == 1' {s} || {{ echo from-stdout; echo from-stderr >&2; {s}; }}",
            .{ path, case[0] },
            0,
        );
        var range_buffer: [128]u8 = undefined;
        const range = try std.fmt.bufPrintSentinel(&range_buffer, "{s}:1", .{path}, 0);
        const parsed = try parse(&.{ "witness", "--range", range, "--cmd", command });

        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var errors: Io.Writer.Allocating = .init(testing.allocator);
        defer errors.deinit();
        const status = try checkMutants(
            testing.allocator,
            testing.io,
            parsed.witness,
            &out.writer,
            &errors.writer,
        );
        try testing.expectEqual(exit_error, status);
        // No summary may credit the mutant as killed.
        try testing.expectEqualStrings("", out.written());
        for ([_][]const u8{ case[1], "a.zig:1:14 (`!=`)", "from-stdout\n", "from-stderr\n" }) |want| {
            try testing.expect(std.mem.find(u8, errors.written(), want) != null);
        }
        if (std.mem.startsWith(u8, case[0], "./")) {
            try testing.expect(std.mem.find(u8, errors.written(), "ztest-missing-tool") != null);
        }
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings(source, try tmp.dir.readFile(testing.io, "a.zig", &buffer));
    }
}

test "a broken command that prints a compile error exits with an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const a = 1 == 1;\nconst b = 2 == 2;\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = source });
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/a.zig", .{&tmp.sub_path});
    var command_buffer: [512]u8 = undefined;
    const command = try std.fmt.bufPrintSentinel(
        &command_buffer,
        "grep -q '1 == 1' {s} || exit 1\n" ++
            "grep -q '2 == 2' {s} || {{ echo 'a.zig:1:1: error: failed'; exit 127; }}",
        .{ path, path },
        0,
    );
    var range_buffer: [128]u8 = undefined;
    const range = try std.fmt.bufPrintSentinel(&range_buffer, "{s}:1-2", .{path}, 0);
    const parsed = try parse(&.{ "witness", "--range", range, "--cmd", command });

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var errors: Io.Writer.Allocating = .init(testing.allocator);
    defer errors.deinit();
    const status = try checkMutants(
        testing.allocator,
        testing.io,
        parsed.witness,
        &out.writer,
        &errors.writer,
    );
    try testing.expectEqual(exit_error, status);
    try testing.expectEqualStrings("", out.written());
    for ([_][]const u8{
        "could not be executed (exited with code 127)",
        "a.zig:2:13 (`!=`)",
        "a.zig:1:1: error: failed\n",
    }) |want| {
        try testing.expect(std.mem.find(u8, errors.written(), want) != null);
    }
}

test "an ambiguous new-file diff exits with an error before running anything" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const ok = 1 == 1;\n";
    try tmp.dir.createDirPath(testing.io, "b");
    for ([_][]const u8{ "x.zig", "b/x.zig" }) |path| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = source });
    }
    var diff_buffer: [256]u8 = undefined;
    const diff = try std.fmt.bufPrint(
        &diff_buffer,
        "--- /dev/null\n+++ b/.zig-cache/tmp/{s}/x.zig\n@@ -0,0 +1 @@\n+{s}",
        .{ &tmp.sub_path, source },
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new.diff", .data = diff });
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(
        &path_buffer,
        ".zig-cache/tmp/{s}/new.diff",
        .{&tmp.sub_path},
        0,
    );
    var command_buffer: [128]u8 = undefined;
    const command = try std.fmt.bufPrintSentinel(
        &command_buffer,
        "touch .zig-cache/tmp/{s}/ran",
        .{&tmp.sub_path},
        0,
    );
    const parsed = try parse(&.{ "witness", "--diff", path, "--cmd", command });

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var errors: Io.Writer.Allocating = .init(testing.allocator);
    defer errors.deinit();
    const status = try checkMutants(
        testing.allocator,
        testing.io,
        parsed.witness,
        &out.writer,
        &errors.writer,
    );
    try testing.expectEqual(exit_error, status);
    try testing.expectEqualStrings("", out.written());
    try testing.expect(std.mem.find(u8, errors.written(), "AmbiguousDiffPath") != null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "ran", .{}));
    for ([_][]const u8{ "x.zig", "b/x.zig" }) |name| {
        var buffer: [64]u8 = undefined;
        try testing.expectEqualStrings(source, try tmp.dir.readFile(testing.io, name, &buffer));
    }
}

test "replay commands keep a custom timeout" {
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeReplay(&w, 4, .{ .runner = "./t", .seed = 16 });
    try testing.expectEqualStrings(
        "ztest run-one --index 4 --seed 0x10 --runner './t'",
        w.buffered(),
    );
    w = .fixed(&buffer);
    try writeReplay(&w, 4, .{ .runner = "./t", .seed = 16, .timeout_ms = 1_500 });
    try testing.expectEqualStrings(
        "ztest run-one --index 4 --seed 0x10 --timeout-ms 1500 --runner './t'",
        w.buffered(),
    );
}

test "shell quoting" {
    var buffer: [32]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try writeShellQuoted(&w, "a b'c");
    try testing.expectEqualStrings("'a b'\\''c'", w.buffered());
}

test "findCommand skips executable directories in PATH" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "dir1/zig");
    try tmp.dir.createDirPath(testing.io, "dir2");
    {
        var f = try tmp.dir.createFile(testing.io, "dir2/zig", .{ .permissions = .executable_file });
        defer f.close(testing.io);
        try f.writeStreamingAll(testing.io, "#!/bin/sh\n");
    }
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const dir1 = try std.fs.path.join(arena, &.{ root, "dir1" });
    const dir2 = try std.fs.path.join(arena, &.{ root, "dir2" });
    const expected = try std.fs.path.join(arena, &.{ dir2, "zig" });
    const search_path = try std.fmt.allocPrint(arena, "{s}:{s}", .{ dir1, dir2 });
    const found = (try findCommand(arena, testing.io, root, search_path, "zig")).?;
    try testing.expectEqualStrings(expected, found);
}

test "failed forced run with read-only record dir invalidates stale cached pass" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "proj");
    try tmp.dir.createDirPath(testing.io, "state");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/build.zig", .data = "pub fn build() void {}\n" });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, "proj", arena);
    const state = try tmp.dir.realPathFileAlloc(testing.io, "state", arena);
    const out_path = try std.fs.path.joinZ(arena, &.{ root, "out.txt" });
    var environ = std.process.Environ.Map.init(arena);
    try environ.put("XDG_STATE_HOME", state);
    try environ.put("PATH", "/usr/bin:/bin");

    const script =
        "if grep -q fail out.txt 2>/dev/null; then exit 7; fi; echo ok > out.txt; exit 0";
    const base_req = try parse(&.{ "cached", "--output", out_path, "--", "sh", "-c", script });
    const force_req = try parse(&.{ "cached", "--force", "--output", out_path, "--", "sh", "-c", script });
    var errors: Io.Writer.Allocating = .init(testing.allocator);
    defer errors.deinit();

    try testing.expectEqual(exit_ok, try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
    var d = try tmp.dir.openDir(testing.io, "proj/.jig-cache/ztest", .{ .iterate = true });
    defer d.close(testing.io);
    try d.setPermissions(testing.io, .fromMode(0o555));
    defer d.setPermissions(testing.io, .fromMode(0o755)) catch {};

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/out.txt", .data = "fail\n" });
    try testing.expectEqual(@as(u8, 7), try runCached(arena, testing.io, root, &environ, &force_req.cached, &errors.writer));
    try d.setPermissions(testing.io, .fromMode(0o755));

    try testing.expectEqual(@as(u8, 7), try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
}

test "forced run refuses to execute when neither record nor marker is writable" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "proj");
    try tmp.dir.createDirPath(testing.io, "state");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/build.zig", .data = "pub fn build() void {}\n" });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, "proj", arena);
    const state = try tmp.dir.realPathFileAlloc(testing.io, "state", arena);
    const out_path = try std.fs.path.joinZ(arena, &.{ root, "out.txt" });
    var environ = std.process.Environ.Map.init(arena);
    try environ.put("XDG_STATE_HOME", state);
    try environ.put("PATH", "/usr/bin:/bin");

    const script =
        "if grep -q fail out.txt 2>/dev/null; then exit 7; fi; echo ok > out.txt; exit 0";
    const base_req = try parse(&.{ "cached", "--output", out_path, "--", "sh", "-c", script });
    const force_req = try parse(&.{ "cached", "--force", "--output", out_path, "--", "sh", "-c", script });
    var errors: Io.Writer.Allocating = .init(testing.allocator);
    defer errors.deinit();

    try testing.expectEqual(exit_ok, try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));

    var rec_dir = try tmp.dir.openDir(testing.io, "proj/.jig-cache/ztest", .{ .iterate = true });
    defer rec_dir.close(testing.io);
    var cache_dir = try tmp.dir.openDir(testing.io, "proj/.jig-cache", .{ .iterate = true });
    defer cache_dir.close(testing.io);
    var state_dir = try tmp.dir.openDir(testing.io, "state", .{ .iterate = true });
    defer state_dir.close(testing.io);

    try rec_dir.setPermissions(testing.io, .fromMode(0o555));
    defer rec_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};
    try cache_dir.setPermissions(testing.io, .fromMode(0o555));
    defer cache_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};
    try state_dir.setPermissions(testing.io, .fromMode(0o555));
    defer state_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/out.txt", .data = "fail\n" });
    try testing.expectEqual(exit_error, try runCached(arena, testing.io, root, &environ, &force_req.cached, &errors.writer));
    try testing.expect(std.mem.find(u8, errors.written(), "refusing run") != null);
}

test "ordinary run removes stale pass when marker dir is inaccessible" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "proj");
    try tmp.dir.createDirPath(testing.io, "state");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/build.zig", .data = "pub fn build() void {}\n" });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, "proj", arena);
    const state = try tmp.dir.realPathFileAlloc(testing.io, "state", arena);
    const out_path = try std.fs.path.joinZ(arena, &.{ root, "out.txt" });
    var environ = std.process.Environ.Map.init(arena);
    try environ.put("XDG_STATE_HOME", state);
    try environ.put("PATH", "/usr/bin:/bin");

    const script =
        "if grep -q fail out.txt 2>/dev/null; then exit 7; fi; echo ok > out.txt; exit 0";
    const base_req = try parse(&.{ "cached", "--output", out_path, "--", "sh", "-c", script });
    var errors: Io.Writer.Allocating = .init(testing.allocator);
    defer errors.deinit();

    try testing.expectEqual(exit_ok, try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
    try tmp.dir.createDirPath(testing.io, "proj/.jig-cache/ztest-invalidated");
    var inv_dir = try tmp.dir.openDir(testing.io, "proj/.jig-cache/ztest-invalidated", .{ .iterate = true });
    defer inv_dir.close(testing.io);
    try inv_dir.setPermissions(testing.io, .fromMode(0o000));
    defer inv_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/out.txt", .data = "fail\n" });
    try testing.expectEqual(@as(u8, 7), try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
    try inv_dir.setPermissions(testing.io, .fromMode(0o755));
    try testing.expectEqual(@as(u8, 7), try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
}

test "forced run removes pass and executes even when marker and fallback are unavailable" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "proj");
    try tmp.dir.createDirPath(testing.io, "state");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/build.zig", .data = "pub fn build() void {}\n" });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, "proj", arena);
    const state = try tmp.dir.realPathFileAlloc(testing.io, "state", arena);
    const out_path = try std.fs.path.joinZ(arena, &.{ root, "out.txt" });
    var environ = std.process.Environ.Map.init(arena);
    try environ.put("XDG_STATE_HOME", state);
    try environ.put("PATH", "/usr/bin:/bin");

    const script =
        "if grep -q fail out.txt 2>/dev/null; then exit 7; fi; echo ok > out.txt; exit 0";
    const base_req = try parse(&.{ "cached", "--output", out_path, "--", "sh", "-c", script });
    const force_req = try parse(&.{ "cached", "--force", "--output", out_path, "--", "sh", "-c", script });
    var errors: Io.Writer.Allocating = .init(testing.allocator);
    defer errors.deinit();

    try testing.expectEqual(exit_ok, try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
    try tmp.dir.createDirPath(testing.io, "proj/.jig-cache/ztest-invalidated");
    var inv_dir = try tmp.dir.openDir(testing.io, "proj/.jig-cache/ztest-invalidated", .{ .iterate = true });
    defer inv_dir.close(testing.io);
    var state_dir = try tmp.dir.openDir(testing.io, "state", .{ .iterate = true });
    defer state_dir.close(testing.io);
    try inv_dir.setPermissions(testing.io, .fromMode(0o000));
    defer inv_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};
    try state_dir.setPermissions(testing.io, .fromMode(0o555));
    defer state_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/out.txt", .data = "fail\n" });
    try testing.expectEqual(@as(u8, 7), try runCached(arena, testing.io, root, &environ, &force_req.cached, &errors.writer));
}

test "ordinary run refuses execution when marker lookup and all invalidations fail" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "proj");
    try tmp.dir.createDirPath(testing.io, "state");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/build.zig", .data = "pub fn build() void {}\n" });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, "proj", arena);
    const state = try tmp.dir.realPathFileAlloc(testing.io, "state", arena);
    const out_path = try std.fs.path.joinZ(arena, &.{ root, "out.txt" });
    var environ = std.process.Environ.Map.init(arena);
    try environ.put("XDG_STATE_HOME", state);
    try environ.put("PATH", "/usr/bin:/bin");

    const script =
        "if grep -q fail out.txt 2>/dev/null; then exit 7; fi; echo ok > out.txt; exit 0";
    const base_req = try parse(&.{ "cached", "--output", out_path, "--", "sh", "-c", script });
    const force_req = try parse(&.{ "cached", "--force", "--output", out_path, "--", "sh", "-c", script });
    var errors: Io.Writer.Allocating = .init(testing.allocator);
    defer errors.deinit();

    try testing.expectEqual(exit_ok, try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
    try tmp.dir.createDirPath(testing.io, "proj/.jig-cache/ztest-invalidated");
    var rec_dir = try tmp.dir.openDir(testing.io, "proj/.jig-cache/ztest", .{ .iterate = true });
    defer rec_dir.close(testing.io);
    var inv_dir = try tmp.dir.openDir(testing.io, "proj/.jig-cache/ztest-invalidated", .{ .iterate = true });
    defer inv_dir.close(testing.io);
    var state_dir = try tmp.dir.openDir(testing.io, "state", .{ .iterate = true });
    defer state_dir.close(testing.io);

    try rec_dir.setPermissions(testing.io, .fromMode(0o555));
    defer rec_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};
    try inv_dir.setPermissions(testing.io, .fromMode(0o000));
    defer inv_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};
    try state_dir.setPermissions(testing.io, .fromMode(0o555));
    defer state_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "proj/out.txt", .data = "fail\n" });
    try testing.expectEqual(exit_error, try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
    try testing.expect(std.mem.find(u8, errors.written(), "refusing run") != null);
    try inv_dir.setPermissions(testing.io, .fromMode(0o755));
    try rec_dir.setPermissions(testing.io, .fromMode(0o755));
    try state_dir.setPermissions(testing.io, .fromMode(0o755));
    try testing.expectEqual(@as(u8, 7), try runCached(arena, testing.io, root, &environ, &force_req.cached, &errors.writer));
    try testing.expectEqual(@as(u8, 7), try runCached(arena, testing.io, root, &environ, &base_req.cached, &errors.writer));
}
