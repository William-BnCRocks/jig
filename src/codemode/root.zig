//! codemode: a small typed API for a repo, for scripts instead of single calls.
//!
//! An agent sends one `turret` script that searches, edits and checks, and gets
//! back only what the script returns. Scripts have no other access than the
//! functions in `api.zig`, and those only read unless the host allows more.

pub const api = @import("api.zig");
pub const checks = @import("checks.zig");
pub const cli = @import("cli.zig");
pub const front = @import("front.zig");
pub const mcp = @import("mcp.zig");
pub const run = @import("run.zig");
pub const symbols = @import("symbols.zig");

pub const Answer = front.Answer;
pub const Front = front.Front;
pub const Host = run.Host;
pub const Options = run.Options;

test {
    _ = api;
    _ = checks;
    _ = cli;
    _ = front;
    _ = mcp;
    _ = run;
    _ = symbols;
}
