//! Paths and globs inside a repo, and the files behind them.
//!
//! A path is relative to the root and uses `/` on every platform. Nothing here
//! follows a link, so no path can lead out of the repo.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const non_zig = @import("../non_zig/root.zig");

/// Longest path or glob accepted.
pub const MAX_PATH_BYTES: usize = 1024;

/// Tool state and fetched packages. Never read, and never written.
pub const excluded = non_zig.check.default_excluded ++ [_][]const u8{"node_modules"};

/// Removes a leading `./` and a trailing `/`. The root itself becomes empty.
pub fn normalize(path: []const u8) []const u8 {
    var rest = path;
    while (std.mem.cutPrefix(u8, rest, "./")) |shorter| rest = shorter;
    if (rest.len > 1) rest = std.mem.trimEnd(u8, rest, "/");
    return if (std.mem.eql(u8, rest, ".")) "" else rest;
}

/// What is wrong with a normalized path or glob, or null.
pub fn problem(path: []const u8) ?[]const u8 {
    if (path.len > MAX_PATH_BYTES) return "the path is too long";
    if (path.len == 0) return null;
    if (path[0] == '/') return "the path must be relative to the root of the repo";
    if (std.mem.findScalar(u8, path, 0) != null) return "the path holds a zero byte";
    if (std.mem.findScalar(u8, path, '\\') != null) return "the path must use `/`";
    // A drive, or a stream inside a file.
    if (builtin.os.tag == .windows and std.mem.findScalar(u8, path, ':') != null) return "the path must be relative to the root of the repo";
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0) return "the path has an empty component";
        if (std.mem.eql(u8, component, "..") or std.mem.eql(u8, component, ".")) return "the path must not contain `.` or `..`";
        if (isToolState(component)) return "the path is tool state or a fetched package, which stays as it is";
    }
    return null;
}

/// Also under the other names that some file systems accept for `.git`.
fn isToolState(component: []const u8) bool {
    const plain = std.mem.trimEnd(u8, component, ". ");
    if (std.ascii.eqlIgnoreCase(plain, "git~1")) return true;
    return for (excluded) |name| {
        if (std.ascii.eqlIgnoreCase(plain, name)) break true;
    } else false;
}

pub fn isGlob(pattern: []const u8) bool {
    return std.mem.findAny(u8, pattern, "*?") != null;
}

/// `?` stands for one byte and `*` for any number of them, both within a
/// component. `**` as a whole component stands for any number of components.
pub fn matches(pattern: []const u8, path: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    // Where to go on when the rest does not fit: once for `*`, once for `**`.
    var star: ?struct { p: usize, s: usize } = null;
    var deep: ?struct { p: usize, s: usize } = null;
    while (true) {
        const at_component = p == 0 or pattern[p - 1] == '/';
        if (at_component and std.mem.startsWith(u8, pattern[p..], "**") and (p + 2 == pattern.len or pattern[p + 2] == '/')) {
            if (p + 2 == pattern.len) return true;
            p += 3;
            deep = .{ .p = p, .s = s };
            star = null;
            continue;
        }
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = .{ .p = p, .s = s };
            continue;
        }
        if (p == pattern.len and s == path.len) return true;
        if (p < pattern.len and s < path.len and (pattern[p] == path[s] or (pattern[p] == '?' and path[s] != '/'))) {
            p += 1;
            s += 1;
            continue;
        }
        if (star) |*own| if (own.s < path.len and path[own.s] != '/') {
            own.s += 1;
            p = own.p;
            s = own.s;
            continue;
        };
        if (deep) |*own| if (std.mem.findScalar(u8, path[own.s..], '/')) |slash| {
            own.s += slash + 1;
            p = own.p;
            s = own.s;
            star = null;
            continue;
        };
        return false;
    }
}

pub const LoadError = Io.Dir.StatFileError || Io.Dir.ReadFileAllocError || error{ InvalidPath, LinkInPath, NotAFile };

/// Fails unless `path` names a regular file that is reached without a link.
pub fn statPlain(io: Io, root: Io.Dir, path: []const u8) LoadError!Io.File.Stat {
    if (path.len == 0 or problem(path) != null) return error.InvalidPath;
    var end: usize = 0;
    while (std.mem.findScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
        const parent = try root.statFile(io, path[0..slash], .{ .follow_symlinks = false });
        if (parent.kind == .sym_link) return error.LinkInPath;
    }
    const stat = try root.statFile(io, path, .{ .follow_symlinks = false });
    return switch (stat.kind) {
        .file => stat,
        .sym_link => error.LinkInPath,
        else => error.NotAFile,
    };
}

/// Reads a file of at most `limit` bytes.
pub fn load(io: Io, arena: Allocator, root: Io.Dir, path: []const u8, limit: usize) LoadError![:0]const u8 {
    _ = try statPlain(io, root, path);
    return root.readFileAllocOptions(io, path, arena, .limited(limit + 1), .of(u8), 0);
}

pub const ExpandError = LoadError || error{TooManyFiles} || Io.Dir.OpenError || Io.Dir.Iterator.Error;

/// The files that a path, a directory or a glob stands for, sorted. Empty for the
/// whole repo. A glob passes over links, and a path that names one is an error.
pub fn expand(io: Io, arena: Allocator, root: Io.Dir, pattern: []const u8) ExpandError![]const []const u8 {
    if (problem(pattern) != null) return error.InvalidPath;
    var glob = pattern;
    if (pattern.len == 0) {
        glob = "**";
    } else if (!isGlob(pattern)) {
        if (statPlain(io, root, pattern)) |_| {
            return arena.dupe([]const u8, &.{pattern});
        } else |err| if (err != error.NotAFile) return err;
        glob = try arena.print("{s}/**", .{pattern});
    }
    const all = try non_zig.repo.collectFiles(io, arena, root, &excluded);
    var files: std.ArrayList([]const u8) = .empty;
    for (all) |path| {
        if (!matches(glob, path)) continue;
        const stat = root.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        if (stat.kind == .file) try files.append(arena, path);
    }
    return files.items;
}

const testing = std.testing;

test "paths that leave the repo or reach tool state are refused" {
    for ([_][]const u8{ "a.zig", "src/a.zig", "src/.github/x", "a..b", ".gitignore", "" }) |path| try testing.expectEqual(null, problem(path));
    for ([_][]const u8{
        "/etc/passwd",    "..",          "../a.zig",   "src/../../a", "src//a",       "src/./a",   "src\\a.zig",
        "a\x00b",         ".git/config", ".GIT/hooks", "x/.git./y",   "GIT~1/config", "zig-pkg/a", ".zig-cache/x",
        "a/node_modules",
    }) |path| try testing.expect(problem(path) != null);
    const long: [MAX_PATH_BYTES + 1]u8 = @splat('a');
    try testing.expect(problem(&long) != null);
    try testing.expectEqual(builtin.os.tag == .windows, problem("C:x") != null);
    for ([_][2][]const u8{ .{ "./src/", "src" }, .{ ".", "" }, .{ "./", "" }, .{ "a/b", "a/b" }, .{ "/", "/" } }) |case| {
        try testing.expectEqualStrings(case[1], normalize(case[0]));
    }
}

test matches {
    const Case = struct { []const u8, []const u8, bool };
    for ([_]Case{
        .{ "src/*.zig", "src/a.zig", true },
        .{ "src/*.zig", "src/a/b.zig", false },
        .{ "src/**/*.zig", "src/a.zig", true },
        .{ "src/**/*.zig", "src/a/b/c.zig", true },
        .{ "src/**/*.zig", "lib/a.zig", false },
        .{ "**", "a/b", true },
        .{ "src/**", "src/a/b", true },
        .{ "src/**", "srcs/a", false },
        .{ "**/a/*_test.zig", "x/a/y/a/b_c_test.zig", true },
        .{ "**/b.zig", "ab.zig", false },
        .{ "a?c", "abc", true },
        .{ "a?c", "a/c", false },
        .{ "*", "", true },
        .{ "a*b*c", "a1b2b3c", true },
        .{ "a*b*c", "a1b2b3", false },
        .{ "a**b", "a/b", false },
        .{ "a", "a", true },
        .{ "", "a", false },
    }) |case| testing.expectEqual(case[2], matches(case[0], case[1])) catch |err| {
        std.debug.print("{s} against {s}\n", .{ case[0], case[1] });
        return err;
    };
}

test "a glob, a directory and a file name what is behind them, but no links" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "src/deep", ".git" }) |dir| try tmp.dir.createDirPath(testing.io, dir);
    for ([_][]const u8{ "build.zig", "src/b.zig", "src/deep/a.zig", "src/notes.txt", ".git/x.zig" }) |path| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = path });
    }
    const Case = struct { []const u8, []const []const u8 };
    for ([_]Case{
        .{ "**/*.zig", &.{ "build.zig", "src/b.zig", "src/deep/a.zig" } },
        .{ "src", &.{ "src/b.zig", "src/deep/a.zig", "src/notes.txt" } },
        .{ "src/b.zig", &.{"src/b.zig"} },
        .{ "src/x*", &.{} },
    }) |case| try testing.expectEqualDeep(case[1], try expand(testing.io, arena, tmp.dir, case[0]));
    try testing.expectEqual(4, (try expand(testing.io, arena, tmp.dir, "")).len);
    try testing.expectError(error.FileNotFound, expand(testing.io, arena, tmp.dir, "src/x.zig"));
    try testing.expectError(error.InvalidPath, expand(testing.io, arena, tmp.dir, "../*"));
    try testing.expectError(error.StreamTooLong, load(testing.io, arena, tmp.dir, "src/b.zig", 3));

    tmp.dir.symLink(testing.io, "../build.zig", "src/link.zig", .{}) catch return error.SkipZigTest;
    tmp.dir.symLink(testing.io, "src", "alias", .{ .is_directory = true }) catch return error.SkipZigTest;
    try testing.expectEqual(3, (try expand(testing.io, arena, tmp.dir, "**/*.zig")).len);
    try testing.expectError(error.LinkInPath, load(testing.io, arena, tmp.dir, "src/link.zig", 100));
    try testing.expectError(error.LinkInPath, load(testing.io, arena, tmp.dir, "alias/b.zig", 100));
}
