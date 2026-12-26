//! Lists, removes and explains lanes that were made before.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("config.zig");
const git = @import("git.zig");
const place = @import("place.zig");
const receipt_ns = @import("receipt.zig");
const stage = @import("stage.zig");
const Receipt = receipt_ns.Receipt;

/// Most lanes that are listed.
pub const MAX_LANES: usize = 10_000;

/// Prints name, state, mode, profile and workspace of every lane, with a tab in
/// between.
pub fn list(owner: *const place.Place, out: *Io.Writer) !void {
    const io = owner.io;
    var root = Io.Dir.cwd().openDir(io, owner.root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return owner.fail("cannot read {s}: {t}", .{ owner.root, err }),
    };
    defer root.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = root.iterate();
    while (try entries.next(io)) |entry| {
        if (!config.isName(entry.name)) continue;
        if (names.items.len == MAX_LANES) return owner.fail("more than {d} lanes in {s}", .{ MAX_LANES, owner.root });
        try names.append(owner.arena, try owner.arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    for (names.items) |name| {
        const layout: place.Layout = try .of(owner.arena, owner.root, name);
        // Other things in the directory are none of our business.
        const receipt = read(owner, &layout) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => continue,
        };
        try out.print("{s}\t", .{name});
        if (try isRunning(io, &layout)) {
            try out.writeAll("running");
        } else if (receipt.state == .running) {
            try out.writeAll("interrupted");
        } else if (receipt.exit_code) |code| {
            try out.print("exit {d}", .{code});
        } else try out.print("signal {s}", .{receipt.command.signal orelse "unknown"});
        try out.print("\t{t}\t{s}\t{s}\n", .{ receipt.mode, receipt.profile, receipt.workspace });
    }
}

/// Removes the lane, its branch and its key. Without `force`, only when nothing
/// is lost with them.
pub fn remove(owner: *const place.Place, name: []const u8, force: bool, out: *Io.Writer) !void {
    const io = owner.io;
    if (!config.isName(name)) return owner.fail("'{s}' cannot be the name of a lane", .{name});
    const layout: place.Layout = try .of(owner.arena, owner.root, name);
    // Without a receipt, it is something else that has nothing to do with lanes.
    const receipt = read(owner, &layout) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return owner.fail("there is no lane {s} in {s}", .{ name, owner.root }),
    };
    if (try isRunning(io, &layout)) return owner.fail("{s} is still running", .{name});
    switch (receipt.mode) {
        // The directory is not ours.
        .in_place => {},
        .staged_files => if (!force and try hasOwnFiles(owner, &layout)) {
            return owner.fail("{s} has files that were not staged, or were changed since; copy them from {s}, or use --force", .{ name, layout.work });
        },
        .git_worktree => try removeWorktree(owner, &layout, &receipt, force, out),
    }
    const cwd = Io.Dir.cwd();
    cwd.deleteFile(io, layout.key) catch |err| if (err != error.FileNotFound) return owner.fail("cannot remove {s}: {t}", .{ layout.key, err });
    cwd.deleteTree(io, layout.dir) catch |err| return owner.fail("cannot remove {s}: {t}", .{ layout.dir, err });
    try out.print("removed {s}\n", .{name});
}

fn removeWorktree(owner: *const place.Place, layout: *const place.Layout, receipt: *const Receipt, force: bool, out: *Io.Writer) !void {
    const info = receipt.git orelse return owner.fail("the receipt of {s} names no repository", .{layout.name});
    const vcs = owner.vcs();
    const has_work = try place.exists(owner.io, layout.work);
    const branch = info.branch orelse return owner.fail("the receipt of {s} names no branch", .{layout.name});
    if (!force and has_work) {
        const dirty = try vcs.isDirty(layout.work) orelse return owner.fail("git cannot tell whether {s} has changes; use --force to remove it anyway", .{layout.work});
        if (dirty) return owner.fail("{s} has changes without a commit in {s}; commit them, or use --force", .{ layout.name, layout.work });
    }

    // After the changes, which could become a commit in between.
    const worktrees = try vcs.worktrees(info.common_dir);
    const registered: ?*const git.Worktree = for (worktrees orelse &.{}) |*worktree| {
        if (worktree.isAt(layout.work)) break worktree;
    } else null;
    for (worktrees orelse &.{}) |*worktree| if (worktree != registered and worktree.branch != null and std.mem.eql(u8, worktree.branch.?, branch)) {
        return owner.fail("{s} is checked out in {s}; choose another branch there first", .{ branch, worktree.path });
    };
    // The worktree can be on a commit that is on no branch. `git` still knows
    // which when the directory is gone, and after that only the receipt does.
    const head = if (registered) |worktree|
        worktree.head
    else if (has_work)
        try vcs.commit(layout.work, "HEAD")
    else
        try vcs.commit(info.common_dir, info.head_commit orelse "");
    const tip = try vcs.commit(info.common_dir, try git.refOf(owner.arena, branch));
    var commits: std.ArrayList([]const u8) = .empty;
    for ([_]?[]const u8{ tip, head }) |found| if (found) |commit| try commits.append(owner.arena, commit);
    const unmerged = if (worktrees == null) null else try vcs.hasUnmerged(info.common_dir, commits.items, branch);
    if (!force) {
        if (unmerged orelse return owner.fail("git cannot tell whether {s} is merged; use --force to remove it anyway", .{branch})) {
            return owner.fail("{s} has commits that no other branch, tag or remote has; merge or push them, or use --force", .{branch});
        }
    }

    // Twice, for a worktree that is locked because making it was interrupted.
    const removed = try vcs.run(info.common_dir, &.{ "worktree", "remove", "--force", "--force", layout.work });
    if (!removed.passed and try place.exists(owner.io, layout.work)) return owner.fail("git could not remove the worktree:\n{s}", .{removed.stderr});
    const commit = tip orelse return;
    const deleted = try vcs.deleteBranch(info.common_dir, branch, commit);
    if (!deleted.passed) return owner.fail("git did not delete {s}, which was at {s}; if it has new commits, remove the lane again to check them:\n{s}", .{ branch, commit, deleted.stderr });
    // Until git cleans up, `git branch <name> <commit>` brings it back.
    if (unmerged orelse true) try out.print("deleted {s}, which was at {s}\n", .{ branch, commit });
}

/// Whether the workspace has more than what was staged.
fn hasOwnFiles(owner: *const place.Place, layout: *const place.Layout) !bool {
    var work = Io.Dir.cwd().openDir(owner.io, layout.work, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer work.close(owner.io);
    // Without a key, nothing says that a file is a copy.
    const items = if (readKey(owner.arena, owner.io, layout.key)) |key| key.items else |err| switch (err) {
        error.FileNotFound => &.{},
        error.OutOfMemory => |e| return e,
        else => return owner.fail("cannot read {s}, which says what was staged: {t}; use --force to remove {s} anyway", .{ layout.key, err, layout.name }),
    };
    return stage.hasOwnFiles(owner.arena, owner.io, work, items);
}

fn readKey(arena: Allocator, io: Io, file: []const u8) !stage.Key {
    return stage.Key.parse(arena, try Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(stage.MAX_KEY_BYTES)));
}

fn read(owner: *const place.Place, layout: *const place.Layout) !Receipt {
    const source = try Io.Dir.cwd().readFileAlloc(owner.io, layout.receipt, owner.arena, .limited(receipt_ns.MAX_BYTES));
    return Receipt.parse(owner.arena, source);
}

/// The system gives the lock back when `jig` ends, in whatever way.
fn isRunning(io: Io, layout: *const place.Layout) !bool {
    const lock = Io.Dir.cwd().openFile(io, layout.lock, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer lock.close(io);
    if (!try lock.tryLock(io, .exclusive)) return true;
    lock.unlock(io);
    return false;
}

/// Prints which staged file is which.
pub fn reveal(arena: Allocator, io: Io, file: []const u8, out: *Io.Writer, log: *Io.Writer) !void {
    const key = readKey(arena, io, file) catch |err| {
        try log.print("jig lane: {s} is no key: {t}\n", .{ file, err });
        return error.Reported;
    };
    try key.reveal(out);
}
