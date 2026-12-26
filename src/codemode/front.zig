//! `discover`, `exec` and `resume`, whatever they are reached through.
//!
//! An `Answer` keeps three things apart by type: what the script returned, why it
//! did not, and the receipt for what it changed. The receipt never passes through
//! the script and is complete for every outcome.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Data = turret.data.Data;
const Io = std.Io;
const Json = std.json.Stringify;
const Store = turret.mcp.Store;
const api = @import("api.zig");
const run_ns = @import("run.zig");
const Host = run_ns.Host;
const Run = run_ns.Run;

/// Where paused scripts wait, so that another process can continue them.
pub const state_path = ".jig-cache/codemode";

pub const ExecArgs = struct {
    script: []const u8,
    gas: ?u64 = null,
    /// Bytes.
    memory: ?u32 = null,
    ms: ?u32 = null,
};

pub const ResumeArgs = struct {
    snapshot: []const u8,
    wait_key: []const u8,
    /// What `jig.pause` returns.
    value: Data = .null,
    /// Or why it raises.
    @"error": ?[]const u8 = null,
    ms: ?u32 = null,
};

pub const Answer = struct {
    outcome: Outcome,
    receipt: Receipt = .{},

    pub const Outcome = union(enum) {
        /// The result as JSON.
        done: []const u8,
        paused: Paused,
        /// What went wrong and where, for the author of the script.
        failed: []const u8,
    };

    /// One JSON object.
    pub fn write(self: *const Answer, out: *Io.Writer) Io.Writer.Error!void {
        const options: Json.Options = .{ .emit_null_optional_fields = false };
        switch (self.outcome) {
            .done => |json| try Json.value(.{ .status = "done", .result = Raw{ .text = json }, .receipt = self.receipt }, options, out),
            .paused => |paused| try Json.value(.{
                .status = "paused",
                .snapshot = paused.snapshot,
                .wait_key = paused.wait_key,
                .show = paused.show,
                .receipt = self.receipt,
            }, options, out),
            .failed => |reason| try Json.value(.{ .status = "failed", .@"error" = reason, .receipt = self.receipt }, options, out),
        }
    }
};

pub const Paused = struct { snapshot: []const u8, wait_key: []const u8, show: ?Raw = null };

/// What happened since the script started or was resumed. Fields without news are
/// null.
pub const Receipt = struct {
    calls: u32 = 0,
    gas: u64 = 0,
    /// Edits that are on disk.
    edits: ?u32 = null,
    diff_lines: ?u32 = null,
    /// Every file that changed, with its latest text.
    files: ?[]const FileState = null,
    /// Edits that did not fit or could not be written.
    rejected: ?u32 = null,
    /// Edits refused for want of --allow-mutate.
    denied: ?u32 = null,
    log: ?[]const []const u8 = null,

    pub const FileState = struct { path: []const u8, sha256: []const u8 };

    /// Whether it says more than that the script ran.
    pub fn hasNews(self: *const Receipt) bool {
        return self.files != null or self.rejected != null or self.denied != null or self.log != null;
    }
};

/// JSON that is already written.
pub const Raw = struct {
    text: []const u8,

    pub fn jsonStringify(self: Raw, json: *Json) Json.Error!void {
        try json.beginWriteRaw();
        try json.writer.writeAll(self.text);
        json.endWriteRaw();
    }
};

const unknown_snapshot = "no script is paused under this snapshot: it was resumed already, has expired, or the handle is mistyped";

pub const Front = struct {
    host: Host,
    store: Store,

    pub fn init(host: Host) Front {
        return .{ .host = host, .store = .{ .gpa = host.gpa } };
    }

    pub fn deinit(self: *Front) void {
        if (self.store.directory) |directory| directory.dir.close(self.host.io);
        self.store.deinit();
    }

    /// Writes the signatures that match a query, or all of them.
    pub fn discover(_: *const Front, query: []const u8, out: *Io.Writer) Io.Writer.Error!void {
        const is_empty = std.mem.trim(u8, query, " \t\r\n,").len == 0;
        try api.registry.discover(if (is_empty) "jig" else query, out);
    }

    /// The answer is allocated from `arena`.
    pub fn exec(self: *Front, arena: Allocator, args: *const ExecArgs) Allocator.Error!Answer {
        var run: Run = .start(&self.host, arena, args.ms);
        const engine = self.engineOf(&run);
        var limits = self.host.options.limits;
        limits.gas = args.gas orelse limits.gas;
        limits.memory = args.memory orelse limits.memory;
        return self.tell(&run, engine.exec(arena, args.script, limits));
    }

    pub fn @"resume"(self: *Front, arena: Allocator, args: *const ResumeArgs) Allocator.Error!Answer {
        if (args.@"error" != null and args.value != .null) return .{ .outcome = .{ .failed = "pass either value or error, not both" } };
        const unknown: Answer = .{ .outcome = .{ .failed = unknown_snapshot } };
        const id = Store.parseId(args.snapshot) orelse return unknown;
        self.openStore(false) catch return unknown;
        const bytes = try self.store.load(arena, id) orelse return unknown;
        var run: Run = .start(&self.host, arena, args.ms);
        const engine = self.engineOf(&run);
        var opened = try engine.open(arena, bytes, args.wait_key, if (args.@"error") |reason| .{ .failed = reason } else .{ .value = args.value });
        switch (opened) {
            // The snapshot stays, so the caller can correct the answer.
            .rejected => |reason| return .{ .outcome = .{ .failed = reason } },
            .session => |*session| {
                defer session.deinit();
                // Before the script goes on, so that nothing can run twice.
                if (!self.store.take(id)) return unknown;
                return self.tell(&run, session.run(arena));
            },
        }
    }

    fn engineOf(self: *const Front, run: *Run) turret.engine.Engine {
        return .{
            .gpa = self.host.gpa,
            .registry = api.registry,
            .context = .of(run),
            .max_limits = self.host.options.max_limits,
            .max_result = self.host.options.max_result,
        };
    }

    fn tell(self: *Front, run: *const Run, result: Allocator.Error!turret.engine.Report) Allocator.Error!Answer {
        const report = result catch turret.engine.Report{ .outcome = .{ .failed = "OutOfMemory: this host ran out of memory; what the receipt lists has happened" } };
        return .{
            .outcome = switch (report.outcome) {
                .done => |json| .{ .done = json },
                .failed => |reason| .{ .failed = reason },
                .suspended => |suspended| if (try self.keep(suspended.snapshot)) |id| .{ .paused = .{
                    .snapshot = try run.arena.dupe(u8, &id),
                    .wait_key = suspended.wait_key,
                    .show = if (run.shown) |shown| .{ .text = shown } else null,
                } } else .{ .failed = "the paused script could not be saved in " ++ state_path ++ ", so it cannot be resumed; what the receipt lists has happened" },
            },
            .receipt = try receiptOf(run, &report),
        };
    }

    fn receiptOf(run: *const Run, report: *const turret.engine.Report) Allocator.Error!Receipt {
        const files = try run.arena.alloc(Receipt.FileState, run.files.count());
        for (files, run.files.keys(), run.files.values()) |*file, path, sha256| file.* = .{ .path = path, .sha256 = sha256 };
        return .{
            .calls = run.calls,
            .gas = report.gas_used,
            .edits = if (run.edits > 0) run.edits else null,
            .diff_lines = if (run.edits > 0) run.diff_lines else null,
            .files = if (files.len > 0) files else null,
            .rejected = if (run.rejected > 0) run.rejected else null,
            .denied = if (run.denied > 0) run.denied else null,
            .log = if (report.logs.len > 0) report.logs else null,
        };
    }

    fn keep(self: *Front, snapshot: []const u8) Allocator.Error!?Store.Id {
        self.openStore(true) catch return null;
        return self.store.put(snapshot);
    }

    fn openStore(self: *Front, may_create: bool) !void {
        if (self.store.directory != null) return;
        const io = self.host.io;
        const options: Io.Dir.OpenOptions = .{ .iterate = true };
        const dir = self.host.root.openDir(io, state_path, options) catch |err| blk: {
            if (err != error.FileNotFound or !may_create) return err;
            const created = try self.host.root.createDirPathOpen(io, state_path, .{ .open_options = options });
            errdefer created.close(io);
            // Snapshots hold what scripts have read.
            try created.writeFile(io, .{ .sub_path = ".gitignore", .data = "*\n" });
            break :blk created;
        };
        self.store.directory = .{ .io = io, .dir = dir };
    }
};

const testing = std.testing;
const edit = @import("../edit/root.zig");

/// A repo in a temporary directory.
pub const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    pub fn init(files: []const edit.plan.File) !Fixture {
        var self: Fixture = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator) };
        errdefer self.deinit();
        for (files) |file| {
            if (std.fs.path.dirnamePosix(file.path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
            try self.tmp.dir.writeFile(testing.io, .{ .sub_path = file.path, .data = file.text });
        }
        return self;
    }

    pub fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    pub fn host(self: *const Fixture, options: run_ns.Options) Host {
        return .{ .gpa = testing.allocator, .io = testing.io, .root = self.tmp.dir, .options = options };
    }

    pub fn expectFile(self: *Fixture, path: []const u8, text: []const u8) !void {
        try testing.expectEqualStrings(text, try self.tmp.dir.readFileAlloc(testing.io, path, self.arena.allocator(), .limited(1 << 20)));
    }

    fn exec(self: *Fixture, options: run_ns.Options, script: []const u8) !Answer {
        var front: Front = .init(self.host(options));
        defer front.deinit();
        return front.exec(self.arena.allocator(), &.{ .script = script });
    }

    fn expectDone(self: *Fixture, options: run_ns.Options, script: []const u8, expected: []const u8) !Receipt {
        const answer = try self.exec(options, script);
        switch (answer.outcome) {
            .done => |json| try testing.expectEqualStrings(expected, json),
            .failed => |reason| {
                std.debug.print("{s}\n", .{reason});
                return error.ScriptFailed;
            },
            .paused => return error.ScriptPaused,
        }
        return answer.receipt;
    }

    fn expectFailed(self: *Fixture, options: run_ns.Options, script: []const u8, phrase: []const u8) !Receipt {
        const answer = try self.exec(options, script);
        errdefer std.debug.print("{any}\n", .{answer.outcome});
        try testing.expect(std.mem.find(u8, answer.outcome.failed, phrase) != null);
        return answer.receipt;
    }
};

const sources = [_]edit.plan.File{
    .{ .path = "src/a.zig", .text = "//! a\npub fn total() u32 {\n    return 1; // total\n}\n" },
    .{ .path = "src/b.zig", .text = "const a = @import(\"a.zig\");\ntest \"total\" {\n    _ = a.total();\n}\n" },
    .{ .path = "notes.txt", .text = "one\nTwo\nthree" },
};
const writes: run_ns.Options = .{ .allow_mutate = true };

test "a script searches, lists declarations and reads" {
    var f: Fixture = try .init(&sources);
    defer f.deinit();
    const receipt = try f.expectDone(.{}, "jig.find({ query: \"total\", path: \"src\", limit: 2 })",
        \\{"rows":[{"path":"src/a.zig","line":2,"text":"pub fn total() u32 {"},{"path":"src/a.zig","line":3,"text":"return 1; // total"}],"total":4}
    );
    try testing.expectEqual(1, receipt.calls);
    try testing.expect(!receipt.hasNews());
    _ = try f.expectDone(.{}, "jig.find({ query: \"two\" }).total", "0");
    _ = try f.expectDone(.{}, "jig.find({ query: \"two\", ignore_case: true }).rows.map(r => r.line)", "[2]");
    _ = try f.expectDone(.{}, "jig.find({ path: \"**/*.zig\" }).rows.map(r => r.path)", "[\"src/a.zig\",\"src/b.zig\"]");
    _ = try f.expectDone(.{}, "jig.symbols({ path: \"src/*.zig\", kind: \"fn\" })",
        \\{"rows":[{"path":"src/a.zig","name":"total","kind":"fn","line":2,"end_line":4,"pub":true}],"total":1,"unparsed":[]}
    );
    _ = try f.expectDone(.{}, "let p = jig.read({ path: \"notes.txt\", start_line: 2 }); [p.text, p.end_line, p.total_lines, p.truncated]", "[\"Two\\nthree\",3,3,false]");
    _ = try f.expectDone(.{}, "jig.read({ path: \"notes.txt\", start_line: 1, end_line: 1 }).text", "\"one\\n\"");
    _ = try f.expectFailed(.{}, "jig.read({ path: \"notes.txt\", start_line: 4 })", "has the lines 1 to 3");
    _ = try f.expectFailed(.{}, "jig.read({ path: \"../x\" })", "must not contain");
    _ = try f.expectFailed(.{}, "jig.find({ path: \"/etc\" })", "relative to the root");
    _ = try f.expectFailed(.{}, "jig.read({ path: \"none\" })", "there is no `none`");
}

test "a long file is read in parts" {
    var text: [3 * api.MAX_READ_LINES:0]u8 = undefined;
    for (&text, 0..) |*byte, at| byte.* = if (at % 2 == 0) 'x' else '\n';
    var f: Fixture = try .init(&.{.{ .path = "long.txt", .text = &text }});
    defer f.deinit();
    _ = try f.expectDone(.{},
        \\let from = 1; let sizes = []; let more = true
        \\while more { let p = jig.read({ path: "long.txt", start_line: from }); sizes.push(len(p.text)); from = p.end_line + 1; more = p.truncated }
        \\sizes
    , "[2000,1000]");
}

test "PLANTED: by default an edit cannot write, and the receipt says that one tried" {
    var f: Fixture = try .init(&sources);
    defer f.deinit();
    const script = "jig.edit({ ops: [{ kind: \"rename_ident\", path: \"src\", old: \"total\", new: \"sum\" }], dry_run: false })";
    const receipt = try f.expectFailed(.{}, script, "--allow-mutate");
    try testing.expectEqual(1, receipt.denied);
    try testing.expectEqual(null, receipt.files);
    // A script that hides the error does not hide the attempt.
    const caught = try f.expectDone(.{}, "try { " ++ script ++ " } catch e { }\n1", "1");
    try testing.expectEqual(1, caught.denied);
    for (sources) |file| try f.expectFile(file.path, file.text);

    // A dry run shows what would happen.
    const dry = try f.expectDone(.{}, "let r = jig.edit({ ops: [{ kind: \"rename_ident\", path: \"src\", old: \"total\", new: \"sum\" }], dry_run: true }); [r.ok, r.applied, r.files_changed, r.diff_lines, r.diff.split(\"\\n\")[5]]", "[true,false,2,4,\"+pub fn sum() u32 {\"]");
    try testing.expectEqual(null, dry.files);
    for (sources) |file| try f.expectFile(file.path, file.text);
}

test "PLANTED: an edit that breaks the syntax changes no file at all" {
    var f: Fixture = try .init(&sources);
    defer f.deinit();
    const receipt = try f.expectDone(writes,
        \\let r = jig.edit({ dry_run: false, ops: [
        \\  { kind: "exact", path: "src/a.zig", old: "return 1", new: "return 2" },
        \\  { kind: "exact", path: "src/b.zig", old: "a.total();", new: "a.total(;" }
        \\] })
        \\[r.ok, r.ast_ok, r.applied, r.files_changed, r.problems.map(p => [p.kind, p.path, p.line])]
    , "[false,false,false,0,[[\"syntax\",\"src/b.zig\",3]]]");
    try testing.expectEqual(1, receipt.rejected);
    try testing.expectEqual(null, receipt.files);
    for (sources) |file| try f.expectFile(file.path, file.text);
}

test "PLANTED: a rename leaves strings and comments alone" {
    var f: Fixture = try .init(&sources);
    defer f.deinit();
    const receipt = try f.expectDone(writes, "jig.edit({ ops: [{ kind: \"rename_ident\", path: \"src\", old: \"total\", new: \"sum\" }], dry_run: false }).ok", "true");
    try f.expectFile("src/a.zig", "//! a\npub fn sum() u32 {\n    return 1; // total\n}\n");
    try f.expectFile("src/b.zig", "const a = @import(\"a.zig\");\ntest \"total\" {\n    _ = a.sum();\n}\n");
    try testing.expectEqual(2, receipt.files.?.len);
}

test "PLANTED: the receipt survives whatever happens after an edit" {
    const change = "jig.edit({ ops: [{ kind: \"exact\", path: \"notes.txt\", old: \"one\", new: \"1\" }], dry_run: false, max_diff_bytes: 0 })\n";
    const after = "1\nTwo\nthree";
    const Case = struct { rest: []const u8, reason: []const u8 };
    for ([_]Case{
        // More than `max_result`.
        .{ .rest = "\"x\".repeat(200000)", .reason = "ResultTooLarge" },
        .{ .rest = "fail(\"later\")", .reason = "later" },
        .{ .rest = "while true { }", .reason = "OutOfGas" },
        .{ .rest = "let s = \"x\"; while true { s = s + s }", .reason = "OutOfMemory" },
        .{ .rest = "jig.read({ path: \"../x\" })", .reason = "must not contain" },
    }) |case| {
        var f: Fixture = try .init(&sources);
        defer f.deinit();
        const script = try f.arena.allocator().print("{s}{s}", .{ change, case.rest });
        const receipt = try f.expectFailed(writes, script, case.reason);
        try testing.expectEqual(1, receipt.edits);
        try testing.expectEqual(2, receipt.diff_lines);
        try testing.expectEqual(1, receipt.files.?.len);
        try testing.expectEqualStrings("notes.txt", receipt.files.?[0].path);
        try testing.expectEqualStrings(try edit.digestOf(f.arena.allocator(), after), receipt.files.?[0].sha256);
        try f.expectFile("notes.txt", after);
    }
    // The receipt inside the script is as complete when its diff is cut off.
    var f: Fixture = try .init(&sources);
    defer f.deinit();
    _ = try f.expectDone(writes, "let r = " ++ change ++ "[r.ok, r.applied, r.diff, r.diff_truncated, r.diff_lines, r.files.map(x => [x.path, len(x.sha256)])]", "[true,true,\"\",true,2,[[\"notes.txt\",64]]]");
}

test "two edits of one file leave one entry with the latest text" {
    var f: Fixture = try .init(&sources);
    defer f.deinit();
    const receipt = try f.expectDone(writes,
        \\for pair in [["one", "1"], ["Two", "2"]] {
        \\  jig.edit({ dry_run: false, ops: [{ kind: "exact", path: "./notes.txt", old: pair[0], new: pair[1] }] })
        \\}
        \\jig.read({ path: "notes.txt" }).sha256
    , try std.fmt.allocPrint(f.arena.allocator(), "\"{s}\"", .{try edit.digestOf(f.arena.allocator(), "1\n2\nthree")}));
    try testing.expectEqual(2, receipt.edits);
    try testing.expectEqual(1, receipt.files.?.len);
    try testing.expectEqualStrings(try edit.digestOf(f.arena.allocator(), "1\n2\nthree"), receipt.files.?[0].sha256);
}

test "a paused script goes on in another process, once, and nothing is lost" {
    var f: Fixture = try .init(&sources);
    defer f.deinit();
    const arena = f.arena.allocator();
    var first: Front = .init(f.host(writes));
    const paused = blk: {
        defer first.deinit();
        break :blk try first.exec(arena, &.{ .script =
            \\let made = []
            \\log("before")
            \\for name in ["one", "Two"] {
            \\  let new = jig.pause({ key: "name for " + name, show: { name } })
            \\  jig.edit({ dry_run: false, ops: [{ kind: "exact", path: "notes.txt", old: name, new }] })
            \\  made.push(new)
            \\}
            \\log("after")
            \\made
        });
    };
    try testing.expectEqualStrings("name for one", paused.outcome.paused.wait_key);
    try testing.expectEqualStrings("{\"name\":\"one\"}", paused.outcome.paused.show.?.text);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"before"}), paused.receipt.log.?);

    var second: Front = .init(f.host(writes));
    defer second.deinit();
    var args: ResumeArgs = .{ .snapshot = paused.outcome.paused.snapshot, .wait_key = "name for Two", .value = .{ .string = "1" } };
    // A wrong key costs nothing.
    try testing.expect(std.mem.find(u8, (try second.@"resume"(arena, &args)).outcome.failed, "wait key") != null);
    args.wait_key = "name for one";
    const again = try second.@"resume"(arena, &args);
    try testing.expectEqualStrings("name for Two", again.outcome.paused.wait_key);
    try testing.expectEqual(1, again.receipt.edits);
    try testing.expectEqual(null, again.receipt.log);
    try testing.expectEqualStrings(unknown_snapshot, (try second.@"resume"(arena, &args)).outcome.failed);

    const last = try second.@"resume"(arena, &.{ .snapshot = again.outcome.paused.snapshot, .wait_key = "name for Two", .value = .{ .string = "2" } });
    try testing.expectEqualStrings("[\"1\",\"2\"]", last.outcome.done);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"after"}), last.receipt.log.?);
    try f.expectFile("notes.txt", "1\n2\nthree");
    try f.expectFile(state_path ++ "/.gitignore", "*\n");
}

test "a pause can end with an error, and unknown handles are refused" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    const arena = f.arena.allocator();
    var front: Front = .init(f.host(.{}));
    defer front.deinit();
    try testing.expectEqualStrings(unknown_snapshot, (try front.@"resume"(arena, &.{ .snapshot = "../../x", .wait_key = "k" })).outcome.failed);
    try testing.expectEqualStrings(unknown_snapshot, (try front.@"resume"(arena, &.{ .snapshot = "00000000000000000000000000000000", .wait_key = "k" })).outcome.failed);
    const paused = try front.exec(arena, &.{ .script = "try { jig.pause({ key: \"k\" }) } catch e { return e.message }" });
    const args: ResumeArgs = .{ .snapshot = paused.outcome.paused.snapshot, .wait_key = "k", .@"error" = "no" };
    try testing.expectEqualStrings("\"no\"", (try front.@"resume"(arena, &args)).outcome.done);
    try testing.expect((try front.exec(arena, &.{ .script = "jig.pause({ key: \"\" })" })).outcome == .failed);
}

test "calls and time are limited" {
    var f: Fixture = try .init(&sources);
    defer f.deinit();
    const receipt = try f.expectFailed(.{ .max_calls = 2 }, "for i in 0..5 { jig.find({ path: \"notes.txt\" }) }", "may make 2 calls");
    try testing.expectEqual(2, receipt.calls);
    _ = try f.expectFailed(.{ .max_ms = 0 }, "jig.find({ path: \"notes.txt\" })", "the time of this script is over");
}

test "checks in this process give findings of one shape" {
    var f: Fixture = try .init(&(sources ++ [_]edit.plan.File{
        .{ .path = "tools/x.py", .text = "" },
        .{ .path = "src/io.zig", .text = "const std = @import(\"std\");\npub fn f() void {\n    std.posix.close(1);\n}\n" },
        .{ .path = "placement.zon", .text =
        \\.{ .rules = .{.{
        \\    .id = "time.sleep",
        \\    .need = "Waiting",
        \\    .use = .{.{ .module = "clock", .path = "wait" }},
        \\    .bans = .{.{ .zig_path = "std.posix.close" }},
        \\    .planted = .{.{ .path = "src/a.zig", .text = "const c = @import(\"std\").posix.close;" }},
        \\    .lookalike = .{.{ .path = "src/a.zig", .text = "const c = @import(\"std\").posix.open;" }},
        \\}} }
        },
    }));
    defer f.deinit();
    // The temporary directory is in one that git ignores, and `placement` leaves
    // ignored files out. A repo of its own ends that.
    if (std.process.run(f.arena.allocator(), testing.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .dir = f.tmp.dir } })) |result| {
        try testing.expect(result.term.success());
    } else |err| if (err != error.FileNotFound) return err;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "{ kind: \"non_zig\" }", "[false,1,[[\"unlisted\",\"tools/x.py\",0]]]" },
        .{ "{ kind: \"static_check\" }", "[false,1,[[\"no-direct-io\",\"src/io.zig\",3]]]" },
        .{ "{ kind: \"static_check\", exempt: [\"src/io.zig\"] }", "[true,0,[]]" },
        .{ "{ kind: \"static_check\", path: \"src/a.zig\" }", "[true,0,[]]" },
        .{ "{ kind: \"placement\" }", "[false,1,[[\"time.sleep\",\"src/io.zig\",3]]]" },
    }) |case| {
        const script = try f.arena.allocator().print("let r = jig.check({s}); [r.passed, r.errors, r.findings.map(d => [d.rule, d.path, d.line])]", .{case[0]});
        _ = f.expectDone(.{}, script, case[1]) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
    }
    _ = try f.expectDone(.{}, "let r = jig.check({ kind: \"non_zig\", limit: 0 }); [r.passed, r.errors, len(r.findings), r.omitted]", "[false,1,0,1]");
    for ([_]Case{
        .{ "{ kind: \"placement\", path: \"none.zon\" }", "FileNotFound" },
        .{ "{ kind: \"zig\", step: \"install\" }", "without --allow-mutate, only the step `check`" },
        .{ "{ kind: \"zig\", step: \"--fuzz\" }", "must be the name of a build step" },
        .{ "{ kind: \"zig\" }", "the host names no compiler" },
        .{ "{ kind: \"zig\", path: \"src\" }", "`path` is not for zig" },
        .{ "{ kind: \"non_zig\", step: \"x\" }", "`step` is for zig" },
    }) |case| _ = try f.expectFailed(.{}, try f.arena.allocator().print("jig.check({s})", .{case[0]}), case[1]);
}

test "an answer is one JSON object" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try (Answer{ .outcome = .{ .done = "[1]" }, .receipt = .{ .calls = 1, .gas = 2 } }).write(&out.writer);
    try out.writer.writeByte('\n');
    try (Answer{ .outcome = .{ .paused = .{ .snapshot = "ab", .wait_key = "k", .show = .{ .text = "{}" } } } }).write(&out.writer);
    try out.writer.writeByte('\n');
    try (Answer{ .outcome = .{ .failed = "a\"b" }, .receipt = .{ .files = &.{.{ .path = "x", .sha256 = "00" }} } }).write(&out.writer);
    try testing.expectEqualStrings(
        \\{"status":"done","result":[1],"receipt":{"calls":1,"gas":2}}
        \\{"status":"paused","snapshot":"ab","wait_key":"k","show":{},"receipt":{"calls":0,"gas":0}}
        \\{"status":"failed","error":"a\"b","receipt":{"calls":0,"gas":0,"files":[{"path":"x","sha256":"00"}]}}
    , out.written());
}
