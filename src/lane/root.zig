//! lane: runs one command in a workspace of its own, and writes down what happened.
//!
//! A lane is a directory next to the checkout, never inside it:
//!
//!     <root>/<name>/work          the worktree, or the staged files
//!     <root>/<name>/tmp           TMPDIR, TEMP and TMP of everything in the lane
//!     <root>/<name>/bin           copies of `jig` that stand in for other programs
//!     <root>/<name>/hits          how often each of those was started
//!     <root>/<name>/receipt.json  what was run, and how it ended
//!     <root>/.keys/<name>.json    which staged file is which
//!
//! `config` describes the profiles in `jig.zon`, `stage` copies files into an
//! empty directory, `shim` is the program behind the names in `bin`, `git` and
//! `place` find out where things are, `receipt` is what stays, `run` does the
//! work of one lane and `manage` lists and removes lanes. `cli` is the command
//! line.
//!
//! A lane keeps things apart. It is no sandbox: a command in it has all the
//! permissions of the caller.

pub const cli = @import("cli.zig");
pub const config = @import("config.zig");
pub const git = @import("git.zig");
pub const manage = @import("manage.zig");
pub const place = @import("place.zig");
pub const receipt = @import("receipt.zig");
pub const run = @import("run.zig");
pub const shim = @import("shim.zig");
pub const stage = @import("stage.zig");

test {
    _ = cli;
    _ = config;
    _ = git;
    _ = manage;
    _ = place;
    _ = receipt;
    _ = run;
    _ = shim;
    _ = stage;
}
