//! A tokenizer for Luau that is just good enough to tell code from comments and
//! strings, and to see how a member such as `store:Write` is used.

const std = @import("std");
const members_file = @import("members.zig");
const endsWithName = members_file.endsWithName;

/// Deepest nesting of `{..}` inside interpolated strings.
pub const MAX_INTERPOLATION: usize = 32;

pub const Error = error{TooDeep};

pub const Token = struct {
    kind: enum { name, string, number, symbol, end },
    start: usize,
    text: []const u8,

    fn is(token: Token, symbol: []const u8) bool {
        return token.kind == .symbol and std.mem.eql(u8, token.text, symbol);
    }
};

pub const Tokenizer = struct {
    source: []const u8,
    at: usize = 0,
    /// Open braces in each `{..}` of the interpolated strings around `at`.
    braces: [MAX_INTERPOLATION]usize = undefined,
    depth: usize = 0,

    pub fn assertInvariants(self: *const Tokenizer) void {
        std.debug.assert(self.at <= self.source.len);
        std.debug.assert(self.depth <= self.braces.len);
    }

    pub fn next(self: *Tokenizer) Error!Token {
        defer self.assertInvariants();
        self.skipBlanks();
        const start = self.at;
        if (start == self.source.len) return self.token(.end, start);
        const byte = self.source[start];
        switch (byte) {
            'a'...'z', 'A'...'Z', '_' => {
                while (self.at < self.source.len and isNameByte(self.source[self.at])) self.at += 1;
                return self.token(.name, start);
            },
            '0'...'9' => {
                while (self.at < self.source.len and (isNameByte(self.source[self.at]) or self.source[self.at] == '.')) self.at += 1;
                return self.token(.number, start);
            },
            '"', '\'' => {
                self.at += 1;
                self.skipQuoted(byte);
                return self.token(.string, start);
            },
            '`' => {
                self.at += 1;
                try self.skipInterpolated();
                return self.token(.string, start);
            },
            '[' => if (self.longBracket(start)) |level| {
                self.skipLong(level);
                return self.token(.string, start);
            },
            '{' => if (self.depth > 0) {
                self.braces[self.depth - 1] += 1;
            },
            '}' => if (self.depth > 0) {
                const open = &self.braces[self.depth - 1];
                if (open.* == 0) {
                    // The string around this expression goes on.
                    self.depth -= 1;
                    self.at += 1;
                    try self.skipInterpolated();
                    return self.token(.string, start);
                }
                open.* -= 1;
            },
            else => {},
        }
        for ([_][]const u8{ "...", "..", "::", "==" }) |symbol| {
            if (!std.mem.startsWith(u8, self.source[start..], symbol)) continue;
            self.at += symbol.len;
            return self.token(.symbol, start);
        }
        self.at += 1;
        return self.token(.symbol, start);
    }

    fn token(self: *const Tokenizer, kind: @FieldType(Token, "kind"), start: usize) Token {
        return .{ .kind = kind, .start = start, .text = self.source[start..self.at] };
    }

    fn skipBlanks(self: *Tokenizer) void {
        while (self.at < self.source.len) {
            if (std.ascii.isWhitespace(self.source[self.at])) {
                self.at += 1;
            } else if (std.mem.startsWith(u8, self.source[self.at..], "--")) {
                self.at += 2;
                if (self.longBracket(self.at)) |level| {
                    self.skipLong(level);
                } else self.at = std.mem.findScalarPos(u8, self.source, self.at, '\n') orelse self.source.len;
            } else return;
        }
    }

    /// Stops after `quote`, or before the end of the line in a broken string.
    fn skipQuoted(self: *Tokenizer, quote: u8) void {
        while (self.at < self.source.len) {
            const byte = self.source[self.at];
            if (byte == '\n') return;
            self.skipOne();
            if (byte == quote) return;
        }
    }

    /// Stops after the closing quote or after a `{` that opens an expression.
    fn skipInterpolated(self: *Tokenizer) Error!void {
        while (self.at < self.source.len) {
            const byte = self.source[self.at];
            self.skipOne();
            if (byte == '`') return;
            if (byte != '{') continue;
            if (self.depth == self.braces.len) return error.TooDeep;
            self.braces[self.depth] = 0;
            self.depth += 1;
            return;
        }
    }

    fn skipOne(self: *Tokenizer) void {
        const width: usize = if (self.source[self.at] == '\\') 2 else 1;
        self.at = @min(self.at + width, self.source.len);
    }

    /// Number of `=` in a `[[` or `[==[` at `start`.
    fn longBracket(self: *const Tokenizer, start: usize) ?usize {
        if (start >= self.source.len or self.source[start] != '[') return null;
        var end = start + 1;
        while (end < self.source.len and self.source[end] == '=') end += 1;
        return if (end < self.source.len and self.source[end] == '[') end - start - 1 else null;
    }

    fn skipLong(self: *Tokenizer, level: usize) void {
        self.at += level + 2;
        while (std.mem.findScalarPos(u8, self.source, self.at, ']')) |close| {
            var end = close + 1;
            while (end < self.source.len and self.source[end] == '=') end += 1;
            if (end < self.source.len and self.source[end] == ']' and end - close - 1 == level) {
                self.at = end + 1;
                return;
            }
            // This bracket may itself close the string.
            self.at = end;
        }
        self.at = self.source.len;
    }
};

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// It is assigned by `a.Name = ..` and by `function a.Name(..)`. A `:` may stand
/// for each dot.
pub const Member = members_file.Member;

pub const Members = struct {
    tokens: Tokenizer,
    before: Token,
    current: Token,
    /// Start of the names that lead to `current` without a break.
    chain: ?usize = null,
    /// Inside the `a.b.c` of `function a.b.c(..)`.
    in_header: bool = false,

    pub fn init(source: []const u8) Error!Members {
        var tokens: Tokenizer = .{ .source = source };
        const first = try tokens.next();
        return .{ .tokens = tokens, .before = .{ .kind = .end, .start = 0, .text = "" }, .current = first };
    }

    pub fn next(self: *Members) Error!?Member {
        while (self.current.kind != .end) {
            const before = self.before;
            const name = self.current;
            const after = try self.tokens.next();
            self.before = name;
            self.current = after;
            if (name.kind != .name) {
                const is_link = name.is(".") or name.is(":");
                if (name.kind == .symbol and !is_link) self.in_header = false;
                if (!is_link or before.kind != .name) self.chain = null;
                continue;
            }
            const start = if (before.is(".") or before.is(":")) self.chain orelse name.start else name.start;
            self.chain = start;
            if (std.mem.eql(u8, name.text, "function")) {
                self.in_header = true;
                continue;
            }
            const is_method = before.is(":");
            if (!is_method and !before.is(".")) continue;
            // `value: Name` is a type. A method is always called.
            const is_called = after.is("(") or after.is("{") or after.kind == .string;
            if (is_method and !is_called) continue;
            return .{
                .chain = self.tokens.source[start .. name.start + name.text.len],
                .start = name.start,
                .assigned = self.in_header or after.is("="),
            };
        }
        return null;
    }
};

fn expectMembers(source: []const u8, expected: []const struct { []const u8, bool }) !void {
    errdefer std.debug.print("in: {s}\n", .{source});
    var members: Members = try .init(source);
    for (expected) |want| {
        const have = (try members.next()) orelse return error.TestExpectedMore;
        try std.testing.expect(endsWithName(have.chain, want[0]));
        try std.testing.expectEqualStrings(want[0], source[have.start..][0..want[0].len]);
        try std.testing.expectEqual(want[1], have.assigned);
    }
    try std.testing.expectEqual(null, try members.next());
}

test "members are told apart by how they are used" {
    try expectMembers("local s = app:GetModule('X') s:Write(k, 1)", &.{ .{ "GetModule", false }, .{ "Write", false } });
    try expectMembers("pcall(store.Write, store)", &.{.{ "Write", false }});
    try expectMembers("bus.OnEvent = f", &.{.{ "OnEvent", true }});
    try expectMembers("if bus.OnEvent == f then end", &.{.{ "OnEvent", false }});
    try expectMembers("function a.b.Set(x) x.Get() end", &.{ .{ "b", true }, .{ "Set", true }, .{ "Get", false } });
    try expectMembers("function a:Set() end local f = function() a.Get() end", &.{ .{ "Set", true }, .{ "Get", false } });
    try expectMembers("local a: Store, b = x :: Store, y .. Store", &.{});
    try expectMembers("type T = { Set: (self: any) -> any }", &.{});
}

test "a member carries the names before it, up to a call" {
    var members: Members = try .init("app.store:Write(1) app.open():Write(2)");
    try std.testing.expectEqualStrings("app.store", (try members.next()).?.chain);
    try std.testing.expectEqualStrings("app.store:Write", (try members.next()).?.chain);
    try std.testing.expectEqualStrings("app.open", (try members.next()).?.chain);
    try std.testing.expectEqualStrings("Write", (try members.next()).?.chain);
    try std.testing.expect(endsWithName("app.store:Write", "store.Write"));
}

test "comments and strings are not code, but interpolated expressions are" {
    try expectMembers("-- a.b\n--[[ a.b\n]] --[==[ a.b ]] a.c ]==] x.y()", &.{.{ "y", false }});
    try expectMembers("local s = 'a.b' .. \"a.b\\\"a.c\" .. [[a.b]] .. [=[ ]] a.b ]=] x.y()", &.{.{ "y", false }});
    try expectMembers("local s = [[a]==]] x.y()", &.{.{ "y", false }});
    try expectMembers("print(`a.b {c.d({e = `{f.g} a.b`})} a.b`) x.y()", &.{ .{ "d", false }, .{ "g", false }, .{ "y", false } });
}

test "broken input ends, and nesting is bounded" {
    for ([_][]const u8{ "'", "\"\\", "`{", "[==[ ]=]", "--[[", "a.", "`\\" }) |source| try expectMembers(source, &.{});
    const levels: [MAX_INTERPOLATION + 1][2]u8 = @splat("`{".*);
    const deep: []const u8 = @ptrCast(&levels);
    var members: Members = try .init(deep[0 .. deep.len - 2]);
    try std.testing.expectEqual(null, try members.next());
    var too_deep: Tokenizer = .{ .source = deep };
    for (0..MAX_INTERPOLATION) |_| _ = try too_deep.next();
    try std.testing.expectError(error.TooDeep, too_deep.next());
}
