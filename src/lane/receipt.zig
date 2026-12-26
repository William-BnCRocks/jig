//! What a lane leaves behind for others to read.
//!
//! A receipt names programs, variables and results. It never holds the value of
//! a variable or an argument of a command, because either can be a secret or a
//! long prompt. Only how many arguments there were is written down.

const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");

pub const file_name = "receipt.json";
/// Changes when a field gets another meaning or goes away.
pub const current_version: u32 = 1;
/// Largest receipt read.
pub const MAX_BYTES: usize = 4 * 1024 * 1024;

pub const Receipt = struct {
    version: u32 = current_version,
    lane: Lane,
    profile: []const u8,
    mode: config.Mode,
    /// Stays `running` when `jig` itself was killed.
    state: State = .running,
    workspace: []const u8,
    temp: []const u8,
    /// Null outside of a git repository, and for staged files.
    git: ?Git = null,
    /// How many files were staged. Which ones is in the key alone.
    staged_files: ?usize = null,
    command: Command,
    hooks: []const Hook = &.{},
    shims: []const Shim = &.{},
    env: Env = .{},
    /// Exit code of `jig lane run`. Null while it runs, or when a signal ended it.
    exit_code: ?u8 = null,
    duration_ms: ?u64 = null,

    pub fn write(self: *const Receipt, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.json.Stringify.value(self, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    }

    /// Accepts fields that a later version adds.
    pub fn parse(arena: Allocator, source: []const u8) !Receipt {
        const receipt = try std.json.parseFromSliceLeaky(Receipt, arena, source, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        return if (receipt.version == current_version) receipt else error.UnknownVersion;
    }
};

pub const State = enum { running, finished };

pub const Lane = struct {
    /// Random, so that two lanes of the same name can be told apart.
    id: []const u8,
    name: []const u8,
};

pub const Git = struct {
    /// Shared by all worktrees of the repo.
    common_dir: []const u8,
    /// The branch made for the lane.
    branch: ?[]const u8 = null,
    /// `HEAD` when the lane started.
    base_commit: ?[]const u8 = null,
    /// `HEAD` when it ended.
    head_commit: ?[]const u8 = null,
    /// Whether there were changes without a commit at the end.
    dirty: ?bool = null,
};

/// How a program ended. At most one of `exit_code` and `signal` is set, and none
/// when it was not started.
pub const Command = struct {
    /// Without its directory.
    program: []const u8,
    arg_count: usize,
    exit_code: ?u8 = null,
    signal: ?[]const u8 = null,
    duration_ms: ?u64 = null,

    pub fn of(argv: []const []const u8) Command {
        return .{ .program = std.fs.path.basename(argv[0]), .arg_count = argv.len - 1 };
    }

    pub fn passed(self: *const Command) bool {
        return self.exit_code == 0;
    }
};

pub const Hook = struct {
    phase: enum { before, after },
    command: Command,
};

pub const Shim = struct {
    name: []const u8,
    action: std.meta.Tag(config.Shim.Action),
    hits: u64 = 0,
};

/// Names only.
pub const Env = struct {
    set: []const []const u8 = &.{},
    unset: []const []const u8 = &.{},
};

const testing = std.testing;

test "a receipt is read back, and one of another version is not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const receipt: Receipt = .{
        .lane = .{ .id = "0011", .name = "a" },
        .profile = "work",
        .mode = .git_worktree,
        .workspace = "/w",
        .temp = "/t",
        .git = .{ .common_dir = "/r/.git", .dirty = true },
        .command = .of(&.{ "/usr/bin/zig", "build", "secret prompt" }),
        .hooks = &.{.{ .phase = .before, .command = .{ .program = "x", .arg_count = 0, .exit_code = 3 } }},
        .shims = &.{.{ .name = "npm", .action = .deny, .hits = 2 }},
        .env = .{ .set = &.{"TMPDIR"} },
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    try receipt.write(&out.writer);
    try testing.expectEqualDeep(receipt, try Receipt.parse(arena, out.written()));
    try testing.expect(std.mem.find(u8, out.written(), "secret") == null);
    try testing.expect(std.mem.find(u8, out.written(), "\"program\": \"zig\"") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\"arg_count\": 2") != null);

    const newer = try std.mem.replaceOwned(u8, arena, out.written(), "\"version\": 1", "\"later\": [], \"version\": 2");
    try testing.expectError(error.UnknownVersion, Receipt.parse(arena, newer));
    const extended = try std.mem.replaceOwned(u8, arena, out.written(), "\"version\": 1", "\"later\": [], \"version\": 1");
    try testing.expectEqualStrings("a", (try Receipt.parse(arena, extended)).lane.name);
}
