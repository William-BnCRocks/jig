//! Command line entry point of `jig`. Started under the name `zig`, for example
//! through a link, it stands in for the compiler. As a copy in a lane, it stands
//! in for whatever the table of the lane says.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const jig = @import("jig");
const wrap = jig.wrap;

const EXIT_USAGE: u8 = 2;
/// Largest compiler output read while proving hints.
const MAX_OUTPUT_BYTES: usize = 4 * 1024 * 1024;

const usage =
    \\usage: jig wrap [--config <file>] -- <zig args...>
    \\       jig wrap [--config <file>] --prove
    \\       jig lane <run|list|remove|reveal> ..., see jig lane --help
    \\       jig version
    \\
    \\jig wrap runs the real zig with its exit code, stdout and stderr, and adds at
    \\most five lines that start with "jig hint: " to stderr when it fails. jig lane
    \\runs a command in a workspace of its own, and leaves a receipt.
    \\
    \\  --config <file>  hints of your own, and where the placement contract is
    \\  --prove          compile the examples of every hint with the real zig
    \\
    \\Under the name `zig`, for example through a link early in PATH, it takes the
    \\arguments of zig itself. These environment variables count for both:
    \\
    \\  JIG_REAL_ZIG     the zig to run (default: the next one in PATH)
    \\  JIG_WRAP_CONFIG  same as --config
    \\  JIG_WRAP_QUIET   set to 1 for no hints
    \\
;

const Command = union(enum) {
    help,
    version,
    wrap: Wrap,

    const Wrap = struct {
        config: ?[]const u8 = null,
        action: union(enum) { prove, run: []const []const u8 },
    };
};

/// `args` excludes the program name.
fn parse(args: []const []const u8) error{Usage}!Command {
    if (args.len == 0) return error.Usage;
    if (args.len == 1) {
        for ([_][]const u8{ "help", "--help", "-h" }) |name| if (std.mem.eql(u8, args[0], name)) return .help;
        for ([_][]const u8{ "version", "--version" }) |name| if (std.mem.eql(u8, args[0], name)) return .version;
    }
    if (!std.mem.eql(u8, args[0], "wrap")) return error.Usage;
    var config: ?[]const u8 = null;
    var rest = args[1..];
    while (rest.len > 0) {
        if (std.mem.eql(u8, rest[0], "--")) {
            var zig_args = rest[1..];
            // `zig` is no command of zig, so this can only be its name.
            if (zig_args.len > 0 and std.mem.eql(u8, zig_args[0], "zig")) zig_args = zig_args[1..];
            return .{ .wrap = .{ .config = config, .action = .{ .run = zig_args } } };
        } else if (std.mem.eql(u8, rest[0], "--config")) {
            if (rest.len < 2) return error.Usage;
            config = rest[1];
            rest = rest[2..];
        } else if (std.mem.eql(u8, rest[0], "--prove") and rest.len == 1) {
            return .{ .wrap = .{ .config = config, .action = .prove } };
        } else if (rest.len == 1 and std.mem.eql(u8, rest[0], "--help")) {
            return .help;
        } else return error.Usage;
    }
    return error.Usage;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.debug.print("jig: {t}\n", .{err});
        return wrap.run.EXIT_NOT_STARTED;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const given = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, given.len -| 1);
    for (args, given[given.len - args.len ..]) |*to, from| to.* = from;
    const name: []const []const u8 = if (given.len > 0) &.{given[0]} else &.{};
    if (try jig.lane.shim.dispatch(init.gpa, arena, init.io, init.environ_map, try std.mem.concat(arena, []const u8, &.{ name, args }))) |code| return code;
    if (given.len > 0 and wrap.locate.isZigName(given[0])) return wrap.run.run(init.gpa, arena, init.io, .{
        .args = args,
        .is_stand_in = true,
        .environ = init.environ_map,
    });
    if (args.len > 0 and std.mem.eql(u8, args[0], "lane")) return jig.lane.cli.main(init.gpa, arena, init.io, init.environ_map, args[1..]);
    const command = parse(args) catch {
        std.debug.print("{s}", .{usage});
        return EXIT_USAGE;
    };
    switch (command) {
        .help => try Io.File.stdout().writeStreamingAll(init.io, usage),
        .version => try Io.File.stdout().writeStreamingAll(init.io, jig.version ++ "\n"),
        .wrap => |request| switch (request.action) {
            .run => |zig_args| return wrap.run.run(init.gpa, arena, init.io, .{
                .args = zig_args,
                .config = request.config,
                .environ = init.environ_map,
            }),
            .prove => return prove(init, request.config),
        },
    }
    return 0;
}

/// Compiles the examples of all hints that count. Exits 1 unless every one of
/// them is proved.
fn prove(init: std.process.Init, config_path: ?[]const u8) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const log = &stderr.interface;
    const config: wrap.hints.Config = if (config_path) |path| wrap.run.loadConfig(init.gpa, arena, io, path, log) catch |err| {
        try log.print("\njig wrap: cannot use {s}: {t}\n", .{ path, err });
        return EXIT_USAGE;
    } else .{};
    const rules = try wrap.hints.effective(arena, &config);
    const zig = try wrap.locate.find(arena, io, .{
        .self = try std.process.executablePathAlloc(io, arena),
        .explicit = init.environ_map.get(wrap.run.variables.real_zig),
        .path = init.environ_map.get("PATH") orelse "",
    });

    var random: [8]u8 = undefined;
    io.random(&random);
    const cwd = Io.Dir.cwd();
    const dir_path = try arena.print(".zig-cache/jig-hints-{x}", .{&random});
    var dir = try cwd.createDirPathOpen(io, dir_path, .{});
    defer {
        dir.close(io);
        cwd.deleteTree(io, dir_path) catch {};
    }

    const outputs = try arena.alloc([]const u8, rules.len + 1);
    @memset(outputs, "");
    var next: std.atomic.Value(usize) = .init(0);
    var job: Job = .{ .gpa = init.gpa, .arena = arena, .io = io, .zig = zig, .dir = dir, .rules = rules, .outputs = outputs, .next = &next };
    var group: Io.Group = .init;
    defer group.cancel(io);
    // Half of the machine, since compilers use more than one thread.
    const workers = @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    for (0..@min(workers, outputs.len)) |_| group.async(io, Job.work, .{&job});
    try group.await(io);
    if (job.failed.load(.acquire)) return error.CompilerNotStarted;

    var proved: usize = 0;
    for (rules, outputs[0..rules.len], 0..) |_, output, index| {
        if (try wrap.prove.judge(arena, rules, index, output, log)) proved += 1;
    }
    const fixed_output = outputs[rules.len];
    if (fixed_output.len > 0) try log.print("the recommended code does not compile:\n{s}\n", .{fixed_output});
    var stdout = Io.File.stdout().writerStreaming(io, &.{});
    try stdout.interface.print("jig wrap: {d} of {d} hints proved, recommended code {s}\n", .{
        proved, rules.len, if (fixed_output.len == 0) "compiles" else "does not compile",
    });
    return if (proved == rules.len and fixed_output.len == 0) 0 else 1;
}

/// Compiles one program for the broken code of each hint, and one for all code
/// that must compile.
const Job = struct {
    gpa: Allocator,
    /// Thread safe.
    arena: Allocator,
    io: Io,
    zig: []const u8,
    dir: Io.Dir,
    rules: []const wrap.hints.Hint,
    /// One for each rule, and the last for the fixed code. Empty when it compiles.
    outputs: [][]const u8,
    next: *std.atomic.Value(usize),
    failed: std.atomic.Value(bool) = .init(false),

    fn assertInvariants(self: *const Job) void {
        std.debug.assert(self.outputs.len == self.rules.len + 1);
    }

    fn work(self: *Job) void {
        defer self.assertInvariants();
        while (true) {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.outputs.len) return;
            self.outputs[index] = self.compile(index) catch {
                self.failed.store(true, .release);
                return;
            };
        }
    }

    fn compile(self: *Job, index: usize) ![]const u8 {
        const bodies = if (index < self.rules.len) self.rules[index].broken else try wrap.prove.fixedBodies(self.arena, self.rules);
        var source: Io.Writer.Allocating = .init(self.arena);
        try wrap.prove.writeSource(&source.writer, bodies);
        const name = try self.arena.print("hint{d}.zig", .{index});
        try self.dir.writeFile(self.io, .{ .sub_path = name, .data = source.written() });
        const result = try std.process.run(self.gpa, self.io, .{
            .argv = &.{ self.zig, "build-exe", "-fno-emit-bin", "--color", "off", name },
            .cwd = .{ .dir = self.dir },
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        });
        defer self.gpa.free(result.stdout);
        defer self.gpa.free(result.stderr);
        if (result.term.success()) return "";
        return if (result.stderr.len == 0) "zig failed without a word" else self.arena.dupe(u8, result.stderr);
    }
};

const testing = std.testing;

test "commands are parsed, and anything else is an error" {
    const plain = (try parse(&.{ "wrap", "--", "build", "--config", "x" })).wrap;
    try testing.expectEqual(null, plain.config);
    try testing.expectEqual(3, plain.action.run.len);
    const named = (try parse(&.{ "wrap", "--config", "a.zon", "--", "zig", "test", "--" })).wrap;
    try testing.expectEqualStrings("a.zon", named.config.?);
    try testing.expectEqualStrings("test", named.action.run[0]);
    try testing.expectEqual(2, named.action.run.len);
    try testing.expectEqual(0, (try parse(&.{ "wrap", "--" })).wrap.action.run.len);
    try testing.expectEqual(.prove, std.meta.activeTag((try parse(&.{ "wrap", "--config", "a", "--prove" })).wrap.action));
    try testing.expectEqual(.help, std.meta.activeTag(try parse(&.{"--help"})));
    try testing.expectEqual(.version, std.meta.activeTag(try parse(&.{"version"})));
    for ([_][]const []const u8{
        &.{},                          &.{"wrap"},                        &.{"build"},       &.{ "wrap", "build" },
        &.{ "wrap", "--config" },      &.{ "wrap", "--config", "a.zon" }, &.{ "help", "x" }, &.{ "wrap", "--prove", "x" },
        &.{ "wrap", "--prove", "--" },
    }) |args| try testing.expectError(error.Usage, parse(args));
}
