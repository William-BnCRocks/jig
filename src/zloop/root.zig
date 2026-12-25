//! zloop: a fast check loop for Zig projects.
//!
//! `zloop check` asks a resident daemon (`zloopd`, one per worktree) for a
//! verdict on the current sources. The daemon keeps an incremental compiler
//! warm and only reports a pass when it can prove that the compiler saw the
//! current inputs.

pub const protocol = @import("protocol.zig");
pub const compact_errors = @import("compact_errors.zig");
pub const log = @import("log.zig");
pub const daemon = @import("daemon.zig");
pub const client = @import("client.zig");
pub const cli = @import("cli.zig");

test {
    _ = protocol;
    _ = compact_errors;
    _ = log;
    _ = daemon;
    _ = client;
    _ = cli;
}
