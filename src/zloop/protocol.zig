//! Wire types shared by the zloop client and daemon.
//!
//! One request and one reply travel over each connection. A frame is a u32
//! little-endian payload length followed by a JSON payload.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const PROTOCOL_VERSION: u32 = 1;

pub const MAX_REQUEST_BYTES: u32 = 32 * 1024;
pub const MAX_REPLY_BYTES: u32 = 256 * 1024;
pub const MAX_OPTIONS: usize = 32;
pub const MAX_OPTION_BYTES: usize = 1024;
pub const MAX_SESSION_BYTES: usize = 64;
pub const MAX_STEP_BYTES: usize = 128;

/// Everything zloop writes in a worktree lives below this directory.
pub const LOOP_DIR = ".loop";
/// Relative to the worktree, which keeps it below the socket path limit no
/// matter how deep the worktree is.
pub const SOCKET_PATH = LOOP_DIR ++ "/sock";
/// Names below are relative to `LOOP_DIR`.
pub const SOCKET_NAME = "sock";
pub const LOCK_NAME = "lock";
pub const RUNNER_NAME = "runner.zig";
pub const NONCE_NAME = "nonce.txt";
pub const LAST_DIR = "last";
pub const LOG_DIR = "log";
pub const LOG_OFF_DIR = "log.off";

pub const DEFAULT_STEP = "check";
pub const DEFAULT_SESSION = "default";

/// The process exit code is the verdict.
pub const Verdict = enum(u8) {
    pass = 0,
    fail = 1,
    /// No trustworthy answer. Never treat this as a pass.
    unsettled = 125,

    pub fn exitCode(v: Verdict) u8 {
        return @backingInt(v);
    }
};

/// Exit code for malformed command lines. Distinct from every verdict.
pub const EXIT_USAGE: u8 = 2;

pub const Format = enum { compact, json };

pub const Command = enum { check, hook, stop };

/// Where the verdict came from.
pub const Mode = enum {
    /// The resident compiler had already finished a build.
    warm,
    /// The resident compiler was started for this check.
    cold,
    /// A plain `zig build` produced the verdict.
    oneshot,
};

pub const Request = struct {
    version: u32 = PROTOCOL_VERSION,
    command: Command,
    format: Format = .compact,
    session: []const u8 = DEFAULT_SESSION,
    step: []const u8 = DEFAULT_STEP,
    /// Empty means native.
    target: []const u8 = "",
    /// `-D` options in command line order, without the target.
    options: []const []const u8 = &.{},
    /// Absolute path of the zig executable that the client resolved.
    zig_exe: []const u8 = "zig",
    /// Changes whenever the zig executable is replaced.
    zig_stamp: u64 = 0,
};

pub fn fingerprintText(fp: u64) [16]u8 {
    var text: [16]u8 = undefined;
    _ = std.mem.print(&text, "{x:0>16}", .{fp}) catch unreachable;
    return text;
}

pub const VerdictRecord = struct {
    verdict: Verdict,
    mode: Mode,
    /// Why the check did not settle or which fallback was used. May be empty.
    reason: []const u8 = "",
    fp: u64 = 0,
    errors: u32 = 0,
    causes: u32 = 0,
    wall_us: u64 = 0,
    build_us: u64 = 0,
    run_us: u64 = 0,
    /// Compiler restarts since the previous verdict, not counting the start.
    restarts: u32 = 0,
    /// Whether any input changed since the previous verdict.
    edited: bool = true,
};

pub const Reply = struct {
    version: u32 = PROTOCOL_VERSION,
    record: VerdictRecord,
    /// Already rendered in the requested format.
    text: []const u8,
};

/// Identifies the configuration that a resident compiler was started for.
pub const DaemonKey = struct {
    worktree: []const u8,
    zig_version: []const u8,
    target: []const u8,
    options: []const []const u8,

    /// Every field is length-prefixed so that no two keys share an encoding.
    /// Option order does not matter unless an option is repeated.
    pub fn hash(key: DaemonKey) u64 {
        var h = std.hash.Fnv1a_64.init();
        updateField(&h, key.worktree);
        updateField(&h, key.zig_version);
        updateField(&h, key.target);
        var options_sum: u64 = 0;
        for (key.options, 0..) |option, i| {
            var one = std.hash.Fnv1a_64.init();
            updateField(&one, option);
            // The last of a repeated option wins, so its position matters.
            if (isRepeated(key.options, option)) updateInt(&one, i);
            options_sum +%= one.final();
        }
        updateInt(&h, key.options.len);
        updateInt(&h, options_sum);
        return h.final();
    }

    fn isRepeated(options: []const []const u8, option: []const u8) bool {
        const name = optionName(option);
        var count: usize = 0;
        for (options) |other| count += @intFromBool(std.mem.eql(u8, name, optionName(other)));
        return count > 1;
    }

    fn optionName(option: []const u8) []const u8 {
        return option[0 .. std.mem.findScalar(u8, option, '=') orelse option.len];
    }
};

fn updateField(h: *std.hash.Fnv1a_64, bytes: []const u8) void {
    updateInt(h, bytes.len);
    h.update(bytes);
}

fn updateInt(h: *std.hash.Fnv1a_64, value: u64) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    h.update(&buf);
}

pub const ValidateError = error{InvalidRequest};

/// Checks everything that a peer controls before it reaches a command line.
pub fn validateRequest(r: Request) ValidateError!void {
    if (r.version != PROTOCOL_VERSION) return error.InvalidRequest;
    if (!isValidSession(r.session)) return error.InvalidRequest;
    if (r.step.len == 0 or r.step.len > MAX_STEP_BYTES or r.step[0] == '-') return error.InvalidRequest;
    if (r.target.len > MAX_OPTION_BYTES) return error.InvalidRequest;
    if (r.zig_exe.len == 0 or r.zig_exe.len > std.fs.max_path_bytes) return error.InvalidRequest;
    if (r.options.len > MAX_OPTIONS) return error.InvalidRequest;
    for (r.options) |option| {
        if (option.len <= 2 or option.len > MAX_OPTION_BYTES) return error.InvalidRequest;
        if (!std.mem.startsWith(u8, option, "-D")) return error.InvalidRequest;
    }
}

/// Session ids end up in the log, so only a harmless alphabet is accepted.
pub fn isValidSession(session: []const u8) bool {
    if (session.len == 0 or session.len > MAX_SESSION_BYTES) return false;
    for (session) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

pub const WriteFrameError = Io.Writer.Error || error{FrameTooLong};

/// `scratch` must hold the encoded payload.
pub fn writeFrame(w: *Io.Writer, value: anytype, scratch: []u8) WriteFrameError!void {
    var payload: Io.Writer = .fixed(scratch);
    std.json.Stringify.value(value, .{}, &payload) catch return error.FrameTooLong;
    try w.writeInt(u32, @intCast(payload.end), .little);
    try w.writeAll(payload.buffered());
    try w.flush();
}

pub const ReadFrameError = Io.Reader.Error || error{ FrameTooLong, InvalidFrame, OutOfMemory };

/// Strings in the result are allocated in `arena`.
pub fn readFrame(comptime T: type, arena: Allocator, r: *Io.Reader, max_bytes: u32) ReadFrameError!T {
    const len = try r.takeInt(u32, .little);
    if (len > max_bytes) return error.FrameTooLong;
    const payload = try arena.alloc(u8, len);
    try r.readSliceAll(payload);
    return std.json.parseFromSliceLeaky(T, arena, payload, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidFrame,
    };
}

test "verdict exit codes are the documented contract" {
    try std.testing.expectEqual(@as(u8, 0), Verdict.pass.exitCode());
    try std.testing.expectEqual(@as(u8, 1), Verdict.fail.exitCode());
    try std.testing.expectEqual(@as(u8, 125), Verdict.unsettled.exitCode());
    try std.testing.expect(EXIT_USAGE != 0 and EXIT_USAGE != 1 and EXIT_USAGE != 125);
}

test "frames round-trip" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const request: Request = .{
        .command = .check,
        .format = .json,
        .session = "s-1",
        .target = "x86_64-linux",
        .options = &.{ "-Dfoo=\"a b\"", "-Dbar" },
        .zig_stamp = std.math.maxInt(u64),
    };
    var scratch: [4096]u8 = undefined;
    var wire: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&wire);
    try writeFrame(&w, request, &scratch);
    var r: Io.Reader = .fixed(w.buffered());
    const got = try readFrame(Request, arena_state.allocator(), &r, MAX_REQUEST_BYTES);
    try std.testing.expectEqualDeep(request, got);
}

test "bad frames are rejected" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var huge: Io.Reader = .fixed("\xff\xff\xff\xff");
    try std.testing.expectError(error.FrameTooLong, readFrame(Request, arena, &huge, MAX_REQUEST_BYTES));
    var short: Io.Reader = .fixed("\x10\x00\x00\x00{}");
    try std.testing.expectError(error.EndOfStream, readFrame(Request, arena, &short, MAX_REQUEST_BYTES));
    var garbage: Io.Reader = .fixed("\x02\x00\x00\x00[]");
    try std.testing.expectError(error.InvalidFrame, readFrame(Request, arena, &garbage, MAX_REQUEST_BYTES));
    var small: [8]u8 = undefined;
    var wire: [64]u8 = undefined;
    var w: Io.Writer = .fixed(&wire);
    try std.testing.expectError(error.FrameTooLong, writeFrame(&w, Request{ .command = .stop }, &small));
}

test "requests are validated" {
    try validateRequest(.{ .command = .check, .options = &.{"-Dfoo=1"} });
    const bad = [_]Request{
        .{ .command = .check, .version = PROTOCOL_VERSION + 1 },
        .{ .command = .check, .session = "" },
        .{ .command = .check, .session = "a b" },
        .{ .command = .check, .session = &@as([MAX_SESSION_BYTES + 1]u8, @splat('x')) },
        .{ .command = .check, .step = "--build-file" },
        .{ .command = .check, .options = &.{"--prefix"} },
        .{ .command = .check, .options = &.{"-D"} },
        .{ .command = .check, .zig_exe = "" },
    };
    for (bad) |request| try std.testing.expectError(error.InvalidRequest, validateRequest(request));
}

test "daemon key covers every field" {
    const base: DaemonKey = .{ .worktree = "/w", .zig_version = "0.17.1", .target = "", .options = &.{ "-Da", "-Db" } };
    var other = base;
    other.worktree = "/w2";
    try std.testing.expect(base.hash() != other.hash());
    other = base;
    other.zig_version = "0.17.2";
    try std.testing.expect(base.hash() != other.hash());
    other = base;
    other.target = "wasm32-wasi";
    try std.testing.expect(base.hash() != other.hash());
    other = base;
    other.options = &.{"-Da-Db"};
    try std.testing.expect(base.hash() != other.hash());
    other = base;
    other.options = &.{ "-Db", "-Da" };
    try std.testing.expectEqual(base.hash(), other.hash());
    var first = base;
    first.options = &.{ "-Da=1", "-Da=2" };
    other.options = &.{ "-Da=2", "-Da=1" };
    try std.testing.expect(first.hash() != other.hash());
}
