//! Fast, trustworthy feedback for Zig projects: affected and cached tests,
//! static checks, placement rules, resident compile checks, contained builds, and
//! hints next to compiler errors.

pub const version = "0.1.0";

/// Selects the tests that a change can affect.
pub const affected_tests = @import("affected_tests.zig");
pub const test_deps_graph = @import("test_deps_graph.zig");

/// Cached test commands, single-test runs, and the mutation checker.
pub const test_loop = @import("test_loop/root.zig");

/// Resident incremental compile checks.
pub const zloop = @import("zloop/root.zig");

/// Build-script helper that registers a `zig build check` step.
pub const fast_check = @import("fast_check.zig");

/// Bounded parsing, statistics and formatting for compile-loop timings.
pub const bench_fast_loop = @import("bench_fast_loop.zig");

pub const static_check = @import("static_check.zig");

/// Where code goes: a contract from a config file, its scanner and its text.
pub const placement = @import("placement/root.zig");

/// Holds a repo to Zig, except for files that it lists with a reason.
pub const non_zig = @import("non_zig/root.zig");

/// Tests pages in a headless Chromium, over the Chrome DevTools Protocol.
pub const cdp = @import("cdp/root.zig");

/// Runs the real `zig`, and says next to its errors what to write instead.
pub const wrap = @import("wrap/root.zig");

/// Builds without network or stray writes, and dependency audits.
pub const sandbox = @import("sandbox/root.zig");

test {
    _ = affected_tests;
    _ = test_deps_graph;
    _ = test_loop;
    _ = zloop;
    _ = fast_check;
    _ = bench_fast_loop;
    _ = static_check;
    _ = placement;
    _ = sandbox;
    _ = wrap;
    _ = non_zig;
    _ = cdp;
}
