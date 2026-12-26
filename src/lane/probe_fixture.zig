//! A program for the tests of `jig lane` to run in a lane. It says what it sees,
//! the same way on every system.

const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    if (args.len < 2) return 2;
    const rest = args[2..];
    const cwd = Io.Dir.cwd();
    const code: u8 = switch (std.meta.stringToEnum(enum { env, cwd, args, exit, write, files, start, wait }, args[1]) orelse return 2) {
        .env => code: {
            for (rest) |name| try out.print("{s}={s}\n", .{ name, init.environ_map.get(name) orelse "(none)" });
            break :code 0;
        },
        .cwd => code: {
            try out.print("{s}\n", .{try cwd.realPathFileAlloc(io, ".", arena)});
            break :code 0;
        },
        .args => code: {
            for (rest) |arg| try out.print("{s}|", .{arg});
            break :code 0;
        },
        .exit => try std.fmt.parseInt(u8, rest[0], 10),
        .write => code: {
            try cwd.writeFile(io, .{ .sub_path = rest[0], .data = rest[1] });
            break :code 0;
        },
        // Each file below the working directory, with its contents.
        .files => code: {
            var dir = try cwd.openDir(io, ".", .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(arena);
            while (try walker.next(io)) |entry| if (entry.kind != .directory) {
                const name = try arena.dupe(u8, entry.path);
                std.mem.replaceScalar(u8, name, '\\', '/');
                try out.print("{s}={s}\n", .{ name, try dir.readFileAlloc(io, entry.path, arena, .limited(4096)) });
            };
            break :code 0;
        },
        // Starts another program by its name, as a build tool does.
        .start => code: {
            const argv = try arena.alloc([]const u8, rest.len);
            for (argv, rest) |*to, from| to.* = from;
            var child = try std.process.spawn(io, .{ .argv = argv });
            break :code switch (try child.wait(io)) {
                .exited => |code| code,
                else => 99,
            };
        },
        // Until the input ends.
        .wait => code: {
            try out.writeAll("ready\n");
            try out.flush();
            var input: [64]u8 = undefined;
            var stdin = Io.File.stdin().readerStreaming(io, &input);
            _ = try stdin.interface.discardRemaining();
            break :code 0;
        },
    };
    try out.flush();
    return code;
}
