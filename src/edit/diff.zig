//! Unified diffs with a bound on their size. What is cut off is still counted.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Unchanged lines around a change.
const CONTEXT: usize = 3;
/// Edit distance that is searched at a time. Past it, the best partial answer is
/// taken and the search starts again behind it, which bounds time and memory. The
/// diff stays correct, and can be longer than the shortest one.
const MAX_DISTANCE: usize = 512;

pub const Stat = struct { added: u32 = 0, removed: u32 = 0 };

/// Collects the diffs of several files.
pub const Output = struct {
    arena: Allocator,
    /// Longest text kept, in bytes. It ends at a line.
    max_bytes: usize,
    text: std.ArrayList(u8) = .empty,
    truncated: bool = false,

    pub fn assertInvariants(self: *const Output) void {
        std.debug.assert(self.text.items.len <= self.max_bytes);
    }

    fn line(self: *Output, parts: []const []const u8) Allocator.Error!void {
        defer self.assertInvariants();
        var size: usize = 0;
        for (parts) |part| size += part.len;
        // Once something is missing, what follows would only mislead.
        self.truncated = self.truncated or size > self.max_bytes - self.text.items.len;
        if (self.truncated) return;
        for (parts) |part| try self.text.appendSlice(self.arena, part);
    }

    /// Adds the difference between two versions of the file at `path`.
    pub fn add(self: *Output, path: []const u8, before: []const u8, after: []const u8) Allocator.Error!Stat {
        var scratch: std.heap.ArenaAllocator = .init(self.arena);
        defer scratch.deinit();
        const gpa = scratch.allocator();
        var ids: std.StringHashMapUnmanaged(u32) = .empty;
        const old = try split(gpa, before, &ids);
        const new = try split(gpa, after, &ids);
        const changes = try compare(gpa, old.ids, new.ids);
        var stat: Stat = .{};
        if (changes.len == 0) return stat;
        try self.line(&.{ "--- a/", path, "\n+++ b/", path, "\n" });
        var first: usize = 0;
        while (first < changes.len) {
            var last = first;
            while (last + 1 < changes.len and changes[last + 1].old - changes[last].oldEnd() <= 2 * CONTEXT) last += 1;
            try self.hunk(&old, &new, changes[first .. last + 1]);
            first = last + 1;
        }
        for (changes) |change| {
            stat.removed += @intCast(change.removed);
            stat.added += @intCast(change.added);
        }
        return stat;
    }

    fn hunk(self: *Output, old: *const Lines, new: *const Lines, changes: []const Change) Allocator.Error!void {
        const lead = @min(CONTEXT, changes[0].old);
        const last = changes[changes.len - 1];
        const tail = @min(CONTEXT, old.lines.len - last.oldEnd());
        const old_start = changes[0].old - lead;
        const new_start = changes[0].new - lead;
        const old_len = last.oldEnd() + tail - old_start;
        const new_len = last.newEnd() + tail - new_start;
        var buffer: [128]u8 = undefined;
        // An empty side names the line before it.
        const head = std.fmt.bufPrint(&buffer, "@@ -{d},{d} +{d},{d} @@\n", .{
            old_start + @intFromBool(old_len > 0), old_len, new_start + @intFromBool(new_len > 0), new_len,
        }) catch unreachable; // Four numbers fit.
        try self.line(&.{head});
        var at = old_start;
        for (changes) |change| {
            for (old.lines[at..change.old]) |text| try self.marked(" ", text);
            for (old.lines[change.old..change.oldEnd()]) |text| try self.marked("-", text);
            for (new.lines[change.new..change.newEnd()]) |text| try self.marked("+", text);
            at = change.oldEnd();
        }
        for (old.lines[at..][0..tail]) |text| try self.marked(" ", text);
    }

    fn marked(self: *Output, mark: []const u8, text: []const u8) Allocator.Error!void {
        const is_whole = std.mem.endsWith(u8, text, "\n");
        return self.line(&.{ mark, text, if (is_whole) "" else "\n\\ No newline at end of file\n" });
    }
};

/// Lines with their ends, and a number for each that is equal for equal lines.
const Lines = struct { lines: []const []const u8, ids: []const u32 };

fn split(gpa: Allocator, text: []const u8, ids: *std.StringHashMapUnmanaged(u32)) Allocator.Error!Lines {
    var lines: std.ArrayList([]const u8) = .empty;
    var numbers: std.ArrayList(u32) = .empty;
    var rest = text;
    while (rest.len > 0) {
        const end = if (std.mem.findScalar(u8, rest, '\n')) |at| at + 1 else rest.len;
        const entry = try ids.getOrPutValue(gpa, rest[0..end], ids.count());
        try lines.append(gpa, rest[0..end]);
        try numbers.append(gpa, entry.value_ptr.*);
        rest = rest[end..];
    }
    return .{ .lines = lines.items, .ids = numbers.items };
}

/// `removed` lines at `old` are replaced with `added` lines at `new`.
const Change = struct {
    old: usize,
    new: usize,
    removed: usize,
    added: usize,

    fn oldEnd(self: Change) usize {
        return self.old + self.removed;
    }

    fn newEnd(self: Change) usize {
        return self.new + self.added;
    }
};

/// Lines that are equal on both sides.
const Run = struct { old: usize, new: usize, len: usize };

fn compare(gpa: Allocator, old: []const u32, new: []const u32) Allocator.Error![]const Change {
    var runs: std.ArrayList(Run) = .empty;
    var search: Search = .{ .gpa = gpa, .runs = &runs };
    var x: usize = 0;
    var y: usize = 0;
    while (x < old.len and y < new.len) {
        const step = try search.advance(old, new, x, y);
        x += step.x;
        y += step.y;
    }
    try runs.append(gpa, .{ .old = old.len, .new = new.len, .len = 0 });

    var changes: std.ArrayList(Change) = .empty;
    x = 0;
    y = 0;
    for (runs.items) |run| {
        if (run.old > x or run.new > y) try changes.append(gpa, .{ .old = x, .new = y, .removed = run.old - x, .added = run.new - y });
        x = run.old + run.len;
        y = run.new + run.len;
    }
    return changes.items;
}

/// The greedy algorithm of Myers, in steps of at most `MAX_DISTANCE`.
const Search = struct {
    gpa: Allocator,
    runs: *std.ArrayList(Run),
    /// The furthest position in `old` on each diagonal, offset by `CENTER`.
    furthest: [2 * CENTER + 1]usize = undefined,
    /// Copies of `furthest` before each distance.
    trace: std.ArrayList(usize) = .empty,

    const CENTER = MAX_DISTANCE + 1;
    const Step = struct { x: usize, y: usize };

    pub fn assertInvariants(self: *const Search) void {
        std.debug.assert(self.trace.items.len <= traceStart(MAX_DISTANCE + 1));
    }

    /// Index of the copy for distance `d`, which has `2 * d + 3` entries.
    fn traceStart(d: usize) usize {
        return d * (d + 2);
    }

    /// Finds the way from `from_x`, `from_y` to the end, or as far as the bound
    /// allows, and appends the equal lines on it.
    fn advance(self: *Search, old_all: []const u32, new_all: []const u32, from_x: usize, from_y: usize) Allocator.Error!Step {
        defer self.assertInvariants();
        const old = old_all[from_x..];
        const new = new_all[from_y..];
        self.trace.clearRetainingCapacity();
        self.furthest[CENTER] = 0;
        self.furthest[CENTER + 1] = 0;
        self.furthest[CENTER - 1] = 0;
        for (0..MAX_DISTANCE + 1) |d| {
            try self.trace.appendSlice(self.gpa, self.furthest[CENTER - d - 1 .. CENTER + d + 2]);
            var best: ?struct { index: usize, sum: usize } = null;
            // Diagonal `index - CENTER` holds the positions with that `x - y`.
            var index = CENTER - d;
            while (index <= CENTER + d) : (index += 2) {
                var x = start(&self.furthest, index, d);
                if (x + CENTER < index) continue;
                var y = x + CENTER - index;
                while (x < old.len and y < new.len and old[x] == new[y]) {
                    x += 1;
                    y += 1;
                }
                self.furthest[index] = x;
                if (x > old.len or y > new.len) continue;
                if (best == null or x + y > best.?.sum) best = .{ .index = index, .sum = x + y };
                if (x == old.len and y == new.len) return self.collect(d, index, x, from_x, from_y);
            }
            if (d < MAX_DISTANCE) continue;
            // Without a position inside, the rest counts as replaced.
            const end = best orelse return .{ .x = old.len, .y = new.len };
            return self.collect(d, end.index, self.furthest[end.index], from_x, from_y);
        } else unreachable;
    }

    /// Where the way with `d` changes enters a diagonal.
    fn start(furthest: []const usize, index: usize, d: usize) usize {
        const lowest = CENTER - d;
        const highest = CENTER + d;
        if (d == 0) return 0;
        return if (isDown(furthest, index, lowest, highest)) furthest[index + 1] else furthest[index - 1] + 1;
    }

    fn isDown(furthest: []const usize, index: usize, lowest: usize, highest: usize) bool {
        return index == lowest or (index != highest and furthest[index - 1] < furthest[index + 1]);
    }

    fn collect(self: *Search, distance: usize, end_index: usize, end_x: usize, from_x: usize, from_y: usize) Allocator.Error!Step {
        const first = self.runs.items.len;
        var index = end_index;
        var x = end_x;
        var d = distance;
        while (true) : (d -= 1) {
            // The copy starts at diagonal `-d - 1`.
            const copy = self.trace.items[traceStart(d)..][0 .. 2 * d + 3];
            const local = index - (CENTER - d - 1);
            const is_down = d > 0 and isDown(copy, local, 1, 2 * d + 1);
            const entered = if (d == 0) 0 else if (is_down) copy[local + 1] else copy[local - 1] + 1;
            if (x > entered) try self.runs.append(self.gpa, .{
                .old = from_x + entered,
                .new = from_y + (entered + CENTER - index),
                .len = x - entered,
            });
            if (d == 0) break;
            if (is_down) {
                x = entered;
                index += 1;
            } else {
                x = entered - 1;
                index -= 1;
            }
        }
        std.mem.reverse(Run, self.runs.items[first..]);
        return .{ .x = end_x, .y = end_x + CENTER - end_index };
    }
};

const testing = std.testing;

fn expectDiff(before: []const u8, after: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Output = .{ .arena = arena.allocator(), .max_bytes = 4096 };
    _ = try out.add("f", before, after);
    try testing.expectEqualStrings(expected, out.text.items);
}

test "hunks have three lines of context, and close ones are joined" {
    try expectDiff("a\n", "a\n", "");
    try expectDiff("1\n2\n3\n4\n5\n6\n7\n8\n9\n", "1\n2\n3\n4\nx\n6\n7\n8\n9\n",
        \\--- a/f
        \\+++ b/f
        \\@@ -2,7 +2,7 @@
        \\ 2
        \\ 3
        \\ 4
        \\-5
        \\+x
        \\ 6
        \\ 7
        \\ 8
        \\
    );
    try expectDiff("", "a\n", "--- a/f\n+++ b/f\n@@ -0,0 +1,1 @@\n+a\n");
    try expectDiff("a\nb", "a\nb\n", "--- a/f\n+++ b/f\n@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+b\n");
}

/// Applies a diff strictly, so that every number and every line in it counts.
fn apply(arena: Allocator, before: []const u8, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var old_lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, before, '\n');
    while (it.next()) |own| try old_lines.append(arena, own);
    _ = old_lines.pop();
    var lines = std.mem.splitScalar(u8, text, '\n');
    try testing.expectEqualStrings("--- a/f", lines.next().?);
    try testing.expectEqualStrings("+++ b/f", lines.next().?);
    var at: usize = 0;
    var made: usize = 0;
    var line = lines.next();
    while (line) |head| {
        if (head.len == 0) break;
        var numbers = std.mem.tokenizeAny(u8, head, "@ ,-+");
        var values: [4]usize = undefined;
        for (&values) |*value| value.* = try std.fmt.parseInt(usize, numbers.next().?, 10);
        const start = values[0] - @intFromBool(values[1] > 0);
        try testing.expect(start >= at);
        for (old_lines.items[at..start]) |own| {
            try out.appendSlice(arena, own);
            try out.append(arena, '\n');
            made += 1;
        }
        at = start;
        try testing.expectEqual(values[2] - @intFromBool(values[3] > 0), made);
        const old_end = at + values[1];
        const new_end = made + values[3];
        line = lines.next();
        while (line) |own| : (line = lines.next()) {
            if (own.len == 0 or own[0] == '@') break;
            if (own[0] != '+') {
                try testing.expectEqualStrings(old_lines.items[at], own[1..]);
                at += 1;
            }
            if (own[0] == '-') continue;
            try out.appendSlice(arena, own[1..]);
            try out.append(arena, '\n');
            made += 1;
        }
        try testing.expectEqual(old_end, at);
        try testing.expectEqual(new_end, made);
    }
    for (old_lines.items[at..]) |own| {
        try out.appendSlice(arena, own);
        try out.append(arena, '\n');
    }
    return out.items;
}

test "a diff of random texts gives the new one when it is applied" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for (0..300) |round| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var texts: [2]std.ArrayList(u8) = @splat(.empty);
        // A few rounds are far past `MAX_DISTANCE`.
        const size: usize = if (round % 60 == 0) 3000 else 40;
        for (0..random.uintLessThan(usize, size) + 1) |_| {
            const line = [_]u8{ 'a' + random.uintLessThan(u8, 6), '\n' };
            for (&texts) |*text| if (random.uintLessThan(u8, 4) != 0) try text.appendSlice(arena, &line);
        }
        if (std.mem.eql(u8, texts[0].items, texts[1].items)) continue;
        var out: Output = .{ .arena = arena, .max_bytes = 1 << 20 };
        const stat = try out.add("f", texts[0].items, texts[1].items);
        try testing.expect(!out.truncated);
        try testing.expectEqualStrings(texts[1].items, try apply(arena, texts[0].items, out.text.items));
        const old_len: i64 = @intCast(texts[0].items.len / 2);
        const new_len: i64 = @intCast(texts[1].items.len / 2);
        try testing.expectEqual(new_len - old_len, @as(i64, stat.added) - stat.removed);
    }
}

test "what does not fit is cut at a line and still counted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: Output = .{ .arena = arena.allocator(), .max_bytes = 40 };
    const stat = try out.add("f", "", "one\ntwo\nthree\nfour\n");
    try testing.expectEqual(Stat{ .added = 4 }, stat);
    try testing.expect(out.truncated);
    try testing.expectEqualStrings("--- a/f\n+++ b/f\n@@ -0,0 +1,4 @@\n+one\n", out.text.items);
    try testing.expectEqual(Stat{ .removed = 1 }, try out.add("g", "x\n", ""));
}
