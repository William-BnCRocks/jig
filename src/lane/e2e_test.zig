//! Runs the built `jig lane` in real git repositories, with a small program that
//! says what it sees. There is no shell in it, so it runs on Windows too.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;
const testing = std.testing;
const jig = @import("jig");
const paths = @import("paths");
const Receipt = jig.lane.receipt.Receipt;
const isInside = jig.lane.place.isInside;

const MAX_OUTPUT_BYTES: usize = 8 * 1024 * 1024;
const io = testing.io;

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    arena: Allocator,
    /// Everything of this test, outside of any git repository.
    root: []const u8,
    /// A git repository in it.
    app: []const u8,
    /// Where its lanes go.
    lanes: []const u8,
    jig: []const u8,
    probe: []const u8,
    environ: std.process.Environ.Map,

    fn init() !*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        self.arena = arena;
        const cwd = Io.Dir.cwd();
        self.jig = try cwd.realPathFileAlloc(io, paths.jig, arena);
        self.probe = try cwd.realPathFileAlloc(io, paths.probe, arena);

        // The cache of the build is inside of the checkout of jig itself, where
        // files cannot be staged.
        var outside: []const u8 = try cwd.realPathFileAlloc(io, ".", arena);
        while (try jig.lane.place.checkoutOf(arena, io, outside)) |top| outside = path.dirname(top) orelse return error.SkipZigTest;
        var random: [8]u8 = undefined;
        io.random(&random);
        self.root = try path.join(arena, &.{ outside, try arena.print(".jig-lane-test-{x}", .{&random}) });
        cwd.createDir(io, self.root, .default_dir) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return error.SkipZigTest,
            else => return err,
        };
        errdefer cwd.deleteTree(io, self.root) catch {};
        self.app = try path.join(arena, &.{ self.root, "app" });
        self.lanes = try path.join(arena, &.{ self.root, ".jig-lanes", "app" });

        self.environ = try testing.environ.createMap(arena);
        for ([_][]const u8{ "JIG_REAL_ZIG", "JIG_WRAP_CONFIG", "JIG_WRAP_QUIET", "JIG_WRAP_CHAIN", "ZIG_PROGRESS" }) |name| _ = self.environ.swapRemove(name);
        for (jig.lane.git.local_variables) |name| _ = self.environ.swapRemove(name);
        // The real compiler, and the program that shims and commands start.
        const rest = self.environ.get("PATH") orelse "";
        try self.environ.put("PATH", try std.mem.join(arena, &.{path.delimiter}, &.{ path.dirname(self.probe).?, path.dirname(paths.zig) orelse ".", rest }));

        try self.write("app/src/a.zig", "const a = 1;\n");
        _ = try self.git(self.app, &.{ "init", "-q", "-b", "main" });
        try self.commit(self.app, "first");
        return self;
    }

    fn deinit(self: *Fixture) void {
        Io.Dir.cwd().deleteTree(io, self.root) catch |err| std.debug.print("{s} is left behind: {t}\n", .{ self.root, err });
        self.arena_state.deinit();
        testing.allocator.destroy(self);
    }

    fn at(self: *Fixture, sub_path: []const u8) ![]const u8 {
        return path.join(self.arena, &.{ self.root, sub_path });
    }

    fn write(self: *Fixture, sub_path: []const u8, data: []const u8) !void {
        const file = try self.at(sub_path);
        try Io.Dir.cwd().createDirPath(io, path.dirname(file).?);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = data });
    }

    fn read(self: *Fixture, file: []const u8) ![]const u8 {
        return Io.Dir.cwd().readFileAlloc(io, file, self.arena, .limited(MAX_OUTPUT_BYTES));
    }

    /// Profiles go where `jig.zon` has them.
    fn profiles(self: *Fixture, text: []const u8) !void {
        try self.write("app/jig.zon", try self.arena.print(".{{ .lane = .{{ .profiles = .{{ {s} }} }} }}\n", .{text}));
    }

    fn runIn(self: *Fixture, dir: []const u8, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(self.arena, io, .{
            .argv = argv,
            .cwd = .{ .path = dir },
            .environ_map = &self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        });
    }

    fn git(self: *Fixture, dir: []const u8, args: []const []const u8) ![]const u8 {
        const identity = [_][]const u8{ "git", "-c", "user.name=t", "-c", "user.email=t@localhost", "-c", "commit.gpgsign=false", "-c", "core.autocrlf=false" };
        const result = self.runIn(dir, try std.mem.concat(self.arena, []const u8, &.{ &identity, args })) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        try expectExit(0, result);
        return std.mem.trimEnd(u8, result.stdout, "\r\n");
    }

    fn commit(self: *Fixture, dir: []const u8, message: []const u8) !void {
        _ = try self.git(dir, &.{ "add", "-A" });
        _ = try self.git(dir, &.{ "commit", "-q", "-m", message });
    }

    fn lane(self: *Fixture, args: []const []const u8) !std.process.RunResult {
        return self.runIn(self.app, try std.mem.concat(self.arena, []const u8, &.{ &.{ self.jig, "lane" }, args }));
    }

    /// `jig lane run --name <name> <options> -- <probe> <command>`.
    fn run(self: *Fixture, name: []const u8, options: []const []const u8, command: []const []const u8) !std.process.RunResult {
        return self.lane(try std.mem.concat(self.arena, []const u8, &.{ &.{ "run", "--name", name }, options, &.{ "--", self.probe }, command }));
    }

    fn receipt(self: *Fixture, name: []const u8) !Receipt {
        return Receipt.parse(self.arena, try self.read(try path.join(self.arena, &.{ self.lanes, name, "receipt.json" })));
    }

    fn exists(self: *Fixture, sub_path: []const u8) !bool {
        return jig.lane.place.exists(io, try self.at(sub_path));
    }
};

fn expectExit(code: u8, result: std.process.RunResult) !void {
    errdefer std.debug.print("{f}\nstdout:\n{s}\nstderr:\n{s}\n", .{ result.term, result.stdout, result.stderr });
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, result.term);
}

fn expectIn(text: []const u8, wanted: []const u8) !void {
    errdefer std.debug.print("wanted: {s}\nin:\n{s}\n", .{ wanted, text });
    try testing.expect(std.mem.find(u8, text, wanted) != null);
}

/// Splits `NAME=value` lines.
fn valueOf(output: []const u8, name: []const u8) ![]const u8 {
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| {
        const value = std.mem.cutPrefix(u8, line, name) orelse continue;
        if (std.mem.startsWith(u8, value, "=")) return value[1..];
    }
    return error.NoSuchValue;
}

test "a worktree lane has its own files, branch and temp directory" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const result = try fixture.run("one", &.{}, &.{ "env", "TMPDIR", "TEMP", "TMP" });
    try expectExit(0, result);
    const temp = try path.join(fixture.arena, &.{ fixture.lanes, "one", "tmp" });
    for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| try testing.expectEqualStrings(temp, try valueOf(result.stdout, name));
    const receipt = try fixture.receipt("one");
    try testing.expectEqualStrings(temp, receipt.temp);
    // Next to the worktree, and in no checkout.
    try testing.expectEqualStrings(path.dirname(receipt.workspace).?, path.dirname(temp).?);
    try testing.expect(!isInside(fixture.app, temp) and !isInside(receipt.workspace, temp));
    try testing.expectEqual(null, try jig.lane.place.checkoutOf(fixture.arena, io, temp));

    const head = try fixture.git(fixture.app, &.{ "rev-parse", "HEAD" });
    const info = receipt.git.?;
    try testing.expectEqualStrings(head, info.base_commit.?);
    try testing.expectEqualStrings(head, info.head_commit.?);
    try testing.expectEqualStrings("lane/one", info.branch.?);
    try testing.expectEqual(false, info.dirty);
    try testing.expectEqual(.finished, receipt.state);
    try testing.expectEqual(0, receipt.exit_code);

    // What the command writes stays in the lane, and so does its exit code.
    try expectExit(0, try fixture.run("two", &.{}, &.{ "write", "new.txt", "x" }));
    try testing.expectEqual(true, (try fixture.receipt("two")).git.?.dirty);
    try testing.expect(!try fixture.exists("app/new.txt"));
    try expectExit(7, try fixture.run("three", &.{}, &.{ "exit", "7" }));
    try testing.expectEqual(7, (try fixture.receipt("three")).exit_code);
    // A name is used once.
    const again = try fixture.run("three", &.{}, &.{ "exit", "0" });
    try expectExit(125, again);
    try expectIn(again.stderr, "there is a lane three already");
}

test "a worktree starts from the commit that is named" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const first = try fixture.git(fixture.app, &.{ "rev-parse", "HEAD" });
    try fixture.write("app/src/b.zig", "");
    try fixture.commit(fixture.app, "second");
    try expectExit(0, try fixture.run("old", &.{ "--base", "HEAD~1" }, &.{"cwd"}));
    try testing.expectEqualStrings(first, (try fixture.receipt("old")).git.?.base_commit.?);
    try testing.expect(!try fixture.exists(".jig-lanes/app/old/work/src/b.zig"));

    // Nothing is left of a lane that could not be made.
    for ([_][]const u8{ "nowhere", "--help" }) |base| {
        try testing.expect(!(try fixture.run("bad", &.{ "--base", base }, &.{"cwd"})).term.success());
        try testing.expect(!try fixture.exists(".jig-lanes/app/bad"));
    }
}

test "a git hook around the lane does not send it to another repository" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.environ.put("GIT_DIR", try path.join(fixture.arena, &.{ fixture.app, ".git" }));
    try fixture.environ.put("GIT_INDEX_FILE", try path.join(fixture.arena, &.{ fixture.app, ".git", "index" }));
    const result = try fixture.run("one", &.{}, &.{ "env", "GIT_DIR", "GIT_INDEX_FILE" });
    try expectExit(0, result);
    for ([_][]const u8{ "GIT_DIR", "GIT_INDEX_FILE" }) |name| try testing.expectEqualStrings("(none)", try valueOf(result.stdout, name));
    try testing.expectEqual(2, (try fixture.receipt("one")).env.unset.len);
}

test "shims stand in for programs, and are counted" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const probe = path.basename(fixture.probe);
    try fixture.profiles(try fixture.arena.print(
        \\.{{
        \\    .name = "work",
        \\    .shims = .{{
        \\        .{{ .name = "zig", .action = .wrap_zig }},
        \\        .{{ .name = "npm", .action = .{{ .deny = .{{ .message = "this repo is Zig only" }} }} }},
        \\        .{{ .name = "say", .action = .{{ .exec = .{{ .argv = .{{ "{s}", "args", "first" }} }} }} }},
        \\        .{{ .name = "unused", .action = .wrap_zig_placeholder }},
        \\    }},
        \\}}
    , .{probe}));
    const refused = try fixture.run("none", &.{ "--profile", "work" }, &.{"cwd"});
    try expectExit(125, refused);
    try expectIn(refused.stderr, "jig.zon");

    try fixture.profiles(try fixture.arena.print(
        \\.{{
        \\    .name = "work",
        \\    .shims = .{{
        \\        .{{ .name = "zig", .action = .wrap_zig }},
        \\        .{{ .name = "npm", .action = .{{ .deny = .{{ .message = "this repo is Zig only" }} }} }},
        \\        .{{ .name = "say", .action = .{{ .exec = .{{ .argv = .{{ "{s}", "args", "first" }} }} }} }},
        \\        .{{ .name = "{s}", .action = .{{ .deny = .{{ .message = "only through say" }} }} }},
        \\    }},
        \\    .before = .{{ .{{ .argv = .{{ "zig", "version" }} }}, .{{ .argv = .{{ "say", "in a hook" }} }} }},
        \\}}
    , .{ probe, path.stem(probe) }));
    const options = [_][]const u8{ "--profile", "work" };

    // Denied for a program that the command starts, and for the command itself.
    const denied = try fixture.run("deny", &options, &.{ "start", "npm", "install" });
    try expectExit(126, denied);
    try expectIn(denied.stderr, "jig lane: npm is denied here: this repo is Zig only");
    try expectHits(fixture, "deny", &.{ 1, 1, 1, 0 });
    const direct = try fixture.lane(&.{ "run", "--name", "direct", "--profile", "work", "--", "npm" });
    try expectExit(126, direct);
    try expectHits(fixture, "direct", &.{ 1, 1, 1, 0 });

    // The real compiler answers, and what it says in the hook is not mixed in.
    const plain = try fixture.runIn(fixture.app, &.{ paths.zig, "version" });
    const wrapped = try fixture.run("zig", &options, &.{ "start", "zig", "version" });
    try expectExit(0, wrapped);
    try testing.expectEqualStrings(plain.stdout, wrapped.stdout);
    try expectHits(fixture, "zig", &.{ 2, 0, 1, 0 });

    // The program behind a shim is found although its own name is one as well.
    const replaced = try fixture.lane(&.{ "run", "--name", "say", "--profile", "work", "--", "say", "a b", "$HOME" });
    try expectExit(0, replaced);
    try testing.expectEqualStrings("first|a b|$HOME|", replaced.stdout);
    try expectHits(fixture, "say", &.{ 1, 0, 2, 0 });
}

fn expectHits(fixture: *Fixture, name: []const u8, expected: []const u64) !void {
    const receipt = try fixture.receipt(name);
    try testing.expectEqual(expected.len, receipt.shims.len);
    for (expected, receipt.shims) |hits, shim| {
        errdefer std.debug.print("{s}\n", .{shim.name});
        try testing.expectEqual(hits, shim.hits);
    }
}

test "wrap_zig adds its hints in a lane" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.profiles(".{ .name = \"work\", .shims = .{.{ .name = \"zig\", .action = .wrap_zig }} }");
    try fixture.write("app/old.zig", "const std = @import(\"std\");\npub fn main() !void {\n    try std.io.getStdOut().writer().print(\"\", .{});\n}\n");
    try fixture.commit(fixture.app, "outdated");
    const result = try fixture.lane(&.{ "run", "--name", "hint", "--profile", "work", "--", "zig", "build-exe", "-fno-emit-bin", "old.zig" });
    try expectExit(1, result);
    try expectIn(result.stderr, "jig hint: old.zig:3:13: std.io.getStdOut() is gone");
    try expectHits(fixture, "hint", &.{1});
}

test "hooks run around the command, without a shell" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const probe = path.basename(fixture.probe);
    try fixture.profiles(try fixture.arena.print(
        \\.{{
        \\    .name = "good",
        \\    .before = .{{.{{ .argv = .{{ "{s}", "write", "before.txt", "$HOME && x > y" }} }}}},
        \\    .after = .{{.{{ .argv = .{{ "{s}", "write", "after.txt", "" }} }}}},
        \\}},
        \\.{{
        \\    .name = "bad-before",
        \\    .before = .{{ .{{ .argv = .{{ "{s}", "exit", "3" }} }}, .{{ .argv = .{{ "{s}", "write", "second.txt", "" }} }} }},
        \\    .after = .{{.{{ .argv = .{{ "{s}", "write", "after.txt", "" }} }}}},
        \\}},
        \\.{{ .name = "bad-after", .after = .{{.{{ .argv = .{{"no-such-program"}} }}}} }},
    , .{ probe, probe, probe, probe, probe }));

    const good = try fixture.run("good", &.{ "--profile", "good" }, &.{"files"});
    try expectExit(0, good);
    try testing.expectEqualStrings("$HOME && x > y", try valueOf(good.stdout, "before.txt"));
    try testing.expectError(error.NoSuchValue, valueOf(good.stdout, "after.txt"));
    try testing.expect(try fixture.exists(".jig-lanes/app/good/work/after.txt"));

    // The command never starts, and it still cleans up.
    try expectExit(125, try fixture.run("before", &.{ "--profile", "bad-before" }, &.{ "write", "ran.txt", "" }));
    try testing.expect(!try fixture.exists(".jig-lanes/app/before/work/ran.txt"));
    try testing.expect(!try fixture.exists(".jig-lanes/app/before/work/second.txt"));
    try testing.expect(try fixture.exists(".jig-lanes/app/before/work/after.txt"));
    const receipt = try fixture.receipt("before");
    try testing.expectEqual(null, receipt.command.exit_code);
    try testing.expectEqual(2, receipt.hooks.len);
    try testing.expectEqual(3, receipt.hooks[0].command.exit_code);
    try testing.expectEqual(.after, receipt.hooks[1].phase);

    // A hook that fails is never a pass, and never hides how the command failed.
    try expectExit(125, try fixture.run("after", &.{ "--profile", "bad-after" }, &.{ "exit", "0" }));
    try expectExit(4, try fixture.run("both", &.{ "--profile", "bad-after" }, &.{ "exit", "4" }));
}

test "a receipt has names, and no value and no argument" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const probe = path.basename(fixture.probe);
    try fixture.profiles(try fixture.arena.print(
        \\.{{
        \\    .name = "work",
        \\    .env = .{{.{{ .name = "FROM_PROFILE", .value = "planted-profile" }}}},
        \\    .unset = .{{"DROPPED"}},
        \\    .shims = .{{.{{ .name = "say", .action = .{{ .exec = .{{ .argv = .{{ "{s}", "args", "planted-shim" }} }} }} }}}},
        \\    .before = .{{.{{ .argv = .{{ "{s}", "args", "planted-hook" }} }}}},
        \\}}
    , .{ probe, probe }));
    try fixture.environ.put("INHERITED", "planted-inherited");
    try fixture.environ.put("DROPPED", "planted-dropped");
    const result = try fixture.run("one", &.{ "--profile", "work" }, &.{ "env", "FROM_PROFILE", "INHERITED", "DROPPED", "planted-argument" });
    try expectExit(0, result);
    // The command got them all.
    try testing.expectEqualStrings("planted-profile", try valueOf(result.stdout, "FROM_PROFILE"));
    try testing.expectEqualStrings("planted-inherited", try valueOf(result.stdout, "INHERITED"));
    try testing.expectEqualStrings("(none)", try valueOf(result.stdout, "DROPPED"));

    const text = try fixture.read(try path.join(fixture.arena, &.{ fixture.lanes, "one", "receipt.json" }));
    errdefer std.debug.print("{s}\n", .{text});
    try testing.expect(std.mem.find(u8, text, "planted") == null);
    try expectIn(text, "\"FROM_PROFILE\"");
    try expectIn(text, "\"DROPPED\"");
    try testing.expectEqual(5, (try fixture.receipt("one")).command.arg_count);
}

test "a lane in place adds everything but the workspace" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.write("sandbox/data.txt", "x");
    const dir = try fixture.at("sandbox");
    const result = try fixture.run("one", &.{ "--in-place", dir }, &.{ "env", "TMPDIR" });
    try expectExit(0, result);
    const receipt = try fixture.receipt("one");
    try testing.expectEqualStrings(dir, receipt.workspace);
    try testing.expectEqual(null, receipt.git);
    try testing.expect(!isInside(dir, try valueOf(result.stdout, "TMPDIR")));
    // In a repository, with changes from before.
    try fixture.write("app/new.txt", "x");
    try expectExit(0, try fixture.run("two", &.{ "--in-place", "." }, &.{"cwd"}));
    const info = (try fixture.receipt("two")).git.?;
    try testing.expectEqual(null, info.branch);
    try testing.expectEqual(true, info.dirty);
    // The temp directory never goes into the workspace.
    const inside = try fixture.run("three", &.{ "--in-place", dir, "--root", try fixture.at("sandbox/lanes") }, &.{"cwd"});
    try expectExit(125, inside);
    try testing.expect(!try fixture.exists("sandbox/lanes"));

    try expectExit(0, try fixture.lane(&.{ "remove", "one" }));
    try testing.expect(try fixture.exists("sandbox/data.txt"));
}

test "staged files are alone, and only the key says where they are from" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.profiles(".{ .name = \"blind\", .mode = .staged_files, .neutral_names = true, .shuffle_pairs = true }");
    try fixture.write("app/old/x.zig", "old");
    try fixture.write("app/new/x.zig", "new");
    try fixture.write("app/task.md", "task");
    const options = [_][]const u8{ "--profile", "blind", "--stage", "task.md", "--pair", "old/x.zig", "new/x.zig" };
    const result = try fixture.run("one", &options, &.{"files"});
    try expectExit(0, result);
    try testing.expectEqualStrings("task", try valueOf(result.stdout, "file-01.md"));
    const a = try valueOf(result.stdout, "pair-01/A.zig");
    const b = try valueOf(result.stdout, "pair-01/B.zig");
    try testing.expectEqual(3, std.mem.countScalar(u8, result.stdout, '\n'));

    const receipt = try fixture.receipt("one");
    const key = try path.join(fixture.arena, &.{ fixture.lanes, ".keys", "one.json" });
    try testing.expect(try jig.lane.place.exists(io, key));
    try testing.expect(!isInside(receipt.workspace, key) and !isInside(path.dirname(receipt.workspace).?, key));
    try testing.expectEqual(null, try jig.lane.place.checkoutOf(fixture.arena, io, receipt.workspace));
    try testing.expectEqual(null, receipt.git);
    const text = try fixture.read(try path.join(fixture.arena, &.{ fixture.lanes, "one", "receipt.json" }));
    try testing.expect(std.mem.find(u8, text, "x.zig") == null);

    // The contents of these files are the names of their directories.
    const revealed = try fixture.lane(&.{ "reveal", "--key", key });
    try expectExit(0, revealed);
    try testing.expectEqualStrings(
        try fixture.arena.print("file-01.md = task.md\npair-01: A = {s}/x.zig, B = {s}/x.zig\n", .{ a, b }),
        revealed.stdout,
    );
}

test "chance decides for each pair which file is A" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.profiles(".{ .name = \"blind\", .neutral_names = true, .shuffle_pairs = true }, .{ .name = \"plain\", .neutral_names = true }");
    try fixture.write("app/a.txt", "a");
    try fixture.write("app/b.txt", "b");
    const pairs = 64;
    var options: std.ArrayList([]const u8) = .empty;
    for (0..pairs) |_| try options.appendSlice(fixture.arena, &.{ "--pair", "a.txt", "b.txt" });
    for ([_][]const u8{ "blind", "plain" }) |profile| {
        const result = try fixture.run(profile, try std.mem.concat(fixture.arena, []const u8, &.{ &.{ "--profile", profile }, options.items }), &.{"files"});
        try expectExit(0, result);
        var swapped: usize = 0;
        for (1..pairs + 1) |number| {
            const first = try valueOf(result.stdout, try fixture.arena.print("pair-{d:0>2}/A.txt", .{number}));
            if (std.mem.eql(u8, first, "b")) swapped += 1;
        }
        // All alike is as likely as guessing 63 coins.
        const is_mixed = swapped > 0 and swapped < pairs;
        try testing.expectEqual(std.mem.eql(u8, profile, "blind"), is_mixed);
    }
}

test "files are not staged inside of a git repository" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    // In one that is not even the project.
    try fixture.write("other/.git/HEAD", "ref: refs/heads/main\n");
    const root = try fixture.at("other/lanes");
    const result = try fixture.run("one", &.{ "--root", root, "--stage", "src/a.zig" }, &.{"files"});
    try expectExit(125, result);
    try expectIn(result.stderr, "is inside of the git repository");
    try testing.expect(!try fixture.exists("other/lanes"));
    // The file that a linked worktree has counts as well.
    try fixture.write("linked/.git", "gitdir: elsewhere\n");
    try expectExit(125, try fixture.run("one", &.{ "--root", try fixture.at("linked/lanes"), "--stage", "src/a.zig" }, &.{"files"}));
}

test "no lane puts its temp directory into another git repository" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.write("other/file.txt", "");
    _ = try fixture.git(try fixture.at("other"), &.{ "init", "-q" });
    _ = try fixture.git(fixture.root, &.{ "init", "-q", "--bare", "bare" });
    try fixture.write("plain/file.txt", "");
    const modes = [_][]const []const u8{ &.{}, &.{ "--in-place", try fixture.at("plain") }, &.{ "--in-place", "." }, &.{ "--stage", "src/a.zig" } };
    for ([_][]const u8{ "other/lanes", "bare/lanes" }) |sub_path| for (modes) |mode| {
        const options = try std.mem.concat(fixture.arena, []const u8, &.{ &.{ "--root", try fixture.at(sub_path) }, mode });
        const result = try fixture.run("one", options, &.{"cwd"});
        try expectExit(125, result);
        try expectIn(result.stderr, "is inside of the git repository");
        try testing.expect(!try fixture.exists(sub_path));
    };
    try testing.expectEqualStrings("", try fixture.git(fixture.app, &.{ "branch", "--list", "lane/*" }));
}

test "links are not staged, and nothing is left of the lane" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.write("secret.txt", "x");
    Io.Dir.cwd().symLink(io, try fixture.at("secret.txt"), try fixture.at("app/link.txt"), .{}) catch return error.SkipZigTest;
    // A regular file is behind a link when any directory on the way is one.
    Io.Dir.cwd().symLink(io, try fixture.at("app/src"), try fixture.at("app/dir"), .{ .is_directory = true }) catch return error.SkipZigTest;
    for ([_][]const u8{ "link.txt", "dir/a.zig", try fixture.at("app/link.txt"), try fixture.at("app/dir/a.zig") }) |source| {
        const result = try fixture.run("one", &.{ "--stage", "src/a.zig", source }, &.{"files"});
        try expectExit(125, result);
        try expectIn(result.stderr, try fixture.arena.print("{s} is a link", .{source}));
        try testing.expect(!try fixture.exists(".jig-lanes/app/one"));
        try testing.expect(!try fixture.exists(".jig-lanes/app/.keys/one.json"));
    }
    try expectExit(0, try fixture.run("one", &.{ "--stage", try fixture.at("app/src/a.zig") }, &.{"files"}));
}

test "a lane with work in it is only removed by force" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const work = try path.join(fixture.arena, &.{ fixture.lanes, "one", "work" });
    try expectExit(0, try fixture.run("one", &.{}, &.{ "write", "new.txt", "x" }));

    const dirty = try fixture.lane(&.{ "remove", "one" });
    try expectExit(125, dirty);
    try expectIn(dirty.stderr, "changes without a commit");
    try fixture.commit(work, "work");
    const unmerged = try fixture.lane(&.{ "remove", "one" });
    try expectExit(125, unmerged);
    try expectIn(unmerged.stderr, "commits that no other branch, tag or remote has");
    try testing.expect(try fixture.exists(".jig-lanes/app/one/work/new.txt"));

    // Commits on no branch at all count too.
    _ = try fixture.git(work, &.{ "checkout", "-q", "--detach" });
    _ = try fixture.git(fixture.app, &.{ "merge", "-q", "lane/one" });
    try fixture.write(".jig-lanes/app/one/work/later.txt", "x");
    try fixture.commit(work, "later");
    try expectExit(125, try fixture.lane(&.{ "remove", "one" }));
    _ = try fixture.git(fixture.app, &.{ "tag", "kept", try fixture.git(work, &.{ "rev-parse", "HEAD" }) });
    try expectExit(0, try fixture.lane(&.{ "remove", "one" }));
    try testing.expect(!try fixture.exists(".jig-lanes/app/one"));
    try testing.expectEqualStrings("", try fixture.git(fixture.app, &.{ "branch", "--list", "lane/*" }));

    try expectExit(0, try fixture.run("two", &.{}, &.{ "write", "new2.txt", "x" }));
    try expectExit(0, try fixture.lane(&.{ "remove", "two", "--force" }));
    try testing.expect(!try fixture.exists(".jig-lanes/app/two"));
    try testing.expectEqual(1, std.mem.count(u8, try fixture.git(fixture.app, &.{ "worktree", "list", "--porcelain" }), "worktree "));

    // What a reviewer wrote next to staged files is work as well.
    try expectExit(0, try fixture.run("three", &.{ "--stage", "src/a.zig" }, &.{ "write", "verdict.md", "A" }));
    try expectExit(125, try fixture.lane(&.{ "remove", "three" }));
    try expectExit(0, try fixture.lane(&.{ "remove", "three", "--force" }));
    try testing.expect(!try fixture.exists(".jig-lanes/app/.keys/three.json"));
    try expectExit(0, try fixture.run("four", &.{ "--stage", "src/a.zig" }, &.{"files"}));
    try expectExit(0, try fixture.lane(&.{ "remove", "four" }));
}

test "a branch is kept when it is the last one with the commit that it started from" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    _ = try fixture.git(fixture.app, &.{ "checkout", "-q", "-b", "topic" });
    try fixture.write("app/src/b.zig", "");
    try fixture.commit(fixture.app, "topic");
    const base = try fixture.git(fixture.app, &.{ "rev-parse", "HEAD" });
    _ = try fixture.git(fixture.app, &.{ "checkout", "-q", "main" });
    try expectExit(0, try fixture.run("one", &.{ "--base", "topic" }, &.{"cwd"}));
    _ = try fixture.git(fixture.app, &.{ "branch", "-q", "-D", "topic" });

    const refused = try fixture.lane(&.{ "remove", "one" });
    try expectExit(125, refused);
    try expectIn(refused.stderr, "commits that no other branch, tag or remote has");
    try testing.expectEqualStrings(base, try fixture.git(fixture.app, &.{ "rev-parse", "refs/heads/lane/one" }));
    try testing.expect(try fixture.exists(".jig-lanes/app/one/work/src/b.zig"));

    _ = try fixture.git(fixture.app, &.{ "tag", "kept", base });
    try expectExit(0, try fixture.lane(&.{ "remove", "one" }));
    try testing.expectEqualStrings("", try fixture.git(fixture.app, &.{ "branch", "--list", "lane/*" }));
}

test "a commit on no branch is kept although the directory of the worktree is gone" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const work = try path.join(fixture.arena, &.{ fixture.lanes, "one", "work" });
    try expectExit(0, try fixture.run("one", &.{}, &.{"cwd"}));
    _ = try fixture.git(work, &.{ "checkout", "-q", "--detach" });
    try fixture.write(".jig-lanes/app/one/work/new.txt", "x");
    try fixture.commit(work, "detached");
    const commit = try fixture.git(work, &.{ "rev-parse", "HEAD" });
    try Io.Dir.cwd().deleteTree(io, work);

    const refused = try fixture.lane(&.{ "remove", "one" });
    try expectExit(125, refused);
    try expectIn(refused.stderr, "commits that no other branch, tag or remote has");
    // It is still on record, so nothing cleans it up.
    try expectIn(try fixture.git(fixture.app, &.{ "worktree", "list", "--porcelain" }), commit);

    _ = try fixture.git(fixture.app, &.{ "tag", "kept", commit });
    try expectExit(0, try fixture.lane(&.{ "remove", "one" }));
    try testing.expect(!try fixture.exists(".jig-lanes/app/one"));
    try testing.expectEqual(1, std.mem.count(u8, try fixture.git(fixture.app, &.{ "worktree", "list", "--porcelain" }), "worktree "));

    // Without that record, the receipt still names the commit of the end.
    try expectExit(0, try fixture.run("two", &.{}, &.{"cwd"}));
    const gone = try path.join(fixture.arena, &.{ fixture.lanes, "two", "work" });
    _ = try fixture.git(gone, &.{ "checkout", "-q", "--detach" });
    try fixture.write(".jig-lanes/app/two/work/new.txt", "y");
    try fixture.commit(gone, "in the receipt");
    const last = try fixture.git(gone, &.{ "rev-parse", "HEAD" });
    const receipt = try path.join(fixture.arena, &.{ fixture.lanes, "two", "receipt.json" });
    const old = try fixture.arena.print("\"head_commit\": \"{s}\"", .{(try fixture.receipt("two")).git.?.head_commit.?});
    const new = try fixture.arena.print("\"head_commit\": \"{s}\"", .{last});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = receipt, .data = try std.mem.replaceOwned(u8, fixture.arena, try fixture.read(receipt), old, new) });
    _ = try fixture.git(fixture.app, &.{ "worktree", "remove", gone });
    try expectExit(125, try fixture.lane(&.{ "remove", "two" }));
    try expectExit(0, try fixture.lane(&.{ "remove", "two", "--force" }));
}

test "a lane that could not be made only takes its own branch with it" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    // The first look at the branch does not see this one, as if it was made right
    // after it: there is no such commit.
    const other = "1111111111111111111111111111111111111111\n";
    try fixture.write("app/.git/refs/heads/lane/one", other);
    const refused = try fixture.run("one", &.{}, &.{"cwd"});
    try expectExit(125, refused);
    try expectIn(refused.stderr, "could not make the branch lane/one");
    try testing.expectEqualStrings(other, try fixture.read(try fixture.at("app/.git/refs/heads/lane/one")));
    try testing.expect(!try fixture.exists(".jig-lanes/app/one"));

    // The branch is made here, and then `git` finds that it has a worktree at the
    // path of the lane on record, which is not touched.
    const work = try path.join(fixture.arena, &.{ fixture.lanes, "two", "work" });
    _ = try fixture.git(fixture.app, &.{ "worktree", "add", "-q", "--detach", work });
    try Io.Dir.cwd().deleteTree(io, path.dirname(work).?);
    const failed = try fixture.run("two", &.{}, &.{"cwd"});
    try expectExit(125, failed);
    try expectIn(failed.stderr, "could not add the worktree");
    try testing.expect(!try fixture.exists("app/.git/refs/heads/lane/two"));
    try testing.expect(!try fixture.exists(".jig-lanes/app/two"));
    try expectIn(try fixture.git(fixture.app, &.{ "worktree", "list", "--porcelain" }), "/two/work");
}

test "a branch is made and deleted only as the caller knows it" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const vcs: jig.lane.git.Git = .{ .gpa = testing.allocator, .arena = fixture.arena, .io = io, .environ = &fixture.environ };
    const common_dir = try path.join(fixture.arena, &.{ fixture.app, ".git" });
    const first = try fixture.git(fixture.app, &.{ "rev-parse", "HEAD" });
    try testing.expect((try vcs.createBranch(common_dir, "lane/one", first)).passed);
    try fixture.write("app/src/b.zig", "");
    try fixture.commit(fixture.app, "second");
    const second = try fixture.git(fixture.app, &.{ "rev-parse", "HEAD" });
    try testing.expect(!(try vcs.createBranch(common_dir, "lane/one", second)).passed);
    try testing.expectEqualStrings(first, try fixture.git(fixture.app, &.{ "rev-parse", "refs/heads/lane/one" }));

    // Somebody commits after the check.
    _ = try fixture.git(fixture.app, &.{ "branch", "-q", "-f", "lane/one", second });
    try testing.expect(!(try vcs.deleteBranch(common_dir, "lane/one", first)).passed);
    try testing.expectEqualStrings(second, try fixture.git(fixture.app, &.{ "rev-parse", "refs/heads/lane/one" }));
    _ = try fixture.git(fixture.app, &.{ "config", "branch.lane/one.remote", "origin" });
    try testing.expect((try vcs.deleteBranch(common_dir, "lane/one", second)).passed);
    try testing.expectEqualStrings("", try fixture.git(fixture.app, &.{ "branch", "--list", "lane/*" }));
    try testing.expect(std.mem.find(u8, try fixture.git(fixture.app, &.{ "config", "--local", "--list" }), "branch.lane/one") == null);
}

test "a branch that is checked out somewhere else is not deleted" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try expectExit(0, try fixture.run("one", &.{}, &.{"cwd"}));
    _ = try fixture.git(try path.join(fixture.arena, &.{ fixture.lanes, "one", "work" }), &.{ "checkout", "-q", "--detach" });
    _ = try fixture.git(fixture.app, &.{ "checkout", "-q", "lane/one" });
    const refused = try fixture.lane(&.{ "remove", "one", "--force" });
    try expectExit(125, refused);
    try expectIn(refused.stderr, "lane/one is checked out in");
    try testing.expect(try fixture.exists(".jig-lanes/app/one/work/src/a.zig"));
}

test "a staged file that was changed is only removed by force, whatever its time" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const Change = enum { edit, rename, copy, none };
    for (std.enums.values(Change)) |change| {
        const name = @tagName(change);
        try expectExit(0, try fixture.run(name, &.{ "--stage", "src/a.zig" }, &.{"files"}));
        const dir = try path.join(fixture.arena, &.{ fixture.lanes, name, "work", "src" });
        var src = try Io.Dir.cwd().openDir(io, dir, .{});
        var is_open = true;
        defer if (is_open) src.close(io);
        const before = (try src.statFile(io, "a.zig", .{})).mtime;
        const changed = switch (change) {
            .edit, .none => "a.zig",
            .rename, .copy => "b.zig",
        };
        switch (change) {
            // Of the same length.
            .edit => try src.writeFile(io, .{ .sub_path = changed, .data = "const a = 2;\n" }),
            .rename => try src.rename("a.zig", src, changed, io),
            .copy => try src.writeFile(io, .{ .sub_path = changed, .data = "const a = 1;\n" }),
            .none => {},
        }
        {
            // Through the file, because std cannot do it by a path on Windows.
            const file = try src.openFile(io, changed, .{ .mode = .read_write });
            defer file.close(io);
            try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = before } });
        }
        // Windows removes no directory that is open.
        src.close(io);
        is_open = false;
        const removed = try fixture.lane(&.{ "remove", name });
        if (change == .none) {
            try expectExit(0, removed);
            continue;
        }
        try expectExit(125, removed);
        try expectIn(removed.stderr, "files that were not staged, or were changed since");
        try testing.expect(try jig.lane.place.exists(io, try path.join(fixture.arena, &.{ dir, changed })));
    }

    // Without the key, nothing says that they are copies.
    try expectExit(0, try fixture.run("keyless", &.{ "--stage", "src/a.zig" }, &.{"files"}));
    try Io.Dir.cwd().deleteFile(io, try path.join(fixture.arena, &.{ fixture.lanes, ".keys", "keyless.json" }));
    try expectExit(125, try fixture.lane(&.{ "remove", "keyless" }));
    try expectExit(0, try fixture.lane(&.{ "remove", "keyless", "--force" }));
}

test "a lane can be called help" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try expectExit(0, try fixture.run("help", &.{}, &.{"cwd"}));
    const removed = try fixture.lane(&.{ "remove", "help" });
    try expectExit(0, removed);
    try testing.expectEqualStrings("removed help\n", removed.stdout);
    try testing.expect(!try fixture.exists(".jig-lanes/app/help"));
    try testing.expectEqualStrings("", try fixture.git(fixture.app, &.{ "branch", "--list", "lane/*" }));
}

test "shims of a lane in a lane hand on to the real program" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    const probe = path.stem(fixture.probe);
    try fixture.profiles(try fixture.arena.print(
        \\.{{ .name = "work", .shims = .{{.{{ .name = "{s}", .action = .{{ .exec = .{{ .argv = .{{ "{s}", "args" }} }} }} }}}} }}
    , .{ probe, probe }));
    // The inner lane is started from the worktree of the outer one.
    try fixture.commit(fixture.app, "profiles");
    const result = try fixture.lane(&.{
        "run",       "--name", "outer", "--profile", "work",  "--",
        fixture.jig, "lane",   "run",   "--name",    "inner", "--profile",
        "work",      "--",     probe,   "x",
    });
    try expectExit(0, result);
    try testing.expectEqualStrings("args|x|", result.stdout);
    for ([_][]const u8{ "outer", "inner" }) |name| try expectHits(fixture, name, &.{1});
}

test "only a lane is removed" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try fixture.write(".jig-lanes/app/other/file.txt", "x");
    for ([_][]const u8{ "other", "none", "../app", ".", ".keys" }) |name| try expectExit(125, try fixture.lane(&.{ "remove", name, "--force" }));
    try testing.expect(try fixture.exists(".jig-lanes/app/other/file.txt"));
    try testing.expect(try fixture.exists("app/src/a.zig"));
}

test "lanes are listed, and a running one is not removed" {
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    try testing.expectEqualStrings("", (try fixture.lane(&.{"list"})).stdout);
    try expectExit(3, try fixture.run("b", &.{}, &.{ "exit", "3" }));
    try expectExit(0, try fixture.run("a", &.{ "--stage", "src/a.zig" }, &.{"files"}));
    var child = try std.process.spawn(io, .{
        .argv = &.{ fixture.jig, "lane", "run", "--name", "c", "--", fixture.probe, "wait" },
        .cwd = .{ .path = fixture.app },
        .environ_map = &fixture.environ,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var buffer: [16]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    try testing.expectEqualStrings("ready", std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n"));

    const listed = try fixture.lane(&.{"list"});
    try expectExit(0, listed);
    try testing.expectEqual(3, std.mem.countScalar(u8, listed.stdout, '\n'));
    try testing.expectStringStartsWith(listed.stdout, "a\texit 0\tstaged_files\tdefault\t");
    try expectIn(listed.stdout, "\nb\texit 3\tgit_worktree\tdefault\t");
    try expectIn(listed.stdout, "\nc\trunning\tgit_worktree\tdefault\t");
    const busy = try fixture.lane(&.{ "remove", "c", "--force" });
    try expectExit(125, busy);
    try expectIn(busy.stderr, "still running");

    child.stdin.?.close(io);
    child.stdin = null;
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    // From inside of a lane, the same ones are found.
    const inside = try fixture.runIn(try path.join(fixture.arena, &.{ fixture.lanes, "b", "work" }), &.{ fixture.jig, "lane", "remove", "c" });
    try expectExit(0, inside);
}

test "the end of the command by a signal is passed on and written down" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fixture: *Fixture = try .init();
    defer fixture.deinit();
    var child = try std.process.spawn(io, .{
        .argv = &.{ fixture.jig, "lane", "run", "--name", "a", "--", fixture.probe, "wait" },
        .cwd = .{ .path = fixture.app },
        .environ_map = &fixture.environ,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var buffer: [16]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    try testing.expectEqualStrings("ready\n", try reader.interface.takeDelimiterInclusive('\n'));
    try std.posix.kill(child.id.?, .TERM);
    try testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, try child.wait(io));
    const receipt = try fixture.receipt("a");
    try testing.expectEqual(.finished, receipt.state);
    try testing.expectEqual(null, receipt.exit_code);
    try testing.expectEqualStrings("TERM", receipt.command.signal.?);
}
