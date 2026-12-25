//! Contained builds and dependency auditing.
//!
//! Three independent layers, each default-deny:
//! - `policy`: exact-hash grants read from `deps.policy.zon`.
//! - `dep_audit`: static source allowlist for dependency packages.
//! - `runner`: `zig build` inside a `bwrap` sandbox, failing closed.

pub const policy = @import("policy.zig");
pub const dep_audit = @import("dep_audit.zig");
pub const runner = @import("runner.zig");
pub const cli = @import("cli.zig");

test {
    _ = policy;
    _ = dep_audit;
    _ = runner;
    _ = cli;
}
