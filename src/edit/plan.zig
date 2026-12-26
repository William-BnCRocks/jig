//! Works out in memory what a list of edits makes of a set of files.
//!
//! Every operation looks at the files as they are, never at the result of
//! another one, so their order does not matter. Two that touch the same text are
//! an error. A changed Zig file is parsed and formatted, and one syntax error in
//! any of them spoils the whole plan.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const static_check = @import("../static_check.zig");

/// Largest file that is edited.
pub const MAX_FILE_BYTES = static_check.MAX_SOURCE_BYTES;
/// Most operations in one plan.
pub const MAX_OPS: usize = 256;
/// Most problems reported. More of them would not help to correct a plan.
pub const MAX_PROBLEMS: usize = 20;
/// Most lines named when a text is found too often.
const MAX_LINES: usize = 5;
/// Most syntax errors reported for one file.
const MAX_SYNTAX_ERRORS: usize = 3;

pub const Kind = enum {
    /// Replace `old` with `new` in one file, where it has to occur `count` times,
    /// or once.
    exact,
    /// Rename every identifier `old`. Strings and comments stay as they are.
    rename_ident,
    /// Remove all comments, doc comments included.
    strip_comments,
    /// Replace every `old` with `new`, also in strings and comments.
    replace_all,
};

pub const Op = struct {
    kind: Kind,
    /// A file. All kinds but `exact` also take a directory or a glob.
    path: []const u8,
    old: []const u8 = "",
    new: []const u8 = "",
    /// How many places must match, over all files of this operation.
    count: ?u32 = null,
};

pub const Problem = struct {
    kind: ProblemKind,
    /// Index of the operation, when it is the fault of one.
    op: ?u32 = null,
    path: []const u8 = "",
    /// Zero when there is no position. For `syntax`, a line of the new text.
    line: u32 = 0,
    column: u32 = 0,
    message: []const u8,
};

pub const ProblemKind = enum {
    /// The operation makes no sense by itself.
    operation,
    /// The path leaves the repo, or names no editable file.
    path,
    /// The text or the name occurs nowhere.
    not_found,
    /// It occurs, but not as often as it has to.
    count,
    overlap,
    /// The result is not valid Zig.
    syntax,
    /// A file could not be written, or changed in the meantime.
    write,
    /// A file could not be put back after another one failed.
    rollback,
};

pub const File = struct { path: []const u8, text: [:0]const u8 };

/// An operation and the files it applies to, as indexes.
pub const Target = struct { op: Op, files: []const u32 };

pub const Change = struct {
    path: []const u8,
    before: [:0]const u8,
    after: [:0]const u8,
};

pub const Plan = struct {
    /// Sorted like the files. Empty when there are problems.
    changes: []const Change = &.{},
    problems: []const Problem = &.{},
    /// How many places each operation matched.
    matches: []const u32,
};

const Span = struct {
    start: usize,
    end: usize,
    new: []const u8,
    op: u32,

    fn lessThan(_: void, a: Span, b: Span) bool {
        return a.start < b.start;
    }
};

const Problems = struct {
    arena: Allocator,
    list: std.ArrayList(Problem) = .empty,

    pub fn assertInvariants(self: *const Problems) void {
        std.debug.assert(self.list.items.len <= MAX_PROBLEMS);
    }

    fn add(self: *Problems, problem: Problem) Allocator.Error!void {
        defer self.assertInvariants();
        if (self.list.items.len < MAX_PROBLEMS) try self.list.append(self.arena, problem);
    }
};

/// What is wrong with an operation on its own, or null.
pub fn check(op: *const Op) ?[]const u8 {
    switch (op.kind) {
        .exact, .replace_all => {
            if (op.old.len == 0) return "`old` must not be empty";
            if (std.mem.eql(u8, op.old, op.new)) return "`old` and `new` are the same";
        },
        .rename_ident => {
            if (!isName(op.old) or !isName(op.new)) return "`old` and `new` must be plain identifiers, and no keywords or primitive types";
            if (std.mem.eql(u8, op.old, op.new)) return "`old` and `new` are the same";
        },
        .strip_comments => if (op.old.len > 0 or op.new.len > 0) return "strip_comments takes neither `old` nor `new`",
    }
    if (op.count) |count| if (count == 0) return "`count` must be at least 1";
    return null;
}

fn isName(name: []const u8) bool {
    return std.zig.isValidId(name) and !std.zig.isPrimitive(name) and !std.zig.isUnderscore(name);
}

/// The syntax that a file must have, or null for text of any kind.
pub fn modeOf(path: []const u8) ?Ast.Mode {
    if (std.mem.endsWith(u8, path, ".zig")) return .zig;
    if (std.mem.endsWith(u8, path, ".zon")) return .zon;
    return null;
}

/// The result lives in `arena` and refers to `files`. `gpa` is for the parser.
pub fn make(gpa: Allocator, arena: Allocator, files: []const File, targets: []const Target) Allocator.Error!Plan {
    std.debug.assert(targets.len <= MAX_OPS);
    var problems: Problems = .{ .arena = arena };
    const spans = try arena.alloc(std.ArrayList(Span), files.len);
    @memset(spans, .empty);
    const matches = try arena.alloc(u32, targets.len);
    @memset(matches, 0);

    for (targets, matches, 0..) |*target, *count, index| {
        const op = &target.op;
        const number: u32 = @intCast(index);
        if (check(op)) |message| {
            try problems.add(.{ .kind = .operation, .op = number, .path = op.path, .message = message });
            continue;
        }
        var lines: std.ArrayList(u32) = .empty;
        for (target.files) |file| {
            const list = &spans[file];
            const first = list.items.len;
            const text = files[file].text;
            switch (op.kind) {
                .exact, .replace_all => try findText(arena, text, op, number, list),
                .rename_ident => try findIdentifier(arena, text, op, number, list),
                .strip_comments => try findComments(arena, text, number, list),
            }
            count.* += @intCast(list.items.len - first);
            for (list.items[first..]) |span| if (lines.items.len < MAX_LINES) try lines.append(arena, positionOf(text, span.start).line);
        }
        const wanted: ?u32 = op.count orelse if (op.kind == .exact) 1 else null;
        if (count.* == 0 and (op.kind != .strip_comments or op.count != null)) {
            try problems.add(.{ .kind = .not_found, .op = number, .path = op.path, .message = try missing(arena, files, target) });
        } else if (wanted != null and wanted.? != count.*) {
            try problems.add(.{ .kind = .count, .op = number, .path = op.path, .line = lines.items[0], .message = try arena.print("found {d} times and not {d}; lines {any}{s}", .{
                count.*, wanted.?, lines.items, if (count.* > lines.items.len) " and more" else "",
            }) });
        }
    }

    var changes: std.ArrayList(Change) = .empty;
    for (files, spans) |*file, *list| {
        if (list.items.len == 0) continue;
        if (try combine(arena, file, list.items, &problems)) |text| {
            const after = try format(gpa, arena, file.path, text, &problems) orelse continue;
            if (std.mem.eql(u8, after, file.text)) continue;
            try changes.append(arena, .{ .path = file.path, .before = file.text, .after = after });
        }
    }
    if (problems.list.items.len > 0) return .{ .problems = problems.list.items, .matches = matches };
    return .{ .changes = changes.items, .matches = matches };
}

fn missing(arena: Allocator, files: []const File, target: *const Target) Allocator.Error![]const u8 {
    if (target.files.len == 0) return "no file matches this path";
    const what = switch (target.op.kind) {
        .rename_ident => return arena.print("no identifier `{s}`; strings and comments do not count", .{target.op.old}),
        .strip_comments => return "there are no comments",
        .exact, .replace_all => "`old` does not occur; it must match byte for byte",
    };
    // The one difference that nobody can see.
    if (std.mem.findScalar(u8, target.op.old, '\n') == null) return what;
    return for (target.files) |file| {
        if (std.mem.find(u8, files[file].text, "\r\n") != null) break "`old` does not occur; lines of this file end with \\r\\n";
    } else what;
}

fn findText(arena: Allocator, text: []const u8, op: *const Op, number: u32, spans: *std.ArrayList(Span)) Allocator.Error!void {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, op.old)) |at| {
        from = at + op.old.len;
        try spans.append(arena, .{ .start = at, .end = from, .new = op.new, .op = number });
    }
}

fn findIdentifier(arena: Allocator, text: [:0]const u8, op: *const Op, number: u32, spans: *std.ArrayList(Span)) Allocator.Error!void {
    var tokens: std.zig.Tokenizer = .init(text);
    while (true) {
        const token = tokens.next();
        if (token.tag == .eof) return;
        if (token.tag != .identifier) continue;
        const own = text[token.loc.start..token.loc.end];
        const is_same = if (std.mem.cutPrefix(u8, own, "@")) |quoted| blk: {
            const name = std.zig.string_literal.parseAlloc(arena, quoted) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.InvalidLiteral => continue,
            };
            break :blk std.mem.eql(u8, name, op.old);
        } else std.mem.eql(u8, own, op.old);
        if (is_same) try spans.append(arena, .{ .start = token.loc.start, .end = token.loc.end, .new = op.new, .op = number });
    }
}

fn findComments(arena: Allocator, text: [:0]const u8, number: u32, spans: *std.ArrayList(Span)) Allocator.Error!void {
    var tokens: std.zig.Tokenizer = .init(text);
    var end: usize = 0;
    while (true) {
        const token = tokens.next();
        // Between two tokens there is only space and plain comments.
        while (std.mem.findPos(u8, text[0..token.loc.start], end, "//")) |at| end = try cut(arena, text, at, number, spans);
        switch (token.tag) {
            .eof => return,
            .doc_comment, .container_doc_comment => end = try cut(arena, text, token.loc.start, number, spans),
            else => end = token.loc.end,
        }
    }
}

/// Removes the comment at `start`, and its line when nothing else is on it.
/// Returns where the comment ends.
fn cut(arena: Allocator, text: []const u8, start: usize, number: u32, spans: *std.ArrayList(Span)) Allocator.Error!usize {
    const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    const line = if (std.mem.findScalarLast(u8, text[0..start], '\n')) |at| at + 1 else 0;
    const code = line + std.mem.trimEnd(u8, text[line..start], " \t").len;
    const last = if (code == line) @min(end + 1, text.len) else end;
    try spans.append(arena, .{ .start = code, .end = last, .new = "", .op = number });
    return end;
}

/// Returns null after a conflict.
fn combine(arena: Allocator, file: *const File, spans: []Span, problems: *Problems) Allocator.Error!?[:0]const u8 {
    std.mem.sort(Span, spans, {}, Span.lessThan);
    for (spans[1..], spans[0 .. spans.len - 1]) |span, previous| {
        if (span.start >= previous.end) continue;
        const position = positionOf(file.text, span.start);
        try problems.add(.{
            .kind = .overlap,
            .op = span.op,
            .path = file.path,
            .line = position.line,
            .column = position.column,
            .message = try arena.print("changes text that operation {d} changes too; join them", .{previous.op}),
        });
        return null;
    }
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (spans) |span| {
        try out.appendSlice(arena, file.text[at..span.start]);
        try out.appendSlice(arena, span.new);
        at = span.end;
    }
    try out.appendSlice(arena, file.text[at..]);
    return try out.toOwnedSliceSentinel(arena, 0);
}

/// Parses and formats the new text of a Zig file. Returns null when it is not
/// valid.
fn format(gpa: Allocator, arena: Allocator, path: []const u8, text: [:0]const u8, problems: *Problems) Allocator.Error!?[:0]const u8 {
    if (text.len > MAX_FILE_BYTES) {
        try problems.add(.{ .kind = .path, .path = path, .message = "the file would be larger than MAX_FILE_BYTES" });
        return null;
    }
    const mode = modeOf(path) orelse return text;
    var tree = switch (try static_check.parseBounded(gpa, text, mode)) {
        .tree => |tree| tree,
        .refused => |failure| {
            const position = positionOf(text, failure.offset);
            try problems.add(.{ .kind = .syntax, .path = path, .line = position.line, .column = position.column, .message = failure.message });
            return null;
        },
    };
    defer tree.deinit(gpa);
    for (tree.errors[0..@min(tree.errors.len, MAX_SYNTAX_ERRORS)]) |syntax| {
        if (syntax.is_note) continue;
        const position = positionOf(text, tree.tokenStart(syntax.token) + tree.errorOffset(syntax));
        var message: std.Io.Writer.Allocating = .init(arena);
        tree.renderError(syntax, &message.writer) catch return error.OutOfMemory;
        try problems.add(.{ .kind = .syntax, .path = path, .line = position.line, .column = position.column, .message = message.written() });
    }
    if (tree.errors.len > 0) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    tree.render(gpa, &out.writer, .{}) catch return error.OutOfMemory;
    return try out.toOwnedSliceSentinel(0);
}

const Position = struct { line: u32, column: u32 };

fn positionOf(text: []const u8, offset: usize) Position {
    const before = text[0..@min(offset, text.len)];
    const line = if (std.mem.findScalarLast(u8, before, '\n')) |at| at + 1 else 0;
    return .{ .line = @intCast(std.mem.countScalar(u8, before, '\n') + 1), .column = @intCast(before.len - line + 1) };
}

const testing = std.testing;

/// Applies operations to files that are all in reach of each of them.
const Case = struct {
    files: []const File,
    ops: []const Op,

    fn make(self: *const Case, arena: Allocator) !Plan {
        const targets = try arena.alloc(Target, self.ops.len);
        for (targets, self.ops) |*target, op| {
            var files: std.ArrayList(u32) = .empty;
            for (self.files, 0..) |file, index| if (@import("paths.zig").matches(op.path, file.path)) try files.append(arena, @intCast(index));
            target.* = .{ .op = op, .files = files.items };
        }
        return plan_make(testing.allocator, arena, self.files, targets);
    }

    /// Checks the new text of the only file.
    fn expect(text: [:0]const u8, op: Op, expected: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const plan = try (Case{ .files = &.{.{ .path = "a.zig", .text = text }}, .ops = &.{op} }).make(arena.allocator());
        try testing.expectEqualDeep(@as([]const Problem, &.{}), plan.problems);
        try testing.expectEqual(1, plan.changes.len);
        try testing.expectEqualStrings(expected, plan.changes[0].after);
    }

    fn expectProblem(self: *const Case, kind: ProblemKind, op: ?u32, line: u32, message: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const plan = try self.make(arena.allocator());
        try testing.expectEqual(0, plan.changes.len);
        try testing.expect(plan.problems.len > 0);
        const first = plan.problems[0];
        try testing.expectEqualStrings(message, first.message);
        try testing.expectEqual(kind, first.kind);
        try testing.expectEqual(op, first.op);
        try testing.expectEqual(line, first.line);
    }
};

const plan_make = make;

test "a rename changes identifiers and nothing else" {
    try Case.expect(
        \\//! total of the module
        \\const std = @import("std");
        \\/// The total.
        \\pub fn total(list: []const u8) usize { // total
        \\    const text =
        \\        \\total and "total"
        \\    ;
        \\    const subtotal = @"total"(list, 'x', "total") + self.total;
        \\    return subtotal + total_max;
        \\}
        \\
    , .{ .kind = .rename_ident, .path = "a.zig", .old = "total", .new = "sum", .count = 3 },
        \\//! total of the module
        \\const std = @import("std");
        \\/// The total.
        \\pub fn sum(list: []const u8) usize { // total
        \\    const text =
        \\        \\total and "total"
        \\    ;
        \\    const subtotal = sum(list, 'x', "total") + self.sum;
        \\    return subtotal + total_max;
        \\}
        \\
    );
}

test "comments are removed, and what looks like one in a string is not" {
    try Case.expect(
        \\//! Module.
        \\
        \\const std = @import("std"); // trailing
        \\// alone
        \\/// Doc.
        \\const url = "http://x"; //// four
        \\const text =
        \\    // between
        \\    \\// kept
        \\    // between
        \\    \\/// kept
        \\;
        \\fn f() void {
        \\    // nothing here
        \\}
        \\// last
    , .{ .kind = .strip_comments, .path = "a.zig" },
        \\const std = @import("std");
        \\const url = "http://x";
        \\const text =
        \\    \\// kept
        \\    \\/// kept
        \\;
        \\fn f() void {}
        \\
    );
}

test "an exact edit needs its count, and the result is formatted" {
    const text = "const a = 1;\nconst b = 1;\n";
    const file: File = .{ .path = "a.zig", .text = text };
    try Case.expect(text, .{ .kind = .exact, .path = "a.zig", .old = "b = 1", .new = "b=if(a==1)   2 else 3" }, "const a = 1;\nconst b = if (a == 1) 2 else 3;\n");
    try Case.expect(text, .{ .kind = .exact, .path = "a.zig", .old = "= 1", .new = "= 2", .count = 2 }, "const a = 2;\nconst b = 2;\n");
    try Case.expect(text, .{ .kind = .replace_all, .path = "a.zig", .old = "= 1", .new = "= 2" }, "const a = 2;\nconst b = 2;\n");
    try (Case{ .files = &.{file}, .ops = &.{.{ .kind = .exact, .path = "a.zig", .old = "= 1", .new = "= 2" }} })
        .expectProblem(.count, 0, 1, "found 2 times and not 1; lines { 1, 2 }");
    try (Case{ .files = &.{file}, .ops = &.{.{ .kind = .replace_all, .path = "a.zig", .old = "= 1", .new = "= 2", .count = 3 }} })
        .expectProblem(.count, 0, 1, "found 2 times and not 3; lines { 1, 2 }");
    try (Case{ .files = &.{file}, .ops = &.{.{ .kind = .exact, .path = "a.zig", .old = "c", .new = "d" }} })
        .expectProblem(.count, 0, 1, "found 2 times and not 1; lines { 1, 2 }");
    try (Case{ .files = &.{file}, .ops = &.{.{ .kind = .exact, .path = "a.zig", .old = "z", .new = "d" }} })
        .expectProblem(.not_found, 0, 0, "`old` does not occur; it must match byte for byte");
    try (Case{ .files = &.{.{ .path = "a.txt", .text = "a\r\nb\r\n" }}, .ops = &.{.{ .kind = .exact, .path = "a.txt", .old = "a\nb", .new = "d" }} })
        .expectProblem(.not_found, 0, 0, "`old` does not occur; lines of this file end with \\r\\n");
}

test "a name in a string only is not found" {
    try (Case{
        .files = &.{.{ .path = "a.zig", .text = "// gone\nconst a = \"gone\";\n" }},
        .ops = &.{.{ .kind = .rename_ident, .path = "*.zig", .old = "gone", .new = "x" }},
    }).expectProblem(.not_found, 0, 0, "no identifier `gone`; strings and comments do not count");
}

test "one file that does not parse spoils the whole plan" {
    const deep: [1000]u8 = @splat('(');
    try (Case{
        .files = &.{ .{ .path = "a.zig", .text = "const x = 1;\n" }, .{ .path = "b.zig", .text = "const x = 1;\n" } },
        .ops = &.{
            .{ .kind = .exact, .path = "a.zig", .old = "1", .new = "2" },
            .{ .kind = .exact, .path = "b.zig", .old = "1;", .new = "(2;" },
        },
    }).expectProblem(.syntax, null, 1, "expected ')', found ';'");
    try (Case{
        .files = &.{.{ .path = "a.zon", .text = ".{ .a = 1 }\n" }},
        .ops = &.{.{ .kind = .exact, .path = "a.zon", .old = "}", .new = "" }},
    }).expectProblem(.syntax, null, 1, "expected ',' after initializer");
    try (Case{
        .files = &.{.{ .path = "a.zig", .text = "const x = 1;\n" }},
        .ops = &.{.{ .kind = .exact, .path = "a.zig", .old = "1", .new = &deep }},
    }).expectProblem(.syntax, null, 1, "nesting is deeper than MAX_NESTING; flatten it");
}

test "operations that touch the same text are refused, and neighbors are not" {
    const file: File = .{ .path = "a.zig", .text = "const abc = 1; // abc\n" };
    try (Case{ .files = &.{file}, .ops = &.{
        .{ .kind = .exact, .path = "a.zig", .old = "abc = 1", .new = "abc = 2" },
        .{ .kind = .rename_ident, .path = "a.zig", .old = "abc", .new = "x" },
    } }).expectProblem(.overlap, 1, 1, "changes text that operation 0 changes too; join them");

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const plan = try (Case{ .files = &.{file}, .ops = &.{
        .{ .kind = .strip_comments, .path = "a.zig" },
        .{ .kind = .exact, .path = "a.zig", .old = "1;", .new = "2;" },
        .{ .kind = .rename_ident, .path = "a.zig", .old = "abc", .new = "x" },
    } }).make(arena.allocator());
    try testing.expectEqualStrings("const x = 2;\n", plan.changes[0].after);
    try testing.expectEqualDeep(@as([]const u32, &.{ 1, 1, 1 }), plan.matches);
}

test "operations that make no sense are refused" {
    for ([_]Op{
        .{ .kind = .exact, .path = "a", .new = "x" },
        .{ .kind = .replace_all, .path = "a", .old = "x", .new = "x" },
        .{ .kind = .rename_ident, .path = "a", .old = "x", .new = "a b" },
        .{ .kind = .rename_ident, .path = "a", .old = "x", .new = "while" },
        .{ .kind = .rename_ident, .path = "a", .old = "x", .new = "u8" },
        .{ .kind = .rename_ident, .path = "a", .old = "_", .new = "x" },
        .{ .kind = .rename_ident, .path = "a", .old = "x", .new = "x" },
        .{ .kind = .strip_comments, .path = "a", .old = "x" },
        .{ .kind = .exact, .path = "a", .old = "x", .count = 0 },
    }) |op| try testing.expect(check(&op) != null);
    try testing.expectEqual(null, check(&.{ .kind = .exact, .path = "a", .old = "x" }));
}
