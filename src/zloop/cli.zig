//! Command line entry point of `zloop`.

const std = @import("std");
const Io = std.Io;
const protocol = @import("protocol.zig");
const compact_errors = @import("compact_errors.zig");
const log = @import("log.zig");
const daemon = @import("daemon.zig");
const client = @import("client.zig");

const usage =
    \\usage: zloop <command> [options]
    \\
    \\commands:
    \\  check            check the current sources
    \\  hook-post-edit   same, for editor and agent hooks; anything but a pass
    \\                   goes to stderr
    \\  show <id>        print every error behind a cause of the last failure
    \\  log on|off       start or stop the local command log
    \\  doctor           look for wasteful patterns in the command log
    \\  daemon           serve this worktree in the foreground
    \\  stop             stop the daemon of this worktree
    \\
    \\options for check and hook-post-edit:
    \\  --step <name>             build step to check (default: check)
    \\  --target <triple>         same as -Dtarget=<triple>
    \\  -D<name>[=<value>]        passed on to zig build
    \\  --format compact|json     output format (default: compact)
    \\  --session <id>            groups records in the command log
    \\  --hook-exit-2             exit 2 and report on stderr unless it is a pass,
    \\                            for hook runners that show nothing else
    \\
    \\exit codes: 0 pass, 1 fail, 125 unsettled (never a pass), 2 usage error;
    \\with --hook-exit-2, 2 for everything but a pass
    \\
;

const HOOK_EXIT: u8 = 2;

pub const Command = union(enum) {
    help,
    check: Check,
    show: []const u8,
    log: enum { on, off },
    doctor,
    daemon,
    stop,

    pub const Check = struct {
        command: protocol.Command,
        step: []const u8 = protocol.DEFAULT_STEP,
        target: []const u8 = "",
        format: protocol.Format = .compact,
        session: []const u8 = protocol.DEFAULT_SESSION,
        hook_exit_2: bool = false,
        options_buffer: [protocol.MAX_OPTIONS][]const u8 = undefined,
        options_len: usize = 0,

        pub fn options(c: *const Check) []const []const u8 {
            return c.options_buffer[0..c.options_len];
        }

        fn addOption(c: *Check, option: []const u8) ParseError!void {
            if (c.options_len == protocol.MAX_OPTIONS) return error.TooManyOptions;
            c.options_buffer[c.options_len] = option;
            c.options_len += 1;
        }
    };
};

pub const ParseError = error{
    MissingCommand,
    UnknownCommand,
    UnknownOption,
    MissingValue,
    InvalidValue,
    TooManyOptions,
    UnexpectedArgument,
};

/// `args` excludes the program name.
pub fn parseArgs(args: []const []const u8) ParseError!Command {
    if (args.len == 0) return error.MissingCommand;
    const name = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, name, "check")) return .{ .check = try parseCheck(.check, rest) };
    if (std.mem.eql(u8, name, "hook-post-edit")) return .{ .check = try parseCheck(.hook, rest) };
    if (std.mem.eql(u8, name, "show")) {
        const id = try onlyValue(rest);
        return if (compact_errors.isValidId(id)) .{ .show = id } else error.InvalidValue;
    }
    if (std.mem.eql(u8, name, "log")) {
        const state = try onlyValue(rest);
        if (std.mem.eql(u8, state, "on")) return .{ .log = .on };
        if (std.mem.eql(u8, state, "off")) return .{ .log = .off };
        return error.InvalidValue;
    }
    const command: Command = if (std.mem.eql(u8, name, "doctor"))
        .doctor
    else if (std.mem.eql(u8, name, "daemon"))
        .daemon
    else if (std.mem.eql(u8, name, "stop"))
        .stop
    else if (std.mem.eql(u8, name, "help") or std.mem.eql(u8, name, "--help") or std.mem.eql(u8, name, "-h"))
        .help
    else
        return error.UnknownCommand;
    if (rest.len != 0) return error.UnexpectedArgument;
    return command;
}

fn onlyValue(rest: []const []const u8) ParseError![]const u8 {
    if (rest.len == 0) return error.MissingValue;
    if (rest.len > 1) return error.UnexpectedArgument;
    return rest[0];
}

fn parseCheck(command: protocol.Command, args: []const []const u8) ParseError!Command.Check {
    var check: Command.Check = .{ .command = command };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.startsWith(u8, arg, "-D")) {
            if (std.mem.cutPrefix(u8, arg, "-Dtarget=")) |target| {
                check.target = target;
            } else {
                try check.addOption(arg);
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--hook-exit-2")) {
            check.hook_exit_2 = true;
            continue;
        }
        const slot: enum { step, target, format, session } = if (std.mem.eql(u8, arg, "--step"))
            .step
        else if (std.mem.eql(u8, arg, "--target"))
            .target
        else if (std.mem.eql(u8, arg, "--format"))
            .format
        else if (std.mem.eql(u8, arg, "--session"))
            .session
        else
            return error.UnknownOption;
        i += 1;
        if (i == args.len) return error.MissingValue;
        const value = args[i];
        switch (slot) {
            .step => check.step = value,
            .target => check.target = value,
            .format => check.format = std.meta.stringToEnum(protocol.Format, value) orelse return error.InvalidValue,
            .session => check.session = value,
        }
    }
    protocol.validateRequest(.{
        .command = command,
        .session = check.session,
        .step = check.step,
        .target = check.target,
        .options = check.options(),
    }) catch return error.InvalidValue;
    return check;
}

pub fn main(init: std.process.Init) u8 {
    var hook_exit_2 = false;
    return run(init, &hook_exit_2) catch |err| {
        printError(init.io, "zloop: unsettled: {t}\n", .{err});
        return exitCode(.unsettled, hook_exit_2);
    };
}

/// Some hook runners pass on what a hook printed only when it exits with 2, and
/// take every other failure for a broken hook.
fn exitCode(verdict: protocol.Verdict, hook_exit_2: bool) u8 {
    return if (hook_exit_2 and verdict != .pass) HOOK_EXIT else verdict.exitCode();
}

/// Sets `hook_exit_2` as soon as it is known, so that it also counts for errors.
fn run(init: std.process.Init, hook_exit_2: *bool) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const plain_args = try arena.alloc([]const u8, args.len -| 1);
    for (plain_args, args[args.len - plain_args.len ..]) |*to, from| to.* = from;
    const command = parseArgs(plain_args) catch |err| {
        printError(io, "zloop: {t}\n\n{s}", .{ err, usage });
        return protocol.EXIT_USAGE;
    };
    if (command == .check) hook_exit_2.* = command.check.hook_exit_2;
    if (command == .help) {
        try print(io, usage);
        return 0;
    }

    const cwd = try std.process.currentPathAlloc(io, arena);
    const worktree = client.findWorktree(io, cwd) orelse {
        printError(io, "zloop: no build.zig here or in any parent directory\n", .{});
        return protocol.EXIT_USAGE;
    };
    if (worktree.len != cwd.len) try std.process.setCurrentPath(io, worktree);

    switch (command) {
        .help => unreachable,
        .check => |*check| return runCheck(init, worktree, check),
        .daemon => {
            daemon.serve(init.gpa, io, worktree) catch |err| switch (err) {
                error.AlreadyRunning => {
                    printError(io, "zloop: a daemon already serves this worktree\n", .{});
                    return protocol.EXIT_USAGE;
                },
                error.TooManyDaemons => {
                    printError(io, "zloop: {d} daemons are already running\n", .{daemon.MAX_LIVE_DAEMONS});
                    return protocol.EXIT_USAGE;
                },
                else => |e| return e,
            };
            return 0;
        },
        .stop => {
            const reply = try client.stop(arena, io);
            try print(io, if (reply) |r| r.text else "no daemon running\n");
            return 0;
        },
        .show, .log, .doctor => {},
    }

    var root = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var loop_dir = try daemon.openLoopDir(io, root);
    defer loop_dir.close(io);
    switch (command) {
        .show => |id| {
            const detail = compact_errors.loadDetail(arena, io, loop_dir, id) catch |err| switch (err) {
                error.UnknownId => {
                    printError(io, "zloop: the last failure has no cause {s}\n", .{id});
                    return protocol.EXIT_USAGE;
                },
                else => |e| return e,
            };
            try print(io, detail);
        },
        .log => |state| switch (state) {
            .on => {
                try log.enable(io, loop_dir);
                try print(io, "log on: records go to .loop/log/\n");
            },
            .off => {
                try log.disable(io, loop_dir);
                try print(io, "log off: past records are kept in .loop/log.off/\n");
            },
        },
        .doctor => {
            var doctor = try log.analyze(init.gpa, io, loop_dir);
            defer doctor.deinit(init.gpa);
            var buffer: [4096]u8 = undefined;
            var writer = Io.File.stdout().writerStreaming(io, &buffer);
            if (doctor.checks == 0 and doctor.malformed == 0) {
                try writer.interface.writeAll("no records; turn logging on with: zloop log on\n");
            } else {
                try doctor.render(&writer.interface);
            }
            try writer.interface.flush();
        },
        else => unreachable,
    }
    return 0;
}

fn runCheck(init: std.process.Init, worktree: []const u8, check: *const Command.Check) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const zig = try client.findZig(arena, io, init.environ_map.get("PATH") orelse "");
    const request: protocol.Request = .{
        .command = check.command,
        .format = check.format,
        .session = check.session,
        .step = check.step,
        .target = check.target,
        .options = check.options(),
        .zig_exe = zig.exe,
        .zig_stamp = zig.stamp,
    };
    const result = try client.check(init.gpa, arena, io, worktree, request);
    const verdict = result.reply.record.verdict;
    if (check.command == .hook or check.hook_exit_2) {
        try printHook(arena, io, check.format, verdict, result.reply.text);
    } else {
        try print(io, result.reply.text);
    }
    if (result.needs_log) appendLog(io, request, result.reply.record) catch {};
    return exitCode(verdict, check.hook_exit_2);
}

/// Hook runners show stderr when a hook does not succeed.
fn printHook(arena: std.mem.Allocator, io: Io, format: protocol.Format, verdict: protocol.Verdict, text: []const u8) !void {
    const file: Io.File = if (verdict == .pass) .stdout() else .stderr();
    try file.writeStreamingAll(io, try hookText(arena, format, verdict, text));
}

fn hookText(arena: std.mem.Allocator, format: protocol.Format, verdict: protocol.Verdict, text: []const u8) ![]const u8 {
    if (format == .json) return text;
    return switch (verdict) {
        .pass, .fail => std.fmt.allocPrint(arena, "zloop {s}", .{text}),
        .unsettled => std.fmt.allocPrint(arena, "zloop {s}  the edit is NOT verified; run: zloop check\n", .{text}),
    };
}

fn appendLog(io: Io, request: protocol.Request, record: protocol.VerdictRecord) !void {
    var loop_dir = try Io.Dir.cwd().openDir(io, protocol.LOOP_DIR, .{});
    defer loop_dir.close(io);
    try log.append(io, loop_dir, .init(daemon.wallClockMs(io), request.session, request.command, record));
}

fn print(io: Io, text: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, text);
}

fn printError(io: Io, comptime format: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    var writer = Io.File.stderr().writerStreaming(io, &buffer);
    writer.interface.print(format, args) catch return;
    writer.interface.flush() catch return;
}

const testing = std.testing;

test "check options are parsed" {
    const command = try parseArgs(&.{
        "check", "--step", "lint", "--target", "wasm32-wasi", "-Dfoo=1", "--format", "json", "--session", "s1", "-Dbar",
    });
    const check = command.check;
    try testing.expectEqual(protocol.Command.check, check.command);
    try testing.expectEqualStrings("lint", check.step);
    try testing.expectEqualStrings("wasm32-wasi", check.target);
    try testing.expectEqual(protocol.Format.json, check.format);
    try testing.expectEqualStrings("s1", check.session);
    try testing.expectEqual(@as(usize, 2), check.options().len);
    try testing.expectEqualStrings("-Dbar", check.options()[1]);
    const same_target = try parseArgs(&.{ "hook-post-edit", "-Dtarget=wasm32-wasi" });
    try testing.expectEqual(protocol.Command.hook, same_target.check.command);
    try testing.expectEqualStrings("wasm32-wasi", same_target.check.target);
    try testing.expectEqual(@as(usize, 0), same_target.check.options().len);
}

test "bad command lines are rejected" {
    const cases = [_]struct { ParseError, []const []const u8 }{
        .{ error.MissingCommand, &.{} },
        .{ error.UnknownCommand, &.{"chekc"} },
        .{ error.UnknownOption, &.{ "check", "--watch" } },
        .{ error.MissingValue, &.{ "check", "--step" } },
        .{ error.InvalidValue, &.{ "check", "--format", "xml" } },
        .{ error.InvalidValue, &.{ "check", "--session", "a b" } },
        .{ error.InvalidValue, &.{ "check", "--step", "--prefix" } },
        .{ error.TooManyOptions, &([_][]const u8{"check"} ++ @as([protocol.MAX_OPTIONS + 1][]const u8, @splat("-Dx"))) },
        .{ error.MissingValue, &.{"show"} },
        .{ error.InvalidValue, &.{ "show", "../secret" } },
        .{ error.InvalidValue, &.{ "log", "maybe" } },
        .{ error.UnexpectedArgument, &.{ "stop", "now" } },
    };
    for (cases) |case| try testing.expectError(case[0], parseArgs(case[1]));
}

test "a hook can ask for exit code 2 instead of every other failure" {
    try testing.expect(!(try parseArgs(&.{"hook-post-edit"})).check.hook_exit_2);
    for ([_][]const u8{ "hook-post-edit", "check" }) |name| {
        const command = try parseArgs(&.{ name, "--hook-exit-2", "--step", "lint" });
        try testing.expect(command.check.hook_exit_2);
        try testing.expectEqualStrings("lint", command.check.step);
    }
    for ([_]protocol.Verdict{ .pass, .fail, .unsettled }, [_]u8{ 0, 1, 125 }, [_]u8{ 0, 2, 2 }) |verdict, plain, hook| {
        try testing.expectEqual(plain, exitCode(verdict, false));
        try testing.expectEqual(hook, exitCode(verdict, true));
    }
}

test "hook output never hides an unsettled verdict" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try hookText(arena_state.allocator(), .compact, .unsettled, "unsettled (warm, 3ms)\n");
    try testing.expect(std.mem.find(u8, text, "unsettled") != null);
    try testing.expect(std.mem.find(u8, text, "NOT verified") != null);
}
