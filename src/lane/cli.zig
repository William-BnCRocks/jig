//! The command line of `jig lane`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const manage = @import("manage.zig");
const place = @import("place.zig");
const run_ns = @import("run.zig");

const EXIT_USAGE: u8 = 2;

pub const usage =
    \\usage: jig lane run [options] [workspace] -- <command...>
    \\       jig lane list [--config <file>] [--root <dir>]
    \\       jig lane remove <name> [--force] [--config <file>] [--root <dir>]
    \\       jig lane reveal --key <file>
    \\
    \\Runs a command in a workspace of its own, with a temp directory next to it, and
    \\leaves a receipt. Exits like the command, or with 125 when the lane could not be
    \\made or a hook failed.
    \\
    \\  --profile <name>  a profile of jig.zon (default: the one it names)
    \\  --config <file>   instead of the jig.zon in or above the working directory
    \\  --root <dir>      where lanes are kept (default: .jig-lanes/<repo>, next to
    \\                    the main checkout)
    \\  --name <name>     name of the lane (default: the profile and a random number)
    \\
    \\Workspace, unless the profile says it all:
    \\
    \\  --base <ref>          a new worktree and branch from this commit (default: HEAD)
    \\  --in-place <dir>      a directory that exists
    \\  --stage <file>...     copies of these files, outside of any git repository
    \\  --pair <a> <b>...     copies of two files as A and B, or of more such pairs
    \\
    \\  --force           remove a lane although its changes or commits are lost
    \\  --key <file>      the file that `jig lane run` named, which says what A and B are
    \\
;

const Command = union(enum) {
    help,
    run: Run,
    list: place.Place.Options,
    remove: Remove,
    reveal: []const u8,

    const Run = struct { place: place.Place.Options, request: run_ns.Request };
    const Remove = struct { place: place.Place.Options, name: []const u8, force: bool };
};

const Options = struct {
    place: place.Place.Options = .{},
    profile: ?[]const u8 = null,
    name: ?[]const u8 = null,
    base: ?[]const u8 = null,
    in_place: ?[]const u8 = null,
    key: ?[]const u8 = null,
    force: bool = false,
    files: std.ArrayList([]const u8) = .empty,
    pairs: std.ArrayList([2][]const u8) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    command: ?[]const []const u8 = null,

    fn parse(arena: Allocator, args: []const []const u8) (Allocator.Error || error{Usage})!Options {
        var self: Options = .{};
        var rest = args;
        while (rest.len > 0) {
            const arg = rest[0];
            rest = rest[1..];
            if (std.mem.eql(u8, arg, "--")) {
                self.command = rest;
                break;
            } else if (std.mem.eql(u8, arg, "--force")) {
                self.force = true;
            } else if (std.mem.eql(u8, arg, "--stage")) {
                const start = self.files.items.len;
                while (rest.len > 0 and !std.mem.startsWith(u8, rest[0], "--")) try self.files.append(arena, try take(&rest));
                if (self.files.items.len == start) return error.Usage;
            } else if (std.mem.eql(u8, arg, "--pair")) {
                // One option can have more than one pair.
                while (true) {
                    const first = try take(&rest);
                    const second = try take(&rest);
                    try self.pairs.append(arena, .{ first, second });
                    if (rest.len == 0 or std.mem.startsWith(u8, rest[0], "--")) break;
                }
            } else if (self.single(arg)) |to| {
                if (to.* != null) return error.Usage;
                to.* = try take(&rest);
            } else {
                if (std.mem.startsWith(u8, arg, "-")) return error.Usage;
                try self.names.append(arena, arg);
            }
        }
        return self;
    }

    fn single(self: *Options, arg: []const u8) ?*?[]const u8 {
        if (std.mem.eql(u8, arg, "--profile")) return &self.profile;
        if (std.mem.eql(u8, arg, "--config")) return &self.place.config;
        if (std.mem.eql(u8, arg, "--root")) return &self.place.root;
        if (std.mem.eql(u8, arg, "--name")) return &self.name;
        if (std.mem.eql(u8, arg, "--base")) return &self.base;
        if (std.mem.eql(u8, arg, "--in-place")) return &self.in_place;
        if (std.mem.eql(u8, arg, "--key")) return &self.key;
        return null;
    }

    fn take(rest: *[]const []const u8) error{Usage}![]const u8 {
        if (rest.len == 0 or rest.*[0].len == 0 or std.mem.startsWith(u8, rest.*[0], "--")) return error.Usage;
        defer rest.* = rest.*[1..];
        return rest.*[0];
    }

    /// Whether an option was given that only `run` knows.
    fn isForRun(self: *const Options) bool {
        return self.profile != null or self.name != null or self.base != null or self.in_place != null or
            self.files.items.len + self.pairs.items.len > 0 or self.command != null;
    }

    fn isForPlace(self: *const Options) bool {
        return self.place.config != null or self.place.root != null;
    }
};

/// `args` start after `jig lane`.
fn parse(arena: Allocator, args: []const []const u8) (Allocator.Error || error{Usage})!Command {
    if (args.len == 0) return error.Usage;
    if (args.len <= 2) for ([_][]const u8{ "--help", "-h" }) |name| {
        if (std.mem.eql(u8, args[args.len - 1], name)) return .help;
    };
    // A lane can have this name, so it is no option of a command.
    if (args.len == 1 and std.mem.eql(u8, args[0], "help")) return .help;
    const options: Options = try .parse(arena, args[1..]);
    const names = options.names.items;
    if (std.mem.eql(u8, args[0], "run")) {
        const command = options.command orelse return error.Usage;
        if (command.len == 0 or command[0].len == 0 or names.len > 0 or options.key != null or options.force) return error.Usage;
        const has_files = options.files.items.len + options.pairs.items.len > 0;
        const kinds = @as(u8, @intFromBool(options.base != null)) + @intFromBool(options.in_place != null) + @intFromBool(has_files);
        if (kinds > 1) return error.Usage;
        return .{ .run = .{ .place = options.place, .request = .{
            .profile = options.profile,
            .name = options.name,
            .mode = if (options.base != null) .git_worktree else if (options.in_place != null) .in_place else if (has_files) .staged_files else null,
            .base = options.base,
            .in_place = options.in_place,
            .files = options.files.items,
            .pairs = options.pairs.items,
            .command = command,
        } } };
    }
    if (options.isForRun()) return error.Usage;
    if (std.mem.eql(u8, args[0], "list")) {
        if (names.len > 0 or options.key != null or options.force) return error.Usage;
        return .{ .list = options.place };
    }
    if (std.mem.eql(u8, args[0], "remove")) {
        if (names.len != 1 or options.key != null) return error.Usage;
        return .{ .remove = .{ .place = options.place, .name = names[0], .force = options.force } };
    }
    if (std.mem.eql(u8, args[0], "reveal")) {
        if (names.len > 0 or options.force or options.isForPlace()) return error.Usage;
        return .{ .reveal = options.key orelse return error.Usage };
    }
    return error.Usage;
}

/// Runs `jig lane` and returns its exit code. `args` start after `lane`.
pub fn main(gpa: Allocator, arena: Allocator, io: Io, environ: *Environ.Map, args: []const []const u8) !u8 {
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const log = &stderr.interface;
    var command = parse(arena, args) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Usage => {
            try log.writeAll(usage);
            return EXIT_USAGE;
        },
    };
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    const code = perform(gpa, arena, io, environ, &command, out, log) catch |err| code: {
        if (err != error.Reported) try log.print("jig lane: {t}\n", .{err});
        break :code run_ns.EXIT_LANE;
    };
    try out.flush();
    return code;
}

fn perform(gpa: Allocator, arena: Allocator, io: Io, environ: *Environ.Map, command: *const Command, out: *Io.Writer, log: *Io.Writer) !u8 {
    switch (command.*) {
        .help => try out.writeAll(usage),
        .run => |*request| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, request.place);
            return run_ns.run(&owner, &request.request);
        },
        .list => |options| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, options);
            try manage.list(&owner, out);
        },
        .remove => |request| {
            const owner: place.Place = try .open(gpa, arena, io, environ, log, request.place);
            try manage.remove(&owner, request.name, request.force, out);
        },
        .reveal => |file| try manage.reveal(arena, io, file, out, log),
    }
    return 0;
}

const testing = std.testing;

test "commands are parsed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = (try parse(arena, &.{ "run", "--", "zig", "build", "--base", "--" })).run.request;
    try testing.expectEqual(null, plain.mode);
    try testing.expectEqual(4, plain.command.len);
    const worktree = (try parse(arena, &.{ "run", "--profile", "p", "--config", "c", "--root", "r", "--name", "n", "--base", "main", "--", "x" })).run;
    try testing.expectEqual(.git_worktree, worktree.request.mode);
    try testing.expectEqualStrings("main", worktree.request.base.?);
    try testing.expectEqualStrings("r", worktree.place.root.?);
    try testing.expectEqual(.in_place, (try parse(arena, &.{ "run", "--in-place", ".", "--", "x" })).run.request.mode);
    const staged = (try parse(arena, &.{ "run", "--stage", "a", "b", "--pair", "c", "d", "e", "f", "--stage", "g", "--", "x" })).run.request;
    try testing.expectEqual(.staged_files, staged.mode);
    try testing.expectEqual(3, staged.files.len);
    try testing.expectEqualStrings("f", staged.pairs[1][1]);
    try testing.expectEqual(.list, std.meta.activeTag(try parse(arena, &.{"list"})));
    try testing.expect((try parse(arena, &.{ "remove", "n", "--force" })).remove.force);
    try testing.expect(!(try parse(arena, &.{ "remove", "n" })).remove.force);
    try testing.expectEqualStrings("k", (try parse(arena, &.{ "reveal", "--key", "k" })).reveal);
    try testing.expectEqualStrings("help", (try parse(arena, &.{ "remove", "help" })).remove.name);
    try testing.expect((try parse(arena, &.{ "remove", "help", "--force" })).remove.force);
    for ([_][]const []const u8{ &.{"help"}, &.{"--help"}, &.{ "run", "--help" }, &.{ "remove", "-h" } }) |args| try testing.expectEqual(.help, std.meta.activeTag(try parse(arena, args)));
}

test "anything else is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const []const u8{
        &.{},                                                     &.{"other"},                                           &.{"run"},
        &.{ "run", "zig" },                                       &.{ "run", "--" },                                     &.{ "run", "x", "--", "y" },
        &.{ "run", "--stage", "--", "x" },                        &.{ "run", "--pair", "a", "b", "c", "--", "x" },       &.{ "run", "--name", "--", "x" },
        &.{ "run", "--name", "a", "--name", "b", "--" },          &.{ "run", "--force", "--", "x" },                     &.{ "run", "--shell", "x", "--", "y" },
        &.{ "run", "--base", "a", "--in-place", "b", "--", "x" }, &.{ "run", "--base", "a", "--stage", "b", "--", "x" }, &.{ "list", "a" },
        &.{ "list", "--force" },                                  &.{"remove"},                                          &.{ "remove", "a", "b" },
        &.{ "remove", "a", "--profile", "b" },                    &.{"reveal"},                                          &.{ "reveal", "k" },
        &.{ "reveal", "--key", "k", "--root", "r" },
    }) |args| try testing.expectError(error.Usage, parse(arena_state.allocator(), args));
}
