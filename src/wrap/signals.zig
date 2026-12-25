//! Makes a wrapper invisible to signals: what is sent to it reaches the command
//! it runs, and it ends the way that command ended.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const has_signals = builtin.os.tag != .windows and builtin.os.tag != .wasi;
const forwarded = [_]posix.SIG{ .HUP, .INT, .QUIT, .TERM };

/// The running command, or 0.
var target: std.atomic.Value(i32) = .init(0);
/// A signal that came before the command was running, or 0.
var early: std.atomic.Value(u32) = .init(0);

/// Call this before the command is started.
pub fn catchAll() void {
    if (!has_signals) return;
    const action: posix.Sigaction = .{
        .handler = .{ .sigaction = handle },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.SIGINFO | posix.SA.RESTART,
    };
    for (forwarded) |signal| {
        var old: posix.Sigaction = undefined;
        posix.sigaction(signal, null, &old);
        // `nohup` ignores a signal, and the command inherits that.
        if (old.handler.handler == posix.SIG.IGN) continue;
        posix.sigaction(signal, &action, null);
    }
}

fn handle(signal: posix.SIG, info: *const posix.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    // A key such as Ctrl-C goes to the whole process group, so the command has
    // got it already. A second one can mean "stop at once".
    if (info.code > 0) return;
    const pid = target.load(.acquire);
    if (pid > 0) {
        posix.kill(pid, signal) catch {};
    } else early.store(@backingInt(signal), .release);
}

/// Forwards signals to `child` from now on.
pub fn follow(child: *const std.process.Child) void {
    if (!has_signals) return;
    const pid = child.id orelse return;
    target.store(pid, .release);
    const signal = early.swap(0, .acq_rel);
    if (signal != 0) posix.kill(pid, @fromBackingInt(@intCast(signal))) catch {};
}

/// Call this once the command has ended, because its number can be used again.
pub fn unfollow() void {
    target.store(0, .release);
}

/// Ends this process by the signal that ended the command, so that a shell sees
/// no difference. Returns the exit code to use where that is not possible.
pub fn endBy(signal: posix.SIG) u8 {
    if (has_signals) {
        // The core of the command is the one worth keeping.
        posix.setrlimit(.CORE, .{ .cur = 0, .max = 0 }) catch {};
        posix.sigaction(signal, &.{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        }, null);
        posix.raise(signal) catch {};
    }
    return @truncate(128 +% @as(u32, @backingInt(signal)));
}
