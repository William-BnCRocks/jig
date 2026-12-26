//! edit: changes to several files that happen completely or not at all.
//!
//! `prepare` works out the new texts in memory and refuses the whole list of
//! operations when one of them does not fit, or when a Zig file would no longer
//! parse. `Prepared.commit` writes them. `commit.zig` says what a crash can leave
//! behind.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const commit = @import("commit.zig");
pub const diff = @import("diff.zig");
pub const paths = @import("paths.zig");
pub const plan = @import("plan.zig");

pub const Op = plan.Op;
pub const Kind = plan.Kind;
pub const Problem = plan.Problem;

/// Most files that one list of operations reads.
pub const MAX_FILES: usize = 4096;
/// Most bytes that they have together.
pub const MAX_TOTAL_BYTES: usize = 256 * 1024 * 1024;
/// Longest diff in a receipt.
pub const MAX_DIFF_BYTES: usize = 64 * 1024;

pub const FileReceipt = struct {
    path: []const u8,
    added: u32,
    removed: u32,
    /// Of the new text, in hex.
    sha256: []const u8,
};

/// What happened, or would happen. Only `diff` is ever cut short.
pub const Receipt = struct {
    /// Every operation fits, and unless this is a dry run, all files are written.
    ok: bool,
    /// The files on disk have changed.
    applied: bool = false,
    /// Every changed Zig file parses.
    ast_ok: bool,
    files_changed: u32,
    /// Lines that are added or removed, whether `diff` shows them or not.
    diff_lines: u32,
    files: []const FileReceipt,
    /// How many places each operation matched.
    matches: []const u32,
    problems: []const Problem,
    diff: []const u8,
    diff_truncated: bool,
};

pub const Prepared = struct {
    receipt: Receipt,
    changes: []const plan.Change,

    /// Writes the files, and says in the receipt how it went. Does nothing when the
    /// receipt already has problems.
    pub fn commitTo(self: *Prepared, arena: Allocator, io: Io, root: Io.Dir) Allocator.Error!void {
        if (!self.receipt.ok) return;
        // Whatever needs memory comes before the first change on disk.
        const problems = try arena.alloc(Problem, self.changes.len + 1);
        const files = try arena.alloc(FileReceipt, self.changes.len);
        const failure = try commit.commit(arena, io, root, self.changes) orelse {
            self.receipt.applied = self.changes.len > 0;
            return;
        };
        problems[0] = .{ .kind = .write, .path = self.changes[failure.index].path, .message = switch (failure.cause) {
            .changed_meanwhile => "the file changed while it was edited; read it again. Nothing was written",
            .not_writable => "the file cannot be written",
            .not_renamed => "the file could not be replaced, and the edit was undone",
        } };
        for (failure.stuck, files[0..failure.stuck.len], problems[1..][0..failure.stuck.len]) |index, *file, *problem| {
            file.* = self.receipt.files[index];
            problem.* = .{ .kind = .rollback, .path = file.path, .message = "the old text could not be written back; the file holds the new one" };
        }
        self.receipt.ok = false;
        self.receipt.applied = failure.stuck.len > 0;
        self.receipt.files = files[0..failure.stuck.len];
        self.receipt.files_changed = @intCast(failure.stuck.len);
        self.receipt.problems = problems[0 .. failure.stuck.len + 1];
    }
};

/// Reads the files behind the operations and works out their new texts. Writes
/// nothing. The result lives in `arena`.
pub fn prepare(gpa: Allocator, arena: Allocator, io: Io, root: Io.Dir, ops: []const Op, max_diff_bytes: usize) !Prepared {
    var reader: Reader = .{ .arena = arena, .io = io, .root = root };
    if (ops.len == 0) try reader.refuse(null, "", "there are no operations");
    if (ops.len > plan.MAX_OPS) try reader.refuse(null, "", "there are more than MAX_OPS operations");
    const targets = try arena.alloc(plan.Target, if (ops.len > plan.MAX_OPS) 0 else ops.len);
    for (targets, ops[0..targets.len], 0..) |*target, op, index| {
        target.* = .{ .op = op, .files = try reader.filesOf(&op, @intCast(index)) };
        target.op.path = paths.normalize(op.path);
    }
    if (reader.problems.items.len > 0) return refused(reader.problems.items, &.{});
    const made = try plan.make(gpa, arena, reader.files.items, targets);
    if (made.problems.len > 0) return refused(made.problems, made.matches);

    var out: diff.Output = .{ .arena = arena, .max_bytes = @min(max_diff_bytes, MAX_DIFF_BYTES) };
    const files = try arena.alloc(FileReceipt, made.changes.len);
    var lines: u32 = 0;
    for (files, made.changes) |*file, *change| {
        const stat = try out.add(change.path, change.before, change.after);
        lines += stat.added + stat.removed;
        file.* = .{ .path = change.path, .added = stat.added, .removed = stat.removed, .sha256 = try digestOf(arena, change.after) };
    }
    return .{ .changes = made.changes, .receipt = .{
        .ok = true,
        .ast_ok = true,
        .files_changed = @intCast(files.len),
        .diff_lines = lines,
        .files = files,
        .matches = made.matches,
        .problems = &.{},
        .diff = out.text.items,
        .diff_truncated = out.truncated,
    } };
}

/// The SHA-256 of a text in hex, as receipts have it.
pub fn digestOf(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(text, &digest, .{});
    return arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

fn refused(problems: []const Problem, matches: []const u32) Prepared {
    const ast_ok = for (problems) |problem| {
        if (problem.kind == .syntax) break false;
    } else true;
    return .{ .changes = &.{}, .receipt = .{
        .ok = false,
        .ast_ok = ast_ok,
        .files_changed = 0,
        .diff_lines = 0,
        .files = &.{},
        .matches = matches,
        .problems = problems,
        .diff = "",
        .diff_truncated = false,
    } };
}

/// Reads each file once, however many operations name it.
const Reader = struct {
    arena: Allocator,
    io: Io,
    root: Io.Dir,
    files: std.ArrayList(plan.File) = .empty,
    known: std.StringHashMapUnmanaged(u32) = .empty,
    total_bytes: usize = 0,
    problems: std.ArrayList(Problem) = .empty,

    pub fn assertInvariants(self: *const Reader) void {
        std.debug.assert(self.files.items.len <= MAX_FILES);
        std.debug.assert(self.problems.items.len <= plan.MAX_PROBLEMS);
    }

    fn refuse(self: *Reader, op: ?u32, path: []const u8, message: []const u8) Allocator.Error!void {
        if (self.problems.items.len < plan.MAX_PROBLEMS) try self.problems.append(self.arena, .{ .kind = .path, .op = op, .path = path, .message = message });
    }

    fn filesOf(self: *Reader, op: *const Op, number: u32) ![]const u32 {
        defer self.assertInvariants();
        const pattern = paths.normalize(op.path);
        if (paths.problem(pattern)) |message| {
            try self.refuse(number, op.path, message);
            return &.{};
        }
        if (op.kind == .exact and (pattern.len == 0 or paths.isGlob(pattern))) {
            try self.refuse(number, op.path, "exact takes the path of one file; use replace_all for several");
            return &.{};
        }
        const found = paths.expand(self.io, self.arena, self.root, pattern) catch |err| return self.explain(number, op.path, err);
        const is_syntax = op.kind == .rename_ident or op.kind == .strip_comments;
        if (found.len == 1 and std.mem.eql(u8, found[0], pattern)) {
            if (is_syntax and plan.modeOf(pattern) == null) try self.refuse(number, op.path, "this operation is for .zig and .zon files");
        } else if (op.kind == .exact) try self.refuse(number, op.path, "exact takes the path of one file");
        var indexes: std.ArrayList(u32) = .empty;
        for (found) |path| {
            if (is_syntax and plan.modeOf(path) == null) continue;
            if (self.known.get(path)) |index| {
                try indexes.append(self.arena, index);
                continue;
            }
            if (self.files.items.len == MAX_FILES) return self.explain(number, op.path, error.TooManyFiles);
            const text = paths.load(self.io, self.arena, self.root, path, plan.MAX_FILE_BYTES) catch |err| return self.explain(number, path, err);
            self.total_bytes += text.len;
            if (self.total_bytes > MAX_TOTAL_BYTES) return self.explain(number, op.path, error.TooManyFiles);
            const index: u32 = @intCast(self.files.items.len);
            try self.files.append(self.arena, .{ .path = path, .text = text });
            try self.known.put(self.arena, path, index);
            try indexes.append(self.arena, index);
        }
        return indexes.items;
    }

    fn explain(self: *Reader, number: u32, path: []const u8, err: anyerror) (Allocator.Error || Io.Cancelable)![]const u32 {
        try self.refuse(number, path, switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.FileNotFound, error.NotDir => "there is no such file",
            error.LinkInPath => "the path goes through a link; name the file itself",
            error.NotAFile => "this is not a regular file",
            error.StreamTooLong => "the file is larger than MAX_FILE_BYTES",
            error.TooManyFiles => "the operations read more than MAX_FILES files or MAX_TOTAL_BYTES bytes",
            else => @errorName(err),
        });
        return &.{};
    }
};

test {
    _ = commit;
    _ = diff;
    _ = paths;
    _ = plan;
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init(files: []const plan.File) !Fixture {
        var self: Fixture = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator) };
        errdefer self.deinit();
        for (files) |file| {
            if (std.fs.path.dirnamePosix(file.path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.text });
        }
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn apply(self: *Fixture, ops: []const Op) !Receipt {
        var prepared = try prepare(testing.allocator, self.arena.allocator(), testing.io, self.tmp.dir, ops, 4096);
        try prepared.commitTo(self.arena.allocator(), testing.io, self.tmp.dir);
        return prepared.receipt;
    }

    fn expect(self: *Fixture, path: []const u8, text: []const u8) !void {
        try testing.expectEqualStrings(text, try self.tmp.dir.readFileAlloc(testing.io, path, self.arena.allocator(), .limited(1 << 20)));
    }
};

test "a rename over a tree is written, with a receipt that matches the disk" {
    var f: Fixture = try .init(&.{
        .{ .path = "src/a.zig", .text = "pub fn old() void {}\n" },
        .{ .path = "src/deep/b.zig", .text = "const a = @import(\"a.zig\");\ntest \"old\" {\n    a.old();\n}\n" },
        .{ .path = "src/c.zig", .text = "// old\n" },
        .{ .path = "src/old.md", .text = "old\n" },
    });
    defer f.deinit();
    const receipt = try f.apply(&.{.{ .kind = .rename_ident, .path = "src", .old = "old", .new = "fresh" }});
    try testing.expect(receipt.ok and receipt.applied and receipt.ast_ok);
    try testing.expectEqual(2, receipt.files_changed);
    try testing.expectEqual(4, receipt.diff_lines);
    try f.expect("src/a.zig", "pub fn fresh() void {}\n");
    try f.expect("src/deep/b.zig", "const a = @import(\"a.zig\");\ntest \"old\" {\n    a.fresh();\n}\n");
    try f.expect("src/c.zig", "// old\n");
    try f.expect("src/old.md", "old\n");
    try testing.expectEqualStrings("src/a.zig", receipt.files[0].path);
    try testing.expectEqualStrings(try digestOf(f.arena.allocator(), "pub fn fresh() void {}\n"), receipt.files[0].sha256);
}

test "nothing is written when one file would not parse" {
    var f: Fixture = try .init(&.{ .{ .path = "a.zig", .text = "const x = 1;\n" }, .{ .path = "b.zig", .text = "const x = 1;\n" } });
    defer f.deinit();
    const receipt = try f.apply(&.{
        .{ .kind = .exact, .path = "a.zig", .old = "1", .new = "2" },
        .{ .kind = .exact, .path = "b.zig", .old = ";", .new = "" },
    });
    try testing.expect(!receipt.ok and !receipt.applied and !receipt.ast_ok);
    try testing.expectEqual(0, receipt.files_changed);
    try testing.expectEqual(.syntax, receipt.problems[0].kind);
    try testing.expectEqualStrings("b.zig", receipt.problems[0].path);
    try f.expect("a.zig", "const x = 1;\n");
    try f.expect("b.zig", "const x = 1;\n");
}

test "a path that leaves the repo spoils the whole list" {
    var f: Fixture = try .init(&.{ .{ .path = "a.txt", .text = "x" }, .{ .path = ".git/config", .text = "x" } });
    defer f.deinit();
    for ([_][]const u8{ "../a.txt", "/etc/hosts", "sub/../../a.txt", ".git/config", "none.txt", "*.txt", "" }) |path| {
        const receipt = try f.apply(&.{
            .{ .kind = .exact, .path = "a.txt", .old = "x", .new = "y" },
            .{ .kind = .exact, .path = path, .old = "x", .new = "y" },
        });
        try testing.expect(!receipt.ok);
        try testing.expectEqual(.path, receipt.problems[0].kind);
        try testing.expectEqual(1, receipt.problems[0].op.?);
    }
    try testing.expect(!(try f.apply(&.{})).ok);
    try f.expect("a.txt", "x");
    try f.expect(".git/config", "x");
    f.tmp.dir.symLink(testing.io, "a.txt", "link.txt", .{}) catch return error.SkipZigTest;
    const receipt = try f.apply(&.{.{ .kind = .exact, .path = "link.txt", .old = "x", .new = "y" }});
    try testing.expectEqualStrings("the path goes through a link; name the file itself", receipt.problems[0].message);
}

test "stripping a tree without comments changes nothing" {
    var f: Fixture = try .init(&.{.{ .path = "a.zig", .text = "const x = 1;\n" }});
    defer f.deinit();
    const receipt = try f.apply(&.{.{ .kind = .strip_comments, .path = "." }});
    try testing.expect(receipt.ok and !receipt.applied);
    try testing.expectEqual(0, receipt.files_changed);
}
