//! Compact, bounded description of one test failure, with text and JSON
//! formatters. Records borrow their strings and formatting never allocates.

const std = @import("std");
const Writer = std.Io.Writer;

/// Longest prefix of any single text field that is rendered.
pub const MAX_FIELD_BYTES: usize = 512;

/// Upper bound on one rendered record in either format. Six text fields, each
/// byte expanding to at most six output bytes, plus fixed labels and markers.
pub const MAX_RENDERED_BYTES: usize = 6 * (6 * MAX_FIELD_BYTES + 64) + 256;

pub const Format = enum { text, json };

/// Whether a shrunk input is known to be locally minimal.
pub const Minimality = enum {
    /// Shrinking ran to completion.
    minimal,
    /// The shrinking budget ran out first.
    not_minimal,
    /// There was no input to shrink.
    not_applicable,
};

pub const FailureRecord = struct {
    test_name: []const u8,
    expected: ?[]const u8 = null,
    actual: ?[]const u8 = null,
    /// First stack frame outside the testing library, as `file:line:col: ...`.
    frame: ?[]const u8 = null,
    seed: ?u64 = null,
    shrunk_input: ?[]const u8 = null,
    minimality: Minimality = .not_applicable,
    replay_cmd: []const u8,

    pub fn write(record: *const FailureRecord, w: *Writer, format: Format) Writer.Error!void {
        switch (format) {
            .text => try record.writeText(w),
            .json => try record.writeJson(w),
        }
    }

    /// One `label: value` line per present field.
    pub fn writeText(record: *const FailureRecord, w: *Writer) Writer.Error!void {
        try writeTextField(w, "FAIL", record.test_name);
        try writeTextField(w, "  expected", record.expected);
        try writeTextField(w, "  actual", record.actual);
        try writeTextField(w, "  frame", record.frame);
        if (record.seed) |seed| try w.print("  seed: 0x{x}\n", .{seed});
        try writeTextField(w, "  shrunk_input", record.shrunk_input);
        try w.print("  minimality: {t}\n", .{record.minimality});
        try writeTextField(w, "  replay", record.replay_cmd);
    }

    /// One JSON object on one line. The seed is a hex string because JSON
    /// readers commonly lose precision above 2^53.
    pub fn writeJson(record: *const FailureRecord, w: *Writer) Writer.Error!void {
        try w.writeAll("{\"test_name\":");
        try writeJsonField(w, record.test_name);
        try w.writeAll(",\"expected\":");
        try writeJsonField(w, record.expected);
        try w.writeAll(",\"actual\":");
        try writeJsonField(w, record.actual);
        try w.writeAll(",\"frame\":");
        try writeJsonField(w, record.frame);
        if (record.seed) |seed| {
            try w.print(",\"seed\":\"0x{x}\"", .{seed});
        } else {
            try w.writeAll(",\"seed\":null");
        }
        try w.writeAll(",\"shrunk_input\":");
        try writeJsonField(w, record.shrunk_input);
        try w.print(",\"minimality\":\"{t}\",\"replay_cmd\":", .{record.minimality});
        try writeJsonField(w, record.replay_cmd);
        try w.writeAll("}\n");
    }
};

const Clipped = struct { text: []const u8, omitted: usize };

/// Limits `text` to `MAX_FIELD_BYTES` without splitting a UTF-8 sequence.
fn clip(text: []const u8) Clipped {
    if (text.len <= MAX_FIELD_BYTES) return .{ .text = text, .omitted = 0 };
    var end = MAX_FIELD_BYTES;
    const floor = MAX_FIELD_BYTES - 3;
    while (end > floor and text[end] & 0xc0 == 0x80) end -= 1;
    return .{ .text = text[0..end], .omitted = text.len - end };
}

fn writeTextField(w: *Writer, label: []const u8, value: ?[]const u8) Writer.Error!void {
    const clipped = clip(value orelse return);
    try w.print("{s}: ", .{label});
    try writeTextEscaped(w, clipped.text);
    if (clipped.omitted > 0) try w.print("...[+{d} bytes]", .{clipped.omitted});
    try w.writeByte('\n');
}

fn writeJsonField(w: *Writer, value: ?[]const u8) Writer.Error!void {
    const clipped = clip(value orelse return w.writeAll("null"));
    try w.writeByte('"');
    try writeJsonEscaped(w, clipped.text);
    if (clipped.omitted > 0) try w.print("...[+{d} bytes]", .{clipped.omitted});
    try w.writeByte('"');
}

/// Escapes control bytes so a value always stays on one line and cannot emit
/// terminal control sequences.
pub fn writeTextEscaped(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |byte| switch (byte) {
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...8, 11, 12, 14...31, 127 => try w.print("\\x{x:0>2}", .{byte}),
        else => try w.writeByte(byte),
    };
}

/// Writes a quoted JSON string of any length.
pub fn writeJsonString(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    try writeJsonEscaped(w, text);
    try w.writeByte('"');
}

/// Invalid UTF-8 bytes become U+FFFD so the output is always valid JSON.
fn writeJsonEscaped(w: *Writer, text: []const u8) Writer.Error!void {
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte < 0x80) {
            switch (byte) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0...8, 11, 12, 14...31, 127 => try w.print("\\u{x:0>4}", .{byte}),
                else => try w.writeByte(byte),
            }
            index += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        const end = index + len;
        if (len > 1 and end <= text.len and std.unicode.utf8ValidateSlice(text[index..end])) {
            try w.writeAll(text[index..end]);
            index = end;
        } else {
            try w.writeAll("\\ufffd");
            index += 1;
        }
    }
}

const testing = std.testing;

fn render(record: *const FailureRecord, format: Format) ![]u8 {
    var out: Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try record.write(&out.writer, format);
    return out.toOwnedSlice();
}

const sample: FailureRecord = .{
    .test_name = "math.test.adds",
    .expected = "4",
    .actual = "5\n\"x\"",
    .frame = "src/math.zig:9:5",
    .seed = std.math.maxInt(u64),
    .shrunk_input = "{ 0, 1 }",
    .minimality = .not_minimal,
    .replay_cmd = "ztest run-one --index 3 --runner ./t",
};

test "failure record text output" {
    const text = try render(&sample, .text);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\FAIL: math.test.adds
        \\  expected: 4
        \\  actual: 5\n"x"
        \\  frame: src/math.zig:9:5
        \\  seed: 0xffffffffffffffff
        \\  shrunk_input: { 0, 1 }
        \\  minimality: not_minimal
        \\  replay: ztest run-one --index 3 --runner ./t
        \\
    , text);
}

test "failure record text output omits absent fields" {
    const record: FailureRecord = .{ .test_name = "t", .replay_cmd = "r" };
    const text = try render(&record, .text);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("FAIL: t\n  minimality: not_applicable\n  replay: r\n", text);
}

test "failure record json output parses back" {
    const json = try render(&sample, .json);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try testing.expectEqual(8, object.count());
    try testing.expectEqualStrings("math.test.adds", object.get("test_name").?.string);
    try testing.expectEqualStrings("4", object.get("expected").?.string);
    try testing.expectEqualStrings("5\n\"x\"", object.get("actual").?.string);
    try testing.expectEqualStrings("src/math.zig:9:5", object.get("frame").?.string);
    try testing.expectEqualStrings("0xffffffffffffffff", object.get("seed").?.string);
    try testing.expectEqualStrings("{ 0, 1 }", object.get("shrunk_input").?.string);
    try testing.expectEqualStrings("not_minimal", object.get("minimality").?.string);
    try testing.expectEqualStrings(sample.replay_cmd, object.get("replay_cmd").?.string);
}

test "failure record json handles nulls and invalid UTF-8" {
    const record: FailureRecord = .{ .test_name = "a\xffb\xc3\xa9\x01", .replay_cmd = "r" };
    const json = try render(&record, .json);
    defer testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try testing.expectEqualStrings("a\u{fffd}b\u{e9}\x01", object.get("test_name").?.string);
    try testing.expect(object.get("expected").? == .null);
    try testing.expect(object.get("seed").? == .null);
}

test "failure record worst case fits the rendered bound" {
    const long: [MAX_FIELD_BYTES * 4]u8 = @splat(1);
    const record: FailureRecord = .{
        .test_name = &long,
        .expected = &long,
        .actual = &long,
        .frame = &long,
        .seed = std.math.maxInt(u64),
        .shrunk_input = &long,
        .replay_cmd = &long,
    };
    for ([_]Format{ .text, .json }) |format| {
        var buffer: [MAX_RENDERED_BYTES]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        try record.write(&w, format);
        try testing.expect(std.mem.find(u8, w.buffered(), "...[+1536 bytes]") != null);
    }
}

test "clipping keeps UTF-8 sequences whole" {
    const head: [MAX_FIELD_BYTES - 1]u8 = @splat('a');
    const text = head ++ "\u{20ac}" ++ "tail";
    const clipped = clip(text);
    try testing.expectEqual(MAX_FIELD_BYTES - 1, clipped.text.len);
    try testing.expectEqual(text.len, clipped.text.len + clipped.omitted);
}
