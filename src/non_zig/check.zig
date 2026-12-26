//! The rules of the gate, without access to files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const allow_file = "non_zig_allow.zon";

/// Most files, and most entries, in one check.
pub const MAX_FILES: usize = 256 * 1024;

/// Extensions of files that another language, a browser or a shell runs.
/// Compared without regard to case.
pub const default_extensions = [_][]const u8{
    ".py", ".js", ".mjs", ".cjs", ".ts", ".html", ".htm", ".css", ".sh", ".bat", ".ps1", ".pl", ".rb",
};

/// Tool state and fetched packages.
pub const default_excluded = [_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg", ".jig-cache", ".loop" };

pub const Language = enum { javascript };

/// Why a file is still there.
pub const Category = enum {
    /// An OS, a browser or a tool accepts nothing else.
    platform_shim,
    /// Waits to be ported or removed. This count should fall.
    legacy_remove,
    /// A Zig file that holds another language in its strings.
    embedded_shim,
    /// Input or expected output of a test.
    fixture,
};

pub const Entry = struct {
    /// Path from the root of the repo, with `/`.
    path: []const u8,
    reason: []const u8,
    /// Defaults to `embedded_shim` with `embeds`, and to `platform_shim` without.
    category: ?Category = null,
    /// The language inside the strings of a Zig file.
    embeds: ?Language = null,

    pub fn kind(self: *const Entry) Category {
        return self.category orelse if (self.embeds != null) .embedded_shim else .platform_shim;
    }
};

/// The contents of `non_zig_allow.zon`.
pub const List = struct {
    entries: []const Entry = &.{},
    /// Exactly how many `legacy_remove` entries there are, so that every entry
    /// that goes lowers it, and none comes back.
    max_legacy_remove: ?usize = null,
};

pub const Options = struct {
    /// Replaces the default list. Each one starts with a dot.
    extensions: []const []const u8 = &default_extensions,
    /// Names of directories, or paths from the root when they contain a `/`.
    excluded: []const []const u8 = &default_excluded,
    /// Count entries whose file is gone instead of failing.
    allow_stale: bool = false,
    /// How many `legacy_remove` entries there have to be, see `List`.
    max_legacy_remove: ?usize = null,
    /// The same number on the branch that a change goes to. It must not rise.
    base_max_legacy_remove: ?usize = null,
};

pub const Problem = struct {
    kind: Kind,
    path: []const u8,
    /// What there is, for the kinds about `max_legacy_remove`.
    count: usize = 0,
    /// What there may be, for the same kinds.
    limit: usize = 0,

    pub const Kind = enum {
        unlisted,
        stale,
        duplicate,
        missing_reason,
        legacy_above_max,
        legacy_below_max,
        /// The number is higher than in the base list.
        max_raised,
        /// The base list has a number, and this one has none.
        max_dropped,
    };

    pub fn write(self: Problem, out: *Writer) Writer.Error!void {
        try out.print("{s}: ", .{self.path});
        try out.writeAll(switch (self.kind) {
            .unlisted => "not Zig, and not listed; port it, or list it in " ++ allow_file ++ " with the reason why it has to stay\n",
            .stale => "listed in " ++ allow_file ++ ", but there is no such file; remove the entry\n",
            .duplicate => "listed more than once in " ++ allow_file ++ "; keep one entry\n",
            .missing_reason => "listed in " ++ allow_file ++ " without a reason\n",
            .legacy_above_max => return out.print(
                "{d} legacy_remove entries, but max_legacy_remove is {d}; port the new files instead of listing them\n",
                .{ self.count, self.limit },
            ),
            .legacy_below_max => return out.print(
                "{d} legacy_remove entries, but max_legacy_remove is {d}; lower max_legacy_remove to {d}\n",
                .{ self.count, self.limit, self.count },
            ),
            .max_raised => return out.print(
                "max_legacy_remove is {d}, but {d} in the base list; it can only go down\n",
                .{ self.count, self.limit },
            ),
            .max_dropped => return out.print(
                "max_legacy_remove is gone, but {d} in the base list; put it back\n",
                .{self.limit},
            ),
        });
    }
};

pub const Summary = struct {
    files: usize = 0,
    /// Files with a banned extension, whether they are listed or not.
    non_zig: usize = 0,
    /// Entries whose file is gone.
    stale: usize = 0,
    /// Entries whose file exists, each path once.
    by_category: std.enums.EnumArray(Category, usize) = .initFill(0),
    /// Entries of `legacy_remove` whether their file exists or not, each path once.
    legacy_listed: usize = 0,
    max_legacy_remove: ?usize = null,

    pub fn write(self: *const Summary, out: *Writer) Writer.Error!void {
        for (std.enums.values(Category)) |category| {
            try out.print("  {t}: {d}\n", .{ category, self.by_category.get(category) });
        }
        if (self.stale > 0) try out.print("  stale: {d}\n", .{self.stale});
        if (self.max_legacy_remove) |max| try out.print("  max_legacy_remove: {d}\n", .{max});
    }
};

pub const Report = struct {
    /// Sorted by path.
    problems: []const Problem,
    summary: Summary,

    pub fn passed(self: *const Report) bool {
        return self.problems.len == 0;
    }
};

/// Judges `files`, which are paths from the root of the repo with `/`. The
/// report lives in `arena` and refers to the paths given.
pub fn check(arena: Allocator, files: []const []const u8, entries: []const Entry, options: Options) (Allocator.Error || error{TooManyFiles})!Report {
    if (files.len > MAX_FILES or entries.len > MAX_FILES) return error.TooManyFiles;
    var problems: std.ArrayList(Problem) = .empty;
    const max = options.max_legacy_remove;
    var summary: Summary = .{ .files = files.len, .max_legacy_remove = max };

    var present: std.StringHashMapUnmanaged(void) = .empty;
    for (files) |path| try present.put(arena, path, {});

    var listed: std.StringHashMapUnmanaged(u32) = .empty;
    for (entries) |*entry| {
        if (std.mem.trim(u8, entry.reason, " \t\r\n").len == 0) try problems.append(arena, .{ .kind = .missing_reason, .path = entry.path });
        const seen = try listed.getOrPutValue(arena, entry.path, 0);
        seen.value_ptr.* += 1;
        if (seen.value_ptr.* > 1) {
            if (seen.value_ptr.* == 2) try problems.append(arena, .{ .kind = .duplicate, .path = entry.path });
            continue;
        }
        // An entry whose file is gone still holds a place that a new one can take.
        if (entry.kind() == .legacy_remove) summary.legacy_listed += 1;
        if (present.contains(entry.path)) {
            summary.by_category.getPtr(entry.kind()).* += 1;
        } else {
            summary.stale += 1;
            if (!options.allow_stale) try problems.append(arena, .{ .kind = .stale, .path = entry.path });
        }
    }

    for (files) |path| {
        if (!isBanned(path, options.extensions)) continue;
        summary.non_zig += 1;
        if (!listed.contains(path)) try problems.append(arena, .{ .kind = .unlisted, .path = path });
    }
    try checkMax(arena, &problems, summary.legacy_listed, max, options.base_max_legacy_remove);
    std.mem.sort(Problem, problems.items, {}, lessThan);
    return .{ .problems = problems.items, .summary = summary };
}

/// The number must be exact. With room left, a new file could take the place of
/// one that was ported.
fn checkMax(arena: Allocator, problems: *std.ArrayList(Problem), count: usize, max: ?usize, base: ?usize) Allocator.Error!void {
    if (max) |limit| if (count != limit) try problems.append(arena, .{
        .kind = if (count > limit) .legacy_above_max else .legacy_below_max,
        .path = allow_file,
        .count = count,
        .limit = limit,
    });
    const base_max = base orelse return;
    if (max == null or max.? > base_max) try problems.append(arena, .{
        .kind = if (max == null) .max_dropped else .max_raised,
        .path = allow_file,
        .count = max orelse 0,
        .limit = base_max,
    });
}

fn lessThan(_: void, a: Problem, b: Problem) bool {
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => @backingInt(a.kind) < @backingInt(b.kind),
    };
}

/// A file that is called only `.js` counts as well, and so does `a.d.ts`.
pub fn isBanned(path: []const u8, extensions: []const []const u8) bool {
    return for (extensions) |extension| {
        if (std.ascii.endsWithIgnoreCase(path, extension)) break true;
    } else false;
}

/// Whether the directory `name` at `path` is left out.
pub fn isExcluded(path: []const u8, name: []const u8, excluded: []const []const u8) bool {
    return for (excluded) |own| {
        const whole = std.mem.trimEnd(u8, own, "/");
        const subject = if (std.mem.findScalar(u8, whole, '/') == null) name else path;
        if (std.mem.eql(u8, whole, subject)) break true;
    } else false;
}

const testing = std.testing;

const Case = struct {
    files: []const []const u8,
    entries: []const Entry = &.{},
    options: Options = .{},
    problems: []const Problem = &.{},

    fn run(self: *const Case) !Summary {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const report = try check(arena_state.allocator(), self.files, self.entries, self.options);
        try testing.expectEqualDeep(self.problems, report.problems);
        try testing.expectEqual(self.problems.len == 0, report.passed());
        return report.summary;
    }
};

test "a clean tree passes" {
    const summary = try (Case{ .files = &.{ "build.zig", "build.zig.zon", "README.md", "src/js.zig", "src/python" } }).run();
    try testing.expectEqual(5, summary.files);
    try testing.expectEqual(0, summary.non_zig);
}

test "every unlisted file with a banned extension fails" {
    for ([_][]const u8{ "tools/a.py", "web/a.mjs", "a.js", "a.cjs", "a.d.ts", "a.html", "a.htm", "a.css", "a.sh", "a.bat", "a.PS1", "a.pl", "Rakefile.rb", "x/.js" }) |path| {
        const summary = try (Case{ .files = &.{ "build.zig", path }, .problems = &.{.{ .kind = .unlisted, .path = path }} }).run();
        try testing.expectEqual(1, summary.non_zig);
    }
}

test "a listed file passes, and only under its exact path" {
    const summary = try (Case{ .files = &.{"os/a.js"}, .entries = &.{.{ .path = "os/a.js", .reason = "a browser needs it" }} }).run();
    try testing.expectEqual(1, summary.non_zig);
    try testing.expectEqual(1, summary.by_category.get(.platform_shim));
    _ = try (Case{
        .files = &.{"os/a.js"},
        .entries = &.{.{ .path = "./os/a.js", .reason = "a browser needs it" }},
        .problems = &.{ .{ .kind = .stale, .path = "./os/a.js" }, .{ .kind = .unlisted, .path = "os/a.js" } },
    }).run();
}

test "a stale entry fails unless it is allowed, and is counted either way" {
    const entries = [_]Entry{.{ .path = "gone.py", .reason = "x", .category = .legacy_remove }};
    const strict = try (Case{ .files = &.{"a.zig"}, .entries = &entries, .problems = &.{.{ .kind = .stale, .path = "gone.py" }} }).run();
    const relaxed = try (Case{ .files = &.{"a.zig"}, .entries = &entries, .options = .{ .allow_stale = true } }).run();
    for ([_]Summary{ strict, relaxed }) |summary| {
        try testing.expectEqual(1, summary.stale);
        try testing.expectEqual(0, summary.by_category.get(.legacy_remove));
    }
}

test "a duplicate entry fails once and is counted once" {
    const entry: Entry = .{ .path = "a.py", .reason = "x" };
    const summary = try (Case{
        .files = &.{"a.py"},
        .entries = &.{ entry, entry, entry },
        .problems = &.{.{ .kind = .duplicate, .path = "a.py" }},
    }).run();
    try testing.expectEqual(1, summary.by_category.get(.platform_shim));
}

test "an entry without a reason fails" {
    for ([_][]const u8{ "", " \t\n" }) |reason| {
        _ = try (Case{
            .files = &.{"a.py"},
            .entries = &.{.{ .path = "a.py", .reason = reason }},
            .problems = &.{.{ .kind = .missing_reason, .path = "a.py" }},
        }).run();
    }
}

test "a Zig file with JavaScript in it needs a reason too" {
    const summary = try (Case{ .files = &.{"src/page.zig"}, .entries = &.{.{ .path = "src/page.zig", .embeds = .javascript, .reason = "runs in a page" }} }).run();
    try testing.expectEqual(1, summary.by_category.get(.embedded_shim));
    try testing.expectEqual(0, summary.non_zig);
    _ = try (Case{
        .files = &.{"src/page.zig"},
        .entries = &.{.{ .path = "src/page.zig", .embeds = .javascript, .reason = "" }},
        .problems = &.{.{ .kind = .missing_reason, .path = "src/page.zig" }},
    }).run();
}

test "entries are counted by category" {
    const summary = try (Case{
        .files = &.{ "a.py", "b.py", "c.mjs", "d.html", "e.zig" },
        .entries = &.{
            .{ .path = "a.py", .category = .legacy_remove, .reason = "x" },
            .{ .path = "b.py", .category = .legacy_remove, .reason = "x" },
            .{ .path = "c.mjs", .category = .platform_shim, .reason = "x" },
            .{ .path = "d.html", .category = .fixture, .reason = "x" },
            .{ .path = "e.zig", .category = .legacy_remove, .embeds = .javascript, .reason = "x" },
        },
    }).run();
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try summary.write(&out.writer);
    try testing.expectEqualStrings(
        \\  platform_shim: 1
        \\  legacy_remove: 3
        \\  embedded_shim: 0
        \\  fixture: 1
        \\
    , out.written());
}

test "the number of legacy_remove entries has to be the one that is allowed" {
    const files = [_][]const u8{ "a.py", "b.py", "c.js" };
    const entries = [_]Entry{
        .{ .path = "a.py", .category = .legacy_remove, .reason = "x" },
        .{ .path = "b.py", .category = .legacy_remove, .reason = "x" },
        .{ .path = "c.js", .reason = "x" },
    };
    _ = try (Case{ .files = &files, .entries = &entries }).run();
    const exact = try (Case{ .files = &files, .entries = &entries, .options = .{ .max_legacy_remove = 2 } }).run();
    try testing.expectEqual(2, exact.legacy_listed);
    _ = try (Case{
        .files = &files,
        .entries = &entries,
        .options = .{ .max_legacy_remove = 1 },
        .problems = &.{.{ .kind = .legacy_above_max, .path = allow_file, .count = 2, .limit = 1 }},
    }).run();
    _ = try (Case{
        .files = &files,
        .entries = &entries,
        .options = .{ .max_legacy_remove = 3 },
        .problems = &.{.{ .kind = .legacy_below_max, .path = allow_file, .count = 2, .limit = 3 }},
    }).run();
    _ = try (Case{ .files = &.{"a.zig"}, .options = .{ .max_legacy_remove = 0 } }).run();
}

test "an entry whose file is gone counts too, also when it is allowed" {
    const entries = [_]Entry{
        .{ .path = "a.py", .category = .legacy_remove, .reason = "x" },
        .{ .path = "gone.py", .category = .legacy_remove, .reason = "x" },
    };
    const summary = try (Case{ .files = &.{"a.py"}, .entries = &entries, .options = .{ .allow_stale = true, .max_legacy_remove = 2 } }).run();
    try testing.expectEqual(2, summary.legacy_listed);
    try testing.expectEqual(1, summary.by_category.get(.legacy_remove));
    _ = try (Case{
        .files = &.{"a.py"},
        .entries = &entries,
        .options = .{ .allow_stale = true, .max_legacy_remove = 1 },
        .problems = &.{.{ .kind = .legacy_above_max, .path = allow_file, .count = 2, .limit = 1 }},
    }).run();
}

test "the allowed number is never higher than on the base branch" {
    const entries = [_]Entry{.{ .path = "a.py", .category = .legacy_remove, .reason = "x" }};
    for ([_]?usize{ null, 1, 2 }) |base| {
        _ = try (Case{ .files = &.{"a.py"}, .entries = &entries, .options = .{ .max_legacy_remove = 1, .base_max_legacy_remove = base } }).run();
    }
    _ = try (Case{
        .files = &.{"a.py"},
        .entries = &entries,
        .options = .{ .max_legacy_remove = 1, .base_max_legacy_remove = 0 },
        .problems = &.{.{ .kind = .max_raised, .path = allow_file, .count = 1, .limit = 0 }},
    }).run();
    _ = try (Case{
        .files = &.{"a.py"},
        .entries = &entries,
        .options = .{ .base_max_legacy_remove = 1 },
        .problems = &.{.{ .kind = .max_dropped, .path = allow_file, .limit = 1 }},
    }).run();
}

test "a number that is too high names the one to write" {
    var buffer: [256]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try (Problem{ .kind = .legacy_below_max, .path = allow_file, .count = 4, .limit = 7 }).write(&out);
    try testing.expectStringEndsWith(out.buffered(), "; lower max_legacy_remove to 4\n");
}

test "the extensions can be replaced" {
    _ = try (Case{
        .files = &.{ "a.js", "b.lua" },
        .options = .{ .extensions = &.{".lua"} },
        .problems = &.{.{ .kind = .unlisted, .path = "b.lua" }},
    }).run();
}

test "a directory is left out by its name anywhere, or by its path" {
    const excluded = [_][]const u8{ "zig-out", "web/vendor/" };
    try testing.expect(isExcluded("a/zig-out", "zig-out", &excluded));
    try testing.expect(isExcluded("web/vendor", "vendor", &excluded));
    try testing.expect(!isExcluded("vendor", "vendor", &excluded));
    try testing.expect(!isExcluded("zig-output", "zig-output", &excluded));
}

test "a problem names the file and what to do" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for (std.enums.values(Problem.Kind)) |kind| {
        out.clearRetainingCapacity();
        try (Problem{ .kind = kind, .path = "x/a.py" }).write(&out.writer);
        try testing.expectStringStartsWith(out.written(), "x/a.py: ");
        const about = switch (kind) {
            .unlisted, .stale, .duplicate, .missing_reason => allow_file,
            .legacy_above_max, .legacy_below_max, .max_raised, .max_dropped => "max_legacy_remove",
        };
        try testing.expect(std.mem.find(u8, out.written(), about) != null);
    }
}
