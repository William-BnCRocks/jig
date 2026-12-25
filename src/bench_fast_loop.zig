//! Bounded parsing, statistics and formatting for compile-loop timings.
//!
//! Record grammar, one per line, fields separated by spaces or tabs:
//!   `<target> <mode> <phase> <seconds>...`
//!   `<target> <mode> <phase> FAIL <exit-code>`
//!
//! Nothing here allocates: samples live in fixed arrays, names borrow from the
//! input line and output goes to a caller-supplied writer.

const std = @import("std");
const Writer = std.Io.Writer;

/// Samples kept per record.
pub const MAX_SAMPLES: usize = 32;

/// Longest accepted record line, in bytes.
pub const MAX_LINE_BYTES: usize = 1024;

/// Longest accepted sample: 24 hours.
pub const MAX_SAMPLE_NS: u64 = 24 * std.time.ns_per_hour;

/// Fractional digits accepted in a seconds value (nanosecond resolution).
pub const MAX_FRACTION_DIGITS: usize = 9;

comptime {
    // The sum of a full series, plus rounding, must fit in u64.
    std.debug.assert(MAX_SAMPLE_NS <= (std.math.maxInt(u64) - MAX_SAMPLES) / MAX_SAMPLES);
}

pub const ParseError = error{
    LineTooLong,
    MissingField,
    UnexpectedField,
    InvalidPhase,
    InvalidExitCode,
    InvalidSeconds,
    SampleTooLarge,
    TooManySamples,
};

pub const Phase = enum {
    /// Empty local cache.
    cold,
    /// One-line body edit, new compiler process, cache kept.
    warm,
    /// One-line body edit, same compiler process.
    resident,
};

pub const Stats = struct {
    count: usize,
    min_ns: u64,
    max_ns: u64,
    /// Rounded to the nearest nanosecond.
    mean_ns: u64,
    /// For an even count: the mean of the two middle samples, rounded down.
    median_ns: u64,
};

/// Fixed-capacity list of durations.
pub const Series = struct {
    buffer: [MAX_SAMPLES]u64 = @splat(0),
    len: usize = 0,

    pub fn append(self: *Series, sample_ns: u64) error{ SampleTooLarge, TooManySamples }!void {
        if (sample_ns > MAX_SAMPLE_NS) return error.SampleTooLarge;
        if (self.len == MAX_SAMPLES) return error.TooManySamples;
        self.buffer[self.len] = sample_ns;
        self.len += 1;
    }

    pub fn items(self: *const Series) []const u64 {
        return self.buffer[0..self.len];
    }

    /// Null when the series is empty.
    pub fn stats(self: *const Series) ?Stats {
        if (self.len == 0) return null;
        var sorted = self.buffer;
        std.sort.insertion(u64, sorted[0..self.len], {}, std.sort.asc(u64));

        var sum: u64 = 0;
        for (self.items()) |sample| sum += sample;

        const mid = self.len / 2;
        const median = if (self.len % 2 == 1)
            sorted[mid]
        else
            (sorted[mid - 1] + sorted[mid]) / 2;
        return .{
            .count = self.len,
            .min_ns = sorted[0],
            .max_ns = sorted[self.len - 1],
            .mean_ns = (sum + self.len / 2) / self.len,
            .median_ns = median,
        };
    }
};

pub const Outcome = union(enum) {
    ok: Series,
    /// Exit code of the failed command.
    failed: u8,
};

pub const Record = struct {
    /// Borrowed from the parsed line.
    target: []const u8,
    /// Borrowed from the parsed line.
    mode: []const u8,
    phase: Phase,
    outcome: Outcome,
};

pub fn parseRecord(line: []const u8) ParseError!Record {
    if (line.len > MAX_LINE_BYTES) return error.LineTooLong;
    var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const target = fields.next() orelse return error.MissingField;
    const mode = fields.next() orelse return error.MissingField;
    const phase_text = fields.next() orelse return error.MissingField;
    const phase = std.meta.stringToEnum(Phase, phase_text) orelse return error.InvalidPhase;
    const first = fields.next() orelse return error.MissingField;

    if (std.mem.eql(u8, first, "FAIL")) {
        const code_text = fields.next() orelse return error.MissingField;
        const code = std.fmt.parseInt(u8, code_text, 10) catch return error.InvalidExitCode;
        if (code == 0) return error.InvalidExitCode;
        if (fields.next() != null) return error.UnexpectedField;
        return .{ .target = target, .mode = mode, .phase = phase, .outcome = .{ .failed = code } };
    }

    var series: Series = .{};
    try series.append(try parseSeconds(first));
    // Terminates: every pass consumes a field, and `append` rejects overflow.
    while (fields.next()) |field| try series.append(try parseSeconds(field));
    return .{ .target = target, .mode = mode, .phase = phase, .outcome = .{ .ok = series } };
}

/// Parses unsigned decimal seconds such as `12`, `0.041` or `7.250` exactly.
pub fn parseSeconds(text: []const u8) error{ InvalidSeconds, SampleTooLarge }!u64 {
    const dot = std.mem.findScalar(u8, text, '.');
    const whole = text[0 .. dot orelse text.len];
    if (whole.len == 0) return error.InvalidSeconds;

    var seconds: u64 = 0;
    for (whole) |char| {
        if (!std.ascii.isDigit(char)) return error.InvalidSeconds;
        seconds = seconds * 10 + (char - '0');
        if (seconds > MAX_SAMPLE_NS / std.time.ns_per_s) return error.SampleTooLarge;
    }

    var fraction_ns: u64 = 0;
    if (dot) |index| {
        const digits = text[index + 1 ..];
        if (digits.len == 0 or digits.len > MAX_FRACTION_DIGITS) return error.InvalidSeconds;
        var scale: u64 = std.time.ns_per_s / 10;
        for (digits) |char| {
            if (!std.ascii.isDigit(char)) return error.InvalidSeconds;
            fraction_ns += (char - '0') * scale;
            scale /= 10;
        }
    }

    const total = seconds * std.time.ns_per_s + fraction_ns;
    if (total > MAX_SAMPLE_NS) return error.SampleTooLarge;
    return total;
}

/// Writes seconds with millisecond precision, rounded half up: `7.250s`.
pub fn writeSeconds(writer: *Writer, duration_ns: u64) Writer.Error!void {
    const half_ms = std.time.ns_per_ms / 2;
    const ms = duration_ns / std.time.ns_per_ms +
        @intFromBool(duration_ns % std.time.ns_per_ms >= half_ms);
    try writer.print("{d}.{d:0>3}s", .{ ms / 1000, ms % 1000 });
}

/// Writes how many times faster `candidate_ns` is than `baseline_ns`, rounded
/// down to one decimal: `12.5x`. Writes `n/a` when the candidate is zero.
pub fn writeSpeedup(writer: *Writer, baseline_ns: u64, candidate_ns: u64) Writer.Error!void {
    if (candidate_ns == 0) return writer.writeAll("n/a");
    const tenths = @as(u128, baseline_ns) * 10 / candidate_ns;
    try writer.print("{d}.{d}x", .{ tenths / 10, tenths % 10 });
}

pub fn writeTableHeader(writer: *Writer) Writer.Error!void {
    try writer.writeAll(
        \\| target | mode | phase | n | median | min | max |
        \\| --- | --- | --- | ---: | ---: | ---: | ---: |
        \\
    );
}

/// Writes one Markdown row matching `writeTableHeader`.
pub fn writeTableRow(writer: *Writer, record: *const Record) Writer.Error!void {
    try writer.print("| {s} | {s} | {t} | ", .{ record.target, record.mode, record.phase });
    switch (record.outcome) {
        .failed => |code| try writer.print("0 | FAIL (exit {d}) | - | - |\n", .{code}),
        .ok => |*series| {
            const stats = series.stats() orelse return writer.writeAll("0 | - | - | - |\n");
            try writer.print("{d} | ", .{stats.count});
            try writeSeconds(writer, stats.median_ns);
            try writer.writeAll(" | ");
            try writeSeconds(writer, stats.min_ns);
            try writer.writeAll(" | ");
            try writeSeconds(writer, stats.max_ns);
            try writer.writeAll(" |\n");
        },
    }
}

const testing = std.testing;

test "stats: odd and even counts, input order preserved" {
    var series: Series = .{};
    try testing.expectEqual(null, series.stats());
    for ([_]u64{ 30, 10, 21 }) |sample| try series.append(sample);
    try testing.expectEqual(
        Stats{ .count = 3, .min_ns = 10, .max_ns = 30, .mean_ns = 20, .median_ns = 21 },
        series.stats().?,
    );
    try series.append(40);
    // Sum 101 over 4 rounds to 25. The middle pair 21 and 30 rounds down to 25.
    try testing.expectEqual(
        Stats{ .count = 4, .min_ns = 10, .max_ns = 40, .mean_ns = 25, .median_ns = 25 },
        series.stats().?,
    );
    try testing.expectEqualSlices(u64, &.{ 30, 10, 21, 40 }, series.items());
}

test "series: full capacity at the largest sample does not overflow" {
    var series: Series = .{};
    try testing.expectError(error.SampleTooLarge, series.append(MAX_SAMPLE_NS + 1));
    for (0..MAX_SAMPLES) |_| try series.append(MAX_SAMPLE_NS);
    try testing.expectError(error.TooManySamples, series.append(1));
    const stats = series.stats().?;
    try testing.expectEqual(MAX_SAMPLE_NS, stats.mean_ns);
    try testing.expectEqual(MAX_SAMPLE_NS, stats.median_ns);
}

test "parseSeconds: exact values and rejects" {
    try testing.expectEqual(12 * std.time.ns_per_s, try parseSeconds("12"));
    try testing.expectEqual(41 * std.time.ns_per_ms, try parseSeconds("0.041"));
    try testing.expectEqual(1, try parseSeconds("0.000000001"));
    try testing.expectEqual(MAX_SAMPLE_NS, try parseSeconds("86400"));
    for ([_][]const u8{ "", ".", ".5", "5.", "-1", "1e3", "1.2.3", "0.0000000001" }) |text| {
        try testing.expectError(error.InvalidSeconds, parseSeconds(text));
    }
    for ([_][]const u8{ "86400.1", "86401", "99999999999999999999999" }) |text| {
        try testing.expectError(error.SampleTooLarge, parseSeconds(text));
    }
}

test "parseRecord: samples and failures" {
    const good = try parseRecord("lib_a self warm 5.273 5.100\r\n");
    try testing.expectEqualStrings("lib_a", good.target);
    try testing.expectEqualStrings("self", good.mode);
    try testing.expectEqual(Phase.warm, good.phase);
    try testing.expectEqualSlices(u64, &.{ 5_273_000_000, 5_100_000_000 }, good.outcome.ok.items());

    const failed = try parseRecord("lib_b self_inc cold FAIL 1");
    try testing.expectEqual(1, failed.outcome.failed);
}

test "parseRecord: rejects malformed lines" {
    try testing.expectError(error.MissingField, parseRecord(""));
    try testing.expectError(error.MissingField, parseRecord("a b cold"));
    try testing.expectError(error.MissingField, parseRecord("a b cold FAIL"));
    try testing.expectError(error.InvalidPhase, parseRecord("a b tepid 1"));
    try testing.expectError(error.InvalidExitCode, parseRecord("a b cold FAIL 0"));
    try testing.expectError(error.InvalidExitCode, parseRecord("a b cold FAIL 256"));
    try testing.expectError(error.UnexpectedField, parseRecord("a b cold FAIL 1 2"));
    try testing.expectError(error.InvalidSeconds, parseRecord("a b cold 1 FAIL"));

    const prefix = "a b cold";
    const extra: [MAX_SAMPLES + 1][2]u8 = @splat(" 1".*);
    var line: [prefix.len + @sizeOf(@TypeOf(extra))]u8 = undefined;
    @memcpy(line[0..prefix.len], prefix);
    @memcpy(line[prefix.len..], std.mem.asBytes(&extra));
    try testing.expectError(error.TooManySamples, parseRecord(&line));
    const at_limit = try parseRecord(line[0 .. line.len - 2]);
    try testing.expectEqual(MAX_SAMPLES, at_limit.outcome.ok.len);

    const long: [MAX_LINE_BYTES + 1]u8 = @splat(' ');
    try testing.expectError(error.LineTooLong, parseRecord(&long));
}

test "writeSeconds and writeSpeedup" {
    var buffer: [64]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try writeSeconds(&writer, 1_999_500_000);
    try writer.writeByte(' ');
    try writeSeconds(&writer, 41_499_999);
    try writer.writeByte(' ');
    try writeSpeedup(&writer, 10_000, 800);
    try writer.writeByte(' ');
    try writeSpeedup(&writer, 1, 0);
    try testing.expectEqualStrings("2.000s 0.041s 12.5x n/a", writer.buffered());
}

test "table: exact output through a leak-checked buffer" {
    const gpa = testing.allocator;
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();

    // The records borrow from a heap line, so a hidden copy would be reported.
    const line = try gpa.dupe(u8, "lib_a self cold 5.8 5.7 6.0");
    defer gpa.free(line);
    try writeTableHeader(&out.writer);
    try writeTableRow(&out.writer, &try parseRecord(line));
    try writeTableRow(&out.writer, &try parseRecord("lib_b self_inc cold FAIL 1"));
    try testing.expectEqualStrings(
        \\| target | mode | phase | n | median | min | max |
        \\| --- | --- | --- | ---: | ---: | ---: | ---: |
        \\| lib_a | self | cold | 3 | 5.800s | 5.700s | 6.000s |
        \\| lib_b | self_inc | cold | 0 | FAIL (exit 1) | - | - |
        \\
    , out.written());
}

test "table: a full output buffer is reported" {
    var buffer: [8]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try testing.expectError(error.WriteFailed, writeTableHeader(&writer));
}
