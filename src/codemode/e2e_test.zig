//! Runs the built `jig` on small projects, with real scripts, the real compiler
//! and the real `affected-tests`.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const paths = @import("paths");

const MAX_OUTPUT_BYTES: usize = 8 * 1024 * 1024;

const main_source =
    \\const std = @import("std");
    \\const shapes = @import("shapes.zig");
    \\
    \\/// Uses area.
    \\pub fn double(side: u32) u32 {
    \\    return 2 * shapes.area(side); // area
    \\}
    \\
    \\test "area" {
    \\    try std.testing.expectEqual(18, double(3));
    \\}
    \\
;
const shapes_source =
    \\pub fn area(side: u32) u32 {
    \\    return side * side;
    \\}
    \\
;
const build_source =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const mod = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = b.graph.host });
    \\    b.step("check", "Check").dependOn(&b.addTest(.{ .root_module = mod }).step);
    \\    const run = b.addSystemCommand(&.{ "TOOL", "--zig" });
    \\    run.addFileArg(.zig_exe);
    \\    run.setCwd(b.path("."));
    \\    run.has_side_effects = true;
    \\    run.addPassthruArgs();
    \\    b.step("test-affected", "Test").dependOn(&run.step);
    \\}
    \\
;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    jig: []const u8,
    environ: std.process.Environ.Map,

    fn init() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.tmp = testing.tmpDir(.{});
        self.arena = .init(testing.allocator);
        errdefer {
            self.arena.deinit();
            self.tmp.cleanup();
        }
        const arena = self.arena.allocator();
        self.root = try self.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        self.jig = try Io.Dir.cwd().realPathFileAlloc(testing.io, paths.jig, arena);
        self.environ = try testing.environ.createMap(arena);
        for ([_][]const u8{ "JIG_WRAP_CHAIN", "ZIG_PROGRESS", "CLICOLOR_FORCE" }) |name| _ = self.environ.swapRemove(name);
        try self.environ.put("JIG_REAL_ZIG", paths.zig);
        const tool = try Io.Dir.cwd().realPathFileAlloc(testing.io, paths.affected_tests, arena);
        // Backslashes of a Windows path would be escapes.
        std.mem.replaceScalar(u8, tool, '\\', '/');
        try self.tmp.dir.createDirPath(testing.io, "src");
        try self.write("build.zig", try std.mem.replaceOwned(u8, arena, build_source, "TOOL", tool));
        try self.write("src/root.zig", main_source);
        try self.write("src/shapes.zig", shapes_source);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn expectFile(self: *Fixture, path: []const u8, text: []const u8) !void {
        try testing.expectEqualStrings(text, try self.tmp.dir.readFileAlloc(testing.io, path, self.arena.allocator(), .limited(1 << 20)));
    }

    /// Runs `jig` in the project, checks its exit code and returns its answer.
    fn run(self: *Fixture, code: u8, args: []const []const u8) !Answer {
        const arena = self.arena.allocator();
        const result = try std.process.run(arena, testing.io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{self.jig}, args }),
            .cwd = .{ .path = self.root },
            .environ_map = &self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        });
        errdefer std.debug.print("{f}\nstdout:\n{s}\nstderr:\n{s}\n", .{ result.term, result.stdout, result.stderr });
        try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
        try testing.expectEqualStrings("", result.stderr);
        return std.json.parseFromSliceLeaky(Answer, arena, result.stdout, .{});
    }
};

const Answer = struct {
    status: enum { done, failed, paused },
    result: std.json.Value = .null,
    @"error": []const u8 = "",
    snapshot: []const u8 = "",
    wait_key: []const u8 = "",
    show: std.json.Value = .null,
    receipt: struct {
        calls: u32,
        gas: u64,
        edits: u32 = 0,
        diff_lines: u32 = 0,
        files: []const struct { path: []const u8, sha256: []const u8 } = &.{},
        rejected: u32 = 0,
        denied: u32 = 0,
        log: []const []const u8 = &.{},
    },
};

const chained =
    \\let found = jig.symbols({ path: "src", name: "area", kind: "fn" }).rows
    \\if len(found) != 1 { fail("expected one function") }
    \\let edited = jig.edit({ dry_run: false, ops: [{ kind: "rename_ident", path: "src/**/*.zig", old: found[0].name, new: "square" }] })
    \\if !edited.ok { return edited.problems }
    \\let checked = jig.check({ kind: "zig" })
    \\return { files: edited.files.map(f => f.path), passed: checked.passed, findings: checked.findings }
;

test "one script finds a function, renames it everywhere and compiles the result" {
    const f: *Fixture = try .init();
    defer f.deinit();
    try f.write("rename.txt", chained);
    const answer = try f.run(0, &.{ "exec", "--allow-mutate", "rename.txt" });
    try testing.expectEqual(3, answer.receipt.calls);
    try testing.expect(answer.result.object.get("passed").?.bool);
    try testing.expectEqual(2, answer.result.object.get("files").?.array.items.len);
    try testing.expectEqual(2, answer.receipt.files.len);
    // The comments and the name of the test still say area.
    const renamed = try std.mem.replaceOwned(u8, f.arena.allocator(), main_source, "shapes.area(", "shapes.square(");
    try f.expectFile("src/root.zig", renamed);
    try f.expectFile("src/shapes.zig", try std.mem.replaceOwned(u8, f.arena.allocator(), shapes_source, "area", "square"));
}

test "PLANTED: without --allow-mutate the same script changes nothing" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const answer = try f.run(1, &.{ "exec", "-e", chained });
    try testing.expectEqual(.failed, answer.status);
    try testing.expect(std.mem.find(u8, answer.@"error", "--allow-mutate") != null);
    try testing.expectEqual(1, answer.receipt.denied);
    try f.expectFile("src/root.zig", main_source);
    try f.expectFile("src/shapes.zig", shapes_source);
}

test "PLANTED: an edit that would not parse is refused before anything is written" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const answer = try f.run(0, &.{
        "exec", "--allow-mutate", "-e",
        \\let r = jig.edit({ dry_run: false, ops: [
        \\  { kind: "rename_ident", path: "src", old: "area", new: "square" },
        \\  { kind: "exact", path: "src/shapes.zig", old: "side * side;", new: "side * ;" }
        \\] })
        \\{ ok: r.ok, kind: r.problems[0].kind }
    });
    try testing.expect(!answer.result.object.get("ok").?.bool);
    try testing.expectEqualStrings("syntax", answer.result.object.get("kind").?.string);
    try testing.expectEqual(1, answer.receipt.rejected);
    try f.expectFile("src/root.zig", main_source);
    try f.expectFile("src/shapes.zig", shapes_source);
}

test "PLANTED: a rename in one file only is caught by the compiler, at its place" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const answer = try f.run(0, &.{
        "exec", "--allow-mutate", "-e",
        \\jig.edit({ dry_run: false, ops: [{ kind: "rename_ident", path: "src/shapes.zig", old: "area", new: "square" }] })
        \\let c = jig.check({ kind: "zig" })
        \\{ passed: c.passed, path: c.findings[0].path.replace("\\", "/"), line: c.findings[0].line, message: c.findings[0].message }
    });
    const result = answer.result.object;
    try testing.expect(!result.get("passed").?.bool);
    try testing.expectEqualStrings("src/root.zig", result.get("path").?.string);
    try testing.expectEqual(6, result.get("line").?.integer);
    try testing.expect(std.mem.find(u8, result.get("message").?.string, "area") != null);
}

test "affected tests run, are skipped, and fail" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const script = "let c = jig.check({ kind: \"affected_tests\" }); { passed: c.passed, checked: c.checked, skipped: c.skipped, rules: c.findings.map(x => x.rule) }";
    const Expected = struct { passed: bool, checked: u32, skipped: u32, rules: []const []const u8 };
    const expect = struct {
        fn expect(own: *Fixture, answer: Answer, expected: Expected) !void {
            const result = try std.json.parseFromValueLeaky(Expected, own.arena.allocator(), answer.result, .{});
            try testing.expectEqual(expected.passed, result.passed);
            try testing.expectEqual(expected.checked, result.checked);
            try testing.expectEqual(expected.skipped, result.skipped);
            if (expected.rules.len == 0) try testing.expectEqual(0, result.rules.len) else try testing.expectEqualStrings(expected.rules[0], result.rules[0]);
        }
    }.expect;
    try expect(f, try f.run(0, &.{ "exec", "-e", script }), .{ .passed = true, .checked = 1, .skipped = 0, .rules = &.{} });
    try expect(f, try f.run(0, &.{ "exec", "-e", script }), .{ .passed = true, .checked = 1, .skipped = 1, .rules = &.{} });
    try f.write("src/shapes.zig", "pub fn area(side: u32) u32 {\n    return side;\n}\n");
    try expect(f, try f.run(0, &.{ "exec", "-e", script }), .{ .passed = false, .checked = 1, .skipped = 0, .rules = &.{"test"} });

    // Without the step there is no verdict but a failure.
    const missing = try f.run(0, &.{ "exec", "--allow-mutate", "-e", "let c = jig.check({ kind: \"affected_tests\", step: \"none\" }); [c.passed, len(c.findings) > 0]" });
    try testing.expect(!missing.result.array.items[0].bool and missing.result.array.items[1].bool);
    // A step that passes without a report proves nothing.
    const silent = try f.run(1, &.{ "exec", "--allow-mutate", "-e", "jig.check({ kind: \"affected_tests\", step: \"check\" })" });
    try testing.expect(silent.@"error".len > 0);
}

const Client = struct {
    f: *Fixture,
    child: std.process.Child,
    reader: Io.File.Reader,

    fn start(f: *Fixture) !Client {
        const child = try std.process.spawn(testing.io, .{
            .argv = &.{ f.jig, "mcp", "--allow-mutate" },
            .cwd = .{ .path = f.root },
            .environ_map = &f.environ,
            .stdin = .pipe,
            .stdout = .pipe,
        });
        return .{ .f = f, .child = child, .reader = child.stdout.?.readerStreaming(testing.io, try f.arena.allocator().alloc(u8, 1 << 20)) };
    }

    /// Returns the first text of the result.
    fn exec(self: *Client, script: []const u8) ![]const u8 {
        const arena = self.f.arena.allocator();
        const line = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 1, .method = "tools/call", .params = .{ .name = "exec", .arguments = .{ .script = script } } }, .{});
        try self.child.stdin.?.writeStreamingAll(testing.io, try std.mem.concat(arena, u8, &.{ line, "\n" }));
        const Reply = struct { result: struct { content: []const struct { text: []const u8 } } };
        const reply = (try self.reader.interface.takeDelimiter('\n')).?;
        return (try std.json.parseFromSliceLeaky(Reply, arena, try arena.dupe(u8, reply), .{ .ignore_unknown_fields = true })).result.content[0].text;
    }
};

test "a script paused under the server is resumed from the command line" {
    const f: *Fixture = try .init();
    defer f.deinit();
    const Paused = struct { snapshot: []const u8, wait_key: []const u8 };
    const paused = blk: {
        var client: Client = try .start(f);
        // The process that paused the script is gone when it goes on.
        defer client.child.kill(testing.io);
        const text = try client.exec(
            \\let edited = jig.edit({ dry_run: false, ops: [{ kind: "exact", path: "src/shapes.zig", old: "side * side", new: jig.pause({ key: "formula" }) }] })
            \\{ ok: edited.ok }
        );
        break :blk try std.json.parseFromSliceLeaky(Paused, f.arena.allocator(), text, .{ .ignore_unknown_fields = true });
    };
    try testing.expectEqualStrings("formula", paused.wait_key);
    const answer = try f.run(0, &.{ "resume", "--allow-mutate", paused.snapshot, "formula", "\"side * (side)\"" });
    try testing.expect(answer.result.object.get("ok").?.bool);
    try testing.expectEqualStrings("src/shapes.zig", answer.receipt.files[0].path);
    const again = try f.run(1, &.{ "resume", "--allow-mutate", paused.snapshot, "formula", "1" });
    try testing.expectStringStartsWith(again.@"error", "no script is paused");
    try testing.expectEqual(.paused, (try f.run(3, &.{ "exec", "-e", "jig.pause({ key: \"k\" })" })).status);
}
