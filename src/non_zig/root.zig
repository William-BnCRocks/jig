//! non_zig: a repo stays Zig, except for the files it says it cannot do without.
//!
//! A file with a banned extension fails the check unless `non_zig_allow.zon`
//! names it with a reason, and an entry whose file is gone fails it too. The
//! list can therefore only shrink, and it says how much is left to port.

pub const check = @import("check.zig");
pub const repo = @import("repo.zig");

test {
    _ = check;
    _ = repo;
}
