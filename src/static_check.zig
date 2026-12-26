//! static_check: bounded static analysis for Zig source files.
//!
//! Each file is tokenized, size-checked, parsed once with `std.zig.Ast`, and
//! then inspected by flat loops over the token and node arrays. Nothing in this
//! module recurses, and every buffer has an explicit `MAX_*` bound. The standard
//! library parser is recursive descent, so `MAX_NESTING` and `MAX_CHAINED` are
//! enforced on the token stream before the parser runs. Exceeding any bound is reported as a
//! `limit-exceeded` error; input is never skipped silently.
//!
//! Rules
//!
//! - `no-direct-io` (error): library code reaching `std.fs`, `std.net`,
//!   `std.os`, `std.posix`, `std.http.Client`, `std.Io`, `std.process`,
//!   `std.time.sleep`, or `std.crypto.random`. Aliases such as
//!   `const posix = std.posix;` are followed. What is reported is an operation,
//!   not a mention: types, constants, and an injected `io: std.Io` parameter
//!   carry no ambient access and are accepted, as are the in-memory
//!   `std.Io.Writer` and `std.Io.Reader` interfaces and `std.fs.path`.
//!   Method calls on values (`dir.openFile(io, ..)`) need type information and
//!   are outside what a syntactic check can see.
//! - `bounded-alloc` (error): library code using a process-wide allocator, or
//!   allocating dynamically in a file that names no limit (`MAX_*`, `*_MAX`,
//!   `max_*`, `*_max`, or `*_max_*` as a constant, a field, or a member access).
//! - `no-env-flag` (error): project-prefixed or feature-toggle environment
//!   variable lookups, in every file, except for names in `Options.allowed_env`.
//! - `stateful-invariants` (warning): see `checkStatefulStructs` for the
//!   heuristic.
//! - `no-em-dash` (error): U+2014 anywhere in the source text, in every file.
//! - `unused-import` (error): a private container-level `@import` binding that
//!   nothing in the file refers to. Being named only by aliases that are
//!   themselves unused does not count as use; `_ = name;`, uses in tests, and
//!   `refAllDecls(@This())` in the same container do. `A.name` and
//!   `@field(A, "name")` count for the container that `A` names, or for every
//!   container when that cannot be told. Applies to entry points too, but not
//!   to test files.
//! - `undeclared-authority` (error): library code reaching the clock, dynamic
//!   libraries, files, the heap, the network, processes, randomness, threads,
//!   or a foreign symbol (`extern fn`, `@extern`, `std.c`) in a way the first
//!   two rules do not cover, so one access is never reported twice. It also
//!   reports an OS namespace used as a value, as in `@field(std.posix, name)`
//!   or `f(std.c)`, because later uses cannot be followed. A file declares
//!   authority by being exempt.
//!
//! `no-direct-io`, `bounded-alloc`, `stateful-invariants`, and
//! `undeclared-authority` apply to library code only. Entry-point
//! directories, build scripts, test files, `test` blocks, and private top-level
//! declarations used only by `test` blocks are exempt from them.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Token = std.zig.Token;

/// Largest source file accepted, in bytes.
pub const MAX_SOURCE_BYTES: usize = 4 * 1024 * 1024;
/// Most tokens accepted in one file.
pub const MAX_TOKENS: usize = 1024 * 1024;
/// Deepest bracket nesting, and longest prefix-operator run, given to the parser.
pub const MAX_NESTING: usize = 256;
/// Most `if`, `else`, or loop keywords in one unbroken statement, which bounds
/// `else if` chains given to the parser.
pub const MAX_CHAINED: usize = 1024;
/// Most `const name = std.x.y;` aliases tracked in one file.
pub const MAX_ALIASES: usize = 512;
/// Most alias and member lookups spent on resolving one constant.
pub const MAX_LOOKUPS: usize = 512;
/// Most members tracked in one `std.a.b.c` chain.
pub const MAX_CHAIN: usize = 12;
/// Most top-level declarations accepted in one file.
pub const MAX_ROOT_DECLS: usize = 8192;
/// Most diagnostics stored in one report. Counting continues past this.
pub const MAX_DIAGNOSTICS: usize = 16 * 1024;
/// Bytes reserved in one report for paths and subjects.
pub const MAX_REPORT_TEXT_BYTES: usize = 2 * 1024 * 1024;
/// Longest subject kept with a diagnostic.
pub const MAX_SUBJECT_BYTES: usize = 160;

pub const Severity = enum { warning, @"error" };

pub const Rule = enum {
    no_direct_io,
    bounded_alloc,
    no_env_flag,
    stateful_invariants,
    no_em_dash,
    unused_import,
    undeclared_authority,
    parse_error,
    limit_exceeded,

    pub fn id(rule: Rule) []const u8 {
        return switch (rule) {
            .no_direct_io => "no-direct-io",
            .bounded_alloc => "bounded-alloc",
            .no_env_flag => "no-env-flag",
            .stateful_invariants => "stateful-invariants",
            .no_em_dash => "no-em-dash",
            .unused_import => "unused-import",
            .undeclared_authority => "undeclared-authority",
            .parse_error => "parse-error",
            .limit_exceeded => "limit-exceeded",
        };
    }

    /// Only the shape-based struct heuristic is advisory.
    pub fn severity(rule: Rule) Severity {
        return if (rule == .stateful_invariants) .warning else .@"error";
    }
};

pub const rule_count = std.enums.values(Rule).len;

pub const RuleSet = struct {
    no_direct_io: bool = true,
    bounded_alloc: bool = true,
    no_env_flag: bool = true,
    stateful_invariants: bool = true,
    no_em_dash: bool = true,
    unused_import: bool = true,
    undeclared_authority: bool = true,
};

pub const Options = struct {
    rules: RuleSet = .{},
    /// Files or directories treated as entry-point code, matched on whole path
    /// components. The text rules still apply to them.
    exempt_paths: []const []const u8 = &.{},
    /// Directory names whose contents are entry-point or test-only code.
    exempt_dirs: []const []const u8 = &.{ "cmd", "tools", "examples", "tests", "test" },
    /// File name endings that mark test-only or build code.
    exempt_suffixes: []const []const u8 = &.{ "_test.zig", "_tests.zig", "_fixture.zig" },
    /// Exact file names that mark test-only or build code.
    exempt_names: []const []const u8 = &.{ "test.zig", "tests.zig", "build.zig" },
    /// Forbidden environment variable prefixes, such as `TOOL_`.
    env_prefixes: []const []const u8 = &.{},
    /// One more forbidden prefix, usually derived with `projectEnvPrefix`.
    project_env_prefix: ?[]const u8 = null,
    /// Exact names that are allowed all the same. For a program that has no
    /// options of its own, because it stands in for another one.
    allowed_env: []const []const u8 = &.{},
};

pub const Source = struct {
    /// Path printed in diagnostics.
    path: []const u8,
    /// Path used for exemptions, relative to the project root, so a checkout
    /// living under a directory called `tools` is not exempted by accident.
    /// Defaults to `path`.
    scope_path: ?[]const u8 = null,
    text: [:0]const u8,
};

pub const Diagnostic = struct {
    rule: Rule,
    path: []const u8,
    line: u32,
    column: u32,
    message: []const u8,
    subject: []const u8,

    pub fn writeText(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}:{d}:{d}: [{s}] {s}", .{
            self.path, self.line, self.column, self.rule.id(), self.message,
        });
        if (self.subject.len > 0) try writer.print(": {s}", .{self.subject});
        try writer.writeByte('\n');
    }

    fn lessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
        if (a.line != b.line) return a.line < b.line;
        if (a.column != b.column) return a.column < b.column;
        return @backingInt(a.rule) < @backingInt(b.rule);
    }
};

/// Results for any number of files. All storage is allocated once in `init`.
pub const Report = struct {
    storage: []Diagnostic,
    len: usize = 0,
    text: []u8,
    text_len: usize = 0,
    counts: [rule_count]usize = @splat(0),
    files: usize = 0,

    pub fn init(gpa: Allocator) Allocator.Error!Report {
        const storage = try gpa.alloc(Diagnostic, MAX_DIAGNOSTICS);
        errdefer gpa.free(storage);
        const text = try gpa.alloc(u8, MAX_REPORT_TEXT_BYTES);
        return .{ .storage = storage, .text = text };
    }

    pub fn deinit(self: *Report, gpa: Allocator) void {
        gpa.free(self.storage);
        gpa.free(self.text);
        self.* = undefined;
    }

    pub fn assertInvariants(self: *const Report) void {
        assert(self.len <= self.storage.len);
        assert(self.text_len <= self.text.len);
        assert(self.len <= self.total());
    }

    pub fn diagnostics(self: *const Report) []const Diagnostic {
        return self.storage[0..self.len];
    }

    pub fn count(self: *const Report, rule: Rule) usize {
        return self.counts[@backingInt(rule)];
    }

    pub fn total(self: *const Report) usize {
        var sum: usize = 0;
        for (self.counts) |n| sum += n;
        return sum;
    }

    pub fn countSeverity(self: *const Report, severity: Severity) usize {
        var sum: usize = 0;
        for (std.enums.values(Rule)) |rule| {
            if (rule.severity() == severity) sum += self.count(rule);
        }
        return sum;
    }

    /// Findings that were counted but did not fit in storage.
    pub fn dropped(self: *const Report) usize {
        return self.total() - self.len;
    }

    pub fn hasErrors(self: *const Report) bool {
        return self.countSeverity(.@"error") > 0;
    }

    pub fn writeText(self: *const Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.diagnostics()) |diagnostic| try diagnostic.writeText(writer);
        if (self.dropped() > 0) {
            try writer.print("{d} further findings counted but not listed\n", .{self.dropped()});
        }
        try writer.print("static-check: {d} files, {d} errors, {d} warnings\n", .{
            self.files, self.countSeverity(.@"error"), self.countSeverity(.warning),
        });
        for (std.enums.values(Rule)) |rule| {
            if (self.count(rule) > 0) try writer.print("  {s}: {d}\n", .{ rule.id(), self.count(rule) });
        }
    }

    pub fn writeJson(self: *const Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{{\"files\":{d},\"errors\":{d},\"warnings\":{d},\"dropped\":{d},\"counts\":{{", .{
            self.files, self.countSeverity(.@"error"), self.countSeverity(.warning), self.dropped(),
        });
        for (std.enums.values(Rule), 0..) |rule, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.print("\"{s}\":{d}", .{ rule.id(), self.count(rule) });
        }
        try writer.writeAll("},\"diagnostics\":[");
        for (self.diagnostics(), 0..) |d, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"file\":");
            try std.json.Stringify.encodeJsonString(d.path, .{}, writer);
            try writer.print(",\"line\":{d},\"column\":{d},\"rule\":\"{s}\",\"severity\":\"{s}\",\"message\":", .{
                d.line, d.column, d.rule.id(), @tagName(d.rule.severity()),
            });
            try std.json.Stringify.encodeJsonString(d.message, .{}, writer);
            try writer.writeAll(",\"subject\":");
            try std.json.Stringify.encodeJsonString(d.subject, .{}, writer);
            try writer.writeByte('}');
        }
        try writer.writeAll("]}\n");
    }

    /// Copies `bytes` into the text pool, or returns null when it is full.
    fn intern(self: *Report, bytes: []const u8) ?[]const u8 {
        if (bytes.len > self.text.len - self.text_len) return null;
        const start = self.text_len;
        @memcpy(self.text[start..][0..bytes.len], bytes);
        self.text_len += bytes.len;
        return self.text[start..self.text_len];
    }

    /// `path` must already be interned. A null path means the pool is full.
    fn add(
        self: *Report,
        rule: Rule,
        path: ?[]const u8,
        position: Position,
        message: []const u8,
        subject: []const u8,
    ) void {
        self.counts[@backingInt(rule)] += 1;
        self.store(.{
            .rule = rule,
            .path = path orelse return,
            .line = position.line,
            .column = position.column,
            .message = message,
            .subject = clipUtf8(subject, MAX_SUBJECT_BYTES),
        });
    }

    /// `diagnostic.path` must already be interned.
    fn store(self: *Report, diagnostic: Diagnostic) void {
        defer self.assertInvariants();
        if (self.len == self.storage.len) return;
        const subject = self.intern(diagnostic.subject) orelse return;
        self.storage[self.len] = diagnostic;
        self.storage[self.len].subject = subject;
        self.len += 1;
    }

    /// Adds the counts of `other`, whose findings are copied separately with
    /// `copyFindings` so that the caller decides their order.
    pub fn addCounts(self: *Report, other: *const Report) void {
        self.files += other.files;
        for (&self.counts, other.counts) |*total_count, n| total_count.* += n;
    }

    /// Copies the stored findings of one file from another report, whose counts
    /// must have been added before.
    pub fn copyFindings(self: *Report, findings: []const Diagnostic) void {
        if (findings.len == 0) return;
        const path = self.intern(findings[0].path) orelse return;
        for (findings) |finding| {
            assert(std.mem.eql(u8, finding.path, path));
            var copy = finding;
            copy.path = path;
            self.store(copy);
        }
    }
};

/// Checks one file and appends its findings to `report`, ordered by position.
/// Temporary memory is bounded by `MAX_SOURCE_BYTES` and `MAX_TOKENS` and is
/// released before returning.
pub fn checkSource(
    gpa: Allocator,
    source: Source,
    options: Options,
    report: *Report,
) Allocator.Error!void {
    report.assertInvariants();
    const first = report.len;
    defer {
        std.mem.sort(Diagnostic, report.storage[first..report.len], {}, Diagnostic.lessThan);
        report.assertInvariants();
    }
    report.files += 1;
    const path = report.intern(source.path);

    if (source.text.len > MAX_SOURCE_BYTES) return addOversized(path, report);
    if (options.rules.no_em_dash) checkEmDash(source.text, path, report);

    var tokens: Ast.TokenList = .empty;
    defer tokens.deinit(gpa);
    if (try preflight(gpa, source.text, &tokens)) |failure| {
        report.add(.limit_exceeded, path, positionOf(source.text, failure.offset), failure.message, "");
        return;
    }

    var tree = try Ast.parseTokens(gpa, source.text, tokens.slice(), .{ .mode = .zig });
    tokens = .empty; // Owned by the tree now.
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        const parse_error = tree.errors[0];
        const offset = tree.tokenStart(parse_error.token) + tree.errorOffset(parse_error);
        report.add(
            .parse_error,
            path,
            positionOf(source.text, offset),
            "file does not parse; the remaining rules were not run",
            @tagName(parse_error.tag),
        );
        return;
    }

    const is_test = try gpa.alloc(bool, tree.tokens.len);
    defer gpa.free(is_test);
    @memset(is_test, false);

    const aliases = try gpa.alloc(Alias, MAX_ALIASES);
    defer gpa.free(aliases);

    var scan: Scan = .{
        .tree = &tree,
        .is_test = is_test,
        .aliases = aliases,
        .options = options,
        .path = path,
        .report = report,
    };
    if (options.rules.no_env_flag) scan.checkEnvFlags();

    const scope_path = source.scope_path orelse source.path;
    const is_library = !isExemptPath(scope_path, options) and !matchesExemptPath(source.path, options);
    const checks_imports = options.rules.unused_import and !isTestPath(scope_path, options);
    if (!is_library and !checks_imports) return;

    scan.markTestDecls();
    try scan.markTestOnlyRootDecls(gpa);
    if (checks_imports) try scan.checkUnusedImports(gpa);
    if (!is_library) return;

    scan.collectAliases();
    const rules = options.rules;
    if (rules.no_direct_io or rules.bounded_alloc or rules.undeclared_authority) scan.checkStdChains();
    if (rules.undeclared_authority) scan.checkForeignSymbols();
    if (options.rules.bounded_alloc) scan.checkMissingLimit();
    if (options.rules.stateful_invariants) scan.checkStatefulStructs();
}

/// Records a file whose text was not loaded because it exceeds
/// `MAX_SOURCE_BYTES`, so a caller can go on to its next file.
pub fn reportOversized(path: []const u8, report: *Report) void {
    report.assertInvariants();
    report.files += 1;
    addOversized(report.intern(path), report);
}

fn addOversized(path: ?[]const u8, report: *Report) void {
    report.add(.limit_exceeded, path, .start, "file is larger than MAX_SOURCE_BYTES; split it", "");
}

/// A reference to one of the paths given to `findStdPaths`.
pub const StdPathMatch = struct {
    /// Index of the path that matched.
    index: usize,
    line: u32,
    column: u32,
};

/// Why a file could not be searched to its end.
pub const Unusable = struct { line: u32, column: u32, message: []const u8 };

/// Finds every reference to `paths`, such as `std.http.Client`, or to anything
/// below them. Aliases are followed as in `no-direct-io`. A declaration that
/// gives a match another name counts, and so does each use of that name. Test
/// code counts too. Every path must start with `std.`.
pub fn findStdPaths(
    gpa: Allocator,
    text: [:0]const u8,
    paths: []const []const u8,
    matches: *std.ArrayList(StdPathMatch),
) Allocator.Error!?Unusable {
    if (text.len > MAX_SOURCE_BYTES) return .{ .line = 1, .column = 1, .message = "file is larger than MAX_SOURCE_BYTES" };
    var tokens: Ast.TokenList = .empty;
    defer tokens.deinit(gpa);
    if (try preflight(gpa, text, &tokens)) |failure| return unusableAt(text, failure.offset, failure.message);
    var tree = try Ast.parseTokens(gpa, text, tokens.slice(), .{ .mode = .zig });
    tokens = .empty; // Owned by the tree now.
    defer tree.deinit(gpa);
    if (tree.errors.len > 0) {
        const first = tree.errors[0];
        return unusableAt(text, tree.tokenStart(first.token) + tree.errorOffset(first), "file does not parse");
    }

    const is_test = try gpa.alloc(bool, tree.tokens.len);
    defer gpa.free(is_test);
    @memset(is_test, false);
    const aliases = try gpa.alloc(Alias, MAX_ALIASES);
    defer gpa.free(aliases);
    // Only the count of `limit-exceeded` is read, so nothing needs storage.
    var report: Report = .{ .storage = &.{}, .text = &.{} };
    var scan: Scan = .{
        .tree = &tree,
        .is_test = is_test,
        .aliases = aliases,
        .options = .{},
        .path = null,
        .report = &report,
    };
    scan.collectAliases();
    if (report.count(.limit_exceeded) > 0) return unusableAt(text, 0, "file has more than MAX_ALIASES std aliases");

    var token: Ast.TokenIndex = 0;
    while (token < scan.tokenCount()) : (token += 1) {
        const chain = scan.resolveChain(token) orelse scan.resolveMember(token) orelse continue;
        const start = token;
        token = chain.end - 1;
        if (chain.bare_alias and scan.isOnlyAName(start)) continue;
        for (paths, 0..) |path, index| {
            if (!isBelowPath(chain.slice(), path)) continue;
            const position = positionOf(text, tree.tokenStart(start));
            try matches.append(gpa, .{ .index = index, .line = position.line, .column = position.column });
        }
    }
    return null;
}

fn unusableAt(text: []const u8, offset: usize, message: []const u8) Unusable {
    const position = positionOf(text, offset);
    return .{ .line = position.line, .column = position.column, .message = message };
}

/// Whether the members in `chain` are at or below the dotted `path`.
fn isBelowPath(chain: []const []const u8, path: []const u8) bool {
    var names = std.mem.splitScalar(u8, path, '.');
    assert(std.mem.eql(u8, names.first(), "std"));
    var depth: usize = 0;
    while (names.next()) |name| : (depth += 1) {
        if (depth == chain.len or !std.mem.eql(u8, chain[depth], name)) return false;
    }
    return true;
}

/// Reports whether library-only rules are skipped for `path`.
pub fn isExemptPath(path: []const u8, options: Options) bool {
    if (matchesExemptPath(path, options)) return true;
    const base = std.fs.path.basename(path);
    for (options.exempt_names) |name| {
        if (std.mem.eql(u8, base, name)) return true;
    }
    for (options.exempt_suffixes) |suffix| {
        if (std.mem.endsWith(u8, base, suffix)) return true;
    }
    var components = std.mem.tokenizeAny(u8, path[0 .. path.len - base.len], "/\\");
    while (components.next()) |component| {
        for (options.exempt_dirs) |dir| {
            if (std.mem.eql(u8, component, dir)) return true;
        }
    }
    return false;
}

/// Exempt paths that hold test code rather than entry points.
fn isTestPath(path: []const u8, options: Options) bool {
    const base = std.fs.path.basename(path);
    if (contains(&.{ "test.zig", "tests.zig" }, base)) return true;
    for (options.exempt_suffixes) |suffix| {
        if (std.mem.endsWith(u8, base, suffix)) return true;
    }
    var components = std.mem.tokenizeAny(u8, path[0 .. path.len - base.len], "/\\");
    while (components.next()) |component| {
        if (contains(&.{ "test", "tests" }, component)) return true;
    }
    return false;
}

fn matchesExemptPath(path: []const u8, options: Options) bool {
    for (options.exempt_paths) |raw| {
        const pattern = std.mem.trimEnd(u8, raw, "/\\");
        if (pattern.len == 0) continue;
        var from: usize = 0;
        while (std.mem.findPos(u8, path, from, pattern)) |at| : (from = at + 1) {
            const end = at + pattern.len;
            const starts = at == 0 or isSeparator(path[at - 1]);
            const ends = end == path.len or isSeparator(path[end]);
            if (starts and ends) return true;
        }
    }
    return false;
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

/// Derives a prefix such as `JIG_` from the `.name` field of a package
/// manifest. Returns null when there is no name or it does not fit in `buffer`.
pub fn projectEnvPrefix(manifest: [:0]const u8, buffer: []u8) ?[]const u8 {
    const name = packageName(manifest) orelse return null;
    if (name.len + 1 > buffer.len) return null;
    for (name, 0..) |byte, i| {
        buffer[i] = if (std.ascii.isAlphanumeric(byte)) std.ascii.toUpper(byte) else '_';
    }
    buffer[name.len] = '_';
    return buffer[0 .. name.len + 1];
}

/// The value of the `.name` field of a package manifest, as written.
pub fn packageName(manifest: [:0]const u8) ?[]const u8 {
    const pattern = [_]Token.Tag{ .period, .identifier, .equal, .period, .identifier };
    var window: [pattern.len]Token = undefined;
    var filled: usize = 0;
    var tokenizer = std.zig.Tokenizer.init(manifest);
    for (0..manifest.len + 1) |_| {
        const token = tokenizer.next();
        if (token.tag == .eof) return null;
        if (filled == window.len) {
            std.mem.copyForwards(Token, window[0 .. window.len - 1], window[1..]);
            filled -= 1;
        }
        window[filled] = token;
        filled += 1;
        if (filled < window.len) continue;
        const matches = for (window, pattern) |have, want| {
            if (have.tag != want) break false;
        } else true;
        if (!matches) continue;
        const key = manifest[window[1].loc.start..window[1].loc.end];
        if (!std.mem.eql(u8, key, "name")) continue;
        return manifest[window[4].loc.start..window[4].loc.end];
    }
    return null;
}

const Position = struct {
    line: u32,
    column: u32,

    const start: Position = .{ .line = 1, .column = 1 };
};

/// One-based line and byte column.
fn positionOf(text: []const u8, offset: usize) Position {
    const before = text[0..@min(offset, text.len)];
    const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |at| at + 1 else 0;
    return .{
        .line = @intCast(std.mem.countScalar(u8, before, '\n') + 1),
        .column = @intCast(before.len - line_start + 1),
    };
}

fn clipUtf8(bytes: []const u8, limit: usize) []const u8 {
    if (bytes.len <= limit) return bytes;
    var end = limit;
    while (end > 0 and bytes[end] & 0xC0 == 0x80) end -= 1;
    return bytes[0..end];
}

fn checkEmDash(text: []const u8, path: ?[]const u8, report: *Report) void {
    const needle = "\u{2014}";
    var line: u32 = 1;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |content| : (line += 1) {
        var from: usize = 0;
        while (std.mem.findPos(u8, content, from, needle)) |at| : (from = at + needle.len) {
            report.add(
                .no_em_dash,
                path,
                .{ .line = line, .column = @intCast(at + 1) },
                "em dash U+2014 in source; use '-' or ':'",
                "",
            );
        }
    }
}

/// Why a text was not given to the parser.
pub const PreflightFailure = struct { offset: usize, message: []const u8 };

pub const Parsed = union(enum) {
    /// The caller owns the tree. It can hold errors.
    tree: Ast,
    refused: PreflightFailure,
};

/// Parses `text` within the bounds of this module, so that no source can exhaust
/// the stack of the parser, or of the renderer behind it.
pub fn parseBounded(gpa: Allocator, text: [:0]const u8, mode: Ast.Mode) Allocator.Error!Parsed {
    if (text.len > MAX_SOURCE_BYTES) return .{ .refused = .{ .offset = 0, .message = "file is larger than MAX_SOURCE_BYTES; split it" } };
    var tokens: Ast.TokenList = .empty;
    defer tokens.deinit(gpa);
    if (try preflight(gpa, text, &tokens)) |failure| return .{ .refused = failure };
    const tree = try Ast.parseTokens(gpa, text, tokens.slice(), .{ .mode = mode });
    tokens = .empty; // Owned by the tree now.
    return .{ .tree = tree };
}

/// Tokenizes `text` for the parser while bounding everything that drives parser
/// stack depth or token memory.
fn preflight(gpa: Allocator, text: [:0]const u8, tokens: *Ast.TokenList) Allocator.Error!?PreflightFailure {
    const too_deep = "nesting is deeper than MAX_NESTING; flatten it";
    // The standard library averages one token per eight bytes.
    try tokens.ensureTotalCapacity(gpa, @min(text.len / 8 + 1, MAX_TOKENS));
    var tokenizer = std.zig.Tokenizer.init(text);
    var depth: usize = 0;
    var prefix_run: usize = 0;
    var previous: Token.Tag = .eof;
    // Chained keywords in the current statement, for each open bracket.
    var chained: [MAX_NESTING + 1]usize = @splat(0);
    for (0..MAX_TOKENS) |_| {
        const token = tokenizer.next();
        const at = token.loc.start;
        try tokens.append(gpa, .{ .tag = token.tag, .start = @intCast(at) });
        prefix_run = if (isPrefixToken(token.tag)) prefix_run + 1 else 0;
        if (prefix_run > MAX_NESTING) return .{ .offset = at, .message = too_deep };
        // A block statement ends without a semicolon.
        if (previous == .r_brace and startsStatement(token.tag)) chained[depth] = 0;
        previous = token.tag;
        switch (token.tag) {
            .eof => return null,
            .l_paren, .l_brace, .l_bracket => {
                if (depth == MAX_NESTING) return .{ .offset = at, .message = too_deep };
                depth += 1;
                chained[depth] = 0;
            },
            .r_paren, .r_brace, .r_bracket => depth -|= 1,
            .semicolon, .comma => chained[depth] = 0,
            .keyword_if, .keyword_else, .keyword_for, .keyword_while => {
                chained[depth] += 1;
                if (chained[depth] > MAX_CHAINED) {
                    return .{ .offset = at, .message = "statement chains more than MAX_CHAINED branches; use a switch or table" };
                }
            },
            else => {},
        }
    }
    return .{ .offset = text.len, .message = "file has more than MAX_TOKENS tokens; split it" };
}

/// Tokens that, directly after a closing brace, can only begin a new statement
/// or declaration. `else` and operators continue the old one and are absent.
fn startsStatement(tag: Token.Tag) bool {
    return switch (tag) {
        .identifier,
        .builtin,
        .l_brace,
        .doc_comment,
        .keyword_if,
        .keyword_for,
        .keyword_while,
        .keyword_switch,
        .keyword_inline,
        .keyword_const,
        .keyword_var,
        .keyword_comptime,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_nosuspend,
        .keyword_suspend,
        .keyword_resume,
        .keyword_return,
        .keyword_break,
        .keyword_continue,
        .keyword_try,
        .keyword_unreachable,
        .keyword_asm,
        .keyword_pub,
        .keyword_fn,
        .keyword_test,
        .keyword_export,
        .keyword_extern,
        .keyword_threadlocal,
        => true,
        else => false,
    };
}

/// Tokens the parser consumes by calling itself on what follows.
fn isPrefixToken(tag: Token.Tag) bool {
    return switch (tag) {
        .bang,
        .minus,
        .minus_percent,
        .tilde,
        .ampersand,
        .question_mark,
        .asterisk,
        .keyword_try,
        .keyword_return,
        .keyword_break,
        .keyword_comptime,
        .keyword_nosuspend,
        .keyword_resume,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_suspend,
        => true,
        else => false,
    };
}

/// Members after `std`, for example `posix`, `close`.
const Chain = struct {
    members: [MAX_CHAIN][]const u8 = undefined,
    len: usize = 0,
    /// First token after the chain.
    end: Ast.TokenIndex = 0,
    /// The reference is an alias name with no member access of its own.
    bare_alias: bool = false,

    fn slice(self: *const Chain) []const []const u8 {
        return self.members[0..self.len];
    }

    /// Writes `std.a.b` into `buffer`, clipped to its length.
    fn name(self: *const Chain, buffer: []u8) []const u8 {
        var writer = std.Io.Writer.fixed(buffer);
        writer.writeAll("std") catch return writer.buffered();
        for (self.slice()) |member| {
            writer.writeByte('.') catch return writer.buffered();
            writer.writeAll(member) catch return writer.buffered();
        }
        return writer.buffered();
    }
};

const Alias = struct {
    name: []const u8,
    chain: Chain,
    init_token: Ast.TokenIndex,
    /// Token range in which the name is visible. Zig forbids shadowing, so a
    /// matching identifier inside the range always means this alias.
    scope_first: Ast.TokenIndex,
    scope_last: Ast.TokenIndex,
    is_pub: bool,
};

const RootDecl = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    is_test: bool,
    is_live_root: bool,
    reached_live: bool = false,
    reached_test: bool = false,
};

const env_lookup_names = [_][]const u8{
    "getenv",                    "getenvZ",           "getenvW",
    "secure_getenv",             "getEnvVar",         "getEnvVarOwned",
    "hasEnvVar",                 "hasNonEmptyEnvVar", "hasEnvVarConstant",
    "hasNonEmptyEnvVarConstant", "parseEnvVarInt",
};

/// Lookups on an environment value, such as `environ_map.get("NAME")`.
const env_method_names = [_][]const u8{
    "get", "getPtr", "getPosix", "getAlloc", "contains", "containsUnempty",
};

const heap_allocator_names = [_][]const u8{
    "page_allocator",
    "c_allocator",
    "raw_c_allocator",
    "smp_allocator",
    "GeneralPurposeAllocator",
    "DebugAllocator",
};

/// Allocator methods: flagged when the receiver is an allocator.
const allocator_method_names = [_][]const u8{
    "alloc",   "alignedAlloc", "allocSentinel", "allocWithOptions",
    "create",  "dupe",         "dupeZ",         "dupeSentinel",
    "realloc",
};

/// Growth calls: flagged when the first argument is an allocator.
const growth_method_names = [_][]const u8{
    "allocPrint",          "allocPrintSentinel",         "append",               "appendSlice",
    "appendNTimes",        "addOne",                     "addManyAsSlice",       "initCapacity",
    "ensureTotalCapacity", "ensureTotalCapacityPrecise", "ensureUnusedCapacity", "resize",
    "put",                 "putNoClobber",               "getOrPut",             "insert",
};

const collection_type_names = [_][]const u8{
    "ArrayList",        "ArrayListUnmanaged",     "ArrayListAligned",   "MultiArrayList",
    "BoundedArray",     "Deque",                  "PriorityQueue",      "PriorityDequeue",
    "HashMap",          "HashMapUnmanaged",       "AutoHashMap",        "AutoHashMapUnmanaged",
    "ArrayHashMap",     "ArrayHashMapUnmanaged",  "AutoArrayHashMap",   "AutoArrayHashMapUnmanaged",
    "StringHashMap",    "StringHashMapUnmanaged", "StringArrayHashMap", "StringArrayHashMapUnmanaged",
    "DoublyLinkedList", "SinglyLinkedList",
};

/// Calls that change a collection in place, besides the growth calls.
const collection_change_names = [_][]const u8{
    "appendAssumeCapacity", "appendSliceAssumeCapacity", "putAssumeCapacity", "pop",
    "remove",               "swapRemove",                "orderedRemove",     "fetchRemove",
    "fetchSwapRemove",      "clearRetainingCapacity",    "clearAndFree",      "shrinkRetainingCapacity",
    "push",                 "prepend",
};

/// Field names that index into, or count, sibling storage.
const cursor_names = [_][]const u8{
    "len", "count", "head", "tail", "start", "end", "pos", "off", "offset", "cursor", "used", "top",
};

const Scan = struct {
    tree: *const Ast,
    is_test: []bool,
    aliases: []Alias,
    alias_count: usize = 0,
    options: Options,
    path: ?[]const u8,
    report: *Report,

    fn assertInvariants(self: *const Scan) void {
        assert(self.is_test.len == self.tree.tokens.len);
        assert(self.alias_count <= self.aliases.len);
    }

    fn tokenCount(self: *const Scan) Ast.TokenIndex {
        return @intCast(self.tree.tokens.len);
    }

    /// Tag at `index + delta`, or `.eof` outside the file.
    fn tagAt(self: *const Scan, index: Ast.TokenIndex, delta: i32) Token.Tag {
        const at = @as(i64, index) + delta;
        if (at < 0 or at >= self.tokenCount()) return .eof;
        return self.tree.tokenTag(@intCast(at));
    }

    /// The token as written, except that `@"name"` reads as `name`, so quoting
    /// an identifier does not hide it from any rule.
    fn textAt(self: *const Scan, index: Ast.TokenIndex) []const u8 {
        if (self.tree.tokenTag(index) != .identifier) return self.tree.tokenSlice(index);
        const start = self.tree.tokenStart(index);
        const source = self.tree.source;
        if (source[start] == '@') {
            const quoted = self.tree.tokenSlice(index);
            return quoted[2 .. quoted.len - 1];
        }
        // Much cheaper than `tokenSlice`, which runs the tokenizer again.
        var end = start + 1;
        while (std.ascii.isAlphanumeric(source[end]) or source[end] == '_') end += 1;
        return source[start..end];
    }

    fn addAt(self: *Scan, rule: Rule, token: Ast.TokenIndex, message: []const u8, subject: []const u8) void {
        const position = positionOf(self.tree.source, self.tree.tokenStart(token));
        self.report.add(rule, self.path, position, message, subject);
    }

    fn markRange(self: *Scan, first: Ast.TokenIndex, last: Ast.TokenIndex) void {
        assert(first <= last);
        @memset(self.is_test[first .. last + 1], true);
    }

    fn markTestDecls(self: *Scan) void {
        self.assertInvariants();
        for (0..self.tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (self.tree.nodeTag(node) != .test_decl) continue;
            self.markRange(self.tree.firstToken(node), self.tree.lastToken(node));
        }
    }

    /// Marks private top-level declarations reachable from `test` blocks but
    /// not from anything that ships. Matching is by identifier text, which can
    /// only overstate what ships, so real library code is never hidden.
    fn markTestOnlyRootDecls(self: *Scan, gpa: Allocator) Allocator.Error!void {
        const nodes = self.tree.rootDecls();
        if (nodes.len > MAX_ROOT_DECLS) {
            self.addAt(.limit_exceeded, 0, "file has more than MAX_ROOT_DECLS declarations; split it", "");
            return;
        }
        const decls = try gpa.alloc(RootDecl, nodes.len);
        defer gpa.free(decls);
        const queue = try gpa.alloc(u32, nodes.len);
        defer gpa.free(queue);
        var by_name: std.StringHashMapUnmanaged(u32) = .empty;
        defer by_name.deinit(gpa);
        try by_name.ensureTotalCapacity(gpa, @intCast(nodes.len));

        for (nodes, decls, 0..) |node, *decl, i| {
            const first = self.tree.firstToken(node);
            const name_token = self.declNameToken(node);
            const is_test = self.tree.nodeTag(node) == .test_decl;
            const ships = switch (self.tree.tokenTag(first)) {
                .keyword_pub, .keyword_export => true,
                else => false,
            };
            decl.* = .{
                .first = first,
                .last = self.tree.lastToken(node),
                .is_test = is_test,
                .is_live_root = !is_test and (ships or name_token == null),
            };
            if (name_token) |token| by_name.putAssumeCapacity(self.textAt(token), @intCast(i));
        }
        self.propagate(decls, queue, &by_name, .live);
        self.propagate(decls, queue, &by_name, .tests);
        for (decls) |decl| {
            if (decl.reached_test and !decl.reached_live) self.markRange(decl.first, decl.last);
        }
    }

    /// Breadth-first reachability. Each declaration enters the queue once.
    /// Tests start from every `test` block, including those inside containers.
    fn propagate(
        self: *const Scan,
        decls: []RootDecl,
        queue: []u32,
        by_name: *const std.StringHashMapUnmanaged(u32),
        from: enum { live, tests },
    ) void {
        assert(queue.len == decls.len);
        var tail: usize = 0;
        for (decls, 0..) |*decl, i| {
            const is_root = if (from == .live) decl.is_live_root else decl.is_test;
            const reached = if (from == .live) &decl.reached_live else &decl.reached_test;
            if (!is_root or reached.*) continue;
            reached.* = true;
            queue[tail] = @intCast(i);
            tail += 1;
        }
        if (from == .tests) {
            for (decls) |decl| {
                if (decl.is_test) continue;
                // Only the nested tests are roots, not the container around them.
                for (self.is_test[decl.first .. decl.last + 1], decl.first..) |in_test, at| {
                    const token: Ast.TokenIndex = @intCast(at);
                    if (!in_test or self.tree.tokenTag(token) != .identifier) continue;
                    const target = by_name.get(self.textAt(token)) orelse continue;
                    if (decls[target].reached_test) continue;
                    decls[target].reached_test = true;
                    queue[tail] = target;
                    tail += 1;
                }
            }
        }
        var head: usize = 0;
        while (head < tail) : (head += 1) {
            const current = decls[queue[head]];
            var token = current.first;
            while (token <= current.last) : (token += 1) {
                if (self.tree.tokenTag(token) != .identifier) continue;
                // A test nested in a shipping container is not shipping code.
                if (from == .live and self.is_test[token]) continue;
                const target = by_name.get(self.textAt(token)) orelse continue;
                const reached = if (from == .live) &decls[target].reached_live else &decls[target].reached_test;
                if (reached.*) continue;
                reached.* = true;
                queue[tail] = target;
                tail += 1;
            }
        }
    }

    fn declNameToken(self: *const Scan, node: Ast.Node.Index) ?Ast.TokenIndex {
        if (self.tree.fullVarDecl(node)) |decl| return decl.ast.mut_token + 1;
        var buffer: [1]Ast.Node.Index = undefined;
        if (self.tree.fullFnProto(&buffer, node)) |proto| return proto.name_token;
        return null;
    }

    /// First token of the value in `const name = ..` or `const name: type = ..`,
    /// for the `const` token of the declaration.
    fn constInit(self: *const Scan, token: Ast.TokenIndex) ?Ast.TokenIndex {
        if (self.tagAt(token, 0) != .keyword_const or self.tagAt(token, 1) != .identifier) return null;
        if (self.tagAt(token, 2) == .equal) return token + 3;
        if (self.tagAt(token, 2) != .colon or self.tagAt(token, 3) != .identifier) return null;
        if (self.tagAt(token, 4) != .equal or !std.mem.eql(u8, self.textAt(token + 3), "type")) return null;
        return token + 5;
    }

    /// Records `const name = std.a.b;` declarations. An alias of a later alias
    /// resolves on a later pass, and passes repeat until one adds nothing. Every
    /// other pass adds an alias, so table capacity bounds the number of passes,
    /// and running out of capacity is reported.
    fn collectAliases(self: *Scan) void {
        defer self.assertInvariants();
        for (0..self.aliases.len + 1) |_| {
            const before = self.alias_count;
            var token: Ast.TokenIndex = 0;
            while (token + 4 < self.tokenCount()) : (token += 1) {
                const init_token = self.constInit(token) orelse continue;
                if (self.aliasByInit(init_token) != null) continue;
                const chain = self.resolveChain(init_token) orelse continue;
                if (self.tagAt(chain.end, 0) != .semicolon) continue;
                if (self.alias_count == self.aliases.len) {
                    self.addAt(.limit_exceeded, token, "file has more than MAX_ALIASES std aliases; reduce them", "");
                    return;
                }
                const scope = self.enclosingBraces(token);
                self.aliases[self.alias_count] = .{
                    .name = self.textAt(token + 1),
                    .chain = chain,
                    .init_token = init_token,
                    .scope_first = scope[0],
                    .scope_last = scope[1],
                    .is_pub = self.tagAt(token, -1) == .keyword_pub,
                };
                self.alias_count += 1;
            }
            if (self.alias_count == before) return;
        } else unreachable; // A pass over a full table adds nothing or reports.
    }

    fn aliasByInit(self: *const Scan, init_token: Ast.TokenIndex) ?*const Alias {
        for (self.aliases[0..self.alias_count]) |*alias| {
            if (alias.init_token == init_token) return alias;
        }
        return null;
    }

    fn enclosingBraces(self: *const Scan, token: Ast.TokenIndex) [2]Ast.TokenIndex {
        const end = self.tokenCount() - 1;
        var depth: usize = 0;
        var first = token;
        while (first > 0) {
            first -= 1;
            switch (self.tree.tokenTag(first)) {
                .r_brace => depth += 1,
                .l_brace => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                else => {},
            }
        } else return .{ 0, end };
        depth = 0;
        var last = token;
        while (last < end) : (last += 1) {
            switch (self.tree.tokenTag(last)) {
                .l_brace => depth += 1,
                .r_brace => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                else => {},
            }
        }
        return .{ first, last };
    }

    /// Resolves the reference starting at `token` to its path below `std`.
    fn resolveChain(self: *const Scan, token: Ast.TokenIndex) ?Chain {
        var chain: Chain = .{};
        var next = token;
        switch (self.tree.tokenTag(token)) {
            .builtin => {
                if (!std.mem.eql(u8, self.textAt(token), "@import")) return null;
                if (self.tagAt(token, 1) != .l_paren or self.tagAt(token, 2) != .string_literal) return null;
                if (!std.mem.eql(u8, self.textAt(token + 2), "\"std\"")) return null;
                if (self.tagAt(token, 3) != .r_paren) return null;
                next = token + 4;
            },
            .identifier => {
                if (self.tagAt(token, -1) == .period) return null;
                const name = self.textAt(token);
                const alias = for (self.aliases[0..self.alias_count]) |*candidate| {
                    if (token < candidate.scope_first or token > candidate.scope_last) continue;
                    if (std.mem.eql(u8, candidate.name, name)) break candidate;
                } else return null;
                chain = alias.chain;
                next = token + 1;
                chain.bare_alias = self.tagAt(token, 1) != .period;
            },
            else => return null,
        }
        return self.extendChain(chain, next);
    }

    fn extendChain(self: *const Scan, start: Chain, first: Ast.TokenIndex) Chain {
        var chain = start;
        var next = first;
        while (self.tagAt(next, 0) == .period and self.tagAt(next, 1) == .identifier) : (next += 2) {
            if (chain.len == MAX_CHAIN) continue;
            chain.members[chain.len] = self.textAt(next + 1);
            chain.len += 1;
        }
        chain.end = next;
        return chain;
    }

    /// Like `resolveChain`, for an alias reached through its container, such as
    /// the `posix` in `Sys.posix.close` or `@This().posix.close`.
    fn resolveMember(self: *const Scan, token: Ast.TokenIndex) ?Chain {
        if (self.tree.tokenTag(token) != .identifier or self.tagAt(token, -1) != .period) return null;
        const name = self.textAt(token);
        for (self.aliases[0..self.alias_count]) |*alias| {
            if (!std.mem.eql(u8, alias.name, name) or !self.isContainerOf(token - 2, alias)) continue;
            return self.extendChain(alias.chain, token + 1);
        }
        return null;
    }

    /// Whether the expression ending at `receiver` names the container that
    /// directly declares `alias`.
    fn isContainerOf(self: *const Scan, receiver: Ast.TokenIndex, alias: *const Alias) bool {
        if (self.isThisCall(receiver)) {
            const scope = self.enclosingBraces(receiver);
            return alias.scope_first <= scope[0] and scope[1] <= alias.scope_last;
        }
        if (self.tree.tokenTag(receiver) != .identifier) return false;
        const declaration = self.resolveConst(receiver) catch return false;
        const body = self.containerBody(declaration) orelse return false;
        return body[0] == alias.scope_first and body[1] == alias.scope_last;
    }

    /// Whether `token` closes `@This()`.
    fn isThisCall(self: *const Scan, token: Ast.TokenIndex) bool {
        return self.tagAt(token, 0) == .r_paren and self.tagAt(token, -1) == .l_paren and
            self.tagAt(token, -2) == .builtin and std.mem.eql(u8, self.textAt(token - 2), "@This");
    }

    fn checkStdChains(self: *Scan) void {
        var token: Ast.TokenIndex = 0;
        while (token < self.tokenCount()) : (token += 1) {
            if (self.is_test[token]) continue;
            const chain = self.resolveChain(token) orelse self.resolveMember(token) orelse continue;
            const start = token;
            token = chain.end - 1;
            if (chain.bare_alias) {
                if (self.isOnlyAName(start)) continue;
            }
            // A private alias is reported where it is used.
            if (self.aliasByInit(start)) |alias| {
                if (!alias.is_pub) continue;
            }
            var buffer: [MAX_SUBJECT_BYTES]u8 = undefined;
            const rules = self.options.rules;
            if (isIoOperation(chain.slice())) {
                if (rules.no_direct_io) self.addAt(
                    .no_direct_io,
                    start,
                    "direct OS or std I/O in library code; inject it from an entry point",
                    chain.name(&buffer),
                );
            } else if (isHeapAllocator(chain.slice())) {
                if (rules.bounded_alloc) self.addAt(
                    .bounded_alloc,
                    start,
                    "process-wide allocator in library code; accept an Allocator or use fixed storage",
                    chain.name(&buffer),
                );
            } else if (rules.undeclared_authority) {
                if (authorityOf(chain.slice())) |authority| {
                    self.addAt(.undeclared_authority, start, authority.message(), chain.name(&buffer));
                } else if (self.escapesAsValue(start, chain.slice())) self.addAt(
                    .undeclared_authority,
                    start,
                    "OS namespace used as a value hides what it reaches; name each operation instead",
                    chain.name(&buffer),
                );
            }
        }
    }

    /// Whether `token` is a declaration or field that merely has the name of an
    /// alias.
    fn isOnlyAName(self: *const Scan, token: Ast.TokenIndex) bool {
        return switch (self.tagAt(token, -1)) {
            .keyword_const, .keyword_var, .keyword_fn => true,
            else => self.tagAt(token, 1) == .colon,
        };
    }

    /// Whether a whole OS namespace leaves the reach of alias tracking here.
    /// Private aliases were already set aside by the caller.
    fn escapesAsValue(self: *const Scan, start: Ast.TokenIndex, chain: []const []const u8) bool {
        // Private aliases are missing from a full table, which has its own finding.
        if (self.alias_count == self.aliases.len) return false;
        // Naming all of std again, as a package root does, is followed.
        if (chain.len == 0 and self.aliasByInit(start) != null) return false;
        if (chain.len > 0 and !isOsNamespace(chain)) return false;
        return switch (self.tagAt(start, -1)) {
            .l_paren => self.tagAt(start, -2) != .builtin or !std.mem.eql(u8, self.textAt(start - 2), "@hasDecl"),
            // `_ = std;`
            .equal => self.tagAt(start, -2) != .identifier or !std.mem.eql(u8, self.textAt(start - 2), "_"),
            else => true,
        };
    }

    fn checkForeignSymbols(self: *Scan) void {
        var token: Ast.TokenIndex = 0;
        while (token < self.tokenCount()) : (token += 1) {
            if (self.is_test[token]) continue;
            switch (self.tree.tokenTag(token)) {
                .builtin => if (std.mem.eql(u8, self.textAt(token), "@extern")) {
                    self.addAt(.undeclared_authority, token, Authority.foreign.message(), "@extern");
                },
                .keyword_extern => {
                    var last = token + 1;
                    if (self.tagAt(last, 0) == .string_literal) last += 1;
                    if (self.tagAt(last, 0) == .keyword_threadlocal) last += 1;
                    switch (self.tagAt(last, 0)) {
                        .keyword_fn, .keyword_var, .keyword_const => {},
                        else => continue, // A container layout.
                    }
                    if (self.tagAt(last, 1) == .identifier) last += 1;
                    const start = self.tree.tokenStart(token);
                    const end = self.tree.tokenStart(last) + self.tree.tokenSlice(last).len;
                    self.addAt(.undeclared_authority, token, Authority.foreign.message(), self.tree.source[start..end]);
                },
                else => {},
            }
        }
    }

    /// A private container-level constant that is an import, or that only gives
    /// another name to something, as in `const Bar = foo.Bar;`.
    const Binding = struct {
        name_token: Ast.TokenIndex,
        init_token: Ast.TokenIndex,
        scope_first: Ast.TokenIndex,
        scope_last: Ast.TokenIndex,
        is_import: bool,
        is_used: bool = false,
        /// The binding an alias refers to.
        target: ?u32 = null,
        /// Next binding with the same name, in another container.
        next: ?u32 = null,
    };

    const Bindings = struct {
        items: std.ArrayList(Binding) = .empty,
        by_name: std.StringHashMapUnmanaged(u32) = .empty,
        by_init: std.AutoHashMapUnmanaged(Ast.TokenIndex, u32) = .empty,
        /// Names of containers, through which members can be reached.
        container_names: std.StringHashMapUnmanaged(void) = .empty,
        /// First and last token of every container, starting with the file.
        containers: std.ArrayList([2]Ast.TokenIndex) = .empty,

        fn deinit(self: *Bindings, gpa: Allocator) void {
            self.items.deinit(gpa);
            self.by_name.deinit(gpa);
            self.by_init.deinit(gpa);
            self.container_names.deinit(gpa);
            self.containers.deinit(gpa);
        }

        /// The binding of `name` in the innermost container around `token`.
        fn visible(self: *const Bindings, name: []const u8, token: Ast.TokenIndex) ?u32 {
            var best: ?u32 = null;
            var next = self.by_name.get(name);
            while (next) |i| : (next = self.items.items[i].next) {
                const binding = &self.items.items[i];
                if (token < binding.scope_first or token > binding.scope_last) continue;
                if (best == null or binding.scope_first > self.items.items[best.?].scope_first) best = i;
            }
            return best;
        }

        fn useEverywhere(self: *Bindings, name: []const u8) void {
            var next = self.by_name.get(name);
            while (next) |i| : (next = self.items.items[i].next) self.items.items[i].is_used = true;
        }

        fn useMember(self: *Bindings, name: []const u8, container: [2]Ast.TokenIndex) void {
            var next = self.by_name.get(name);
            while (next) |i| : (next = self.items.items[i].next) {
                const binding = &self.items.items[i];
                if (binding.scope_first == container[0] and binding.scope_last == container[1]) binding.is_used = true;
            }
        }

        /// The innermost container around `token`, which is what `@This()` is.
        fn containerAt(self: *const Bindings, token: Ast.TokenIndex) [2]Ast.TokenIndex {
            var best = self.containers.items[0];
            for (self.containers.items[1..]) |range| {
                if (range[0] <= token and token <= range[1] and range[0] > best[0]) best = range;
            }
            return best;
        }

        fn useContainer(self: *Bindings, token: Ast.TokenIndex) void {
            var first: ?Ast.TokenIndex = null;
            for (self.items.items) |binding| {
                if (token < binding.scope_first or token > binding.scope_last) continue;
                first = @max(first orelse 0, binding.scope_first);
            }
            for (self.items.items) |*binding| {
                if (binding.scope_first == first and token <= binding.scope_last) binding.is_used = true;
            }
        }
    };

    fn checkUnusedImports(self: *Scan, gpa: Allocator) Allocator.Error!void {
        var bindings: Bindings = .{};
        defer bindings.deinit(gpa);
        const file = .{ 0, self.tokenCount() - 1 };
        try bindings.containers.append(gpa, file);
        try self.collectBindings(gpa, &bindings, self.tree.rootDecls(), file);
        for (1..self.tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [2]Ast.Node.Index = undefined;
            const container = self.tree.fullContainerDecl(&buffer, node) orelse continue;
            const range = .{ self.tree.firstToken(node), self.tree.lastToken(node) };
            try bindings.containers.append(gpa, range);
            try self.collectBindings(gpa, &bindings, container.ast.members, range);
        }
        const items = bindings.items.items;
        const any_import = for (items) |binding| {
            if (binding.is_import) break true;
        } else false;
        if (!any_import) return;

        var token: Ast.TokenIndex = 0;
        while (token < self.tokenCount()) : (token += 1) self.noteUse(&bindings, token);
        // An alias passes its use on to what it names.
        for (items) |binding| {
            if (!binding.is_used) continue;
            var next = binding.target;
            while (next) |i| : (next = items[i].target) {
                if (items[i].is_used) break;
                items[i].is_used = true;
            }
        }
        for (items) |binding| {
            if (!binding.is_import or binding.is_used) continue;
            self.addAt(.unused_import, binding.name_token, "unused @import binding; delete it", self.textAt(binding.name_token));
        }
    }

    fn collectBindings(
        self: *const Scan,
        gpa: Allocator,
        bindings: *Bindings,
        members: []const Ast.Node.Index,
        range: [2]Ast.TokenIndex,
    ) Allocator.Error!void {
        for (members) |member| {
            const decl = self.tree.fullVarDecl(member) orelse continue;
            const init_node = decl.ast.init_node.unwrap() orelse continue;
            const name_token = decl.ast.mut_token + 1;
            const name = self.textAt(name_token);
            var init_token = self.tree.firstToken(init_node);
            while (self.tagAt(init_token, 0) == .l_paren) init_token += 1;
            const text = self.textAt(init_token);
            const is_import = switch (self.tagAt(init_token, 0)) {
                .identifier => if (self.tagAt(self.pathEnd(init_token), 1) == .semicolon) false else continue,
                .builtin => if (std.mem.eql(u8, text, "@import")) true else {
                    if (std.mem.eql(u8, text, "@This")) try bindings.container_names.put(gpa, name, {});
                    continue;
                },
                .keyword_struct, .keyword_enum, .keyword_union, .keyword_opaque, .keyword_extern, .keyword_packed => {
                    try bindings.container_names.put(gpa, name, {});
                    continue;
                },
                else => continue,
            };
            if (decl.visib_token != null or decl.extern_export_token != null or self.is_test[name_token]) continue;
            const index: u32 = @intCast(bindings.items.items.len);
            const same_name = try bindings.by_name.getOrPut(gpa, name);
            try bindings.items.append(gpa, .{
                .name_token = name_token,
                .init_token = init_token,
                .scope_first = range[0],
                .scope_last = range[1],
                .is_import = is_import,
                .next = if (same_name.found_existing) same_name.value_ptr.* else null,
            });
            same_name.value_ptr.* = index;
            if (!is_import) try bindings.by_init.put(gpa, init_token, index);
        }
    }

    fn noteUse(self: *const Scan, bindings: *Bindings, token: Ast.TokenIndex) void {
        const before = self.tagAt(token, -1);
        const after = self.tagAt(token, 1);
        switch (self.tagAt(token, 0)) {
            // `@field(container, "name")`
            .string_literal => if (self.fieldLookup(token)) |container| {
                const name = std.mem.trim(u8, self.textAt(token), "\"");
                if (!bindings.by_name.contains(name)) return;
                // Only a whole operand names one container, unlike `if (x) A else B`.
                const receiver = token - 2;
                if (self.receiverStart(receiver) != container) return bindings.useEverywhere(name);
                switch (self.namespaceOf(bindings, receiver)) {
                    .container => |range| bindings.useMember(name, range),
                    .imported => {},
                    .unknown => bindings.useEverywhere(name),
                }
            },
            .identifier => {
                const name = self.textAt(token);
                if (before == .period) {
                    if (token < 2 or !bindings.by_name.contains(name)) return;
                    switch (self.namespaceOf(bindings, token - 2)) {
                        .container => |range| bindings.useMember(name, range),
                        .imported => {},
                        .unknown => if (self.mayBeNamespace(bindings, token - 2)) bindings.useEverywhere(name),
                    }
                    return;
                }
                switch (before) {
                    .keyword_var, .keyword_fn => return,
                    .keyword_const => switch (self.tagAt(token, -2)) {
                        // `*const T`, `[]const T`, and `*align(4) const T`.
                        .asterisk, .r_bracket, .r_paren, .keyword_volatile, .keyword_allowzero => {},
                        else => return,
                    },
                    // A field or parameter with the same name. `[name:0]u8` and
                    // `[0..name :0]` are uses.
                    .l_brace, .r_brace, .l_paren, .comma, .semicolon, .doc_comment, .keyword_comptime => if (after == .colon) return,
                    else => {},
                }
                const used = bindings.visible(name, token) orelse return;
                if (bindings.by_init.get(token)) |alias| {
                    bindings.items.items[alias].target = used;
                } else bindings.items.items[used].is_used = true;
            },
            .r_paren => if (after == .r_paren and self.isThisCall(token) and self.tagAt(token, -3) == .l_paren and
                self.tagAt(token, -4) == .identifier and
                std.mem.startsWith(u8, self.textAt(token - 4), "refAllDecls"))
            {
                bindings.useContainer(token);
            },
            else => {},
        }
    }

    /// First token of the operand in `@field(operand, "name")`, for the string.
    fn fieldLookup(self: *const Scan, literal: Ast.TokenIndex) ?Ast.TokenIndex {
        if (self.tagAt(literal, -1) != .comma) return null;
        const last: i32 = if (self.tagAt(literal, 1) == .comma) 2 else 1;
        if (self.tagAt(literal, last) != .r_paren) return null;
        var depth: usize = 0;
        var token = literal - 1;
        while (token > 1) {
            token -= 1;
            switch (self.tree.tokenTag(token)) {
                .r_paren => depth += 1,
                .l_paren => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                else => {},
            }
        } else return null;
        if (self.tree.tokenTag(token - 1) != .builtin or !std.mem.eql(u8, self.textAt(token - 1), "@field")) return null;
        return token + 1;
    }

    /// First token of the `a.b` or `@This().a.b` path that ends at `last`.
    fn receiverStart(self: *const Scan, last: Ast.TokenIndex) Ast.TokenIndex {
        var first = last;
        while (self.tagAt(first, 0) == .identifier and self.tagAt(first, -1) == .period) first -= 2;
        return if (self.isThisCall(first)) first - 2 else first;
    }

    const Namespace = union(enum) {
        /// Token range of a container of this file.
        container: [2]Ast.TokenIndex,
        /// A container of another file.
        imported,
        unknown,
    };

    /// What the path ending at `receiver` names.
    fn namespaceOf(self: *const Scan, bindings: *const Bindings, receiver: Ast.TokenIndex) Namespace {
        if (self.isThisCall(receiver)) return .{ .container = bindings.containerAt(receiver) };
        if (self.tagAt(receiver, 0) != .identifier) return .unknown;
        const declaration = self.resolveReceiver(bindings, receiver) catch |err| return switch (err) {
            error.Imported => .imported,
            error.Undeclared, error.Unresolved, error.TooManyLookups => .unknown,
        };
        const body = self.containerBody(declaration) orelse
            return if (self.isImported(declaration)) .imported else .unknown;
        // `@This()` may be named inside a function, whose braces are no container.
        const is_this = self.tagAt(self.constInit(declaration).?, 0) == .builtin;
        return .{ .container = bindings.containerAt(if (is_this) declaration else body[0]) };
    }

    fn resolveReceiver(self: *const Scan, bindings: *const Bindings, receiver: Ast.TokenIndex) LookupError!Ast.TokenIndex {
        const first = self.receiverStart(receiver);
        if (self.tagAt(first, 0) != .builtin) return self.resolveConst(receiver);
        // `@This().a.b`
        const container = bindings.containerAt(first);
        const is_file = container[0] == 0;
        const body = if (is_file) container else .{ self.openingBrace(container[1]) orelse return error.Unresolved, container[1] };
        const head = first + 4;
        return self.resolvePath(self.findConst(head, body) orelse return error.Unresolved, head, receiver);
    }

    /// Whether an unknown `receiver` can be a container of this file, unlike
    /// one that is a value, going by its name.
    fn mayBeNamespace(self: *const Scan, bindings: *const Bindings, receiver: Ast.TokenIndex) bool {
        if (self.tree.tokenTag(receiver) != .identifier) return false;
        const name = self.textAt(receiver);
        return std.ascii.isUpper(name[0]) or bindings.container_names.contains(name);
    }

    /// One finding per file, at the first allocation, when no limit is named.
    fn checkMissingLimit(self: *Scan) void {
        var first_allocation: ?Ast.TokenIndex = null;
        var token: Ast.TokenIndex = 0;
        while (token < self.tokenCount()) : (token += 1) {
            if (self.is_test[token] or self.tree.tokenTag(token) != .identifier) continue;
            if (self.isLimitDeclaration(token)) return;
            if (first_allocation == null and self.isAllocationCall(token)) first_allocation = token;
        }
        const at = first_allocation orelse return;
        self.addAt(
            .bounded_alloc,
            at,
            "file allocates dynamically but names no MAX_* or *_max limit; declare the bound",
            self.textAt(at),
        );
    }

    fn isLimitDeclaration(self: *const Scan, token: Ast.TokenIndex) bool {
        if (!isLimitName(self.textAt(token))) return false;
        return switch (self.tagAt(token, -1)) {
            .keyword_const, .period => true,
            // Fields follow a brace, a comma, or a declaration. Parameters
            // share the comma case and are caller-chosen limits.
            else => self.tagAt(token, 1) == .colon,
        };
    }

    fn isAllocationCall(self: *const Scan, token: Ast.TokenIndex) bool {
        if (self.tagAt(token, -1) != .period or self.tagAt(token, 1) != .l_paren) return false;
        const name = self.textAt(token);
        if (contains(&allocator_method_names, name)) {
            return switch (self.tagAt(token, -2)) {
                // `page_allocator.create(..)` already has its own finding.
                .identifier => self.isDeclaredAllocator(token - 2) orelse
                    (isAllocatorName(self.textAt(token - 2)) and
                        !contains(&heap_allocator_names, self.textAt(token - 2))),
                // `arena.allocator().alloc(..)`
                .r_paren => self.tagAt(token, -4) == .identifier and isAllocatorName(self.textAt(token - 4)),
                else => false,
            };
        }
        if (!contains(&growth_method_names, name)) return false;
        // Take the last name of a `self.gpa` style first argument.
        var last = token + 2;
        if (self.tagAt(last, 0) != .identifier) return false;
        while (self.tagAt(last, 1) == .period and self.tagAt(last, 2) == .identifier) last += 2;
        return self.isDeclaredAllocator(last) orelse isAllocatorName(self.textAt(last));
    }

    /// Whether the parameter, constant, or variable named at `reference` is an
    /// allocator, judged by its declared type. Null when no visible declaration
    /// states a type or the type is unknown, which leaves only the name to go
    /// by. Zig forbids shadowing, so one visible declaration can match.
    fn isDeclaredAllocator(self: *const Scan, reference: Ast.TokenIndex) ?bool {
        if (self.tagAt(reference, -1) == .period) return null;
        const name = self.textAt(reference);
        for (0..self.tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (self.tree.fullVarDecl(node)) |decl| {
                const type_node = decl.ast.type_node.unwrap() orelse continue;
                if (!std.mem.eql(u8, self.textAt(decl.ast.mut_token + 1), name)) continue;
                const scope = self.enclosingBraces(decl.ast.mut_token);
                if (reference < scope[0] or reference > scope[1]) continue;
                return self.isAllocatorType(type_node);
            }
            if (self.tree.nodeTag(node) != .fn_decl) continue;
            if (self.tree.nodeMainToken(node) > reference or self.tree.lastToken(node) < reference) continue;
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = self.tree.fullFnProto(&buffer, node) orelse continue;
            var params = proto.iterate(self.tree);
            while (params.next()) |param| {
                const name_token = param.name_token orelse continue;
                if (!std.mem.eql(u8, self.textAt(name_token), name)) continue;
                return self.isAllocatorType(param.type_expr orelse return null);
            }
        }
        return null;
    }

    /// `Allocator`, any path ending in it, or an alias of the std type, also
    /// behind an optional or a single-item pointer. False only for a type known
    /// to be something else; null when this file does not settle it.
    fn isAllocatorType(self: *const Scan, type_node: Ast.Node.Index) ?bool {
        const last = self.tree.lastToken(type_node);
        var first = self.tree.firstToken(type_node);
        while (first < last) : (first += 1) {
            switch (self.tree.tokenTag(first)) {
                .question_mark, .asterisk, .keyword_const => {},
                else => break,
            }
        }
        switch (self.tree.tokenTag(first)) {
            .identifier => {},
            .builtin => if (std.mem.eql(u8, self.textAt(first), "@This") and first + 2 == last) return false,
            // Arrays, slices, functions, and inline containers.
            .l_bracket,
            .keyword_fn,
            .keyword_struct,
            .keyword_enum,
            .keyword_union,
            .keyword_opaque,
            .keyword_extern,
            .keyword_packed,
            => return false,
            else => return null,
        }
        if (self.tree.tokenTag(last) == .identifier and std.mem.eql(u8, self.textAt(last), "Allocator")) return true;
        if (self.resolveChain(first)) |chain| return isAllocatorChain(chain, last + 1);
        if (self.pathEnd(first) != last) return null;
        const declaration = self.resolveConst(last) catch |err| switch (err) {
            // A name this file never introduces is a primitive type.
            error.Undeclared => return false,
            error.Unresolved, error.Imported, error.TooManyLookups => return null,
        };
        if (self.containerBody(declaration) != null) return false;
        const chain = self.resolveChain(self.constInit(declaration).?) orelse return null;
        return isAllocatorChain(chain, if (self.tagAt(chain.end, 0) == .semicolon) chain.end else null);
    }

    /// Judges a type starting with the std reference `chain`, which is the
    /// whole type when it stops at `end`. Anything longer is unknown: a generic
    /// call such as `std.meta.Child(*std.mem.Allocator)` can yield an allocator.
    fn isAllocatorChain(chain: Chain, end: ?Ast.TokenIndex) ?bool {
        if (chain.end == end) return chain.len == 2 and startsWithPath(chain.slice(), &.{ "mem", "Allocator" });
        return null;
    }

    /// Last token of the `a.b.c` path starting at the identifier `first`.
    fn pathEnd(self: *const Scan, first: Ast.TokenIndex) Ast.TokenIndex {
        var last = first;
        while (self.tagAt(last, 1) == .period and self.tagAt(last, 2) == .identifier) last += 2;
        return last;
    }

    fn checkEnvFlags(self: *Scan) void {
        var token: Ast.TokenIndex = 0;
        while (token < self.tokenCount()) : (token += 1) {
            if (self.tree.tokenTag(token) != .identifier or self.tagAt(token, 1) != .l_paren) continue;
            if (self.tagAt(token, -1) == .keyword_fn or !self.isEnvLookup(token)) continue;
            var depth: usize = 0;
            var argument = token + 1;
            while (argument < self.tokenCount()) : (argument += 1) {
                switch (self.tree.tokenTag(argument)) {
                    .l_paren => depth += 1,
                    .r_paren => {
                        depth -= 1;
                        if (depth == 0) break;
                    },
                    .string_literal => self.checkEnvName(argument, argument),
                    .identifier => {
                        const literal = self.stringConstant(argument) catch {
                            self.addAt(
                                .limit_exceeded,
                                argument,
                                "constant needs more than MAX_LOOKUPS lookups to resolve; shorten its aliases",
                                self.textAt(argument),
                            );
                            continue;
                        } orelse continue;
                        self.checkEnvName(argument, literal);
                    },
                    else => {},
                }
            }
        }
    }

    fn isEnvLookup(self: *const Scan, token: Ast.TokenIndex) bool {
        const name = self.textAt(token);
        if (contains(&env_lookup_names, name)) return true;
        if (!contains(&env_method_names, name)) return false;
        if (self.tagAt(token, -1) != .period or self.tagAt(token, -2) != .identifier) return false;
        const receiver = self.textAt(token - 2);
        return std.ascii.startsWithIgnoreCase(receiver, "env") or std.ascii.endsWithIgnoreCase(receiver, "env") or
            std.ascii.findIgnoreCase(receiver, "environ") != null or
            std.ascii.findIgnoreCase(receiver, "env_") != null;
    }

    /// The literal in `const name = "literal";`, for a reference to `name` or
    /// `container.name`. Only declarations visible from the reference count.
    fn stringConstant(self: *const Scan, reference: Ast.TokenIndex) error{TooManyLookups}!?Ast.TokenIndex {
        const declaration = self.resolveConst(reference) catch |err| switch (err) {
            error.Undeclared, error.Unresolved, error.Imported => return null,
            error.TooManyLookups => |e| return e,
        };
        const literal = self.constInit(declaration).?;
        if (self.tagAt(literal, 0) != .string_literal or self.tagAt(literal, 1) != .semicolon) return null;
        return literal;
    }

    const LookupError = error{
        /// A name is not introduced anywhere in this file.
        Undeclared,
        /// The reference has a value unknown here, or is a cycle.
        Unresolved,
        /// The reference continues in another file.
        Imported,
        TooManyLookups,
    };

    /// The `const` token of the declaration that `name` or `container.name`,
    /// ending at `reference`, stands for once aliases such as
    /// `const Names = Keys;` are followed. References into std are not followed.
    fn resolveConst(self: *const Scan, reference: Ast.TokenIndex) LookupError!Ast.TokenIndex {
        var head = reference;
        while (self.tagAt(head, -1) == .period and self.tagAt(head, -2) == .identifier) head -= 2;
        if (self.tagAt(head, -1) == .period) return error.Unresolved;
        return self.resolvePath(try self.findVisibleConst(head), head, reference);
    }

    /// Like `resolveConst`, for the path from `head` to `last` whose first name
    /// stands for `first`.
    fn resolvePath(self: *const Scan, first: Ast.TokenIndex, head: Ast.TokenIndex, last: Ast.TokenIndex) LookupError!Ast.TokenIndex {
        // A path being resolved, up to `part`, and the alias it is the value of.
        const Frame = struct { alias: ?Ast.TokenIndex, part: Ast.TokenIndex, last: Ast.TokenIndex };
        var frames: [MAX_LOOKUPS + 1]Frame = undefined;
        frames[0] = .{ .alias = null, .part = head, .last = last };
        var depth: usize = 1;
        var declaration = first;
        for (0..MAX_LOOKUPS) |_| {
            const target = self.constInit(declaration).?;
            if (self.isAliasPath(target)) {
                // Needing an alias to resolve that same alias is a cycle.
                for (frames[0..depth]) |frame| {
                    if (frame.alias == declaration) return error.Unresolved;
                }
                frames[depth] = .{ .alias = declaration, .part = target, .last = self.pathEnd(target) };
                depth += 1;
                declaration = try self.findVisibleConst(target);
                continue;
            }
            while (frames[depth - 1].part == frames[depth - 1].last) {
                depth -= 1;
                if (depth == 0) return declaration;
            }
            const frame = &frames[depth - 1];
            frame.part += 2;
            const body = self.containerBody(declaration) orelse
                return if (self.isImported(declaration)) error.Imported else error.Unresolved;
            declaration = self.findConst(frame.part, body) orelse return error.Unresolved;
        }
        return error.TooManyLookups;
    }

    /// Whether the value starting at `target` is only a path to another
    /// declaration of this file.
    fn isAliasPath(self: *const Scan, target: Ast.TokenIndex) bool {
        return self.tagAt(target, 0) == .identifier and self.tagAt(self.pathEnd(target), 1) == .semicolon and
            self.resolveChain(target) == null;
    }

    /// Whether the value of `declaration` comes from another file. A file can
    /// also import itself, by its own name or as `root`.
    fn isImported(self: *const Scan, declaration: Ast.TokenIndex) bool {
        const target = self.constInit(declaration) orelse return false;
        if (self.resolveChain(target) != null) return true;
        if (self.tagAt(target, 0) != .builtin or !std.mem.eql(u8, self.textAt(target), "@import")) return false;
        if (self.tagAt(target, 2) != .string_literal) return false;
        const name = std.mem.trim(u8, self.textAt(target + 2), "\"");
        const path = self.path orelse return false;
        return !std.mem.eql(u8, name, "root") and
            !std.mem.eql(u8, std.fs.path.basename(name), std.fs.path.basename(path));
    }

    fn findVisibleConst(self: *const Scan, reference: Ast.TokenIndex) LookupError!Ast.TokenIndex {
        if (self.findConst(reference, null)) |declaration| return declaration;
        // Parameters, captures, and other declarations have values unknown here.
        const name = self.textAt(reference);
        var token: Ast.TokenIndex = 0;
        while (token < self.tokenCount()) : (token += 1) {
            if (self.tree.tokenTag(token) != .identifier) continue;
            switch (self.tagAt(token, 1)) {
                .colon, .equal, .pipe => if (std.mem.eql(u8, self.textAt(token), name)) return error.Unresolved,
                else => {},
            }
        }
        return error.Undeclared;
    }

    /// The `const` token of `const name = ..`, for the name at `reference`.
    /// Looks among the direct members of `body`, or, without one, in every
    /// scope around `reference`. Zig forbids shadowing, so one can match.
    fn findConst(self: *const Scan, reference: Ast.TokenIndex, body: ?[2]Ast.TokenIndex) ?Ast.TokenIndex {
        const name = self.textAt(reference);
        const range: [2]Ast.TokenIndex = body orelse .{ 0, self.tokenCount() - 1 };
        var token = range[0];
        while (token < range[1]) : (token += 1) {
            if (self.constInit(token) == null) continue;
            switch (self.tagAt(token, -1)) {
                // `[]const u8 = ..` and `*const u8 = ..` end a type.
                .r_bracket, .asterisk => continue,
                else => {},
            }
            if (!std.mem.eql(u8, self.textAt(token + 1), name)) continue;
            const scope = self.enclosingBraces(token);
            const visible = if (body != null)
                scope[0] == range[0] and scope[1] == range[1]
            else
                scope[0] <= reference and reference <= scope[1];
            if (visible) return token;
        }
        return null;
    }

    /// Token range of the container in `const Name = struct {..}` or
    /// `const Name = @This()`.
    fn containerBody(self: *const Scan, declaration: Ast.TokenIndex) ?[2]Ast.TokenIndex {
        var token = self.constInit(declaration) orelse return null;
        switch (self.tagAt(token, 0)) {
            .builtin => return if (std.mem.eql(u8, self.textAt(token), "@This") and self.tagAt(token, 3) == .semicolon)
                self.enclosingBraces(declaration)
            else
                null,
            .keyword_extern, .keyword_packed => token += 1,
            else => {},
        }
        switch (self.tagAt(token, 0)) {
            .keyword_struct, .keyword_enum, .keyword_union, .keyword_opaque => {},
            else => return null,
        }
        while (token + 1 < self.tokenCount()) : (token += 1) {
            if (self.tree.tokenTag(token) != .l_brace) continue;
            const body = self.enclosingBraces(token + 1);
            // `struct {..}.member` is not the container itself.
            return if (self.tagAt(body[1], 1) == .semicolon) body else null;
        }
        return null;
    }

    fn checkEnvName(self: *Scan, at: Ast.TokenIndex, literal: Ast.TokenIndex) void {
        const name = std.mem.trim(u8, self.textAt(literal), "\"");
        if (!isForbiddenEnvName(name, self.options)) return;
        self.addAt(
            .no_env_flag,
            at,
            "environment variable used as a project setting or feature toggle; pass it as an option",
            name,
        );
    }

    /// Heuristic for structs whose fields must agree with each other. A struct
    /// is reported when all of these hold:
    ///
    /// 1. It is a plain `struct`, not `extern` or `packed`, in library code.
    /// 2. It has at least two fields, so there is a relation to state.
    /// 3. No member is called `assertInvariants`.
    /// 4. A method other than `deinit` takes a mutable self pointer and does
    ///    one of the following to a field of its own struct:
    ///    - assigns to a non-pointer field called `state` or `phase`, or ending
    ///      in `_state` or `_phase`;
    ///    - advances a cursor field (`len`, `head`, `*_count`, ..) that sits
    ///      beside a fixed array or mutable slice, where advancing means a
    ///      compound assignment or a new value computed from self. A
    ///      `*_count` must also appear inside an index or slice expression,
    ///      because a tally such as `shed_count` constrains nothing;
    ///    - grows or shrinks a standard collection.
    ///
    /// Options, results, borrowed views, and records that only set or clear an
    /// inline buffer do none of these and stay quiet.
    fn checkStatefulStructs(self: *Scan) void {
        if (self.tree.containerDeclRoot().ast.members.len > 0) {
            self.checkContainer(self.tree.rootDecls(), null);
        }
        for (1..self.tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [2]Ast.Node.Index = undefined;
            const container = self.tree.fullContainerDecl(&buffer, node) orelse continue;
            const keyword = container.ast.main_token;
            if (self.tree.tokenTag(keyword) != .keyword_struct or self.is_test[keyword]) continue;
            switch (self.tagAt(keyword, -1)) {
                .keyword_extern, .keyword_packed => continue,
                else => {},
            }
            self.checkContainer(container.ast.members, keyword);
        }
    }

    /// `keyword` is null for a file that is itself a struct.
    fn checkContainer(self: *Scan, members: []const Ast.Node.Index, keyword: ?Ast.TokenIndex) void {
        var fields: usize = 0;
        var has_storage = false;
        var self_alias: ?[]const u8 = null;
        for (members) |member| {
            if (self.tree.fullContainerField(member)) |field| {
                fields += 1;
                const type_node = field.ast.type_expr.unwrap() orelse continue;
                if (self.isStorageType(type_node)) has_storage = true;
                continue;
            }
            const name_token = self.declNameToken(member) orelse continue;
            if (std.mem.eql(u8, self.textAt(name_token), "assertInvariants")) return;
            if (self.tagAt(name_token, 1) == .equal and self.tagAt(name_token, 2) == .builtin and
                std.mem.eql(u8, self.textAt(name_token + 2), "@This"))
            {
                self_alias = self.textAt(name_token);
            }
        }
        if (fields < 2) return;

        const declared: ?Ast.TokenIndex = if (keyword) |token| self.declaredName(token) else null;
        const declared_name = if (declared) |token| self.textAt(token) else null;
        const shape: Shape = .{
            .members = members,
            .has_storage = has_storage,
            .self_alias = self_alias,
            .declared_name = declared_name,
        };
        for (members) |member| {
            if (self.changesState(member, shape)) break;
        } else return;

        const at = declared orelse keyword orelse 0;
        self.addAt(
            .stateful_invariants,
            at,
            "stateful struct has no assertInvariants method; add one and call it where state changes",
            declared_name orelse self.enclosingFnName(at) orelse
                (if (keyword == null) "file struct" else "anonymous struct"),
        );
    }

    /// Name of the innermost function whose body holds `token`, for
    /// `fn Pool(..) type { return struct {..}; }`.
    fn enclosingFnName(self: *const Scan, token: Ast.TokenIndex) ?[]const u8 {
        var best: ?Ast.TokenIndex = null;
        for (0..self.tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (self.tree.nodeTag(node) != .fn_decl) continue;
            const main_token = self.tree.nodeMainToken(node);
            if (main_token >= token or self.tree.lastToken(node) < token) continue;
            if (best == null or main_token > best.?) best = main_token;
        }
        const keyword = best orelse return null;
        return if (self.tagAt(keyword, 1) == .identifier) self.textAt(keyword + 1) else null;
    }

    const Shape = struct {
        members: []const Ast.Node.Index,
        has_storage: bool,
        self_alias: ?[]const u8,
        declared_name: ?[]const u8,
    };

    /// Name token of `const Name = struct` or `const Name = if (..) struct`.
    fn declaredName(self: *const Scan, keyword: Ast.TokenIndex) ?Ast.TokenIndex {
        var token = keyword;
        while (token > 1) {
            token -= 1;
            switch (self.tree.tokenTag(token)) {
                .equal => return if (self.tagAt(token, -1) == .identifier and
                    self.tagAt(token, -2) == .keyword_const) token - 1 else null,
                // The other branch of `if (..) struct {..} else struct {..}`.
                .r_brace => token = self.openingBrace(token) orelse return null,
                .semicolon, .l_brace, .comma, .keyword_return => return null,
                else => {},
            }
        }
        return null;
    }

    fn openingBrace(self: *const Scan, closing: Ast.TokenIndex) ?Ast.TokenIndex {
        var depth: usize = 0;
        var token = closing;
        while (true) : (token -= 1) {
            switch (self.tree.tokenTag(token)) {
                .r_brace => depth += 1,
                .l_brace => {
                    depth -= 1;
                    if (depth == 0) return token;
                },
                else => {},
            }
            if (token == 0) return null;
        }
    }

    fn changesState(self: *const Scan, member: Ast.Node.Index, shape: Shape) bool {
        if (self.tree.nodeTag(member) != .fn_decl) return false;
        const fn_token = self.tree.nodeMainToken(member);
        if (self.tagAt(fn_token, 1) != .identifier or self.tagAt(fn_token, 2) != .l_paren) return false;
        if (std.mem.eql(u8, self.textAt(fn_token + 1), "deinit")) return false;
        // `name: *Self`, `name: *Declared`, or `name: *@This()`.
        const param = fn_token + 3;
        if (self.tagAt(param, 0) != .identifier or self.tagAt(param, 1) != .colon) return false;
        if (self.tagAt(param, 2) != .asterisk) return false;
        const type_name = self.textAt(param + 3);
        const is_self = switch (self.tagAt(param, 3)) {
            .builtin => std.mem.eql(u8, type_name, "@This"),
            .identifier => (shape.self_alias != null and std.mem.eql(u8, type_name, shape.self_alias.?)) or
                (shape.declared_name != null and std.mem.eql(u8, type_name, shape.declared_name.?)),
            else => false,
        };
        if (!is_self) return false;

        const receiver = self.textAt(param);
        const last = self.tree.lastToken(member);
        var token = param + 4;
        while (token < last) : (token += 1) {
            if (!self.isName(token, receiver)) continue;
            if (self.tagAt(token, 1) != .period or self.tagAt(token, 2) != .identifier) continue;
            const name = self.textAt(token + 2);
            const next = self.tagAt(token, 3);
            if (isAssignment(next)) {
                if (isStateName(name)) {
                    const field = self.fieldType(shape.members, name) orelse continue;
                    if (self.tree.fullPtrType(self.unwrapOptional(field)) == null) return true;
                }
                if (shape.has_storage and isCursorName(name) and
                    (!std.mem.endsWith(u8, name, "_count") or self.indexesStorage(shape.members, name)) and
                    (next != .equal or self.statementUses(token + 4, last, receiver))) return true;
            } else if (next == .period and self.tagAt(token, 5) == .l_paren) {
                const call = self.textAt(token + 4);
                if (!contains(&growth_method_names, call) and !contains(&collection_change_names, call)) continue;
                const field = self.fieldType(shape.members, name) orelse continue;
                if (self.isCollectionType(field)) return true;
            }
        }
        return false;
    }

    /// `token` is the plain identifier `name`, not a member access.
    fn isName(self: *const Scan, token: Ast.TokenIndex, name: []const u8) bool {
        return self.tree.tokenTag(token) == .identifier and self.tagAt(token, -1) != .period and
            std.mem.eql(u8, self.textAt(token), name);
    }

    fn statementUses(self: *const Scan, first: Ast.TokenIndex, last: Ast.TokenIndex, name: []const u8) bool {
        var token = first;
        while (token < last and self.tree.tokenTag(token) != .semicolon) : (token += 1) {
            if (self.isName(token, name)) return true;
        }
        return false;
    }

    /// Whether `.name` is used between square brackets anywhere in `members`.
    fn indexesStorage(self: *const Scan, members: []const Ast.Node.Index, name: []const u8) bool {
        assert(members.len > 0);
        const last = self.tree.lastToken(members[members.len - 1]);
        var depth: usize = 0;
        var token = self.tree.firstToken(members[0]);
        while (token <= last) : (token += 1) {
            switch (self.tree.tokenTag(token)) {
                .l_bracket => depth += 1,
                .r_bracket => depth -|= 1,
                .identifier => if (depth > 0 and self.tagAt(token, -1) == .period and
                    std.mem.eql(u8, self.textAt(token), name)) return true,
                else => {},
            }
        }
        return false;
    }

    fn fieldType(self: *const Scan, members: []const Ast.Node.Index, name: []const u8) ?Ast.Node.Index {
        for (members) |member| {
            const field = self.tree.fullContainerField(member) orelse continue;
            if (std.mem.eql(u8, self.textAt(field.ast.main_token), name)) return field.ast.type_expr.unwrap();
        }
        return null;
    }

    fn unwrapOptional(self: *const Scan, node: Ast.Node.Index) Ast.Node.Index {
        if (self.tree.nodeTag(node) != .optional_type) return node;
        return self.tree.nodeData(node).node;
    }

    fn isStorageType(self: *const Scan, type_node: Ast.Node.Index) bool {
        const node = self.unwrapOptional(type_node);
        if (self.tree.fullArrayType(node) != null) return true;
        const pointer = self.tree.fullPtrType(node) orelse return false;
        return pointer.size == .slice and pointer.const_token == null;
    }

    fn isCollectionType(self: *const Scan, type_node: Ast.Node.Index) bool {
        const node = self.unwrapOptional(type_node);
        // Pointers and slices refer to collections owned elsewhere.
        if (self.tree.fullPtrType(node) != null) return false;
        const last = self.tree.lastToken(node);
        var token = self.tree.firstToken(node);
        while (token <= last) : (token += 1) {
            switch (self.tree.tokenTag(token)) {
                .identifier => if (contains(&collection_type_names, self.textAt(token))) return true,
                .l_paren => return false,
                else => {},
            }
        }
        return false;
    }
};

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

fn startsWithPath(chain: []const []const u8, prefix: []const []const u8) bool {
    if (chain.len < prefix.len) return false;
    for (prefix, chain[0..prefix.len]) |want, have| {
        if (!std.mem.eql(u8, want, have)) return false;
    }
    return true;
}

/// Areas where every reference is an ambient capability, types included.
const always_io = [_][]const []const u8{
    &.{"net"},
    &.{ "http", "Client" },
    &.{ "time", "sleep" },
    &.{ "crypto", "random" },
};

/// Areas that mix operations with types, constants, and helpers.
const mixed_io = [_][]const u8{ "fs", "os", "posix", "Io", "process" };

/// Members of the mixed areas whose whole subtree performs no ambient I/O:
/// in-memory interfaces, value types, and synchronization primitives. Clock
/// reads are here because `std.Io.Clock` can only read through an `Io` value
/// the caller passes in, which is the injection this rule asks for.
const pure_subtrees = [_][]const u8{
    "Writer",     "Reader",      "Limit",    "Duration",  "failing",     "Mutex",
    "RwLock",     "Condition",   "Event",    "Semaphore", "Queue",       "Group",
    "Clock",      "Timestamp",   "path",     "sockaddr",  "IpAddress",   "Ip4Address",
    "Ip6Address", "UnixAddress", "HostName", "Environ",   "Permissions",
};

/// Operations that stay reportable inside the address types above.
const address_operations = [_][]const u8{ "listen", "bind", "connect", "connectMany", "lookup" };

/// Lowercase members that are namespaces, values, types, or pure helpers.
const pure_members = [_][]const u8{
    "linux",           "windows",         "darwin",          "wasi",
    "net",             "system",          "errno",           "zero",
    "empty",           "pollfd",          "timeval",         "timespec",
    "iovec",           "iovec_const",     "rlimit",          "msghdr",
    "msghdr_const",    "cmsghdr",         "epoll_event",     "linger",
    "dirent64",        "ucred",           "inotify_event",   "signalfd_siginfo",
    "addrinfo",        "max_path_bytes",  "max_name_bytes",  "sigemptyset",
    "sigfillset",      "sigaddset",       "sigdelset",       "sigismember",
    "current_process", "unexpectedErrno", "unexpectedError", "unexpectedStatus",
};

fn isIoOperation(chain: []const []const u8) bool {
    // Parsing a response head only touches a caller-supplied buffer.
    if (startsWithPath(chain, &.{ "http", "Client", "Response", "Head" })) return false;
    for (always_io) |prefix| {
        if (startsWithPath(chain, prefix)) return true;
    }
    if (chain.len < 2 or !contains(&mixed_io, chain[0])) return false;
    const last = chain[chain.len - 1];
    if (contains(&address_operations, last)) return true;
    for (chain[1..]) |member| {
        if (contains(&pure_subtrees, member)) return false;
    }
    if (std.ascii.isUpper(last[0])) return false;
    if (std.mem.endsWith(u8, last, "_t")) return false;
    return !contains(&pure_members, last);
}

fn isHeapAllocator(chain: []const []const u8) bool {
    if (chain.len < 2 or !std.mem.eql(u8, chain[0], "heap")) return false;
    if (!contains(&heap_allocator_names, chain[1])) return false;
    // Releasing memory is not an allocation.
    const last = chain[chain.len - 1];
    return !std.mem.eql(u8, last, "free") and !std.mem.eql(u8, last, "destroy");
}

/// What a reference below `std` can reach that the I/O and heap rules leave out.
const Authority = enum {
    clock,
    dynlib,
    files,
    heap,
    net,
    process,
    random,
    threads,
    foreign,

    fn message(authority: Authority) []const u8 {
        return switch (authority) {
            .foreign => "undeclared foreign symbol in library code; call it from an exempt OS-boundary file",
            inline else => |tag| "undeclared " ++ @tagName(tag) ++ " authority in library code; inject it from an entry point",
        };
    }
};

/// Allocators that own process memory, besides `heap_allocator_names`.
const raw_heap_names = [_][]const u8{
    "PageAllocator", "SmpAllocator",   "BrkAllocator",
    "WasmAllocator", "wasm_allocator", "brk_allocator",
};

const clock_names = [_][]const u8{
    "Instant", "Timer", "timestamp", "milliTimestamp", "microTimestamp", "nanoTimestamp",
};

/// Lowercase members of `std.Thread` and `std.c` without any effect.
const inert_names = [_][]const u8{ "max_name_len", "use_pthreads", "default_stack_size", "free", "versionCheck", "_errno" };

/// C functions by authority. Anything else in `std.c` is a foreign symbol.
const libc_prefixes = [_]struct { []const u8, Authority }{
    .{ "clock_", .clock },      .{ "gettimeofday", .clock },  .{ "nanosleep", .clock }, .{ "timerfd_", .clock },
    .{ "dl", .dynlib },         .{ "pthread_", .threads },    .{ "sem_", .threads },    .{ "getrandom", .random },
    .{ "arc4random", .random }, .{ "getentropy", .random },   .{ "malloc", .heap },     .{ "calloc", .heap },
    .{ "realloc", .heap },      .{ "posix_memalign", .heap }, .{ "mmap", .heap },       .{ "open", .files },
    .{ "fopen", .files },       .{ "unlink", .files },        .{ "rename", .files },    .{ "mkdir", .files },
    .{ "readlink", .files },    .{ "stat", .files },          .{ "fstat", .files },     .{ "read", .files },
    .{ "write", .files },       .{ "pread", .files },         .{ "pwrite", .files },    .{ "socket", .net },
    .{ "bind", .net },          .{ "connect", .net },         .{ "listen", .net },      .{ "accept", .net },
    .{ "send", .net },          .{ "recv", .net },            .{ "getaddrinfo", .net }, .{ "fork", .process },
    .{ "exec", .process },      .{ "kill", .process },        .{ "wait", .process },    .{ "getenv", .process },
    .{ "exit", .process },      .{ "_exit", .process },       .{ "abort", .process },   .{ "getpid", .process },
};

fn authorityOf(chain: []const []const u8) ?Authority {
    if (chain.len == 0) return null;
    if (std.mem.eql(u8, chain[0], "DynLib")) return .dynlib;
    if (chain.len < 2) return null;
    if (std.mem.eql(u8, chain[0], "time")) return if (contains(&clock_names, chain[1])) .clock else null;
    if (std.mem.eql(u8, chain[0], "heap")) return if (contains(&raw_heap_names, chain[1])) .heap else null;
    const is_libc = std.mem.eql(u8, chain[0], "c");
    if (!is_libc and !std.mem.eql(u8, chain[0], "Thread")) return null;

    const last = chain[chain.len - 1];
    if (std.ascii.isUpper(last[0]) or std.mem.endsWith(u8, last, "_t")) return null;
    if (contains(&inert_names, last) or contains(&pure_members, last)) return null;
    for (chain[1..]) |member| {
        if (contains(&pure_subtrees, member)) return null;
    }
    if (!is_libc) return .threads;
    for (libc_prefixes) |entry| {
        if (std.mem.startsWith(u8, chain[1], entry[0])) return entry[1];
    }
    return .foreign;
}

const os_namespaces = [_][]const []const u8{
    &.{"fs"}, &.{"os"},            &.{"posix"},           &.{"process"},           &.{"net"},
    &.{"c"},  &.{ "os", "linux" }, &.{ "os", "windows" }, &.{ "posix", "system" },
};

fn isOsNamespace(chain: []const []const u8) bool {
    for (os_namespaces) |namespace| {
        if (chain.len == namespace.len and startsWithPath(chain, namespace)) return true;
    }
    return false;
}

fn isAllocatorName(name: []const u8) bool {
    return std.mem.eql(u8, name, "gpa") or std.mem.eql(u8, name, "arena") or
        std.mem.eql(u8, name, "ally") or std.ascii.findIgnoreCase(name, "alloc") != null;
}

fn isLimitName(name: []const u8) bool {
    // These describe the platform, not this file's allocation.
    if (std.mem.eql(u8, name, "max_path_bytes") or std.mem.eql(u8, name, "max_name_bytes")) return false;
    return std.ascii.startsWithIgnoreCase(name, "max_") or
        std.ascii.endsWithIgnoreCase(name, "_max") or
        std.ascii.findIgnoreCase(name, "_max_") != null;
}

fn isCursorName(name: []const u8) bool {
    for (cursor_names) |cursor| {
        if (!std.mem.endsWith(u8, name, cursor)) continue;
        if (name.len == cursor.len or name[name.len - cursor.len - 1] == '_') return true;
    }
    return false;
}

fn isStateName(name: []const u8) bool {
    return std.mem.eql(u8, name, "state") or std.mem.endsWith(u8, name, "_state") or
        std.mem.eql(u8, name, "phase") or std.mem.endsWith(u8, name, "_phase");
}

fn isAssignment(tag: Token.Tag) bool {
    return switch (tag) {
        .equal,
        .plus_equal,
        .minus_equal,
        .asterisk_equal,
        .slash_equal,
        .percent_equal,
        .plus_percent_equal,
        .minus_percent_equal,
        .plus_pipe_equal,
        .minus_pipe_equal,
        .ampersand_equal,
        .pipe_equal,
        .caret_equal,
        => true,
        else => false,
    };
}

fn isForbiddenEnvName(name: []const u8, options: Options) bool {
    if (contains(options.allowed_env, name)) return false;
    if (options.project_env_prefix) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    for (options.env_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return std.mem.startsWith(u8, name, "FEATURE_") or
        std.mem.find(u8, name, "_FEATURE_") != null or
        std.mem.endsWith(u8, name, "_ENABLED");
}

const Expected = struct { rule: Rule, line: u32, subject: []const u8 = "" };

const test_env_prefixes: []const []const u8 = &.{ "TOOL_", "ACME_", "WIDGET_" };

/// Runs every rule with the leak-checking allocator and compares all findings.
fn expectFindingsWith(path: []const u8, options: Options, text: [:0]const u8, expected: []const Expected) !void {
    const gpa = std.testing.allocator;
    var report = try Report.init(gpa);
    defer report.deinit(gpa);
    try checkSource(gpa, .{ .path = path, .text = text }, options, &report);
    errdefer for (report.diagnostics()) |d| std.debug.print("got line {d} {s}: {s}\n", .{ d.line, d.rule.id(), d.subject });
    try std.testing.expectEqual(expected.len, report.total());
    for (expected, report.diagnostics()) |want, have| {
        try std.testing.expectEqual(want.rule, have.rule);
        try std.testing.expectEqual(want.line, have.line);
        try std.testing.expectEqualStrings(want.subject, have.subject);
        try std.testing.expectEqualStrings(path, have.path);
    }
}

fn expectFindings(text: [:0]const u8, expected: []const Expected) !void {
    try expectFindingsWith("src/lib.zig", .{ .env_prefixes = test_env_prefixes }, text, expected);
}

test "clean library code has no findings under any rule" {
    try expectFindings(
        \\//! Clean module.
        \\const std = @import("std");
        \\const Io = std.Io;
        \\const Allocator = std.mem.Allocator;
        \\pub const MAX_ITEMS: usize = 16;
        \\/// Mentions std.fs.cwd and std.heap.page_allocator only in a comment.
        \\const text = "std.posix.close TOOL_FLAG";
        \\pub const Pool = struct {
        \\    items: [MAX_ITEMS]u32 = undefined,
        \\    len: usize = 0,
        \\    pub fn push(self: *Pool, item: u32) void {
        \\        self.assertInvariants();
        \\        self.items[self.len] = item;
        \\        self.len += 1;
        \\    }
        \\    pub fn assertInvariants(self: *const Pool) void {
        \\        std.debug.assert(self.len <= MAX_ITEMS);
        \\    }
        \\};
        \\pub fn load(gpa: Allocator, io: Io, file: Io.File, w: *std.Io.Writer) ![]u8 {
        \\    _ = io;
        \\    _ = file;
        \\    try w.writeAll(text);
        \\    return gpa.alloc(u8, MAX_ITEMS);
        \\}
    , &.{});
}

test "no-direct-io reports each listed area" {
    try expectFindings(
        \\const std = @import("std");
        \\pub fn f(io: anytype) void {
        \\    _ = std.fs.cwd();
        \\    _ = std.net.tcpConnectToHost();
        \\    _ = std.os.linux.fork();
        \\    _ = std.posix.close(1);
        \\    var client: std.http.Client = undefined;
        \\    _ = std.Io.Dir.cwd();
        \\    _ = std.process.exit(1);
        \\    std.time.sleep(1);
        \\    _ = std.crypto.random.int(u8);
        \\    _ = std.Io.net.IpAddress.connect(&client, io);
        \\}
    , &.{
        .{ .rule = .no_direct_io, .line = 3, .subject = "std.fs.cwd" },
        .{ .rule = .no_direct_io, .line = 4, .subject = "std.net.tcpConnectToHost" },
        .{ .rule = .no_direct_io, .line = 5, .subject = "std.os.linux.fork" },
        .{ .rule = .no_direct_io, .line = 6, .subject = "std.posix.close" },
        .{ .rule = .no_direct_io, .line = 7, .subject = "std.http.Client" },
        .{ .rule = .no_direct_io, .line = 8, .subject = "std.Io.Dir.cwd" },
        .{ .rule = .no_direct_io, .line = 9, .subject = "std.process.exit" },
        .{ .rule = .no_direct_io, .line = 10, .subject = "std.time.sleep" },
        .{ .rule = .no_direct_io, .line = 11, .subject = "std.crypto.random.int" },
        .{ .rule = .no_direct_io, .line = 12, .subject = "std.Io.net.IpAddress.connect" },
    });
}

test "no-direct-io follows aliases within their scope only" {
    try expectFindings(
        \\const linux = s.os.linux;
        \\const s = @import("std");
        \\fn a() void {
        \\    const w = s.posix;
        \\    w.close(1);
        \\}
        \\fn b(q: Q) void {
        \\    const w = q.writer;
        \\    w.close(1);
        \\    q.linux.fork();
        \\}
        \\fn c() void {
        \\    _ = linux.fork();
        \\    @import("std").process.abort();
        \\}
        \\pub const exported = linux.fork;
    , &.{
        .{ .rule = .no_direct_io, .line = 5, .subject = "std.posix.close" },
        .{ .rule = .no_direct_io, .line = 13, .subject = "std.os.linux.fork" },
        .{ .rule = .no_direct_io, .line = 14, .subject = "std.process.abort" },
        .{ .rule = .no_direct_io, .line = 16, .subject = "std.os.linux.fork" },
    });
}

/// `const a0 = a1; .. const aN = std.posix;`, one per line, then a use of `a0`.
fn forwardAliases(gpa: Allocator, links: usize) ![:0]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (0..links) |i| try out.writer.print("const a{d} = a{d};\n", .{ i, i + 1 });
    try out.writer.print("const a{d} = @import(\"std\").posix;\n", .{links});
    try out.writer.writeAll("pub fn f() void {\n    a0.close(1);\n}\n");
    return out.toOwnedSliceSentinel(0);
}

test "forward alias chains resolve up to MAX_ALIASES and report beyond it" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 1, MAX_CHAIN, MAX_CHAIN + 1, 100, MAX_ALIASES - 1 }) |links| {
        const text = try forwardAliases(gpa, links);
        defer gpa.free(text);
        try expectFindings(text, &.{
            .{ .rule = .no_direct_io, .line = @intCast(links + 3), .subject = "std.posix.close" },
        });
    }
    const text = try forwardAliases(gpa, MAX_ALIASES);
    defer gpa.free(text);
    try expectFindings(text, &.{.{ .rule = .limit_exceeded, .line = 1 }});
    // A cycle never resolves and must not keep the passes going.
    try expectFindings("const a = b;\nconst b = a;\n", &.{});
}

test "no-direct-io accepts types, constants, pure helpers, and injected Io" {
    try expectFindings(
        \\const std = @import("std");
        \\pub const Socket = std.posix.fd_t;
        \\const family = std.posix.AF.INET;
        \\pub const Handle = std.os.windows.HANDLE;
        \\pub fn f(io: std.Io, dir: std.Io.Dir, head: []const u8) !void {
        \\    var buffer: [std.fs.max_path_bytes]u8 = undefined;
        \\    var w = std.Io.Writer.fixed(&buffer);
        \\    try w.print("{s}", .{std.fs.path.basename(head)});
        \\    _ = std.Io.Clock.awake.now(io);
        \\    _ = try std.Io.net.IpAddress.parse("::1", 0);
        \\    _ = try std.http.Client.Response.Head.parse(head);
        \\    _ = std.posix.errno(family);
        \\    _ = dir;
        \\}
    , &.{});
}

test "library-only rules skip exempt files, test blocks, and test-only helpers" {
    const text: [:0]const u8 =
        \\const std = @import("std");
        \\pub fn f() void {
        \\    std.process.exit(1);
        \\}
    ;
    const exempt = [_][]const u8{
        "cmd/app/main.zig",  "tools/gen.zig",      "examples/demo/main.zig", "tests/live.zig",
        "src/pool_test.zig", "src/pool_tests.zig", "src/tls_fixture.zig",    "build.zig",
    };
    for (exempt) |path| try expectFindingsWith(path, .{}, text, &.{});
    const finding = [_]Expected{.{ .rule = .no_direct_io, .line = 3, .subject = "std.process.exit" }};
    for ([_][]const u8{ "src/cmd.zig", "src/mytools/a.zig", "src/latest.zig" }) |path| {
        try expectFindingsWith(path, .{}, text, &finding);
    }
    const options: Options = .{ .exempt_paths = &.{ "src/cli.zig", "src/host/" } };
    try expectFindingsWith("src/cli.zig", options, text, &.{});
    try expectFindingsWith("/abs/src/host/a.zig", options, text, &.{});
    try expectFindingsWith("src/xcli.zig", options, text, &finding);
    try expectFindingsWith("src/cli.zig.zig", options, text, &finding);

    try expectFindings(
        \\const std = @import("std");
        \\fn onlyTests() void {
        \\    indirect();
        \\}
        \\fn indirect() void {
        \\    std.process.exit(1);
        \\}
        \\fn shared() void {
        \\    std.process.exit(2);
        \\}
        \\pub fn api() void {
        \\    shared();
        \\}
        \\fn unused() void {
        \\    std.process.exit(3);
        \\}
        \\test "t" {
        \\    onlyTests();
        \\    shared();
        \\    std.process.exit(4);
        \\}
    , &.{
        .{ .rule = .no_direct_io, .line = 9, .subject = "std.process.exit" },
        .{ .rule = .no_direct_io, .line = 15, .subject = "std.process.exit" },
    });
}

test "tests nested in containers exempt the helpers only they use" {
    try expectFindings(
        \\const std = @import("std");
        \\fn onlyNested() void {
        \\    indirect();
        \\}
        \\fn indirect() void {
        \\    std.process.exit(1);
        \\}
        \\fn shared() void {
        \\    std.process.exit(2);
        \\}
        \\fn shipped() void {
        \\    std.process.exit(3);
        \\}
        \\pub const Outer = struct {
        \\    pub const Inner = struct {
        \\        pub fn api() void {
        \\            shared();
        \\            shipped();
        \\        }
        \\        test "t" {
        \\            onlyNested();
        \\            shared();
        \\        }
        \\    };
        \\};
    , &.{
        .{ .rule = .no_direct_io, .line = 9, .subject = "std.process.exit" },
        .{ .rule = .no_direct_io, .line = 12, .subject = "std.process.exit" },
    });
}

test "bounded-alloc reports process-wide allocators once per use" {
    try expectFindings(
        \\const std = @import("std");
        \\const heap = std.heap.page_allocator;
        \\const MAX_BYTES = 64;
        \\pub fn f() !void {
        \\    const a = try heap.alloc(u8, MAX_BYTES);
        \\    defer heap.free(a);
        \\    const b = try std.heap.c_allocator.create(u8);
        \\    defer std.heap.c_allocator.destroy(b);
        \\    var g = std.heap.GeneralPurposeAllocator(.{}){};
        \\    var d: std.heap.DebugAllocator(.{}) = .init;
        \\}
    , &.{
        .{ .rule = .bounded_alloc, .line = 5, .subject = "std.heap.page_allocator.alloc" },
        .{ .rule = .bounded_alloc, .line = 7, .subject = "std.heap.c_allocator.create" },
        .{ .rule = .bounded_alloc, .line = 9, .subject = "std.heap.GeneralPurposeAllocator" },
        .{ .rule = .bounded_alloc, .line = 10, .subject = "std.heap.DebugAllocator" },
    });
}

test "bounded-alloc reports the first allocation in a file without a limit" {
    try expectFindings(
        \\pub fn f(self: *S, gpa: Allocator) !void {
        \\    try self.list.append(self.gpa, 1);
        \\    _ = try gpa.alloc(u8, 2);
        \\}
    , &.{.{ .rule = .bounded_alloc, .line = 2, .subject = "append" }});
    try expectFindings(
        \\pub fn f(s: S) !void {
        \\    _ = try s.arena.allocator().dupe(u8, "x");
        \\}
    , &.{.{ .rule = .bounded_alloc, .line = 2, .subject = "dupe" }});
}

test "bounded-alloc judges a parameter by its type, not its name" {
    const allocators = [_][:0]const u8{
        "pub fn f(m: std.mem.Allocator) !void {\n    _ = try m.alloc(u8, 2);\n}\n",
        "pub fn f(m: Allocator) !void {\n    _ = try m.alloc(u8, 2);\n}\n",
        "pub fn f(m: *const Allocator) !void {\n    _ = try m.alloc(u8, 2);\n}\n",
        "pub fn f(m: @import(\"std\").mem.Allocator) !void {\n    _ = try m.alloc(u8, 2);\n}\n",
        "pub fn f(m: Memory) !void {\n    _ = try m.alloc(u8, 2);\n}\nconst Memory = @import(\"std\").mem.Allocator;\n",
        "pub fn f(gpa: anytype) !void {\n    _ = try gpa.alloc(u8, 2);\n}\n",
    };
    for (allocators) |text| {
        try expectFindings(text, &.{.{ .rule = .bounded_alloc, .line = 2, .subject = "alloc" }});
    }
    try expectFindings(
        \\pub fn f(list: *List, m: Allocator) !void {
        \\    try list.append(m, 1);
        \\}
    , &.{.{ .rule = .bounded_alloc, .line = 2, .subject = "append" }});
    try expectFindings(
        \\pub fn f(allocations: *Table, arena: Region, m: Allocator) !void {
        \\    _ = try allocations.create(1);
        \\    try allocations.put(arena, 1);
        \\    m.free(arena);
        \\}
        \\pub fn g(m: *Table) !void {
        \\    _ = try m.create(1);
        \\}
    , &.{});
}

test "bounded-alloc judges a typed local like the parameter it copies" {
    const allocators = [_][:0]const u8{
        "pub fn f(gpa: std.mem.Allocator, n: usize) !void {\n\n    _ = try gpa.alloc(u8, n);\n}\n",
        "pub fn f(gpa: std.mem.Allocator, n: usize) !void {\n    const a: std.mem.Allocator = gpa;\n    _ = try a.alloc(u8, n);\n}\n",
        "pub fn f(gpa: std.mem.Allocator, n: usize) !void {\n    var a: std.mem.Allocator = gpa;\n    _ = try a.alloc(u8, n);\n}\n",
        "pub fn f(gpa: Memory, n: usize) !void {\n    const a: Memory = gpa;\n    _ = try a.alloc(u8, n);\n}\nconst Memory = @import(\"std\").mem.Allocator;\n",
        "pub fn f(gpa: Memory, n: usize) !void {\n    const a: Memory = gpa;\n    if (n > 0) _ = try a.alloc(u8, n);\n}\nconst Memory: type = @import(\"std\").mem.Allocator;\n",
    };
    for (allocators) |text| {
        try expectFindings(text, &.{.{ .rule = .bounded_alloc, .line = 3, .subject = "alloc" }});
    }
    // A local is judged by its own type and only inside its own scope.
    try expectFindings(
        \\const Region = struct { id: u32 };
        \\pub fn f(gpa: std.mem.Allocator, pool: *Pool) !void {
        \\    {
        \\        const a: std.mem.Allocator = gpa;
        \\        a.free(pool.bytes);
        \\    }
        \\    {
        \\        const a = pool;
        \\        _ = try a.create(1);
        \\    }
        \\    const arena: Region = .{ .id = 1 };
        \\    _ = try arena.create(1);
        \\}
        \\pub fn g(a: *Pool) !void {
        \\    _ = try a.create(1);
        \\}
    , &.{});
}

test "bounded-alloc falls back to the name when a type is unknown" {
    const allocators = [_][:0]const u8{
        "const A = @import(\"std\").mem.Allocator;\npub fn f(gpa: A, n: usize) !void {\n    _ = try gpa.alloc(u8, n);\n}\n",
        "const A: type = @import(\"std\").mem.Allocator;\npub fn f(gpa: A, n: usize) !void {\n    _ = try gpa.alloc(u8, n);\n}\n",
        // The typed alias itself resolves, without help from the name.
        "const A: type = @import(\"std\").mem.Allocator;\npub fn f(m: A, n: usize) !void {\n    _ = try m.alloc(u8, n);\n}\n",
        "const T = struct { const A = @import(\"std\").mem.Allocator; };\npub fn f(m: T.A, n: usize) !void {\n    _ = try m.alloc(u8, n);\n}\n",
        // These stay unknown.
        "const A = @import(\"memory.zig\").A;\npub fn f(gpa: A, n: usize) !void {\n    _ = try gpa.alloc(u8, n);\n}\n",
        "const A = if (small) Small else Large;\npub fn f(gpa: A, n: usize) !void {\n    _ = try gpa.alloc(u8, n);\n}\n",
        "const A = B;\nconst B = A; pub fn f(gpa: A, n: usize) !void {\n    _ = try gpa.alloc(u8, n);\n}\n",
        "\npub fn f(comptime A: type, gpa: A, n: usize) !void {\n    _ = try gpa.alloc(u8, n);\n}\n",
        "\npub fn f(gpa: Wrapped(u8), n: usize) !void {\n    _ = try gpa.alloc(u8, n);\n}\n",
    };
    for (allocators) |text| {
        try expectFindings(text, &.{.{ .rule = .bounded_alloc, .line = 3, .subject = "alloc" }});
    }
    // Types known to be something else override the name.
    try expectFindings(
        \\const std = @import("std");
        \\const Region = struct { id: u32 };
        \\const Alias: type = Region;
        \\const Id = u32;
        \\const Random = std.Random;
        \\pub fn f(arena: Region, gpa: *Alias, ally: Id, allocations: *Random, alloc_list: std.Random) !void {
        \\    _ = try arena.create(1);
        \\    _ = try gpa.create(1);
        \\    _ = try registry.put(ally, 1);
        \\    _ = try allocations.create(1);
        \\    _ = try registry.put(alloc_list, 1);
        \\}
    , &.{});
}

test "bounded-alloc treats a generic std type as unknown" {
    const copies = [_][:0]const u8{
        "const std = @import(\"std\");\npub fn f(memory: std.mem.Allocator, n: usize) !void {\n    const gpa: std.mem.Allocator = memory;\n    _ = try gpa.alloc(u8, n);\n}\n",
        "const std = @import(\"std\");\npub fn f(memory: std.mem.Allocator, n: usize) !void {\n    const gpa: std.meta.Child(*std.mem.Allocator) = memory;\n    _ = try gpa.alloc(u8, n);\n}\n",
        // The same type behind an alias.
        "const std = @import(\"std\"); const A = std.meta.Child(*std.mem.Allocator);\npub fn f(memory: std.mem.Allocator, n: usize) !void {\n    const gpa: A = memory;\n    _ = try gpa.alloc(u8, n);\n}\n",
    };
    for (copies) |text| {
        try expectFindings(text, &.{.{ .rule = .bounded_alloc, .line = 4, .subject = "alloc" }});
    }
    // Without a type to go by, a name unlike an allocator is not reported.
    try expectFindings(
        \\const std = @import("std");
        \\pub fn f(table: *std.AutoHashMapUnmanaged(u32, u32), list: std.ArrayList(u8)) !void {
        \\    _ = try table.create(1);
        \\    _ = try registry.put(list, 1);
        \\}
    , &.{});
}

test "bounded-alloc accepts each limit spelling and non-allocator calls" {
    const limits = [_][:0]const u8{
        "const MAX_N = 4;\npub fn f(gpa: Allocator) !void {\n    _ = try gpa.alloc(u8, MAX_N);\n}\n",
        "const items_max = 4;\npub fn f(gpa: Allocator) !void {\n    _ = try gpa.alloc(u8, items_max);\n}\n",
        "pub fn f(gpa: Allocator) !void {\n    _ = try gpa.alloc(u8, limits.max_items);\n}\n",
        "pub const Options = struct { queue_max_len: usize = 4 };\npub fn f(gpa: Allocator) !void {\n    _ = try gpa.alloc(u8, 4);\n}\n",
        "pub fn f(ring: *Ring) !void {\n    try ring.append(1);\n    _ = Ring.create(2);\n}\n",
    };
    for (limits) |text| try expectFindings(text, &.{});
    // A limit that exists only in a test does not bound the library.
    try expectFindings(
        \\pub fn f(gpa: Allocator) !void {
        \\    _ = try gpa.alloc(u8, 4);
        \\}
        \\test {
        \\    const MAX_N = 4;
        \\    _ = MAX_N;
        \\}
    , &.{.{ .rule = .bounded_alloc, .line = 2, .subject = "alloc" }});
}

test "no-env-flag reports project and feature names in every file" {
    const text: [:0]const u8 =
        \\const flag = "ACME_MODE";
        \\fn f(env_map: M) void {
        \\    _ = getenv("TOOL_TRACE");
        \\    _ = std.process.getEnvVarOwned(gpa, "WIDGET_X");
        \\    _ = hasEnvVar("HTTP2_ENABLED");
        \\    _ = getenv("APP_FEATURE_FAST");
        \\    _ = getenv("FEATURE_FAST");
        \\    _ = env_map.get("DEMO_LEVEL");
        \\    _ = getenv(flag);
        \\}
    ;
    const expected = [_]Expected{
        .{ .rule = .no_env_flag, .line = 3, .subject = "TOOL_TRACE" },
        .{ .rule = .no_env_flag, .line = 4, .subject = "WIDGET_X" },
        .{ .rule = .no_env_flag, .line = 5, .subject = "HTTP2_ENABLED" },
        .{ .rule = .no_env_flag, .line = 6, .subject = "APP_FEATURE_FAST" },
        .{ .rule = .no_env_flag, .line = 7, .subject = "FEATURE_FAST" },
        .{ .rule = .no_env_flag, .line = 8, .subject = "DEMO_LEVEL" },
        .{ .rule = .no_env_flag, .line = 9, .subject = "ACME_MODE" },
    };
    const options: Options = .{ .env_prefixes = test_env_prefixes, .project_env_prefix = "DEMO_" };
    try expectFindingsWith("src/a.zig", options, text, &expected);
    try expectFindingsWith("cmd/a.zig", options, text, &expected);
    // No prefix is forbidden unless the project asks for it.
    try expectFindingsWith("src/a.zig", .{}, text, expected[2..5]);
    // Only the exact name is allowed.
    var allowing = options;
    allowing.allowed_env = &.{ "TOOL_TRACE", "FEATURE", "DEMO_" };
    try expectFindingsWith("src/a.zig", allowing, text, expected[1..]);
}

test "no-env-flag resolves constants only where they are visible" {
    try expectFindings(
        \\fn a() void {
        \\    const flag = "TOOL_LOCAL";
        \\    log(flag);
        \\}
        \\fn b(flag: []const u8) void {
        \\    _ = getenv(flag);
        \\    {
        \\        const inner = "TOOL_INNER";
        \\        _ = getenv(inner);
        \\    }
        \\    {
        \\        const inner = "HOME";
        \\        _ = getenv(inner);
        \\    }
        \\}
        \\fn c() void {
        \\    const flag = "TOOL_OUTER";
        \\    if (on) {
        \\        _ = getenv(flag);
        \\    }
        \\    _ = getenv(late);
        \\}
        \\const late = "TOOL_LATE";
    , &.{
        .{ .rule = .no_env_flag, .line = 9, .subject = "TOOL_INNER" },
        .{ .rule = .no_env_flag, .line = 19, .subject = "TOOL_OUTER" },
        .{ .rule = .no_env_flag, .line = 21, .subject = "TOOL_LATE" },
    });
}

test "no-env-flag resolves container members through their container" {
    try expectFindings(
        \\const flag = "TOOL_TOP";
        \\const Self = @This();
        \\const names = struct {
        \\    const home = "HOME";
        \\    const deep = struct {
        \\        const trace = "TOOL_TRACE";
        \\    };
        \\};
        \\fn f(config: Config) void {
        \\    _ = getenv(names.deep.trace);
        \\    _ = getenv(Self.flag);
        \\    _ = getenv(names.home);
        \\    _ = getenv(names.trace);
        \\    _ = getenv(config.flag);
        \\    _ = getenv(trace);
        \\}
    , &.{
        .{ .rule = .no_env_flag, .line = 10, .subject = "TOOL_TRACE" },
        .{ .rule = .no_env_flag, .line = 11, .subject = "TOOL_TOP" },
    });
}

test "no-env-flag follows container aliases" {
    try expectFindings(
        \\const Keys = struct {
        \\    const flag = "FEATURE_FAST";
        \\    const home = "HOME";
        \\    const Deep = struct { const trace = "TOOL_TRACE"; };
        \\};
        \\const Names = Keys;
        \\const Again: type = Names;
        \\const Inner = Again.Deep;
        \\fn f() void {
        \\    _ = getenv(Keys.flag);
        \\    _ = getenv(Names.flag);
        \\    _ = getenv(Again.flag);
        \\    _ = getenv(Inner.trace);
        \\    _ = getenv(Names.home);
        \\    _ = getenv(Hidden.flag);
        \\}
        \\fn g() void {
        \\    const Hidden = Keys;
        \\    _ = Hidden;
        \\}
    , &.{
        .{ .rule = .no_env_flag, .line = 10, .subject = "FEATURE_FAST" },
        .{ .rule = .no_env_flag, .line = 11, .subject = "FEATURE_FAST" },
        .{ .rule = .no_env_flag, .line = 12, .subject = "FEATURE_FAST" },
        .{ .rule = .no_env_flag, .line = 13, .subject = "TOOL_TRACE" },
    });
}

test "no-env-flag ends on alias cycles and reports aliases past MAX_LOOKUPS" {
    // Direct, mutual, growing, and through a container member.
    try expectFindings(
        \\const Own = Own;
        \\const A = B;
        \\const B = A;
        \\const C = D.x;
        \\const D = C;
        \\const E = F.x;
        \\const F = struct { const x = E; };
        \\fn f() void {
        \\    _ = getenv(Own.flag);
        \\    _ = getenv(A.flag);
        \\    _ = getenv(C.flag);
        \\    _ = getenv(E.flag);
        \\}
    , &.{});

    const gpa = std.testing.allocator;
    // One lookup reads the literal, and each alias takes one more.
    for ([_]usize{ MAX_LOOKUPS - 1, MAX_LOOKUPS }) |links| {
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try text.writer.writeAll("const v = getenv(n0);\n");
        for (0..links) |i| try text.writer.print("const n{d} = n{d};\n", .{ i, i + 1 });
        try text.writer.print("const n{d} = \"TOOL_X\";\n", .{links});
        const source = try text.toOwnedSliceSentinel(0);
        defer gpa.free(source);
        try expectFindings(source, &.{if (links < MAX_LOOKUPS)
            .{ .rule = .no_env_flag, .line = 1, .subject = "TOOL_X" }
        else
            .{ .rule = .limit_exceeded, .line = 1, .subject = "n0" }});
    }
}

test "no-env-flag accepts platform variables, plain strings, and other lookups" {
    try expectFindings(
        \\fn f(headers: M) void {
        \\    _ = getenv("HOME");
        \\    _ = getenv("SSL_CERT_FILE");
        \\    _ = headers.get("TOOL_TRACE");
        \\    log("TOOL_TRACE");
        \\}
        \\fn getenv(name: []const u8) void {
        \\    log("FEATURE_X", name);
        \\}
    , &.{});
}

test "stateful-invariants reports cursors, state machines, and collections" {
    try expectFindings(
        \\const Ring = struct {
        \\    data: []u8,
        \\    head: usize = 0,
        \\    fn step(self: *Ring) void {
        \\        self.head = (self.head + 1) % self.data.len;
        \\    }
        \\};
        \\const List = struct {
        \\    rows: [4]u8,
        \\    row_count: usize = 0,
        \\    fn add(self: *List, row: u8) void {
        \\        self.rows[self.row_count] = row;
        \\        self.row_count += 1;
        \\    }
        \\};
        \\const Machine = struct {
        \\    phase: Phase,
        \\    deadline: u64,
        \\    fn go(m: *@This()) void {
        \\        m.phase = .done;
        \\    }
        \\};
        \\fn Table(T: type) type {
        \\    return struct {
        \\        const Self = @This();
        \\        rows: std.ArrayList(T),
        \\        live: usize,
        \\        fn add(self: *Self, row: T) void {
        \\            self.rows.appendAssumeCapacity(row);
        \\        }
        \\    };
        \\}
        \\const Gated = if (on) struct {
        \\    buffer: [4]u8,
        \\    len: usize,
        \\    fn add(self: *@This(), byte: u8) void {
        \\        self.buffer[self.len] = byte;
        \\        self.len += 1;
        \\    }
        \\} else struct {};
    , &.{
        .{ .rule = .stateful_invariants, .line = 1, .subject = "Ring" },
        .{ .rule = .stateful_invariants, .line = 8, .subject = "List" },
        .{ .rule = .stateful_invariants, .line = 16, .subject = "Machine" },
        .{ .rule = .stateful_invariants, .line = 24, .subject = "Table" },
        .{ .rule = .stateful_invariants, .line = 33, .subject = "Gated" },
    });
    try expectFindings(
        \\items: [4]u8,
        \\len: usize,
        \\const Self = @This();
        \\pub fn add(self: *Self) void {
        \\    self.len += 1;
        \\}
    , &.{.{ .rule = .stateful_invariants, .line = 1, .subject = "file struct" }});
}

test "stateful-invariants accepts data, views, resets, and structs with the method" {
    try expectFindings(
        \\const Options = struct { state: u8 = 0, names: []const []const u8, buffer: []u8, len: usize };
        \\const Named = struct {
        \\    path: [8]u8,
        \\    path_len: usize,
        \\    fn set(self: *Named, value: []const u8) void {
        \\        self.path_len = value.len;
        \\    }
        \\    fn deinit(self: *Named) void {
        \\        self.path_len -= 1;
        \\    }
        \\};
        \\const View = struct {
        \\    state: *const State,
        \\    cursor: usize = 0,
        \\    fn next(self: *View) void {
        \\        self.cursor += 1;
        \\    }
        \\};
        \\const Tally = struct {
        \\    buffer: [4]u8,
        \\    shed_count: usize = 0,
        \\    fn shed(self: *Tally) void {
        \\        self.shed_count += 1;
        \\        self.buffer[0] = 0;
        \\    }
        \\};
        \\const Wire = extern struct {
        \\    data: [4]u8,
        \\    len: usize,
        \\    fn add(self: *Wire) void {
        \\        self.len += 1;
        \\    }
        \\};
        \\const Checked = struct {
        \\    data: [4]u8,
        \\    len: usize,
        \\    fn add(self: *Checked) void {
        \\        self.len += 1;
        \\    }
        \\    fn assertInvariants(self: *const Checked) void {
        \\        _ = self;
        \\    }
        \\};
        \\test {
        \\    const Local = struct {
        \\        data: [4]u8,
        \\        len: usize,
        \\        fn add(self: *@This()) void {
        \\            self.len += 1;
        \\        }
        \\    };
        \\    _ = Local;
        \\}
    , &.{});
}

test "no-em-dash reports every occurrence with its column, in every file" {
    const gpa = std.testing.allocator;
    var report = try Report.init(gpa);
    defer report.deinit(gpa);
    const text = "// a - b\n// c \u{2014} d\u{2014}\nconst s = \"\\u{2014} \u{2013}\";\n";
    try checkSource(gpa, .{ .path = "tests/a.zig", .text = text }, .{}, &report);
    try std.testing.expectEqual(2, report.count(.no_em_dash));
    try std.testing.expectEqual(2, report.total());
    try std.testing.expectEqual(2, report.diagnostics()[0].line);
    try std.testing.expectEqual(6, report.diagnostics()[0].column);
    try std.testing.expectEqual(11, report.diagnostics()[1].column);
}

test "each rule can be switched off" {
    const text = "const std = @import(\"std\"); // \u{2014}\n" ++
        "pub fn f(gpa: Allocator) !void {\n    std.process.exit(1);\n    _ = try gpa.alloc(u8, 1);\n    _ = getenv(\"TOOL_X\");\n}\n" ++
        "const S = struct {\n    state: u8,\n    n: u8,\n    fn f(self: *S) void {\n        self.state = 1;\n    }\n};\n" ++
        "const dead = @import(\"dead.zig\");\nconst open = std.DynLib.open;\nconst lib = open(\"x\");\n";
    const all = [_]Expected{
        .{ .rule = .no_em_dash, .line = 1 },
        .{ .rule = .no_direct_io, .line = 3, .subject = "std.process.exit" },
        .{ .rule = .bounded_alloc, .line = 4, .subject = "alloc" },
        .{ .rule = .no_env_flag, .line = 5, .subject = "TOOL_X" },
        .{ .rule = .stateful_invariants, .line = 7, .subject = "S" },
        .{ .rule = .unused_import, .line = 14, .subject = "dead" },
        .{ .rule = .undeclared_authority, .line = 16, .subject = "std.DynLib.open" },
    };
    try expectFindings(text, &all);
    inline for (@typeInfo(RuleSet).@"struct".field_names) |name| {
        var options: Options = .{ .env_prefixes = test_env_prefixes };
        @field(options.rules, name) = false;
        var expected: [all.len - 1]Expected = undefined;
        var len: usize = 0;
        for (all) |item| {
            if (std.mem.eql(u8, @tagName(item.rule), name)) continue;
            expected[len] = item;
            len += 1;
        }
        try expectFindingsWith("src/lib.zig", options, text, &expected);
    }
}

fn repeat(comptime text: []const u8, comptime times: usize) *const [text.len * times]u8 {
    const copies: [times][text.len]u8 = comptime @splat(text[0..text.len].*);
    return comptime @ptrCast(&copies);
}

test "unused-import reports bindings that nothing refers to" {
    try expectFindings(
        \\const std = @import("std");
        \\const dead = @import("dead.zig");
        \\const via = @import("via.zig");
        \\const Alias = via.Thing;
        \\const Further = Alias;
        \\const Member = @import("member.zig").Member;
        \\const @"quoted" = (@import("quoted.zig"));
        \\// dead via "dead"
        \\pub const Outer = struct {
        \\    const inner = @import("inner.zig");
        \\    dead: u32,
        \\    pub fn f(self: Outer) u32 {
        \\        const via_field = self.dead + self.via;
        \\        return std.math.sqrt(via_field) + @backingInt(E.x);
        \\    }
        \\};
        \\const E = enum { x };
        \\fn inner() void {}
    , &.{
        .{ .rule = .unused_import, .line = 2, .subject = "dead" },
        .{ .rule = .unused_import, .line = 3, .subject = "via" },
        .{ .rule = .unused_import, .line = 6, .subject = "Member" },
        .{ .rule = .unused_import, .line = 7, .subject = "quoted" },
        .{ .rule = .unused_import, .line = 10, .subject = "inner" },
    });
    // Entry points are production code; test files are not.
    const text = "const dead = @import(\"dead.zig\");\n";
    const finding = [_]Expected{.{ .rule = .unused_import, .line = 1, .subject = "dead" }};
    try expectFindingsWith("cmd/app/main.zig", .{}, text, &finding);
    try expectFindingsWith("src/cli.zig", .{ .exempt_paths = &.{"src/cli.zig"} }, text, &finding);
    for ([_][]const u8{ "tests/live.zig", "src/pool_test.zig", "src/tests.zig" }) |path| {
        try expectFindingsWith(path, .{}, text, &.{});
    }
}

test "unused-import accepts every way of using a binding" {
    try expectFindings(
        \\const std = @import("std");
        \\const kept = @import("kept.zig");
        \\const in_test = @import("in_test.zig");
        \\const helper_only = @import("helper_only.zig");
        \\const chained = @import("chained.zig");
        \\const reflected = @import("reflected.zig");
        \\const LEN = @import("limits.zig").LEN;
        \\const END = @import("limits.zig").END;
        \\const @"odd name" = @import("odd.zig");
        \\pub const exported = @import("exported.zig");
        \\pub const Reexport = middle.Thing;
        \\const middle = chained.middle;
        \\const Pointee = @import("pointee.zig");
        \\const Item = @import("item.zig").Item;
        \\pub const Aligned = *align(4) const Over;
        \\const Over = @import("over.zig").Over;
        \\pub fn g(a: *const Pointee.T, b: []const Item) void {
        \\    _ = .{ a, b };
        \\}
        \\const names = struct {
        \\    const nested = @import("nested.zig");
        \\};
        \\const File = @This();
        \\const through_self = @import("through_self.zig");
        \\comptime {
        \\    _ = kept;
        \\    _ = @field(File, "reflected");
        \\    _ = File.through_self;
        \\}
        \\pub fn f(x: [LEN:0]u8, y: []u8) void {
        \\    _ = names.nested.go(x, y[0..END :0]);
        \\    _ = @"odd name".go();
        \\}
        \\fn onlyTests() void {
        \\    helper_only.go();
        \\}
        \\test {
        \\    _ = in_test;
        \\    onlyTests();
        \\    std.testing.refAllDecls(names);
        \\}
    , &.{});
    // Only the container that references all of its declarations is covered.
    try expectFindings(
        \\const std = @import("std");
        \\const a = @import("a.zig");
        \\const S = struct {
        \\    const b = @import("b.zig");
        \\};
        \\comptime {
        \\    std.testing.refAllDecls(@This());
        \\}
    , &.{.{ .rule = .unused_import, .line = 4, .subject = "b" }});
}

test "unused-import treats a name in a string as a use only in a field lookup" {
    try expectFindings(
        \\const dead = @import("dead.zig");
        \\const probed = @import("probed.zig");
        \\const looked_up = @import("looked_up.zig");
        \\const nested = @import("nested.zig");
        \\const trailing = @import("trailing.zig");
        \\const either = @import("either.zig");
        \\const S = struct {
        \\    const looked_up = @import("other.zig");
        \\    const either = @import("either.zig");
        \\};
        \\pub fn f(x: anytype, c: bool) void {
        \\    log(1, "dead");
        \\    _ = @field(x, log((1), "dead"));
        \\    _ = @hasDecl(@This(), "probed");
        \\    _ = @field(@This(), "looked_up");
        \\    _ = @field(@field(x, "y"), "nested");
        \\    _ = @field(
        \\        x,
        \\        "trailing",
        \\    );
        \\    _ = @field(if (c) x else S, "either");
        \\}
        \\fn log(a: u8, b: []const u8) void {
        \\    _ = .{ a, b };
        \\}
    , &.{
        .{ .rule = .unused_import, .line = 1, .subject = "dead" },
        .{ .rule = .unused_import, .line = 2, .subject = "probed" },
        .{ .rule = .unused_import, .line = 8, .subject = "looked_up" },
    });
}

test "unused-import credits a qualified use to the container it names" {
    try expectFindings(
        \\const dep = @import("root.zig");
        \\pub const A = struct {
        \\    const dep = @import("a.zig");
        \\};
        \\pub const B = struct {
        \\    const dep = @import("b.zig");
        \\};
        \\pub const x = A.dep.x;
    , &.{
        .{ .rule = .unused_import, .line = 1, .subject = "dep" },
        .{ .rule = .unused_import, .line = 6, .subject = "dep" },
    });
    // Aliases, nested paths, and every spelling of the own container.
    try expectFindings(
        \\const dep = @import("0.zig");
        \\pub const Outer = struct {
        \\    const dep = @import("1.zig");
        \\    const inner = struct {
        \\        const dep = @import("2.zig");
        \\    };
        \\    pub const Unused = struct {
        \\        const dep = @import("3.zig");
        \\    };
        \\    pub fn f() void {
        \\        const Self = @This();
        \\        _ = Self.dep;
        \\    }
        \\};
        \\const Alias = Outer.inner;
        \\pub const x = Alias.dep.x;
        \\pub const Own = extern struct {
        \\    const dep = @import("4.zig");
        \\    const pair = struct {
        \\        const dep = @import("5.zig");
        \\    };
        \\    pub fn f() void {
        \\        if (true) {
        \\            _ = @This().pair.dep;
        \\        }
        \\    }
        \\};
        \\comptime {
        \\    _ = @This().dep;
        \\}
    , &.{
        .{ .rule = .unused_import, .line = 8, .subject = "dep" },
        .{ .rule = .unused_import, .line = 18, .subject = "dep" },
    });
    // What a receiver stands for may be unknown, and then nothing is reported.
    try expectFindings(
        \\fn Generic(comptime T: type) type {
        \\    return struct {
        \\        const dep = @import("a.zig");
        \\        item: T,
        \\    };
        \\}
        \\const Bytes = Generic(u8);
        \\pub const x = Bytes.dep.x;
        \\const S = struct {
        \\    const via = @import("b.zig");
        \\};
        \\pub fn f(comptime T: type) void {
        \\    _ = T.via;
        \\}
        \\const Itself = @import("lib.zig");
        \\const reached = @import("c.zig");
        \\pub const y = Itself.reached;
    , &.{});
}

test "unused-import ignores members of unrelated namespaces with the same name" {
    try expectFindings(
        \\const std = @import("std");
        \\pub const Holder = struct {
        \\    const foo = @import("foo.zig");
        \\    const path = @import("path.zig");
        \\};
        \\const bar = struct {
        \\    pub const foo = 1;
        \\};
        \\const Other = @import("other.zig");
        \\const Dir = std.fs;
        \\pub const User = struct {
        \\    pub const a = bar.foo;
        \\    pub const b = Other.foo;
        \\    pub const c = Other.Deep.foo;
        \\    pub const d = Dir.path.sep;
        \\    pub const e = @This().foo;
        \\    pub const foo = 2;
        \\};
    , &.{
        .{ .rule = .unused_import, .line = 3, .subject = "foo" },
        .{ .rule = .unused_import, .line = 4, .subject = "path" },
    });
}

test "undeclared-authority reports each kind of access through aliases" {
    try expectFindings(
        \\const std = @import("std");
        \\const T = std.Thread;
        \\const Alias = T;
        \\const libc = std.c;
        \\extern "c" fn getpid() c_int;
        \\pub extern var environ: [*:null]?[*:0]u8;
        \\pub fn f() !void {
        \\    const go = Alias.spawn;
        \\    _ = try go(.{}, f, .{});
        \\    _ = libc.fork();
        \\    _ = libc.clock_gettime(.REALTIME, undefined);
        \\    _ = libc.getrandom(undefined, 0, 0);
        \\    _ = libc.socket(0, 0, 0);
        \\    _ = libc.open("x", .{});
        \\    _ = libc.malloc(1);
        \\    _ = libc.syscall(1);
        \\    _ = try std.DynLib.open("x");
        \\    _ = std.heap.brk_allocator;
        \\    _ = std.time.milliTimestamp();
        \\    _ = @extern(*const fn () void, .{ .name = "g" });
        \\}
    , &.{
        .{ .rule = .undeclared_authority, .line = 5, .subject = "extern \"c\" fn getpid" },
        .{ .rule = .undeclared_authority, .line = 6, .subject = "extern var environ" },
        .{ .rule = .undeclared_authority, .line = 9, .subject = "std.Thread.spawn" },
        .{ .rule = .undeclared_authority, .line = 10, .subject = "std.c.fork" },
        .{ .rule = .undeclared_authority, .line = 11, .subject = "std.c.clock_gettime" },
        .{ .rule = .undeclared_authority, .line = 12, .subject = "std.c.getrandom" },
        .{ .rule = .undeclared_authority, .line = 13, .subject = "std.c.socket" },
        .{ .rule = .undeclared_authority, .line = 14, .subject = "std.c.open" },
        .{ .rule = .undeclared_authority, .line = 15, .subject = "std.c.malloc" },
        .{ .rule = .undeclared_authority, .line = 16, .subject = "std.c.syscall" },
        .{ .rule = .undeclared_authority, .line = 17, .subject = "std.DynLib.open" },
        .{ .rule = .undeclared_authority, .line = 18, .subject = "std.heap.brk_allocator" },
        .{ .rule = .undeclared_authority, .line = 19, .subject = "std.time.milliTimestamp" },
        .{ .rule = .undeclared_authority, .line = 20, .subject = "@extern" },
    });
}

test "quoting, containers, and passing a namespace do not hide an access" {
    try expectFindings(
        \\const std = @import("std");
        \\const Sys = struct {
        \\    const p = std.posix;
        \\    fn close() void {
        \\        @This().p.close(2);
        \\    }
        \\};
        \\pub const os = std.os;
        \\pub fn f(q: Q) void {
        \\    Sys.p.close(1);
        \\    q.p.close(1);
        \\    std.@"posix".close(3);
        \\    @field(std.posix, "close")(4);
        \\    @field(std, "posix").close(5);
        \\    helper(std.c);
        \\    (std).posix.close(6);
        \\    _ = std;
        \\    const net = if (q.x) std.net else Fake;
        \\    net.dial();
        \\    if (@hasDecl(std.c, "fork")) Sys.close();
        \\}
    , &.{
        .{ .rule = .no_direct_io, .line = 5, .subject = "std.posix.close" },
        .{ .rule = .undeclared_authority, .line = 8, .subject = "std.os" },
        .{ .rule = .no_direct_io, .line = 10, .subject = "std.posix.close" },
        .{ .rule = .no_direct_io, .line = 12, .subject = "std.posix.close" },
        .{ .rule = .undeclared_authority, .line = 13, .subject = "std.posix" },
        .{ .rule = .undeclared_authority, .line = 14, .subject = "std" },
        .{ .rule = .undeclared_authority, .line = 15, .subject = "std.c" },
        .{ .rule = .undeclared_authority, .line = 16, .subject = "std" },
        .{ .rule = .no_direct_io, .line = 18, .subject = "std.net" },
    });
}

test "undeclared-authority accepts types, tests, and exempt files" {
    try expectFindings(
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\pub const Header = extern struct { a: u32 };
        \\pub const Bits = packed struct(u8) { b: u8 };
        \\worker: std.Thread,
        \\id: std.Thread.Id,
        \\owner: std.c.pid_t,
        \\pub const family = std.c.AF.INET;
        \\pub fn f(gpa: Allocator, io: std.Io, random: std.Random) std.Io.Timestamp {
        \\    var arena = std.heap.ArenaAllocator.init(gpa);
        \\    defer arena.deinit();
        \\    _ = random;
        \\    return std.Io.Clock.awake.now(io);
        \\}
        \\fn helper() void {
        \\    _ = std.c.fork();
        \\}
        \\test {
        \\    _ = try std.Thread.spawn(.{}, helper, .{});
        \\    _ = @extern(*u8, .{ .name = "x" });
        \\}
    , &.{});
    const text = "extern \"c\" fn fork() c_int;\npub fn f() void {\n    @import(\"std\").Thread.yield();\n}\n";
    try expectFindingsWith("cmd/app/main.zig", .{}, text, &.{});
    try expectFindingsWith("src/host.zig", .{ .exempt_paths = &.{"src/host.zig"} }, text, &.{});
}

test "unusable input is an error, never a silent pass" {
    try expectFindings("const = ;\n", &.{
        .{ .rule = .parse_error, .line = 1, .subject = "expected_token" },
    });
    try expectFindings("", &.{});
    const inputs = [_][:0]const u8{
        "const a = " ++ repeat("(", 300) ++ "1" ++ repeat(")", 300) ++ ";",
        "const a = " ++ repeat("!", 300) ++ "true;",
        "fn f() void { " ++ repeat("return ", 300) ++ "; }",
        "fn f() void { " ++ repeat("if (a) { b(); } else ", 1100) ++ "{} }",
    };
    for (inputs) |text| try expectFindings(text, &.{.{ .rule = .limit_exceeded, .line = 1 }});

    const gpa = std.testing.allocator;
    const large = try gpa.allocSentinel(u8, MAX_SOURCE_BYTES + 1, 0);
    defer gpa.free(large);
    @memset(large, ' ');
    try expectFindings(large, &.{.{ .rule = .limit_exceeded, .line = 1 }});
}

test "independent statements do not add up to a branch chain" {
    const statements = [_][]const u8{
        repeat("if (a) { b(); } ", MAX_CHAINED + 1),
        repeat("if (a) { b(); } else { c(); } ", MAX_CHAINED + 1),
        repeat("for (a) |x| { b(x); } ", MAX_CHAINED + 1),
        repeat("while (a) { b(); } ", MAX_CHAINED + 1),
        repeat("l: while (a) { break :l; } ", MAX_CHAINED + 1),
        repeat("inline for (a) |x| { b(x); } ", MAX_CHAINED + 1),
    };
    const gpa = std.testing.allocator;
    for (statements) |body| {
        const text = try std.mem.concatWithSentinel(gpa, u8, &.{ "fn f() void { ", body, "}" }, 0);
        defer gpa.free(text);
        try expectFindings(text, &.{});
        // A real chain after them is still caught.
        const chain = comptime repeat("if (a) { b(); } else ", MAX_CHAINED);
        const chained = try std.mem.concatWithSentinel(gpa, u8, &.{ "fn f() void { ", body, chain, "{} }" }, 0);
        defer gpa.free(chained);
        try expectFindings(chained, &.{.{ .rule = .limit_exceeded, .line = 1 }});
    }
}

test "a full report keeps counting and says so" {
    const gpa = std.testing.allocator;
    var report = try Report.init(gpa);
    defer report.deinit(gpa);
    const text = try gpa.allocSentinel(u8, 3 * (MAX_DIAGNOSTICS + 5), 0);
    defer gpa.free(text);
    for (0..MAX_DIAGNOSTICS + 5) |i| @memcpy(text[i * 3 ..][0..3], "\u{2014}");
    try checkSource(gpa, .{ .path = "a.zig", .text = text }, .{}, &report);
    try std.testing.expectEqual(MAX_DIAGNOSTICS + 5, report.count(.no_em_dash));
    try std.testing.expectEqual(MAX_DIAGNOSTICS, report.diagnostics().len);
    // The bytes are not valid Zig either, and that finding is counted too.
    try std.testing.expectEqual(6, report.dropped());
    try std.testing.expect(report.hasErrors());
}

test "every allocation failure is returned without a leak" {
    const Case = struct {
        fn run(gpa: Allocator, report: *Report) !void {
            const text = "const std = @import(\"std\");\nfn f() void {}\ntest { f(); }\n";
            try checkSource(gpa, .{ .path = "src/a.zig", .text = text }, .{}, report);
        }
    };
    var report = try Report.init(std.testing.allocator);
    defer report.deinit(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{&report});
}

test "text and JSON output" {
    const gpa = std.testing.allocator;
    var report = try Report.init(gpa);
    defer report.deinit(gpa);
    const text = "pub fn f() void {\n    @import(\"std\").process.exit(1);\n}\n";
    try checkSource(gpa, .{ .path = "src/\"a\".zig", .text = text }, .{}, &report);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try report.writeText(&out.writer);
    try std.testing.expectEqualStrings(
        \\src/"a".zig:2:5: [no-direct-io] direct OS or std I/O in library code; inject it from an entry point: std.process.exit
        \\static-check: 1 files, 1 errors, 0 warnings
        \\  no-direct-io: 1
        \\
    , out.written());

    out.clearRetainingCapacity();
    try report.writeJson(&out.writer);
    const parsed = try std.json.parseFromSlice(struct {
        files: usize,
        errors: usize,
        diagnostics: []const struct { file: []const u8, line: u32, rule: []const u8, severity: []const u8 },
    }, gpa, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(1, parsed.value.errors);
    try std.testing.expectEqualStrings("src/\"a\".zig", parsed.value.diagnostics[0].file);
    try std.testing.expectEqualStrings("error", parsed.value.diagnostics[0].severity);
}

test "std paths are found through aliases, and other members of the same namespace are not" {
    const gpa = std.testing.allocator;
    const paths = [_][]const u8{ "std.http.Client", "std.http.Server" };
    const Case = struct { text: [:0]const u8, lines: []const u32 };
    for ([_]Case{
        .{ .text = "const std = @import(\"std\");\nvar c: std.http.Client = undefined;", .lines = &.{2} },
        .{ .text = "const h = @import(\"std\").http;\nvar c: h.Client = undefined;", .lines = &.{2} },
        .{ .text = "const Late = h.Client;\nconst h = std.http;\nconst std = @import(\"std\");\nvar c: Late = undefined;", .lines = &.{ 1, 4 } },
        .{ .text = "const std = @import(\"std\");\nconst Request = std.http.Server.Request;\ntest {\n    _ = Request;\n}", .lines = &.{ 2, 4 } },
        .{ .text = "const Net = struct {\n    const http = @import(\"std\").http;\n};\nvar s: Net.http.Server = undefined;", .lines = &.{4} },
        .{ .text = "const std = @import(\"std\");\nconst s: std.http.Status = .ok;\nconst m: std.http.Method = .GET;", .lines = &.{} },
        .{ .text = "const std = @import(\"mine\");\n// std.http.Client\nconst t = \"std.http.Client\";\nvar c: std.http.Client = undefined;", .lines = &.{} },
        .{ .text = "const std = @import(\"std\");\nconst Client = std.http.Client;\nconst Mine = struct { Client: u8 };", .lines = &.{2} },
    }) |case| {
        var matches: std.ArrayList(StdPathMatch) = .empty;
        defer matches.deinit(gpa);
        try std.testing.expectEqual(null, try findStdPaths(gpa, case.text, &paths, &matches));
        errdefer std.debug.print("in: {s}\n", .{case.text});
        try std.testing.expectEqual(case.lines.len, matches.items.len);
        for (case.lines, matches.items) |line, match| try std.testing.expectEqual(line, match.line);
    }
    var matches: std.ArrayList(StdPathMatch) = .empty;
    defer matches.deinit(gpa);
    try std.testing.expectEqual(1, (try findStdPaths(gpa, "const = ;", &paths, &matches)).?.line);
}

test "project prefix comes from the package manifest" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("JIG_", projectEnvPrefix(".{ .version = \"1\", .name = .jig }", &buffer).?);
    try std.testing.expectEqual(null, projectEnvPrefix(".{ .version = \"1\" }", &buffer));
    try std.testing.expectEqual(null, projectEnvPrefix(".{ .name = .much_too_long_for_it }", &buffer));
}
