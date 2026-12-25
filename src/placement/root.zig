//! placement: where code goes, as a contract that has to prove itself.
//!
//! A project writes its rules into a config file, see `contract.Config`. The
//! `AGENTS.md` block, the launch brief and the scanner all come from that file.
//! A rule whose ban misses its planted mistake, or whose lookalike is reported,
//! makes the whole contract unusable.

pub const contract = @import("contract.zig");
pub const luau = @import("luau.zig");
pub const members = @import("members.zig");
pub const prove = @import("prove.zig");
pub const render = @import("render.zig");
pub const repo = @import("repo.zig");
pub const scan = @import("scan.zig");

test {
    _ = contract;
    _ = luau;
    _ = members;
    _ = prove;
    _ = render;
    _ = repo;
    _ = scan;
}
