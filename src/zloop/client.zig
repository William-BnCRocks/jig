//! One-shot client. Starts the daemon when there is none and decides alone
//! when no daemon can be had.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const protocol = @import("protocol.zig");
const daemon = @import("daemon.zig");
const Request = protocol.Request;

pub const START_DEADLINE_MS: i64 = 3 * std.time.ms_per_s;
const RETRY_MS: i64 = 2;
pub const MAX_PARENT_DIRS: usize = 256;

pub const Result = struct {
    reply: protocol.Reply,
    /// The daemon logs its own verdicts. Others are left to the caller.
    needs_log: bool,
};

/// Finds the closest directory at or above `start` that has a `build.zig`.
/// Returns a prefix of `start`, which must be absolute.
pub fn findWorktree(io: Io, start: []const u8) ?[]const u8 {
    var path = start;
    for (0..MAX_PARENT_DIRS) |_| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const candidate = std.mem.print(&buffer, "{s}/build.zig", .{std.mem.trimEnd(u8, path, "/")}) catch return null;
        if (Io.Dir.accessAbsolute(io, candidate, .{})) |_| return path else |_| {}
        path = std.fs.path.dirname(path) orelse return null;
    }
    return null;
}

pub const Zig = struct { exe: []const u8, stamp: u64 };

/// Resolves the `zig` on `search_path` to a real file and stamps it, so that
/// the daemon notices a toolchain change.
pub fn findZig(arena: Allocator, io: Io, search_path: []const u8) !Zig {
    var dirs = std.mem.tokenizeScalar(u8, search_path, std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        const candidate = try std.fs.path.join(arena, &.{ dir, "zig" });
        Io.Dir.cwd().access(io, candidate, .{ .execute = true }) catch continue;
        const real = Io.Dir.cwd().realPathFileAlloc(io, candidate, arena) catch continue;
        // `jig` stands in for the compiler here, which comes later in the path.
        if (std.mem.eql(u8, std.fs.path.stem(real), "jig")) continue;
        const stat = Io.Dir.cwd().statFile(io, real, .{}) catch continue;
        if (stat.kind != .file) continue;
        var h = std.hash.Wyhash.init(0);
        h.update(real);
        h.update(std.mem.asBytes(&stat.size));
        h.update(std.mem.asBytes(&@as(i64, @truncate(stat.mtime.nanoseconds))));
        h.update(std.mem.asBytes(&@as(u64, @intCast(stat.inode))));
        return .{ .exe = real, .stamp = h.final() };
    }
    return error.ZigNotFound;
}

/// The current directory must be `worktree`.
pub fn check(gpa: Allocator, arena: Allocator, io: Io, worktree: []const u8, request: Request) !Result {
    if (ask(arena, io, request)) |reply| {
        return .{ .reply = reply, .needs_log = false };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    if (startDaemon(arena, io, worktree)) |_| {
        if (ask(arena, io, request)) |reply| {
            return .{ .reply = reply, .needs_log = false };
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    return .{ .reply = try checkAlone(gpa, arena, io, worktree, request), .needs_log = true };
}

/// Returns null if no daemon is running.
pub fn stop(arena: Allocator, io: Io) !?protocol.Reply {
    return ask(arena, io, .{ .command = .stop }) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => null,
        else => |e| return e,
    };
}

fn ask(arena: Allocator, io: Io, request: Request) !protocol.Reply {
    const address = try Io.net.UnixAddress.init(protocol.SOCKET_PATH);
    const stream = try address.connect(io);
    defer stream.close(io);
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    const scratch = try arena.alloc(u8, protocol.MAX_REQUEST_BYTES);
    try protocol.writeFrame(&writer.interface, request, scratch);
    // The daemon bounds every check. If it dies instead, the read ends.
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    const reply = try protocol.readFrame(protocol.Reply, arena, &reader.interface, protocol.MAX_REPLY_BYTES);
    if (reply.version != protocol.PROTOCOL_VERSION) return error.VersionMismatch;
    return reply;
}

fn startDaemon(arena: Allocator, io: Io, worktree: []const u8) !void {
    // Saves the wait for a daemon that would exit right away.
    if (!daemon.hasFreeSlot(io)) return error.TooManyDaemons;
    const exe = try std.process.executablePathAlloc(io, arena);
    // The child outlives this process. Inherited standard streams would keep
    // the caller's pipes open.
    _ = try std.process.spawn(io, .{
        .argv = &.{ exe, "daemon" },
        .cwd = .{ .path = worktree },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const address = try Io.net.UnixAddress.init(protocol.SOCKET_PATH);
    var waited: i64 = 0;
    while (waited < START_DEADLINE_MS) : (waited += RETRY_MS) {
        if (address.connect(io)) |stream| {
            stream.close(io);
            return;
        } else |_| {}
        try io.sleep(.fromMilliseconds(RETRY_MS), .awake);
    }
    return error.DaemonDidNotStart;
}

fn checkAlone(gpa: Allocator, arena: Allocator, io: Io, worktree: []const u8, request: Request) !protocol.Reply {
    var root = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var loop_dir = try daemon.openLoopDir(io, root);
    defer loop_dir.close(io);
    var checker: daemon.Checker = .{
        .gpa = gpa,
        .io = io,
        .root = root,
        .loop_dir = loop_dir,
        .worktree = worktree,
        .allow_resident = false,
    };
    defer checker.deinit();
    var outcome = try checker.check(arena, request);
    return daemon.finishReply(arena, io, loop_dir, request, &outcome);
}

const testing = std.testing;

test "the worktree is the closest directory with a build file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "outer/inner/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/build.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/inner/build.zig", .data = "" });
    const inner = try tmp.dir.realPathFileAlloc(io, "outer/inner", testing.allocator);
    defer testing.allocator.free(inner);
    const src = try tmp.dir.realPathFileAlloc(io, "outer/inner/src", testing.allocator);
    defer testing.allocator.free(src);
    try testing.expectEqualStrings(inner, findWorktree(io, src).?);
    try testing.expectEqualStrings(inner, findWorktree(io, inner).?);
    try testing.expectEqualStrings(std.fs.path.dirname(inner).?, findWorktree(io, std.fs.path.dirname(inner).?).?);
}

test "zig is resolved through symlinks and stamped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/zig", .data = "1", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.symLink(io, "../real/zig", "bin/zig", .{});
    const bin = try tmp.dir.realPathFileAlloc(io, "bin", arena);
    try tmp.dir.createDirPath(io, "wrapper");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/jig", .data = "", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.symLink(io, "../real/jig", "wrapper/zig", .{});
    const wrapper = try tmp.dir.realPathFileAlloc(io, "wrapper", arena);
    const search_path = try std.fmt.allocPrint(arena, "/nonexistent:{s}:{s}", .{ wrapper, bin });
    const first = try findZig(arena, io, search_path);
    try testing.expect(std.mem.endsWith(u8, first.exe, "/real/zig"));
    try tmp.dir.writeFile(io, .{ .sub_path = "real/zig", .data = "22" });
    const second = try findZig(arena, io, search_path);
    try testing.expect(first.stamp != second.stamp);
    try testing.expectError(error.ZigNotFound, findZig(arena, io, "/nonexistent"));
}
