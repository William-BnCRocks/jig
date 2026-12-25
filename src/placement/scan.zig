//! Finds what the contract bans, and compares it with what a repo may still have.
//!
//! One file is scanned at a time and nothing here does I/O. Zig code goes
//! through the parser and alias tracking of `static_check`, so
//! `@import("std").http` followed by `h.Client` is seen. The scanner catches
//! habits, not evasion: a name built at run time, or one that another file
//! hands on, is out of its sight.

const std = @import("std");
const Allocator = std.mem.Allocator;
const contract = @import("contract.zig");
const luau = @import("luau.zig");
const members = @import("members.zig");
const static_check = @import("../static_check.zig");

pub const MAX_SOURCE_BYTES = static_check.MAX_SOURCE_BYTES;
/// Most findings kept for one repo.
pub const MAX_FINDINGS: usize = 256 * 1024;
/// Most entries in one allowance file.
pub const MAX_ALLOWANCES: usize = 4096;

/// Where a repo keeps its contract, unless it is told another file.
pub const config_file = "placement.zon";
/// Where a repo lists the violations it still has. It is apart from the
/// contract, which many repos can share.
pub const allowance_file = "placement.allow.zon";
pub const unreadable = contract.unreadable;

pub const Finding = struct {
    rule: []const u8,
    /// Index into the bans of the rule. Zero for `unreadable`.
    ban: usize,
    path: []const u8,
    line: u32,
    column: u32,
    /// What an allowance counts. The lines of the string for embedded code, so
    /// that it cannot grow unseen, and 1 for everything else.
    units: u32,
    subject: []const u8,
};

pub const Error = Allocator.Error || error{TooManyFindings};

pub const Scanner = struct {
    /// Freed after each file.
    gpa: Allocator,
    /// Holds the findings. Their paths belong to the caller.
    arena: Allocator,
    /// They must have passed `contract.validate`.
    rules: []const contract.Rule,
    /// Name of the scanned repo, which rules owned by it do not bind.
    repo: ?[]const u8 = null,
    findings: std.ArrayList(Finding) = .empty,
    files: usize = 0,

    pub fn assertInvariants(self: *const Scanner) void {
        std.debug.assert(self.findings.items.len <= MAX_FINDINGS);
    }

    /// `path` is relative to the root of the repo. `text` is only read when
    /// `needsText(path)`.
    pub fn file(self: *Scanner, path: []const u8, text: [:0]const u8) Error!void {
        defer self.assertInvariants();
        self.files += 1;
        for (self.rules) |*rule| {
            if (!self.binds(rule, path)) continue;
            for (rule.bans, 0..) |ban, index| switch (ban) {
                .extension => |extension| if (std.ascii.endsWithIgnoreCase(path, extension)) {
                    try self.add(rule, index, path, .{ .line = 1, .column = 1 }, 1, extension);
                },
                else => {},
            };
        }
        switch (kindOf(path)) {
            .zig => {
                try self.zigPaths(path, text);
                try self.embedded(path, text);
                if (self.bansMembers(.zig)) {
                    var it: members.Members = .init(text);
                    while (it.next()) |member| try self.addMember(.zig, path, text, member);
                }
            },
            .luau => if (self.bansMembers(.luau)) {
                var it = luau.Members.init(text) catch |err| return self.skipped(path, 1, 1, @errorName(err));
                while (it.next() catch |err| return self.skipped(path, 1, 1, @errorName(err))) |member| {
                    try self.addMember(.luau, path, text, member);
                }
            },
            .manifest => if (vendoredPackage(self.rules, path, text)) |vendored| {
                const rule = &self.rules[vendored.rule];
                if (self.binds(rule, path)) {
                    try self.add(rule, vendored.ban, path, .{ .line = 1, .column = 1 }, 1, rule.bans[vendored.ban].vendored_package);
                }
            },
            .other => {},
        }
    }

    /// Records a file that could not be checked.
    pub fn skipped(self: *Scanner, path: []const u8, line: u32, column: u32, why: []const u8) Error!void {
        defer self.assertInvariants();
        if (self.findings.items.len == MAX_FINDINGS) return error.TooManyFindings;
        try self.findings.append(self.arena, .{
            .rule = unreadable,
            .ban = 0,
            .path = path,
            .line = line,
            .column = column,
            .units = 1,
            .subject = why,
        });
    }

    fn binds(self: *const Scanner, rule: *const contract.Rule, path: []const u8) bool {
        if (rule.owner) |owner| {
            if (self.repo) |repo| if (contract.isSameName(repo, owner)) return false;
        }
        var parts = std.mem.splitScalar(u8, std.fs.path.dirnamePosix(path) orelse "", '/');
        while (parts.next()) |part| {
            for (rule.exempt_dirs) |dir| if (std.mem.eql(u8, part, dir)) return false;
        }
        return true;
    }

    fn add(
        self: *Scanner,
        rule: *const contract.Rule,
        ban: usize,
        path: []const u8,
        position: Position,
        units: u32,
        subject: []const u8,
    ) Error!void {
        if (self.findings.items.len == MAX_FINDINGS) return error.TooManyFindings;
        try self.findings.append(self.arena, .{
            .rule = rule.id,
            .ban = ban,
            .path = path,
            .line = position.line,
            .column = position.column,
            .units = units,
            .subject = subject,
        });
    }

    fn zigPaths(self: *Scanner, path: []const u8, text: [:0]const u8) Error!void {
        const Source = struct { rule: usize, ban: usize };
        var paths: [contract.MAX_ZIG_PATHS][]const u8 = undefined;
        var sources: [contract.MAX_ZIG_PATHS]Source = undefined;
        var count: usize = 0;
        for (self.rules, 0..) |*rule, rule_index| {
            if (!self.binds(rule, path)) continue;
            for (rule.bans, 0..) |ban, ban_index| switch (ban) {
                // Parsing is the slow part, and most files name none of these.
                .zig_path => |banned| if (mentions(text, banned)) {
                    if (count == paths.len) return error.TooManyFindings;
                    paths[count] = banned;
                    sources[count] = .{ .rule = rule_index, .ban = ban_index };
                    count += 1;
                },
                else => {},
            };
        }
        if (count == 0) return;
        var matches: std.ArrayList(static_check.StdPathMatch) = .empty;
        defer matches.deinit(self.gpa);
        if (try static_check.findStdPaths(self.gpa, text, paths[0..count], &matches)) |unusable| {
            return self.skipped(path, unusable.line, unusable.column, unusable.message);
        }
        for (matches.items) |match| {
            const source = sources[match.index];
            const position: Position = .{ .line = match.line, .column = match.column };
            try self.add(&self.rules[source.rule], source.ban, path, position, 1, paths[match.index]);
        }
    }

    fn embedded(self: *Scanner, path: []const u8, text: [:0]const u8) Error!void {
        for (self.rules) |*rule| {
            if (!self.binds(rule, path)) continue;
            for (rule.bans, 0..) |ban, index| switch (ban) {
                .embedded => |foreign| {
                    var literals: Literals = .{ .source = text, .tokens = .init(text) };
                    while (literals.next()) |literal| {
                        const at = findMark(foreign.marks, text[literal.start..literal.end]) orelse continue;
                        try self.add(rule, index, path, positionOf(text, literal.start + at), literal.lines, foreign.language);
                    }
                },
                else => {},
            };
        }
    }

    fn bansMembers(self: *const Scanner, language: contract.Language) bool {
        for (self.rules) |rule| for (rule.bans) |ban| switch (ban) {
            .call, .assign => |banned| if (banned.language == language) return true,
            else => {},
        };
        return false;
    }

    fn addMember(self: *Scanner, language: contract.Language, path: []const u8, text: []const u8, found: members.Member) Error!void {
        for (self.rules) |*rule| for (rule.bans, 0..) |ban, index| {
            const banned, const assigned = switch (ban) {
                .call => |banned| .{ banned, false },
                .assign => |banned| .{ banned, true },
                else => continue,
            };
            if (banned.language != language or assigned != found.assigned or !members.endsWithName(found.chain, banned.name)) continue;
            if (self.binds(rule, path)) try self.add(rule, index, path, positionOf(text, found.start), 1, banned.name);
        };
    }
};

const Position = struct { line: u32, column: u32 };

fn positionOf(text: []const u8, offset: usize) Position {
    const line_start = if (std.mem.findScalarLast(u8, text[0..offset], '\n')) |at| at + 1 else 0;
    return .{
        .line = @intCast(std.mem.countScalar(u8, text[0..offset], '\n') + 1),
        .column = @intCast(offset - line_start + 1),
    };
}

const Kind = enum { zig, luau, manifest, other };

fn kindOf(path: []const u8) Kind {
    if (std.mem.eql(u8, std.fs.path.basenamePosix(path), manifest_name)) return .manifest;
    if (std.mem.endsWith(u8, path, ".zig")) return .zig;
    if (std.mem.endsWith(u8, path, ".luau") or std.mem.endsWith(u8, path, ".lua")) return .luau;
    return .other;
}

pub const manifest_name = "build.zig.zon";

/// Whether the content of `path` matters, and not only its name.
pub fn needsText(path: []const u8) bool {
    return kindOf(path) != .other;
}

const Vendored = struct { rule: usize, ban: usize };

/// Whether `path` is the manifest of a package that must not be copied into a
/// repo. The manifest at the root is the repo itself.
pub fn vendoredPackage(rules: []const contract.Rule, path: []const u8, text: [:0]const u8) ?Vendored {
    if (kindOf(path) != .manifest or std.fs.path.dirnamePosix(path) == null) return null;
    const name = static_check.packageName(text) orelse return null;
    for (rules, 0..) |rule, rule_index| for (rule.bans, 0..) |ban, ban_index| switch (ban) {
        .vendored_package => |banned| if (contract.isSameName(banned, name)) return .{ .rule = rule_index, .ban = ban_index },
        else => {},
    };
    return null;
}

/// Whether every part of `std.a.b` occurs in `text`, which each way to name it
/// needs.
fn mentions(text: []const u8, path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '.');
    _ = parts.first();
    while (parts.next()) |part| if (std.mem.find(u8, text, part) == null) return false;
    return true;
}

/// The string literals of a Zig file. All lines of a multiline string are one.
const Literals = struct {
    source: [:0]const u8,
    tokens: std.zig.Tokenizer,
    pending: ?std.zig.Token = null,

    const Literal = struct { start: usize, end: usize, lines: u32 };

    fn next(self: *Literals) ?Literal {
        while (true) {
            const token = self.take();
            switch (token.tag) {
                .eof => return null,
                .string_literal => return .{ .start = token.loc.start, .end = token.loc.end, .lines = 1 },
                .multiline_string_literal_line => {
                    var literal: Literal = .{ .start = token.loc.start, .end = token.loc.end, .lines = 1 };
                    while (true) {
                        const line = self.take();
                        if (line.tag != .multiline_string_literal_line) {
                            self.pending = line;
                            return literal;
                        }
                        literal.end = line.loc.end;
                        literal.lines += 1;
                    }
                },
                else => {},
            }
        }
    }

    fn take(self: *Literals) std.zig.Token {
        defer self.pending = null;
        return self.pending orelse self.tokens.next();
    }
};

fn findMark(marks: []const []const u8, text: []const u8) ?usize {
    for (marks) |mark| if (std.mem.find(u8, text, mark)) |at| return at;
    return null;
}

/// Violations of one rule that one file may still have.
pub const Allowance = struct {
    rule: []const u8,
    path: []const u8,
    /// Exactly what the scanner finds today. It may shrink and never grow.
    count: u32,
    /// Why they are still there, or what has to happen first.
    reason: []const u8,
};

pub const AllowanceList = struct { allow: []const Allowance = &.{} };

pub const ProblemKind = enum {
    /// More findings than allowed.
    violation,
    /// Fewer findings than allowed, so the count must come down.
    stale,
    unknown_rule,
    missing_reason,
    duplicate,
};

pub const Problem = struct {
    kind: ProblemKind,
    rule: []const u8,
    path: []const u8,
    found: usize = 0,
    allowed: usize = 0,
    /// All findings of this rule in this file.
    findings: []const Finding = &.{},
};

/// Compares the findings with the allowances. Sorts `findings`. An entry that is
/// itself wrong allows nothing.
pub fn judge(
    arena: Allocator,
    rules: []const contract.Rule,
    findings: []Finding,
    allowances: []const Allowance,
) (Allocator.Error || error{TooManyAllowances})![]const Problem {
    if (allowances.len > MAX_ALLOWANCES) return error.TooManyAllowances;
    std.mem.sort(Finding, findings, {}, lessThan);
    var problems: std.ArrayList(Problem) = .empty;
    const used = try arena.alloc(enum { invalid, unused, used }, allowances.len);
    for (allowances, used, 0..) |entry, *state, index| {
        state.* = .invalid;
        const kind: ProblemKind = if (!isRule(rules, entry.rule))
            .unknown_rule
        else if (std.mem.trim(u8, entry.reason, " \t\r\n").len == 0)
            .missing_reason
        else if (findAllowance(allowances[0..index], entry.rule, entry.path) != null)
            .duplicate
        else {
            state.* = .unused;
            continue;
        };
        try problems.append(arena, .{ .kind = kind, .rule = entry.rule, .path = entry.path, .allowed = entry.count });
    }

    var first: usize = 0;
    while (first < findings.len) {
        const rule = findings[first].rule;
        const path = findings[first].path;
        var end = first;
        var found: usize = 0;
        while (end < findings.len and std.mem.eql(u8, findings[end].rule, rule) and
            std.mem.eql(u8, findings[end].path, path)) : (end += 1) found += findings[end].units;
        defer first = end;
        var allowed: usize = 0;
        if (findAllowance(allowances, rule, path)) |index| if (used[index] == .unused) {
            allowed = allowances[index].count;
            used[index] = .used;
        };
        if (found == allowed) continue;
        try problems.append(arena, .{
            .kind = if (found > allowed) .violation else .stale,
            .rule = rule,
            .path = path,
            .found = found,
            .allowed = allowed,
            .findings = findings[first..end],
        });
    }
    for (allowances, used) |entry, state| if (state == .unused) {
        try problems.append(arena, .{ .kind = .stale, .rule = entry.rule, .path = entry.path, .allowed = entry.count });
    };
    return problems.items;
}

fn lessThan(_: void, a: Finding, b: Finding) bool {
    return switch (std.mem.order(u8, a.path, b.path)) {
        .lt => true,
        .gt => false,
        .eq => switch (std.mem.order(u8, a.rule, b.rule)) {
            .lt => true,
            .gt => false,
            .eq => if (a.line != b.line) a.line < b.line else a.column < b.column,
        },
    };
}

fn isRule(rules: []const contract.Rule, id: []const u8) bool {
    if (std.mem.eql(u8, id, unreadable)) return true;
    for (rules) |rule| if (std.mem.eql(u8, rule.id, id)) return true;
    return false;
}

fn findAllowance(allowances: []const Allowance, rule: []const u8, path: []const u8) ?usize {
    for (allowances, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.rule, rule) and std.mem.eql(u8, entry.path, path)) return index;
    }
    return null;
}

const testing = std.testing;
const fixture = contract.fixture;

const Expected = struct { rule: []const u8, line: u32, units: u32 = 1, subject: []const u8 };

fn expectFindingsIn(repo: ?[]const u8, path: []const u8, text: [:0]const u8, expected: []const Expected) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var scanner: Scanner = .{ .gpa = testing.allocator, .arena = arena.allocator(), .rules = fixture.rules, .repo = repo };
    try scanner.file(path, text);
    errdefer for (scanner.findings.items) |f| std.debug.print("got {s}:{d} {s} {s} x{d}\n", .{ f.path, f.line, f.rule, f.subject, f.units });
    try testing.expectEqual(expected.len, scanner.findings.items.len);
    for (expected, scanner.findings.items) |want, have| {
        try testing.expectEqualStrings(want.rule, have.rule);
        try testing.expectEqual(want.line, have.line);
        try testing.expectEqual(want.units, have.units);
        try testing.expectEqualStrings(want.subject, have.subject);
    }
}

fn expectFindings(path: []const u8, text: [:0]const u8, expected: []const Expected) !void {
    try expectFindingsIn(null, path, text, expected);
}

test "std.http is found through import aliases, in commands and in tests" {
    try expectFindings("cmd/main.zig",
        \\const http = @import("std").http;
        \\const Request = http.Server.Request;
        \\test {
        \\    var client: http.Client = undefined;
        \\    _ = &client;
        \\}
        \\fn f(r: *Request, s: http.Status) void {}
    , &.{
        .{ .rule = "http.server", .line = 2, .subject = "std.http.Server" },
        .{ .rule = "http.client", .line = 4, .subject = "std.http.Client" },
        .{ .rule = "http.server", .line = 7, .subject = "std.http.Server" },
    });
}

test "plain std.http types are allowed" {
    try expectFindings("src/a.zig",
        \\const std = @import("std");
        \\// The Client and the Server live elsewhere.
        \\pub fn f(s: std.http.Status, m: std.http.Method, h: []const std.http.Header) void {}
    , &.{});
}

test "the owner of a rule is not bound by it, but by all others" {
    const text = "const c = @import(\"std\").http.Client;";
    const js = "const s = \"globalThis.x\";";
    try expectFindingsIn("acme_net", "src/a.zig", text, &.{});
    try expectFindingsIn("acme-ui", "src/a.zig", text, &.{.{ .rule = "http.client", .line = 1, .subject = "std.http.Client" }});
    try expectFindingsIn("acme_net", "src/a.zig", js, &.{.{ .rule = "lang.script", .line = 1, .subject = "JavaScript" }});
}

test "every mark is found in both kinds of string, and a string counts by its lines" {
    var buffer: [128]u8 = undefined;
    for (fixture.rules[2].bans[0].embedded.marks) |mark| {
        const one = try std.fmt.bufPrintSentinel(&buffer, "const a = \"x {s}y\";", .{mark}, 0);
        try expectFindings("a.zig", one, &.{.{ .rule = "lang.script", .line = 1, .subject = "JavaScript" }});
        const many = try std.fmt.bufPrintSentinel(&buffer, "const a =\n    \\\\one\n    \\\\x {s}y\n    \\\\three\n;", .{mark}, 0);
        try expectFindings("a.zig", many, &.{.{ .rule = "lang.script", .line = 3, .units = 3, .subject = "JavaScript" }});
    }
    try expectFindings("a.zig", "const a =\n    \\\\one\n;\nconst b =\n    \\\\globalThis.x\n;", &.{
        .{ .rule = "lang.script", .line = 5, .subject = "JavaScript" },
    });
}

test "a copied package is found below the root only" {
    const text = ".{ .name = .acme_ui }";
    try expectFindings("build.zig.zon", text, &.{});
    try expectFindings("vendor/ui/build.zig.zon", text, &.{.{ .rule = "deps.copied", .line = 1, .subject = "acme_ui" }});
    try expectFindings("examples/a/build.zig.zon", ".{ .name = .a, .dependencies = .{ .acme_ui = .{ .path = \"../..\" } } }", &.{});
}

test "banned members are found in both languages, but not in exempt directories" {
    const lua = "local s = S:Open()\n-- s:WriteRaw(1)\ns:WriteRaw(k, f)\nbus.OnWrite = g\nbus.OnWrite(g)";
    const found = [_]Expected{
        .{ .rule = "store.raw", .line = 3, .subject = "WriteRaw" },
        .{ .rule = "store.raw", .line = 4, .subject = "OnWrite" },
    };
    try expectFindings("game/Data.luau", lua, &found);
    try expectFindings("game/AcmeStore/Data.luau", lua, &.{});
    try expectFindings("game/AcmeStores/Data.luau", lua, &found);
    try expectFindingsIn("acme-vault", "game/Data.luau", lua, &.{});
    const zig = "const a = legacy.writeRaw(1);\nconst b = modern.writeRaw(1);\nconst c: C = .{ .on_write = f };\nconst d = \"legacy.writeRaw(1)\";";
    try expectFindings("src/data.zig", zig, &.{
        .{ .rule = "store.raw", .line = 1, .subject = "legacy.writeRaw" },
        .{ .rule = "store.raw", .line = 3, .subject = "on_write" },
    });
}

test "a language without a banned member is not even read" {
    var deep: [(luau.MAX_INTERPOLATION + 1) * 2:0]u8 = undefined;
    for (0..luau.MAX_INTERPOLATION + 1) |level| deep[level * 2 ..][0..2].* = "`{".*;
    deep[deep.len] = 0;
    try expectFindings("game/Deep.luau", &deep, &.{.{ .rule = unreadable, .line = 1, .subject = "TooDeep" }});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var scanner: Scanner = .{ .gpa = testing.allocator, .arena = arena.allocator(), .rules = fixture.rules[0..1] };
    try scanner.file("game/Deep.luau", &deep);
    try testing.expectEqual(0, scanner.findings.items.len);
}

test "a file that cannot be checked is a finding when it could hide one" {
    try expectFindings("a.zig", "const = 1; // http Client", &.{.{ .rule = unreadable, .line = 1, .subject = "file does not parse" }});
    try expectFindings("a.zig", "const = 1;", &.{});
}

fn testFinding(path: []const u8, line: u32, units: u32) Finding {
    return .{ .rule = "http.client", .ban = 0, .path = path, .line = line, .column = 1, .units = units, .subject = "x" };
}

test "allowances are a ratchet: more fails, fewer must be written down" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { count: ?u32, kind: ?ProblemKind };
    for ([_]Case{
        .{ .count = null, .kind = .violation },
        .{ .count = 2, .kind = .violation },
        .{ .count = 3, .kind = null },
        .{ .count = 4, .kind = .stale },
    }) |case| {
        var findings = [_]Finding{ testFinding("a.zig", 9, 1), testFinding("a.zig", 2, 2) };
        const entry: Allowance = .{ .rule = "http.client", .path = "a.zig", .count = case.count orelse 0, .reason = "moves with the next release" };
        const list: []const Allowance = if (case.count == null) &.{} else &.{entry};
        const problems = try judge(arena, fixture.rules, &findings, list);
        const kind = case.kind orelse {
            try testing.expectEqual(0, problems.len);
            continue;
        };
        try testing.expectEqual(1, problems.len);
        try testing.expectEqual(kind, problems[0].kind);
        try testing.expectEqual(3, problems[0].found);
        try testing.expectEqual(case.count orelse 0, problems[0].allowed);
        try testing.expectEqual(2, problems[0].findings[0].line);
    }
}

test "an allowance is for one file, and a wrong entry allows nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Case = struct { list: []const Allowance, kinds: []const ProblemKind };
    const good: Allowance = .{ .rule = "http.client", .path = "a.zig", .count = 1, .reason = "x" };
    for ([_]Case{
        .{ .list = &.{good}, .kinds = &.{} },
        .{ .list = &.{ good, good }, .kinds = &.{.duplicate} },
        .{ .list = &.{.{ .rule = "http.client", .path = "b.zig", .count = 1, .reason = "x" }}, .kinds = &.{ .violation, .stale } },
        .{ .list = &.{.{ .rule = "http.client", .path = "a.zig", .count = 1, .reason = " \n" }}, .kinds = &.{ .missing_reason, .violation } },
        .{ .list = &.{.{ .rule = "http.klient", .path = "a.zig", .count = 1, .reason = "x" }}, .kinds = &.{ .unknown_rule, .violation } },
    }) |case| {
        var findings = [_]Finding{testFinding("a.zig", 1, 1)};
        const problems = try judge(arena_state.allocator(), fixture.rules, &findings, case.list);
        try testing.expectEqual(case.kinds.len, problems.len);
        for (case.kinds, problems) |kind, problem| try testing.expectEqual(kind, problem.kind);
    }
}
