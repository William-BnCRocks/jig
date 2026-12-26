//! The declarations of a Zig file, from its syntax tree.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const static_check = @import("../static_check.zig");

/// Each declaration takes at least one token.
const MAX_SYMBOLS = static_check.MAX_TOKENS;

pub const Kind = enum { @"fn", @"struct", @"enum", @"union", @"opaque", @"const", @"var", @"test" };

pub const Symbol = struct {
    path: []const u8,
    /// With the containers around it, as in `Outer.inner`.
    name: []const u8,
    kind: Kind,
    /// First and last line, without the doc comment.
    line: u32,
    end_line: u32,
    @"pub": bool,
};

/// Returns the declarations of the file and of the containers in it, in the order
/// of the source, or null when it does not parse. What is declared inside
/// functions is left out.
pub fn collect(gpa: Allocator, arena: Allocator, path: []const u8, text: [:0]const u8) Allocator.Error!?[]const Symbol {
    var tree = switch (try static_check.parseBounded(gpa, text, .zig)) {
        .tree => |tree| tree,
        .refused => return null,
    };
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) return null;
    var starts: std.ArrayList(usize) = .empty;
    try starts.append(arena, 0);
    for (text, 0..) |byte, at| if (byte == '\n') try starts.append(arena, at + 1);
    var walk: Walk = .{ .arena = arena, .tree = &tree, .path = path, .line_starts = starts.items };
    try walk.members(tree.rootDecls(), "");
    return walk.symbols.items;
}

const Walk = struct {
    arena: Allocator,
    tree: *const Ast,
    path: []const u8,
    line_starts: []const usize,
    symbols: std.ArrayList(Symbol) = .empty,

    pub fn assertInvariants(self: *const Walk) void {
        std.debug.assert(self.line_starts.len > 0);
        std.debug.assert(self.symbols.items.len <= MAX_SYMBOLS);
    }

    /// The depth is bounded by `static_check.MAX_NESTING`.
    fn members(self: *Walk, nodes: []const Ast.Node.Index, outer: []const u8) Allocator.Error!void {
        defer self.assertInvariants();
        const tree = self.tree;
        for (nodes) |node| {
            if (tree.fullVarDecl(node)) |declaration| {
                const name = try self.qualified(outer, declaration.ast.mut_token + 1);
                var buffer: [2]Ast.Node.Index = undefined;
                const container = if (declaration.ast.init_node.unwrap()) |init| tree.fullContainerDecl(&buffer, init) else null;
                const kind: Kind = if (container) |own| switch (tree.tokenTag(own.ast.main_token)) {
                    .keyword_struct => .@"struct",
                    .keyword_enum => .@"enum",
                    .keyword_union => .@"union",
                    else => .@"opaque",
                } else if (tree.tokenTag(declaration.ast.mut_token) == .keyword_var) .@"var" else .@"const";
                try self.add(node, name, kind, declaration.visib_token != null);
                if (container) |own| try self.members(own.ast.members, name);
                continue;
            }
            var buffer: [1]Ast.Node.Index = undefined;
            if (tree.fullFnProto(&buffer, node)) |proto| {
                const name = try self.qualified(outer, proto.name_token orelse continue);
                try self.add(node, name, .@"fn", proto.visib_token != null);
            } else if (tree.nodeTag(node) == .test_decl) {
                const token = tree.nodeData(node).opt_token_and_node[0].unwrap();
                try self.add(node, if (token) |own| try self.qualified(outer, own) else outer, .@"test", false);
            }
        }
    }

    fn qualified(self: *Walk, outer: []const u8, token: Ast.TokenIndex) Allocator.Error![]const u8 {
        const name = std.mem.trim(u8, self.tree.tokenSlice(token), "\"");
        return if (outer.len == 0) self.arena.dupe(u8, name) else self.arena.print("{s}.{s}", .{ outer, name });
    }

    fn add(self: *Walk, node: Ast.Node.Index, name: []const u8, kind: Kind, is_public: bool) Allocator.Error!void {
        try self.symbols.append(self.arena, .{
            .path = self.path,
            .name = name,
            .kind = kind,
            .line = self.lineOf(self.tree.firstToken(node)),
            .end_line = self.lineOf(self.tree.lastToken(node)),
            .@"pub" = is_public,
        });
    }

    fn lineOf(self: *const Walk, token: Ast.TokenIndex) u32 {
        const at: usize = self.tree.tokenStart(token);
        var low: usize = 0;
        var high = self.line_starts.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (self.line_starts[middle] <= at) low = middle else high = middle;
        }
        return @intCast(low + 1);
    }
};

const testing = std.testing;

test "declarations are found with their containers and lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const symbols = (try collect(testing.allocator, arena.allocator(), "a.zig",
        \\const std = @import("std");
        \\/// Doc.
        \\pub const Shape = union(enum) {
        \\    circle: f32,
        \\
        \\    pub fn area(self: Shape) f32 {
        \\        const local = struct {
        \\            fn hidden() void {}
        \\        };
        \\        _ = local;
        \\        return self.circle;
        \\    }
        \\    const Kind = enum { a, b };
        \\};
        \\var count: u32 = 0;
        \\pub extern fn sin(f64) f64;
        \\const S = packed struct(u8) { a: u8 };
        \\const O = opaque {};
        \\test "area works" {}
        \\test Shape {}
        \\test {}
        \\
    )).?;
    const Expected = struct { []const u8, Kind, u32, u32, bool };
    const expected = [_]Expected{
        .{ "std", .@"const", 1, 1, false },
        .{ "Shape", .@"union", 3, 14, true },
        .{ "Shape.area", .@"fn", 6, 12, true },
        .{ "Shape.Kind", .@"enum", 13, 13, false },
        .{ "count", .@"var", 15, 15, false },
        .{ "sin", .@"fn", 16, 16, true },
        .{ "S", .@"struct", 17, 17, false },
        .{ "O", .@"opaque", 18, 18, false },
        .{ "area works", .@"test", 19, 19, false },
        .{ "Shape", .@"test", 20, 20, false },
        .{ "", .@"test", 21, 21, false },
    };
    try testing.expectEqual(expected.len, symbols.len);
    for (expected, symbols) |want, got| {
        try testing.expectEqualStrings(want[0], got.name);
        try testing.expectEqualDeep(Symbol{ .path = "a.zig", .name = got.name, .kind = want[1], .line = want[2], .end_line = want[3], .@"pub" = want[4] }, got);
    }
}

test "a file that does not parse has no declarations" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(null, try collect(testing.allocator, arena.allocator(), "a.zig", "const = 1;"));
}
