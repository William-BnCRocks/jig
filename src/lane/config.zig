//! What `jig.zon` says about lanes, and the rules for it.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const file_name = "jig.zon";

/// Most profiles, and most shims, variables and hooks in one profile.
pub const MAX_ITEMS: usize = 256;
/// Longest name of a lane, a profile or a shim.
pub const MAX_NAME_BYTES: usize = 64;

/// The contents of `jig.zon`.
pub const File = struct { lane: Lanes = .{} };

pub const Lanes = struct {
    /// Directory for the lanes, relative to this file. By default they go to
    /// `.jig-lanes/<name of the repo>` next to the main checkout.
    root: ?[]const u8 = null,
    /// The profile that counts without `--profile`.
    default: ?[]const u8 = null,
    profiles: []const Profile = &.{},

    /// The profile called `name`, or the default one. Without any profile, that
    /// is one with nothing in it.
    pub fn select(self: *const Lanes, name: ?[]const u8) error{UnknownProfile}!Profile {
        const wanted = name orelse self.default orelse return .{ .name = "default" };
        for (self.profiles) |profile| if (std.mem.eql(u8, profile.name, wanted)) return profile;
        return error.UnknownProfile;
    }
};

pub const Mode = enum {
    /// A new branch in a worktree of its own.
    git_worktree,
    /// A directory that exists already.
    in_place,
    /// Copies of the named files, in a directory that no git repository holds.
    staged_files,
};

pub const Profile = struct {
    name: []const u8,
    /// Null takes the mode from the options on the command line, and is
    /// `git_worktree` without any.
    mode: ?Mode = null,
    /// The commit that a worktree starts from, unless `--base` names one.
    base: []const u8 = "HEAD",
    /// Files that are always staged, relative to `jig.zon`.
    files: []const []const u8 = &.{},
    /// Staged files are called `file-01.zig` or `pair-01/A.zig`.
    neutral_names: bool = false,
    /// Chance decides which file of a pair is A.
    shuffle_pairs: bool = false,
    /// Set for everything in the lane. Not a place for secrets, which the
    /// environment of the caller passes on anyway.
    env: []const Variable = &.{},
    /// Names of variables that nothing in the lane gets.
    unset: []const []const u8 = &.{},
    shims: []const Shim = &.{},
    /// Run in the workspace before the command, which only starts when all pass.
    before: []const Hook = &.{},
    /// Run in the workspace at the end, whatever happened before.
    after: []const Hook = &.{},
};

pub const Variable = struct { name: []const u8, value: []const u8 };

/// A program and its arguments. There is no shell in between. A path that is not
/// absolute is relative to `jig.zon`, and a bare name is looked up in `PATH`.
pub const Hook = struct { argv: []const []const u8 };

/// A name that comes first in `PATH`.
pub const Shim = struct {
    /// Without `.exe`, which Windows adds.
    name: []const u8,
    action: Action,

    pub const Action = union(enum) {
        /// Same as `jig wrap`. Only for the name `zig`.
        wrap_zig,
        /// Fails, and says why.
        deny: struct { message: []const u8 },
        /// Runs this, followed by the arguments given. A bare name is looked up
        /// in `PATH` without the shims.
        exec: Hook,
    };
};

/// What a lane sets by itself.
pub const temp_variables = [_][]const u8{ "TMPDIR", "TEMP", "TMP" };

/// Says what is wrong with the lanes, or null.
pub fn validate(arena: Allocator, lanes: *const Lanes) Allocator.Error!?[]const u8 {
    if (lanes.profiles.len > MAX_ITEMS) return "too many profiles";
    for (lanes.profiles, 0..) |*profile, index| {
        if (!isName(profile.name)) return try arena.print("'{s}' cannot be the name of a profile", .{profile.name});
        for (lanes.profiles[0..index]) |*other| if (std.mem.eql(u8, other.name, profile.name)) {
            return try arena.print("two profiles are called {s}", .{profile.name});
        };
        if (try validateProfile(arena, profile)) |problem| return try arena.print("profile {s}: {s}", .{ profile.name, problem });
    }
    if (lanes.default) |name| _ = lanes.select(name) catch return try arena.print("there is no profile {s} for .default", .{name});
    return null;
}

fn validateProfile(arena: Allocator, profile: *const Profile) Allocator.Error!?[]const u8 {
    for ([_]usize{ profile.files.len, profile.env.len, profile.unset.len, profile.shims.len, profile.before.len, profile.after.len }) |len| {
        if (len > MAX_ITEMS) return "a list is too long";
    }
    for (profile.env) |variable| if (try variableProblem(arena, variable.name)) |problem| return problem;
    for (profile.unset) |name| if (try variableProblem(arena, name)) |problem| return problem;
    for (profile.env) |variable| if (std.mem.findScalar(u8, variable.value, 0) != null) {
        return try arena.print("the value of {s} has a zero byte", .{variable.name});
    };
    for (profile.shims, 0..) |*shim, index| {
        if (!isName(shim.name) or std.ascii.endsWithIgnoreCase(shim.name, ".exe")) {
            return try arena.print("'{s}' cannot be the name of a shim", .{shim.name});
        }
        // Some file systems do not tell upper and lower case apart.
        for (profile.shims[0..index]) |*other| if (std.ascii.eqlIgnoreCase(other.name, shim.name)) {
            return try arena.print("two shims are called {s}", .{shim.name});
        };
        switch (shim.action) {
            .wrap_zig => if (!std.mem.eql(u8, shim.name, "zig")) return try arena.print("shim {s}: .wrap_zig is only for zig", .{shim.name}),
            .deny => |deny| if (std.mem.trim(u8, deny.message, " \t\r\n").len == 0) {
                return try arena.print("shim {s}: say in .message what to do instead", .{shim.name});
            },
            .exec => |hook| if (!isArgv(hook.argv)) return try arena.print("shim {s}: .argv names no program", .{shim.name}),
        }
    }
    for ([_][]const Hook{ profile.before, profile.after }) |hooks| {
        for (hooks) |hook| if (!isArgv(hook.argv)) return "a hook names no program";
    }
    return null;
}

fn variableProblem(arena: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
    if (name.len == 0 or std.mem.findAny(u8, name, "=\x00") != null) return try arena.print("'{s}' cannot be the name of a variable", .{name});
    for (temp_variables ++ .{"PATH"}) |own| if (std.ascii.eqlIgnoreCase(own, name)) {
        return try arena.print("{s} is set by the lane", .{name});
    };
    return null;
}

fn isArgv(argv: []const []const u8) bool {
    if (argv.len == 0 or argv[0].len == 0) return false;
    return for (argv) |arg| {
        if (std.mem.findScalar(u8, arg, 0) != null) break false;
    } else true;
}

/// Whether `name` is a safe file name everywhere, and part of a branch name.
pub fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_NAME_BYTES) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '+' => {},
        else => return false,
    };
    if (name[0] == '.' or name[0] == '-' or name[name.len - 1] == '.') return false;
    if (std.mem.find(u8, name, "..") != null or std.ascii.endsWithIgnoreCase(name, ".lock")) return false;
    // Windows takes these for devices, whatever follows the dot.
    const stem = name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len];
    for ([_][]const u8{ "con", "prn", "aux", "nul" }) |device| if (std.ascii.eqlIgnoreCase(stem, device)) return false;
    if (stem.len == 4 and std.ascii.isDigit(stem[3])) {
        for ([_][]const u8{ "com", "lpt" }) |device| if (std.ascii.eqlIgnoreCase(stem[0..3], device)) return false;
    }
    return true;
}

const testing = std.testing;

fn problemOf(arena: Allocator, profile: Profile) !?[]const u8 {
    return validate(arena, &.{ .profiles = &.{profile} });
}

test "a profile is found by name, and there is one without a config" {
    const lanes: Lanes = .{ .default = "b", .profiles = &.{ .{ .name = "a" }, .{ .name = "b", .mode = .in_place } } };
    try testing.expectEqualStrings("a", (try lanes.select("a")).name);
    try testing.expectEqual(.in_place, (try lanes.select(null)).mode);
    try testing.expectError(error.UnknownProfile, lanes.select("c"));
    try testing.expectEqualStrings("default", (try (Lanes{}).select(null)).name);
    try testing.expectError(error.UnknownProfile, (Lanes{}).select("default"));
}

test "a config with everything in it is accepted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source =
        \\.{
        \\    .lane = .{
        \\        .default = "work",
        \\        .profiles = .{
        \\            .{
        \\                .name = "work",
        \\                .mode = .git_worktree,
        \\                .base = "origin/main",
        \\                .env = .{.{ .name = "CI", .value = "1" }},
        \\                .unset = .{"DISPLAY"},
        \\                .shims = .{
        \\                    .{ .name = "zig", .action = .wrap_zig },
        \\                    .{ .name = "npm", .action = .{ .deny = .{ .message = "this repo is Zig only" } } },
        \\                    .{ .name = "cc", .action = .{ .exec = .{ .argv = .{ "zig", "cc" } } } },
        \\                },
        \\                .before = .{.{ .argv = .{ "zig", "build", "--fetch" } }},
        \\                .after = .{.{ .argv = .{ "git", "status" } }},
        \\            },
        \\            .{ .name = "blind", .mode = .staged_files, .neutral_names = true, .shuffle_pairs = true },
        \\        },
        \\    },
        \\}
    ;
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const file = try std.zon.parse.fromSlice(File, .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .source = source, .diagnostics = &diagnostics });
    try testing.expectEqual(null, try validate(arena_state.allocator(), &file.lane));
    try testing.expectEqualStrings("cc", file.lane.profiles[0].shims[2].action.exec.argv[1]);
}

test "a hook cannot be a line for a shell" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][:0]const u8{
        ".{ .lane = .{ .profiles = .{.{ .name = \"a\", .before = .{\"make x && y\"} }} } }",
        ".{ .lane = .{ .profiles = .{.{ .name = \"a\", .after = .{.{ .argv = \"make x\" }} }} } }",
    }) |source| {
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        try testing.expectError(error.ParseZon, std.zon.parse.fromSlice(File, .{
            .gpa = testing.allocator,
            .arena = arena_state.allocator(),
            .source = source,
            .diagnostics = &diagnostics,
        }));
    }
}

test "what cannot work is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]Profile{
        .{ .name = "../a" },
        .{ .name = "a", .env = &.{.{ .name = "A=B", .value = "" }} },
        .{ .name = "a", .env = &.{.{ .name = "", .value = "" }} },
        .{ .name = "a", .env = &.{.{ .name = "TMPDIR", .value = "/x" }} },
        .{ .name = "a", .env = &.{.{ .name = "Path", .value = "/x" }} },
        .{ .name = "a", .unset = &.{"TEMP"} },
        .{ .name = "a", .shims = &.{.{ .name = "a/b", .action = .wrap_zig }} },
        .{ .name = "a", .shims = &.{.{ .name = "zig.exe", .action = .wrap_zig }} },
        .{ .name = "a", .shims = &.{.{ .name = "npm", .action = .wrap_zig }} },
        .{ .name = "a", .shims = &.{.{ .name = "npm", .action = .{ .deny = .{ .message = " " } } }} },
        .{ .name = "a", .shims = &.{.{ .name = "npm", .action = .{ .exec = .{ .argv = &.{} } } }} },
        .{ .name = "a", .shims = &.{ .{ .name = "zig", .action = .wrap_zig }, .{ .name = "ZIG", .action = .{ .deny = .{ .message = "x" } } } } },
        .{ .name = "a", .before = &.{.{ .argv = &.{} }} },
        .{ .name = "a", .after = &.{.{ .argv = &.{""} }} },
    }) |profile| try testing.expect(try problemOf(arena, profile) != null);
    try testing.expect(try validate(arena, &.{ .profiles = &.{ .{ .name = "a" }, .{ .name = "a" } } }) != null);
    try testing.expect(try validate(arena, &.{ .default = "b", .profiles = &.{.{ .name = "a" }} }) != null);
}

test "a name stays one component of a path everywhere" {
    for ([_][]const u8{ "a", "fix-1.2", "A_b", "clang++", "console", "com" }) |name| try testing.expect(isName(name));
    for ([_][]const u8{ "", ".", "..", ".keys", "-f", "a/b", "a\\b", "a:b", "a b", "a..b", "a.", "nul", "CON.txt", "com1", "x.lock", &@as([MAX_NAME_BYTES + 1]u8, @splat('a')) }) |name| {
        try testing.expect(!isName(name));
    }
}
