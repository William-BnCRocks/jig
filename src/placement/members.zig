//! How Zig code uses a member such as `connect` in `legacy.connect(..)`. The
//! same for Luau is in `luau.zig`.

const std = @import("std");
const Token = std.zig.Token;

pub const Member = struct {
    /// The member with the names before it, such as `app.legacy.connect`. There
    /// may be blanks in it, but no calls: after `open().` it starts anew.
    chain: []const u8,
    /// Offset of the member itself.
    start: usize,
    /// It is given a value. Anything else reads or calls it.
    assigned: bool,
};

/// Whether `chain` ends with the dotted `name`.
pub fn endsWithName(chain: []const u8, name: []const u8) bool {
    var have = std.mem.splitBackwardsAny(u8, chain, ".:");
    var want = std.mem.splitBackwardsScalar(u8, name, '.');
    while (want.next()) |part| {
        const word = have.next() orelse return false;
        if (!std.mem.eql(u8, std.mem.trim(u8, word, &std.ascii.whitespace), part)) return false;
    }
    return true;
}

pub const Members = struct {
    source: [:0]const u8,
    tokens: std.zig.Tokenizer,
    /// Tag of the token before `current`.
    before: Token.Tag = .invalid,
    current: Token,
    /// Start of the names that lead to `current` without a break.
    chain: ?usize = null,
    /// Whether something stands before the last dot, unlike in `.name`.
    has_receiver: bool = false,

    pub fn init(source: [:0]const u8) Members {
        var tokens: std.zig.Tokenizer = .init(source);
        const first = tokens.next();
        return .{ .source = source, .tokens = tokens, .current = first };
    }

    pub fn next(self: *Members) ?Member {
        while (self.current.tag != .eof) {
            const before = self.before;
            const token = self.current;
            const after = self.tokens.next();
            self.before = token.tag;
            self.current = after;
            switch (token.tag) {
                .period => {
                    self.has_receiver = endsValue(before);
                    if (before != .identifier) self.chain = null;
                },
                .identifier => {
                    if (before != .period) {
                        self.chain = token.loc.start;
                        continue;
                    }
                    const start = self.chain orelse token.loc.start;
                    self.chain = start;
                    // `.name` alone is an enum literal, and `.name(` a call.
                    if (!self.has_receiver and after.tag != .l_paren and after.tag != .equal) continue;
                    return .{
                        .chain = self.source[start..token.loc.end],
                        .start = token.loc.start,
                        .assigned = after.tag == .equal,
                    };
                },
                else => self.chain = null,
            }
        }
        return null;
    }
};

/// Whether a value can end with `tag`, so that a dot after it reads a member.
fn endsValue(tag: Token.Tag) bool {
    return switch (tag) {
        .identifier, .r_paren, .r_bracket, .r_brace, .period_asterisk, .question_mark, .string_literal => true,
        else => false,
    };
}

fn expectMembers(source: [:0]const u8, expected: []const struct { []const u8, bool }) !void {
    errdefer std.debug.print("in: {s}\n", .{source});
    var members: Members = .init(source);
    for (expected) |want| {
        const have = members.next() orelse return error.TestExpectedMore;
        try std.testing.expectEqualStrings(want[0], have.chain);
        const name = have.chain[std.mem.findScalarLast(u8, have.chain, '.').? + 1 ..];
        try std.testing.expect(std.mem.startsWith(u8, source[have.start..], name));
        try std.testing.expectEqual(want[1], have.assigned);
    }
    try std.testing.expectEqual(null, members.next());
}

test "members are told apart by how they are used" {
    try expectMembers("_ = a.b.c(1);", &.{ .{ "a.b", false }, .{ "a.b.c", false } });
    try expectMembers("a.b = a.c;", &.{ .{ "a.b", true }, .{ "a.c", false } });
    try expectMembers("if (a.b == 1) {}", &.{.{ "a.b", false }});
    try expectMembers("const f = &a.b;", &.{.{ "a.b", false }});
}

test "comments, strings, enum literals and declarations are no members" {
    try expectMembers("// a.b\nconst s = \"a.b\";\nconst t =\n    \\\\a.b\n;", &.{});
    try expectMembers("const e: E = .b; fn c(d: u8) void {}", &.{});
    try expectMembers("const E = enum { b }; fn f() void { c(1); }", &.{});
}

fn expectChain(source: [:0]const u8, name: []const u8, is_found: bool) !void {
    errdefer std.debug.print("{s} in: {s}\n", .{ name, source });
    var members: Members = .init(source);
    const found = while (members.next()) |member| {
        if (endsWithName(member.chain, name)) break true;
    } else false;
    try std.testing.expectEqual(is_found, found);
}

test "a dotted name needs all of its parts, across lines and after calls" {
    try expectChain("_ = app.legacy.connect(1);", "connect", true);
    try expectChain("_ = app.legacy.connect(1);", "legacy.connect", true);
    try expectChain("_ = app.legacy\n    .connect(1);", "legacy.connect", true);
    try expectChain("_ = app().legacy.connect(1);", "legacy.connect", true);
    try expectChain("_ = legacy().connect(1);", "legacy.connect", false);
    try expectChain("_ = legacy().connect(1);", "connect", true);
    try expectChain("_ = a.?.connect(1);", "connect", true);
    try expectChain("const c: C = .connect(1);", "connect", true);
    try expectChain("_ = modern.connect(1);", "legacy.connect", false);
    try expectChain("_ = my_legacy.connect(1);", "legacy.connect", false);
    try expectChain("_ = legacy.connectAll(1);", "legacy.connect", false);
}
