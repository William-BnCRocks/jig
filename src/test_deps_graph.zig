//! Test selection from a `--emit-test-deps` graph (version 1).
//!
//! The graph comes from semantic analysis: for every file and declaration it
//! holds the set of tests that depend on it. `TestDeps.parse` validates a graph
//! and `Selection` collects the tests affected by edits. The graph describes
//! the old sources, so changed lines are looked up by their old line numbers.
//!
//! Nothing here performs I/O. Every error means that the graph proves nothing:
//! the caller has to run all tests, and must not use a partial `Selection`.
//!
//! Sources are expected to be formatted by `zig fmt`, because indentation is
//! used to tell a new declaration from the body of an existing one.

const std = @import("std");
const affected_tests = @import("affected_tests.zig");
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const BitSet = std.DynamicBitSetUnmanaged;
const assert = std.debug.assert;

pub const MAX_GRAPH_BYTES = 32 * 1024 * 1024;
pub const MAX_TESTS = 64 * 1024;
pub const MAX_GRAPH_FILES = 16 * 1024;
pub const MAX_FILE_DECLS = 256 * 1024;
pub const MAX_SETS = 1024 * 1024;
/// Set elements in the whole graph.
pub const MAX_RANGES = 4 * 1024 * 1024;
pub const MAX_PATH_BYTES = affected_tests.MAX_PATH_BYTES;
pub const MAX_SOURCE_BYTES = affected_tests.MAX_SOURCE_BYTES;
/// Comparison steps per `Selection`, about a second of work.
pub const MAX_WORK = 1 << 28;

/// An inclusive range.
const Range = [2]u32;

pub const Decl = struct {
    name: []const u8,
    /// First and last line, counted from 1.
    lines: Range,
    tests: u32,

    fn contains(decl: *const Decl, first: usize, last: usize) bool {
        return decl.lines[0] <= first and last <= decl.lines[1];
    }

    /// Whether `decl` is nested in `outer`. Line ranges alone do not tell,
    /// because several declarations can share a line.
    fn isInside(decl: *const Decl, outer: *const Decl) bool {
        return outer.contains(decl.lines[0], decl.lines[1]) and
            decl.name.len > outer.name.len and
            decl.name[outer.name.len] == '.' and
            std.mem.startsWith(u8, decl.name, outer.name);
    }
};

pub const File = struct {
    path: []const u8,
    /// The set of tests that depend on anything in the file.
    tests: u32,
    /// The set of tests that depend on line numbers.
    line_sensitive: ?u32 = null,
    /// Null if only the file as a whole is tracked.
    decls: ?Bounded(Decl, MAX_FILE_DECLS) = null,
    found_by: FoundBy = .unknown,
};

/// How the compiler finds the tests of a file.
const FoundBy = union(enum) {
    /// The graph does not say.
    unknown,
    /// It always finds them.
    always,
    /// Any test in this set leads to them.
    set: u32,

    pub fn jsonParse(arena: Allocator, source: anytype, options: std.json.ParseOptions) !FoundBy {
        const set = try std.json.innerParse(?u32, arena, source, options);
        return if (set) |index| .{ .set = index } else .always;
    }
};

/// A JSON array with a length limit.
fn Bounded(comptime T: type, comptime max_len: usize) type {
    return struct {
        items: []const T,

        pub fn jsonParse(arena: Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            if (try source.next() != .array_begin) return error.UnexpectedToken;
            var list: std.ArrayList(T) = .empty;
            while (try source.peekNextTokenType() != .array_end) {
                if (list.items.len == max_len) return error.LengthMismatch;
                try list.append(arena, try std.json.innerParse(T, arena, source, options));
            }
            _ = try source.next();
            return .{ .items = list.items };
        }
    };
}

/// All sets in one list, so that many small sets need few allocations.
const Sets = struct {
    ranges: []const Range,
    /// The end of each set in `ranges`.
    ends: []const u32,

    fn get(sets: *const Sets, index: u32) []const Range {
        const start = if (index == 0) 0 else sets.ends[index - 1];
        return sets.ranges[start..sets.ends[index]];
    }

    pub fn jsonParse(arena: Allocator, source: anytype, options: std.json.ParseOptions) !Sets {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var ranges: std.ArrayList(Range) = .empty;
        var ends: std.ArrayList(u32) = .empty;
        while (true) {
            switch (try source.next()) {
                .array_begin => {},
                .array_end => break,
                else => return error.UnexpectedToken,
            }
            if (ends.items.len == MAX_SETS) return error.LengthMismatch;
            while (true) {
                const range: Range = switch (try source.peekNextTokenType()) {
                    .array_end => break,
                    .number => @splat(try std.json.innerParse(u32, arena, source, options)),
                    .array_begin => try std.json.innerParse(Range, arena, source, options),
                    else => return error.UnexpectedToken,
                };
                if (ranges.items.len == MAX_RANGES) return error.LengthMismatch;
                try ranges.append(arena, range);
            }
            _ = try source.next();
            try ends.append(arena, @intCast(ranges.items.len));
        }
        return .{ .ranges = ranges.items, .ends = ends.items };
    }
};

/// `path` relative to the root, with `/` as separator and without `.` and `..`.
/// `root` is the absolute path of the root. Null if the path is outside of it.
pub fn normalizePath(buffer: *[MAX_PATH_BYTES]u8, root: []const u8, path: []const u8) error{PathTooLong}!?[]const u8 {
    if (path.len > MAX_PATH_BYTES) return error.PathTooLong;
    var slashed_buffer: [MAX_PATH_BYTES]u8 = undefined;
    const slashed = slashed_buffer[0..path.len];
    @memcpy(slashed, path);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    var relative: []const u8 = slashed;
    if (slashed.len > 0 and slashed[0] == '/' or slashed.len > 1 and slashed[1] == ':') {
        const base = std.mem.trimEnd(u8, root, "/\\");
        if (base.len == 0 or slashed.len <= base.len or slashed[base.len] != '/') return null;
        for (base, slashed[0..base.len]) |a, b| {
            if (a != b and !(a == '\\' and b == '/')) return null;
        }
        relative = std.mem.trimStart(u8, slashed[base.len..], "/");
    }
    const resolved = affected_tests.resolvePath(buffer, "", relative) catch |err| switch (err) {
        error.PathOutsideRoot => return null,
        else => return error.PathTooLong,
    };
    return if (resolved.len == 0) null else resolved;
}

/// The part of a full test name that starts at `test.` or `decltest.`. As a
/// `--test-filter` value it still matches when the namespace in front of it has
/// another name, which depends on how the compiler was called.
pub fn filterName(name: []const u8) []const u8 {
    var start: usize = 0;
    while (true) {
        const rest = name[start..];
        if (std.mem.startsWith(u8, rest, "test.") or std.mem.startsWith(u8, rest, "decltest.")) return rest;
        start += (std.mem.indexOfScalar(u8, rest, '.') orelse return name) + 1;
    }
}

pub const TestDeps = struct {
    arena: ArenaAllocator,
    tests: []const []const u8,
    files: []const File,
    sets: Sets,
    /// Files by normalized path. Files outside the root are left out.
    by_path: std.StringArrayHashMapUnmanaged(u32),
    /// For each test the set of tests of which any leads the compiler to it.
    /// Null for a test that is always found.
    found_by: ?[]const ?u32,
    /// Names of tests that the compiler did not find, but may after an edit.
    others: ?[]const []const u8,

    pub const ParseError = error{
        OutOfMemory,
        GraphTooLarge,
        MalformedGraph,
        UnsupportedVersion,
        IndexOutOfBounds,
        EmptyGraph,
        DuplicatePath,
    };

    /// `bytes` has to outlive the result. See `normalizePath` for `root`.
    pub fn parse(gpa: Allocator, bytes: []const u8, root: []const u8) ParseError!TestDeps {
        if (bytes.len > MAX_GRAPH_BYTES) return error.GraphTooLarge;
        var arena_state: ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        // First, because the rest of another version can have any shape.
        const header = try parseJson(struct { version: std.json.Value }, arena, bytes);
        if (header.version != .integer) return error.MalformedGraph;
        if (header.version.integer != 1) return error.UnsupportedVersion;
        const body = try parseJson(struct {
            tests: Bounded([]const u8, MAX_TESTS),
            files: Bounded(File, MAX_GRAPH_FILES),
            sets: Sets,
            found_by: ?Bounded(?u32, MAX_TESTS) = null,
            others: ?Bounded([]const u8, MAX_TESTS) = null,
        }, arena, bytes);

        var deps: TestDeps = .{
            .arena = undefined,
            .tests = body.tests.items,
            .files = body.files.items,
            .sets = body.sets,
            .by_path = .empty,
            .found_by = if (body.found_by) |found_by| found_by.items else null,
            .others = if (body.others) |others| others.items else null,
        };
        if (deps.tests.len == 0 or deps.files.len == 0) return error.EmptyGraph;
        for (deps.sets.ranges) |range| {
            if (range[0] > range[1] or range[1] >= deps.tests.len) return error.IndexOutOfBounds;
        }
        if (deps.found_by) |found_by| {
            if (found_by.len != deps.tests.len) return error.MalformedGraph;
            for (found_by) |set| try deps.checkSet(set orelse continue);
        }
        for (deps.files, 0..) |*file, i| {
            try deps.checkSet(file.tests);
            if (file.found_by == .set) try deps.checkSet(file.found_by.set);
            if (file.line_sensitive) |set| try deps.checkSet(set);
            if (file.decls) |decls| for (decls.items) |*decl| {
                try deps.checkSet(decl.tests);
                if (decl.lines[0] == 0 or decl.lines[0] > decl.lines[1]) return error.IndexOutOfBounds;
            };
            if (file.path.len == 0) return error.MalformedGraph;
            var buffer: [MAX_PATH_BYTES]u8 = undefined;
            const path = normalizePath(&buffer, root, file.path) catch return error.MalformedGraph;
            const entry = try deps.by_path.getOrPut(arena, try arena.dupe(u8, path orelse continue));
            if (entry.found_existing) return error.DuplicatePath;
            entry.value_ptr.* = @intCast(i);
        }
        deps.arena = arena_state;
        return deps;
    }

    pub fn deinit(deps: *TestDeps) void {
        deps.arena.deinit();
        deps.* = undefined;
    }

    fn parseJson(comptime T: type, arena: Allocator, bytes: []const u8) error{ OutOfMemory, MalformedGraph }!T {
        return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.MalformedGraph,
        };
    }

    fn checkSet(deps: *const TestDeps, set: u32) error{IndexOutOfBounds}!void {
        if (set >= deps.sets.ends.len) return error.IndexOutOfBounds;
    }

    /// `path` has to be normalized.
    pub fn find(deps: *const TestDeps, path: []const u8) ?*const File {
        return &deps.files[deps.by_path.get(path) orelse return null];
    }
};

pub const Selection = struct {
    arena: Allocator,
    scratch: Allocator,
    deps: *const TestDeps,
    /// Indexes into `deps.tests`.
    chosen: BitSet,
    /// Tests that are not in the graph, as `test.name` or `decltest.name`.
    extra: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// The same, but these only matter if another test is affected.
    dormant: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// `File.found_by` of the files with new tests.
    containers: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    work: u64 = 0,

    pub const Error = error{
        OutOfMemory,
        /// The graph does not have the file.
        UnmappedFile,
        /// The old source is not what the graph was made from.
        GraphMismatch,
        SourceTooLarge,
        /// More than `MAX_WORK` steps.
        WorkLimit,
        /// A test name that is not a valid string literal.
        InvalidTestName,
        /// A test without a name may be new, and no filter can name it.
        AnonymousTest,
        /// Nothing leads to a test that is not always found.
        MalformedGraph,
    };

    /// The result lives in `arena`. Temporary memory comes from `scratch`.
    pub fn init(arena: Allocator, scratch: Allocator, deps: *const TestDeps) Allocator.Error!Selection {
        return .{
            .arena = arena,
            .scratch = scratch,
            .deps = deps,
            .chosen = try .initEmpty(arena, deps.tests.len),
        };
    }

    fn assertInvariants(selection: *const Selection) void {
        assert(selection.chosen.bit_length == selection.deps.tests.len);
        assert(selection.work <= MAX_WORK);
    }

    fn addSet(selection: *Selection, set: u32) Error!void {
        selection.assertInvariants();
        const ranges = selection.deps.sets.get(set);
        for (ranges) |range| {
            try selection.spend(1 + (range[1] - range[0]) / @bitSizeOf(usize));
            selection.chosen.setRangeValue(.{ .start = range[0], .end = @as(usize, range[1]) + 1 }, true);
        }
    }

    fn spend(selection: *Selection, steps: usize) Error!void {
        selection.work += steps;
        if (selection.work > MAX_WORK) return error.WorkLimit;
    }

    /// Adds every test that depends on any part of the file.
    pub fn addWholeFile(selection: *Selection, path: []const u8) Error!void {
        const file = selection.deps.find(path) orelse return error.UnmappedFile;
        try selection.addSet(file.tests);
    }

    /// Adds the tests affected by changing a file from `old` to `new`. Null
    /// means that the file does not exist.
    pub fn addChange(selection: *Selection, path: []const u8, old: ?[]const u8, new: ?[:0]const u8) Error!void {
        const file = selection.deps.find(path) orelse return error.UnmappedFile;
        if (old != null and new != null and std.mem.eql(u8, old.?, new.?)) return;
        var old_lines: ?[]const u32 = null;
        var arena_state: ArenaAllocator = .init(selection.scratch);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (old == null or new == null or file.decls == null) {
            try selection.addSet(file.tests);
        } else {
            var change: Change = try .init(arena, selection, file, old.?, new.?);
            try change.run();
            old_lines = change.old_lines;
        }
        if (new) |source| {
            if (std.mem.endsWith(u8, path, ".zig")) {
                try selection.addFileTests(source, .{ .changed = .{ .file = file, .old_lines = old_lines } });
            }
        }
    }

    pub const Origin = enum {
        /// The file was edited.
        changed,
        /// The file is unchanged and not in the graph, so an edit elsewhere may
        /// have added it to the compilation.
        absent,
        /// The file is unchanged and in the graph. Tests in containers only run
        /// once the container is used, which an edit elsewhere can cause.
        unchanged,
    };

    /// `Origin` along with what the graph has about the file.
    pub const FileOrigin = union(enum) {
        /// See `Origin.absent`.
        absent,
        /// See `Origin.unchanged`.
        unchanged: *const File,
        changed: struct {
            file: *const File,
            /// See `Change.old_lines`. Null if every line counts as new.
            old_lines: ?[]const u32,
        },
    };

    /// Like `addFileTests`, for callers that do not know the file. `added_lines`
    /// is null if every line counts as new.
    ///
    /// Without the file the graph cannot vouch for a test: the same short name
    /// may belong to another one. So this selects every named test, except for
    /// those outside of containers in an unchanged file, and a test without a
    /// name that may be new is an error. The names count as affected at once,
    /// and do not wait for `addCompanions`.
    pub fn addTests(selection: *Selection, source: [:0]const u8, origin: Origin, added_lines: ?BitSet) Error!void {
        if (source.len > MAX_SOURCE_BYTES) return error.SourceTooLarge;
        var arena_state: ArenaAllocator = .init(selection.scratch);
        defer arena_state.deinit();
        // Another test may lead to the file, and it is unknown which one.
        const needs_finder = origin == .changed and (selection.deps.found_by != null or for (selection.deps.files) |*file| {
            if (file.found_by != .unknown) break true;
        } else false);
        var tests: TestIterator = .init(arena_state.allocator(), source);
        while (try tests.next()) |found| {
            const is_old = switch (origin) {
                .absent => false,
                .unchanged => true,
                .changed => !isAdded(added_lines, found.first_line) and !isAdded(added_lines, found.last_line),
            };
            const is_known = is_old and !tests.isNested();
            if (found.token.tag == .l_brace) {
                if (is_known) continue;
                return error.AnonymousTest;
            }
            const name = try selection.testName(source, found.token);
            if (is_known and origin == .unchanged) continue;
            try selection.extra.put(selection.arena, if (needs_finder) "test." else name, {});
        }
    }

    /// A line that `added_lines` does not cover counts as new.
    fn isAdded(added_lines: ?BitSet, line: usize) bool {
        const lines = added_lines orelse return true;
        return line >= lines.bit_length or lines.isSet(line);
    }

    /// Adds tests in `source` that the graph cannot vouch for. Names without a
    /// test in the compilation are harmless: a filter with them matches nothing.
    /// Tests in unchanged files wait for `addCompanions`.
    pub fn addFileTests(selection: *Selection, source: [:0]const u8, origin: FileOrigin) Error!void {
        if (source.len > MAX_SOURCE_BYTES) return error.SourceTooLarge;
        var arena_state: ArenaAllocator = .init(selection.scratch);
        defer arena_state.deinit();
        var tests: TestIterator = .init(arena_state.allocator(), source);
        while (try tests.next()) |found| {
            const token = found.token;
            // The line in the source that the graph was made from, or 0.
            const old_line = switch (origin) {
                .absent => 0,
                .unchanged => found.first_line + 1,
                .changed => |change| if (change.old_lines) |old_lines|
                    if (old_lines[found.last_line] == 0) 0 else old_lines[found.first_line]
                else
                    0,
            };
            const is_nested = tests.isNested();
            if (token.tag == .l_brace) {
                if (old_line != 0 and (!is_nested or try selection.isCovered(origin, old_line, &tests.scopes, null))) continue;
                return error.AnonymousTest;
            }

            const name = try selection.testName(source, token);
            if (old_line != 0) {
                // The compiler listed every test that it did not find.
                if (selection.deps.others != null) continue;
                if (origin == .unchanged and !is_nested) continue;
                const is_edited_decltest = origin == .changed and token.tag == .identifier;
                if (!is_edited_decltest and try selection.isCovered(origin, old_line, &tests.scopes, name)) continue;
            }
            switch (origin) {
                .absent, .unchanged => try selection.dormant.put(selection.arena, name, {}),
                .changed => |change| {
                    const found_by = change.file.found_by;
                    if (found_by == .set) try selection.containers.put(selection.arena, found_by.set, {});
                    // What leads to a container is unknown, so any test may.
                    const is_hidden = old_line == 0 and is_nested and found_by != .unknown;
                    try selection.extra.put(selection.arena, if (is_hidden) "test." else name, {});
                },
            }
        }
    }

    /// `test.name` or `decltest.name` for the token after `test`.
    fn testName(selection: *Selection, source: []const u8, token: std.zig.Token) Error![]const u8 {
        const text = source[token.loc.start..token.loc.end];
        var writer: std.Io.Writer.Allocating = .init(selection.arena);
        writer.writer.writeAll(if (token.tag == .identifier) "decltest." else "test.") catch return error.OutOfMemory;
        const quoted = if (std.mem.startsWith(u8, text, "@")) text[1..] else text;
        if (quoted[0] == '"') {
            const parsed = std.zig.string_literal.parseWrite(&writer.writer, quoted) catch return error.OutOfMemory;
            if (parsed != .success) return error.InvalidTestName;
        } else writer.writer.writeAll(quoted) catch return error.OutOfMemory;
        return writer.written();
    }

    /// Whether the graph shows that the test at `line` of the old source was
    /// compiled: a declaration with its name on that line, on which the test
    /// itself depends. The same name elsewhere proves nothing. `name` is null
    /// for a test without a name.
    fn isCovered(selection: *Selection, origin: FileOrigin, line: usize, scopes: *const Scopes, name: ?[]const u8) Error!bool {
        const file = switch (origin) {
            .absent => return false,
            .unchanged => |file| file,
            .changed => |change| change.file,
        };
        if (!scopes.isUnique()) return false;
        const decls = file.decls orelse return false;
        try selection.spend(decls.items.len);
        for (decls.items) |*decl| {
            if (decl.lines[0] != line or !std.mem.startsWith(u8, decl.name, scopes.path.items)) continue;
            const own_name = decl.name[scopes.path.items.len..];
            const is_same = if (name) |wanted|
                std.mem.eql(u8, own_name, wanted)
            else
                isUnnamed(own_name) and std.mem.indexOfScalar(u8, own_name, '.') == null;
            if (!is_same) continue;
            for (selection.deps.sets.get(decl.tests)) |range| {
                try selection.spend(1 + range[1] - range[0]);
                for (selection.deps.tests[range[0] .. @as(usize, range[1]) + 1]) |full_name| {
                    if (!std.mem.endsWith(u8, full_name, decl.name)) continue;
                    const start = full_name.len - decl.name.len;
                    if (start == 0 or full_name[start - 1] == '.') return true;
                }
            }
        }
        return false;
    }

    pub fn isAffected(selection: *const Selection) bool {
        return selection.chosen.count() != 0 or selection.extra.count() != 0;
    }

    /// Adds what has to run along with the affected tests: tests that the edit
    /// may have added to the compilation, and tests without which the compiler
    /// would not find the others. Does nothing if no test is affected. Has to
    /// come after all changes.
    pub fn addCompanions(selection: *Selection) Error!void {
        if (!selection.isAffected()) return;
        for (selection.dormant.keys()) |name| try selection.extra.put(selection.arena, name, {});
        if (selection.deps.others) |others| {
            for (others) |name| try selection.extra.put(selection.arena, name, {});
        }
        for (selection.deps.tests, 0..) |name, t| {
            if (selection.extra.contains(name)) selection.chosen.set(t);
        }
        if (selection.deps.found_by != null or selection.containers.count() != 0) try selection.addFinders();
    }

    /// Tests with the same `found_by`.
    const Group = struct {
        members: std.ArrayList(u32) = .empty,
        /// An unaffected test that leads to the members, and is itself found
        /// without any affected test.
        via: ?u32 = null,
        is_visited: bool = false,
    };
    const Groups = std.AutoArrayHashMapUnmanaged(u32, Group);
    const unranked = std.math.maxInt(u32);

    fn addFinders(selection: *Selection) Error!void {
        const tests = selection.deps.tests;
        const found_by = selection.deps.found_by;
        var arena_state: ArenaAllocator = .init(selection.scratch);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try selection.spend(2 * tests.len);

        // Unaffected tests still refer to what they did before, so they are
        // preferred, in breadth-first order. That order is the rank of a test.
        const ranks = try arena.alloc(u32, tests.len);
        @memset(ranks, unranked);
        var rank_count: u32 = 0;
        var groups: Groups = .empty;
        for (selection.containers.keys()) |set| try groups.put(arena, set, .{});
        // Unnamed tests come first, because they run with any filter.
        for ([_]bool{ true, false }) |wants_unnamed| {
            for (tests, 0..) |name, t| {
                if (isUnnamed(name) != wants_unnamed) continue;
                if (if (found_by) |sets| sets[t] else null) |set| {
                    const entry = try groups.getOrPutValue(arena, set, .{});
                    try entry.value_ptr.members.append(arena, @intCast(t));
                } else selection.rank(ranks, &rank_count, @intCast(t));
            }
        }
        const Found = struct { rank: u32, set: u32 };
        var found: std.ArrayList(Found) = .empty;
        // Indexes into `groups`, which gets no more entries.
        var unresolved: std.ArrayList(u32) = .empty;
        for (0..groups.count()) |g| try unresolved.append(arena, @intCast(g));
        while (true) {
            found.clearRetainingCapacity();
            var kept: usize = 0;
            for (unresolved.items) |g| {
                // An empty set costs nothing else, and is visited every round.
                try selection.spend(1);
                const set = groups.keys()[g];
                const via = try selection.findLowestRank(set, ranks) orelse {
                    unresolved.items[kept] = g;
                    kept += 1;
                    continue;
                };
                groups.values()[g].via = via;
                try found.append(arena, .{ .rank = ranks[via], .set = set });
            }
            unresolved.shrinkRetainingCapacity(kept);
            // Every round but the last finds a group, so cycles end.
            if (found.items.len == 0) break;
            std.sort.heap(Found, found.items, {}, struct {
                fn lessThan(_: void, a: Found, b: Found) bool {
                    return if (a.rank == b.rank) a.set < b.set else a.rank < b.rank;
                }
            }.lessThan);
            for (found.items) |group| {
                for (groups.get(group.set).?.members.items) |t| selection.rank(ranks, &rank_count, t);
            }
        }

        var finders: BitSet = try .initEmpty(arena, tests.len);
        var pending: std.ArrayList(u32) = .empty;
        for (selection.containers.keys()) |set| try visit(arena, &groups, &pending, set);
        var affected = selection.chosen.iterator(.{});
        while (affected.next()) |t| try visit(arena, &groups, &pending, if (found_by) |sets| sets[t] else null);
        while (pending.pop()) |set| {
            if (groups.get(set).?.via) |t| {
                finders.set(t);
                try visit(arena, &groups, &pending, if (found_by) |sets| sets[t] else null);
                continue;
            }
            const ranges = selection.deps.sets.get(set);
            if (ranges.len == 0) return error.MalformedGraph;
            for (ranges) |range| {
                try selection.spend(1 + range[1] - range[0]);
                for (range[0]..@as(usize, range[1]) + 1) |t| {
                    finders.set(t);
                    try visit(arena, &groups, &pending, if (found_by) |sets| sets[t] else null);
                }
            }
        }
        selection.chosen.setUnion(finders);
    }

    fn rank(selection: *const Selection, ranks: []u32, count: *u32, t: u32) void {
        if (selection.chosen.isSet(t)) return;
        assert(ranks[t] == unranked);
        ranks[t] = count.*;
        count.* += 1;
    }

    fn findLowestRank(selection: *Selection, set: u32, ranks: []const u32) Error!?u32 {
        var best: ?u32 = null;
        for (selection.deps.sets.get(set)) |range| {
            try selection.spend(1 + range[1] - range[0]);
            for (range[0]..@as(usize, range[1]) + 1) |t| {
                if (ranks[t] < if (best) |b| ranks[b] else unranked) best = @intCast(t);
            }
        }
        return best;
    }

    /// Queues a value of `found_by` once.
    fn visit(arena: Allocator, groups: *Groups, pending: *std.ArrayList(u32), found_by: ?u32) Allocator.Error!void {
        const set = found_by orelse return;
        const group = groups.getPtr(set).?;
        if (group.is_visited) return;
        group.is_visited = true;
        try pending.append(arena, set);
    }

    /// The names of all selected tests in byte order, without duplicates.
    pub fn names(selection: *const Selection) Allocator.Error![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        var it = selection.chosen.iterator(.{});
        while (it.next()) |i| try list.append(selection.arena, selection.deps.tests[i]);
        try list.appendSlice(selection.arena, selection.extra.keys());
        std.sort.heap([]const u8, list.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        var count: usize = 0;
        for (list.items) |name| {
            if (count != 0 and std.mem.eql(u8, list.items[count - 1], name)) continue;
            list.items[count] = name;
            count += 1;
        }
        return list.items[0..count];
    }
};

/// Finds the tests of a source file.
const TestIterator = struct {
    source: [:0]const u8,
    tokenizer: std.zig.Tokenizer,
    /// Around the test that was returned last.
    scopes: Scopes,
    line: usize = 0,
    /// Where `line` was counted up to.
    scanned: usize = 0,

    const Found = struct {
        /// The name, or the brace of a test without a name.
        token: std.zig.Token,
        /// The lines of `test` and `token`, counted from 0.
        first_line: usize,
        last_line: usize,
    };

    fn init(arena: Allocator, source: [:0]const u8) TestIterator {
        return .{ .source = source, .tokenizer = .init(source), .scopes = .{ .arena = arena } };
    }

    fn isNested(tests: *const TestIterator) bool {
        return tests.scopes.open.items.len != 0;
    }

    fn next(tests: *TestIterator) Allocator.Error!?Found {
        while (true) {
            const keyword = tests.tokenizer.next();
            if (keyword.tag == .eof) return null;
            try tests.scopes.next(tests.source, keyword);
            if (keyword.tag != .keyword_test) continue;
            var ahead = tests.tokenizer;
            const token = ahead.next();
            switch (token.tag) {
                .string_literal, .identifier, .l_brace => {},
                else => continue,
            }
            const first_line = tests.line + std.mem.countScalar(u8, tests.source[tests.scanned..keyword.loc.start], '\n');
            tests.line = first_line + std.mem.countScalar(u8, tests.source[keyword.loc.start..token.loc.start], '\n');
            tests.scanned = token.loc.start;
            return .{ .token = token, .first_line = first_line, .last_line = tests.line };
        }
    }
};

/// Follows the braces of a source file.
const Scopes = struct {
    arena: Allocator,
    open: std.ArrayList(Scope) = .empty,
    /// The names of the unique containers around the current token, each
    /// followed by a dot.
    path: std.ArrayList(u8) = .empty,
    /// The part of `const Name = struct(...) {` that was read last.
    state: enum { other, keyword, name, value, container } = .other,
    name: []const u8 = "",
    paren_count: usize = 0,

    const Scope = struct { path_len: usize, is_unique: bool };

    fn assertInvariants(scopes: *const Scopes) void {
        const scope = scopes.open.getLastOrNull() orelse return assert(scopes.path.items.len == 0);
        assert(scope.path_len <= scopes.path.items.len);
        assert(scopes.paren_count == 0 or scopes.state == .container);
    }

    /// Whether everything around is a container declared by name. A container
    /// in a function can have several instances, of which only some are known.
    fn isUnique(scopes: *const Scopes) bool {
        return if (scopes.open.getLastOrNull()) |scope| scope.is_unique else true;
    }

    fn next(scopes: *Scopes, source: []const u8, token: std.zig.Token) Allocator.Error!void {
        scopes.assertInvariants();
        const state = scopes.state;
        if (state == .container) switch (token.tag) {
            .l_paren => {
                scopes.paren_count += 1;
                return;
            },
            .r_paren => {
                scopes.paren_count -|= 1;
                return;
            },
            .l_brace, .r_brace => {},
            else => if (scopes.paren_count != 0) return,
        };
        const is_container = state == .container and scopes.paren_count == 0;
        scopes.state = .other;
        scopes.paren_count = 0;
        switch (token.tag) {
            .l_brace => {
                const scope: Scope = .{ .path_len = scopes.path.items.len, .is_unique = is_container and scopes.isUnique() };
                try scopes.open.append(scopes.arena, scope);
                if (!scope.is_unique) return;
                try scopes.path.appendSlice(scopes.arena, scopes.name);
                try scopes.path.append(scopes.arena, '.');
            },
            .r_brace => if (scopes.open.pop()) |scope| scopes.path.shrinkRetainingCapacity(scope.path_len),
            .keyword_const, .keyword_var => scopes.state = .keyword,
            .identifier => if (state == .keyword) {
                scopes.name = source[token.loc.start..token.loc.end];
                scopes.state = .name;
            },
            .equal => if (state == .name) {
                scopes.state = .value;
            },
            .keyword_extern, .keyword_packed => scopes.state = if (state == .value) .value else .other,
            .keyword_struct, .keyword_union, .keyword_enum, .keyword_opaque => if (state == .value) {
                scopes.state = .container;
            },
            else => {},
        }
    }
};

/// The edit of one file. Lines are identified by a number per distinct text.
/// Line indexes count from 0, unlike the lines of a `Decl`.
const Change = struct {
    arena: Allocator,
    selection: *Selection,
    file: *const File,
    decls: []const Decl,
    texts: []const []const u8,
    old: []const u32,
    new: []const u32,
    /// For each new line the old line it was kept from, counted from 1, or 0.
    old_lines: []u32,

    /// Copies of each text left over in the current hunk, all zero in between.
    balance: []i64,
    is_touched: BitSet,
    touched: std.ArrayList(u32) = .empty,
    found: std.ArrayList(u32) = .empty,

    const no_match = std.math.maxInt(u32);

    fn init(arena: Allocator, selection: *Selection, file: *const File, old: []const u8, new: []const u8) Selection.Error!Change {
        if (old.len > MAX_SOURCE_BYTES or new.len > MAX_SOURCE_BYTES) return error.SourceTooLarge;
        var ids: std.StringArrayHashMapUnmanaged(void) = .empty;
        const old_lines = try internLines(arena, &ids, old);
        const new_lines = try internLines(arena, &ids, new);
        const decls = file.decls.?.items;
        for (decls) |*decl| {
            if (decl.lines[1] > old_lines.len) return error.GraphMismatch;
        }
        const balance = try arena.alloc(i64, ids.count());
        @memset(balance, 0);
        const kept_from = try arena.alloc(u32, new_lines.len);
        @memset(kept_from, 0);
        return .{
            .arena = arena,
            .selection = selection,
            .file = file,
            .decls = decls,
            .texts = ids.keys(),
            .old = old_lines,
            .new = new_lines,
            .old_lines = kept_from,
            .balance = balance,
            .is_touched = try .initEmpty(arena, decls.len),
        };
    }

    fn internLines(arena: Allocator, ids: *std.StringArrayHashMapUnmanaged(void), source: []const u8) Allocator.Error![]const u32 {
        const lines = try arena.alloc(u32, std.mem.countScalar(u8, source, '\n') + 1);
        var it = std.mem.splitScalar(u8, source, '\n');
        for (lines) |*line| line.* = @intCast((try ids.getOrPut(arena, it.next().?)).index);
        return lines;
    }

    fn run(change: *Change) Selection.Error!void {
        const matches = try change.matchLines();
        var i: usize = 0;
        var j: usize = 0;
        while (i < change.old.len or j < change.new.len) {
            if (i < change.old.len and matches[i] == j) {
                i += 1;
                change.old_lines[j] = @intCast(i);
                j += 1;
                continue;
            }
            const first_old = i;
            const first_new = j;
            while (i < change.old.len and matches[i] == no_match) i += 1;
            j = if (i < change.old.len) matches[i] else change.new.len;
            try change.addHunk(first_old, i, first_new, j);
        }
    }

    /// For each old line the new line it is kept as, or `no_match`. Finds the
    /// same matches as Python's `difflib.SequenceMatcher` without its junk
    /// heuristic: the longest common run, then the same on both sides of it.
    fn matchLines(change: *Change) Selection.Error![]const u32 {
        const arena = change.arena;
        // The positions of each text in the new lines, in ascending order.
        const starts = try arena.alloc(u32, change.texts.len + 1);
        @memset(starts, 0);
        for (change.new) |text| starts[text + 1] += 1;
        for (starts[1..], starts[0..change.texts.len]) |*start, previous| start.* += previous;
        const positions = try arena.alloc(u32, change.new.len);
        const filled = try arena.dupe(u32, starts);
        for (change.new, 0..) |text, j| {
            positions[filled[text]] = @intCast(j);
            filled[text] += 1;
        }

        const matches = try arena.alloc(u32, change.old.len);
        @memset(matches, no_match);
        // The length of the common run that ends in front of each new line, for
        // the previous and the current old line.
        var previous = try arena.alloc(u32, change.new.len + 1);
        var current = try arena.alloc(u32, change.new.len + 1);
        @memset(previous, 0);
        @memset(current, 0);

        const Span = struct { old: [2]usize, new: [2]usize };
        var pending: std.ArrayList(Span) = .empty;
        try pending.append(arena, .{ .old = .{ 0, change.old.len }, .new = .{ 0, change.new.len } });
        while (pending.pop()) |span| {
            var best_len: usize = 0;
            var best_old: usize = 0;
            var best_new: usize = 0;
            var written: []const u32 = &.{};
            for (change.old[span.old[0]..span.old[1]], span.old[0]..) |text, i| {
                const all = positions[starts[text]..starts[text + 1]];
                const from = lowerBound(all, span.new[0]);
                const here = all[from..][0..lowerBound(all[from..], span.new[1])];
                try change.selection.spend(1 + here.len);
                for (here) |j| {
                    const len = previous[j] + 1;
                    current[j + 1] = len;
                    if (len > best_len) {
                        best_len = len;
                        best_old = i + 1 - len;
                        best_new = j + 1 - len;
                    }
                }
                for (written) |j| previous[j + 1] = 0;
                written = here;
                std.mem.swap([]u32, &previous, &current);
            }
            for (written) |j| previous[j + 1] = 0;
            if (best_len == 0) continue;
            for (matches[best_old..][0..best_len], best_new..) |*match, j| match.* = @intCast(j);
            const before: Span = .{ .old = .{ span.old[0], best_old }, .new = .{ span.new[0], best_new } };
            const after: Span = .{ .old = .{ best_old + best_len, span.old[1] }, .new = .{ best_new + best_len, span.new[1] } };
            for ([_]Span{ before, after }) |side| {
                if (side.old[0] < side.old[1] and side.new[0] < side.new[1]) try pending.append(arena, side);
            }
        }
        return matches;
    }

    fn lowerBound(positions: []const u32, line: usize) usize {
        return std.sort.lowerBound(u32, positions, line, struct {
            fn order(wanted: usize, position: u32) std.math.Order {
                return std.math.order(wanted, position);
            }
        }.order);
    }

    fn assertInvariants(change: *const Change) void {
        assert(change.balance.len == change.texts.len);
        assert(change.old_lines.len == change.new.len);
        assert(change.is_touched.bit_length == change.decls.len);
    }

    /// Old lines `old_first..old_end` were replaced by new lines `new_first..new_end`.
    fn addHunk(change: *Change, old_first: usize, old_end: usize, new_first: usize, new_end: usize) Selection.Error!void {
        change.assertInvariants();
        if (old_end - old_first != new_end - new_first) {
            if (change.file.line_sensitive) |set| try change.selection.addSet(set);
        }
        const removed = change.old[old_first..old_end];
        const added = change.new[new_first..new_end];
        const has_removed = change.hasCode(removed);
        if (!has_removed and !change.hasCode(added)) return;

        change.touched.clearRetainingCapacity();
        if (!has_removed) {
            if (change.addsOnlyTests(added)) return;
            try change.findInnermost(old_first, old_end + 1);
            if (change.found.items.len == 0) try change.selection.addSet(change.file.tests);
            try change.touchFound();
        } else for (removed, old_first + 1..) |text, line| {
            if (!isCode(change.texts[text])) continue;
            try change.findInnermost(line, line);
            if (change.found.items.len == 0) try change.selection.addSet(change.file.tests);
            try change.touchFound();
        }
        for (change.touched.items) |d| {
            change.is_touched.unset(d);
            try change.addDecl(&change.decls[d], old_first, old_end, removed, added);
        }
    }

    fn addDecl(change: *Change, decl: *const Decl, old_first: usize, old_end: usize, removed: []const u32, added: []const u32) Selection.Error!void {
        const selection = change.selection;
        try selection.addSet(decl.tests);
        const start = decl.lines[0];
        const header = change.texts[change.old[start - 1]];
        try selection.spend(removed.len + added.len);

        var kept: ?u32 = null;
        if (old_first < start and start <= old_end) {
            if (declPrefix(header, decl.name)) |prefix| {
                for (added) |text| {
                    const line = change.texts[text];
                    if (!isCode(line) or !std.mem.startsWith(u8, line, prefix)) continue;
                    if (line.len > prefix.len and isWordByte(line[prefix.len])) continue;
                    kept = text;
                    break;
                }
            }
            if (kept == null) try change.addParent(decl);
        }

        // A line that is new here, at the level of the declaration or further
        // out, may be another declaration.
        for (added) |text| change.balance[text] += 1;
        for (removed) |text| change.balance[text] -= 1;
        if (kept) |text| change.balance[text] -= 1;
        const may_add_decl = for (added) |text| {
            const line = change.texts[text];
            if (change.balance[text] > 0 and isCode(line) and indentOf(line) <= indentOf(header) and
                std.mem.trim(u8, line, "\t )]};,").len != 0) break true;
        } else false;
        for (added) |text| change.balance[text] = 0;
        for (removed) |text| change.balance[text] = 0;
        if (may_add_decl) try change.addParent(decl);
    }

    /// Adds the tests of the closest declaration around `decl`, or of the file.
    fn addParent(change: *Change, decl: *const Decl) Selection.Error!void {
        try change.selection.spend(change.decls.len);
        var parent: ?*const Decl = null;
        for (change.decls) |*other| {
            if (!decl.isInside(other)) continue;
            if (parent == null or other.name.len > parent.?.name.len) parent = other;
        }
        try change.selection.addSet(if (parent) |p| p.tests else change.file.tests);
    }

    /// Sets `found` to the declarations around the lines `first` to `last`,
    /// counted from 1, that have no nested declaration around them.
    fn findInnermost(change: *Change, first: usize, last: usize) Selection.Error!void {
        const found = &change.found;
        found.clearRetainingCapacity();
        try change.selection.spend(change.decls.len);
        for (change.decls, 0..) |*decl, d| {
            if (decl.contains(first, last)) try found.append(change.arena, @intCast(d));
        }
        try change.selection.spend(found.items.len *| found.items.len);
        // Compared with all of them, so removal has to wait.
        const around = try change.arena.dupe(u32, found.items);
        defer change.arena.free(around);
        found.clearRetainingCapacity();
        for (around) |d| {
            const has_nested = for (around) |other| {
                if (change.decls[other].isInside(&change.decls[d])) break true;
            } else false;
            if (!has_nested) found.appendAssumeCapacity(d);
        }
        assert(around.len == 0 or found.items.len != 0);
    }

    fn touchFound(change: *Change) Allocator.Error!void {
        for (change.found.items) |d| {
            if (change.is_touched.isSet(d)) continue;
            change.is_touched.set(d);
            try change.touched.append(change.arena, d);
        }
    }

    fn hasCode(change: *const Change, lines: []const u32) bool {
        for (lines) |text| if (isCode(change.texts[text])) return true;
        return false;
    }

    /// Nothing depends on a new test, and `Selection.addFileTests` selects it by
    /// name. That does not hold for a test without a name.
    fn addsOnlyTests(change: *const Change, added: []const u32) bool {
        var level: ?usize = null;
        for (added) |text| {
            const line = change.texts[text];
            if (!isCode(line)) continue;
            const is_test = startsNamedTest(trimIndent(line));
            if (level == null) {
                if (!is_test) return false;
                level = indentOf(line);
            }
            if (indentOf(line) > level.? or is_test) continue;
            if (std.mem.trim(u8, line, whitespace ++ "})];,").len != 0) return false;
        }
        return level != null;
    }
};

const whitespace = " \t\r\x0b\x0c";

fn trimIndent(line: []const u8) []const u8 {
    return std.mem.trimStart(u8, line, whitespace);
}

fn indentOf(line: []const u8) usize {
    return line.len - trimIndent(line).len;
}

/// Neither blank nor a comment.
fn isCode(line: []const u8) bool {
    const text = trimIndent(line);
    return text.len != 0 and !std.mem.startsWith(u8, text, "//");
}

/// Bytes of non-ASCII characters count, which at worst selects more tests.
fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

fn startsWithWord(text: []const u8, word: []const u8) bool {
    return std.mem.startsWith(u8, text, word) and (text.len == word.len or !isWordByte(text[word.len]));
}

fn startsNamedTest(text: []const u8) bool {
    if (!startsWithWord(text, "test")) return false;
    const name = trimIndent(text["test".len..]);
    return name.len != 0 and name[0] != '{';
}

/// Whether a test name is one that the compiler made up, such as `S.test_0`.
fn isUnnamed(name: []const u8) bool {
    const last = name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| dot + 1 else 0..];
    if (last.len == "test_".len or !std.mem.startsWith(u8, last, "test_")) return false;
    for (last["test_".len..]) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// The start of the line `header` up to the end of the declared name. Null if
/// the line does not declare `full_name`.
fn declPrefix(header: []const u8, full_name: []const u8) ?[]const u8 {
    const name = full_name[if (std.mem.lastIndexOfScalar(u8, full_name, '.')) |dot| dot + 1 else 0..];
    for (0..header.len) |i| {
        if (i != 0 and isWordByte(header[i - 1])) continue;
        const keyword = for ([_][]const u8{ "const", "var", "fn" }) |word| {
            if (std.mem.startsWith(u8, header[i..], word)) break word;
        } else continue;
        const after = header[i + keyword.len ..];
        const rest = std.mem.trimStart(u8, after, " ");
        if (rest.len == after.len) continue;
        const start = header.len - rest.len;
        if (startsWithWord(rest, name)) return header[0 .. start + name.len];
        if (!std.mem.startsWith(u8, rest, "@\"")) continue;
        const quote = std.mem.indexOfScalarPos(u8, rest, 2, '"') orelse continue;
        if (quote + 1 < rest.len and isWordByte(rest[quote + 1])) continue;
        return header[0 .. start + quote + 1];
    }
    const text = trimIndent(header);
    for ([_][]const u8{ "test", "comptime" }) |word| {
        if (startsWithWord(text, word)) return header[0 .. indentOf(header) + word.len];
    }
    return null;
}

const testing = std.testing;

const example_source =
    \\const std = @import("std");
    \\
    \\const S = struct {
    \\    x: u32,
    \\
    \\    fn init() S {
    \\        return .{ .x = 1 };
    \\    }
    \\
    \\    fn deinit() void {}
    \\};
    \\
    \\const limit = 10;
    \\
    \\fn line() u32 {
    \\    return @src().line;
    \\}
    \\
;

/// Set `n` holds only test `n`, so that a selection names the sets behind it.
const example_graph =
    \\{
    \\  "version": 1,
    \\  "tests": ["root.test.file", "root.test.line", "root.test.S", "root.test.init",
    \\            "root.test.deinit", "root.test.limit", "root.test.fn"],
    \\  "files": [
    \\    {"path": "src/root.zig", "tests": 0, "line_sensitive": 1, "decls": [
    \\      {"name": "S", "lines": [3, 11], "tests": 2},
    \\      {"name": "S.init", "lines": [6, 8], "tests": 3},
    \\      {"name": "S.deinit", "lines": [10, 10], "tests": 4},
    \\      {"name": "limit", "lines": [13, 13], "tests": 5},
    \\      {"name": "line", "lines": [15, 17], "tests": 6}
    \\    ]},
    \\    {"path": "src/data.txt", "tests": 5}
    \\  ],
    \\  "sets": [[0], [1], [2], [3], [4], [5], [6]]
    \\}
;

const example_graph_with_finders = example_graph[0 .. example_graph.len - 1] ++
    \\, "found_by": [null, 0, 1, 2, 3, 6, 5], "others": ["root.test.other"]}
;

fn expectSelected(graph: []const u8, path: []const u8, old: ?[]const u8, new: ?[:0]const u8, expected: []const []const u8) !void {
    var deps: TestDeps = try .parse(testing.allocator, graph, "");
    defer deps.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
    try selection.addChange(path, old, new);
    try testing.expectEqualDeep(expected, try selection.names());
}

/// Replaces the only occurrence of `find` in the example.
fn expectEdit(find: []const u8, replacement: []const u8, expected: []const []const u8) !void {
    try testing.expectEqual(1, std.mem.count(u8, example_source, find));
    const at = std.mem.indexOf(u8, example_source, find).?;
    const new = try std.mem.concatWithSentinel(testing.allocator, u8, &.{
        example_source[0..at], replacement, example_source[at + find.len ..],
    }, 0);
    defer testing.allocator.free(new);
    errdefer std.debug.print("edit: {s} -> {s}\n", .{ find, replacement });
    try expectSelected(example_graph, "src/root.zig", example_source, new, expected);
}

test "a changed line selects the innermost declaration" {
    try expectEdit(".x = 1", ".x = 2", &.{"root.test.init"});
    try expectEdit("= 10", "= 11", &.{"root.test.limit"});
    // In `S`, but in none of its declarations.
    try expectEdit("x: u32", "x: u64", &.{"root.test.S"});
    // In no declaration.
    try expectEdit("@import(\"std\")", "@import(\"foo\")", &.{"root.test.file"});
    try expectEdit("\n\nconst limit = 10;", "", &.{ "root.test.file", "root.test.limit", "root.test.line" });
}

test "blank lines and comments only affect line numbers" {
    try expectEdit("\n\nconst limit", "\n// comment\nconst limit", &.{});
    try expectEdit("\n\nconst limit", "\n// comment\n\nconst limit", &.{"root.test.line"});
    try expectEdit("\n\nconst limit", "\n\n\nconst limit", &.{"root.test.line"});
}

test "line_sensitive is optional and needs a changed line count" {
    try expectEdit("return .{ .x = 1 };", "return .{\n            .x = 1 };", &.{ "root.test.init", "root.test.line" });
    try expectEdit("return .{ .x = 1 };", "return .{ .x = 3 };", &.{"root.test.init"});
    const graph =
        \\{"version":1,"tests":["a","b"],"files":[{"path":"a.zig","tests":0,"decls":[]}],"sets":[[1]]}
    ;
    try expectSelected(graph, "a.zig", "a\n", "a\n\n", &.{});
    try expectSelected(graph, "a.zig", "a\n", "b\n", &.{"b"});
}

test "added declarations select what surrounds them" {
    try expectEdit("\n\nconst limit", "\n\nconst extra = 1;\n\nconst limit", &.{ "root.test.file", "root.test.line" });
    try expectEdit("\n\n    fn init", "\n\n    fn extra() void {}\n\n    fn init", &.{ "root.test.S", "root.test.line" });
    // Replaces the blank line, so that no line count changes.
    try expectEdit("\n\nconst limit", "\nconst extra = 1;\nconst limit", &.{"root.test.file"});
    // In the same hunk as an edit of the declaration in front.
    try expectEdit("fn deinit() void {}", "fn deinit() void { }\n    fn extra() void {}", &.{ "root.test.S", "root.test.deinit", "root.test.line" });
    try expectEdit("const limit = 10;", "const limit = 11;\nconst extra = 1;", &.{ "root.test.file", "root.test.limit", "root.test.line" });
    try expectEdit(".x = 1 };\n    }\n", ".x = 2 };\n    }\n    fn extra() void {}\n", &.{ "root.test.S", "root.test.init", "root.test.line" });
}

test "a renamed declaration selects its parent, a new signature does not" {
    try expectEdit("fn init()", "fn create()", &.{ "root.test.S", "root.test.init" });
    try expectEdit("fn init()", "pub fn init()", &.{ "root.test.S", "root.test.init" });
    try expectEdit("fn init()", "fn initial()", &.{ "root.test.S", "root.test.init" });
    try expectEdit("fn init() S", "fn init(_: u8) S", &.{"root.test.init"});
    try expectEdit("const limit", "const limits", &.{ "root.test.file", "root.test.limit" });
    try expectEdit("const limit = 10", "const limit: u8 = 10", &.{"root.test.limit"});
}

test "new tests are selected by name" {
    try expectEdit("const limit = 10;\n", "const limit = 10;\n\ntest \"new \\x41\\u{e9}\" {\n    f();\n}\n", &.{ "root.test.line", "test.new A\u{e9}" });
    try expectEdit("const limit = 10;\n", "const limit = 10;\n\ntest limit {\n    f();\n}\n", &.{ "decltest.limit", "root.test.line" });
    try expectEdit("const limit = 10;\n", "const limit = 10;\n\ntest @\"a b\" {}\n", &.{ "decltest.a b", "root.test.line" });
    // The graph has a test of that name in another place.
    try expectEdit("const limit = 10;\n", "const limit = 10;\n\ntest \"init\" {}\n", &.{ "root.test.line", "test.init" });
    // A test and a declaration.
    try expectEdit("const limit = 10;\n", "const limit = 10;\n\ntest \"new\" {}\nconst extra = 1;\n", &.{ "root.test.file", "root.test.line", "test.new" });
}

test "a test that the graph lacks is selected without being edited" {
    const graph =
        \\{"version":1,"tests":["root.test.a"],"files":[{"path":"a.zig","tests":0,"decls":[
        \\{"name":"test.a","lines":[1,1],"tests":0}]}],"sets":[[0]]}
    ;
    try expectSelected(graph, "a.zig", "test \"a\" {}\ntest \"b\" {}\n", "test \"a\" {}\ntest \"b\" {}\n\n", &.{"test.b"});
}

test "missing old or new sources and files without declarations select the whole file" {
    try expectSelected(example_graph, "src/root.zig", example_source, null, &.{"root.test.file"});
    try expectSelected(example_graph, "src/root.zig", null, "test \"init\" {}", &.{ "root.test.file", "test.init" });
    try expectSelected(example_graph, "src/data.txt", "a", "b", &.{"root.test.limit"});
    try expectSelected(example_graph, "src/data.txt", "a", "a", &.{});
    try testing.expectError(error.UnmappedFile, expectSelected(example_graph, "src/other.zig", "a", "b", &.{}));
}

test "a graph of other sources is an error" {
    try testing.expectError(error.GraphMismatch, expectSelected(example_graph, "src/root.zig", "a\n", "b\n", &.{}));
}

test "single indexes and inclusive ranges" {
    const graph =
        \\{"version":1,"tests":["t0","t1","t2","t3","t4"],"files":[
        \\{"path":"empty","tests":0},{"path":"range","tests":1},{"path":"mixed","tests":2},{"path":"all","tests":3}
        \\],"sets":[[],[[1,3]],[0,[2,2],4],[[0,4]]]}
    ;
    try expectSelected(graph, "empty", "", "x", &.{});
    try expectSelected(graph, "range", "", "x", &.{ "t1", "t2", "t3" });
    try expectSelected(graph, "mixed", "", "x", &.{ "t0", "t2", "t4" });
    try expectSelected(graph, "all", "", "x", &.{ "t0", "t1", "t2", "t3", "t4" });
}

test "ranges over whole words of the bit set" {
    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"version\":1,\"tests\":[\"t\"");
    for (1..128) |_| try json.writer.writeAll(",\"t\"");
    try json.writer.writeAll("],\"files\":[{\"path\":\"a\",\"tests\":0},{\"path\":\"b\",\"tests\":1}],\"sets\":[[[0,127]],[[64,127]]]}");
    var deps: TestDeps = try .parse(testing.allocator, json.written(), "");
    defer deps.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "a", "b" }, [_]usize{ 128, 64 }) |path, count| {
        var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
        try selection.addWholeFile(path);
        try testing.expectEqual(count, selection.chosen.count());
    }
}

fn parseAndFree(gpa: Allocator, graph: []const u8) TestDeps.ParseError!void {
    var deps: TestDeps = try .parse(gpa, graph, "/repo");
    deps.deinit();
}

test "malformed graphs are errors" {
    const Case = struct { TestDeps.ParseError, []const u8 };
    const tests = "\"version\":1,\"tests\":[\"a\",\"b\",\"c\"],";
    const long_path = @as([MAX_PATH_BYTES + 1]u8, @splat('x'));
    const files = "\"files\":[{\"path\":\"a.zig\",\"tests\":0}],";
    for ([_]Case{
        .{ error.MalformedGraph, "" },
        .{ error.MalformedGraph, "null" },
        .{ error.MalformedGraph, "[]" },
        .{ error.MalformedGraph, "{}" },
        .{ error.MalformedGraph, "{\"version\":\"1\"}" },
        .{ error.MalformedGraph, "{\"version\":1}" },
        .{ error.UnsupportedVersion, "{\"version\":2}" },
        .{ error.UnsupportedVersion, "{\"version\":-1}" },
        .{ error.UnsupportedVersion, "{\"version\":0,\"tests\":{}}" },
        .{ error.EmptyGraph, "{\"version\":1,\"tests\":[],\"files\":[],\"sets\":[]}" },
        .{ error.EmptyGraph, "{" ++ tests ++ "\"files\":[],\"sets\":[]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ "\"sets\":[[]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":{}}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]]} x" },
        .{ error.MalformedGraph, "{" ++ tests ++ tests ++ files ++ "\"sets\":[[]]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ files ++ "\"sets\":[]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ files ++ "\"sets\":[[3]]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ files ++ "\"sets\":[[[0,3]]]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ files ++ "\"sets\":[[[2,1]]]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ files ++ "\"sets\":[[[0,4294967295]]]}" },
        // Not used by any file, but still a sign of a broken graph.
        .{ error.IndexOutOfBounds, "{" ++ tests ++ files ++ "\"sets\":[[],[9]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[-1]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[4294967296]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[0.5]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[\"0\"]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[[0]]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[[0,1,2]]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[[[0,1]]]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[0]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ "\"files\":[{\"tests\":0}],\"sets\":[[]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ "\"files\":[{\"path\":\"a\"}],\"sets\":[[]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ "\"files\":[{\"path\":\"\",\"tests\":0}],\"sets\":[[]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ "\"files\":[{\"path\":\"" ++ long_path ++ "\",\"tests\":0}],\"sets\":[[]]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ "\"files\":[{\"path\":\"a\",\"tests\":0,\"line_sensitive\":1}],\"sets\":[[]]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ "\"files\":[{\"path\":\"a\",\"tests\":0,\"decls\":[{\"name\":\"a\",\"lines\":[1,1],\"tests\":1}]}],\"sets\":[[]]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ "\"files\":[{\"path\":\"a\",\"tests\":0,\"decls\":[{\"name\":\"a\",\"lines\":[0,1],\"tests\":0}]}],\"sets\":[[]]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ "\"files\":[{\"path\":\"a\",\"tests\":0,\"decls\":[{\"name\":\"a\",\"lines\":[7,3],\"tests\":0}]}],\"sets\":[[]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ "\"files\":[{\"path\":\"a\",\"tests\":0,\"decls\":[{\"name\":\"a\",\"tests\":0}]}],\"sets\":[[]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"found_by\":[]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"found_by\":[null,null]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"found_by\":[null,null,null,null]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"found_by\":[null,null,-1]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"found_by\":[null,null,[0]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"found_by\":0}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ files ++ "\"sets\":[[]],\"found_by\":[null,0,1]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"others\":[0]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"others\":{}}" },
        .{ error.MalformedGraph, "{" ++ tests ++ files ++ "\"sets\":[[]],\"others\":[null]}" },
        .{ error.IndexOutOfBounds, "{" ++ tests ++ "\"files\":[{\"path\":\"a\",\"tests\":0,\"found_by\":1}],\"sets\":[[]]}" },
        .{ error.MalformedGraph, "{" ++ tests ++ "\"files\":[{\"path\":\"a\",\"tests\":0,\"found_by\":\"x\"}],\"sets\":[[]]}" },
        .{ error.DuplicatePath, "{" ++ tests ++ "\"files\":[{\"path\":\"b/a\",\"tests\":0},{\"path\":\".\\\\b\\\\a\",\"tests\":0}],\"sets\":[[]]}" },
    }) |case| {
        errdefer std.debug.print("graph: {s}\n", .{case[1]});
        try testing.expectError(case[0], parseAndFree(testing.allocator, case[1]));
    }
}

test "every truncation of a graph is an error" {
    for (0..example_graph.len) |len| {
        try testing.expectError(error.MalformedGraph, parseAndFree(testing.allocator, example_graph[0..len]));
    }
}

test "changed bytes of a graph never crash the parser or the selection" {
    var prng: std.Random.DefaultPrng = .init(8);
    const random = prng.random();
    const buffer = try testing.allocator.dupe(u8, example_graph_with_finders);
    defer testing.allocator.free(buffer);
    for (0..2000) |_| {
        @memcpy(buffer, example_graph_with_finders);
        for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
            buffer[random.uintLessThan(usize, buffer.len)] = "0123456789[]{},:\"-e\\ \x00\xff"[random.uintLessThan(usize, 23)];
        }
        var deps = TestDeps.parse(testing.allocator, buffer, "") catch continue;
        defer deps.deinit();
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
        selection.addChange("src/root.zig", example_source, "const limit = 11;\n") catch continue;
        selection.addCompanions() catch continue;
        // Everything but the last line of the example is gone.
        _ = try selection.names();
    }
}

test "oversized and deeply nested graphs are errors" {
    const gpa = testing.allocator;
    const spaces = try gpa.alloc(u8, MAX_GRAPH_BYTES + 1);
    defer gpa.free(spaces);
    @memset(spaces, ' ');
    try testing.expectError(error.GraphTooLarge, parseAndFree(gpa, spaces));

    const Case = struct { []const u8, []const u8, usize };
    for ([_]Case{
        .{ "{\"version\":1,\"x\":", "[", 1024 * 1024 },
        .{ "{\"version\":1,\"sets\":", "[", 1024 * 1024 },
        .{ "{\"version\":1,\"files\":", "[{\"decls\":", 100 * 1024 },
        .{ "{\"version\":1,\"tests\":[\"\"", ",\"\"", MAX_TESTS },
        .{ "{\"version\":1,\"sets\":[[]", ",[]", MAX_SETS },
        .{ "{\"version\":1,\"sets\":[[0", ",0", MAX_RANGES },
    }) |case| {
        var json: std.Io.Writer.Allocating = .init(gpa);
        defer json.deinit();
        try json.writer.writeAll(case[0]);
        for (0..case[2]) |_| try json.writer.writeAll(case[1]);
        try testing.expectError(error.MalformedGraph, parseAndFree(gpa, json.written()));
    }
}

test "graph parsing and selection release everything when an allocation fails" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            var deps: TestDeps = try .parse(gpa, example_graph_with_finders, "");
            defer deps.deinit();
            var arena: ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var selection: Selection = try .init(arena.allocator(), gpa, &deps);
            try selection.addChange("src/root.zig", example_source, "test \"x\" {}\n");
            try selection.addCompanions();
            try testing.expect((try selection.names()).len != 0);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "a costly comparison is given up instead of cut short" {
    const old = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(old);
    @memset(old, '\n');
    const new = try testing.allocator.allocSentinel(u8, old.len - 1, 0);
    defer testing.allocator.free(new);
    @memset(new, '\n');
    try testing.expectError(error.WorkLimit, expectSelected(example_graph, "src/root.zig", old, new, &.{}));
}

test "paths are normalized relative to the root" {
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "src/a.zig", "src/a.zig" },
        .{ "./src//a.zig", "src/a.zig" },
        .{ ".\\src\\a.zig", "src/a.zig" },
        .{ "src/../lib/a.zig", "lib/a.zig" },
        .{ "/repo/src/a.zig", "src/a.zig" },
        .{ "/repo/./src/a.zig", "src/a.zig" },
        .{ "/repo2/src/a.zig", null },
        .{ "/repo", null },
        .{ "/repo/", null },
        .{ "/repo/../etc/passwd", null },
        .{ "../a.zig", null },
        .{ "src/../../a.zig", null },
        .{ "C:\\repo\\a.zig", null },
        .{ ".", null },
        .{ "", null },
    }) |case| {
        var buffer: [MAX_PATH_BYTES]u8 = undefined;
        errdefer std.debug.print("path: {s}\n", .{case[0]});
        try testing.expectEqualDeep(case[1], try normalizePath(&buffer, "/repo", case[0]));
    }
    var buffer: [MAX_PATH_BYTES]u8 = undefined;
    try testing.expectEqualDeep("src/a.zig", try normalizePath(&buffer, "C:\\repo", "C:\\repo\\src\\a.zig"));
    try testing.expectEqualDeep(null, try normalizePath(&buffer, "", "/src/a.zig"));
    try testing.expectError(error.PathTooLong, normalizePath(&buffer, "", &@as([MAX_PATH_BYTES + 1]u8, @splat('a'))));
}

test "filters start at the kind of test" {
    try testing.expectEqualStrings("test.a.test.b", filterName("root.S.test.a.test.b"));
    try testing.expectEqualStrings("test.a", filterName("test.a"));
    try testing.expectEqualStrings("decltest.a", filterName("x.decltest.a"));
    try testing.expectEqualStrings("root.test_0", filterName("root.test_0"));
    try testing.expectEqualStrings("latest.a", filterName("latest.a"));
}

/// A graph with one file per set, so that a change of the file `n` affects the
/// tests in set `n`. `rest` follows the sets.
fn expectCompanions(comptime tests: []const u8, comptime sets: []const u8, comptime rest: []const u8, path: []const u8, expected: []const []const u8) !void {
    const graph = "{\"version\":1,\"tests\":" ++ tests ++ ",\"files\":[" ++
        "{\"path\":\"0\",\"tests\":0},{\"path\":\"1\",\"tests\":1},{\"path\":\"2\",\"tests\":2},{\"path\":\"3\",\"tests\":3}" ++
        "],\"sets\":" ++ sets ++ rest ++ "}";
    var deps: TestDeps = try .parse(testing.allocator, graph, "");
    defer deps.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
    try selection.addWholeFile(path);
    try selection.addCompanions();
    try testing.expectEqualDeep(expected, try selection.names());
}

test "the tests that lead to an affected test are selected" {
    const tests = "[\"a\",\"b\",\"c\",\"d\"]";
    const sets = "[[0],[1],[2],[3]]";
    // Direct, then transitive: d is found by c, c by b, b by a.
    try expectCompanions(tests, sets, ",\"found_by\":[null,0,null,null]", "1", &.{ "a", "b" });
    try expectCompanions(tests, sets, ",\"found_by\":[null,0,1,2]", "3", &.{ "a", "b", "c", "d" });
    try expectCompanions(tests, sets, ",\"found_by\":[null,0,1,2]", "1", &.{ "a", "b" });
    // Always found.
    try expectCompanions(tests, sets, ",\"found_by\":[null,null,null,null]", "3", &.{"d"});
    try expectCompanions(tests, sets, ",\"found_by\":null", "3", &.{"d"});
    try expectCompanions(tests, sets, "", "3", &.{"d"});
}

test "an unaffected test is preferred to find another one" {
    const tests = "[\"a\",\"b\",\"r.test_0\",\"d\"]";
    // d is found by a, b or the unnamed test.
    const found_by = ",\"found_by\":[null,null,null,4]";
    try expectCompanions(tests, "[[3],[0,3],[2,3],[0,1,2,3],[[0,2]]]", found_by, "0", &.{ "d", "r.test_0" });
    try expectCompanions(tests, "[[3],[0,3],[2,3],[0,1,2,3],[[0,2]]]", found_by, "2", &.{ "a", "d", "r.test_0" });
    // With all of them affected, any may have lost the reference.
    try expectCompanions(tests, "[[3],[0,3],[2,3],[0,1,2,3],[[0,2]]]", found_by, "3", &.{ "a", "b", "d", "r.test_0" });
    try expectCompanions(tests, "[[0,3],[],[],[],[0]]", found_by, "0", &.{ "a", "d" });
    // b is unaffected, but only found by a, which is affected.
    try expectCompanions(tests, "[[0,3],[],[],[],[1,2],[0]]", ",\"found_by\":[null,5,5,4]", "0", &.{ "a", "b", "d", "r.test_0" });
}

test "tests that find each other end the search" {
    const tests = "[\"a\",\"b\",\"c\",\"d\"]";
    try expectCompanions(tests, "[[0],[1],[2],[3]]", ",\"found_by\":[1,0,2,null]", "0", &.{ "a", "b" });
    try expectCompanions(tests, "[[0],[1],[2],[3]]", ",\"found_by\":[1,0,2,null]", "2", &.{"c"});
    try expectCompanions(tests, "[[0],[1],[2],[3],[0,3]]", ",\"found_by\":[1,4,2,null]", "0", &.{ "a", "b", "d" });
    // Nothing leads to b.
    try testing.expectError(error.MalformedGraph, expectCompanions(tests, "[[0],[1],[],[3]]", ",\"found_by\":[null,2,null,null]", "1", &.{}));
    try expectCompanions(tests, "[[0],[1],[],[3]]", ",\"found_by\":[null,2,null,null]", "0", &.{"a"});
}

test "others are only selected along with an affected test" {
    const tests = "[\"a\",\"b\",\"c\",\"d\"]";
    try expectCompanions(tests, "[[],[1],[],[]]", ",\"others\":[\"x.test.y\",\"test.z\"]", "0", &.{});
    try expectCompanions(tests, "[[],[1],[],[]]", ",\"others\":[\"x.test.y\",\"test.z\"]", "1", &.{ "b", "test.z", "x.test.y" });
    try expectCompanions(tests, "[[],[1],[],[]]", ",\"others\":[]", "1", &.{"b"});
    // One that is also in the graph has to be found, too.
    try expectCompanions(tests, "[[],[1],[],[3]]", ",\"others\":[\"c\"],\"found_by\":[null,null,3,null]", "1", &.{ "b", "c", "d" });
}

fn expectAdded(graph: []const u8, old: []const u8, new: [:0]const u8, expected: []const []const u8) !void {
    var deps: TestDeps = try .parse(testing.allocator, graph, "");
    defer deps.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
    try selection.addChange("a.zig", old, new);
    try selection.addCompanions();
    try testing.expectEqualDeep(expected, try selection.names());
}

test "a new test brings the tests that lead to its file" {
    const head = "{\"version\":1,\"tests\":[\"root.test.x\",\"a.test.a\"],\"sets\":[[],[0]],\"found_by\":[null,1],\"others\":[\"b.test.o\"]," ++
        "\"files\":[{\"path\":\"a.zig\",\"tests\":0,\"decls\":[]";
    const old = "const S = struct {\n    test \"dormant\" {}\n};\n";
    const new = old ++ "test \"new\" {}\n";
    const nested = "const S = struct {\n    test \"dormant\" {}\n    test \"new\" {}\n};\n";
    try expectAdded(head ++ ",\"found_by\":1}]}", old, new, &.{ "b.test.o", "root.test.x", "test.new" });
    try expectAdded(head ++ ",\"found_by\":null}]}", old, new, &.{ "b.test.o", "test.new" });
    try expectAdded(head ++ "}]}", old, new, &.{ "b.test.o", "test.new" });
    // Any test may lead to the container.
    try expectAdded(head ++ ",\"found_by\":1}]}", old, nested, &.{ "b.test.o", "root.test.x", "test." });
    // `others` has the dormant test if it matters.
    try expectAdded(head ++ ",\"found_by\":1}]}", old, old ++ "\n", &.{});
}

/// Tests in an unchanged file that the graph has.
fn expectDormant(graph: []const u8, source: [:0]const u8, expected: []const []const u8) !void {
    var deps: TestDeps = try .parse(testing.allocator, graph, "");
    defer deps.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
    try selection.addFileTests(source, .{ .unchanged = deps.find("a.zig").? });
    try testing.expect(!selection.isAffected());
    try testing.expectEqual(expected.len, selection.dormant.count());
    for (expected, selection.dormant.keys()) |want, got| try testing.expectEqualStrings(want, got);
}

test "only the same declaration covers an unchanged nested test" {
    const source =
        \\const A = struct {
        \\    test "check" {}
        \\};
        \\const B = packed struct(u8) {
        \\    test "check" {}
        \\    const C = union(enum) {
        \\        test "check" {}
        \\    };
        \\};
        \\fn G(comptime T: type) type {
        \\    return struct {
        \\        const D = struct {
        \\            test "check" {}
        \\        };
        \\        x: T,
        \\    };
        \\}
        \\test "check" {}
    ;
    const head = "{\"version\":1,\"tests\":[\"a.A.test.check\",\"a.B.C.test.check\",\"a.D.test.check\",\"root.test.x\"]," ++
        "\"sets\":[[],[0],[1],[2],[3]],\"files\":[{\"path\":\"a.zig\",\"tests\":0";
    const a = "{\"name\":\"A.test.check\",\"lines\":[2,2],\"tests\":1}";
    const c = "{\"name\":\"B.C.test.check\",\"lines\":[7,7],\"tests\":2}";
    // Of another line, of another test, of no test, and of one instance.
    const b_elsewhere = "{\"name\":\"B.test.check\",\"lines\":[2,2],\"tests\":1}";
    const b_other = "{\"name\":\"B.test.check\",\"lines\":[5,5],\"tests\":4}";
    const b_unused = "{\"name\":\"B.test.check\",\"lines\":[5,5],\"tests\":0}";
    const d = "{\"name\":\"D.test.check\",\"lines\":[13,13],\"tests\":3}";
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, usize };
    for ([_]Case{
        .{ "", 4 },
        .{ ",\"decls\":[]", 4 },
        .{ ",\"decls\":[" ++ a ++ "]", 3 },
        .{ ",\"decls\":[" ++ a ++ "," ++ c ++ "]", 2 },
        .{ ",\"decls\":[" ++ a ++ "," ++ c ++ "," ++ d ++ "," ++ b_elsewhere ++ "," ++ b_other ++ "," ++ b_unused ++ "]", 2 },
    }) |case| {
        const graph = try std.mem.concat(arena.allocator(), u8, &.{ head, case[0], "}]}" });
        var deps: TestDeps = try .parse(testing.allocator, graph, "");
        defer deps.deinit();
        var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
        var uncovered: usize = 0;
        const origin: Selection.FileOrigin = .{ .unchanged = deps.find("a.zig").? };
        for ([_]struct { []const u8, usize, bool }{
            .{ "A.", 2, true }, .{ "B.", 5, true }, .{ "B.C.", 7, true }, .{ "", 13, false },
        }) |place| {
            var scopes: Scopes = .{ .arena = arena.allocator() };
            try scopes.path.appendSlice(arena.allocator(), place[0]);
            try scopes.open.append(arena.allocator(), .{ .path_len = 0, .is_unique = place[2] });
            uncovered += @intFromBool(!try selection.isCovered(origin, place[1], &scopes, "test.check"));
        }
        errdefer std.debug.print("decls: {s}\n", .{case[0]});
        try testing.expectEqual(case[1], uncovered);
        try expectDormant(graph, source, &.{"test.check"});
    }
    // All of them covered, but for the function.
    const covered = head ++ ",\"decls\":[" ++ a ++ "," ++ c ++ ",{\"name\":\"B.test.check\",\"lines\":[5,5],\"tests\":1}]}]}";
    const without_function = source[0..std.mem.indexOf(u8, source, "fn G").?];
    const text = try arena.allocator().dupeSentinel(u8, without_function, 0);
    try expectDormant(covered, text, &.{"test.check"});
    const all_covered = try std.mem.replaceOwned(u8, arena.allocator(), covered, "\"a.D.test.check\"", "\"a.B.test.check\"");
    const right_set = try std.mem.replaceOwned(u8, arena.allocator(), all_covered, "[5,5],\"tests\":1", "[5,5],\"tests\":3");
    try expectDormant(right_set, text, &.{});
}

test "an unchanged test in an edited file is not covered by its short name" {
    const graph =
        \\{"version":1,"tests":["a.A.test.check","a.test.x"],"sets":[[],[0],[1]],"files":[{"path":"a.zig","tests":0,"decls":[
        \\{"name":"A.test.check","lines":[2,2],"tests":1},{"name":"test.x","lines":[7,9],"tests":2}]}]}
    ;
    const containers = "const A = struct {\n    test \"check\" {}\n};\nconst B = struct {\n    test \"check\" {}\n};\n";
    const old = containers ++ "test \"x\" {\n    a();\n}\n";
    try expectAdded(graph, old, "\n" ++ containers ++ "test \"x\" {\n    _ = B;\n}\n", &.{ "a.test.x", "test.check" });
    const only_a = "const A = struct {\n    test \"check\" {}\n};\n\n\n\n";
    try expectAdded(graph, only_a ++ "test \"x\" {\n    a();\n}\n", "\n" ++ only_a ++ "test \"x\" {\n    b();\n}\n", &.{"a.test.x"});
}

test "tests without a name that may be new are errors" {
    const graph =
        \\{"version":1,"tests":["a.test_0","a.S.test_0","a.test.x"],"sets":[[],[0],[1],[2]],"files":[{"path":"a.zig","tests":0,"decls":[
        \\{"name":"test_0","lines":[1,1],"tests":1},{"name":"S.test_0","lines":[3,3],"tests":2},
        \\{"name":"test.x","lines":[5,7],"tests":3}]}]}
    ;
    const container = "test {}\nconst S = struct {\n    test {}\n};\n";
    const old = container ++ "test \"x\" {\n    a();\n}\n";
    // Those that the graph has do not matter, wherever they moved.
    try expectAdded(graph, old, "\n" ++ container ++ "test \"x\" {\n    b();\n}\n", &.{"a.test.x"});
    try expectDormant(graph, old, &.{});
    for ([_][:0]const u8{
        old ++ "test {\n    b();\n}\n",
        old ++ "test\n{\n    b();\n}\n",
        old ++ "test { // comment\n}\n",
        old ++ "test \"y\" {}\ntest {}\n",
        old ++ "test \"y\" {\n    _ = struct {\n        test {}\n    };\n}\n",
        "test {}\nconst S = struct {\n    test {}\n    test {}\n};\ntest \"x\" {\n    a();\n}\n",
        // The container is another one.
        "test {}\nconst R = struct {\n    test {}\n};\ntest \"x\" {\n    a();\n}\n",
    }) |new| {
        errdefer std.debug.print("new: {s}\n", .{new});
        try testing.expectError(error.AnonymousTest, expectAdded(graph, old, new, &.{}));
    }
    // In containers that the graph does not show to be in use.
    for ([_][:0]const u8{
        "test {}\n\nconst S = struct {\n    test {}\n};\n",
        "test {}\nfn S() type { return struct {\n    test {}\n}; }\n",
        "test {}\nconst R = struct {\n    test {}\n};\n",
    }) |source| {
        try testing.expectError(error.AnonymousTest, expectDormant(graph, source, &.{}));
    }
    var deps: TestDeps = try .parse(testing.allocator, graph, "");
    defer deps.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
    try testing.expectError(error.AnonymousTest, selection.addFileTests("test {}\n", .absent));
    try selection.addFileTests("// test {}\nconst a = \"test {}\";\n", .absent);
}

test "a hunk with a test without a name is not only tests" {
    // Selects the file, even if the caller ignored the error.
    const graph =
        \\{"version":1,"tests":["a.test.x"],"sets":[[0]],"files":[{"path":"a.zig","tests":0,"decls":[]}]}
    ;
    var deps: TestDeps = try .parse(testing.allocator, graph, "");
    defer deps.deinit();
    for ([_]struct { [:0]const u8, usize }{
        .{ "a\ntest {\n}\n", 1 }, .{ "a\ntest\n{\n}\n", 1 }, .{ "a\ntest{}\n", 1 }, .{ "a\ntest \"y\" {\n}\ntest {\n}\n", 1 }, .{ "a\ntest \"y\" {\n}\n", 0 },
    }) |case| {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
        selection.addChange("a.zig", "a\n", case[0]) catch |err| try testing.expectEqual(error.AnonymousTest, err);
        try testing.expectEqual(case[1], selection.chosen.count());
    }
}

test "a costly search for finders is given up" {
    const gpa = testing.allocator;
    var json: std.Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    // Each of the sets holds every test, and no test is always found.
    const count = 32 * 1024;
    try json.writer.writeAll("{\"version\":1,\"files\":[{\"path\":\"a\",\"tests\":0}],\"tests\":[\"t\"");
    for (1..count) |_| try json.writer.writeAll(",\"t\"");
    try json.writer.writeAll("],\"found_by\":[0");
    for (1..count) |t| try json.writer.print(",{d}", .{t});
    try json.writer.print("],\"sets\":[[[0,{d}]]", .{count - 1});
    for (1..count) |_| try json.writer.print(",[[0,{d}]]", .{count - 1});
    try json.writer.writeAll("]}");
    var deps: TestDeps = try .parse(gpa, json.written(), "");
    defer deps.deinit();
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var selection: Selection = try .init(arena.allocator(), gpa, &deps);
    try selection.addWholeFile("a");
    try testing.expectError(error.WorkLimit, selection.addCompanions());
}

test "addTests without a file selects what the graph cannot vouch for" {
    const signature: fn (*Selection, [:0]const u8, Selection.Origin, ?BitSet) Selection.Error!void = Selection.addTests;
    _ = signature;
    // Both graphs know a test with the short name of the nested ones.
    const plain =
        \\{"version":1,"tests":["a.A.test.check","a.test.top"],"sets":[[0],[1]],"others":[],"files":[{"path":"a.zig","tests":0,"decls":[
        \\{"name":"A.test.check","lines":[2,2],"tests":0},{"name":"test.top","lines":[7,7],"tests":1}]}]}
    ;
    const with_finders =
        \\{"version":1,"tests":["a.A.test.check","a.test.top"],"sets":[[0],[1]],"files":[{"path":"a.zig","tests":0,"found_by":1}]}
    ;
    const source =
        \\const A = struct {
        \\    test "check" {}
        \\};
        \\const B = struct {
        \\    test "check" {}
        \\};
        \\test "top" {}
        \\test A {}
        \\test {}
    ;
    const nested_unnamed = "const S = struct {\n    test {}\n};\n";
    const line_count = 9;
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const no_lines: BitSet = try .initEmpty(arena.allocator(), line_count);
    var last_line: BitSet = try .initEmpty(arena.allocator(), line_count);
    last_line.set(line_count - 1);
    // Shorter than the source.
    const short: BitSet = try .initEmpty(arena.allocator(), 1);
    const all: []const []const u8 = &.{ "decltest.A", "test.check", "test.top" };
    const Case = struct { []const u8, [:0]const u8, Selection.Origin, ?BitSet, Selection.Error![]const []const u8 };
    for ([_]Case{
        .{ plain, source, .unchanged, null, &.{"test.check"} },
        .{ with_finders, source, .unchanged, null, &.{"test.check"} },
        .{ plain, source, .changed, no_lines, all },
        .{ with_finders, source, .changed, no_lines, &.{"test."} },
        .{ plain, source, .changed, last_line, error.AnonymousTest },
        .{ plain, source, .changed, short, error.AnonymousTest },
        .{ plain, source, .changed, null, error.AnonymousTest },
        .{ plain, source, .absent, null, error.AnonymousTest },
        .{ plain, "test \"top\" {}\n", .absent, null, &.{"test.top"} },
        .{ plain, "test \"top\" {}\n", .changed, null, &.{"test.top"} },
        .{ plain, nested_unnamed, .unchanged, null, error.AnonymousTest },
        .{ plain, nested_unnamed, .changed, no_lines, error.AnonymousTest },
    }, 0..) |case, i| {
        errdefer std.debug.print("case: {d}\n", .{i});
        var deps: TestDeps = try .parse(testing.allocator, case[0], "");
        defer deps.deinit();
        var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
        const result = selection.addTests(case[1], case[2], case[3]);
        if (case[4]) |expected| {
            try result;
            // At once, because older callers do not call `addCompanions`.
            try testing.expect(selection.isAffected());
            try testing.expectEqualDeep(expected, try selection.names());
        } else |err| try testing.expectError(err, result);
    }
}

test "addTests selects what leads to a test if only the tests have found_by" {
    // `entry` leads to `child`, and the file does not say how it is found.
    const graph =
        \\{"version":1,"tests":["root.test.entry","a.test.child"],"found_by":[null,0],"sets":[[0],[1]],"files":[{"path":"a.zig","tests":1}]}
    ;
    var deps: TestDeps = try .parse(testing.allocator, graph, "");
    defer deps.deinit();
    try testing.expect(deps.files[0].found_by == .unknown);
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var selection: Selection = try .init(arena.allocator(), testing.allocator, &deps);
    try selection.addTests("test \"child\" {}", .changed, null);
    // Without `addCompanions`, which older callers do not call.
    try testing.expectEqualDeep(@as([]const []const u8, &.{"test."}), try selection.names());
}

test "every visit of a group counts as work" {
    const gpa = testing.allocator;
    // Test 0 is always found and leads to 1, which leads to 2, and so on.
    // Nothing leads to the others, each of which has an empty set of its own.
    const chain = 200;
    const empty = 800;
    var json: std.Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    try json.writer.writeAll("{\"version\":1,\"tests\":[\"t\"");
    for (0..chain + empty) |_| try json.writer.writeAll(",\"t\"");
    try json.writer.writeAll("],\"found_by\":[null");
    for (0..chain + empty) |set| try json.writer.print(",{d}", .{set});
    try json.writer.writeAll("],\"sets\":[[0]");
    for (1..chain) |t| try json.writer.print(",[{d}]", .{t});
    for (0..empty) |_| try json.writer.writeAll(",[]");
    try json.writer.print(",[{d}]],\"files\":[{{\"path\":\"a\",\"tests\":{d}}}]}}", .{ chain, chain + empty });
    var deps: TestDeps = try .parse(gpa, json.written(), "");
    defer deps.deinit();
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();

    // Each round finds one group of the chain, and the last round none.
    var visits: u64 = 0;
    for (0..chain + 1) |round| visits += chain - round + empty;
    var selection: Selection = try .init(arena.allocator(), gpa, &deps);
    try selection.addWholeFile("a");
    try selection.addCompanions();
    try testing.expectEqual(chain + 1, selection.chosen.count());
    try testing.expect(selection.work >= visits);

    // With only `visits` steps left, the other work does not fit.
    var limited: Selection = try .init(arena.allocator(), gpa, &deps);
    limited.work = MAX_WORK - visits;
    try limited.addWholeFile("a");
    try testing.expectError(error.WorkLimit, limited.addCompanions());
}
