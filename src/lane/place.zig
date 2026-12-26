//! Finds the project, its `jig.zon`, and the directory for its lanes.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const path = std.fs.path;
const config = @import("config.zig");
const git = @import("git.zig");
const placement_repo = @import("../placement/repo.zig");

/// Most directories between a path and the root of the file system.
pub const MAX_PARENTS: usize = 1024;

/// The caller has been told what is wrong.
pub const Reported = error{Reported};

/// Where the parts of one lane are.
pub const Layout = struct {
    name: []const u8,
    dir: []const u8,
    work: []const u8,
    temp: []const u8,
    bin: []const u8,
    hits: []const u8,
    receipt: []const u8,
    /// Held while the lane runs.
    lock: []const u8,
    /// Not below `dir`, so that nothing in the lane has a path that leads there.
    key: []const u8,

    pub fn of(arena: Allocator, root: []const u8, name: []const u8) Allocator.Error!Layout {
        const dir = try path.join(arena, &.{ root, name });
        return .{
            .name = name,
            .dir = dir,
            .work = try path.join(arena, &.{ dir, "work" }),
            .temp = try path.join(arena, &.{ dir, "tmp" }),
            .bin = try path.join(arena, &.{ dir, "bin" }),
            .hits = try path.join(arena, &.{ dir, "hits" }),
            .receipt = try path.join(arena, &.{ dir, "receipt.json" }),
            .lock = try path.join(arena, &.{ dir, "lock" }),
            .key = try path.join(arena, &.{ root, ".keys", try arena.print("{s}.json", .{name}) }),
        };
    }
};

pub const Place = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    /// Of the caller, without what points `git` somewhere else.
    environ: *Environ.Map,
    /// Which of `git.local_variables` the caller had.
    dropped: []const []const u8,
    log: *Io.Writer,
    cwd: []const u8,
    repo: ?git.Repo,
    lanes: config.Lanes,
    /// Where `jig.zon` is.
    config_dir: []const u8,
    /// The directory for all lanes. It may not exist yet.
    root: []const u8,

    pub const Options = struct {
        config: ?[]const u8 = null,
        root: ?[]const u8 = null,
    };

    pub fn open(gpa: Allocator, arena: Allocator, io: Io, environ: *Environ.Map, log: *Io.Writer, options: Options) !Place {
        var dropped: std.ArrayList([]const u8) = .empty;
        for (git.local_variables) |name| if (environ.swapRemove(name)) try dropped.append(arena, name);
        const cwd = try Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
        var self: Place = .{
            .gpa = gpa,
            .arena = arena,
            .io = io,
            .environ = environ,
            .dropped = dropped.items,
            .log = log,
            .cwd = cwd,
            .repo = null,
            .lanes = .{},
            .config_dir = cwd,
            .root = undefined,
        };
        self.repo = try self.vcs().find(cwd);
        if (try self.findConfig(options.config)) |file| try self.load(file);
        self.root = try self.chooseRoot(options.root);
        return self;
    }

    pub fn vcs(self: *const Place) git.Git {
        return .{ .gpa = self.gpa, .arena = self.arena, .io = self.io, .environ = self.environ };
    }

    pub fn fail(self: *const Place, comptime format: []const u8, args: anytype) Reported {
        self.log.print("jig lane: " ++ format ++ "\n", args) catch {};
        return error.Reported;
    }

    /// The closest `jig.zon` in or above the working directory, up to the top of
    /// the repo.
    fn findConfig(self: *const Place, given: ?[]const u8) !?[]const u8 {
        if (given) |file| return Io.Dir.cwd().realPathFileAlloc(self.io, file, self.arena) catch |err| {
            return self.fail("cannot read {s}: {t}", .{ file, err });
        };
        var dir = self.cwd;
        for (0..MAX_PARENTS) |_| {
            const file = try path.join(self.arena, &.{ dir, config.file_name });
            if (try exists(self.io, file)) return file;
            const top = (self.repo orelse return null).top;
            if (std.mem.eql(u8, dir, top)) return null;
            dir = path.dirname(dir) orelse return null;
        }
        return null;
    }

    fn load(self: *Place, file: []const u8) !void {
        const source = Io.Dir.cwd().readFileAllocOptions(self.io, file, self.arena, .limited(placement_repo.MAX_TEXT_BYTES), .of(u8), 0) catch |err| {
            return self.fail("cannot read {s}: {t}", .{ file, err });
        };
        const parsed = placement_repo.parseZon(config.File, self.gpa, self.arena, source, file, self.log) catch |err| switch (err) {
            error.InvalidZon => return error.Reported,
            else => return err,
        };
        if (try config.validate(self.arena, &parsed.lane)) |problem| return self.fail("{s}: {s}", .{ file, problem });
        self.lanes = parsed.lane;
        self.config_dir = path.dirname(file) orelse self.cwd;
    }

    fn chooseRoot(self: *const Place, given: ?[]const u8) ![]const u8 {
        if (given) |dir| return resolve(self.arena, self.io, try path.resolve(self.arena, &.{ self.cwd, dir }));
        if (self.lanes.root) |dir| return resolve(self.arena, self.io, try path.resolve(self.arena, &.{ self.config_dir, dir }));
        const project = if (self.repo) |*repo| repo.main() else self.config_dir;
        const parent = path.dirname(project) orelse return self.fail("there is nothing next to {s}; name a directory for lanes with --root", .{project});
        return resolve(self.arena, self.io, try path.join(self.arena, &.{ parent, ".jig-lanes", path.basename(project) }));
    }

    /// A program from the config. Its path is relative to the config.
    pub fn anchor(self: *const Place, argv: []const []const u8) Allocator.Error![]const []const u8 {
        if (path.isAbsolute(argv[0]) or isBare(argv[0])) return argv;
        const own = try self.arena.dupe([]const u8, argv);
        own[0] = try path.resolve(self.arena, &.{ self.config_dir, argv[0] });
        return own;
    }
};

/// Whether a program is looked up in `PATH`.
pub fn isBare(program: []const u8) bool {
    return for (program) |c| {
        if (path.isSep(c)) break false;
    } else true;
}

pub fn exists(io: Io, file: []const u8) !bool {
    _ = Io.Dir.cwd().statFile(io, file, .{ .follow_symlinks = false }) catch |err| switch (err) {
        // What cannot be reached is not there for `git` either.
        error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied => return false,
        else => return err,
    };
    return true;
}

/// `absolute` without links in the part of it that exists.
pub fn resolve(arena: Allocator, io: Io, absolute: []const u8) ![]const u8 {
    var existing = absolute;
    for (0..MAX_PARENTS) |_| {
        const real = Io.Dir.cwd().realPathFileAlloc(io, existing, arena) catch |err| switch (err) {
            error.FileNotFound => {
                existing = path.dirname(existing) orelse return err;
                continue;
            },
            else => return err,
        };
        const rest = std.mem.trimStart(u8, absolute[existing.len..], path.sep_str);
        return if (rest.len == 0) real else path.join(arena, &.{ real, rest });
    }
    return error.NameTooLong;
}

/// The closest of `dir` and its parents that has a `.git`, which in a linked
/// worktree or a submodule is a file, or that is a bare repository.
pub fn checkoutOf(arena: Allocator, io: Io, dir: []const u8) !?[]const u8 {
    var parent = dir;
    for (0..MAX_PARENTS) |_| {
        if (try exists(io, try path.join(arena, &.{ parent, ".git" })) or try isBareRepo(arena, io, parent)) return parent;
        parent = path.dirname(parent) orelse return null;
    }
    return error.NameTooLong;
}

/// By what `git` itself looks for.
fn isBareRepo(arena: Allocator, io: Io, dir: []const u8) !bool {
    return for ([_][]const u8{ "HEAD", "objects", "refs" }) |name| {
        if (!try exists(io, try path.join(arena, &.{ dir, name }))) break false;
    } else true;
}

/// Whether `inner` is `outer` or below it. Both are absolute.
pub fn isInside(outer: []const u8, inner: []const u8) bool {
    const own = std.mem.trimEnd(u8, outer, path.sep_str);
    if (inner.len < own.len) return false;
    const same = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(own, inner[0..own.len]) else std.mem.eql(u8, own, inner[0..own.len]);
    return same and (inner.len == own.len or path.isSep(inner[own.len]));
}

const testing = std.testing;

test "a directory is inside itself and its parents, not its neighbors" {
    const s = path.sep_str;
    const outer = "a" ++ s ++ "b";
    for ([_][]const u8{ outer, outer ++ s, outer ++ s ++ "c" }) |inner| try testing.expect(isInside(outer, inner));
    for ([_][]const u8{ "a", outer ++ "c", "a" ++ s ++ "c" }) |inner| try testing.expect(!isInside(outer, inner));
    try testing.expect(isInside(outer ++ s, outer));
}

test "a path is resolved as far as it exists" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const absent = try path.join(arena, &.{ root, "x", "y" });
    try testing.expectEqualStrings(absent, try resolve(arena, testing.io, absent));
    try tmp.dir.createDirPath(testing.io, "real");
    tmp.dir.symLink(testing.io, "real", "link", .{ .is_directory = true }) catch return error.SkipZigTest;
    const linked = try resolve(arena, testing.io, try path.join(arena, &.{ root, "link", "x" }));
    try testing.expectEqualStrings(try path.join(arena, &.{ root, "real", "x" }), linked);
}

test "a checkout is found by its .git, also when that is a file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "a/b");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/.git", .data = "gitdir: elsewhere\n" });
    const inner = try path.join(arena, &.{ root, "a", "b" });
    try testing.expectEqualStrings(try path.join(arena, &.{ root, "a" }), (try checkoutOf(arena, testing.io, inner)).?);

    // A bare one has none, and is one with all of its parts only.
    try tmp.dir.createDirPath(testing.io, "a/bare/objects");
    try tmp.dir.createDirPath(testing.io, "a/bare/refs");
    const bare = try path.join(arena, &.{ root, "a", "bare" });
    const below = try path.join(arena, &.{ bare, "x", "y" });
    try testing.expectEqualStrings(try path.join(arena, &.{ root, "a" }), (try checkoutOf(arena, testing.io, below)).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a/bare/HEAD", .data = "ref: refs/heads/main\n" });
    try testing.expectEqualStrings(bare, (try checkoutOf(arena, testing.io, below)).?);
}

test "the key of a lane is not below the lane" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const layout: Layout = try .of(arena_state.allocator(), "root", "a");
    for ([_][]const u8{ layout.dir, layout.work, layout.temp }) |dir| try testing.expect(!isInside(dir, layout.key));
}
