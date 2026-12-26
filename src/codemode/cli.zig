//! `jig exec`, `jig resume`, `jig discover` and `jig mcp`.
//!
//! Exit codes: 0 when the script is done, 1 when it failed, 2 when the arguments
//! or the input could not be used, 3 when the script is paused.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const front_ns = @import("front.zig");
const mcp = @import("mcp.zig");
const Front = front_ns.Front;

const EXIT_FAILED: u8 = 1;
const EXIT_USAGE: u8 = 2;
const EXIT_PAUSED: u8 = 3;
const MAX_SCRIPT_BYTES: usize = 1024 * 1024;
const OUTPUT_BUFFER_BYTES: usize = 16 * 1024;

pub const usage =
    \\usage: jig exec [options] <file|->            run a script from a file or stdin
    \\       jig exec [options] -e <script>         run the script given here
    \\       jig resume [options] <snapshot> <wait-key> [<json>|--error <text>]
    \\       jig discover [<words>...]              show what scripts can call
    \\       jig mcp [--root <dir>] [--allow-mutate]
    \\                                              serve all three over MCP on stdio
    \\
    \\A script works on the repo in the current directory through jig.find,
    \\jig.symbols, jig.read, jig.edit, jig.check and jig.pause. exec and resume print
    \\one JSON object with the result and a receipt for every file that changed. They
    \\exit with 0 when the script is done, 1 when it failed and 3 when it is paused.
    \\
    \\  --allow-mutate  let jig.edit write, and jig.check run any build step
    \\  --root <dir>    the repo (default: .)
    \\  --ms <n>        time for the script (default: 300000)
    \\  --gas <n>       work for the script itself (default: 1000000)
    \\
;

/// The first words that belong to this file.
pub fn owns(command: []const u8) bool {
    return std.meta.stringToEnum(Verb, command) != null;
}

const Verb = enum { exec, @"resume", discover, mcp };

const Command = struct {
    root: []const u8 = ".",
    allow_mutate: bool = false,
    ms: ?u32 = null,
    gas: ?u64 = null,
    action: Action,

    const Action = union(enum) {
        help,
        inline_script: []const u8,
        script_file: []const u8,
        script_stdin,
        @"resume": struct { snapshot: []const u8, wait_key: []const u8, value: ?[]const u8 = null, @"error": ?[]const u8 = null },
        discover: []const u8,
        mcp,
    };
};

/// `args` starts with the command.
fn parse(arena: Allocator, args: []const []const u8) (Allocator.Error || error{Usage})!Command {
    const verb = std.meta.stringToEnum(Verb, args[0]) orelse return error.Usage;
    if (verb == .discover) return .{ .action = .{ .discover = try std.mem.join(arena, " ", args[1..]) } };
    var command: Command = .{ .action = .help };
    var plain: std.ArrayList([]const u8) = .empty;
    var script: ?[]const u8 = null;
    var reason: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const Flag = enum { @"--help", @"--allow-mutate", @"--root", @"--ms", @"--gas", @"-e", @"--error" };
        const flag = std.meta.stringToEnum(Flag, args[index]) orelse {
            if (args[index].len > 1 and args[index][0] == '-' and verb != .@"resume") return error.Usage;
            try plain.append(arena, args[index]);
            continue;
        };
        switch (flag) {
            .@"--help" => return .{ .action = .help },
            .@"--allow-mutate" => {
                command.allow_mutate = true;
                continue;
            },
            else => {},
        }
        index += 1;
        if (index == args.len) return error.Usage;
        const value = args[index];
        switch (flag) {
            .@"--help", .@"--allow-mutate" => unreachable, // Handled above.
            .@"--root" => command.root = value,
            .@"--ms" => command.ms = std.fmt.parseInt(u32, value, 10) catch return error.Usage,
            .@"--gas" => command.gas = std.fmt.parseInt(u64, value, 10) catch return error.Usage,
            .@"-e" => script = value,
            .@"--error" => reason = value,
        }
    }
    const words = plain.items;
    if (verb != .exec and (script != null or command.gas != null)) return error.Usage;
    if (verb != .@"resume" and reason != null) return error.Usage;
    switch (verb) {
        .discover => unreachable, // Handled above.
        .mcp => {
            if (words.len > 0 or command.ms != null) return error.Usage;
            command.action = .mcp;
        },
        .exec => if (script) |text| {
            if (words.len > 0) return error.Usage;
            command.action = .{ .inline_script = text };
        } else {
            if (words.len != 1) return error.Usage;
            command.action = if (std.mem.eql(u8, words[0], "-")) .script_stdin else .{ .script_file = words[0] };
        },
        .@"resume" => {
            if (words.len < 2 or words.len > 3 or (words.len == 3 and reason != null)) return error.Usage;
            command.action = .{ .@"resume" = .{ .snapshot = words[0], .wait_key = words[1], .value = if (words.len == 3) words[2] else null, .@"error" = reason } };
        },
    }
    return command;
}

/// Runs a command that `owns` accepts. `args` starts with it.
pub fn run(init: std.process.Init, args: []const []const u8, version: []const u8) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var buffer: [OUTPUT_BUFFER_BYTES]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    const command = parse(arena, args) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Usage => return complain(usage, .{}),
    };
    if (command.action == .help) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }
    var root = Io.Dir.cwd().openDir(io, command.root, .{ .iterate = true }) catch |err| return complain("jig: cannot open the directory {s}: {t}\n", .{ command.root, err });
    defer root.close(io);
    var front: Front = .init(.{
        .gpa = init.gpa,
        .io = io,
        .root = root,
        .environ = init.environ_map,
        .options = .{ .allow_mutate = command.allow_mutate },
    });
    defer front.deinit();

    const answer = switch (command.action) {
        .help => unreachable, // Handled above.
        .discover => |words| {
            try front.discover(words, out);
            if (!std.mem.endsWith(u8, out.buffered(), "\n")) try out.writeByte('\n');
            try out.flush();
            return 0;
        },
        .mcp => {
            var server: mcp.Server = .init(&front, version);
            defer server.deinit();
            const line = try init.gpa.alloc(u8, turret.mcp.MAX_LINE);
            defer init.gpa.free(line);
            var in = Io.File.stdin().readerStreaming(io, line);
            try mcp.serve(&server, init.gpa, &in.interface, out);
            return 0;
        },
        .inline_script => |script| try front.exec(arena, &.{ .script = script, .gas = command.gas, .ms = command.ms }),
        .script_file => |path| blk: {
            const script = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_SCRIPT_BYTES)) catch |err|
                return complain("jig: cannot read the script {s}: {t}; to pass a script itself, use -e\n", .{ path, err });
            break :blk try front.exec(arena, &.{ .script = script, .gas = command.gas, .ms = command.ms });
        },
        .script_stdin => blk: {
            var in = Io.File.stdin().readerStreaming(io, &.{});
            const script = in.interface.allocRemaining(arena, .limited(MAX_SCRIPT_BYTES)) catch |err|
                return complain("jig: cannot read the script from stdin: {t}\n", .{err});
            break :blk try front.exec(arena, &.{ .script = script, .gas = command.gas, .ms = command.ms });
        },
        .@"resume" => |own| blk: {
            const value = if (own.value) |text| turret.data.parseJson(arena, text) catch |err|
                return complain("jig: the value is not usable JSON: {t}\n", .{err}) else .null;
            break :blk try front.@"resume"(arena, &.{ .snapshot = own.snapshot, .wait_key = own.wait_key, .value = value, .@"error" = own.@"error", .ms = command.ms });
        },
    };
    try answer.write(out);
    try out.writeByte('\n');
    try out.flush();
    return switch (answer.outcome) {
        .done => 0,
        .failed => EXIT_FAILED,
        .paused => EXIT_PAUSED,
    };
}

fn complain(comptime format: []const u8, args: anytype) u8 {
    std.debug.print(format, args);
    return EXIT_USAGE;
}

const testing = std.testing;

test "commands are parsed, and anything else is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try parse(arena, &.{ "exec", "--root", "x", "a.txt", "--ms", "5", "--gas", "6" });
    try testing.expectEqualStrings("a.txt", file.action.script_file);
    try testing.expectEqualStrings("x", file.root);
    try testing.expectEqual(5, file.ms);
    try testing.expectEqual(6, file.gas);
    try testing.expect(!file.allow_mutate);
    try testing.expect((try parse(arena, &.{ "exec", "--allow-mutate", "-" })).allow_mutate);
    try testing.expect((try parse(arena, &.{ "exec", "-" })).action == .script_stdin);
    try testing.expectEqualStrings("-1", (try parse(arena, &.{ "exec", "-e", "-1" })).action.inline_script);
    try testing.expectEqualStrings("-1", (try parse(arena, &.{ "resume", "a", "b", "-1" })).action.@"resume".value.?);
    try testing.expectEqualStrings("no", (try parse(arena, &.{ "resume", "a", "b", "--error", "no" })).action.@"resume".@"error".?);
    try testing.expectEqualStrings("a b", (try parse(arena, &.{ "discover", "a", "b" })).action.discover);
    try testing.expect((try parse(arena, &.{ "mcp", "--allow-mutate" })).action == .mcp);
    try testing.expect((try parse(arena, &.{ "mcp", "--help" })).action == .help);
    for ([_][]const []const u8{
        &.{"exec"},                   &.{ "exec", "a", "b" },         &.{ "exec", "-x" },                            &.{ "exec", "-e" },
        &.{ "exec", "-e", "1", "a" }, &.{ "exec", "--ms", "x", "a" }, &.{ "exec", "--error", "x", "a" },             &.{ "mcp", "a" },
        &.{ "mcp", "-e", "1" },       &.{ "resume", "a" },            &.{ "resume", "a", "b", "1", "--error", "x" }, &.{"build"},
    }) |args| try testing.expectError(error.Usage, parse(arena, args));
    try testing.expect(owns("exec") and owns("mcp") and !owns("wrap"));
}
