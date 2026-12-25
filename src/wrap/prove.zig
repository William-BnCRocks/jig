//! Proves a list of hints with the real compiler: every phrase is what it says
//! about code that no longer compiles, the hint for that code is this one and no
//! other, and the code that a hint recommends does compile.
//!
//! This writes the sources and judges what the compiler said. Running it is up
//! to the caller.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const hints = @import("hints.zig");

const parameters = "init: std.process.Init, io: std.Io, gpa: std.mem.Allocator, b: *std.Build";

/// Writes a program that holds each of `bodies` as a function. All of them are
/// compiled, and none would run.
pub fn writeSource(writer: *Writer, bodies: []const []const u8) Writer.Error!void {
    try writer.writeAll("const std = @import(\"std\");\n\npub fn main(init: std.process.Init) !void {\n" ++
        "    var b: *std.Build = undefined;\n    _ = &b;\n");
    for (0..bodies.len) |index| try writer.print("    try body{d}(init, init.io, init.gpa, b);\n", .{index});
    try writer.writeAll("}\n");
    for (bodies, 0..) |body, index| {
        try writer.print("\nfn body{d}({s}) anyerror!void {{\n    _ = .{{ init, io, gpa, b }};\n    {s}\n}}\n", .{ index, parameters, body });
    }
}

/// The bodies that must compile, of all hints.
pub fn fixedBodies(arena: Allocator, rules: []const hints.Hint) Allocator.Error![]const []const u8 {
    std.debug.assert(rules.len <= hints.MAX_RULES + hints.defaults.len);
    var bodies: std.ArrayList([]const u8) = .empty;
    for (rules) |*rule| try bodies.appendSlice(arena, rule.fixed);
    return bodies.items;
}

/// Compares what the compiler said about the `broken` bodies of a hint with what
/// the hint claims. Writes a line for each difference.
pub fn judge(arena: Allocator, rules: []const hints.Hint, index: usize, output: []const u8, writer: *Writer) (Allocator.Error || Writer.Error)!bool {
    const rule = &rules[index];
    var is_proved = true;
    if (rule.broken.len == 0 or rule.fixed.len == 0) {
        try writer.print("{s}: needs a `broken` and a `fixed` example\n", .{rule.id});
        return false;
    }
    const diagnostics = try hints.diagnose(arena, output);
    for (diagnostics) |*diagnostic| {
        const selected = hints.select(rules, diagnostic);
        if (selected == index) continue;
        is_proved = false;
        try writer.print("{s}: {s} for this error: {s}\n", .{
            rule.id, if (selected) |other| rules[other].id else "no hint", diagnostic.message,
        });
    }
    for (rule.any) |phrase| {
        for (diagnostics) |*diagnostic| {
            if (hints.holds(diagnostic.message, phrase)) break;
        } else {
            is_proved = false;
            try writer.print("{s}: the compiler never says: {s}\n", .{ rule.id, phrase });
        }
    }
    if (diagnostics.len < rule.broken.len) {
        is_proved = false;
        try writer.print("{s}: {d} errors for {d} `broken` examples\n", .{ rule.id, diagnostics.len, rule.broken.len });
    }
    return is_proved;
}

const testing = std.testing;

const test_rules: []const hints.Hint = &.{
    .{ .id = "a", .any = &.{ "no a", "no b" }, .say = "x", .broken = &.{ "a();", "b();" }, .fixed = &.{"c();"} },
    .{ .id = "c", .any = &.{"no c"}, .say = "x" },
};

fn expectJudged(index: usize, output: []const u8, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var log: Writer.Allocating = .init(arena_state.allocator());
    const is_proved = try judge(arena_state.allocator(), test_rules, index, output, &log.writer);
    try testing.expectEqualStrings(expected, log.written());
    try testing.expectEqual(expected.len == 0, is_proved);
}

test "a hint is proved when each phrase and each example is seen" {
    try expectJudged(0, "x.zig:1:1: error: no a\nx.zig:2:1: error: no b\n", "");
    try expectJudged(0, "x.zig:1:1: error: no a\n", "a: the compiler never says: no b\na: 1 errors for 2 `broken` examples\n");
    try expectJudged(0, "x.zig:1:1: error: no a\nx.zig:2:1: error: no b\nx.zig:3:1: error: no c\n", "a: c for this error: no c\n");
    try expectJudged(0, "x.zig:1:1: error: no a\nx.zig:2:1: error: no b\nx.zig:3:1: error: no d\n", "a: no hint for this error: no d\n");
    try expectJudged(1, "", "c: needs a `broken` and a `fixed` example\n");
}

test "the written program parses" {
    var source: Writer.Allocating = .init(testing.allocator);
    defer source.deinit();
    try writeSource(&source.writer, &.{ "try io.sleep(.zero, .awake);", "_ = gpa;" });
    const text = try testing.allocator.dupeSentinel(u8, source.written(), 0);
    defer testing.allocator.free(text);
    var tree = try std.zig.Ast.parse(testing.allocator, text, .{ .mode = .zig });
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(0, tree.errors.len);
}
