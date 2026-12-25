//! Finds a hint for each compiler error.
//!
//! The hints come from a config file, see `Config`. The ones built in, in
//! `hints.zon`, are about names that older versions of the standard library had.
//! Nothing here does I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const compact_errors = @import("../zloop/compact_errors.zig");

/// Most lines added to the output of one command, of all kinds.
pub const MAX_HINTS: usize = 5;
/// Most hints in one config file.
pub const MAX_RULES: usize = 1024;
/// Longest added line, without its end.
pub const MAX_LINE_BYTES: usize = 600;
/// Starts every added line, so that they are easy to tell apart.
pub const PREFIX = "jig hint: ";

/// Everything that a config file holds.
pub const Config = struct {
    /// Tried in this order, and before the built-in ones. The first match wins.
    hints: []const Hint = &.{},
    /// Whether the built-in hints for the standard library count too.
    defaults: bool = true,
    /// A placement contract, relative to the config file. When empty, the
    /// closest `placement.zon` in or above the working directory is used.
    placement: []const u8 = "",
};

pub const Hint = struct {
    id: []const u8,
    /// The text after `error: ` holds one of these.
    any: []const []const u8,
    /// The whole error holds all of these: its message, the quoted source and its
    /// notes. A path such as `std/fs.zig` tells the standard library from a file
    /// of the project with the same name. Paths are written with `/`.
    near: []const []const u8 = &.{},
    /// What to write instead, in one line.
    say: []const u8,
    /// Function bodies for `prove`, which fail to compile with this error. Every
    /// phrase in `any` needs one. They can use `io`, `gpa`, `init` and `b`.
    broken: []const []const u8 = &.{},
    /// Function bodies that do as `say` says, and compile.
    fixed: []const []const u8 = &.{},
};

const built_in: Config = @import("hints.zon");
/// For Zig 0.17.1.
pub const defaults: []const Hint = built_in.hints;

/// The hints that count for `config`, in order.
pub fn effective(arena: Allocator, config: *const Config) Allocator.Error![]const Hint {
    if (!config.defaults) return config.hints;
    if (config.hints.len == 0) return defaults;
    return std.mem.concat(arena, Hint, &.{ config.hints, defaults });
}

/// Returns why the config cannot be used, or null.
pub fn validate(arena: Allocator, config: *const Config) Allocator.Error!?[]const u8 {
    if (config.hints.len > MAX_RULES) return try arena.print("it has more than {d} hints", .{MAX_RULES});
    for (config.hints, 0..) |hint, index| {
        const problem: []const u8 = problem: {
            if (hint.id.len == 0) return try arena.print("hint {d} has no `id`", .{index + 1});
            if (hint.any.len == 0) break :problem "`any` is empty, so it never matches";
            for ([_][]const []const u8{ hint.any, hint.near }) |phrases| for (phrases) |phrase| {
                if (phrase.len == 0) break :problem "an empty phrase matches every error";
            };
            if (std.mem.trim(u8, hint.say, " ").len == 0) break :problem "`say` is empty";
            if (hasControl(hint.say)) break :problem "`say` must be a single line";
            for (config.hints[0..index]) |other| {
                if (std.mem.eql(u8, other.id, hint.id)) break :problem "exists twice";
            }
            continue;
        };
        return try arena.print("{s}: {s}", .{ hint.id, problem });
    }
    return null;
}

/// One error of the compiler with its excerpt, notes and references.
pub const Diagnostic = struct {
    /// Position of the error itself.
    location: ?compact_errors.Location,
    message: []const u8,
    text: []const u8,

    pub fn init(text: []const u8) Diagnostic {
        const line_end = std.mem.findScalar(u8, text, '\n') orelse text.len;
        const line = std.mem.trimEnd(u8, text[0..line_end], "\r");
        const tag = ": error: ";
        const at = std.mem.find(u8, line, tag) orelse {
            // An error without a position can have its message on the next line.
            return .{ .location = null, .message = std.mem.trim(u8, text, "\r\n"), .text = text };
        };
        return .{ .location = compact_errors.parseLocation(line[0..at]), .message = line[at + tag.len ..], .text = text };
    }

    /// Where to look: for an error inside the standard library, the first
    /// reference from elsewhere.
    pub fn origin(diagnostic: *const Diagnostic) ?compact_errors.Location {
        const own = diagnostic.location orelse return null;
        if (!isStd(own.path)) return own;
        var it: Locations = .init(diagnostic.text);
        while (it.next()) |location| if (!isStd(location.path)) return location;
        return own;
    }
};

fn isStd(path: []const u8) bool {
    return holds(path, "/std/");
}

/// Every position of a Zig file in compiler output, including those in notes
/// and references.
pub const Locations = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn init(text: []const u8) Locations {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn next(it: *Locations) ?compact_errors.Location {
        const suffix = ".zig:";
        while (it.lines.next()) |line| {
            const at = std.mem.find(u8, line, suffix) orelse continue;
            // A reference is written as `name: path:line:column`.
            const start = if (std.mem.findLast(u8, line[0..at], ": ")) |colon| colon + 2 else 0;
            var end = at + suffix.len;
            while (end < line.len and (std.ascii.isDigit(line[end]) or line[end] == ':')) end += 1;
            const position = std.mem.trimEnd(u8, std.mem.trimStart(u8, line[start..end], " "), ":");
            return compact_errors.parseLocation(position) orelse continue;
        }
        return null;
    }
};

/// The first of `rules` that is about this error.
pub fn select(rules: []const Hint, diagnostic: *const Diagnostic) ?usize {
    for (rules, 0..) |*rule, index| {
        const is_named = for (rule.any) |phrase| {
            if (holds(diagnostic.message, phrase)) break true;
        } else false;
        if (!is_named) continue;
        for (rule.near) |phrase| {
            if (!holds(diagnostic.text, phrase)) break;
        } else return index;
    }
    return null;
}

/// Whether `phrase` occurs in `text`. Both kinds of path separators are equal.
pub fn holds(text: []const u8, phrase: []const u8) bool {
    if (phrase.len == 0) return true;
    if (phrase.len > text.len) return false;
    for (0..text.len - phrase.len + 1) |start| {
        for (phrase, text[start..][0..phrase.len]) |want, have| {
            if (slashed(want) != slashed(have)) break;
        } else return true;
    }
    return false;
}

fn slashed(byte: u8) u8 {
    return if (byte == '\\') '/' else byte;
}

/// Splits compiler output into its errors, without repeated ones.
pub fn diagnose(arena: Allocator, output: []const u8) Allocator.Error![]const Diagnostic {
    const report = try arena.create(compact_errors.Report);
    compact_errors.parse(report, output);
    const list = try arena.alloc(Diagnostic, report.blocks_len);
    for (list, report.blocks[0..report.blocks_len]) |*to, block| to.* = .init(block.text);
    return list;
}

/// The lines to add for `diagnostics`, one for each hint and at most
/// `MAX_HINTS`.
pub fn collect(arena: Allocator, rules: []const Hint, diagnostics: []const Diagnostic) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var used: [MAX_HINTS]usize = undefined;
    for (diagnostics) |*diagnostic| {
        const index = select(rules, diagnostic) orelse continue;
        if (std.mem.findScalar(usize, used[0..lines.items.len], index) != null) continue;
        used[lines.items.len] = index;
        const say = rules[index].say;
        try lines.append(arena, if (diagnostic.origin()) |at|
            try arena.print("{s}:{d}:{d}: {s}", .{ at.path, at.line, at.column, say })
        else
            say);
        if (lines.items.len == MAX_HINTS) break;
    }
    return lines.items;
}

/// Writes `line` as one added line, whatever it holds.
pub fn writeLine(writer: *Writer, line: []const u8) Writer.Error!void {
    var end = @min(line.len, MAX_LINE_BYTES);
    // Not inside a UTF-8 sequence.
    while (end < line.len and end > 0 and line[end] & 0xc0 == 0x80) end -= 1;
    try writer.writeAll(PREFIX);
    for (line[0..end]) |byte| try writer.writeByte(if (std.ascii.isControl(byte)) ' ' else byte);
    if (end < line.len) try writer.writeAll("...");
    try writer.writeByte('\n');
}

fn hasControl(text: []const u8) bool {
    for (text) |byte| if (std.ascii.isControl(byte)) return true;
    return false;
}

/// Removes the escape sequences that color the output on a terminal.
pub fn stripEscapes(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const escape = std.ascii.control_code.esc;
    if (std.mem.findScalar(u8, text, escape) == null) return text;
    var plain: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] != escape) {
            plain.appendAssumeCapacity(text[at]);
            at += 1;
            continue;
        }
        at += 1;
        if (at == text.len) break;
        const kind = text[at];
        at += 1;
        if (kind == '[') {
            while (at < text.len and !(text[at] >= 0x40 and text[at] <= 0x7e)) at += 1;
            at += 1;
        } else if (kind == '(') at += 1;
    }
    return plain.items;
}

const testing = std.testing;

const moved_io =
    \\src/main.zig:15:13: error: root source file struct 'std' has no member named 'io'
    \\    _ = std.io.getStdOut();
    \\            ^~
    \\/opt/zig/lib/std/std.zig:1:1: note: struct declared here
    \\pub const AutoHashMap = hash_map.AutoHashMap;
    \\^~~
    \\referenced by:
    \\    main: src/main.zig:7:58
    \\    callMain [inlined]: /opt/zig/lib/std/start.zig:827:30
    \\
;

const removed_fields =
    \\/opt/zig/lib/std/meta.zig:248:20: error: deprecated in favor of @typeInfo
    \\pub const fields = @compileError("deprecated in favor of @typeInfo");
    \\                   ^~~~~~~~~~~~~
    \\referenced by:
    \\    each: src/walk.zig:4:13
    \\    main: src/main.zig:2:23
    \\
;

fn expectLines(config: Config, output: []const u8, expected: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try stripEscapes(arena, output);
    const lines = try collect(arena, try effective(arena, &config), try diagnose(arena, plain));
    errdefer for (lines) |line| std.debug.print("got: {s}\n", .{line});
    try testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, have| try testing.expect(std.mem.startsWith(u8, have, want));
}

test "the built-in hints are valid" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqual(null, try validate(arena_state.allocator(), &built_in));
    for (defaults) |hint| {
        errdefer std.debug.print("in: {s}\n", .{hint.id});
        // With room for the position.
        try testing.expect(hint.say.len + 200 < MAX_LINE_BYTES);
        try testing.expect(hint.broken.len > 0 and hint.fixed.len > 0);
    }
}

test "a removed name gets the most specific hint, once, at its position" {
    try expectLines(.{}, moved_io, &.{"src/main.zig:15:13: std.io.getStdOut() is gone: "});
    try expectLines(.{}, "install\n+- compile exe x debug native 2 errors\n" ++ moved_io ++ moved_io ++ "error: 1 compilation errors\n", &.{"src/main.zig:15:13: "});
}

test "an error inside the standard library is shown where the project caused it" {
    try expectLines(.{}, removed_fields, &.{"src/walk.zig:4:13: std.meta.fields(T) is gone"});
}

test "colored output and Windows paths match too" {
    try expectLines(.{}, "\x1b[1ma\\b.zig:1:2: \x1b[31merror: \x1b[0m\x1b[1mroot source file struct 'time' has no member named 'sleep'\r\n" ++
        "\x1b[0mC:\\zig\\lib\\std\\time.zig:1:1: note: struct declared here\r\n", &.{"a\\b.zig:1:2: sleep through Io"});
}

test "a project file with the name of a std file gets no hint" {
    try expectLines(.{},
        \\src/main.zig:1:2: error: root source file struct 'time' has no member named 'sleep'
        \\src/time.zig:1:1: note: struct declared here
        \\
    , &.{});
    try expectLines(.{}, "src/main.zig:1:2: error: expected type 'u8', found 'u16'\n", &.{});
    try expectLines(.{}, "", &.{});
}

test "hints of the caller come first, and can stand alone" {
    const own: []const Hint = &.{.{ .id = "own", .any = &.{"named 'io'"}, .say = "ask the platform team" }};
    try expectLines(.{ .hints = own }, moved_io ++ removed_fields, &.{ "src/main.zig:15:13: ask the platform team", "src/walk.zig" });
    try expectLines(.{ .hints = own, .defaults = false }, moved_io ++ removed_fields, &.{"src/main.zig:15:13: ask the platform team"});
}

test "no more than MAX_HINTS lines are added" {
    var text: Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    var rules: [MAX_HINTS + 2]Hint = undefined;
    const names = "abcdefg";
    for (&rules, 0..) |*rule, index| {
        const name = names[index .. index + 1];
        rule.* = .{ .id = name, .any = &.{}, .say = name };
        try text.writer.print("x.zig:{d}:1: error: no {s}!\n", .{ index + 1, name });
    }
    inline for (0..rules.len) |index| rules[index].any = &.{"no " ++ names[index .. index + 1] ++ "!"};
    try expectLines(.{ .hints = &rules, .defaults = false }, text.written(), &.{ "x.zig:1:1: a", "x.zig:2:1: b", "x.zig:3:1: c", "x.zig:4:1: d", "x.zig:5:1: e" });
}

test "an added line is a single bounded line" {
    var buffer: [2 * MAX_LINE_BYTES]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try writeLine(&writer, "a\nb\x1b[0m");
    try testing.expectEqualStrings(PREFIX ++ "a b [0m\n", writer.buffered());
    writer = .fixed(&buffer);
    const long: [MAX_LINE_BYTES]u8 = @splat('x');
    // The last character does not fit as a whole.
    try writeLine(&writer, long[1..] ++ "\u{e9}");
    try testing.expectEqualStrings(PREFIX ++ long[1..] ++ "...\n", writer.buffered());
}

test "every position of a Zig file is found" {
    var it: Locations = .init(moved_io);
    for ([_][]const u8{ "src/main.zig", "/opt/zig/lib/std/std.zig", "src/main.zig", "/opt/zig/lib/std/start.zig" }) |path| {
        try testing.expectEqualStrings(path, it.next().?.path);
    }
    try testing.expectEqual(null, it.next());
}

test "a broken config is explained" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const good: Hint = .{ .id = "a", .any = &.{"x"}, .say = "y" };
    for ([_]struct { Hint, []const u8 }{
        .{ .{ .id = "", .any = &.{"x"}, .say = "y" }, "hint 2 has no `id`" },
        .{ .{ .id = "b", .any = &.{}, .say = "y" }, "b: `any` is empty, so it never matches" },
        .{ .{ .id = "b", .any = &.{"x"}, .near = &.{""}, .say = "y" }, "b: an empty phrase matches every error" },
        .{ .{ .id = "b", .any = &.{"x"}, .say = " " }, "b: `say` is empty" },
        .{ .{ .id = "b", .any = &.{"x"}, .say = "a\nb" }, "b: `say` must be a single line" },
        .{ good, "a: exists twice" },
    }) |case| {
        const config: Config = .{ .hints = &.{ good, case[0] } };
        try testing.expectEqualStrings(case[1], (try validate(arena_state.allocator(), &config)).?);
    }
}
