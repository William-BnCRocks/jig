//! Copies named files into an empty directory, for a command that must see them
//! and nothing else about where they come from.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;
const receipt = @import("receipt.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Most files in one lane.
pub const MAX_FILES: usize = 10_000;
/// Longest extension that a neutral name keeps.
const MAX_EXTENSION_BYTES: usize = 16;
/// Largest key read.
pub const MAX_KEY_BYTES: usize = 16 * 1024 * 1024;

/// Every staged file was last changed on 2000-01-01, so that the time says
/// nothing.
const neutral_time: Io.Timestamp = .fromNanoseconds(946_684_800 * std.time.ns_per_s);

pub const Side = enum { A, B };

pub const Item = struct {
    /// Path in the workspace, with `/`.
    staged: []const u8,
    /// Path as it was given.
    source: []const u8,
    pair: ?usize = null,
    side: ?Side = null,
    /// SHA-256 of the contents, in hex. Null until it is copied.
    digest: ?[]const u8 = null,
};

/// Says which staged file is which. Kept away from the staged files.
pub const Key = struct {
    version: u32 = key_version,
    lane: receipt.Lane,
    neutral_names: bool,
    shuffled: bool,
    items: []const Item,

    const key_version: u32 = 1;

    pub fn parse(arena: Allocator, source: []const u8) !Key {
        const key = try std.json.parseFromSliceLeaky(Key, arena, source, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return if (key.version == key_version) key else error.UnknownVersion;
    }

    /// One line for each pair, and one for each other file.
    pub fn reveal(self: *const Key, out: *Io.Writer) Io.Writer.Error!void {
        for (self.items) |item| {
            const pair = item.pair orelse {
                try out.print("{s} = {s}\n", .{ item.staged, item.source });
                continue;
            };
            const side = item.side orelse .A;
            if (side == .A) try out.print("pair-{d:0>2}: ", .{pair});
            try out.print("{t} = {s}{s}", .{ side, item.source, if (side == .A) ", " else "\n" });
        }
    }
};

pub const Request = struct {
    files: []const []const u8 = &.{},
    pairs: []const [2][]const u8 = &.{},
    neutral_names: bool = false,
    /// For each pair, whether the second file becomes A.
    swapped: []const bool,
};

pub const PlanError = Allocator.Error || error{ TooManyFiles, NoFileName, GitDirectory };

/// Names the copies. The order says nothing about which file of a pair was
/// given first, because the files are made in this order.
pub fn plan(arena: Allocator, request: Request) PlanError![]const Item {
    std.debug.assert(request.swapped.len == request.pairs.len);
    if (request.files.len > MAX_FILES or request.pairs.len > MAX_FILES) return error.TooManyFiles;
    var items: std.ArrayList(Item) = .empty;
    for (request.files, 1..) |source, number| {
        const name = try plainName(arena, source);
        try items.append(arena, .{
            .source = source,
            .staged = if (request.neutral_names) try arena.print("file-{d:0>2}{s}", .{ number, extensionOf(source) }) else name,
        });
    }
    for (request.pairs, request.swapped, 1..) |given, is_swapped, number| {
        const pair: [2][]const u8 = if (is_swapped) .{ given[1], given[0] } else given;
        const extension = extensionOf(pair[0]);
        // Different ones would tell the two apart.
        const shared = if (std.mem.eql(u8, extension, extensionOf(pair[1]))) extension else "";
        for (pair, [_]Side{ .A, .B }) |source, side| {
            _ = try plainName(arena, source);
            try items.append(arena, .{
                .source = source,
                .pair = number,
                .side = side,
                .staged = if (request.neutral_names)
                    try arena.print("pair-{d:0>2}/{t}{s}", .{ number, side, shared })
                else
                    try arena.print("pair-{d:0>2}/{t}/{s}", .{ number, side, path.basename(source) }),
            });
        }
    }
    return items.items;
}

/// A path below the working directory keeps its directories. Any other file goes
/// by its name.
fn plainName(arena: Allocator, source: []const u8) PlanError![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var leaves = path.isAbsolute(source);
    var it = std.mem.tokenizeAny(u8, source, separators);
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) leaves = true;
        // It would make a repository of the workspace.
        if (std.ascii.eqlIgnoreCase(part, ".git")) return error.GitDirectory;
        try parts.append(arena, part);
    }
    const name = parts.getLastOrNull() orelse return error.NoFileName;
    if (std.mem.eql(u8, name, "..")) return error.NoFileName;
    return if (leaves) name else std.mem.join(arena, "/", parts.items);
}

const separators = if (builtin.os.tag == .windows) "/\\" else "/";

fn extensionOf(source: []const u8) []const u8 {
    const extension = path.extension(source);
    if (extension.len < 2 or extension.len > MAX_EXTENSION_BYTES) return "";
    for (extension[1..]) |c| if (!std.ascii.isAlphanumeric(c)) return "";
    return extension;
}

/// Copies one file, from below `from` unless its path is absolute, and returns
/// the digest of it. Fails for anything but a regular file, and for a link
/// anywhere in the path that was given.
pub fn copy(arena: Allocator, io: Io, from: []const u8, to: Io.Dir, item: *const Item) ![]const u8 {
    const cwd = Io.Dir.cwd();
    const is_absolute = path.isAbsolute(item.source);
    var parent = path.dirname(item.source);
    while (parent) |dir| {
        parent = path.dirname(dir);
        // The root of a file system is no link.
        if (is_absolute and parent == null) break;
        const own = if (is_absolute) dir else try path.join(arena, &.{ from, dir });
        const stat = try cwd.statFile(io, own, .{ .follow_symlinks = false });
        if (stat.kind == .sym_link) return error.IsLink;
    }
    const source = if (is_absolute) item.source else try path.join(arena, &.{ from, item.source });
    // Before it is opened, which would wait for the other end of a pipe.
    try expectRegular(try cwd.statFile(io, source, .{ .follow_symlinks = false }));
    const input = try cwd.openFile(io, source, .{ .follow_symlinks = false });
    defer input.close(io);
    try expectRegular(try input.stat(io));

    if (path.dirnamePosix(item.staged)) |dir| try to.createDirPath(io, dir);
    const output = try to.createFile(io, item.staged, .{ .exclusive = true });
    defer output.close(io);
    const digest = try pass(arena, io, input, output);
    try output.setTimestamps(io, .{ .access_timestamp = .{ .new = neutral_time }, .modify_timestamp = .{ .new = neutral_time } });
    return digest;
}

/// Reads all of `input`, writes it to `output` if there is one, and returns the
/// digest of exactly those bytes.
fn pass(arena: Allocator, io: Io, input: Io.File, output: ?Io.File) ![]const u8 {
    var reader = input.readerStreaming(io, &.{});
    var hasher: Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const count = reader.interface.readSliceShort(&buffer) catch return reader.err.?;
        hasher.update(buffer[0..count]);
        if (output) |file| try file.writeStreamingAll(io, buffer[0..count]);
        if (count < buffer.len) break;
    }
    return arena.dupe(u8, &std.fmt.bytesToHex(hasher.finalResult(), .lower));
}

fn expectRegular(stat: Io.File.Stat) error{ IsLink, NotRegularFile }!void {
    switch (stat.kind) {
        .file => {},
        .sym_link => return error.IsLink,
        else => return error.NotRegularFile,
    }
}

/// Call this after the last copy, because every new file changes its directory.
pub fn hideTimes(arena: Allocator, io: Io, work: Io.Dir) !void {
    // std cannot do it there, and only the time of the copy is seen.
    if (builtin.os.tag == .windows) return;
    var walker = try work.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) try hideTime(io, work, entry.path);
    }
    try hideTime(io, work, ".");
}

fn hideTime(io: Io, work: Io.Dir, dir: []const u8) !void {
    try work.setTimestamps(io, dir, .{ .access_timestamp = .{ .new = neutral_time }, .modify_timestamp = .{ .new = neutral_time } });
}

/// Whether there is a file in `work` that is not one of `items` with the contents
/// that were staged. The time of a file proves nothing, because `cp -p` and many
/// editors keep it.
pub fn hasOwnFiles(arena: Allocator, io: Io, work: Io.Dir, items: []const Item) !bool {
    var staged: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (items) |*item| if (item.digest) |digest| try staged.put(arena, item.staged, digest);
    var walker = try work.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const name = try arena.dupe(u8, entry.path);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, name, '\\', '/');
        const digest = staged.get(name) orelse return true;
        if ((try work.statFile(io, name, .{ .follow_symlinks = false })).kind != .file) return true;
        const file = try work.openFile(io, name, .{ .follow_symlinks = false });
        defer file.close(io);
        if (!std.mem.eql(u8, digest, try pass(arena, io, file, null))) return true;
    }
    return false;
}

const testing = std.testing;

const Expected = struct { []const u8, []const u8 };

fn expectPlan(expected: []const Expected, request: Request) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const items = try plan(arena_state.allocator(), request);
    try testing.expectEqual(expected.len, items.len);
    for (expected, items) |want, item| {
        try testing.expectEqualStrings(want[0], item.staged);
        try testing.expectEqualStrings(want[1], item.source);
    }
}

test "files keep their path below the working directory, and their name otherwise" {
    try expectPlan(&.{
        .{ "src/a.zig", "./src/a.zig" },
        .{ "b.zig", "../other/b.zig" },
        .{ "pair-01/A/x.zig", "old/x.zig" },
        .{ "pair-01/B/x.zig", "new/x.zig" },
    }, .{ .files = &.{ "./src/a.zig", "../other/b.zig" }, .pairs = &.{.{ "old/x.zig", "new/x.zig" }}, .swapped = &.{false} });
}

test "neutral names say nothing about the source" {
    try expectPlan(&.{
        .{ "file-01.md", "secret/plan.md" },
        .{ "file-02", "Makefile" },
        .{ "pair-01/A.zig", "new/x.zig" },
        .{ "pair-01/B.zig", "old/x.zig" },
        .{ "pair-02/A", "a.zig" },
        .{ "pair-02/B", "a.rs" },
    }, .{
        .files = &.{ "secret/plan.md", "Makefile" },
        .pairs = &.{ .{ "old/x.zig", "new/x.zig" }, .{ "a.zig", "a.rs" } },
        .neutral_names = true,
        .swapped = &.{ true, false },
    });
}

test "a path without a file, or into a repository, is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_]Expected{ .{ "", "" }, .{ "..", "" }, .{ "a/..", "" }, .{ ".", "" } }) |case| {
        try testing.expectError(error.NoFileName, plan(arena_state.allocator(), .{ .files = &.{case[0]}, .swapped = &.{} }));
    }
    for ([_][]const u8{ ".git/config", "a/.GIT", "../b/.git/HEAD" }) |source| {
        try testing.expectError(error.GitDirectory, plan(arena_state.allocator(), .{ .files = &.{source}, .swapped = &.{}, .neutral_names = true }));
    }
}

test "a key says which file is which" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const key: Key = .{
        .lane = .{ .id = "0", .name = "a" },
        .neutral_names = true,
        .shuffled = true,
        .items = try plan(arena, .{ .files = &.{"n.md"}, .pairs = &.{.{ "old.zig", "new.zig" }}, .swapped = &.{true}, .neutral_names = true }),
    };
    const parsed = try Key.parse(arena, try std.json.Stringify.valueAlloc(arena, key, .{}));
    try testing.expectEqualDeep(key, parsed);
    var out: Io.Writer.Allocating = .init(arena);
    try parsed.reveal(&out.writer);
    try testing.expectEqualStrings("file-01.md = n.md\npair-01: A = new.zig, B = old.zig\n", out.written());
}

/// Through the file, because std cannot do it by a path on Windows.
fn hideFileTime(io: Io, dir: Io.Dir, name: []const u8) !void {
    const file = try dir.openFile(io, name, .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = neutral_time } });
}

test "a copy has the contents and nothing else, and a changed one is noticed whatever its time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "src");
    // More than one buffer.
    const contents = try arena.alloc(u8, 200_000);
    for (contents, 0..) |*byte, index| byte.* = @truncate(index *% 31);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = contents });
    var work = try tmp.dir.createDirPathOpen(io, "work", .{ .open_options = .{ .iterate = true } });
    defer work.close(io);
    var item: Item = .{ .source = "src/a.zig", .staged = "pair-01/A.zig" };
    item.digest = try copy(arena, io, root, work, &item);
    var expected: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(contents, &expected, .{});
    try testing.expectEqualStrings(&std.fmt.bytesToHex(expected, .lower), item.digest.?);
    try hideTimes(arena, io, work);
    try testing.expectEqualSlices(u8, contents, try work.readFileAlloc(io, "pair-01/A.zig", arena, .unlimited));
    try testing.expectEqual(neutral_time, (try work.statFile(io, "pair-01/A.zig", .{})).mtime);
    if (builtin.os.tag != .windows) try testing.expectEqual(neutral_time, (try work.statFile(io, "pair-01", .{})).mtime);
    const items = [_]Item{item};
    try testing.expect(!try hasOwnFiles(arena, io, work, &items));
    // Nothing says that it is a copy.
    try testing.expect(try hasOwnFiles(arena, io, work, &.{}));
    try testing.expect(try hasOwnFiles(arena, io, work, &.{.{ .source = "src/a.zig", .staged = "pair-01/A.zig" }}));
    // Two sources never end up in one file.
    try testing.expectError(error.PathAlreadyExists, copy(arena, io, root, work, &item));

    // One byte of the last buffer.
    contents[contents.len - 1] ^= 1;
    try work.writeFile(io, .{ .sub_path = item.staged, .data = contents });
    try hideFileTime(io, work, item.staged);
    try testing.expect(try hasOwnFiles(arena, io, work, &items));
    contents[contents.len - 1] ^= 1;
    try work.writeFile(io, .{ .sub_path = item.staged, .data = contents });
    try testing.expect(!try hasOwnFiles(arena, io, work, &items));
    // The same contents under another name are somebody's work too.
    try work.rename(item.staged, work, "pair-01/better.zig", io);
    try hideFileTime(io, work, "pair-01/better.zig");
    try testing.expect(try hasOwnFiles(arena, io, work, &items));
}

test "links and directories are not copied" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/a", .data = "x" });
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    try testing.expectError(error.NotRegularFile, copy(arena, io, root, work, &.{ .source = "real", .staged = "a" }));
    try testing.expectError(error.FileNotFound, copy(arena, io, root, work, &.{ .source = "none", .staged = "a" }));
    tmp.dir.symLink(io, "real/a", "file", .{}) catch return error.SkipZigTest;
    tmp.dir.symLink(io, "real", "dir", .{ .is_directory = true }) catch return error.SkipZigTest;
    for ([_][]const u8{ "file", "dir/a", "dir" }) |source| {
        try testing.expectError(error.IsLink, copy(arena, io, root, work, &.{ .source = source, .staged = "a" }));
        const absolute = try path.join(arena, &.{ root, source });
        try testing.expectError(error.IsLink, copy(arena, io, root, work, &.{ .source = absolute, .staged = "a" }));
    }
    _ = try copy(arena, io, root, work, &.{ .source = try path.join(arena, &.{ root, "real", "a" }), .staged = "a" });
}
