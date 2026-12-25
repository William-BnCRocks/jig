//! Lists and runs individual tests inside an already compiled Zig test binary
//! by speaking the standard test runner protocol over its stdio. Selecting a
//! test by index needs no recompilation, unlike `--test-filter`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Message = std.zig.Server.Message;
const failure_record = @import("failure_record.zig");
const FailureRecord = failure_record.FailureRecord;
const Minimality = failure_record.Minimality;

pub const MAX_TESTS: u32 = 65_536;
/// Largest protocol message accepted from a test binary.
pub const MAX_MESSAGE_BYTES: u32 = 16 * 1024 * 1024;
/// Trailing output kept per captured stream.
pub const MAX_CAPTURE_BYTES: usize = 256 * 1024;
pub const MAX_TIMEOUT_MS: u32 = 60 * 60 * 1000;
pub const DEFAULT_TIMEOUT_MS: u32 = 60_000;
pub const MAX_SHRINK_ATTEMPTS: u32 = 100_000;
pub const DEFAULT_SHRINK_MS: u32 = 2_000;

/// How often a blocked wait rechecks the interrupt flag.
const POLL_SLICE_MS: i64 = 50;

/// Bounds a shrinking loop by wall time and attempt count. Call `take` before
/// each candidate and stop when it returns false.
pub const ShrinkBudget = struct {
    deadline: Io.Timestamp,
    attempts_left: u32 = MAX_SHRINK_ATTEMPTS,
    exhausted: bool = false,

    pub fn start(now: Io.Timestamp, limit_ms: u32) ShrinkBudget {
        return .{ .deadline = now.addDuration(.fromMilliseconds(limit_ms)) };
    }

    /// Reserves one attempt. Once refused, every later call is refused too.
    pub fn take(budget: *ShrinkBudget, now: Io.Timestamp) bool {
        if (budget.attempts_left == 0 or now.nanoseconds >= budget.deadline.nanoseconds) {
            budget.exhausted = true;
        }
        if (budget.exhausted) return false;
        budget.attempts_left -= 1;
        return true;
    }

    /// Valid after the shrinking loop ends: a loop that was never refused an
    /// attempt ran out of smaller candidates.
    pub fn minimality(budget: *const ShrinkBudget) Minimality {
        return if (budget.exhausted) .not_minimal else .minimal;
    }
};

/// Conditions that end a wait on a child process.
pub const Limits = struct {
    deadline: Io.Timestamp,
    interrupt: ?*const std.atomic.Value(bool) = null,

    pub fn after(io: Io, timeout_ms: u32, interrupt: ?*const std.atomic.Value(bool)) Limits {
        const now = Io.Clock.awake.now(io);
        return .{
            .deadline = now.addDuration(.fromMilliseconds(timeout_ms)),
            .interrupt = interrupt,
        };
    }

    pub fn interrupted(limits: *const Limits) bool {
        const flag = limits.interrupt orelse return false;
        return flag.load(.acquire);
    }
};

pub const FillError = Io.File.MultiReader.FillError || error{Interrupted};

/// Waits for more child output, or for a limit to be reached.
pub fn fill(io: Io, reader: *Io.File.MultiReader, limits: *const Limits) FillError!void {
    while (true) {
        if (limits.interrupted()) return error.Interrupted;
        const now = Io.Clock.awake.now(io);
        if (now.nanoseconds >= limits.deadline.nanoseconds) return error.Timeout;
        const slice_end = now.addDuration(.fromMilliseconds(POLL_SLICE_MS));
        const wake: Io.Timestamp = .{
            .nanoseconds = @min(slice_end.nanoseconds, limits.deadline.nanoseconds),
        };
        reader.fill(4096, .{ .deadline = wake.withClock(.awake) }) catch |err| switch (err) {
            error.Timeout => continue,
            else => |e| return e,
        };
        return;
    }
}

/// Keeps the tail of a stream in bounded memory.
pub const Capture = struct {
    bytes: std.ArrayList(u8) = .empty,

    pub fn deinit(capture: *Capture, gpa: Allocator) void {
        capture.bytes.deinit(gpa);
    }

    /// Moves everything buffered in `reader` into the capture.
    pub fn absorb(capture: *Capture, gpa: Allocator, reader: *Io.Reader) Allocator.Error!void {
        try capture.append(gpa, reader.buffered());
        reader.tossBuffered();
    }

    fn append(capture: *Capture, gpa: Allocator, chunk: []const u8) Allocator.Error!void {
        const kept = chunk[chunk.len -| MAX_CAPTURE_BYTES..];
        try capture.bytes.appendSlice(gpa, kept);
        // Trim only at twice the bound so the copying cost stays linear.
        if (capture.bytes.items.len > 2 * MAX_CAPTURE_BYTES) {
            const kept_tail = capture.tail();
            @memmove(capture.bytes.items[0..kept_tail.len], kept_tail);
            capture.bytes.shrinkRetainingCapacity(kept_tail.len);
        }
    }

    pub fn tail(capture: *const Capture) []const u8 {
        const items = capture.bytes.items;
        return items[items.len -| MAX_CAPTURE_BYTES..];
    }
};

/// Test names in index order.
pub const TestList = struct {
    string_bytes: []const u8,
    offsets: []const u32,

    pub fn deinit(list: *TestList, gpa: Allocator) void {
        gpa.free(list.string_bytes);
        gpa.free(list.offsets);
        list.* = undefined;
    }

    pub fn count(list: *const TestList) u32 {
        return @intCast(list.offsets.len);
    }

    pub fn name(list: *const TestList, index: u32) error{IndexOutOfRange}![]const u8 {
        if (index >= list.offsets.len) return error.IndexOutOfRange;
        const rest = list.string_bytes[list.offsets[index]..];
        return rest[0..std.mem.findScalar(u8, rest, 0).?];
    }

    /// One `index<TAB>name` line per test.
    pub fn write(list: *const TestList, w: *Io.Writer) Io.Writer.Error!void {
        for (0..list.offsets.len) |index| {
            try w.print("{d}\t", .{index});
            try failure_record.writeTextEscaped(w, list.name(@intCast(index)) catch unreachable);
            try w.writeByte('\n');
        }
    }
};

/// Decodes the body of a `test_metadata` message.
pub fn parseTestList(gpa: Allocator, body: []const u8) !TestList {
    var reader: Io.Reader = .fixed(body);
    const header = reader.takeStruct(Message.TestMetadata, .little) catch
        return error.ProtocolViolation;
    if (header.tests_len > MAX_TESTS) return error.TooManyTests;
    const indexes_len = 2 * @sizeOf(u32) * @as(usize, header.tests_len);
    if (reader.bufferedLen() != indexes_len + header.string_bytes_len) {
        return error.ProtocolViolation;
    }

    const string_bytes = try gpa.dupe(u8, reader.buffered()[indexes_len..]);
    errdefer gpa.free(string_bytes);
    if (string_bytes.len == 0 or string_bytes[string_bytes.len - 1] != 0) {
        return error.ProtocolViolation;
    }
    const offsets = try gpa.alloc(u32, header.tests_len);
    errdefer gpa.free(offsets);
    for (offsets) |*offset| {
        offset.* = reader.takeInt(u32, .little) catch unreachable;
        if (offset.* >= string_bytes.len) return error.ProtocolViolation;
    }
    return .{ .string_bytes = string_bytes, .offsets = offsets };
}

pub const Status = enum { pass, skip, fail, crash, timeout };

pub const Outcome = struct {
    status: Status,
    leak_count: u32 = 0,
    log_err_count: u32 = 0,

    pub fn ok(outcome: Outcome) bool {
        return switch (outcome.status) {
            .pass, .skip => outcome.leak_count == 0 and outcome.log_err_count == 0,
            .fail, .crash, .timeout => false,
        };
    }
};

/// Decodes the body of a `test_results` message for the test at `index`.
pub fn parseOutcome(body: []const u8, index: u32) error{ProtocolViolation}!Outcome {
    var reader: Io.Reader = .fixed(body);
    const results = reader.takeStruct(Message.TestResults, .little) catch
        return error.ProtocolViolation;
    if (reader.bufferedLen() != 0 or results.index != index) return error.ProtocolViolation;
    const status: Status = switch (@as(u2, @truncate(@as(u64, @bitCast(results.flags))))) {
        @backingInt(Message.TestResults.Status.pass) => .pass,
        @backingInt(Message.TestResults.Status.fail) => .fail,
        @backingInt(Message.TestResults.Status.skip) => .skip,
        else => return error.ProtocolViolation,
    };
    return .{
        .status = status,
        .leak_count = results.flags.leak_count,
        .log_err_count = results.flags.log_err_count,
    };
}

pub const Options = struct {
    /// Path to a compiled Zig test binary.
    runner: []const u8,
    seed: u32 = 0,
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
};

/// One live test binary. Holds self-references, so it must not be moved after
/// `open`.
pub const Session = struct {
    gpa: Allocator,
    io: Io,
    child: std.process.Child,
    limits: Limits,
    streams: Io.File.MultiReader.Buffer(2),
    output: Io.File.MultiReader,
    stderr: Capture,

    pub fn open(session: *Session, gpa: Allocator, io: Io, options: Options) !void {
        var seed_buffer: [32]u8 = undefined;
        const seed_arg = std.fmt.bufPrint(&seed_buffer, "--seed=0x{x}", .{options.seed}) catch
            unreachable;
        session.* = .{
            .gpa = gpa,
            .io = io,
            .child = try std.process.spawn(io, .{
                .exe = .{ .path = .cwd() },
                .argv = &.{ options.runner, "--listen=-", seed_arg },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .pipe,
            }),
            .limits = .after(io, options.timeout_ms, null),
            .streams = undefined,
            .output = undefined,
            .stderr = .{},
        };
        session.output.init(gpa, io, session.streams.toStreams(), &.{
            session.child.stdout.?, session.child.stderr.?,
        });
    }

    pub fn close(session: *Session) void {
        session.output.deinit();
        terminate(&session.child, session.io, .process);
        session.stderr.deinit(session.gpa);
        session.* = undefined;
    }

    pub fn list(session: *Session) !TestList {
        try session.send(.query_test_metadata, null);
        return parseTestList(session.gpa, try session.receive(.test_metadata));
    }

    /// Runs one test and shuts the binary down. Its diagnostics are then in
    /// `session.stderr`. `index` must be below the listed count.
    pub fn runOne(session: *Session, index: u32) !Outcome {
        const outcome = session.dispatch(index) catch |err| switch (err) {
            error.EndOfStream, error.WriteFailed => Outcome{ .status = .crash },
            error.Timeout => return .{ .status = .timeout },
            else => |e| return e,
        };
        if (outcome.status != .crash) {
            session.send(.exit, null) catch {};
        }
        while (fill(session.io, &session.output, &session.limits)) |_| {
            session.output.reader(0).tossBuffered();
            try session.absorbStderr();
        } else |err| switch (err) {
            error.EndOfStream, error.Timeout => {},
            else => |e| return e,
        }
        return outcome;
    }

    fn dispatch(session: *Session, index: u32) !Outcome {
        try session.send(.run_test, index);
        return parseOutcome(try session.receive(.test_results), index);
    }

    fn send(session: *Session, tag: std.zig.Client.Message.Tag, body: ?u32) !void {
        var buffer: [16]u8 = undefined;
        var writer = session.child.stdin.?.writerStreaming(session.io, &buffer);
        const bytes_len: u32 = if (body == null) 0 else @sizeOf(u32);
        try writer.interface.writeInt(u32, @backingInt(tag), .little);
        try writer.interface.writeInt(u32, bytes_len, .little);
        if (body) |value| try writer.interface.writeInt(u32, value, .little);
        try writer.interface.flush();
    }

    /// Returns the body of the next message tagged `wanted`, skipping others.
    /// The slice is valid until the next read.
    fn receive(session: *Session, wanted: Message.Tag) ![]const u8 {
        const stdout = session.output.reader(0);
        while (true) {
            try session.ensureBuffered(stdout, @sizeOf(Message.Header));
            const header = stdout.takeStruct(Message.Header, .little) catch unreachable;
            if (header.bytes_len > MAX_MESSAGE_BYTES) return error.ProtocolViolation;
            try session.ensureBuffered(stdout, header.bytes_len);
            const body = stdout.buffered()[0..header.bytes_len];
            stdout.toss(header.bytes_len);
            if (header.tag == wanted) return body;
        }
    }

    fn ensureBuffered(session: *Session, stdout: *Io.Reader, wanted: usize) !void {
        while (stdout.bufferedLen() < wanted) {
            // End of stdout alone is not reported by `fill` while stderr is open.
            if (session.output.streams.contexts()[0].err != null) return error.EndOfStream;
            try fill(session.io, &session.output, &session.limits);
            try session.absorbStderr();
        }
    }

    fn absorbStderr(session: *Session) Allocator.Error!void {
        try session.stderr.absorb(session.gpa, session.output.reader(1));
    }
};

pub const KillScope = enum { process, group };

/// Force-kills a child that may still be running and reaps it. `.group`
/// requires that the child was spawned as a process group leader.
pub fn terminate(child: *std.process.Child, io: Io, scope: KillScope) void {
    if (child.id) |id| {
        if (@TypeOf(id) == std.posix.pid_t) {
            std.posix.kill(if (scope == .group) -id else id, .KILL) catch {};
        }
    }
    child.kill(io);
}

/// Builds a record from a failed run. All strings are borrowed from the
/// arguments.
pub fn describeFailure(
    test_name: []const u8,
    outcome: Outcome,
    stderr: []const u8,
    seed: u32,
    replay_cmd: []const u8,
) FailureRecord {
    var record: FailureRecord = .{
        .test_name = test_name,
        .frame = findFrame(stderr),
        .seed = seed,
        .replay_cmd = replay_cmd,
    };
    switch (outcome.status) {
        .timeout => {
            record.expected = "completion within the time limit";
            record.actual = "timeout";
        },
        .crash => {
            record.expected = "normal completion";
            record.actual = findPanic(stderr) orelse "test process terminated";
        },
        .fail => if (findComparison(stderr)) |comparison| {
            record.expected = comparison.expected;
            record.actual = comparison.actual;
        },
        .pass, .skip => if (outcome.leak_count > 0) {
            record.expected = "no leaked allocations";
            record.actual = "leaked allocations";
        } else if (outcome.log_err_count > 0) {
            record.expected = "no error logs";
            record.actual = "error logs";
        },
    }
    return record;
}

const Comparison = struct { expected: []const u8, actual: []const u8 };

/// Finds the last expectation mismatch printed by the testing library.
fn findComparison(stderr: []const u8) ?Comparison {
    if (findBlockComparison(stderr)) |comparison| return comparison;
    var result: ?Comparison = null;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const start = std.mem.find(u8, line, "expected ") orelse continue;
        const rest = line[start + "expected ".len ..];
        const expected, const actual = std.mem.cut(u8, rest, ", found ") orelse continue;
        result = .{ .expected = expected, .actual = actual };
    }
    return result;
}

fn findBlockComparison(stderr: []const u8) ?Comparison {
    const start = std.mem.findLast(u8, stderr, "= expected this output: =") orelse return null;
    const expected, const rest = std.mem.cut(
        u8,
        stderr[start..],
        "= instead found this: =",
    ) orelse return null;
    const actual, _ = std.mem.cut(u8, rest, "\n======") orelse return null;
    return .{ .expected = trimBlock(expected), .actual = trimBlock(actual) };
}

/// Drops the remainder of the heading line, the rule that precedes the next
/// heading, and surrounding newlines.
fn trimBlock(block: []const u8) []const u8 {
    _, const body = std.mem.cutScalar(u8, block, '\n') orelse return "";
    return std.mem.trim(u8, std.mem.trimEnd(u8, body, "="), "\n");
}

fn findPanic(stderr: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "panic: ")) |start| return line[start..];
    }
    return null;
}

/// First stack frame that is not inside the Zig standard library.
fn findFrame(stderr: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const location, _ = std.mem.cut(u8, line, ": 0x") orelse continue;
        if (std.mem.find(u8, location, "/lib/std/") != null) continue;
        if (std.mem.find(u8, location, ".zig:") == null) continue;
        return location;
    }
    return null;
}

const testing = std.testing;

test "shrink budget reports minimal when never refused" {
    var budget: ShrinkBudget = .start(.zero, DEFAULT_SHRINK_MS);
    try testing.expect(budget.take(.zero));
    const last_ns: Io.Timestamp = .fromNanoseconds(2_000 * std.time.ns_per_ms - 1);
    try testing.expect(budget.take(last_ns));
    try testing.expectEqual(Minimality.minimal, budget.minimality());
}

test "shrink budget stays exhausted after the time limit" {
    var budget: ShrinkBudget = .start(.zero, DEFAULT_SHRINK_MS);
    try testing.expect(!budget.take(.fromNanoseconds(2_000 * std.time.ns_per_ms)));
    try testing.expect(!budget.take(.zero));
    try testing.expectEqual(Minimality.not_minimal, budget.minimality());
}

test "shrink budget bounds attempts" {
    var budget: ShrinkBudget = .start(.zero, DEFAULT_SHRINK_MS);
    budget.attempts_left = 2;
    try testing.expect(budget.take(.zero));
    try testing.expect(budget.take(.zero));
    try testing.expectEqual(Minimality.minimal, budget.minimality());
    try testing.expect(!budget.take(.zero));
    try testing.expectEqual(Minimality.not_minimal, budget.minimality());
}

fn encodeTestList(w: *Io.Writer, strings: []const u8, offsets: []const u32) !void {
    try w.writeInt(u32, @intCast(strings.len), .little);
    try w.writeInt(u32, @intCast(offsets.len), .little);
    for (offsets) |offset| try w.writeInt(u32, offset, .little);
    for (offsets) |_| try w.writeInt(u32, 0, .little);
    try w.writeAll(strings);
}

test "test list decodes, looks up, and prints by index" {
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try encodeTestList(&w, "\x00a.one\x00b.two\x00", &.{ 1, 7 });
    var list = try parseTestList(testing.allocator, w.buffered());
    defer list.deinit(testing.allocator);
    try testing.expectEqual(2, list.count());
    try testing.expectEqualStrings("b.two", try list.name(1));
    try testing.expectError(error.IndexOutOfRange, list.name(2));

    var out_buffer: [64]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buffer);
    try list.write(&out);
    try testing.expectEqualStrings("0\ta.one\n1\tb.two\n", out.buffered());
}

test "test list rejects malformed metadata" {
    var buffer: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try encodeTestList(&w, "\x00abc\x00", &.{99});
    const gpa = testing.allocator;
    try testing.expectError(error.ProtocolViolation, parseTestList(gpa, w.buffered()));
    try testing.expectError(error.ProtocolViolation, parseTestList(gpa, w.buffered()[0..12]));
    try testing.expectError(error.ProtocolViolation, parseTestList(gpa, "abc"));
    std.mem.writeInt(u32, buffer[4..8], MAX_TESTS + 1, .little);
    try testing.expectError(error.TooManyTests, parseTestList(gpa, w.buffered()));
}

test "outcome decodes and rejects a mismatched index" {
    var buffer: [32]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.writeStruct(Message.TestResults{
        .index = 3,
        .flags = .{ .status = .pass, .fuzz = false, .log_err_count = 0, .leak_count = 2 },
    }, .little);
    const outcome = try parseOutcome(w.buffered(), 3);
    try testing.expectEqual(Status.pass, outcome.status);
    try testing.expectEqual(2, outcome.leak_count);
    try testing.expect(!outcome.ok());
    try testing.expectError(error.ProtocolViolation, parseOutcome(w.buffered(), 4));
}

test "capture keeps a bounded tail" {
    var capture: Capture = .{};
    defer capture.deinit(testing.allocator);
    const chunk: [MAX_CAPTURE_BYTES / 2 + 1]u8 = @splat('x');
    for (0..9) |_| {
        try capture.append(testing.allocator, &chunk);
        try testing.expect(capture.bytes.items.len <= 2 * MAX_CAPTURE_BYTES);
    }
    try capture.append(testing.allocator, "end");
    try testing.expectEqual(MAX_CAPTURE_BYTES, capture.tail().len);
    try testing.expect(std.mem.endsWith(u8, capture.tail(), "xend"));
}

test "failure description extracts values and the first user frame" {
    const stderr =
        \\expected 4, found 5
        \\/zig/lib/std/testing.zig:93:17: 0x1 in expectEqual (std.zig)
        \\/w/src/math.zig:9:5: 0x2 in test.adds (math.zig)
        \\
    ;
    const record = describeFailure("math.test.adds", .{ .status = .fail }, stderr, 7, "replay");
    try testing.expectEqualStrings("4", record.expected.?);
    try testing.expectEqualStrings("5", record.actual.?);
    try testing.expectEqualStrings("/w/src/math.zig:9:5", record.frame.?);
    try testing.expectEqual(7, record.seed.?);
}

test "failure description extracts string blocks and panics" {
    const stderr =
        \\
        \\====== expected this output: =========
        \\one
        \\======== instead found this: =========
        \\two
        \\======================================
        \\
    ;
    const failed = describeFailure("t", .{ .status = .fail }, stderr, 0, "r");
    try testing.expectEqualStrings("one", failed.expected.?);
    try testing.expectEqualStrings("two", failed.actual.?);
    const crashed = describeFailure("t", .{ .status = .crash }, "thread 1 panic: boom\n", 0, "r");
    try testing.expectEqualStrings("panic: boom", crashed.actual.?);
}

test "session lists and dispatches a test in this binary" {
    const gpa = testing.allocator;
    const io = testing.io;
    const self_path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(self_path);
    var session: Session = undefined;
    try session.open(gpa, io, .{ .runner = self_path });
    defer session.close();
    var list = try session.list();
    defer list.deinit(gpa);

    // Must select a different test: running this one would spawn forever.
    const wanted = "shrink budget bounds attempts";
    const index: u32 = for (0..list.count()) |i| {
        if (std.mem.endsWith(u8, try list.name(@intCast(i)), wanted)) break @intCast(i);
    } else return error.TestNotListed;
    const outcome = try session.runOne(index);
    try testing.expectEqual(Status.pass, outcome.status);
    try testing.expect(outcome.ok());
}
