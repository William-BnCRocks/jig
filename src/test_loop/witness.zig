//! Checks that tests notice changes: mutates operators and literals on changed
//! lines, one at a time, runs a test command against each mutant, and reports
//! the mutants that no test caught. Files are restored byte for byte, except
//! that edits made by others while a mutant runs are kept and reported.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Tag = std.zig.Token.Tag;
const failure_record = @import("failure_record.zig");
const runner = @import("runner.zig");

/// Default number of mutants executed per run.
pub const MAX_MUTATIONS: u32 = 32;
/// Largest budget a caller may request.
pub const MAX_MUTATIONS_LIMIT: u32 = 1024;
pub const MAX_RANGES: usize = 4096;
pub const MAX_FILES: usize = 64;
pub const MAX_SOURCE_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_DIFF_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_COMMAND_BYTES: usize = 16 * 1024;
pub const MAX_SNIPPET_BYTES: usize = 160;
pub const MAX_RESTORE_ATTEMPTS: u32 = 3;
/// Trailing output kept per stream when the command itself breaks.
pub const MAX_FAILURE_OUTPUT_BYTES: usize = 4096;

/// Inclusive, 1-based lines of one file. The path is borrowed.
pub const LineRange = struct {
    path: []const u8,
    start: u32,
    end: u32,
};

/// Parses `file:start-end` or `file:line`.
pub fn parseRange(text: []const u8) error{InvalidRange}!LineRange {
    const path, const lines = std.mem.cutScalarLast(u8, text, ':') orelse
        return error.InvalidRange;
    const start_text, const end_text = std.mem.cutScalar(u8, lines, '-') orelse
        .{ lines, lines };
    const start = std.fmt.parseUnsigned(u32, start_text, 10) catch return error.InvalidRange;
    const end = std.fmt.parseUnsigned(u32, end_text, 10) catch return error.InvalidRange;
    if (path.len == 0 or start == 0 or end < start) return error.InvalidRange;
    return .{ .path = path, .start = start, .end = end };
}

const Hunk = struct {
    old_left: u32,
    new_left: u32,
    new_line: u32,
};

/// Appends the added lines of every Zig file in a unified diff. Paths are
/// borrowed from `diff` and are relative to the directory it was made in.
pub fn parseDiff(gpa: Allocator, diff: []const u8, ranges: *std.ArrayList(LineRange)) !void {
    if (diff.len > MAX_DIFF_BYTES) return error.DiffTooLarge;
    var git_header: []const u8 = "";
    var old: []const u8 = "";
    var convention: PathConvention = .unknown;
    var path: ?[]const u8 = null;
    var hunk: Hunk = .{ .old_left = 0, .new_left = 0, .new_line = 0 };
    var lines = std.mem.splitScalar(u8, diff, '\n');
    while (lines.next()) |line| {
        if (hunk.old_left > 0 or hunk.new_left > 0) {
            const added = try advanceHunk(&hunk, line, lines.peek() == null);
            if (added) |line_number| {
                if (path) |p| try appendLine(gpa, ranges, p, line_number);
            }
        } else if (std.mem.cutPrefix(u8, line, "diff --git ")) |rest| {
            git_header = std.mem.trimEnd(u8, rest, "\r");
        } else if (std.mem.cutPrefix(u8, line, "--- ")) |rest| {
            old = stripTimestamp(rest);
            path = null;
        } else if (std.mem.cutPrefix(u8, line, "+++ ")) |rest| {
            const new = stripTimestamp(rest);
            // A deletion names no new path, so it says nothing about prefixes.
            if (!isNullPath(new)) {
                convention = pathConvention(git_header, old, new, convention);
                if (convention == .unknown) return error.AmbiguousDiffPath;
            }
            path = try diffPath(new, convention == .prefixed);
            git_header = "";
            old = "";
        } else if (std.mem.startsWith(u8, line, "@@@")) {
            return error.UnsupportedDiff;
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            hunk = try parseHunkHeader(line);
        }
    }
    if (hunk.old_left > 0 or hunk.new_left > 0) return error.TruncatedDiff;
}

/// Consumes one hunk body line. Returns its new line number if it was added.
fn advanceHunk(hunk: *Hunk, line: []const u8, is_last: bool) !?u32 {
    // The empty piece after a final newline is not a body line.
    if (line.len == 0 and is_last) return error.TruncatedDiff;
    // Some tools strip the trailing space of an empty context line.
    const marker: u8 = if (line.len == 0) ' ' else line[0];
    switch (marker) {
        '+' => {
            if (hunk.new_left == 0) return error.InvalidDiff;
            hunk.new_left -= 1;
            defer hunk.new_line += 1;
            return hunk.new_line;
        },
        '-' => {
            if (hunk.old_left == 0) return error.InvalidDiff;
            hunk.old_left -= 1;
        },
        ' ', '\r' => {
            if (hunk.old_left == 0 or hunk.new_left == 0) return error.InvalidDiff;
            hunk.old_left -= 1;
            hunk.new_left -= 1;
            hunk.new_line += 1;
        },
        '\\' => {},
        else => return error.InvalidDiff,
    }
    return null;
}

/// Parses `@@ -old[,count] +new[,count] @@`.
fn parseHunkHeader(line: []const u8) error{InvalidDiff}!Hunk {
    var words = std.mem.tokenizeScalar(u8, line, ' ');
    _ = words.next();
    const old = try parseHunkSpan(words.next() orelse "", "-");
    const new = try parseHunkSpan(words.next() orelse "", "+");
    const close = words.next() orelse "";
    if (!std.mem.startsWith(u8, close, "@@")) return error.InvalidDiff;
    // Keeps line arithmetic within u32 for hostile headers.
    _ = std.math.add(u32, new.start, new.count) catch return error.InvalidDiff;
    return .{ .old_left = old.count, .new_left = new.count, .new_line = new.start };
}

const HunkSpan = struct { start: u32, count: u32 };

fn parseHunkSpan(word: []const u8, sign: []const u8) error{InvalidDiff}!HunkSpan {
    const span = std.mem.cutPrefix(u8, word, sign) orelse return error.InvalidDiff;
    const start, const count = std.mem.cutScalar(u8, span, ',') orelse .{ span, "1" };
    return .{
        .start = std.fmt.parseUnsigned(u32, start, 10) catch return error.InvalidDiff,
        .count = std.fmt.parseUnsigned(u32, count, 10) catch return error.InvalidDiff,
    };
}

fn stripTimestamp(raw: []const u8) []const u8 {
    const without_time, _ = std.mem.cutScalar(u8, raw, '\t') orelse .{ raw, "" };
    return std.mem.trimEnd(u8, without_time, "\r");
}

fn isNullPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/dev/null");
}

/// Whether the paths of a diff start with `a/` and `b/` prefixes.
const PathConvention = enum { unknown, prefixed, unprefixed };

/// Decides whether the `b/` that starts `new` is a diff prefix or a directory.
/// For a new file the old path cannot tell, so the git header decides. Without
/// one, the previous file in the diff does. The result is `.unknown` when there
/// is no such file either: both readings may name real files, so never guess.
fn pathConvention(
    git_header: []const u8,
    old: []const u8,
    new: []const u8,
    previous: PathConvention,
) PathConvention {
    if (!std.mem.startsWith(u8, new, "b/")) return .unprefixed;
    if (!isNullPath(old)) return if (std.mem.startsWith(u8, old, "a/")) .prefixed else .unprefixed;
    if (git_header.len == 0) return previous;
    // Without prefixes, the header of a new file repeats the same path.
    const repeated = git_header.len == 2 * new.len + 1 and
        std.mem.startsWith(u8, git_header, new) and
        git_header[new.len] == ' ' and
        std.mem.endsWith(u8, git_header, new);
    return if (repeated) .unprefixed else .prefixed;
}

/// Returns null for files that are not mutated: deletions and non-Zig files.
fn diffPath(raw: []const u8, prefixed: bool) error{UnsafePath}!?[]const u8 {
    // Quoted paths contain escapes; no Zig source needs them, so refuse.
    if (std.mem.startsWith(u8, raw, "\"")) return error.UnsafePath;
    if (isNullPath(raw)) return null;
    const path = if (prefixed) std.mem.cutPrefix(u8, raw, "b/") orelse raw else raw;
    if (!isZigPath(path)) return null;
    // A diff may come from elsewhere, so it must not reach outside this tree.
    if (std.fs.path.isAbsolute(path)) return error.UnsafePath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.UnsafePath;
    }
    return path;
}

fn isZigPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zig");
}

/// Extends the previous range when `line` directly follows it.
fn appendLine(
    gpa: Allocator,
    ranges: *std.ArrayList(LineRange),
    path: []const u8,
    line: u32,
) !void {
    if (ranges.items.len > 0) {
        const last = &ranges.items[ranges.items.len - 1];
        if (std.mem.eql(u8, last.path, path) and last.end + 1 == line) {
            last.end = line;
            return;
        }
    }
    if (ranges.items.len >= MAX_RANGES) return error.TooManyRanges;
    try ranges.append(gpa, .{ .path = path, .start = line, .end = line });
}

/// Replacement of `len` source bytes at `offset`. `line` and `column` are
/// 1-based; columns count bytes.
pub const Mutation = struct {
    offset: u32,
    len: u32,
    line: u32,
    column: u32,
    replacement: []const u8,
};

/// Appends mutations on lines covered by `ranges` entries for `path`, in
/// source order, until `mutations` holds `max` entries. Returns how many
/// exist, including those beyond `max`.
pub fn generate(
    gpa: Allocator,
    source: [:0]const u8,
    path: []const u8,
    ranges: []const LineRange,
    max: usize,
    mutations: *std.ArrayList(Mutation),
) Allocator.Error!u32 {
    var tokenizer: std.zig.Tokenizer = .init(source);
    var previous: Tag = .invalid;
    var line: u32 = 1;
    var line_start: usize = 0;
    var scanned: usize = 0;
    var found: u32 = 0;
    // Every token consumes at least one byte, so this loop is bounded.
    var token = tokenizer.next();
    while (token.tag != .eof) {
        const next = tokenizer.next();
        defer {
            previous = token.tag;
            token = next;
        }
        const start = token.loc.start;
        while (std.mem.findScalarPos(u8, source[0..start], scanned, '\n')) |newline| {
            line += 1;
            scanned = newline + 1;
            line_start = scanned;
        }
        const text = source[start..token.loc.end];
        const next_text = source[next.loc.start..next.loc.end];
        const replacement = replacementFor(token.tag, text, previous, next.tag, next_text) orelse
            continue;
        if (!covers(ranges, path, line)) continue;
        found += 1;
        if (mutations.items.len >= max) continue;
        try mutations.append(gpa, .{
            .offset = @intCast(start),
            .len = @intCast(text.len),
            .line = line,
            .column = @intCast(start - line_start + 1),
            .replacement = replacement,
        });
    }
    return found;
}

/// Working on tokens means comments and string literals are never mutated, and
/// lookalikes such as `<<`, `=>`, and `+=` are never confused for operators.
fn replacementFor(
    tag: Tag,
    text: []const u8,
    previous: Tag,
    next: Tag,
    next_text: []const u8,
) ?[]const u8 {
    return switch (tag) {
        .equal_equal => "!=",
        .bang_equal => "==",
        .angle_bracket_left => "<=",
        .angle_bracket_left_equal => "<",
        .angle_bracket_right => ">=",
        .angle_bracket_right_equal => ">",
        .plus, .minus => blk: {
            if (next != .number_literal or !std.mem.eql(u8, next_text, "1")) break :blk null;
            if (!endsOperand(previous)) break :blk null;
            break :blk if (tag == .plus) "-" else "+";
        },
        .identifier => blk: {
            // `.true` is a field or enum literal, not the boolean.
            if (previous == .period) break :blk null;
            if (std.mem.eql(u8, text, "true")) break :blk "false";
            if (std.mem.eql(u8, text, "false")) break :blk "true";
            break :blk null;
        },
        else => null,
    };
}

/// Distinguishes binary `a - 1` from the literal `-1`.
fn endsOperand(tag: Tag) bool {
    return switch (tag) {
        .identifier,
        .number_literal,
        .char_literal,
        .r_paren,
        .r_bracket,
        .r_brace,
        .period_asterisk,
        .question_mark,
        => true,
        else => false,
    };
}

fn covers(ranges: []const LineRange, path: []const u8, line: u32) bool {
    for (ranges) |range| {
        if (line >= range.start and line <= range.end and std.mem.eql(u8, range.path, path)) {
            return true;
        }
    }
    return false;
}

pub const Verdict = enum { killed, survived, compile_error, timeout };

pub const Survivor = struct {
    path: []const u8,
    line: u32,
    column: u32,
    original: []const u8,
    mutated: []const u8,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    survivors: []const Survivor = &.{},
    /// Mutations found on the changed lines.
    generated: u32 = 0,
    counts: std.EnumArray(Verdict, u32) = .initFill(0),

    pub fn deinit(report: *Report) void {
        report.arena.deinit();
        report.* = undefined;
    }

    pub fn tested(report: *const Report) u32 {
        var total: u32 = 0;
        for (report.counts.values) |count| total += count;
        return total;
    }

    /// Mutations left out because of the budget.
    pub fn notRun(report: *const Report) u32 {
        return report.generated - report.tested();
    }

    pub fn write(
        report: *const Report,
        w: *Io.Writer,
        format: failure_record.Format,
    ) Io.Writer.Error!void {
        switch (format) {
            .text => try report.writeText(w),
            .json => try report.writeJson(w),
        }
    }

    fn writeText(report: *const Report, w: *Io.Writer) Io.Writer.Error!void {
        for (report.survivors) |survivor| {
            try w.print("SURVIVED {s}:{d}:{d}: `", .{
                survivor.path, survivor.line, survivor.column,
            });
            try failure_record.writeTextEscaped(w, survivor.original);
            try w.writeAll("` -> `");
            try failure_record.writeTextEscaped(w, survivor.mutated);
            try w.writeAll("`\n");
        }
        try w.print("witness: {d} tested", .{report.tested()});
        for (std.enums.values(Verdict)) |verdict| {
            try w.print(", {d} {t}", .{ report.counts.get(verdict), verdict });
        }
        try w.print(", {d} not run; files restored\n", .{report.notRun()});
    }

    fn writeJson(report: *const Report, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{{\"tested\":{d}", .{report.tested()});
        for (std.enums.values(Verdict)) |verdict| {
            try w.print(",\"{t}\":{d}", .{ verdict, report.counts.get(verdict) });
        }
        try w.print(",\"not_run\":{d},\"restored\":true,\"survivors\":[", .{report.notRun()});
        for (report.survivors, 0..) |survivor, index| {
            if (index > 0) try w.writeByte(',');
            try w.writeAll("{\"file\":");
            try failure_record.writeJsonString(w, survivor.path);
            try w.print(",\"line\":{d},\"column\":{d},\"original\":", .{
                survivor.line, survivor.column,
            });
            try failure_record.writeJsonString(w, survivor.original);
            try w.writeAll(",\"mutated\":");
            try failure_record.writeJsonString(w, survivor.mutated);
            try w.writeByte('}');
        }
        try w.writeAll("]}\n");
    }
};

/// How the command broke, and the end of what it printed.
pub const CommandFailure = struct {
    term: std.process.Child.Term = .{ .exited = 0 },
    /// Standard output, then standard error.
    buffers: [2][MAX_FAILURE_OUTPUT_BYTES]u8 = undefined,
    lens: [2]usize = .{ 0, 0 },

    fn record(
        failure: *CommandFailure,
        term: std.process.Child.Term,
        captures: *const [2]runner.Capture,
    ) void {
        failure.term = term;
        for (captures, &failure.buffers, &failure.lens) |*capture, *buffer, *len| {
            const tail = capture.tail();
            len.* = @min(tail.len, buffer.len);
            @memcpy(buffer[0..len.*], tail[tail.len - len.* ..]);
        }
    }

    /// Writes the kept output line by line, without control sequences.
    pub fn writeOutput(failure: *const CommandFailure, w: *Io.Writer) Io.Writer.Error!void {
        for (&failure.buffers, failure.lens) |*buffer, len| {
            const text = std.mem.trimEnd(u8, buffer[0..len], "\n");
            if (text.len == 0) continue;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                try failure_record.writeTextEscaped(w, line);
                try w.writeByte('\n');
            }
        }
    }
};

pub const Options = struct {
    ranges: []const LineRange,
    /// Shell command that exits 0 when the tests pass.
    command: []const u8,
    max_mutations: u32 = MAX_MUTATIONS,
    /// Limit for each execution of the command.
    timeout_ms: u32 = runner.DEFAULT_TIMEOUT_MS,
    /// Directory that paths are relative to and the command runs in.
    dir: Io.Dir = .cwd(),
    /// When set to true by a signal handler, the run stops and restores.
    interrupt: ?*const std.atomic.Value(bool) = null,
    /// Receives the path being processed, for error messages.
    current_path: ?*[]const u8 = null,
    /// Receives the mutation being tested, for error messages.
    current_mutation: ?*?Mutation = null,
    /// Receives the details of `error.CommandNotExecutable` and
    /// `error.CommandTerminated`.
    command_failure: ?*CommandFailure = null,
};

const SourceFile = struct {
    path: []const u8,
    original: [:0]const u8,
    mutations: []const Mutation,
};

/// Runs the command once unmodified, which must pass even when there is nothing
/// to mutate, then once per mutant. Every file holds its original bytes when
/// this returns, whether or not it returns an error, with two exceptions:
/// `error.RestoreFailed`, and `error.RestoreConflict` when the file was edited
/// while a mutant ran. The edited file is then left alone and may still contain
/// the mutation. `error.CommandNotExecutable` means the shell could not find or
/// execute the command, and `error.CommandTerminated` that the shell did not
/// exit normally, so the run says nothing about the tests.
pub fn run(gpa: Allocator, io: Io, options: Options) !Report {
    if (options.command.len == 0 or options.command.len > MAX_COMMAND_BYTES) {
        return error.InvalidCommand;
    }
    if (options.ranges.len > MAX_RANGES) return error.TooManyRanges;
    const budget = @min(options.max_mutations, MAX_MUTATIONS_LIMIT);

    var report: Report = .{ .arena = .init(gpa) };
    errdefer report.arena.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const files = try plan(scratch.allocator(), io, options, budget, &report.generated);

    switch (try runCommand(gpa, io, options)) {
        .survived => {},
        .timeout => return error.BaselineTimeout,
        .killed, .compile_error => return error.BaselineFailed,
    }

    var survivors: std.ArrayList(Survivor) = .empty;
    for (files) |file| {
        if (options.current_path) |current| current.* = file.path;
        for (file.mutations) |mutation| {
            if (options.current_mutation) |current| current.* = mutation;
            const verdict = try runMutant(gpa, io, options, file, mutation);
            report.counts.getPtr(verdict).* += 1;
            if (verdict != .survived) continue;
            const arena = report.arena.allocator();
            try survivors.append(arena, try describe(arena, file, mutation));
        }
    }
    report.survivors = survivors.items;
    return report;
}

/// Loads each distinct file once and selects its mutations within the budget.
fn plan(
    arena: Allocator,
    io: Io,
    options: Options,
    budget: u32,
    generated: *u32,
) ![]const SourceFile {
    var files: std.ArrayList(SourceFile) = .empty;
    var remaining: usize = budget;
    ranges: for (options.ranges) |range| {
        for (files.items) |file| {
            if (std.mem.eql(u8, file.path, range.path)) continue :ranges;
        }
        if (options.current_path) |current| current.* = range.path;
        if (!isZigPath(range.path)) return error.UnsupportedFile;
        if (files.items.len >= MAX_FILES) return error.TooManyFiles;
        const source = try options.dir.readFileAllocOptions(
            io,
            range.path,
            arena,
            .limited(MAX_SOURCE_BYTES),
            .of(u8),
            0,
        );
        try checkRanges(source, range.path, options.ranges);
        var mutations: std.ArrayList(Mutation) = .empty;
        generated.* += try generate(
            arena,
            source,
            range.path,
            options.ranges,
            remaining,
            &mutations,
        );
        remaining -= mutations.items.len;
        try files.append(arena, .{
            .path = range.path,
            .original = source,
            .mutations = mutations.items,
        });
    }
    return files.items;
}

/// A range past the end means the range or diff does not match the file.
fn checkRanges(source: []const u8, path: []const u8, ranges: []const LineRange) !void {
    var line_count: usize = std.mem.countScalar(u8, source, '\n');
    if (source.len > 0 and source[source.len - 1] != '\n') line_count += 1;
    for (ranges) |range| {
        if (std.mem.eql(u8, range.path, path) and range.end > line_count) {
            return error.RangePastEnd;
        }
    }
}

fn runMutant(
    gpa: Allocator,
    io: Io,
    options: Options,
    file: SourceFile,
    mutation: Mutation,
) !Verdict {
    const mutated = try std.mem.concat(gpa, u8, &.{
        file.original[0..mutation.offset],
        mutation.replacement,
        file.original[mutation.offset + mutation.len ..],
    });
    defer gpa.free(mutated);
    // Refuse to overwrite edits made by the command or by someone else.
    if (!try holds(io, options.dir, file.path, file.original)) return error.FileChanged;

    // From the first write on, errors are held back until after the restore.
    var partial = false;
    const verdict = if (overwrite(io, options.dir, file.path, mutated)) |_|
        runCommand(gpa, io, options)
    else |err| failed: {
        partial = true;
        break :failed err;
    };
    try restore(io, options.dir, file.path, file.original, mutated, partial);
    return verdict;
}

/// Puts the original bytes back and verifies them. Only replaces the mutant or
/// a missing file; any other contents are someone's edit and are kept. `partial`
/// means that writing the mutant failed, so unknown contents are our own.
fn restore(
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    original: []const u8,
    mutated: []const u8,
    partial: bool,
) error{ RestoreFailed, RestoreConflict }!void {
    var ours = partial;
    for (0..MAX_RESTORE_ATTEMPTS) |_| {
        if (holds(io, dir, path, original)) |restored| {
            if (restored) return;
            if (!ours and !(holds(io, dir, path, mutated) catch continue)) {
                return error.RestoreConflict;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => continue,
        }
        // After a failed write, the unknown contents are our own.
        ours = true;
        overwrite(io, dir, path, original) catch continue;
        ours = false;
        if (holds(io, dir, path, original) catch continue) return;
        // The write succeeded, so a mismatch is a newer edit.
        return error.RestoreConflict;
    }
    return error.RestoreFailed;
}

/// Replaces file contents in place. Truncating last rather than first means a
/// full disk cannot leave the file empty.
fn overwrite(io: Io, dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
    const file = try dir.createFile(io, path, .{ .truncate = false });
    defer file.close(io);
    try file.writePositionalAll(io, bytes, 0);
    try file.setLength(io, bytes.len);
}

/// Compares file contents to `expected` without allocating.
fn holds(io: Io, dir: Io.Dir, path: []const u8, expected: []const u8) !bool {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    if (try file.length(io) != expected.len) return false;
    var chunk: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < expected.len) {
        const count = try file.readPositionalAll(io, &chunk, offset);
        if (count == 0 or count > expected.len - offset) return false;
        if (!std.mem.eql(u8, chunk[0..count], expected[offset..][0..count])) return false;
        offset += count;
    }
    return true;
}

fn runCommand(gpa: Allocator, io: Io, options: Options) !Verdict {
    // The outer shell outlives the command and keeps the output pipes open, so
    // the time limit holds even if the command redirects its own output.
    const script = try std.mem.concat(gpa, u8, &.{ "(\n", options.command, "\n)\nexit $?\n" });
    defer gpa.free(script);
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .cwd = .{ .dir = options.dir },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // A separate group lets a timeout stop everything the shell started.
        .pgid = 0,
    });
    defer runner.terminate(&child, io, .group);

    var streams: Io.File.MultiReader.Buffer(2) = undefined;
    var output: Io.File.MultiReader = undefined;
    output.init(gpa, io, streams.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer output.deinit();
    var captures: [2]runner.Capture = .{ .{}, .{} };
    defer for (&captures) |*capture| capture.deinit(gpa);

    const limits: runner.Limits = .after(io, options.timeout_ms, options.interrupt);
    while (runner.fill(io, &output, &limits)) |_| {
        for (&captures, 0..) |*capture, index| {
            try capture.absorb(gpa, output.reader(index));
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => return .timeout,
        else => |e| return e,
    }
    try output.checkAnyError();

    const term = try child.wait(io);
    if (term.success()) return .survived;
    // Checked first: a broken command may still print compiler diagnostics.
    checkTerm(term) catch |err| {
        if (options.command_failure) |failure| failure.record(term, &captures);
        return err;
    };
    for (&captures) |*capture| {
        if (hasCompileError(capture.tail())) return .compile_error;
    }
    return .killed;
}

/// Shells exit with 126 when a command cannot be executed and with 127 when it
/// cannot be found. Neither means that a test ran and failed, and nor does an
/// abnormal end of the shell. A test process that crashes under the shell is
/// different: the shell then exits with 128 plus the signal number.
fn checkTerm(
    term: std.process.Child.Term,
) error{ CommandNotExecutable, CommandTerminated }!void {
    switch (term) {
        .exited => |code| if (code == 126 or code == 127) return error.CommandNotExecutable,
        .signal, .stopped, .unknown => return error.CommandTerminated,
    }
}

/// Looks for a compiler diagnostic: `path:line:column: error: message`.
fn hasCompileError(output: []const u8) bool {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const location, _ = std.mem.cut(u8, line, ": error: ") orelse continue;
        const rest, const column = std.mem.cutScalarLast(u8, location, ':') orelse continue;
        _, const row = std.mem.cutScalarLast(u8, rest, ':') orelse continue;
        _ = std.fmt.parseUnsigned(u32, column, 10) catch continue;
        _ = std.fmt.parseUnsigned(u32, row, 10) catch continue;
        return true;
    }
    return false;
}

/// Copies the affected line, before and after, into `arena`.
fn describe(arena: Allocator, file: SourceFile, mutation: Mutation) Allocator.Error!Survivor {
    const source = file.original;
    const offset = mutation.offset;
    const tail = offset + mutation.len;
    var start: usize = offset - (mutation.column - 1);
    while (start < offset and std.ascii.isWhitespace(source[start])) start += 1;
    // On very long lines, keep the mutated operator inside the snippet.
    start = @max(start, offset -| MAX_SNIPPET_BYTES / 2);
    const line_end = std.mem.findScalarPos(u8, source, tail, '\n') orelse source.len;
    const end = @min(line_end, start + MAX_SNIPPET_BYTES);
    return .{
        .path = try arena.dupe(u8, file.path),
        .line = mutation.line,
        .column = mutation.column,
        .original = try arena.dupe(u8, source[start..end]),
        .mutated = try std.mem.concat(arena, u8, &.{
            source[start..offset], mutation.replacement, source[tail..end],
        }),
    };
}

const testing = std.testing;

test "range parsing" {
    const range = try parseRange("src/a:b.zig:3-7");
    try testing.expectEqualStrings("src/a:b.zig", range.path);
    try testing.expectEqual(3, range.start);
    try testing.expectEqual(7, range.end);
    try testing.expectEqual(9, (try parseRange("a.zig:9")).end);
    for ([_][]const u8{ "a.zig", ":1-2", "a.zig:0-2", "a.zig:3-2", "a.zig:x", "a.zig:1-" }) |bad| {
        try testing.expectError(error.InvalidRange, parseRange(bad));
    }
}

fn expectDiff(diff: []const u8, expected: []const LineRange) !void {
    var ranges: std.ArrayList(LineRange) = .empty;
    defer ranges.deinit(testing.allocator);
    try parseDiff(testing.allocator, diff, &ranges);
    try testing.expectEqual(expected.len, ranges.items.len);
    for (expected, ranges.items) |want, got| {
        try testing.expectEqualStrings(want.path, got.path);
        try testing.expectEqual(want.start, got.start);
        try testing.expectEqual(want.end, got.end);
    }
}

test "diff parsing keeps only added lines of Zig files" {
    try expectDiff(
        \\diff --git a/src/a.zig b/src/a.zig
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -1,3 +1,4 @@ fn f() void {
        \\ one
        \\-two
        \\+++ two
        \\+three
        \\ four
        \\@@ -20 +21 @@
        \\-x
        \\+y
        \\\ No newline at end of file
        \\diff --git a/README.md b/README.md
        \\--- a/README.md
        \\+++ b/README.md
        \\@@ -0,0 +1 @@
        \\+text
        \\--- a/gone.zig
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-gone
        \\--- /dev/null
        \\+++ b/new.zig
        \\@@ -0,0 +1,2 @@
        \\+a
        \\+b
        \\
    , &.{
        .{ .path = "src/a.zig", .start = 2, .end = 3 },
        .{ .path = "src/a.zig", .start = 21, .end = 21 },
        .{ .path = "new.zig", .start = 1, .end = 2 },
    });
}

test "diff parsing keeps unprefixed paths and drops timestamps" {
    try expectDiff("--- b/x.zig\t2026\n+++ b/x.zig\t2026\n@@ -1 +1 @@\n-a\n+b\n", &.{
        .{ .path = "b/x.zig", .start = 1, .end = 1 },
    });
}

test "new-file diffs select the right path with and without prefixes" {
    const Case = struct { []const u8, []const u8 };
    const body = "@@ -0,0 +1 @@\n+a\n";
    const cases = [_]Case{
        .{ "src/x.zig", "--- /dev/null\n+++ src/x.zig\n" ++ body },
        .{ "src/x.zig", "--- /dev/null\t1970\n+++ src/x.zig\t2026\r\n" ++ body },
        .{ "bx.zig", "--- /dev/null\n+++ bx.zig\n" ++ body },
        // The git header tells a directory named `b` from a prefix.
        .{ "x.zig", "diff --git a/x.zig b/x.zig\n--- /dev/null\n+++ b/x.zig\n" ++ body },
        .{ "b/x.zig", "diff --git b/x.zig b/x.zig\n--- /dev/null\n+++ b/x.zig\n" ++ body },
        .{ "b/x.zig", "diff --git a/b/x.zig b/b/x.zig\n--- /dev/null\n+++ b/b/x.zig\n" ++ body },
    };
    for (cases) |case| {
        try expectDiff(case[1], &.{.{ .path = case[0], .start = 1, .end = 1 }});
    }
    // Without a git header, the previous file sets the convention.
    try expectDiff("--- c.zig\n+++ c.zig\n@@ -1 +1 @@\n-a\n+b\n" ++
        "--- /dev/null\n+++ b/x.zig\n" ++ body, &.{
        .{ .path = "c.zig", .start = 1, .end = 1 },
        .{ .path = "b/x.zig", .start = 1, .end = 1 },
    });
    try expectDiff("--- a/c.zig\n+++ b/c.zig\n@@ -1 +1 @@\n-a\n+b\n" ++
        "--- /dev/null\n+++ b/x.zig\n" ++ body, &.{
        .{ .path = "c.zig", .start = 1, .end = 1 },
        .{ .path = "x.zig", .start = 1, .end = 1 },
    });
}

test "an ambiguous new-file diff is rejected without mutating either file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const ok = 1 == 1;\n";
    const paths = [_][]const u8{ "src/x.zig", "b/src/x.zig" };
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.createDirPath(testing.io, "b/src");
    for (paths) |path| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = source });
    }
    const added = "@@ -0,0 +1 @@\n+" ++ source;
    const diffs = [_][]const u8{
        "--- /dev/null\n+++ b/src/x.zig\n" ++ added,
        "--- /dev/null\t1970\n+++ b/src/x.zig\t2026\r\n" ++ added,
        // A deletion does not establish a convention.
        "--- a/y.zig\n+++ /dev/null\n@@ -1 +0,0 @@\n-a\n" ++
            "--- /dev/null\n+++ b/src/x.zig\n" ++ added,
    };
    for (diffs) |diff| {
        var ranges: std.ArrayList(LineRange) = .empty;
        defer ranges.deinit(testing.allocator);
        const result = parseDiff(testing.allocator, diff, &ranges);
        try testing.expectError(error.AmbiguousDiffPath, result);
        // Neither reading of the path may be selected for mutation.
        try testing.expectEqual(0, ranges.items.len);
    }
    for (paths) |path| {
        try testing.expect(try holds(testing.io, tmp.dir, path, source));
    }
}

test "diff parsing rejects malformed and unsafe input" {
    const Case = struct { anyerror, []const u8 };
    const cases = [_]Case{
        .{ error.TruncatedDiff, "--- a/x.zig\n+++ b/x.zig\n@@ -1,2 +1,2 @@\n a\n" },
        .{ error.InvalidDiff, "@@ -1 +x @@\n" },
        .{ error.InvalidDiff, "@@ -1 +4294967295,2 @@\n" },
        .{ error.InvalidDiff, "@@ -1 +1 @@\n?\n" },
        .{ error.UnsupportedDiff, "@@@ -1 -1 +1 @@@\n" },
        .{ error.UnsafePath, "--- a/x.zig\n+++ b/../x.zig\n" },
        .{ error.UnsafePath, "--- /x.zig\n+++ /x.zig\n" },
    };
    for (cases) |case| {
        var ranges: std.ArrayList(LineRange) = .empty;
        defer ranges.deinit(testing.allocator);
        try testing.expectError(case[0], parseDiff(testing.allocator, case[1], &ranges));
    }
}

test "diff parsing bounds the number of ranges" {
    var ranges: std.ArrayList(LineRange) = .empty;
    defer ranges.deinit(testing.allocator);
    for (0..MAX_RANGES) |index| {
        try appendLine(testing.allocator, &ranges, "a.zig", @intCast(2 * index + 1));
    }
    const result = appendLine(testing.allocator, &ranges, "a.zig", 1);
    try testing.expectError(error.TooManyRanges, result);
}

fn expectReplacements(line: [:0]const u8, expected: []const []const u8) !void {
    var mutations: std.ArrayList(Mutation) = .empty;
    defer mutations.deinit(testing.allocator);
    const range: LineRange = .{ .path = "a.zig", .start = 1, .end = 100 };
    const found = try generate(testing.allocator, line, "a.zig", &.{range}, 100, &mutations);
    try testing.expectEqual(expected.len, found);
    for (expected, mutations.items) |want, got| {
        try testing.expectEqualStrings(want, got.replacement);
    }
}

test "every supported mutation is generated in source order" {
    try expectReplacements(
        "a == b; a != b; a < b; a <= b; a > b; a >= b; true; false; a + 1; a - 1;",
        &.{ "!=", "==", "<=", "<", ">=", ">", "false", "true", "-", "+" },
    );
}

test "comments, strings, and lookalike tokens are skipped" {
    try expectReplacements("// a == b true\n/// a < b\n//! false", &.{});
    try expectReplacements("f(\"a == b + 1 true\", '<');\nconst s =\n    \\\\a != b\n;", &.{});
    try expectReplacements("a << b; a >> b; x => y; a += 1; a -= 1; a +% 1; a -| 1;", &.{});
    try expectReplacements("x = -1; return - 1; a + 10; a - 1.5; .true; @\"true\"; truest;", &.{});
}

test "mutations are limited to covered lines and the budget" {
    const source = "a == b\nc == d\n  e == f == g\n";
    const ranges = [_]LineRange{
        .{ .path = "a.zig", .start = 2, .end = 3 },
        .{ .path = "a.zig", .start = 3, .end = 3 },
        .{ .path = "other.zig", .start = 1, .end = 1 },
    };
    var mutations: std.ArrayList(Mutation) = .empty;
    defer mutations.deinit(testing.allocator);
    const found = try generate(testing.allocator, source, "a.zig", &ranges, 2, &mutations);
    try testing.expectEqual(3, found);
    try testing.expectEqual(2, mutations.items.len);
    try testing.expectEqual(2, mutations.items[0].line);
    try testing.expectEqual(3, mutations.items[1].line);
    try testing.expectEqual(5, mutations.items[1].column);
}

test "compile errors are recognized by location" {
    try testing.expect(hasCompileError("ok\nsrc/a.zig:3:9: error: expected type\n"));
    try testing.expect(!hasCompileError("error: 'a.test.b' failed\na.zig:3:9: note: x"));
    try testing.expect(!hasCompileError("worker: error: bad thing"));
}

const fixture = "const limit = 1;\nfn f(a: u8) bool {\n    return a == 1;\n}\n";

fn expectFixtureIntact(dir: Io.Dir) !void {
    var buffer: [fixture.len + 1]u8 = undefined;
    try testing.expectEqualStrings(fixture, try dir.readFile(testing.io, "a.zig", &buffer));
}

fn runFixture(dir: Io.Dir, command: []const u8, timeout_ms: u32) !Report {
    try dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = fixture });
    return run(testing.allocator, testing.io, .{
        .ranges = &.{.{ .path = "a.zig", .start = 1, .end = 4 }},
        .command = command,
        .timeout_ms = timeout_ms,
        .dir = dir,
    });
}

test "verdicts are classified and files restored" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const Case = struct { Verdict, []const u8, u32 };
    const cases = [_]Case{
        .{ .survived, "true", 30_000 },
        .{ .killed, "grep -q 'a == 1' a.zig", 30_000 },
        .{ .compile_error, "grep -q 'a == 1' a.zig || { echo a.zig:3:5: error: x; exit 1; }", 30_000 },
        // Redirecting all output must not defeat the time limit.
        .{ .timeout, "grep -q 'a == 1' a.zig || exec sleep 30 >/dev/null 2>&1", 1_000 },
        // The command may damage or remove the mutant.
        .{ .killed, "grep -q 'a == 1' a.zig || { rm a.zig; exit 1; }", 30_000 },
    };
    for (cases) |case| {
        var report = try runFixture(tmp.dir, case[1], case[2]);
        defer report.deinit();
        try testing.expectEqual(1, report.tested());
        try testing.expectEqual(1, report.counts.get(case[0]));
        try expectFixtureIntact(tmp.dir);
    }
}

test "survivors are reported as text and json" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var report = try runFixture(tmp.dir, "true", 30_000);
    defer report.deinit();

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try report.write(&out.writer, .text);
    try testing.expectEqualStrings(
        \\SURVIVED a.zig:3:14: `return a == 1;` -> `return a != 1;`
        \\witness: 1 tested, 0 killed, 1 survived, 0 compile_error, 0 timeout, 0 not run; files restored
        \\
    , out.written());

    out.clearRetainingCapacity();
    try report.write(&out.writer, .json);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(1, parsed.value.object.get("survived").?.integer);
    const survivor = parsed.value.object.get("survivors").?.array.items[0].object;
    try testing.expectEqualStrings("return a != 1;", survivor.get("mutated").?.string);
}

test "a failing baseline is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(error.BaselineFailed, runFixture(tmp.dir, "exit 1", 30_000));
    try expectFixtureIntact(tmp.dir);
}

test "the baseline runs even when there is nothing to mutate" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = fixture });
    const no_operators: LineRange = .{ .path = "a.zig", .start = 1, .end = 1 };
    for ([_][]const LineRange{ &.{}, &.{no_operators} }) |ranges| {
        var options: Options = .{ .ranges = ranges, .command = "exit 1", .dir = tmp.dir };
        const failed = run(testing.allocator, testing.io, options);
        try testing.expectError(error.BaselineFailed, failed);
        options.command = "echo x >> ran";
        var report = try run(testing.allocator, testing.io, options);
        defer report.deinit();
        try testing.expectEqual(0, report.generated);
    }
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("x\nx\n", try tmp.dir.readFile(testing.io, "ran", &buffer));
}

test "edits made while a mutant runs are kept and reported" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const zeros: [fixture.len]u8 = @splat('0');
    const mutant = "const limit = 1;\nfn f(a: u8) bool {\n    return a != 1;\n}\n";
    const Case = struct { []const u8, []const u8 };
    const cases = [_]Case{
        .{ "echo '// edit' >> a.zig", mutant ++ "// edit\n" },
        // Same length as the original and the mutant.
        .{ std.fmt.comptimePrint("printf %0{d}d 0 > a.zig", .{fixture.len}), &zeros },
        .{ ": > a.zig", "" },
    };
    inline for (cases) |case| {
        // The conflict matters more than how the command itself ended.
        inline for (.{ "true", "exit 1", "exit 127" }) |ending| {
            const command = "grep -q 'a == 1' a.zig || { " ++ case[0] ++ "; " ++ ending ++ "; }";
            const result = runFixture(tmp.dir, command, 30_000);
            try testing.expectError(error.RestoreConflict, result);
            var buffer: [256]u8 = undefined;
            const kept = try tmp.dir.readFile(testing.io, "a.zig", &buffer);
            try testing.expectEqualStrings(case[1], kept);
        }
    }
}

test "an incomplete mutant write is undone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "partial" });
    try restore(testing.io, tmp.dir, "a.zig", fixture, "mutant", true);
    try expectFixtureIntact(tmp.dir);
}

test "commands that cannot be executed are errors, not killed mutants" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain", .data = "text" });
    inline for (.{ "./missing", "./plain", "exit 126", "exit 127" }) |command| {
        const baseline = runFixture(tmp.dir, command, 30_000);
        try testing.expectError(error.CommandNotExecutable, baseline);
        const mutant = runFixture(tmp.dir, "grep -q 'a == 1' a.zig || " ++ command, 30_000);
        try testing.expectError(error.CommandNotExecutable, mutant);
        try expectFixtureIntact(tmp.dir);
    }
    // Neighboring codes and crashes of a test process are ordinary failures.
    inline for (.{ "exit 125", "exit 128", "sh -c 'kill -ABRT $$'" }) |command| {
        var report = try runFixture(tmp.dir, "grep -q 'a == 1' a.zig || " ++ command, 30_000);
        defer report.deinit();
        try testing.expectEqual(1, report.counts.get(.killed));
    }
}

test "compiler-like output does not hide a broken command" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = "const a = 1 == 1;\nconst b = 2 == 2;\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = source });
    const Case = struct { anyerror, []const u8 };
    const cases = [_]Case{
        .{ error.CommandNotExecutable, "exit 126" },
        .{ error.CommandNotExecutable, "exit 127" },
        .{ error.CommandTerminated, "kill -ABRT $$" },
    };
    inline for (cases) |case| {
        var failure: CommandFailure = .{};
        var mutation: ?Mutation = null;
        // The first mutant is killed; the second breaks the command.
        const result = run(testing.allocator, testing.io, .{
            .ranges = &.{.{ .path = "a.zig", .start = 1, .end = 2 }},
            .command = "grep -q '1 == 1' a.zig || exit 1\n" ++
                "grep -q '2 == 2' a.zig || { echo 'a.zig:1:1: error: failed'; " ++ case[1] ++ "; }",
            .dir = tmp.dir,
            .current_mutation = &mutation,
            .command_failure = &failure,
        });
        try testing.expectError(case[0], result);
        try testing.expectEqual(2, mutation.?.line);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try failure.writeOutput(&out.writer);
        try testing.expect(std.mem.find(u8, out.written(), "a.zig:1:1: error: failed\n") != null);
        try testing.expect(try holds(testing.io, tmp.dir, "a.zig", source));
    }
}

test "abnormal command termination is an error, not a killed mutant" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Here `$$` is the shell that runs the command, not a test process.
    inline for (.{ "", "grep -q 'a == 1' a.zig || " }) |prefix| {
        const result = runFixture(tmp.dir, prefix ++ "kill -ABRT $$", 30_000);
        try testing.expectError(error.CommandTerminated, result);
        try expectFixtureIntact(tmp.dir);
    }
    try testing.expectError(error.CommandTerminated, checkTerm(.{ .signal = .KILL }));
    try testing.expectError(error.CommandTerminated, checkTerm(.{ .stopped = .STOP }));
    try testing.expectError(error.CommandTerminated, checkTerm(.{ .unknown = 1 }));
    try testing.expectError(error.CommandNotExecutable, checkTerm(.{ .exited = 126 }));
    try testing.expectError(error.CommandNotExecutable, checkTerm(.{ .exited = 127 }));
    try checkTerm(.{ .exited = 1 });
}

test "failure output keeps the bounded end of each stream" {
    var captures: [2]runner.Capture = .{ .{}, .{} };
    defer for (&captures) |*capture| capture.deinit(testing.allocator);
    const filler: [MAX_FAILURE_OUTPUT_BYTES]u8 = @splat('x');
    var long: Io.Reader = .fixed(filler ++ "end\n");
    try captures[0].absorb(testing.allocator, &long);
    var short: Io.Reader = .fixed("bad \x1b[m\n");
    try captures[1].absorb(testing.allocator, &short);

    var failure: CommandFailure = .{};
    failure.record(.{ .exited = 127 }, &captures);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try failure.writeOutput(&out.writer);
    const expected = filler[4..] ++ "end\nbad \\x1b[m\n";
    try testing.expectEqualStrings(expected, out.written());
}

test "an interrupt during a mutant restores the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = fixture });
    var interrupt: std.atomic.Value(bool) = .init(false);
    // The flag is raised once the mutant's command signals that it started.
    const Raise = struct {
        fn whenStarted(io: Io, dir: Io.Dir, flag: *std.atomic.Value(bool)) void {
            for (0..3_000) |_| {
                if (dir.access(io, "started", .{})) |_| break else |_| {}
                io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
            flag.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Raise.whenStarted, .{
        testing.io, tmp.dir, &interrupt,
    });
    defer thread.join();
    try testing.expectError(error.Interrupted, run(testing.allocator, testing.io, .{
        .ranges = &.{.{ .path = "a.zig", .start = 3, .end = 3 }},
        .command = "grep -q 'a == 1' a.zig || { touch started; sleep 30; }",
        .dir = tmp.dir,
        .interrupt = &interrupt,
    }));
    try expectFixtureIntact(tmp.dir);
}

test "ranges past the end of the file are rejected" {
    try checkRanges("a\nb", "a.zig", &.{.{ .path = "a.zig", .start = 1, .end = 2 }});
    const past: LineRange = .{ .path = "a.zig", .start = 1, .end = 3 };
    try testing.expectError(error.RangePastEnd, checkRanges("a\nb\n", "a.zig", &.{past}));
}

test "snippets of long lines stay bounded and contain the mutation" {
    const left: [500]u8 = @splat('x');
    const right: [500]u8 = @splat('y');
    const source = left ++ " == " ++ right ++ "\n";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const survivor = try describe(
        arena.allocator(),
        .{ .path = "a.zig", .original = source, .mutations = &.{} },
        .{ .offset = 501, .len = 2, .line = 1, .column = 502, .replacement = "!=" },
    );
    try testing.expectEqual(MAX_SNIPPET_BYTES, survivor.original.len);
    try testing.expect(std.mem.find(u8, survivor.original, "x == y") != null);
    try testing.expect(std.mem.find(u8, survivor.mutated, "x != y") != null);
}
