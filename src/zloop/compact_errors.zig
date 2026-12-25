//! Groups Zig compiler errors by cause and renders them compactly.
//!
//! Input is the text printed by `zig build --error-style minimal
//! --multiline-errors newline --summary none`, or an error bundle rendered to
//! the same layout. A cause is the error text plus the symbol under the caret,
//! so its fingerprint survives edits that only move lines.
//!
//! `parseJsonCompact` also accepts `--error-format=json-compact` records, which
//! some compilers print. They are already grouped, and fill the same report.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const protocol = @import("protocol.zig");

pub const MAX_CAUSES: usize = 32;
pub const MAX_LOCATIONS: usize = 20;
/// Distinct errors that keep their full text for `zloop show`.
pub const MAX_ERRORS: usize = 1024;
pub const MAX_MESSAGE_BYTES: usize = 200;
pub const MAX_SYMBOL_BYTES: usize = 64;
pub const MAX_COMPACT_BYTES: usize = 16 * 1024;
pub const MAX_JSON_BYTES: usize = 128 * 1024;
pub const MAX_DETAIL_BYTES: usize = 64 * 1024;
/// `loadDetail` accepts only files that are smaller than this.
const MAX_DETAIL_FILE_BYTES: usize = 2 * MAX_DETAIL_BYTES;
/// Covers the header line and both truncation notes of a detail file.
const DETAIL_OVERHEAD_BYTES: usize = 256;
const MAX_DETAIL_MESSAGE_BYTES: usize = MAX_DETAIL_FILE_BYTES - MAX_DETAIL_BYTES - DETAIL_OVERHEAD_BYTES;
/// Distinct positions that are recognized when they are reported again.
pub const MAX_SEEN: usize = 12 * 1024;
/// Larger than `MAX_SEEN`, so that every search ends at an empty slot.
const SEEN_SLOTS: usize = 16 * 1024;
/// Lines after the error line in which the caret line is searched.
const MAX_CARET_LINES: usize = 8;
pub const ID_BYTES: usize = 8;

pub const Location = struct {
    path: []const u8,
    /// Zero means that the error names no position.
    line: u32,
    column: u32,
};

pub const Cause = struct {
    fp: u64,
    message: []const u8,
    symbol: []const u8,
    /// All errors with this cause, including those without a stored location.
    count: u32,
    locations_buffer: [MAX_LOCATIONS]Location,
    locations_len: u32,

    pub fn locations(cause: *const Cause) []const Location {
        return cause.locations_buffer[0..cause.locations_len];
    }

    pub fn omitted(cause: *const Cause) u32 {
        return cause.count - cause.locations_len;
    }

    pub fn id(cause: *const Cause) [ID_BYTES]u8 {
        return idFromFingerprint(cause.fp);
    }
};

/// Borrows from the text passed to `parse`.
pub const Report = struct {
    causes_buffer: [MAX_CAUSES]Cause,
    causes_len: u32,
    /// The text block of each error and the cause it belongs to.
    blocks: [MAX_ERRORS]Block,
    blocks_len: u32,
    errors: u32,
    /// Errors whose cause did not fit in `causes_buffer`.
    uncategorized: u32,
    /// Hash set of the positions of all causes. Zero marks an empty slot.
    seen: [SEEN_SLOTS]u64,
    seen_len: u32,

    pub const Block = struct { cause: u32, text: []const u8 };

    pub const empty: Report = .{
        .causes_buffer = undefined,
        .causes_len = 0,
        .blocks = undefined,
        .blocks_len = 0,
        .errors = 0,
        .uncategorized = 0,
        .seen = undefined,
        .seen_len = 0,
    };

    pub fn causes(report: *const Report) []const Cause {
        return report.causes_buffer[0..report.causes_len];
    }

    /// Independent of the order in which errors were reported.
    pub fn fingerprint(report: *const Report) u64 {
        if (report.causes_len == 0) return 0;
        var sum: u64 = 0;
        for (report.causes()) |*cause| sum +%= cause.fp;
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, sum, .little);
        return std.hash.Fnv1a_64.hash(&buf);
    }
};

/// The report is large, so the caller owns the memory and it is filled in place.
pub fn parse(report: *Report, text: []const u8) void {
    reset(report);
    parseText(report, text);
    ensureNotEmpty(report, text);
}

fn reset(report: *Report) void {
    report.* = .empty;
    @memset(&report.seen, 0);
}

fn parseText(report: *Report, text: []const u8) void {
    var offset: usize = 0;
    var pending: ?Header = null;
    var pending_start: usize = 0;
    while (offset < text.len) {
        const line_end = std.mem.findScalarPos(u8, text, offset, '\n') orelse text.len;
        const line = trimCarriageReturn(text[offset..line_end]);
        if (parseHeader(line)) |header| {
            if (pending) |p| addError(report, p, text[pending_start..offset]);
            pending = header;
            pending_start = offset;
        }
        offset = line_end + 1;
    }
    if (pending) |p| addError(report, p, text[pending_start..]);
}

/// A failure must never look empty, even if its output is unfamiliar.
fn ensureNotEmpty(report: *Report, text: []const u8) void {
    if (report.errors != 0) return;
    const line = firstNonEmptyLine(text);
    const message = if (line.len == 0) "build failed without diagnostics" else line;
    addError(report, .{ .location = null, .message = message }, text);
}

/// One line of `--error-format=json-compact` output. Unknown fields are ignored.
const JsonErrors = struct {
    errors: []const Record,
    /// Causes that the compiler left out.
    omitted: u32 = 0,

    const Record = struct {
        file: []const u8,
        line: u32,
        col: u32,
        cause: []const u8,
        code: []const u8 = "",
        expected: ?[]const u8 = null,
        actual: ?[]const u8 = null,
        /// Every position of the cause, usually including `line` and `col`.
        locs: []const [2]u32 = &.{},
        /// Positions that the compiler left out of `locs`.
        omitted: u32 = 0,
        notes: u32 = 0,
        decl: ?[2]u32 = null,
    };
};

const JsonLine = union(enum) { text, malformed, errors: JsonErrors };

/// `terminated` tells whether a line break followed `line`.
fn parseJsonLine(arena: Allocator, line: []const u8, terminated: bool) Allocator.Error!JsonLine {
    if (!std.mem.startsWith(u8, line, "{")) return .text;
    if (std.mem.find(u8, line, "\"errors\"") == null)
        return if (try isCutOff(arena, line, terminated)) .malformed else .text;
    const errors = std.json.parseFromSliceLeaky(JsonErrors, arena, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .malformed,
    };
    return .{ .errors = errors };
}

/// Whether `line`, which starts with a brace, is JSON that ends too early to
/// show the complete `errors` key. Programs may print other JSON over several
/// lines, so before a line break only the start of that key counts, unless the
/// break is at a place where JSON allows one.
fn isCutOff(arena: Allocator, line: []const u8, terminated: bool) Allocator.Error!bool {
    const key = "{\"errors";
    const named = std.mem.startsWith(u8, line, key) or (line.len > 1 and std.mem.startsWith(u8, key, line));
    if (terminated and !named) return false;
    // With its line break, a line that ends inside a string is a syntax error.
    const input = if (terminated) try std.mem.concat(arena, u8, &.{ line, "\n" }) else line;
    defer if (terminated) arena.free(input);
    var scanner: std.json.Scanner = .initCompleteInput(arena, input);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnexpectedEndOfInput => return !terminated,
            // Other output can follow the fragment on the same line.
            error.SyntaxError => return named,
            error.BufferUnderrun => unreachable,
        };
        if (token == .end_of_document) return false;
    }
}

/// Like `parse`, for output that may contain lines of JSON diagnostics between
/// other text. A broken line is reported as an error with its raw text. The
/// report borrows from `text` and `arena`.
pub fn parseJsonCompact(arena: Allocator, report: *Report, text: []const u8) Allocator.Error!void {
    reset(report);
    var offset: usize = 0;
    var text_start: usize = 0;
    while (offset < text.len) {
        const line_end = std.mem.findScalarPos(u8, text, offset, '\n') orelse text.len;
        const line = trimCarriageReturn(text[offset..line_end]);
        const parsed = try parseJsonLine(arena, line, line_end < text.len);
        if (parsed != .text) {
            parseText(report, text[text_start..offset]);
            text_start = @min(line_end + 1, text.len);
        }
        switch (parsed) {
            .text => {},
            .malformed => addError(report, .{ .location = null, .message = line }, line),
            .errors => |errors| try addJsonErrors(arena, report, errors),
        }
        offset = line_end + 1;
    }
    parseText(report, text[text_start..]);
    ensureNotEmpty(report, text);
}

/// Whether `text` contains JSON diagnostics, readable or not, even if only the
/// start of one is left.
pub fn reportsErrors(arena: Allocator, text: []const u8) Allocator.Error!bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| switch (try parseJsonLine(arena, trimCarriageReturn(line), lines.index != null)) {
        .text => {},
        .malformed => return true,
        .errors => |errors| if (errors.errors.len != 0 or errors.omitted != 0) return true,
    };
    return false;
}

fn addJsonErrors(arena: Allocator, report: *Report, errors: JsonErrors) Allocator.Error!void {
    var any_new = false;
    for (errors.errors) |*record| {
        if (try addJsonRecord(arena, report, record)) any_new = true;
    }
    // Two compile steps over the same file report the same omissions twice.
    if (any_new or errors.errors.len == 0) {
        report.errors +|= errors.omitted;
        report.uncategorized +|= errors.omitted;
    }
}

/// Returns false if every position was already reported.
fn addJsonRecord(arena: Allocator, report: *Report, record: *const JsonErrors.Record) Allocator.Error!bool {
    const path = try printable(arena, record.file);
    const message = try jsonMessage(arena, record);
    const fp = jsonFingerprint(message, record);
    const first: Location = .{ .path = path, .line = record.line, .column = record.col };
    // Only the first new position carries the details of the whole record.
    var block = try jsonBlock(arena, record, first, message);
    var any_new = false;
    if (addOccurrence(report, fp, message, "", if (path.len == 0) null else first, block)) {
        any_new = true;
        block = "";
    }
    if (path.len != 0) for (record.locs) |loc| {
        const location: Location = .{ .path = path, .line = loc[0], .column = loc[1] };
        if (!addOccurrence(report, fp, message, "", location, block)) continue;
        any_new = true;
        block = "";
    };
    if (any_new) {
        report.errors +|= record.omitted;
        if (findCause(report, fp)) |index| {
            report.causes_buffer[index].count +|= record.omitted;
        } else {
            report.uncategorized +|= record.omitted;
        }
    }
    return any_new;
}

/// Keeps records apart that differ only in a value, even if the message reads
/// the same.
fn jsonFingerprint(message: []const u8, record: *const JsonErrors.Record) u64 {
    var h = std.hash.Fnv1a_64.init();
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, causeFingerprint(message, record.code), .little);
    h.update(&buf);
    for ([_]?[]const u8{ record.expected, record.actual }, "ea") |maybe_value, tag| {
        const value = maybe_value orelse continue;
        std.mem.writeInt(u64, &buf, causeFingerprint(value, ""), .little);
        h.update(&.{tag});
        h.update(&buf);
    }
    return h.final();
}

/// The cause, with the expected and actual values unless it states them.
fn jsonMessage(arena: Allocator, record: *const JsonErrors.Record) Allocator.Error![]const u8 {
    const cause = if (record.cause.len == 0) "error without a message" else record.cause;
    const expected = unstated(cause, "expected ", record.expected);
    const actual = unstated(cause, "found ", record.actual);
    const message = if (expected != null and actual != null)
        try arena.print("{s} (expected {s}, found {s})", .{ cause, expected.?, actual.? })
    else if (expected) |value|
        try arena.print("{s} (expected {s})", .{ cause, value })
    else if (actual) |value|
        try arena.print("{s} (found {s})", .{ cause, value })
    else
        cause;
    return printable(arena, message);
}

/// Returns `value` unless `cause` has all of it right after `label`, as in
/// "expected 2 argument(s)" or "found type 'u32'".
fn unstated(cause: []const u8, label: []const u8, maybe_value: ?[]const u8) ?[]const u8 {
    const value = maybe_value orelse return null;
    if (value.len == 0) return null;
    var offset: usize = 0;
    while (std.mem.findPos(u8, cause, offset, label)) |at| {
        offset = at + label.len;
        var rest = cause[offset..];
        rest = std.mem.cutPrefix(u8, rest, "type ") orelse rest;
        const quoted = std.mem.startsWith(u8, rest, "'");
        if (quoted) rest = rest[1..];
        const after = std.mem.cutPrefix(u8, rest, value) orelse continue;
        if (quoted) {
            if (std.mem.startsWith(u8, after, "'")) return null;
        } else if (after.len == 0 or std.mem.findScalar(u8, " ,;)", after[0]) != null) return null;
    }
    return value;
}

/// The text behind `zloop show`.
fn jsonBlock(arena: Allocator, record: *const JsonErrors.Record, first: Location, message: []const u8) Allocator.Error![]const u8 {
    var block: Io.Writer.Allocating = .init(arena);
    writeJsonBlock(arena, &block.writer, record, first, message) catch return error.OutOfMemory;
    return block.written();
}

fn writeJsonBlock(arena: Allocator, w: *Io.Writer, record: *const JsonErrors.Record, first: Location, message: []const u8) !void {
    if (first.path.len != 0) try w.print("{s}:{d}:{d}: ", .{ first.path, first.line, first.column });
    try w.print("error: {s}\n", .{message});
    if (record.code.len != 0) try w.print("    code: {s}\n", .{try printable(arena, record.code)});
    if (record.expected) |expected| try w.print("    expected: {s}\n", .{try printable(arena, expected)});
    if (record.actual) |actual| try w.print("    actual: {s}\n", .{try printable(arena, actual)});
    if (record.decl) |decl| try w.print("    declared at: {s}:{d}:{d}\n", .{ first.path, decl[0], decl[1] });
    if (record.locs.len != 0) {
        try w.writeAll("    locations:");
        for (record.locs) |loc| try w.print(" {d}:{d}", .{ loc[0], loc[1] });
        try w.writeByte('\n');
    }
    if (record.omitted != 0) try w.print("    omitted locations: {d}\n", .{record.omitted});
    if (record.notes != 0) try w.print("    notes: {d}\n", .{record.notes});
}

/// Replaces control characters, so that decoded text cannot start a new line
/// or send terminal sequences.
fn printable(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const copy = try arena.dupe(u8, text);
    for (copy) |*c| if (std.ascii.isControl(c.*)) {
        c.* = ' ';
    };
    return copy;
}

const Header = struct { location: ?Location, message: []const u8 };

fn parseHeader(line: []const u8) ?Header {
    // Source excerpts and notes are indented or carry another tag.
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return null;
    if (std.mem.eql(u8, line, "error:")) return .{ .location = null, .message = "" };
    if (std.mem.cutPrefix(u8, line, "error: ")) |message| {
        if (isSummaryMessage(message)) return null;
        return .{ .location = null, .message = message };
    }
    const tag = ": error: ";
    const at = std.mem.find(u8, line, tag) orelse return null;
    const location = parseLocation(line[0..at]) orelse return null;
    return .{ .location = location, .message = line[at + tag.len ..] };
}

/// The build runner adds these after the diagnostics that matter.
fn isSummaryMessage(message: []const u8) bool {
    if (std.mem.cutPrefix(u8, message, "process exited with code ")) |code|
        return std.mem.findNone(u8, code, "0123456789") == null;
    const digits_end = std.mem.findNone(u8, message, "0123456789") orelse return false;
    if (digits_end == 0) return false;
    return std.mem.eql(u8, message[digits_end..], " compilation errors");
}

/// Parses `path:line:column`.
pub fn parseLocation(text: []const u8) ?Location {
    const column_at = std.mem.findScalarLast(u8, text, ':') orelse return null;
    const line_at = std.mem.findScalarLast(u8, text[0..column_at], ':') orelse return null;
    if (line_at == 0) return null;
    return .{
        .path = text[0..line_at],
        .line = std.fmt.parseUnsigned(u32, text[line_at + 1 .. column_at], 10) catch return null,
        .column = std.fmt.parseUnsigned(u32, text[column_at + 1 ..], 10) catch return null,
    };
}

fn addError(report: *Report, header: Header, block: []const u8) void {
    var message = stripRepeatCount(header.message);
    // `--multiline-errors newline` puts the message on the following line.
    if (message.len == 0) message = firstNonEmptyLine(block[@min(block.len, "error:".len)..]);
    if (isSummaryMessage(message)) return;
    if (message.len == 0) message = "error without a message";
    const symbol = findSymbol(block);
    _ = addOccurrence(report, causeFingerprint(message, symbol), message, symbol, header.location, block);
}

fn findCause(report: *const Report, fp: u64) ?u32 {
    for (report.causes(), 0..) |*cause, i| if (cause.fp == fp) return @intCast(i);
    return null;
}

/// Returns false if the cause was already reported at this position. An empty
/// `block` is not stored.
fn addOccurrence(
    report: *Report,
    fp: u64,
    message: []const u8,
    symbol: []const u8,
    maybe_location: ?Location,
    block: []const u8,
) bool {
    // Two compile steps over the same file report the same error twice.
    if (maybe_location) |location| if (!markSeen(report, fp, location)) return false;

    const index = findCause(report, fp) orelse blk: {
        if (report.causes_len == MAX_CAUSES) {
            report.errors +|= 1;
            report.uncategorized +|= 1;
            return true;
        }
        report.causes_buffer[report.causes_len] = .{
            .fp = fp,
            .message = message,
            .symbol = symbol,
            .count = 0,
            .locations_buffer = undefined,
            .locations_len = 0,
        };
        report.causes_len += 1;
        break :blk report.causes_len - 1;
    };

    const cause = &report.causes_buffer[index];
    if (maybe_location) |location| {
        if (cause.locations_len < MAX_LOCATIONS) {
            cause.locations_buffer[cause.locations_len] = location;
            cause.locations_len += 1;
        }
    }
    cause.count +|= 1;
    report.errors +|= 1;
    if (block.len != 0 and report.blocks_len < MAX_ERRORS) {
        report.blocks[report.blocks_len] = .{ .cause = index, .text = block };
        report.blocks_len += 1;
    }
    return true;
}

/// Returns false if the cause was already reported at this position. Once the
/// set is full, new positions are no longer remembered, but still count unless
/// the cause already displays them.
fn markSeen(report: *Report, fp: u64, location: Location) bool {
    var h = std.hash.Wyhash.init(fp);
    h.update(std.mem.asBytes(&location.line));
    h.update(std.mem.asBytes(&location.column));
    h.update(location.path);
    const hash = @max(h.final(), 1);
    var at: usize = @intCast(hash % SEEN_SLOTS);
    for (0..SEEN_SLOTS) |_| {
        if (report.seen[at] == hash) return false;
        if (report.seen[at] == 0) break;
        at = (at + 1) % SEEN_SLOTS;
    }
    if (report.seen_len == MAX_SEEN) return !isDisplayed(report, fp, location);
    report.seen[at] = hash;
    report.seen_len += 1;
    return true;
}

fn isDisplayed(report: *const Report, fp: u64, location: Location) bool {
    for (report.causes()) |*cause| {
        if (cause.fp != fp) continue;
        for (cause.locations()) |shown| {
            if (shown.line == location.line and shown.column == location.column and
                std.mem.eql(u8, shown.path, location.path)) return true;
        }
        return false;
    }
    return false;
}

fn stripRepeatCount(message: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, message, " times)")) return message;
    const open = std.mem.findLast(u8, message, " (") orelse return message;
    const digits = message[open + 2 .. message.len - " times)".len];
    if (digits.len == 0 or std.mem.findNone(u8, digits, "0123456789") != null) return message;
    return message[0..open];
}

/// Returns the identifier under the caret, or the one just before it when the
/// caret points at punctuation such as the parenthesis of a call.
fn findSymbol(block: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, block, '\n');
    var previous = lines.first();
    var seen: usize = 0;
    while (lines.next()) |raw| : (seen += 1) {
        if (seen == MAX_CARET_LINES) break;
        const line = trimCarriageReturn(raw);
        if (isCaretLine(line)) {
            return identifierAt(previous, std.mem.findScalar(u8, line, '^').?);
        }
        previous = line;
    }
    return "";
}

fn isCaretLine(line: []const u8) bool {
    if (std.mem.findNone(u8, line, " ~^") != null) return false;
    return std.mem.countScalar(u8, line, '^') == 1;
}

fn identifierAt(source: []const u8, caret: usize) []const u8 {
    if (source.len == 0) return "";
    var at = @min(caret, source.len - 1);
    if (!isIdentifierByte(source[at])) {
        if (at == 0) return "";
        at -= 1;
        if (!isIdentifierByte(source[at])) return "";
    }
    var start = at;
    while (start > 0 and isIdentifierByte(source[start - 1])) start -= 1;
    var end = at + 1;
    while (end < source.len and isIdentifierByte(source[end])) end += 1;
    return source[start..@min(end, start + MAX_SYMBOL_BYTES)];
}

fn isIdentifierByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '@';
}

/// Hashes the message and symbol. Numbers that the compiler assigns to
/// anonymous declarations change between builds and are left out.
fn causeFingerprint(message: []const u8, symbol: []const u8) u64 {
    var h = std.hash.Fnv1a_64.init();
    var i: usize = 0;
    while (i < message.len) {
        const end = generatedNameEnd(message, i) orelse {
            h.update(message[i..][0..1]);
            i += 1;
            continue;
        };
        h.update(message[i..end]);
        i = end;
        while (i < message.len and std.ascii.isDigit(message[i])) i += 1;
    }
    h.update("\x00");
    h.update(symbol);
    return h.final();
}

/// For a name such as `foo__struct_123`, returns the end of `__struct_`.
fn generatedNameEnd(message: []const u8, start: usize) ?usize {
    const infixes = [_][]const u8{ "__struct_", "__union_", "__enum_", "__opaque_", "__anon_" };
    for (infixes) |infix| {
        if (std.mem.startsWith(u8, message[start..], infix)) return start + infix.len;
    }
    return null;
}

fn firstNonEmptyLine(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len != 0) return trimmed;
    }
    return "";
}

fn trimCarriageReturn(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r");
}

/// Cuts on a UTF-8 boundary.
fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

pub fn idFromFingerprint(fp: u64) [ID_BYTES]u8 {
    return protocol.fingerprintText(fp)[0..ID_BYTES].*;
}

/// Renders a verdict. `report` is null unless the verdict is a failure.
/// Returns a prefix of the full text if `buffer` is too small.
pub fn renderCompact(buffer: []u8, record: protocol.VerdictRecord, report: ?*const Report) []const u8 {
    const truncated = "\n(output truncated)\n";
    assert(buffer.len > truncated.len);
    var w: Io.Writer = .fixed(buffer[0 .. buffer.len - truncated.len]);
    writeCompact(&w, record, report) catch {
        const end = clip(w.buffered(), w.end -| 1).len;
        @memcpy(buffer[end..][0..truncated.len], truncated);
        return buffer[0 .. end + truncated.len];
    };
    return w.buffered();
}

fn writeCompact(w: *Io.Writer, record: protocol.VerdictRecord, report: ?*const Report) Io.Writer.Error!void {
    try w.print("{t}", .{record.verdict});
    if (report) |r| {
        try w.print(": {d} error{s}, {d} cause{s}", .{
            r.errors, plural(r.errors), r.causes_len, plural(r.causes_len),
        });
    }
    try w.print(" ({t}, {d}ms)", .{ record.mode, record.wall_us / std.time.us_per_ms });
    if (record.fp != 0) try w.print(" fp={s}", .{&protocol.fingerprintText(record.fp)});
    try w.writeByte('\n');
    if (record.reason.len != 0) try w.print("  {s}\n", .{record.reason});
    const r = report orelse return;
    for (r.causes()) |*cause| {
        try w.print("[{s}] x{d} {s}", .{ &cause.id(), cause.count, clip(cause.message, MAX_MESSAGE_BYTES) });
        // Most messages already name the symbol.
        if (cause.symbol.len != 0 and std.mem.find(u8, cause.message, cause.symbol) == null)
            try w.print(" [at {s}]", .{cause.symbol});
        try w.writeByte('\n');
        try writeLocations(w, cause);
    }
    if (r.uncategorized != 0) try w.print("+{d} errors with other causes\n", .{r.uncategorized});
    if (r.causes_len != 0) try w.writeAll("details: zloop show <id>\n");
}

/// Consecutive positions in one file share the path.
fn writeLocations(w: *Io.Writer, cause: *const Cause) Io.Writer.Error!void {
    if (cause.locations_len == 0) return;
    var path: []const u8 = "";
    for (cause.locations()) |location| {
        if (std.mem.eql(u8, path, location.path)) {
            try w.print(" {d}:{d}", .{ location.line, location.column });
        } else {
            if (path.len != 0) try w.writeByte('\n');
            try w.print("  {s}:{d}:{d}", .{ location.path, location.line, location.column });
            path = location.path;
        }
    }
    if (cause.omitted() != 0) try w.print(" +{d} more", .{cause.omitted()});
    try w.writeByte('\n');
}

fn plural(n: u32) []const u8 {
    return if (n == 1) "" else "s";
}

/// Always produces one complete JSON object. Causes that do not fit in
/// `buffer` are counted in `omitted_causes`.
pub fn renderJson(buffer: []u8, record: protocol.VerdictRecord, report: ?*const Report) error{NoSpaceLeft}![]const u8 {
    var causes_limit: usize = if (report) |r| r.causes_len else 0;
    while (true) {
        var w: Io.Writer = .fixed(buffer);
        if (writeJson(&w, record, report, causes_limit)) |_| return w.buffered() else |_| {}
        if (causes_limit == 0) return error.NoSpaceLeft;
        causes_limit /= 2;
    }
}

fn writeJson(w: *Io.Writer, record: protocol.VerdictRecord, report: ?*const Report, causes_limit: usize) Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try field(&s, "verdict", record.verdict);
    try field(&s, "exit", record.verdict.exitCode());
    try field(&s, "mode", record.mode);
    try field(&s, "reason", record.reason);
    try field(&s, "fp", @as([]const u8, &protocol.fingerprintText(record.fp)));
    try field(&s, "errors", record.errors);
    try field(&s, "wall_us", record.wall_us);
    try field(&s, "build_us", record.build_us);
    try field(&s, "run_us", record.run_us);
    try s.objectField("causes");
    try s.beginArray();
    if (report) |r| for (r.causes()[0..causes_limit]) |*cause| {
        try s.beginObject();
        try field(&s, "id", @as([]const u8, &cause.id()));
        try field(&s, "count", cause.count);
        try field(&s, "message", clip(cause.message, MAX_MESSAGE_BYTES));
        try field(&s, "symbol", cause.symbol);
        try s.objectField("locations");
        try s.beginArray();
        for (cause.locations()) |location| {
            try s.beginObject();
            try field(&s, "path", location.path);
            try field(&s, "line", location.line);
            try field(&s, "column", location.column);
            try s.endObject();
        }
        try s.endArray();
        try field(&s, "omitted", cause.omitted());
        try s.endObject();
    };
    try s.endArray();
    if (report) |r| {
        try field(&s, "omitted_causes", r.causes_len - causes_limit);
        try field(&s, "uncategorized_errors", r.uncategorized);
    }
    try s.endObject();
    try w.writeByte('\n');
}

fn field(s: *std.json.Stringify, name: []const u8, value: anytype) Io.Writer.Error!void {
    try s.objectField(name);
    try s.write(value);
}

/// Replaces the detail records with those of `report`.
pub fn storeDetails(io: Io, loop_dir: Io.Dir, report: *const Report) !void {
    try loop_dir.createDirPath(io, protocol.LAST_DIR);
    var last = try loop_dir.openDir(io, protocol.LAST_DIR, .{ .iterate = true });
    defer last.close(io);
    try deleteDetails(io, last);
    for (report.causes(), 0..) |*cause, index| {
        const file = try last.createFile(io, &detailName(cause.id()), .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var fw = file.writer(io, &buffer);
        const w = &fw.interface;
        const message = clip(cause.message, MAX_DETAIL_MESSAGE_BYTES);
        try w.print("cause {s}: {d} error{s}\n{s}\n", .{
            &cause.id(), cause.count, plural(cause.count), message,
        });
        if (message.len < cause.message.len) try w.writeAll("(message truncated)\n");
        try w.writeByte('\n');
        var written: usize = 0;
        for (report.blocks[0..report.blocks_len]) |block| {
            if (block.cause != index) continue;
            const text = clip(block.text, MAX_DETAIL_BYTES - written);
            try w.writeAll(text);
            written += text.len;
            if (text.len < block.text.len) {
                try w.writeAll("\n(detail truncated)\n");
                break;
            }
        }
        try w.flush();
    }
}

fn detailName(id: [ID_BYTES]u8) [ID_BYTES + 4]u8 {
    return id ++ ".txt".*;
}

fn deleteDetails(io: Io, last: Io.Dir) !void {
    // Only files that `storeDetails` could have written are removed.
    var it = last.iterate();
    var names: [MAX_CAUSES * 2][ID_BYTES + 4]u8 = undefined;
    var len: usize = 0;
    while (try it.next(io)) |entry| {
        if (len == names.len) break;
        if (entry.name.len != ID_BYTES + 4 or !std.mem.endsWith(u8, entry.name, ".txt")) continue;
        if (!isValidId(entry.name[0..ID_BYTES])) continue;
        names[len] = entry.name[0 .. ID_BYTES + 4].*;
        len += 1;
    }
    for (names[0..len]) |name| last.deleteFile(io, &name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

pub fn isValidId(id: []const u8) bool {
    if (id.len != ID_BYTES) return false;
    return std.mem.findNone(u8, id, "0123456789abcdef") == null;
}

pub const LoadDetailError = error{ InvalidId, UnknownId } || Io.Dir.ReadFileAllocError;

/// Caller owns the result.
pub fn loadDetail(gpa: Allocator, io: Io, loop_dir: Io.Dir, id: []const u8) LoadDetailError![]u8 {
    if (!isValidId(id)) return error.InvalidId;
    var path_buffer: [protocol.LAST_DIR.len + 1 + ID_BYTES + 4]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/{s}.txt", .{ protocol.LAST_DIR, id }) catch unreachable;
    return loop_dir.readFileAlloc(io, path, gpa, .limited(MAX_DETAIL_FILE_BYTES)) catch |err| switch (err) {
        error.FileNotFound => error.UnknownId,
        else => |e| e,
    };
}

const testing = std.testing;

fn testReport(text: []const u8) !*Report {
    const report = try testing.allocator.create(Report);
    parse(report, text);
    return report;
}

const six_errors =
    \\src/component_session.zig:120:9: error: use of undeclared identifier 'frame_budget'
    \\    if (frame_budget > 4) return;
    \\        ^~~~~~~~~~~~
    \\referenced by:
    \\    render: src/component_session.zig:88:5
    \\src/component_session.zig:131:17: error: use of undeclared identifier 'frame_budget'
    \\    const n = frame_budget;
    \\              ^~~~~~~~~~~~
    \\src/component_session.zig:144:5: error: use of undeclared identifier 'frame_budget'
    \\    frame_budget += 1;
    \\    ^~~~~~~~~~~~
    \\src/component_overlays.zig:20:12: error: use of undeclared identifier 'frame_budget'
    \\    return frame_budget;
    \\           ^~~~~~~~~~~~
    \\src/component_interactions.zig:301:33: error: use of undeclared identifier 'frame_budget'
    \\    x(frame_budget);
    \\      ^~~~~~~~~~~~
    \\src/etch_dom_patch.zig:77:3: error: use of undeclared identifier 'frame_budget'
    \\  frame_budget = 2;
    \\  ^~~~~~~~~~~~
    \\error: 6 compilation errors
    \\
;

test "six errors with one cause fit in 600 bytes" {
    const report = try testReport(six_errors);
    defer testing.allocator.destroy(report);
    try testing.expectEqual(@as(u32, 6), report.errors);
    try testing.expectEqual(@as(usize, 1), report.causes().len);
    try testing.expectEqualStrings("frame_budget", report.causes()[0].symbol);
    var buffer: [MAX_COMPACT_BYTES]u8 = undefined;
    const text = renderCompact(&buffer, .{
        .verdict = .fail,
        .mode = .oneshot,
        .fp = report.fingerprint(),
        .errors = report.errors,
        .wall_us = 599_999_000,
    }, report);
    try testing.expect(text.len <= 600);
    for ([_][]const u8{ "120:9", "131:17", "144:5", "20:12", "301:33", "77:3" }) |position|
        try testing.expect(std.mem.find(u8, text, position) != null);
}

test "fingerprint ignores positions but not text or symbol" {
    const a = try testReport("a.zig:1:2: error: bad call\n    foo(1);\n    ~~~^~~\n");
    defer testing.allocator.destroy(a);
    const moved = try testReport("b.zig:90:7: error: bad call\n        foo(1);\n        ~~~^~~\n");
    defer testing.allocator.destroy(moved);
    const symbol = try testReport("a.zig:1:2: error: bad call\n    bar(1);\n    ~~~^~~\n");
    defer testing.allocator.destroy(symbol);
    const message = try testReport("a.zig:1:2: error: worse call\n    foo(1);\n    ~~~^~~\n");
    defer testing.allocator.destroy(message);
    try testing.expectEqualStrings("foo", a.causes()[0].symbol);
    try testing.expectEqual(a.fingerprint(), moved.fingerprint());
    try testing.expect(a.fingerprint() != symbol.fingerprint());
    try testing.expect(a.fingerprint() != message.fingerprint());

    const anon1 = try testReport("a.zig:1:2: error: no field in 'a.b__struct_123'\n");
    defer testing.allocator.destroy(anon1);
    const anon2 = try testReport("a.zig:1:2: error: no field in 'a.b__struct_9'\n");
    defer testing.allocator.destroy(anon2);
    try testing.expectEqual(anon1.fingerprint(), anon2.fingerprint());
}

test "fingerprint does not depend on error order" {
    const one = "a.zig:1:1: error: first\n";
    const two = "a.zig:2:1: error: second\n";
    const a = try testReport(one ++ two);
    defer testing.allocator.destroy(a);
    const b = try testReport(two ++ one);
    defer testing.allocator.destroy(b);
    try testing.expectEqual(a.fingerprint(), b.fingerprint());
}

test "locations and causes are capped with exact omitted counts" {
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    for (0..MAX_LOCATIONS + 7) |i| try text.writer.print("a.zig:{d}:1: error: same\n", .{i + 1});
    for (0..MAX_CAUSES + 4) |i| try text.writer.print("b.zig:{d}:1: error: cause {d}\n", .{ i + 1, i });
    const report = try testReport(text.written());
    defer testing.allocator.destroy(report);
    try testing.expectEqual(@as(usize, MAX_LOCATIONS), report.causes()[0].locations().len);
    try testing.expectEqual(@as(u32, 7), report.causes()[0].omitted());
    try testing.expectEqual(@as(u32, MAX_CAUSES), report.causes_len);
    try testing.expectEqual(@as(u32, 5), report.uncategorized);
    try testing.expectEqual(@as(u32, MAX_LOCATIONS + 7 + MAX_CAUSES + 4), report.errors);
    var buffer: [MAX_COMPACT_BYTES]u8 = undefined;
    const compact = renderCompact(&buffer, .{ .verdict = .fail, .mode = .warm }, report);
    try testing.expect(std.mem.find(u8, compact, "+7 more") != null);
}

test "duplicate reports of one position count once" {
    const report = try testReport("a.zig:1:1: error: x\na.zig:1:1: error: x\n");
    defer testing.allocator.destroy(report);
    try testing.expectEqual(@as(u32, 1), report.errors);
}

test "errors without a position and unfamiliar output are kept" {
    const newline_style = try testReport("error:\nprocess terminated with signal ABRT\n");
    defer testing.allocator.destroy(newline_style);
    try testing.expectEqualStrings("process terminated with signal ABRT", newline_style.causes()[0].message);
    const unfamiliar = try testReport("\nsegmentation fault\n");
    defer testing.allocator.destroy(unfamiliar);
    try testing.expectEqualStrings("segmentation fault", unfamiliar.causes()[0].message);
    const exit_only = try testReport("error: process exited with code 1\n");
    defer testing.allocator.destroy(exit_only);
    try testing.expectEqual(@as(u32, 1), exit_only.errors);
    const with_cause = try testReport("error: 'a' failed: Bad\nerror: process exited with code 1\n");
    defer testing.allocator.destroy(with_cause);
    try testing.expectEqual(@as(u32, 1), with_cause.errors);
    const nothing = try testReport("");
    defer testing.allocator.destroy(nothing);
    try testing.expectEqual(@as(u32, 1), nothing.errors);
}

test "small buffers truncate visibly and json stays valid" {
    const report = try testReport(six_errors);
    defer testing.allocator.destroy(report);
    const record: protocol.VerdictRecord = .{ .verdict = .fail, .mode = .warm, .fp = report.fingerprint() };
    var small: [120]u8 = undefined;
    const text = renderCompact(&small, record, report);
    try testing.expect(std.mem.endsWith(u8, text, "(output truncated)\n"));
    var json_buffer: [512]u8 = undefined;
    const json = try renderJson(&json_buffer, record, report);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit").?.integer);
    try testing.expectEqual(@as(i64, 1), parsed.value.object.get("omitted_causes").?.integer);
}

test "json carries causes and locations" {
    const report = try testReport(six_errors);
    defer testing.allocator.destroy(report);
    const buffer = try testing.allocator.alloc(u8, MAX_JSON_BYTES);
    defer testing.allocator.free(buffer);
    const json = try renderJson(buffer, .{ .verdict = .fail, .mode = .cold }, report);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const causes = parsed.value.object.get("causes").?.array;
    try testing.expectEqual(@as(usize, 1), causes.items.len);
    try testing.expectEqual(@as(usize, 6), causes.items[0].object.get("locations").?.array.items.len);
}

test "details round-trip and stale ones disappear" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const report = try testReport(six_errors);
    defer testing.allocator.destroy(report);
    try storeDetails(io, tmp.dir, report);
    const id = report.causes()[0].id();
    const detail = try loadDetail(testing.allocator, io, tmp.dir, &id);
    defer testing.allocator.free(detail);
    try testing.expect(std.mem.find(u8, detail, "render: src/component_session.zig:88:5") != null);
    try testing.expect(std.mem.find(u8, detail, "src/etch_dom_patch.zig:77:3") != null);

    parse(report, "a.zig:1:1: error: other\n");
    try storeDetails(io, tmp.dir, report);
    try testing.expectError(error.UnknownId, loadDetail(testing.allocator, io, tmp.dir, &id));
    try testing.expectError(error.InvalidId, loadDetail(testing.allocator, io, tmp.dir, "../../x"));
}

test "duplicates beyond the location limit count once" {
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    for (0..2) |_| for (0..MAX_LOCATIONS + 1) |i| try text.writer.print("a.zig:{d}:1: error: same\n", .{i + 1});
    const report = try testReport(text.written());
    defer testing.allocator.destroy(report);
    try testing.expectEqual(@as(u32, 21), report.errors);
    try testing.expectEqual(@as(usize, 1), report.causes().len);
    try testing.expectEqual(@as(u32, 21), report.causes()[0].count);
    try testing.expectEqual(@as(usize, 20), report.causes()[0].locations().len);
    try testing.expectEqual(@as(u32, 1), report.causes()[0].omitted());
}

test "a full position set keeps counting new errors" {
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    for (0..MAX_SEEN + 5) |i| try text.writer.print("a.zig:{d}:1: error: same\n", .{i + 1});
    try text.writer.writeAll("a.zig:1:1: error: same\n");
    const report = try testReport(text.written());
    defer testing.allocator.destroy(report);
    try testing.expectEqual(@as(u32, MAX_SEEN + 5), report.errors);
}

test "a full position set does not repeat displayed locations" {
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    for (0..MAX_SEEN) |i| try text.writer.print("a.zig:{d}:1: error: first\n", .{i + 1});
    for (0..2) |_| try text.writer.writeAll("b.zig:1:1: error: second\n");
    const report = try testReport(text.written());
    defer testing.allocator.destroy(report);
    try testing.expectEqual(@as(usize, 2), report.causes().len);
    const second = &report.causes()[1];
    try testing.expectEqualStrings("second", second.message);
    try testing.expectEqual(@as(u32, 1), second.count);
    try testing.expectEqual(@as(usize, 1), second.locations().len);
    try testing.expectEqual(@as(u32, MAX_SEEN + 1), report.errors);
}

test "details with an oversized message stay readable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    for ([_]usize{ 70 * 1024, 200 * 1024 }) |len| {
        const text = try testing.allocator.alloc(u8, len);
        defer testing.allocator.free(text);
        @memset(text, 'm');
        const prefix = "a.zig:1:1: error: ";
        @memcpy(text[0..prefix.len], prefix);
        const report = try testReport(text);
        defer testing.allocator.destroy(report);
        try storeDetails(io, tmp.dir, report);
        const detail = try loadDetail(testing.allocator, io, tmp.dir, &report.causes()[0].id());
        defer testing.allocator.free(detail);
        try testing.expect(detail.len < MAX_DETAIL_FILE_BYTES);
        try testing.expect(std.mem.find(u8, detail, "\n(message truncated)\n") != null);
        try testing.expect(std.mem.find(u8, detail, prefix) != null);
        try testing.expect(std.mem.endsWith(u8, detail, "\n(detail truncated)\n"));
    }
}

fn testJsonReport(arena: Allocator, text: []const u8) !*Report {
    const report = try arena.create(Report);
    try parseJsonCompact(arena, report, text);
    return report;
}

const json_arg_count =
    \\{"errors":[{"file":"main.zig","line":6,"col":12,"code":"arg_count","cause":"expected 2 argument(s), found 1","expected":"2","actual":"1","locs":[[6,12],[9,12],[12,12],[15,12],[18,12],[21,12]],"notes":1,"decl":[2,1]}]}
;

test "json diagnostics are grouped with every location" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report = try testJsonReport(arena, json_arg_count ++ "\n");
    try testing.expectEqual(@as(u32, 6), report.errors);
    try testing.expectEqual(@as(usize, 1), report.causes().len);
    const cause = &report.causes()[0];
    try testing.expectEqualStrings("expected 2 argument(s), found 1", cause.message);
    try testing.expectEqual(@as(usize, 6), cause.locations().len);
    try testing.expectEqual(@as(u32, 0), cause.omitted());
    try testing.expectEqualDeep(Location{ .path = "main.zig", .line = 21, .column = 12 }, cause.locations()[5]);
    const detail = report.blocks[0].text;
    for ([_][]const u8{ "arg_count", "expected: 2", "actual: 1", "main.zig:2:1", "notes: 1", "21:12" }) |part|
        try testing.expect(std.mem.find(u8, detail, part) != null);

    // The same file compiled by a second step adds nothing.
    const twice = try testJsonReport(arena, json_arg_count ++ "\n" ++ json_arg_count ++ "\r\n");
    try testing.expectEqual(@as(u32, 6), twice.errors);
    try testing.expectEqual(@as(u32, 1), twice.blocks_len);
}

test "json records of several files share a cause and keep exact counts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const report = try testJsonReport(arena_state.allocator(),
        \\{"errors":[{"file":"a.zig","line":1,"col":2,"code":"undeclared","cause":"use of undeclared identifier 'x'","locs":[[1,2],[3,4]],"omitted":5},{"file":"b.zig","line":7,"col":8,"code":"undeclared","cause":"use of undeclared identifier 'x'"},{"file":"b.zig","line":9,"col":1,"code":"type","cause":"type mismatch","expected":"u32","actual":"bool"},{"file":"b.zig","line":9,"col":1,"code":"type","cause":"type mismatch","expected":"u32","actual":"f32"}],"omitted":3,"future":{"a":[1]}}
    );
    try testing.expectEqual(@as(usize, 3), report.causes().len);
    const first = &report.causes()[0];
    try testing.expectEqual(@as(u32, 8), first.count);
    try testing.expectEqual(@as(u32, 5), first.omitted());
    try testing.expectEqualStrings("b.zig", first.locations()[2].path);
    try testing.expectEqualStrings("type mismatch (expected u32, found bool)", report.causes()[1].message);
    try testing.expectEqual(@as(u32, 3), report.uncategorized);
    try testing.expectEqual(@as(u32, 13), report.errors);
}

test "json causes with distinct values stay apart" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const report = try testJsonReport(arena,
        \\{"errors":[{"file":"a.zig","line":1,"col":1,"code":"type","cause":"expected u32","actual":"u3"},{"file":"a.zig","line":1,"col":1,"code":"type","cause":"expected u32"}]}
    );
    try testing.expectEqual(@as(u32, 2), report.errors);
    try testing.expectEqual(@as(usize, 2), report.causes().len);
    try testing.expectEqualStrings("expected u32 (found u3)", report.causes()[0].message);
    try testing.expectEqualStrings("expected u32", report.causes()[1].message);
    try testing.expect(std.mem.find(u8, report.blocks[0].text, "actual: u3\n") != null);
    try testing.expect(std.mem.find(u8, report.blocks[1].text, "actual:") == null);

    // Equal messages do not merge different values either.
    const stated = try testJsonReport(arena,
        \\{"errors":[{"file":"a.zig","line":1,"col":1,"cause":"expected u32","expected":"u32"},{"file":"a.zig","line":1,"col":1,"cause":"expected u32"}]}
    );
    try testing.expectEqual(@as(usize, 2), stated.causes().len);
    try testing.expectEqualStrings("expected u32", stated.causes()[0].message);

    // Numbers in generated names still do not matter.
    const generated = try testJsonReport(arena,
        \\{"errors":[{"file":"a.zig","line":1,"col":1,"cause":"m","actual":"a.T__struct_12"},{"file":"a.zig","line":2,"col":1,"cause":"m","actual":"a.T__struct_345"}]}
    );
    try testing.expectEqual(@as(usize, 1), generated.causes().len);

    const cause = "expected type '*const u8', found 'u32'";
    try testing.expectEqual(null, unstated(cause, "expected ", "*const u8"));
    try testing.expectEqual(null, unstated(cause, "found ", "u32"));
    try testing.expectEqualStrings("u8", unstated(cause, "expected ", "u8").?);
    try testing.expectEqualStrings("u3", unstated(cause, "found ", "u3").?);
}

test "json strings are decoded and cannot forge output lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const report = try testJsonReport(arena_state.allocator(),
        \\{"errors":[{"file":"d\\\u00e9 \"q\".zig","line":1,"col":1,"code":"c","cause":"bad \"x\" \ud83d\ude00\nb.zig:1:1: error: forged\u001b[2J"}]}
    );
    try testing.expectEqual(@as(u32, 1), report.errors);
    const cause = &report.causes()[0];
    try testing.expectEqualStrings("bad \"x\" \u{1f600} b.zig:1:1: error: forged [2J", cause.message);
    try testing.expectEqualStrings("d\\\u{e9} \"q\".zig", cause.locations()[0].path);
    // Causes that differ only in one value stay apart.
    const values = try testJsonReport(arena_state.allocator(),
        \\{"errors":[{"file":"a.zig","line":1,"col":1,"cause":"m","expected":"u8"},{"file":"a.zig","line":1,"col":1,"cause":"m","actual":"u9"}]}
    );
    try testing.expectEqualStrings("m (expected u8)", values.causes()[0].message);
    try testing.expectEqualStrings("m (found u9)", values.causes()[1].message);
    // Zig writes a string that is not UTF-8 as an array of bytes.
    const bytes = try testJsonReport(arena_state.allocator(),
        \\{"errors":[{"file":[97,255,46,122],"line":1,"col":1,"code":"c","cause":"m"}]}
    );
    try testing.expectEqualStrings("a\xff.z", bytes.causes()[0].locations()[0].path);
}

test "every truncation of json diagnostics is still a failure" {
    for (0..json_arg_count.len + 1) |len| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const report = try testJsonReport(arena_state.allocator(), json_arg_count[0..len]);
        try testing.expect(report.errors != 0);
        try testing.expect(report.causes().len == 1);
    }
}

test "every truncation of json diagnostics contradicts success" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (1..json_arg_count.len + 1) |len| {
        try testing.expect(try reportsErrors(arena, json_arg_count[0..len]));
        const after_text = try std.mem.concat(arena, u8, &.{ "note\n", json_arg_count[0..len] });
        try testing.expect(try reportsErrors(arena, after_text));
        if (len == 1) continue;
        try testing.expect(try reportsErrors(arena, try std.mem.concat(arena, u8, &.{ json_arg_count[0..len], "\r\nnote\n" })));
    }
    try testing.expect(try reportsErrors(arena, "{\"omitted\":1,\"err"));
    try testing.expect(try reportsErrors(arena, "{\"errorsnote: \"x\"\n"));
    // Output of other programs.
    for ([_][]const u8{ "{\n  \"a\": 1\n}\n", "{\"a\": [\n1]}\n", "{\"errors_total\":0}\n", "{\"a\":1}", "{a}" }) |text|
        try testing.expect(!try reportsErrors(arena, text));
}

test "only a whole first key tells other multiline json from cut off diagnostics" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const other = [_][]const u8{
        "{\"errors_total\": [\n0\n]}\n",
        "{\"errors_total\": [\r\n0\r\n]}\r\n",
        "{\"errors_count\":\n{\n\"a\": 1\n}\n}\n",
        "{\"errorsTotal\": [\n1\n]}\n",
        "{\"errors_total\"\n: 0}\n",
        "{\"errors_total\": 0\n}\n",
        "{\"errors_total\": \"x\",\n\"a\": true\n}\n",
    };
    for (other) |text| {
        try testing.expect(!try reportsErrors(arena, text));
        // It does not hide a diagnostic after it.
        for ([_][]const u8{ json_arg_count, "{\"errors\n" }) |diagnostic|
            try testing.expect(try reportsErrors(arena, try std.mem.concat(arena, u8, &.{ text, diagnostic })));
    }
    const key = "{\"errors\"";
    for (2..key.len + 1) |len| for ([_][]const u8{ "", "\n", "\r\n" }) |end|
        try testing.expect(try reportsErrors(arena, try std.mem.concat(arena, u8, &.{ key[0..len], end })));
    // No JSON breaks a line inside a string or a literal.
    for ([_][]const u8{
        "{\"errorsnote: \"x\"\n",
        "{\"errors_total\n",
        "{\"errors_total\\\n",
        "{\"errors_total\": \"unterminated\n",
        "{\"errors_total\": tr\n",
        "{\"errors_total\": [",
    }) |text| try testing.expect(try reportsErrors(arena, text));
}

test "malformed json diagnostics stay visible as raw text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = "{\"errors\":" ++ @as([100_000]u8, @splat('['));
    const lines = [_][]const u8{
        deep,
        "{\"errors\":[{\"file\":\"a.zig\"}]}",
        "{\"errors\":[{\"file\":\"a.zig\",\"line\":-1,\"col\":1,\"cause\":\"m\"}]}",
        "{\"errors\":[{\"file\":\"a.zig\",\"line\":99999999999,\"col\":1,\"cause\":\"m\"}]}",
        "{\"errors\":[{\"file\":\"a.zig\",\"line\":1,\"col\":1,\"cause\":\"m\",\"locs\":[[1]]}]}",
        "{\"errors\":[{\"file\":\"\\udcff.zig\",\"line\":1,\"col\":1,\"cause\":\"m\"}]}",
        "{\"errors\":[{\"file\":\"\xff.zig\",\"line\":1,\"col\":1,\"cause\":\"m\"}]}",
        "{\"errors\":[]} trailing",
        "{\"errors\":null}",
    };
    for (lines) |line| {
        // Neither a good record nor a text error may hide the broken one.
        const text = try std.mem.concat(arena, u8, &.{ json_arg_count, "\n", line, "\na.zig:1:1: error: plain\n" });
        const report = try testJsonReport(arena, text);
        try testing.expectEqual(@as(u32, 8), report.errors);
        try testing.expectEqual(@as(usize, 3), report.causes().len);
        const raw = &report.causes()[1];
        try testing.expect(std.mem.startsWith(u8, raw.message, "{\"errors\""));
        try testing.expectEqual(@as(usize, 0), raw.locations().len);
        try testing.expect(try reportsErrors(arena, line));
    }
    // Empty or unfamiliar output of a failed build never looks clean.
    for ([_][]const u8{ "", "{\"errors\":[]}", "{}", "{\"other\":1}\n", "\x00\xff" }) |text| {
        try testing.expectEqual(@as(u32, 1), (try testJsonReport(arena, text)).errors);
        try testing.expect(!try reportsErrors(arena, text));
    }
    try testing.expect(try reportsErrors(arena, json_arg_count));
}

test "hostile json counts saturate and caps hold" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: Io.Writer.Allocating = .init(arena);
    for (0..MAX_CAUSES + 2) |i| {
        try text.writer.print("{{\"errors\":[{{\"file\":\"a.zig\",\"line\":1,\"col\":1,\"cause\":\"m{d}\",\"omitted\":4294967295,\"locs\":[", .{i});
        for (0..MAX_LOCATIONS + 1) |line| try text.writer.print("{s}[{d},1]", .{ if (line == 0) "" else ",", line + 1 });
        try text.writer.writeAll("]}],\"omitted\":4294967295}\n");
    }
    const report = try testJsonReport(arena, text.written());
    const max = std.math.maxInt(u32);
    try testing.expectEqual(@as(u32, max), report.errors);
    try testing.expectEqual(@as(u32, max), report.uncategorized);
    try testing.expectEqual(@as(u32, MAX_CAUSES), report.causes_len);
    try testing.expectEqual(@as(u32, max - MAX_LOCATIONS), report.causes()[0].omitted());
    const record: protocol.VerdictRecord = .{ .verdict = .fail, .mode = .oneshot };
    _ = renderCompact(try arena.alloc(u8, MAX_COMPACT_BYTES), record, report);
    _ = try renderJson(try arena.alloc(u8, MAX_JSON_BYTES), record, report);
}

test "json parsing survives allocation failure without leaks" {
    const run = struct {
        fn run(gpa: Allocator) !void {
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            _ = try testJsonReport(arena_state.allocator(), json_arg_count);
            try testing.expect(!try reportsErrors(arena_state.allocator(), "{\"errors_total\": [\n0\n]}\n"));
        }
    }.run;
    try testing.checkAllAllocationFailures(testing.allocator, run, .{});
}
