//! The checks behind `jig.check`, with findings that have the same shape for all
//! of them.
//!
//! `non_zig`, `placement` and `static_check` run in this process. `zig` and
//! `affected_tests` run a build step of the project, because only its build script
//! knows modules and options. Whether those pass is decided by the exit code alone.
//! Their output only says where to look.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Call = turret.registry.Call;
const Run = @import("run.zig").Run;
const affected_tests = @import("../affected_tests.zig");
const non_zig = @import("../non_zig/root.zig");
const paths = @import("../edit/paths.zig");
const placement = @import("../placement/root.zig");
const static_check = @import("../static_check.zig");
const wrap = @import("../wrap/root.zig");

/// Most findings returned, whatever the script asks for.
pub const MAX_FINDINGS: usize = 200;
/// Longest message of a finding, in bytes.
const MAX_MESSAGE_BYTES: usize = 400;
/// Most output read from a build.
const MAX_OUTPUT_BYTES: usize = 8 * 1024 * 1024;

pub const Kind = enum { non_zig, placement, static_check, affected_tests, zig };

pub const Args = struct {
    kind: Kind,
    /// See `docs` in `api.zig`.
    path: ?[]const u8 = null,
    step: ?[]const u8 = null,
    exempt: []const []const u8 = &.{},
    limit: u16 = 20,
};

pub const Severity = enum { @"error", warning };

pub const Finding = struct {
    severity: Severity,
    rule: []const u8,
    /// Empty, with line 0, when the finding is about no file.
    path: []const u8,
    line: u32,
    column: u32,
    message: []const u8,
};

pub const Report = struct {
    kind: Kind,
    passed: bool,
    /// Files, test targets, or build steps.
    checked: u32,
    /// Test targets whose last pass still counts.
    skipped: u32,
    errors: u32,
    warnings: u32,
    findings: []const Finding,
    /// Findings that did not fit under `limit`.
    omitted: u32,
};

pub fn check(run: *const Run, call: *Call, args: *const Args) !Report {
    if (args.path != null and (args.kind == .zig or args.kind == .affected_tests)) return call.fail("`path` is not for {t}; name a build step with `step`", .{args.kind});
    if (args.step != null and args.kind != .zig and args.kind != .affected_tests) return call.fail("`step` is for zig and affected_tests only", .{});
    if (args.exempt.len > 0 and args.kind != .static_check) return call.fail("`exempt` is for static_check only", .{});
    var collector: Collector = .{ .arena = call.arena, .limit = @min(args.limit, MAX_FINDINGS), .report = .{
        .kind = args.kind,
        .passed = false,
        .checked = 0,
        .skipped = 0,
        .errors = 0,
        .warnings = 0,
        .findings = &.{},
        .omitted = 0,
    } };
    const job: Job = .{ .run = run, .call = call, .args = args, .out = &collector };
    switch (args.kind) {
        .non_zig => try job.nonZig(),
        .placement => try job.placementCheck(),
        .static_check => try job.staticCheck(),
        .zig => try job.zig(),
        .affected_tests => try job.affectedTests(),
    }
    collector.report.findings = collector.findings.items;
    return collector.report;
}

const Collector = struct {
    arena: Allocator,
    limit: usize,
    findings: std.ArrayList(Finding) = .empty,
    report: Report,

    pub fn assertInvariants(self: *const Collector) void {
        std.debug.assert(self.findings.items.len + self.report.omitted == self.report.errors + self.report.warnings);
    }

    fn add(self: *Collector, finding: Finding) Allocator.Error!void {
        defer self.assertInvariants();
        if (finding.severity == .@"error") self.report.errors += 1 else self.report.warnings += 1;
        if (self.findings.items.len >= self.limit) {
            self.report.omitted += 1;
            return;
        }
        var own = finding;
        own.path = try self.arena.dupe(u8, finding.path);
        own.message = try self.arena.dupe(u8, clip(finding.message, MAX_MESSAGE_BYTES));
        try self.findings.append(self.arena, own);
    }
};

/// The start of a text, cut between two characters.
pub fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

const Job = struct {
    run: *const Run,
    call: *Call,
    args: *const Args,
    out: *Collector,

    fn nonZig(self: Job) !void {
        const host = self.run.host;
        const arena = self.call.arena;
        const list = if (self.args.path) |path| try self.normalized(path) else null;
        var log: Io.Writer.Allocating = .init(arena);
        const report = non_zig.repo.checkRepo(host.gpa, host.io, arena, host.root, list, .{}, &log.writer) catch |err| return self.unusable(err, log.written());
        for (report.problems) |problem| {
            var text: Io.Writer.Allocating = .init(arena);
            try problem.write(&text.writer);
            // The path has a field of its own.
            const message = std.mem.trimEnd(u8, text.written()[problem.path.len + ": ".len ..], "\n");
            try self.out.add(.{ .severity = .@"error", .rule = @tagName(problem.kind), .path = problem.path, .line = 0, .column = 0, .message = message });
        }
        self.out.report.checked = @intCast(report.summary.files);
        self.out.report.passed = report.passed();
    }

    fn placementCheck(self: Job) !void {
        const host = self.run.host;
        const arena = self.call.arena;
        const path = try self.normalized(self.args.path orelse placement.scan.config_file);
        var log: Io.Writer.Allocating = .init(arena);
        const config = placement.repo.readConfigIn(host.gpa, host.io, arena, host.root, path, &log.writer) catch |err| return self.unusable(err, log.written());
        if (!try placement.prove.proveConfig(host.gpa, &config, &log.writer)) return self.call.fail("the contract in {s} is not proved: {s}", .{ path, log.written() });
        const checked = placement.repo.check(host.gpa, host.io, arena, &config, host.root, .{ .deadline = self.run.deadline }, &log.writer) catch |err| return self.unusable(err, log.written());
        for (checked.problems) |problem| {
            const rule = placement.contract.findRule(&config, problem.rule);
            var advice: Io.Writer.Allocating = .init(arena);
            if (rule) |own| {
                try advice.writer.writeAll("; use instead: ");
                try placement.render.writeUse(&advice.writer, &config, own, .full);
            }
            for (problem.findings) |finding| try self.out.add(.{
                .severity = .@"error",
                .rule = problem.rule,
                .path = finding.path,
                .line = finding.line,
                .column = finding.column,
                .message = try arena.print("{s}{s}", .{ finding.subject, advice.written() }),
            });
            if (problem.findings.len == 0) try self.out.add(.{
                .severity = .@"error",
                .rule = problem.rule,
                .path = problem.path,
                .line = 0,
                .column = 0,
                .message = try arena.print("{s}: the entry is wrong ({t}); {d} found, {d} allowed", .{ placement.scan.allowance_file, problem.kind, problem.found, problem.allowed }),
            });
        }
        self.out.report.checked = @intCast(checked.files);
        self.out.report.passed = checked.problems.len == 0;
    }

    fn staticCheck(self: Job) !void {
        const host = self.run.host;
        const arena = self.call.arena;
        const pattern = try self.normalized(self.args.path orelse "src");
        const files = paths.expand(host.io, arena, host.root, pattern) catch |err| return self.unusable(err, pattern);
        var options: static_check.Options = .{ .exempt_paths = self.args.exempt };
        var prefix: [static_check.MAX_SUBJECT_BYTES]u8 = undefined;
        if (paths.load(host.io, arena, host.root, "build.zig.zon", placement.repo.MAX_TEXT_BYTES)) |manifest| {
            options.project_env_prefix = static_check.projectEnvPrefix(manifest, &prefix);
        } else |err| if (err != error.FileNotFound) return self.unusable(err, "build.zig.zon");
        var report: static_check.Report = try .init(host.gpa);
        defer report.deinit(host.gpa);
        var scratch: std.heap.ArenaAllocator = .init(host.gpa);
        defer scratch.deinit();
        for (files) |path| {
            if (!std.mem.endsWith(u8, path, ".zig")) continue;
            try self.run.checkTime(self.call);
            defer _ = scratch.reset(.retain_capacity);
            const text = paths.load(host.io, scratch.allocator(), host.root, path, static_check.MAX_SOURCE_BYTES) catch |err| switch (err) {
                error.StreamTooLong => {
                    static_check.reportOversized(path, &report);
                    continue;
                },
                else => return self.unusable(err, path),
            };
            try static_check.checkSource(scratch.allocator(), .{ .path = path, .text = text }, options, &report);
        }
        if (report.files == 0) return self.call.fail("there are no Zig files in `{s}`", .{pattern});
        for (report.diagnostics()) |*own| try self.out.add(.{
            .severity = switch (own.rule.severity()) {
                .@"error" => .@"error",
                .warning => .warning,
            },
            .rule = own.rule.id(),
            .path = own.path,
            .line = own.line,
            .column = own.column,
            .message = if (own.subject.len == 0) own.message else try arena.print("{s}: {s}", .{ own.message, own.subject }),
        });
        self.out.report.checked = @intCast(report.files);
        self.out.report.errors = @intCast(report.countSeverity(.@"error"));
        self.out.report.warnings = @intCast(report.countSeverity(.warning));
        self.out.report.omitted += @intCast(report.dropped());
        self.out.report.passed = !report.hasErrors();
    }

    fn zig(self: Job) !void {
        const step = try self.stepOr("check");
        const result = try self.build(&.{step});
        self.out.report.checked = 1;
        self.out.report.passed = result.term.success();
        if (!self.out.report.passed) try self.explain(&result, step);
    }

    /// What `affected-tests --format json` writes, as far as it matters here.
    const Document = struct {
        target_count: u32,
        skip_count: u32,
        targets: []const struct {
            name: []const u8,
            entry: []const u8,
            action: affected_tests.Action,
            status: enum { not_run, passed, passed_unrecorded, failed },
        },
    };

    fn affectedTests(self: Job) !void {
        const step = try self.stepOr("test-affected");
        const result = try self.build(&.{ step, "--", "--format", "json" });
        const succeeded = result.term.success();
        const document = std.json.parseFromSliceLeaky(Document, self.call.arena, result.stdout, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // Without the report there is no telling whether anything was tested.
            if (succeeded) return self.call.fail("the step `{s}` passed without the report of affected-tests; it must run that tool", .{step});
            return self.explain(&result, step);
        };
        self.out.report.checked = document.target_count;
        self.out.report.skipped = document.skip_count;
        var is_complete = true;
        for (document.targets) |target| switch (target.status) {
            .failed => try self.out.add(.{ .severity = .@"error", .rule = "test", .path = target.entry, .line = 0, .column = 0, .message = try self.call.arena.print("the tests of `{s}` failed", .{target.name}) }),
            .not_run => is_complete = is_complete and target.action == .skip,
            .passed, .passed_unrecorded => {},
        };
        self.out.report.passed = succeeded and is_complete and self.out.report.errors == 0;
        if (!self.out.report.passed) try self.explain(&result, step);
    }

    /// The step to run. Any other than the usual one can do anything, so it takes
    /// the right to write.
    fn stepOr(self: Job, usual: []const u8) ![]const u8 {
        const step = self.args.step orelse return usual;
        for (step, 0..) |byte, index| switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '_' => {},
            '-', '.', ':' => if (index == 0) return self.call.fail("`step` must be the name of a build step", .{}),
            else => return self.call.fail("`step` must be the name of a build step", .{}),
        };
        if (step.len == 0) return self.call.fail("`step` must be the name of a build step", .{});
        if (!std.mem.eql(u8, step, usual) and !self.run.host.options.allow_mutate) {
            return self.call.fail("without --allow-mutate, only the step `{s}` is run for {t}", .{ usual, self.args.kind });
        }
        return step;
    }

    fn build(self: Job, args: []const []const u8) !std.process.RunResult {
        const host = self.run.host;
        const arena = self.call.arena;
        const compiler = host.zig orelse try self.locate();
        const options = [_][]const u8{ compiler, "build", "--summary", "none", "--color", "off", "--error-style", "minimal", "--multiline-errors", "newline" };
        return std.process.run(arena, host.io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &options, args }),
            .cwd = .{ .dir = host.root },
            .environ_map = host.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
            .timeout = .{ .deadline = self.run.deadline },
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Timeout => return self.call.fail("`zig build {s}` did not end in time; pass a larger `ms`", .{args[0]}),
            error.StreamTooLong => return self.call.fail("`zig build {s}` writes more than MAX_OUTPUT_BYTES", .{args[0]}),
            else => return self.call.fail("cannot run {s}: {t}", .{ compiler, err }),
        };
    }

    fn locate(self: Job) ![]const u8 {
        const host = self.run.host;
        const arena = self.call.arena;
        const environ = host.environ orelse return self.call.fail("the host names no compiler", .{});
        return wrap.locate.find(arena, host.io, .{
            .self = try std.process.executablePathAlloc(host.io, arena),
            .explicit = environ.get(wrap.run.variables.real_zig),
            .path = environ.get("PATH") orelse "",
            .chain = environ.get(wrap.run.variables.chain) orelse "",
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => self.call.fail("there is no zig on PATH, or " ++ wrap.run.variables.real_zig ++ " does not name one", .{}),
        };
    }

    /// Adds what the compiler, or the build runner, said about a failure.
    fn explain(self: Job, result: *const std.process.RunResult, step: []const u8) !void {
        const arena = self.call.arena;
        const before = self.out.report.errors;
        for (try wrap.hints.diagnose(arena, try wrap.hints.stripEscapes(arena, result.stderr))) |*own| {
            const at = own.origin();
            try self.out.add(.{
                .severity = .@"error",
                .rule = "zig",
                .path = if (at) |place| place.path else "",
                .line = if (at) |place| place.line else 0,
                .column = if (at) |place| place.column else 0,
                .message = own.message,
            });
        }
        if (self.out.report.errors == before) try self.out.add(.{
            .severity = .@"error",
            .rule = "zig",
            .path = "",
            .line = 0,
            .column = 0,
            .message = try arena.print("`zig build {s}` failed without a message: {f}", .{ step, result.term }),
        });
    }

    fn normalized(self: Job, path: []const u8) ![]const u8 {
        const plain = paths.normalize(path);
        if (paths.problem(plain)) |message| return self.call.fail("`{s}`: {s}", .{ path, message });
        return plain;
    }

    /// For an error that says nothing about the code. It must never look like a
    /// check that passed or failed.
    fn unusable(self: Job, err: anyerror, log: []const u8) (error{ToolFailed} || Allocator.Error || Io.Cancelable) {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => self.call.fail("{t}: {s}", .{ err, std.mem.trimEnd(u8, log, "\n") }),
        };
    }
};

test clip {
    try std.testing.expectEqualStrings("ab", clip("ab", 2));
    try std.testing.expectEqualStrings("a", clip("a\u{e4}b", 2));
    try std.testing.expectEqualStrings("", clip("\u{e4}", 1));
}
