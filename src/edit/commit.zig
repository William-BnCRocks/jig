//! Writes a set of changed files, all of them or none.
//!
//! Every new text is first written to a temporary file next to its target and
//! flushed to disk. Only then are the files renamed into place, one after the
//! other. When a rename fails, the files before it get their old text back.
//!
//! No common file system renames several files at once. A crash of the machine or
//! a kill between two renames therefore leaves some files new and the rest old.
//! Each file on its own is always whole, and temporary files with 16 hex digits
//! as their name can stay behind. Another process that looks in that moment sees
//! the same mix.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const paths = @import("paths.zig");
const plan = @import("plan.zig");
const Change = plan.Change;

pub const Failure = struct {
    /// Index of the change that failed.
    index: usize,
    cause: Cause,
    /// Changes that are in place although the commit failed, because the old text
    /// could not be written back. Almost always empty.
    stuck: []const usize = &.{},

    pub const Cause = enum { changed_meanwhile, not_writable, not_renamed };
};

/// Returns null when every change is in place. Allocates before the first rename
/// only, so running out of memory changes nothing.
pub fn commit(arena: Allocator, io: Io, root: Io.Dir, changes: []const Change) Allocator.Error!?Failure {
    const pending = try arena.alloc(Pending, changes.len);
    const stuck = try arena.alloc(usize, changes.len);
    // A cancellation in the middle would cancel the way back too.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);

    var ready: usize = 0;
    defer for (pending[0..ready]) |*own| own.file.deinit(io);
    for (changes, pending, 0..) |*change, *own, index| {
        const stat = paths.statPlain(io, root, change.path) catch return .{ .index = index, .cause = .not_writable };
        own.permissions = stat.permissions;
        own.file = prepare(io, root, change.path, change.after, stat.permissions) catch return .{ .index = index, .cause = .not_writable };
        ready += 1;
    }
    // As late as possible, so that nobody's work in the meantime is lost.
    for (changes, 0..) |*change, index| {
        if (!try isUnchanged(arena, io, root, change)) return .{ .index = index, .cause = .changed_meanwhile };
    }
    for (pending, 0..) |*own, index| {
        own.file.replace(io) catch {
            var count: usize = 0;
            for (changes[0..index], pending[0..index], 0..) |*change, done, at| {
                restore(io, root, change, done.permissions) catch {
                    stuck[count] = at;
                    count += 1;
                };
            }
            return .{ .index = index, .cause = .not_renamed, .stuck = stuck[0..count] };
        };
    }
    return null;
}

const Pending = struct { file: Io.File.Atomic, permissions: Io.File.Permissions };

fn prepare(io: Io, root: Io.Dir, path: []const u8, text: []const u8, permissions: Io.File.Permissions) !Io.File.Atomic {
    var file = try root.createFileAtomic(io, path, .{ .replace = true, .permissions = permissions });
    errdefer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.file.sync(io);
    return file;
}

fn restore(io: Io, root: Io.Dir, change: *const Change, permissions: Io.File.Permissions) !void {
    var file = try prepare(io, root, change.path, change.before, permissions);
    defer file.deinit(io);
    try file.replace(io);
}

fn isUnchanged(arena: Allocator, io: Io, root: Io.Dir, change: *const Change) Allocator.Error!bool {
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    const text = paths.load(io, scratch.allocator(), root, change.path, plan.MAX_FILE_BYTES) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return false,
    };
    return std.mem.eql(u8, text, change.before);
}

const testing = std.testing;

/// Fails renames, to stand in for a disk that gives up half way.
const Faulty = struct {
    vtable: Io.VTable,
    renames: usize = 0,
    /// The renames that fail, counted from zero.
    first: usize,
    count: usize,

    var self: *Faulty = undefined;

    fn io(faulty: *Faulty) Io {
        faulty.vtable = testing.io.vtable.*;
        faulty.vtable.dirRename = rename;
        self = faulty;
        return .{ .userdata = testing.io.userdata, .vtable = &faulty.vtable };
    }

    fn rename(userdata: ?*anyopaque, old_dir: Io.Dir, old: []const u8, new_dir: Io.Dir, new: []const u8) Io.Dir.RenameError!void {
        defer self.renames += 1;
        if (self.renames >= self.first and self.renames - self.first < self.count) return error.HardwareFailure;
        return testing.io.vtable.dirRename(userdata, old_dir, old, new_dir, new);
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    const changes = [_]Change{
        .{ .path = "a", .before = "a0", .after = "a1" },
        .{ .path = "b", .before = "b0", .after = "b1" },
        .{ .path = "sub/c", .before = "c0", .after = "c1" },
    };

    fn init() !Fixture {
        var self: Fixture = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator) };
        errdefer self.deinit();
        try self.tmp.dir.createDirPath(testing.io, "sub");
        for (changes) |change| try self.tmp.dir.writeFile(testing.io, .{ .sub_path = change.path, .data = change.before });
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Also checks that no temporary file is left.
    fn expect(self: *Fixture, texts: [3][]const u8) !void {
        const arena = self.arena.allocator();
        for (changes, texts) |change, text| {
            try testing.expectEqualStrings(text, try self.tmp.dir.readFileAlloc(testing.io, change.path, arena, .limited(100)));
        }
        try testing.expectEqual(3, (try paths.expand(testing.io, arena, self.tmp.dir, "")).len);
    }
};

test "all files are written" {
    var f: Fixture = try .init();
    defer f.deinit();
    try testing.expectEqual(null, try commit(f.arena.allocator(), testing.io, f.tmp.dir, &Fixture.changes));
    try f.expect(.{ "a1", "b1", "c1" });
}

test "a rename that fails undoes the ones before it" {
    for (0..3) |first| {
        var f: Fixture = try .init();
        defer f.deinit();
        var faulty: Faulty = .{ .vtable = undefined, .first = first, .count = 1 };
        const failure = (try commit(f.arena.allocator(), faulty.io(), f.tmp.dir, &Fixture.changes)).?;
        try testing.expectEqual(first, failure.index);
        try testing.expectEqual(.not_renamed, failure.cause);
        try testing.expectEqual(0, failure.stuck.len);
        try testing.expectEqual(first + 1 + first, faulty.renames);
        try f.expect(.{ "a0", "b0", "c0" });
    }
}

test "a file that cannot be put back is named" {
    var f: Fixture = try .init();
    defer f.deinit();
    var faulty: Faulty = .{ .vtable = undefined, .first = 2, .count = 2 };
    const failure = (try commit(f.arena.allocator(), faulty.io(), f.tmp.dir, &Fixture.changes)).?;
    try testing.expectEqualDeep(@as([]const usize, &.{0}), failure.stuck);
    try f.expect(.{ "a1", "b0", "c0" });
}

test "a file that changed meanwhile, or is gone, stops everything" {
    var f: Fixture = try .init();
    defer f.deinit();
    const arena = f.arena.allocator();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/c", .data = "mine" });
    try testing.expectEqualDeep(@as(?Failure, .{ .index = 2, .cause = .changed_meanwhile }), try commit(arena, testing.io, f.tmp.dir, &Fixture.changes));
    try f.expect(.{ "a0", "b0", "mine" });
    const gone = Fixture.changes ++ [_]Change{.{ .path = "d", .before = "", .after = "x" }};
    try testing.expectEqualDeep(@as(?Failure, .{ .index = 3, .cause = .not_writable }), try commit(arena, testing.io, f.tmp.dir, &gone));
    try f.expect(.{ "a0", "b0", "mine" });
}

test "permissions are kept" {
    if (!@hasDecl(Io.File.Permissions, "fromMode")) return error.SkipZigTest;
    var f: Fixture = try .init();
    defer f.deinit();
    try f.tmp.dir.setFilePermissions(testing.io, "a", .fromMode(0o750), .{});
    try testing.expectEqual(null, try commit(f.arena.allocator(), testing.io, f.tmp.dir, Fixture.changes[0..1]));
    try testing.expectEqual(0o750, (try f.tmp.dir.statFile(testing.io, "a", .{})).permissions.toMode() & 0o777);
}
