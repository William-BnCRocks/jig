//! The functions that a script can call. Their signatures come from the types
//! below, so what a script sees cannot differ from what the code does.

const std = @import("std");
const turret = @import("turret");
const Io = std.Io;
const Call = turret.registry.Call;
const Data = turret.data.Data;
const Outcome = turret.registry.Outcome;
const Run = @import("run.zig").Run;
const checks = @import("checks.zig");
// Not `edit`, which is a function of `Tools`.
const edit_ns = @import("../edit/root.zig");
const paths = edit_ns.paths;
const symbols_file = @import("symbols.zig");

/// Most rows that `find` and `symbols` return, whatever the script asks for.
pub const MAX_ROWS: usize = 1000;
/// Longest text of a row, in bytes.
pub const MAX_ROW_BYTES: usize = 200;
/// Most lines, and most bytes, that one `read` returns.
pub const MAX_READ_LINES: usize = 1000;
pub const MAX_READ_BYTES: usize = 64 * 1024;
/// Longest text that a paused script can show.
pub const MAX_SHOW_BYTES: usize = 64 * 1024;
const MAX_FILE_BYTES = edit_ns.plan.MAX_FILE_BYTES;

pub const registry: turret.registry.Registry = .init(.{ .jig = Tools });

const Row = struct { path: []const u8, line: u32, text: []const u8 };

const Tools = struct {
    pub const docs = .{
        .find = "Find lines with a text; without a query, list files. path is a file, directory or glob such as src/**/*.zig. total counts what limit cuts off",
        .symbols = "List the declarations of Zig files. name is a part of the name; unparsed lists files with syntax errors",
        .read = "Read a range of lines, both ends included. truncated is true when it is cut short; go on at end_line + 1",
        .edit = "Edit files, all or none. kind exact: old occurs count times (default 1) in one file. rename_ident: identifiers only. strip_comments. replace_all: every old. " ++
            "path of the last three may be a directory or glob. Ops see the files as they were. ok is false, with problems and nothing written, when an op does not fit or a file would not parse. Zig files get formatted",
        .check = "Check the repo. path: what static_check reads (default src), the contract for placement, the list for non_zig. zig and affected_tests run the build step check or test-affected",
        .pause = "Stop until resume brings a value, which this returns. show is printed with the pause",
    };

    const Found = struct { rows: []const Row, total: u32 };

    pub fn find(call: *Call, args: struct { query: []const u8 = "", path: []const u8 = "", ignore_case: bool = false, limit: u16 = 50 }) !Found {
        const run = call.context(Run);
        try run.begin(call);
        const limit = @min(args.limit, MAX_ROWS);
        var rows: std.ArrayList(Row) = .empty;
        var total: u32 = 0;
        var scratch: std.heap.ArenaAllocator = .init(run.host.gpa);
        defer scratch.deinit();
        for (try expand(run, call, args.path)) |path| {
            if (args.query.len == 0) {
                total += 1;
                if (rows.items.len < limit) try rows.append(call.arena, .{ .path = path, .line = 0, .text = "" });
                continue;
            }
            try run.checkTime(call);
            defer _ = scratch.reset(.retain_capacity);
            const text = paths.load(run.host.io, scratch.allocator(), run.host.root, path, MAX_FILE_BYTES) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                // Too large, or gone since the directory was read.
                error.StreamTooLong, error.FileNotFound => continue,
                else => return call.fail("cannot read `{s}`: {t}", .{ path, err }),
            };
            if (std.mem.findScalar(u8, text[0..@min(text.len, 1024)], 0) != null) continue;
            var line: u32 = 1;
            var counted: usize = 0;
            while (position(text, counted, args.query, args.ignore_case)) |at| {
                line += @intCast(std.mem.countScalar(u8, text[counted..at], '\n'));
                const start = if (std.mem.findScalarLast(u8, text[0..at], '\n')) |end| end + 1 else 0;
                const end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
                total += 1;
                if (rows.items.len < limit) {
                    const own = std.mem.trim(u8, text[start..end], " \t\r");
                    try rows.append(call.arena, .{ .path = path, .line = line, .text = try call.arena.dupe(u8, checks.clip(own, MAX_ROW_BYTES)) });
                }
                if (end == text.len) break;
                line += 1;
                counted = end + 1;
            }
        }
        return .{ .rows = rows.items, .total = total };
    }

    fn position(text: []const u8, from: usize, query: []const u8, ignore_case: bool) ?usize {
        return if (ignore_case) std.ascii.findIgnoreCasePos(text, from, query) else std.mem.findPos(u8, text, from, query);
    }

    const Listed = struct { rows: []const symbols_file.Symbol, total: u32, unparsed: []const []const u8 };

    pub fn symbols(call: *Call, args: struct { path: []const u8, name: []const u8 = "", kind: ?symbols_file.Kind = null, limit: u16 = 100 }) !Listed {
        const run = call.context(Run);
        try run.begin(call);
        const limit = @min(args.limit, MAX_ROWS);
        var rows: std.ArrayList(symbols_file.Symbol) = .empty;
        var unparsed: std.ArrayList([]const u8) = .empty;
        var total: u32 = 0;
        var scratch: std.heap.ArenaAllocator = .init(run.host.gpa);
        defer scratch.deinit();
        for (try expand(run, call, args.path)) |path| {
            if (!std.mem.endsWith(u8, path, ".zig")) continue;
            try run.checkTime(call);
            defer _ = scratch.reset(.retain_capacity);
            const text = try load(run, call, scratch.allocator(), path);
            const found = try symbols_file.collect(run.host.gpa, scratch.allocator(), path, text) orelse {
                try unparsed.append(call.arena, path);
                continue;
            };
            for (found) |own| {
                if (args.kind) |kind| if (own.kind != kind) continue;
                if (std.mem.find(u8, own.name, args.name) == null) continue;
                total += 1;
                if (rows.items.len == limit) continue;
                var copy = own;
                copy.name = try call.arena.dupe(u8, own.name);
                try rows.append(call.arena, copy);
            }
        }
        return .{ .rows = rows.items, .total = total, .unparsed = unparsed.items };
    }

    const Page = struct { path: []const u8, start_line: u32, end_line: u32, total_lines: u32, truncated: bool, text: []const u8, sha256: []const u8 };

    pub fn read(call: *Call, args: struct { path: []const u8, start_line: u32 = 1, end_line: ?u32 = null }) !Page {
        const run = call.context(Run);
        try run.begin(call);
        const path = paths.normalize(args.path);
        const text = try load(run, call, call.arena, path);
        const total: u32 = @intCast(std.mem.countScalar(u8, text, '\n') + @intFromBool(text.len > 0 and text[text.len - 1] != '\n'));
        const wanted = @min(args.end_line orelse total, total);
        if (args.start_line == 0 or args.start_line > @max(total, 1)) return call.fail("`{s}` has the lines 1 to {d}", .{ path, total });
        if (args.end_line) |end| if (end < args.start_line) return call.fail("end_line is before start_line", .{});
        var start: usize = 0;
        for (1..args.start_line) |_| start = std.mem.findScalarPos(u8, text, start, '\n').? + 1;
        var end = start;
        var line = args.start_line;
        var is_cut = false;
        while (line <= wanted) : (line += 1) {
            const next = if (std.mem.findScalarPos(u8, text, end, '\n')) |at| at + 1 else text.len;
            if (line - args.start_line == MAX_READ_LINES or next - start > MAX_READ_BYTES) {
                is_cut = true;
                break;
            }
            end = next;
        }
        if (is_cut and end == start) return call.fail("line {d} is longer than MAX_READ_BYTES", .{line});
        return .{
            .path = path,
            .start_line = args.start_line,
            .end_line = line - 1,
            .total_lines = total,
            .truncated = is_cut,
            .text = text[start..end],
            .sha256 = try edit_ns.digestOf(call.arena, text),
        };
    }

    pub fn edit(call: *Call, args: struct { ops: []const edit_ns.Op, dry_run: bool, max_diff_bytes: u32 = 4096 }) !edit_ns.Receipt {
        const run = call.context(Run);
        try run.begin(call);
        if (!args.dry_run and !run.host.options.allow_mutate) {
            run.denied += 1;
            return call.fail("this host only reads, so nothing was written. Pass dry_run: true to see the diff, or ask whoever starts jig for --allow-mutate", .{});
        }
        const host = run.host;
        var prepared = try edit_ns.prepare(host.gpa, call.arena, host.io, host.root, args.ops, args.max_diff_bytes);
        if (!args.dry_run) try run.commit(call, &prepared);
        return prepared.receipt;
    }

    pub fn check(call: *Call, args: checks.Args) !checks.Report {
        const run = call.context(Run);
        try run.begin(call);
        return checks.check(run, call, &args);
    }

    pub fn pause(call: *Call, args: struct { key: []const u8, show: Data = .null }) !Outcome(Data) {
        const run = call.context(Run);
        try run.begin(call);
        if (args.key.len == 0) return call.fail("key must name what the script waits for", .{});
        run.shown = null;
        if (args.show != .null) {
            var out: Io.Writer.Allocating = .init(run.arena);
            turret.data.writeJson(args.show, &out.writer) catch |err| return call.fail("show cannot be printed: {t}", .{err});
            if (out.written().len > MAX_SHOW_BYTES) return call.fail("show is over {d} bytes; show less", .{MAX_SHOW_BYTES});
            run.shown = out.written();
        }
        return .{ .@"suspend" = args.key };
    }
};

fn expand(run: *const Run, call: *Call, given: []const u8) ![]const []const u8 {
    const pattern = paths.normalize(given);
    if (paths.problem(pattern)) |message| return call.fail("`{s}`: {s}", .{ given, message });
    return paths.expand(run.host.io, call.arena, run.host.root, pattern) catch |err| explain(call, given, err);
}

fn load(run: *const Run, call: *Call, arena: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    if (path.len == 0) return call.fail("path must name a file", .{});
    if (paths.problem(path)) |message| return call.fail("`{s}`: {s}", .{ path, message });
    return paths.load(run.host.io, arena, run.host.root, path, MAX_FILE_BYTES) catch |err| explain(call, path, err);
}

fn explain(call: *Call, path: []const u8, err: anyerror) (error{ToolFailed} || std.mem.Allocator.Error || Io.Cancelable) {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.FileNotFound, error.NotDir => call.fail("there is no `{s}`", .{path}),
        error.LinkInPath => call.fail("`{s}` goes through a link; name the file itself", .{path}),
        error.NotAFile => call.fail("`{s}` is not a file", .{path}),
        error.StreamTooLong => call.fail("`{s}` is larger than {d} bytes", .{ path, MAX_FILE_BYTES }),
        else => call.fail("cannot read `{s}`: {t}", .{ path, err }),
    };
}
