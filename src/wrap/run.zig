//! Runs the real `zig` and adds the hints.
//!
//! A command that is not watched replaces this process where the system can do
//! that, so nothing of the wrapper is left. A watched one keeps stdin and stdout
//! and gets a pipe for stderr. What comes out of it is passed on at once.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const hints = @import("hints.zig");
const locate = @import("locate.zig");
const placement_check = @import("placement_check.zig");
const placement_repo = @import("../placement/repo.zig");
const plan_ns = @import("plan.zig");
const signals = @import("signals.zig");

/// Most output that is searched for errors. The rest is only passed on.
pub const MAX_CAPTURE_BYTES: usize = 4 * 1024 * 1024;
/// Longest time spent on hints, after `zig` is done.
pub const BUDGET_MS: i64 = 500;
/// How long the pipe may stay silent once `zig` is gone. A program that it left
/// running can hold the pipe open forever.
const QUIET_MS: i64 = 200;

/// What a shell reports for a command it cannot find, or not start.
pub const EXIT_NOT_FOUND: u8 = 127;
pub const EXIT_NOT_STARTED: u8 = 126;

/// The environment, because a program that stands in for another one has no
/// options of its own.
pub const variables = struct {
    /// Path of the compiler to run.
    pub const real_zig = "JIG_REAL_ZIG";
    /// Path of a config file, see `hints.Config`.
    pub const config = "JIG_WRAP_CONFIG";
    /// Anything but an empty value or `0` turns the hints off.
    pub const quiet = "JIG_WRAP_QUIET";
    /// Set by the wrapper for the commands it starts, see `locate`.
    pub const chain = "JIG_WRAP_CHAIN";
};

pub const Request = struct {
    /// Arguments for `zig`, without its name.
    args: []const []const u8,
    config: ?[]const u8 = null,
    /// Whether the caller believes to run `zig` itself.
    is_stand_in: bool = false,
    /// Changed for the command that is started.
    environ: *Environ.Map,
};

/// Returns the exit code of `zig`. Ends the process itself when the command
/// replaces it, or was ended by a signal.
pub fn run(gpa: Allocator, arena: Allocator, io: Io, request: Request) !u8 {
    const environ = request.environ;
    const search: locate.Search = .{
        .self = try selfPath(arena, io),
        .explicit = setting(environ, variables.real_zig),
        .path = environ.get("PATH") orelse "",
        .chain = environ.get(variables.chain) orelse "",
    };
    const zig = locate.find(arena, io, search) catch |err| {
        try complain(io, switch (err) {
            error.OutOfMemory => |e| return e,
            error.ZigNotFound => "there is no other zig on PATH; set " ++ variables.real_zig ++ " to the real one",
            error.ExplicitNotFound => variables.real_zig ++ " does not name an executable file",
            error.ExplicitIsWrapper => variables.real_zig ++ " names this wrapper; set it to the real zig",
        });
        return EXIT_NOT_FOUND;
    };
    try environ.put(variables.chain, locate.extendChain(arena, search) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.WrapperLoop => {
            try complain(io, "wrappers around zig start each other; set " ++ variables.real_zig ++ " to the real one");
            return EXIT_NOT_FOUND;
        },
    });
    const argv = try std.mem.concat(arena, []const u8, &.{ &.{zig}, request.args });

    const plan = plan_ns.of(request.args);
    const stderr: Io.File = .stderr();
    const on_terminal = try stderr.isTty(io);
    // On a terminal, a stand-in must leave the progress display to `zig`. Inside
    // another wrapper, the outer one adds the hints.
    if (plan == .forward or search.chain.len > 0 or isQuiet(environ) or (on_terminal and request.is_stand_in)) {
        return forward(io, argv, environ);
    }
    if (on_terminal) try keepColor(environ, request.args);

    signals.catchAll();
    var child = std.process.spawn(io, .{ .argv = argv, .environ_map = environ, .stderr = .pipe }) catch |err| {
        try complain(io, try arena.print("cannot start {s}: {t}", .{ zig, err }));
        return EXIT_NOT_STARTED;
    };
    signals.follow(&child);
    // Otherwise `wait` closes the pipe before it is empty.
    var relay: Relay = .{ .from = child.stderr.?, .to = stderr, .gpa = gpa };
    child.stderr = null;
    defer relay.deinit(io);
    const term = try relay.wait(io, &child);

    const code = switch (term) {
        .exited => |code| code,
        .signal => |signal| return signals.endBy(signal),
        .stopped, .unknown => return EXIT_NOT_STARTED,
    };
    if (code == 0 and plan != .always) return code;
    // Hints are extra. Whatever goes wrong with them, the answer of `zig` stands.
    const added = teach(gpa, arena, io, request, relay.captured.items, code != 0) catch return code;
    if (added.len == 0) return code;
    var text: Io.Writer.Allocating = .init(arena);
    if (!relay.ends_line) try text.writer.writeByte('\n');
    for (added) |line| try hints.writeLine(&text.writer, line);
    stderr.writeStreamingAll(io, text.written()) catch return code;
    return code;
}

/// The lines to add, at most `hints.MAX_HINTS`.
fn teach(gpa: Allocator, arena: Allocator, io: Io, request: Request, output: []const u8, failed: bool) ![]const []const u8 {
    const deadline: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromMilliseconds(BUDGET_MS), .clock = .awake });
    var lines: std.ArrayList([]const u8) = .empty;
    var config: hints.Config = .{};
    var placement_config: ?[]const u8 = null;
    if (request.config orelse setting(request.environ, variables.config)) |path| {
        var log: Io.Writer.Allocating = .init(arena);
        if (loadConfig(gpa, arena, io, path, &log.writer)) |loaded| {
            config = loaded;
            if (config.placement.len > 0) {
                placement_config = try std.fs.path.join(arena, &.{ std.fs.path.dirname(path) orelse ".", config.placement });
                if (std.fs.path.isAbsolute(config.placement)) placement_config = config.placement;
            }
        } else |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => try lines.append(arena, try arena.print("{s} is not used: {s}", .{ path, firstLine(log.written(), @errorName(err)) })),
        }
    }

    var mentioned: std.ArrayList([]const u8) = .empty;
    if (failed) {
        const diagnostics = try hints.diagnose(arena, try hints.stripEscapes(arena, output));
        try lines.appendSlice(arena, try hints.collect(arena, try hints.effective(arena, &config), diagnostics));
        for (diagnostics) |*diagnostic| {
            var it: hints.Locations = .init(diagnostic.text);
            while (it.next()) |location| try mentioned.append(arena, location.path);
        }
    }
    const misplaced = try placement_check.run(gpa, arena, io, .{
        .cwd = try std.process.currentPathAlloc(io, arena),
        .config = placement_config,
        .mentioned = mentioned.items,
        .deadline = deadline,
    });
    // One line is always left for the rules of the project.
    lines.shrinkRetainingCapacity(@min(lines.items.len, hints.MAX_HINTS - @min(misplaced.len, 1)));
    try lines.appendSlice(arena, misplaced[0..@min(misplaced.len, hints.MAX_HINTS - lines.items.len)]);
    return lines.items;
}

/// Reads and checks a config file. Writes to `log` why it cannot be used.
pub fn loadConfig(gpa: Allocator, arena: Allocator, io: Io, path: []const u8, log: *Io.Writer) !hints.Config {
    const source = try Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(placement_repo.MAX_TEXT_BYTES), .of(u8), 0);
    const config = try placement_repo.parseZon(hints.Config, gpa, arena, source, path, log);
    if (try hints.validate(arena, &config)) |problem| {
        try log.writeAll(problem);
        return error.InvalidConfig;
    }
    return config;
}

/// Passes on the output of a command while it runs, and keeps a copy.
pub const Relay = struct {
    gpa: Allocator,
    from: Io.File,
    to: Io.File,
    captured: std.ArrayList(u8) = .empty,
    /// Counts reads, to see whether the pipe is still in use.
    reads: std.atomic.Value(u32) = .init(0),
    ended: Io.Event = .unset,
    ends_line: bool = true,
    can_write: bool = true,

    fn assertInvariants(self: *const Relay) void {
        std.debug.assert(self.captured.items.len <= MAX_CAPTURE_BYTES);
    }

    pub fn deinit(self: *Relay, io: Io) void {
        self.from.close(io);
        self.captured.deinit(self.gpa);
    }

    pub fn wait(self: *Relay, io: Io, child: *std.process.Child) !std.process.Child.Term {
        var copying = io.concurrent(copy, .{ self, io }) catch {
            // Without a second thread, a program left running holds this up too.
            self.copy(io);
            defer signals.unfollow();
            return child.wait(io);
        };
        defer copying.cancel(io);
        const term = term: {
            defer signals.unfollow();
            break :term try child.wait(io);
        };
        var seen = self.reads.load(.acquire);
        while (true) {
            self.ended.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(QUIET_MS), .clock = .awake } }) catch |err| switch (err) {
                error.Canceled => |e| return e,
                error.Timeout => {
                    const now = self.reads.load(.acquire);
                    if (now == seen) break;
                    seen = now;
                    continue;
                },
            };
            break;
        }
        return term;
    }

    fn copy(self: *Relay, io: Io) void {
        defer self.ended.set(io);
        var buffer: [64 * 1024]u8 = undefined;
        while (true) {
            const len = self.from.readStreaming(io, &.{&buffer}) catch return;
            if (len == 0) continue;
            self.pass(io, buffer[0..len]);
            _ = self.reads.fetchAdd(1, .release);
        }
    }

    fn pass(self: *Relay, io: Io, bytes: []const u8) void {
        defer self.assertInvariants();
        self.ends_line = bytes[bytes.len - 1] == '\n';
        const room = MAX_CAPTURE_BYTES - self.captured.items.len;
        self.captured.appendSlice(self.gpa, bytes[0..@min(room, bytes.len)]) catch {};
        // The reader can be gone. `zig` still has to be able to finish.
        var rest = bytes;
        while (self.can_write and rest.len > 0) {
            const len = self.to.writeStreaming(io, "", &.{rest}, 1) catch |err| switch (err) {
                // Someone else made the shared file nonblocking.
                error.WouldBlock => {
                    io.sleep(.fromMilliseconds(1), .awake) catch return;
                    continue;
                },
                else => {
                    self.can_write = false;
                    return;
                },
            };
            rest = rest[len..];
        }
    }
};

/// Becomes `zig`, or does the closest thing to it.
fn forward(io: Io, argv: []const []const u8, environ: *const Environ.Map) !u8 {
    if (std.process.can_replace) {
        const err = std.process.replace(io, .{ .argv = argv, .environ_map = environ });
        try complainStart(io, argv[0], err);
        return EXIT_NOT_STARTED;
    }
    var child = std.process.spawn(io, .{ .argv = argv, .environ_map = environ }) catch |err| {
        try complainStart(io, argv[0], err);
        return EXIT_NOT_STARTED;
    };
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => EXIT_NOT_STARTED,
    };
}

/// `zig` sees a pipe and would drop its colors.
fn keepColor(environ: *Environ.Map, args: []const []const u8) !void {
    if (environ.contains("NO_COLOR") or environ.contains("CLICOLOR_FORCE")) return;
    for (args) |arg| if (std.mem.startsWith(u8, arg, "--color")) return;
    try environ.put("CLICOLOR_FORCE", "1");
}

fn isQuiet(environ: *const Environ.Map) bool {
    const value = setting(environ, variables.quiet) orelse return false;
    return !std.mem.eql(u8, value, "0");
}

/// An empty value is the same as none.
fn setting(environ: *const Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ.get(name) orelse return null;
    return if (value.len == 0) null else value;
}

fn selfPath(arena: Allocator, io: Io) ![]const u8 {
    const path = try std.process.executablePathAlloc(io, arena);
    return Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch path;
}

fn complainStart(io: Io, zig: []const u8, err: anyerror) !void {
    var buffer: [Io.Dir.max_path_bytes + 128]u8 = undefined;
    try complain(io, std.mem.print(&buffer, "cannot start {s}: {t}", .{ zig, err }) catch "cannot start zig");
}

fn complain(io: Io, message: []const u8) !void {
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    try stderr.interface.print("jig wrap: {s}\n", .{message});
}

fn firstLine(text: []const u8, otherwise: []const u8) []const u8 {
    const end = std.mem.findScalar(u8, text, '\n') orelse text.len;
    return if (end == 0) otherwise else text[0..end];
}

const testing = std.testing;

test "quiet is off when unset, empty or 0" {
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try testing.expect(!isQuiet(&environ));
    for ([_][]const u8{ "", "0", "1", "yes" }, [_]bool{ false, false, true, true }) |value, expected| {
        try environ.put(variables.quiet, value);
        try testing.expectEqual(expected, isQuiet(&environ));
    }
}

test "colors are kept unless the caller has a say in it" {
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try keepColor(&environ, &.{ "build", "--color", "off" });
    try testing.expect(!environ.contains("CLICOLOR_FORCE"));
    try environ.put("NO_COLOR", "1");
    try keepColor(&environ, &.{"build"});
    try testing.expect(!environ.contains("CLICOLOR_FORCE"));
    _ = environ.swapRemove("NO_COLOR");
    try keepColor(&environ, &.{"build"});
    try testing.expectEqualStrings("1", environ.get("CLICOLOR_FORCE").?);
}
