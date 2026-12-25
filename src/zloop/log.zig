//! Opt-in command log and its analyzer.
//!
//! Logging is on exactly while `.loop/log/` exists. Records hold counters and
//! fingerprints only: never source text, environment, paths, or arguments.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const protocol = @import("protocol.zig");

pub const MAX_RECORD_BYTES: usize = 4 * 1024;
pub const MAX_FILE_BYTES: u64 = 16 * 1024 * 1024;
/// Including the file being written.
pub const MAX_FILES: usize = 4;
pub const MAX_TRACKED_FINGERPRINTS: usize = 4096;
pub const MAX_REPORTED_FINGERPRINTS: usize = 10;

/// Newest first.
const file_names = [MAX_FILES][]const u8{ "commands.jsonl", "commands.1.jsonl", "commands.2.jsonl", "commands.3.jsonl" };
const LOCK_NAME = "lock";

pub const Cache = enum { warm, cold };

pub const Record = struct {
    v: u32 = 1,
    ts_ms: i64,
    session: []const u8,
    cmd: protocol.Command,
    exit: u8,
    mode: protocol.Mode,
    cache: Cache,
    /// Hexadecimal, because many JSON readers round large integers.
    fp: [16]u8 = @splat('0'),
    errors: u32 = 0,
    causes: u32 = 0,
    wall_us: u64 = 0,
    build_us: u64 = 0,
    run_us: u64 = 0,
    restarts: u32 = 0,
    edited: bool = true,

    pub fn init(ts_ms: i64, session: []const u8, cmd: protocol.Command, r: protocol.VerdictRecord) Record {
        return .{
            .ts_ms = ts_ms,
            .session = session,
            .cmd = cmd,
            .exit = r.verdict.exitCode(),
            .mode = r.mode,
            .cache = if (r.mode == .warm) .warm else .cold,
            .fp = protocol.fingerprintText(r.fp),
            .errors = r.errors,
            .causes = r.causes,
            .wall_us = r.wall_us,
            .build_us = r.build_us,
            .run_us = r.run_us,
            .restarts = r.restarts,
            .edited = r.edited,
        };
    }
};

/// Does nothing while logging is off.
pub fn append(io: Io, loop_dir: Io.Dir, record: Record) !void {
    return appendLimited(io, loop_dir, record, MAX_FILE_BYTES);
}

fn appendLimited(io: Io, loop_dir: Io.Dir, record: Record, max_file_bytes: u64) !void {
    var dir = loop_dir.openDir(io, protocol.LOG_DIR, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer dir.close(io);

    var buffer: [MAX_RECORD_BYTES]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    std.json.Stringify.value(record, .{}, &w) catch return error.RecordTooLong;
    w.writeByte('\n') catch return error.RecordTooLong;

    // The lock covers rotation and keeps concurrent writers from interleaving.
    const lock = try dir.createFile(io, LOCK_NAME, .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    try rotateIfFull(io, dir, w.end, max_file_bytes);
    const file = try dir.createFile(io, file_names[0], .{ .truncate = false, .permissions = .fromMode(0o600) });
    defer file.close(io);
    const end = try file.length(io);
    // One positional write per record, so a crash cannot leave two halves.
    const written = try file.writePositional(io, &.{w.buffered()}, end);
    if (written != w.end) return error.ShortWrite;
}

fn rotateIfFull(io: Io, dir: Io.Dir, incoming: usize, max_file_bytes: u64) !void {
    const stat = dir.statFile(io, file_names[0], .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    if (stat.size + incoming <= max_file_bytes) return;
    // Renaming over the oldest file drops it.
    var i: usize = MAX_FILES - 1;
    while (i > 0) : (i -= 1) {
        dir.rename(file_names[i - 1], dir, file_names[i], io) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }
}

/// Turning logging on again resumes the records kept by `disable`.
pub fn enable(io: Io, loop_dir: Io.Dir) !void {
    if (isEnabled(io, loop_dir)) return;
    loop_dir.rename(protocol.LOG_OFF_DIR, loop_dir, protocol.LOG_DIR, io) catch |err| switch (err) {
        error.FileNotFound => try loop_dir.createDirPath(io, protocol.LOG_DIR),
        else => |e| return e,
    };
}

/// Records are kept so that `zloop doctor` still works.
pub fn disable(io: Io, loop_dir: Io.Dir) !void {
    loop_dir.rename(protocol.LOG_DIR, loop_dir, protocol.LOG_OFF_DIR, io) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
}

pub fn isEnabled(io: Io, loop_dir: Io.Dir) bool {
    loop_dir.access(io, protocol.LOG_DIR, .{}) catch return false;
    return true;
}

pub const Repeat = struct { session_hash: u64, fp: u64, count: u32 };

/// Streaming statistics over log records, oldest first.
pub const Doctor = struct {
    checks: u64 = 0,
    cold: u64 = 0,
    restarts: u64 = 0,
    wall_us: u64 = 0,
    run_us: u64 = 0,
    unedited: u64 = 0,
    unsettled: u64 = 0,
    malformed: u64 = 0,
    /// Fingerprints that did not fit in `repeats`.
    untracked: u64 = 0,
    repeats: std.ArrayList(Repeat) = .empty,
    /// Index into `repeats`, keyed by session and fingerprint.
    index: std.AutoHashMapUnmanaged([2]u64, u32) = .empty,

    pub const REPEAT_LIMIT: u32 = 3;

    pub fn deinit(d: *Doctor, gpa: Allocator) void {
        d.repeats.deinit(gpa);
        d.index.deinit(gpa);
        d.* = undefined;
    }

    pub fn add(d: *Doctor, gpa: Allocator, r: Record) Allocator.Error!void {
        d.checks += 1;
        d.cold += @intFromBool(r.cache == .cold);
        d.restarts += r.restarts;
        d.wall_us +|= r.wall_us;
        d.run_us +|= r.run_us;
        d.unedited += @intFromBool(!r.edited);
        d.unsettled += @intFromBool(r.exit == protocol.Verdict.unsettled.exitCode());
        const fp = std.fmt.parseUnsigned(u64, &r.fp, 16) catch 0;
        if (fp == 0) return;
        const key: [2]u64 = .{ std.hash.Fnv1a_64.hash(r.session), fp };
        if (d.index.get(key)) |i| {
            d.repeats.items[i].count += 1;
            return;
        }
        if (d.repeats.items.len == MAX_TRACKED_FINGERPRINTS) {
            d.untracked += 1;
            return;
        }
        try d.repeats.ensureUnusedCapacity(gpa, 1);
        try d.index.put(gpa, key, @intCast(d.repeats.items.len));
        d.repeats.appendAssumeCapacity(.{ .session_hash = key[0], .fp = fp, .count = 1 });
    }

    pub fn addLine(d: *Doctor, gpa: Allocator, line: []const u8) Allocator.Error!void {
        if (std.mem.trim(u8, line, " \r\n").len == 0) return;
        var parse_buffer: [2 * MAX_RECORD_BYTES]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&parse_buffer);
        const record = std.json.parseFromSliceLeaky(Record, fba.allocator(), line, .{
            .ignore_unknown_fields = true,
        }) catch {
            d.malformed += 1;
            return;
        };
        try d.add(gpa, record);
    }

    pub const Flags = struct {
        repeated_failure: bool,
        cold_cache: bool,
        restarts: bool,
        run_heavy: bool,
        unedited: bool,
    };

    pub fn flags(d: *const Doctor) Flags {
        const repeated = for (d.repeats.items) |repeat| {
            if (repeat.count >= REPEAT_LIMIT) break true;
        } else false;
        return .{
            .repeated_failure = repeated,
            .cold_cache = d.cold * 10 > d.checks,
            .restarts = d.restarts * 100 > d.checks,
            .run_heavy = @as(u128, d.run_us) * 10 > @as(u128, d.wall_us) * 8,
            .unedited = d.unedited > 0,
        };
    }

    pub fn render(d: *const Doctor, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("checks: {d}, cold: {d}, restarts: {d}, unsettled: {d}\n", .{
            d.checks, d.cold, d.restarts, d.unsettled,
        });
        if (d.malformed != 0) try w.print("skipped {d} unreadable records\n", .{d.malformed});
        if (d.untracked != 0) try w.print("fingerprint table full: {d} failures not tracked\n", .{d.untracked});
        const f = d.flags();
        if (f.repeated_failure) {
            var shown: usize = 0;
            var total: usize = 0;
            for (d.repeats.items) |repeat| {
                if (repeat.count < REPEAT_LIMIT) continue;
                total += 1;
                if (shown == MAX_REPORTED_FINGERPRINTS) continue;
                shown += 1;
                try w.print("flag repeated-failure: fp={x:0>16} seen {d} times in one session\n", .{ repeat.fp, repeat.count });
            }
            if (total > shown) try w.print("  +{d} more repeated failures\n", .{total - shown});
        }
        if (f.cold_cache) try w.print("flag cold-cache: {d} of {d} checks were cold (limit 10%)\n", .{ d.cold, d.checks });
        if (f.restarts) try w.print("flag restarts: {d} in {d} checks (limit 1 in 100)\n", .{ d.restarts, d.checks });
        if (f.run_heavy) try w.print("flag run-heavy: {d}us of {d}us went to run steps (limit 80%)\n", .{ d.run_us, d.wall_us });
        if (f.unedited) try w.print("flag no-edit: {d} checks followed another check with no edit between them\n", .{d.unedited});
        if (!f.repeated_failure and !f.cold_cache and !f.restarts and !f.run_heavy and !f.unedited)
            try w.writeAll("no findings\n");
    }
};

/// Reads all log files, including those of a log that was turned off.
pub fn analyze(gpa: Allocator, io: Io, loop_dir: Io.Dir) !Doctor {
    var doctor: Doctor = .{};
    errdefer doctor.deinit(gpa);
    const name = if (isEnabled(io, loop_dir)) protocol.LOG_DIR else protocol.LOG_OFF_DIR;
    var dir = loop_dir.openDir(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return doctor,
        else => |e| return e,
    };
    defer dir.close(io);
    var i: usize = MAX_FILES;
    while (i > 0) {
        i -= 1;
        const file = dir.openFile(io, file_names[i], .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        defer file.close(io);
        var buffer: [2 * MAX_RECORD_BYTES]u8 = undefined;
        var reader = file.reader(io, &buffer);
        try analyzeReader(&doctor, gpa, &reader.interface);
    }
    return doctor;
}

fn analyzeReader(doctor: *Doctor, gpa: Allocator, r: *Io.Reader) !void {
    while (true) {
        const line = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                doctor.malformed += 1;
                _ = r.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.EndOfStream => return,
                    else => return e,
                };
                continue;
            },
            else => |e| return e,
        } orelse return;
        try doctor.addLine(gpa, line);
    }
}

const testing = std.testing;

fn testRecord(session: []const u8, fp: u64) Record {
    return .{ .ts_ms = 1, .session = session, .cmd = .check, .exit = 0, .mode = .warm, .cache = .warm, .fp = protocol.fingerprintText(fp), .wall_us = 100 };
}

test "nothing is written while logging is off" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try append(testing.io, tmp.dir, testRecord("s", 0));
    try testing.expect(!isEnabled(testing.io, tmp.dir));
    try enable(testing.io, tmp.dir);
    try append(testing.io, tmp.dir, testRecord("s", 0));
    try disable(testing.io, tmp.dir);
    try append(testing.io, tmp.dir, testRecord("s", 0));
    var doctor = try analyze(testing.allocator, testing.io, tmp.dir);
    defer doctor.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), doctor.checks);
    try enable(testing.io, tmp.dir);
    try append(testing.io, tmp.dir, testRecord("s", 0));
    var resumed = try analyze(testing.allocator, testing.io, tmp.dir);
    defer resumed.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 2), resumed.checks);
}

test "the largest record fits the size limit" {
    var record = testRecord(&@as([protocol.MAX_SESSION_BYTES]u8, @splat('x')), std.math.maxInt(u64));
    record.ts_ms = std.math.minInt(i64);
    record.errors = std.math.maxInt(u32);
    record.causes = std.math.maxInt(u32);
    record.wall_us = std.math.maxInt(u64);
    record.build_us = std.math.maxInt(u64);
    record.run_us = std.math.maxInt(u64);
    record.restarts = std.math.maxInt(u32);
    var buffer: [MAX_RECORD_BYTES]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try std.json.Stringify.value(record, .{}, &w);
    try testing.expect(w.end < MAX_RECORD_BYTES);
}

test "rotation keeps a bounded number of bounded files" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try enable(io, tmp.dir);
    const limit = 1024;
    for (0..64) |i| {
        var record = testRecord("s", 0);
        record.ts_ms = @intCast(i);
        try appendLimited(io, tmp.dir, record, limit);
    }
    var dir = try tmp.dir.openDir(io, protocol.LOG_DIR, .{ .iterate = true });
    defer dir.close(io);
    var files: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, LOCK_NAME)) continue;
        files += 1;
        const stat = try dir.statFile(io, entry.name, .{});
        try testing.expect(stat.size > 0 and stat.size <= limit);
    }
    try testing.expectEqual(MAX_FILES, files);
    var buffer: [2 * limit]u8 = undefined;
    const newest = try dir.readFile(io, file_names[0], &buffer);
    try testing.expect(std.mem.find(u8, newest, "\"ts_ms\":63,") != null);
}

test "doctor stays quiet for a healthy log" {
    var d: Doctor = .{};
    defer d.deinit(testing.allocator);
    for (0..100) |i| {
        var r = testRecord("s", if (i % 2 == 0) i + 1 else 0);
        r.cache = if (i < 10) .cold else .warm;
        r.restarts = @intFromBool(i == 0);
        r.run_us = 80;
        try d.add(testing.allocator, r);
    }
    const f = d.flags();
    try testing.expectEqual(Doctor.Flags{
        .repeated_failure = false,
        .cold_cache = false,
        .restarts = false,
        .run_heavy = false,
        .unedited = false,
    }, f);
    var buffer: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try d.render(&w);
    try testing.expect(std.mem.find(u8, w.buffered(), "no findings") != null);
}

test "doctor flags each rule just past its limit" {
    var d: Doctor = .{};
    defer d.deinit(testing.allocator);
    for (0..100) |i| {
        var r = testRecord("s", if (i < 3) 7 else 0);
        r.cache = if (i < 11) .cold else .warm;
        r.restarts = @intFromBool(i < 2);
        r.run_us = 81;
        r.edited = i != 50;
        try d.add(testing.allocator, r);
    }
    const f = d.flags();
    try testing.expect(f.repeated_failure and f.cold_cache and f.restarts and f.run_heavy and f.unedited);
    var buffer: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try d.render(&w);
    for ([_][]const u8{ "repeated-failure", "cold-cache", "flag restarts", "run-heavy", "no-edit" }) |name|
        try testing.expect(std.mem.find(u8, w.buffered(), name) != null);
}

test "doctor counts fingerprints per session" {
    var d: Doctor = .{};
    defer d.deinit(testing.allocator);
    for ([_][]const u8{ "a", "a", "b", "b" }) |session| try d.add(testing.allocator, testRecord(session, 7));
    try testing.expect(!d.flags().repeated_failure);
    try d.add(testing.allocator, testRecord("b", 7));
    try testing.expect(d.flags().repeated_failure);
}

test "doctor skips unreadable lines" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const text = "not json\n" ++ @as([3 * MAX_RECORD_BYTES]u8, @splat('x')) ++ "\n" ++
        "{\"ts_ms\":1,\"session\":\"s\",\"cmd\":\"check\",\"exit\":0,\"mode\":\"warm\",\"cache\":\"warm\"}\n{\"ts";
    try enable(io, tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = protocol.LOG_DIR ++ "/" ++ file_names[0], .data = text });
    var d = try analyze(testing.allocator, io, tmp.dir);
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 1), d.checks);
    try testing.expectEqual(@as(u64, 3), d.malformed);
}
