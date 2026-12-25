//! Runs the built `jig`, both around the real compiler and around scripts that
//! stand in for it.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const paths = @import("paths");

const MAX_OUTPUT_BYTES: usize = 8 * 1024 * 1024;
const hint = "jig hint: ";

const outdated =
    \\const std = @import("std");
    \\
    \\pub fn main() !void {
    \\    try std.io.getStdOut().writer().print("hello\n", .{});
    \\}
    \\
;
const current =
    \\const std = @import("std");
    \\
    \\pub fn main(init: std.process.Init) !void {
    \\    var buffer: [64]u8 = undefined;
    \\    var w = std.Io.File.stdout().writer(init.io, &buffer);
    \\    try w.interface.print("hello\n", .{});
    \\    try w.interface.flush();
    \\}
    \\
    \\test "passes" {}
    \\
;
const build_script =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = b.graph.host });
    \\    const exe = b.addExecutable(.{ .name = "app", .root_module = mod });
    \\    b.installArtifact(exe);
    \\    b.step("test", "Test").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    \\}
    \\
;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    jig: []const u8,
    zig: []const u8,
    environ: std.process.Environ.Map,

    /// `bin/zig` is a link to `jig`, first in PATH.
    fn init() !*Fixture {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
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
        self.zig = paths.zig;
        self.environ = try testing.environ.createMap(arena);
        // The build around these tests can itself run under a wrapper.
        for ([_][]const u8{ "JIG_REAL_ZIG", "JIG_WRAP_CONFIG", "JIG_WRAP_QUIET", "JIG_WRAP_CHAIN", "ZIG_PROGRESS", "CLICOLOR_FORCE" }) |name| {
            _ = self.environ.swapRemove(name);
        }
        try self.tmp.dir.createDirPath(testing.io, "bin");
        try self.tmp.dir.symLink(testing.io, self.jig, "bin/zig", .{});
        const path = self.environ.get("PATH") orelse "";
        try self.environ.put("PATH", try arena.print("{s}/bin:{s}:{s}", .{ self.root, std.fs.path.dirname(self.zig) orelse ".", path }));
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirnamePosix(path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    /// Uses a shell script as the real compiler.
    fn script(self: *Fixture, body: []const u8) !void {
        const text = try self.arena.allocator().print("#!/bin/sh\n{s}\n", .{body});
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = "fake", .data = text, .flags = .{ .permissions = .fromMode(0o755) } });
        try self.environ.put("JIG_REAL_ZIG", try self.arena.allocator().print("{s}/fake", .{self.root}));
    }

    fn run(self: *Fixture, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(self.arena.allocator(), testing.io, .{
            .argv = argv,
            .cwd = .{ .path = self.root },
            .environ_map = &self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        });
    }

    /// Runs `args` as the link called `zig`.
    fn standIn(self: *Fixture, args: []const []const u8) !std.process.RunResult {
        const arena = self.arena.allocator();
        const link = try arena.print("{s}/bin/zig", .{self.root});
        return self.run(try std.mem.concat(arena, []const u8, &.{ &.{link}, args }));
    }

    fn direct(self: *Fixture, args: []const []const u8) !std.process.RunResult {
        return self.run(try std.mem.concat(self.arena.allocator(), []const u8, &.{ &.{self.zig}, args }));
    }

    fn git(self: *Fixture, args: []const []const u8) !void {
        const identity = [_][]const u8{ "git", "-c", "user.name=t", "-c", "user.email=t@localhost", "-c", "commit.gpgsign=false" };
        const result = self.run(try std.mem.concat(self.arena.allocator(), []const u8, &.{ &identity, args })) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        try testing.expect(result.term.success());
    }
};

fn expectExit(code: u8, result: std.process.RunResult) !void {
    errdefer std.debug.print("{f}\nstdout:\n{s}\nstderr:\n{s}\n", .{ result.term, result.stdout, result.stderr });
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
}

/// Splits off what the wrapper added, which must be whole lines at the end.
fn splitHints(stderr: []const u8) struct { []const u8, []const u8 } {
    const at = if (std.mem.startsWith(u8, stderr, hint)) 0 else if (std.mem.find(u8, stderr, "\n" ++ hint)) |at| at + 1 else stderr.len;
    return .{ stderr[0..at], stderr[at..] };
}

fn expectHints(result: std.process.RunResult, expected: []const []const u8) !void {
    _, const added = splitHints(result.stderr);
    errdefer std.debug.print("stderr:\n{s}\n", .{result.stderr});
    try testing.expectEqual(expected.len, std.mem.countScalar(u8, added, '\n'));
    var lines = std.mem.tokenizeScalar(u8, added, '\n');
    for (expected) |want| {
        const line = lines.next().?;
        errdefer std.debug.print("want: {s}\n", .{want});
        try testing.expect(std.mem.startsWith(u8, line, hint));
        try testing.expect(std.mem.find(u8, line, want) != null);
    }
}

test "real zig: an outdated name gets its replacement, and all else is unchanged" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.write("a.zig", outdated);
    const args = [_][]const u8{ "build-exe", "-fno-emit-bin", "a.zig" };
    const plain = try fixture.direct(&args);
    try expectExit(1, plain);
    for ([_]std.process.RunResult{
        try fixture.standIn(&args),
        try fixture.run(&.{ fixture.jig, "wrap", "--", "build-exe", "-fno-emit-bin", "a.zig" }),
        try fixture.run(&.{ fixture.jig, "wrap", "--", "zig", "build-exe", "-fno-emit-bin", "a.zig" }),
    }) |result| {
        try expectExit(1, result);
        try testing.expectEqualStrings(plain.stdout, result.stdout);
        try testing.expectEqualStrings(plain.stderr, splitHints(result.stderr)[0]);
        try expectHints(result, &.{"a.zig:4:13: std.io.getStdOut() is gone: `var w = std.Io.File.stdout().writer(io, &buffer);`"});
    }
}

test "real zig: a failing build gets hints for the sources and for the build script" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.write("build.zig", build_script);
    try fixture.write("src/main.zig", outdated);
    const broken = try fixture.standIn(&.{"build"});
    try expectExit(1, broken);
    try expectHints(broken, &.{"src/main.zig:4:13: std.io.getStdOut() is gone"});
    try fixture.write("build.zig", "const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    if (b.args) |args| _ = args;\n}\n");
    const script_error = try fixture.standIn(&.{"build"});
    try expectExit(1, script_error);
    try expectHints(script_error, &.{"build.zig:3:11: `if (b.args) |args| run.addArgs(args)` is `run.addPassthruArgs();`"});
}

test "real zig: a passing build and test add nothing" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.write("build.zig", build_script);
    try fixture.write("src/main.zig", current);
    for ([_][]const []const u8{ &.{"build"}, &.{ "build", "test" }, &.{ "test", "src/main.zig" }, &.{ "build", "--summary", "all" } }) |args| {
        const result = try fixture.standIn(args);
        try expectExit(0, result);
        try testing.expect(std.mem.find(u8, result.stderr, "jig") == null);
    }
    // Nothing is left to do now, so both say the same.
    const plain = try fixture.direct(&.{"build"});
    const wrapped = try fixture.standIn(&.{"build"});
    try testing.expectEqualStrings(plain.stdout, wrapped.stdout);
    try testing.expectEqualStrings(plain.stderr, wrapped.stderr);
}

test "real zig: a link called zig finds the compiler behind it" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    const plain = try fixture.direct(&.{"version"});
    const wrapped = try fixture.standIn(&.{"version"});
    try expectExit(0, wrapped);
    try testing.expectEqualStrings(plain.stdout, wrapped.stdout);
    // By name, as a shell does.
    const by_name = try fixture.run(&.{ "/bin/sh", "-c", "zig version" });
    try expectExit(0, by_name);
    try testing.expectEqualStrings(plain.stdout, by_name.stdout);
}

test "a wrapper that finds only wrappers gives up at once" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const bin = try arena.print("{s}/bin", .{fixture.root});
    try fixture.environ.put("PATH", bin);
    const alone = try fixture.standIn(&.{"build"});
    try expectExit(127, alone);
    try testing.expectEqualStrings("jig wrap: there is no other zig on PATH; set JIG_REAL_ZIG to the real one\n", alone.stderr);

    // A second copy is another file, so only the chain can tell.
    try fixture.tmp.dir.createDirPath(testing.io, "copy");
    try Io.Dir.cwd().copyFile(fixture.jig, fixture.tmp.dir, "copy/zig", testing.io, .{ .permissions = .fromMode(0o755) });
    try fixture.environ.put("PATH", try arena.print("{s}:{s}/copy", .{ bin, fixture.root }));
    for ([_][]const u8{ "build", "version" }) |command| try expectExit(127, try fixture.standIn(&.{command}));

    try fixture.environ.put("JIG_REAL_ZIG", try arena.print("{s}/zig", .{bin}));
    const named = try fixture.standIn(&.{"build"});
    try expectExit(127, named);
    try testing.expectEqualStrings("jig wrap: JIG_REAL_ZIG names this wrapper; set it to the real zig\n", named.stderr);

    // Neither file is the wrapper, but the script comes back to it.
    try fixture.environ.put("PATH", try arena.print("{s}:/usr/bin:/bin", .{bin}));
    try fixture.script("exec zig \"$@\"");
    const looping = try fixture.standIn(&.{"build"});
    try expectExit(127, looping);
    try testing.expect(std.mem.find(u8, looping.stderr, "wrappers around zig start each other") != null);
}

test "every byte and every exit code comes through" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.script(
        \\printf 'args:%s|' "$@"
        \\printf 'a\000b\377' >&2
        \\cat
        \\exit "${CODE:-0}"
    );
    for ([_]u8{ 0, 1, 2, 125, 255 }) |code| {
        try fixture.environ.put("CODE", try fixture.arena.allocator().print("{d}", .{code}));
        // One that is watched and one that is not.
        for ([_][]const u8{ "build", "version" }) |command| {
            const result = try fixture.standIn(&.{ command, "", "a b", "--", "$x" });
            try expectExit(code, result);
            try testing.expectEqualStrings("a\x00b\xff", result.stderr);
            const expected = try fixture.arena.allocator().print("args:{s}|args:|args:a b|args:--|args:$x|", .{command});
            try testing.expectEqualStrings(expected, result.stdout);
        }
    }
}

test "output larger than what is searched comes through whole" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.script("head -c 6000000 /dev/zero | tr '\\0' x >&2; exit 3");
    const result = try fixture.standIn(&.{"build"});
    try expectExit(3, result);
    try testing.expectEqual(6_000_000, result.stderr.len);
}

const fake_error =
    \\cat >&2 <<'END'
    \\a.zig:1:2: error: root source file struct 'time' has no member named 'sleep'
    \\/opt/zig/lib/std/time.zig:1:1: note: struct declared here
    \\END
    \\exit 1
;

test "machine readable output and quiet mode are left alone" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.script("echo '{\"errors\":[{\"message\":\"x\"}]}' >&2; exit 1");
    for ([_][]const []const u8{ &.{ "build", "--error-format=json" }, &.{ "build-exe", "--error-format=json-compact", "a.zig" }, &.{ "build", "--error-format", "json" } }) |args| {
        const result = try fixture.standIn(args);
        try expectExit(1, result);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, result.stderr, .{});
        parsed.deinit();
    }
    try fixture.script(fake_error);
    try expectHints(try fixture.standIn(&.{ "build", "--error-format=text" }), &.{"a.zig:1:2: sleep through Io"});
    try expectHints(try fixture.standIn(&.{ "build", "--error-format=json" }), &.{});
    try expectHints(try fixture.standIn(&.{"version"}), &.{});
    try fixture.environ.put("JIG_WRAP_QUIET", "1");
    try expectHints(try fixture.standIn(&.{"build"}), &.{});
}

test "hints of the caller are used, and a broken config never stops the command" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.script(fake_error);
    try fixture.write("rules.zon", ".{ .hints = .{.{ .id = \"own\", .any = .{\"named 'sleep'\"}, .say = \"use the timer of the app\" }} }");
    const by_option = [_][]const u8{ fixture.jig, "wrap", "--config", "rules.zon", "--", "build" };
    try expectHints(try fixture.run(&by_option), &.{"a.zig:1:2: use the timer of the app"});
    try fixture.environ.put("JIG_WRAP_CONFIG", "rules.zon");
    try expectHints(try fixture.standIn(&.{"build"}), &.{"a.zig:1:2: use the timer of the app"});
    for ([_][]const u8{ ".{ .hintz = 1 }", ".{ .hints = .{.{ .id = \"own\", .any = .{}, .say = \"x\" }} }" }) |text| {
        try fixture.write("rules.zon", text);
        const result = try fixture.run(&by_option);
        try expectExit(1, result);
        try expectHints(result, &.{ "rules.zon is not used: ", "sleep through Io" });
    }
    try fixture.environ.put("JIG_WRAP_CONFIG", "none.zon");
    try expectHints(try fixture.standIn(&.{"build"}), &.{ "none.zon is not used: FileNotFound", "sleep through Io" });
}

test "misplaced code gets the right call next to the compiler output" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.git(&.{ "init", "-q" });
    try fixture.write(".gitignore", "/bin/\n/fake\n.zig-cache/\nzig-out/\n");
    try fixture.write("placement.zon", @embedFile("placement_fixture"));
    try fixture.write("build.zig", build_script);
    try fixture.write("src/main.zig", current);
    try fixture.git(&.{ "add", "-A" });
    try fixture.git(&.{ "commit", "-q", "-m", "x" });
    const clean = try fixture.standIn(&.{"build"});
    try expectExit(0, clean);
    try expectHints(clean, &.{});

    // It compiles, and is still not wanted.
    try fixture.write("src/main.zig", current ++ "pub const Client = std.http.Client;\n");
    const passing = try fixture.standIn(&.{"build"});
    try expectExit(0, passing);
    const right_call = "src/main.zig:11:20: std.http.Client does not belong here; use `acme_net.client.request`";
    try expectHints(passing, &.{right_call});
    // Not worth a line for other commands.
    try expectHints(try fixture.standIn(&.{ "ast-check", "src/main.zig" }), &.{});

    // Named by the compiler, and not changed since the last commit.
    try fixture.write("src/main.zig", outdated ++ "pub const Client = std.http.Client;\n");
    try fixture.git(&.{ "commit", "-q", "-a", "-m", "x" });
    const failing = try fixture.standIn(&.{"build"});
    try expectExit(1, failing);
    try expectHints(failing, &.{ "std.io.getStdOut() is gone", "src/main.zig:6:20: std.http.Client does not belong here" });
}

test "a config can name a contract that is kept elsewhere" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    // Otherwise the project would be the repo that holds this fixture.
    try fixture.git(&.{ "init", "-q" });
    try fixture.script(fake_error);
    try fixture.write("shared/contract.zon", @embedFile("placement_fixture"));
    try fixture.write("shared/rules.zon", ".{ .defaults = false, .placement = \"contract.zon\" }");
    try fixture.write("a.zig", "const c = @import(\"std\").http.Client;\n");
    const args = [_][]const u8{ fixture.jig, "wrap", "--config", "shared/rules.zon", "--", "build" };
    try expectHints(try fixture.run(&args), &.{"a.zig:1:11: std.http.Client does not belong here"});
}

test "a slow git does not hold up the answer" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.script(fake_error);
    try fixture.write("placement.zon", @embedFile("placement_fixture"));
    try fixture.write("a.zig", "const c = @import(\"std\").http.Client;\n");
    try fixture.tmp.dir.createDirPath(testing.io, ".git");
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "bin/git", .data = "#!/bin/sh\nexec sleep 20\n", .flags = .{ .permissions = .fromMode(0o755) } });
    const start = Io.Clock.awake.now(testing.io);
    const result = try fixture.standIn(&.{"build"});
    const elapsed_ms = start.untilNow(testing.io, .awake).toMilliseconds();
    try expectExit(1, result);
    try expectHints(result, &.{ "sleep through Io", "a.zig:1:11: std.http.Client does not belong here" });
    // The limit for hints is 500 ms. The rest is for a busy machine.
    try testing.expect(elapsed_ms < 1000);
}

test "the end of the command by a signal is passed on, and so is a signal for it" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.script("kill -TERM $$");
    for ([_][]const u8{ "build", "version" }) |command| {
        const result = try fixture.standIn(&.{command});
        try testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, result.term);
    }
    // The command ends in its own way. The wrapper must not end before it.
    try fixture.script("trap 'echo bye; exit 7' TERM; echo ready >&2; while :; do sleep 0.05; done");
    const arena = fixture.arena.allocator();
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ try arena.print("{s}/bin/zig", .{fixture.root}), "build" },
        .cwd = .{ .path = fixture.root },
        .environ_map = &fixture.environ,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(testing.io);
    var buffer: [16]u8 = undefined;
    var reader = child.stderr.?.readerStreaming(testing.io, &buffer);
    try testing.expectEqualStrings("ready\n", try reader.interface.takeDelimiterInclusive('\n'));
    try std.posix.kill(child.id.?, .TERM);
    var out_buffer: [16]u8 = undefined;
    var out = child.stdout.?.readerStreaming(testing.io, &out_buffer);
    try testing.expectEqualStrings("bye\n", try out.interface.takeDelimiterInclusive('\n'));
    try testing.expectEqual(std.process.Child.Term{ .exited = 7 }, try child.wait(testing.io));
}

test "a program left running does not hold up the command" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    // It keeps stderr of the wrapper's pipe, but not the output of this test.
    try fixture.script("sleep 20 >/dev/null & echo started >&2; exit 0");
    const start = Io.Clock.awake.now(testing.io);
    const result = try fixture.standIn(&.{"build"});
    try expectExit(0, result);
    try testing.expectEqualStrings("started\n", result.stderr);
    try testing.expect(start.untilNow(testing.io, .awake).toSeconds() < 10);
}

test "hints start on a line of their own" {
    var fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.script("printf \"a.zig:1:2: error: invalid builtin function: '@setCold'\" >&2; exit 1");
    const result = try fixture.standIn(&.{"build"});
    try expectHints(result, &.{"a.zig:1:2: `@setCold(true)` is `@branchHint(.cold)`"});
}
