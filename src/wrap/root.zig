//! wrap: runs the real `zig` and says, next to its errors, what to write instead.
//!
//! Exit code, stdout and stderr stay those of `zig`. What is added goes to the
//! end of stderr, at most `hints.MAX_HINTS` lines that start with `hints.PREFIX`.
//!
//! `hints` matches compiler errors against a list from a config file, `plan`
//! decides which commands are watched at all, `locate` finds the compiler behind
//! the wrapper, `placement_check` adds the project's own rules, and `run` puts
//! them together. `prove` checks that a list of hints is true.

pub const hints = @import("hints.zig");
pub const locate = @import("locate.zig");
pub const placement_check = @import("placement_check.zig");
pub const plan = @import("plan.zig");
pub const prove = @import("prove.zig");
pub const run = @import("run.zig");
pub const signals = @import("signals.zig");

test {
    _ = hints;
    _ = locate;
    _ = placement_check;
    _ = plan;
    _ = prove;
    _ = run;
    _ = signals;
}
