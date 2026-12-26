//! Makes a lane, runs the command in it, and writes the receipt.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const path = std.fs.path;
const config = @import("config.zig");
const git = @import("git.zig");
const place = @import("place.zig");
const receipt_ns = @import("receipt.zig");
const shim = @import("shim.zig");
const signals = @import("../wrap/signals.zig");
const stage = @import("stage.zig");
const Receipt = receipt_ns.Receipt;
const Relay = @import("../wrap/run.zig").Relay;

/// The lane could not be made, or a hook failed. Never the word of the command.
pub const EXIT_LANE: u8 = 125;
/// Longest part of a made-up name that comes from the profile.
const MAX_PREFIX_BYTES: usize = 40;

pub const Request = struct {
    profile: ?[]const u8 = null,
    name: ?[]const u8 = null,
    /// What the options say. Null leaves it to the profile.
    mode: ?config.Mode = null,
    base: ?[]const u8 = null,
    in_place: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    pairs: []const [2][]const u8 = &.{},
    command: []const []const u8,
};

/// Returns the exit code of the command, or ends this process by the signal that
/// ended the command.
pub fn run(owner: *const place.Place, request: *const Request) !u8 {
    const arena = owner.arena;
    const profile = owner.lanes.select(request.profile) catch
        return owner.fail("there is no profile {s} in {s}", .{ request.profile orelse "", config.file_name });
    const mode = profile.mode orelse request.mode orelse .git_worktree;
    if (request.mode) |wanted| if (wanted != mode) {
        return owner.fail("the profile {s} is .{t}, and the options are for .{t}", .{ profile.name, mode, wanted });
    };

    var id_bytes: [8]u8 = undefined;
    try owner.io.randomSecure(&id_bytes);
    const id = try arena.print("{x}", .{&id_bytes});
    const name = request.name orelse
        try arena.print("{s}-{s}", .{ profile.name[0..@min(profile.name.len, MAX_PREFIX_BYTES)], id[0..8] });
    if (!config.isName(name)) return owner.fail("'{s}' cannot be the name of a lane", .{name});

    var lane: Lane = .{
        .owner = owner,
        .request = request,
        .profile = &profile,
        .layout = try .of(arena, owner.root, name),
        .environ = try owner.environ.clone(arena),
        .receipt = .{
            .lane = .{ .id = id, .name = name },
            .profile = profile.name,
            .mode = mode,
            .workspace = undefined,
            .temp = undefined,
            .command = .of(request.command),
        },
    };
    lane.receipt.workspace = lane.layout.work;
    lane.receipt.temp = lane.layout.temp;
    const source = try lane.check();
    const lock = try lane.create();
    var is_ready = false;
    // A lane without its workspace helps nobody. Windows deletes no open file,
    // so the lock goes first.
    defer if (!is_ready) lane.discard();
    defer lock.close(owner.io);
    try lane.fill(&source);
    try lane.setEnviron();
    try lane.save();
    is_ready = true;
    return lane.finish();
}

/// What goes into the workspace.
const Source = union(config.Mode) {
    /// The commit to start from.
    git_worktree: []const u8,
    in_place,
    staged_files: []const stage.Item,
};

const Outcome = union(enum) {
    code: u8,
    signal: std.posix.SIG,
};

const Lane = struct {
    owner: *const place.Place,
    request: *const Request,
    profile: *const config.Profile,
    layout: place.Layout,
    /// For everything that runs in the lane.
    environ: Environ.Map,
    receipt: Receipt,
    /// Whether the branch in `receipt` was made for this lane.
    owns_branch: bool = false,

    fn assertInvariants(self: *const Lane) void {
        std.debug.assert(config.isName(self.layout.name));
    }

    /// Finds out whether the lane can be made, and changes nothing.
    fn check(self: *Lane) !Source {
        const owner = self.owner;
        const arena = owner.arena;
        if (try place.exists(owner.io, self.layout.dir)) return self.failTaken();
        // In any other one, what is written to the temp directory would show up.
        if (try place.checkoutOf(arena, owner.io, owner.root)) |top| {
            return owner.fail("{s} is inside of the git repository {s}; name a directory outside of it with --root", .{ owner.root, top });
        }
        if (owner.repo) |*repo| {
            for ([_][]const u8{ repo.top, repo.main() }) |top| try self.keepOut(top);
        }
        switch (self.receipt.mode) {
            .git_worktree => {
                const repo = owner.repo orelse return owner.fail("{s} is in no git repository, which a worktree needs", .{owner.cwd});
                const base = self.request.base orelse self.profile.base;
                const commit = try owner.vcs().commit(repo.top, base) orelse return owner.fail("'{s}' is no commit of {s}", .{ base, repo.top });
                const branch = try arena.print("lane/{s}", .{self.layout.name});
                if (try owner.vcs().commit(repo.top, try git.refOf(arena, branch)) != null) {
                    return owner.fail("there is a branch {s} already; delete it, or choose another --name", .{branch});
                }
                self.receipt.git = .{
                    .common_dir = repo.common_dir,
                    .branch = branch,
                    .base_commit = commit,
                };
                return .{ .git_worktree = commit };
            },
            .in_place => {
                const given = self.request.in_place orelse ".";
                const dir = Io.Dir.cwd().realPathFileAlloc(owner.io, given, arena) catch |err| return owner.fail("cannot use {s}: {t}", .{ given, err });
                if ((try Io.Dir.cwd().statFile(owner.io, dir, .{})).kind != .directory) return owner.fail("{s} is not a directory", .{given});
                try self.keepOut(try place.checkoutOf(arena, owner.io, dir) orelse dir);
                self.receipt.workspace = dir;
                if (try owner.vcs().find(dir)) |repo| self.receipt.git = .{
                    .common_dir = repo.common_dir,
                    .base_commit = try owner.vcs().commit(dir, "HEAD"),
                };
                return .in_place;
            },
            .staged_files => {
                const files = try self.stagedFiles();
                if (files.len + self.request.pairs.len == 0) return owner.fail("name the files with --stage or --pair", .{});
                const swapped = try arena.alloc(bool, self.request.pairs.len);
                @memset(swapped, false);
                if (self.profile.shuffle_pairs) {
                    const random = try arena.alloc(u8, swapped.len);
                    try owner.io.randomSecure(random);
                    for (swapped, random) |*is_swapped, byte| is_swapped.* = byte & 1 == 1;
                }
                const items = stage.plan(arena, .{
                    .files = files,
                    .pairs = self.request.pairs,
                    .neutral_names = self.profile.neutral_names,
                    .swapped = swapped,
                }) catch |err| switch (err) {
                    error.OutOfMemory => |e| return e,
                    error.TooManyFiles => return owner.fail("more than {d} files", .{stage.MAX_FILES}),
                    error.NoFileName => return owner.fail("a path to stage names no file", .{}),
                    error.GitDirectory => return owner.fail("files of a .git directory are not staged", .{}),
                };
                self.receipt.staged_files = items.len;
                return .{ .staged_files = items };
            },
        }
    }

    /// Those of the profile are relative to its config.
    fn stagedFiles(self: *const Lane) ![]const []const u8 {
        const arena = self.owner.arena;
        var files: std.ArrayList([]const u8) = .empty;
        for (self.profile.files) |file| {
            const absolute = try path.resolve(arena, &.{ self.owner.config_dir, file });
            // The shorter path keeps its directories.
            const own = if (place.isInside(self.owner.cwd, absolute) and absolute.len > self.owner.cwd.len)
                std.mem.trimStart(u8, absolute[self.owner.cwd.len..], path.sep_str)
            else
                absolute;
            try files.append(arena, own);
        }
        try files.appendSlice(arena, self.request.files);
        return files.items;
    }

    fn keepOut(self: *const Lane, checkout: []const u8) place.Reported!void {
        if (!place.isInside(checkout, self.layout.dir)) return;
        return self.owner.fail("{s} is inside of {s}; name a directory outside of it with --root", .{ self.owner.root, checkout });
    }

    fn failTaken(self: *const Lane) place.Reported {
        return self.owner.fail("there is a lane {s} already; remove it, or choose another --name", .{self.layout.name});
    }

    /// Makes the directories, and holds the lock of the lane from then on.
    fn create(self: *Lane) !Io.File {
        const owner = self.owner;
        const io = owner.io;
        const cwd = Io.Dir.cwd();
        cwd.createDirPath(io, owner.root) catch |err| return owner.fail("cannot make {s}: {t}", .{ owner.root, err });
        cwd.createDir(io, self.layout.dir, private_dir) catch |err| switch (err) {
            error.PathAlreadyExists => return self.failTaken(),
            else => return owner.fail("cannot make {s}: {t}", .{ self.layout.dir, err }),
        };
        errdefer cwd.deleteTree(io, self.layout.dir) catch {};
        const lock = try cwd.createFile(io, self.layout.lock, .{ .lock = .exclusive });
        errdefer lock.close(io);
        // From here on, `jig lane remove` can clean up after a crash.
        try self.save();
        for ([_][]const u8{ self.layout.temp, self.layout.bin, self.layout.hits }) |dir| try cwd.createDir(io, dir, private_dir);
        return lock;
    }

    /// Undoes `create` and `fill`.
    fn discard(self: *Lane) void {
        const owner = self.owner;
        self.discardWorktree() catch |err| {
            if (err != error.Reported) owner.log.print("jig lane: the worktree is left behind: {t}\n", .{err}) catch {};
        };
        const cwd = Io.Dir.cwd();
        cwd.deleteFile(owner.io, self.layout.key) catch {};
        cwd.deleteTree(owner.io, self.layout.dir) catch |err| {
            owner.log.print("jig lane: {s} is left behind: {t}\n", .{ self.layout.dir, err }) catch {};
        };
    }

    /// Leaves alone what `fill` found instead of making it.
    fn discardWorktree(self: *const Lane) !void {
        if (!self.owns_branch) return;
        const vcs = self.owner.vcs();
        const info = &self.receipt.git.?;
        // Without it, `git` can still have an older worktree of that path on record.
        if (try place.exists(self.owner.io, self.layout.work)) {
            _ = try vcs.run(info.common_dir, &.{ "worktree", "remove", "--force", "--force", self.layout.work });
        }
        const branch = info.branch.?;
        const deleted = try vcs.deleteBranch(info.common_dir, branch, info.base_commit.?);
        if (!deleted.passed) return self.owner.fail("the branch {s} is left behind:\n{s}", .{ branch, deleted.stderr });
    }

    fn fill(self: *Lane, source: *const Source) !void {
        const owner = self.owner;
        const io = owner.io;
        switch (source.*) {
            .in_place => {},
            .git_worktree => |commit| {
                const info = &self.receipt.git.?;
                const branch = info.branch.?;
                // `worktree add -b` would not say whether it made the branch.
                const made = try owner.vcs().createBranch(info.common_dir, branch, commit);
                if (!made.passed) return owner.fail("git could not make the branch {s}:\n{s}", .{ branch, made.stderr });
                self.owns_branch = true;
                const result = try owner.vcs().run(owner.repo.?.top, &.{ "worktree", "add", "--quiet", self.layout.work, branch });
                if (!result.passed) return owner.fail("git could not add the worktree:\n{s}", .{result.stderr});
            },
            .staged_files => |items| {
                try Io.Dir.cwd().createDir(io, self.layout.work, private_dir);
                var work = try Io.Dir.cwd().openDir(io, self.layout.work, .{ .iterate = true });
                defer work.close(io);
                const staged = try owner.arena.dupe(stage.Item, items);
                for (staged) |*item| item.digest = stage.copy(owner.arena, io, owner.cwd, work, item) catch |err| switch (err) {
                    error.IsLink => return owner.fail("{s} is a link, or behind one; only regular files are staged", .{item.source}),
                    error.NotRegularFile => return owner.fail("{s} is not a regular file", .{item.source}),
                    error.PathAlreadyExists => return owner.fail("two files would be staged as {s}", .{item.staged}),
                    else => return owner.fail("cannot stage {s}: {t}", .{ item.source, err }),
                };
                try stage.hideTimes(owner.arena, io, work);
                try self.saveKey(staged);
            },
        }
        try shim.install(owner, &self.layout, self.profile.shims);
    }

    fn saveKey(self: *const Lane, items: []const stage.Item) !void {
        const owner = self.owner;
        std.debug.assert(!place.isInside(self.layout.dir, self.layout.key));
        const key: stage.Key = .{
            .lane = self.receipt.lane,
            .neutral_names = self.profile.neutral_names,
            .shuffled = self.profile.shuffle_pairs,
            .items = items,
        };
        const dir = path.dirname(self.layout.key).?;
        Io.Dir.cwd().createDir(owner.io, dir, private_dir) catch |err| if (err != error.PathAlreadyExists) return err;
        const text = try std.json.Stringify.valueAlloc(owner.arena, key, .{ .whitespace = .indent_2 });
        try Io.Dir.cwd().writeFile(owner.io, .{ .sub_path = self.layout.key, .data = text });
    }

    fn setEnviron(self: *Lane) !void {
        const arena = self.owner.arena;
        var set: std.ArrayList([]const u8) = .empty;
        var unset: std.ArrayList([]const u8) = .empty;
        try unset.appendSlice(arena, self.owner.dropped);
        for (self.profile.unset) |name| if (self.environ.swapRemove(name)) try unset.append(arena, name);
        for (self.profile.env) |variable| {
            try self.environ.put(variable.name, variable.value);
            try set.append(arena, variable.name);
        }
        for (config.temp_variables) |name| {
            try self.environ.put(name, self.layout.temp);
            try set.append(arena, name);
        }
        if (self.profile.shims.len > 0) {
            const rest = self.environ.get("PATH") orelse "";
            const value = if (rest.len == 0) self.layout.bin else try arena.print("{s}{c}{s}", .{ self.layout.bin, path.delimiter, rest });
            try self.environ.put("PATH", value);
            try set.append(arena, "PATH");
        }
        self.receipt.env = .{ .set = set.items, .unset = unset.items };
    }

    fn save(self: *const Lane) !void {
        defer self.assertInvariants();
        const owner = self.owner;
        var out: Io.Writer.Allocating = .init(owner.arena);
        try self.receipt.write(&out.writer);
        var file = try Io.Dir.cwd().createFileAtomic(owner.io, self.layout.receipt, .{ .replace = true });
        defer file.deinit(owner.io);
        try file.file.writeStreamingAll(owner.io, out.written());
        try file.replace(owner.io);
    }

    /// Runs the hooks and the command, and writes down how they ended.
    fn finish(self: *Lane) !u8 {
        const owner = self.owner;
        const io = owner.io;
        try owner.log.print("jig lane: {s} in {s}\n", .{ self.layout.name, self.receipt.workspace });
        if (self.receipt.mode == .staged_files) try owner.log.print("jig lane: key {s}\n", .{self.layout.key});
        signals.catchAll();

        const began = Io.Clock.awake.now(io);
        var hooks: std.ArrayList(receipt_ns.Hook) = .empty;
        var hooks_passed = true;
        for (self.profile.before) |hook| {
            const result, _ = try self.start(try owner.anchor(hook.argv), true);
            try hooks.append(owner.arena, .{ .phase = .before, .command = result });
            hooks_passed = result.passed();
            if (!hooks_passed) break;
        }
        var outcome: Outcome = .{ .code = EXIT_LANE };
        if (hooks_passed) self.receipt.command, outcome = try self.start(self.request.command, false);
        for (self.profile.after) |hook| {
            const result, _ = try self.start(try owner.anchor(hook.argv), true);
            try hooks.append(owner.arena, .{ .phase = .after, .command = result });
            if (!result.passed()) hooks_passed = false;
        }
        for (hooks.items) |*hook| if (!hook.command.passed()) {
            try owner.log.print("jig lane: a hook {t} the command failed: {s}\n", .{ hook.phase, hook.command.program });
        };
        // The command keeps the last word when it failed itself.
        if (!hooks_passed and outcome == .code and outcome.code == 0) outcome = .{ .code = EXIT_LANE };

        self.receipt.state = .finished;
        self.receipt.hooks = hooks.items;
        self.receipt.duration_ms = since(io, began);
        self.receipt.exit_code = if (outcome == .code) outcome.code else null;
        const shims = try owner.arena.alloc(receipt_ns.Shim, self.profile.shims.len);
        for (shims, self.profile.shims) |*to, *from| to.* = .{
            .name = from.name,
            .action = from.action,
            .hits = try shim.countHits(io, &self.layout, from.name),
        };
        self.receipt.shims = shims;
        if (self.receipt.git) |*info| {
            info.head_commit = try owner.vcs().commit(self.receipt.workspace, "HEAD");
            info.dirty = try owner.vcs().isDirty(self.receipt.workspace);
        }
        try self.save();
        try owner.log.print("jig lane: receipt {s}\n", .{self.layout.receipt});
        return switch (outcome) {
            .code => |code| code,
            .signal => |signal| signals.endBy(signal),
        };
    }

    fn start(self: *Lane, argv: []const []const u8, is_hook: bool) !struct { receipt_ns.Command, Outcome } {
        const owner = self.owner;
        const io = owner.io;
        var result: receipt_ns.Command = .of(argv);
        const own = try owner.arena.dupe([]const u8, argv);
        // A bare name is looked up in the `PATH` of this process, which has no shims.
        if (try shim.find(owner.arena, &self.layout, self.profile.shims, argv[0])) |copy| own[0] = copy;
        const begin = Io.Clock.awake.now(io);
        // Input and output belong to the command alone. On Windows, stderr cannot
        // be handed on when it is a pipe, so the output of a hook is copied.
        const is_copied = is_hook and builtin.os.tag == .windows;
        var child = std.process.spawn(io, .{
            .argv = own,
            .cwd = .{ .path = self.receipt.workspace },
            .environ_map = &self.environ,
            .stdin = if (is_hook) .ignore else .inherit,
            .stdout = if (is_copied) .pipe else if (is_hook) .{ .file = .stderr() } else .inherit,
        }) catch |err| {
            try owner.log.print("jig lane: cannot start {s}: {t}\n", .{ result.program, err });
            return .{ result, .{ .code = if (err == error.FileNotFound) shim.EXIT_NOT_FOUND else shim.EXIT_DENIED } };
        };
        signals.follow(&child);
        const term = term: {
            if (!is_copied) {
                defer signals.unfollow();
                break :term try child.wait(io);
            }
            var relay: Relay = .{ .gpa = owner.gpa, .from = child.stdout.?, .to = .stderr() };
            // Otherwise `wait` closes the pipe before it is empty.
            child.stdout = null;
            defer relay.deinit(io);
            break :term try relay.wait(io, &child);
        };
        result.duration_ms = since(io, begin);
        switch (term) {
            .exited => |code| {
                result.exit_code = code;
                return .{ result, .{ .code = code } };
            },
            .signal => |signal| {
                result.signal = std.enums.tagName(std.posix.SIG, signal) orelse "unknown";
                return .{ result, .{ .signal = signal } };
            },
            .stopped, .unknown => return .{ result, .{ .code = shim.EXIT_DENIED } },
        }
    }
};

/// Other users have no business in a lane.
const private_dir: Io.Dir.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);

fn since(io: Io, start: Io.Timestamp) u64 {
    return @intCast(@max(0, start.durationTo(Io.Clock.awake.now(io)).toMilliseconds()));
}
