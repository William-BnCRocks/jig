//! Reads the files and the allowance list of a repo.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const rules = @import("check.zig");

/// Largest `non_zig_allow.zon` read.
pub const MAX_LIST_BYTES: usize = 1024 * 1024;

/// Reads the list at `path` below `dir`, or an empty one when `is_optional` and
/// there is none. Writes to `log` why it could not be read.
pub fn readList(gpa: Allocator, io: Io, arena: Allocator, dir: Io.Dir, path: []const u8, is_optional: bool, log: *Io.Writer) !rules.List {
    const source = dir.readFileAllocOptions(io, path, arena, .limited(MAX_LIST_BYTES), .of(u8), 0) catch |err| {
        if (err == error.FileNotFound and is_optional) return .{};
        try log.print("non-zig: cannot read {s}\n", .{path});
        return err;
    };
    return parseList(gpa, arena, source, path, false, log);
}

/// Reads `max_legacy_remove` from the list of another branch, which can have
/// fields that this version does not know.
pub fn readBaseMax(gpa: Allocator, io: Io, arena: Allocator, dir: Io.Dir, path: []const u8, log: *Io.Writer) !?usize {
    const source = dir.readFileAllocOptions(io, path, arena, .limited(MAX_LIST_BYTES), .of(u8), 0) catch |err| {
        try log.print("non-zig: cannot read the base list {s}\n", .{path});
        return err;
    };
    return (try parseList(gpa, arena, source, path, true, log)).max_legacy_remove;
}

fn parseList(gpa: Allocator, arena: Allocator, source: [:0]const u8, path: []const u8, is_lenient: bool, log: *Io.Writer) !rules.List {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(rules.List, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = is_lenient,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            try log.print("{f}", .{diagnostics.fmt(path)});
            return error.InvalidZon;
        },
    };
}

/// All files below `root`, as sorted paths with `/`. Links are listed and not
/// followed.
pub fn collectFiles(io: Io, arena: Allocator, root: Io.Dir, excluded: []const []const u8) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    try pending.append(arena, "");
    var next: usize = 0;
    while (next < pending.items.len) : (next += 1) {
        const parent = pending.items[next];
        var dir = try root.openDir(io, if (parent.len == 0) "." else parent, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            const path = if (parent.len == 0) try arena.dupe(u8, entry.name) else try std.mem.concat(arena, u8, &.{ parent, "/", entry.name });
            const kind = if (entry.kind != .unknown) entry.kind else (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind;
            const list = if (kind != .directory) &files else if (rules.isExcluded(path, entry.name, excluded)) continue else &pending;
            if (list.items.len == rules.MAX_FILES) return error.TooManyFiles;
            try list.append(arena, path);
        }
    }
    std.mem.sort([]const u8, files.items, {}, lessThanPath);
    return files.items;
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Checks the repo in `root` against `allow_path` in it, or against
/// `non_zig_allow.zon` when that is null and the file exists. A number in
/// `options.max_legacy_remove` counts instead of the one in the list.
pub fn checkRepo(gpa: Allocator, io: Io, arena: Allocator, root: Io.Dir, allow_path: ?[]const u8, options: rules.Options, log: *Io.Writer) !rules.Report {
    const list = try readList(gpa, io, arena, root, allow_path orelse rules.allow_file, allow_path == null, log);
    var effective = options;
    if (effective.max_legacy_remove == null) effective.max_legacy_remove = list.max_legacy_remove;
    return rules.check(arena, try collectFiles(io, arena, root, options.excluded), list.entries, effective);
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    log: Io.Writer.Allocating,

    fn init() Fixture {
        return .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator), .log = .init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.log.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirnamePosix(path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn baseMax(self: *Fixture) !?usize {
        return readBaseMax(testing.allocator, testing.io, self.arena.allocator(), self.tmp.dir, "base.zon", &self.log.writer);
    }

    fn check(self: *Fixture, allow_path: ?[]const u8, options: rules.Options) !rules.Report {
        return checkRepo(testing.allocator, testing.io, self.arena.allocator(), self.tmp.dir, allow_path, options, &self.log.writer);
    }
};

test "a repo on disk is held to its list" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.write("src/a.zig", "");
    try fixture.write("zig-out/www/index.html", "");
    try fixture.write("web/.zig-cache/x.js", "");
    try testing.expect((try fixture.check(null, .{})).passed());

    try fixture.write("tools/deep/run.py", "");
    try fixture.write("web/page.mjs", "");
    const failed = try fixture.check(null, .{});
    try testing.expectEqualDeep(@as([]const rules.Problem, &.{
        .{ .kind = .unlisted, .path = "tools/deep/run.py" },
        .{ .kind = .unlisted, .path = "web/page.mjs" },
    }), failed.problems);

    // Without a category, as older lists have it.
    try fixture.write(rules.allow_file,
        \\.{
        \\    .entries = .{
        \\        .{ .path = "src/a.zig", .embeds = .javascript, .reason = "the page runs it" },
        \\        .{ .path = "tools/deep/run.py", .category = .legacy_remove, .reason = "not ported yet" },
        \\        .{ .path = "web/page.mjs", .reason = "a browser loads it" },
        \\    },
        \\}
    );
    const passed = try fixture.check(null, .{});
    try testing.expect(passed.passed());
    try testing.expectEqual(4, passed.summary.files);
    try testing.expectEqual(2, passed.summary.non_zig);
    for ([_]rules.Category{ .embedded_shim, .legacy_remove, .platform_shim }) |category| {
        try testing.expectEqual(1, passed.summary.by_category.get(category));
    }

    const narrowed = try fixture.check(null, .{ .excluded = &(rules.default_excluded ++ .{"tools"}) });
    try testing.expectEqualDeep(@as([]const rules.Problem, &.{.{ .kind = .stale, .path = "tools/deep/run.py" }}), narrowed.problems);
}

test "a link is judged by its own name and not followed" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try fixture.write("src/a.zig", "");
    fixture.tmp.dir.symLink(testing.io, "src/a.zig", "a.js", .{}) catch return error.SkipZigTest;
    fixture.tmp.dir.symLink(testing.io, "..", "src/loop", .{ .is_directory = true }) catch return error.SkipZigTest;
    const report = try fixture.check(null, .{});
    try testing.expectEqualDeep(@as([]const rules.Problem, &.{.{ .kind = .unlisted, .path = "a.js" }}), report.problems);
    try testing.expectEqual(3, report.summary.files);
}

test "a list that is broken, or named and missing, is an error" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    try testing.expectError(error.FileNotFound, fixture.check("lists/a.zon", .{}));
    for ([_][]const u8{ ".{ .entries = .{ .{ .path = \"a.js\" } } }", ".{ .entries = .{ .{ .path = \"a\", .reason = \"b\", .category = .other } } }", "{" }) |source| {
        try fixture.write(rules.allow_file, source);
        fixture.log.clearRetainingCapacity();
        try testing.expectError(error.InvalidZon, fixture.check(null, .{}));
        try testing.expectStringStartsWith(fixture.log.written(), rules.allow_file);
    }
}

test "the number in the list is held to, and to the list of the base branch" {
    var fixture: Fixture = .init();
    defer fixture.deinit();
    const entries = ".entries = .{.{ .path = \"a.py\", .category = .legacy_remove, .reason = \"x\" }}";
    try fixture.write("a.py", "");
    try fixture.write(rules.allow_file, ".{ .max_legacy_remove = 1, " ++ entries ++ " }");
    try testing.expect((try fixture.check(null, .{})).passed());
    try testing.expectEqual(.legacy_above_max, (try fixture.check(null, .{ .max_legacy_remove = 0 })).problems[0].kind);
    try fixture.write(rules.allow_file, ".{ .max_legacy_remove = 2, " ++ entries ++ " }");
    try testing.expectEqual(.legacy_below_max, (try fixture.check(null, .{})).problems[0].kind);

    const Base = struct { ?usize, []const u8 };
    for ([_]Base{
        .{ 3, ".{ .max_legacy_remove = 3, .entries = .{}, .later = .{ 1, 2 } }" },
        .{ null, ".{ .entries = .{} }" },
        .{ null, ".{}" },
    }) |base| {
        try fixture.write("base.zon", base[1]);
        try testing.expectEqual(base[0], try fixture.baseMax());
    }
    try fixture.write("base.zon", ".{ .max_legacy_remove = ");
    try testing.expectError(error.InvalidZon, fixture.baseMax());
    try fixture.tmp.dir.deleteFile(testing.io, "base.zon");
    try testing.expectError(error.FileNotFound, fixture.baseMax());
}
