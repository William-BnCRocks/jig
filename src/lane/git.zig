//! The few questions a lane has for `git`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;

/// Most output of one command that is read.
pub const MAX_OUTPUT_BYTES: usize = 1024 * 1024;

/// Variables that point `git` at one repository, whatever directory it runs in.
/// A git hook that starts a lane has them set.
pub const local_variables = [_][]const u8{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_COMMON_DIR",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_PREFIX",
};

pub const Repo = struct {
    /// Top of the worktree.
    top: []const u8,
    /// Shared by all worktrees.
    common_dir: []const u8,

    /// The main worktree, from everywhere in the repo. The current one when
    /// there is no main one, as in a submodule.
    pub fn main(self: *const Repo) []const u8 {
        if (!std.mem.eql(u8, std.fs.path.basename(self.common_dir), ".git")) return self.top;
        return std.fs.path.dirname(self.common_dir) orelse self.top;
    }
};

pub const Result = struct {
    passed: bool,
    /// Without the line end.
    stdout: []const u8,
    stderr: []const u8,
};

pub const Git = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    /// Without `local_variables`.
    environ: *const Environ.Map,

    pub fn run(self: *const Git, dir: []const u8, args: []const []const u8) !Result {
        const result = std.process.run(self.gpa, self.io, .{
            .argv = try std.mem.concat(self.arena, []const u8, &.{ &.{ "git", "-C", dir }, args }),
            .environ_map = self.environ,
            .stdout_limit = .limited(MAX_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        }) catch |err| switch (err) {
            error.FileNotFound => return error.GitNotFound,
            else => return err,
        };
        defer self.gpa.free(result.stdout);
        defer self.gpa.free(result.stderr);
        return .{
            .passed = result.term.success(),
            .stdout = try self.arena.dupe(u8, std.mem.trimEnd(u8, result.stdout, "\r\n")),
            .stderr = try self.arena.dupe(u8, std.mem.trimEnd(u8, result.stderr, "\r\n")),
        };
    }

    /// The repo around `dir`, or null when there is none or `git` is missing.
    pub fn find(self: *const Git, dir: []const u8) !?Repo {
        const result = self.run(dir, &.{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir" }) catch |err| switch (err) {
            error.GitNotFound => return null,
            else => return err,
        };
        if (!result.passed) return null;
        var lines = std.mem.tokenizeAny(u8, result.stdout, "\r\n");
        const top = lines.next() orelse return null;
        const common_dir = lines.next() orelse return null;
        return .{ .top = try self.real(top), .common_dir = try self.real(common_dir) };
    }

    /// `git` writes paths with `/` on Windows too.
    fn real(self: *const Git, path: []const u8) ![]const u8 {
        return Io.Dir.cwd().realPathFileAlloc(self.io, path, self.arena);
    }

    /// The full hash of the commit that `name` stands for.
    pub fn commit(self: *const Git, dir: []const u8, name: []const u8) !?[]const u8 {
        if (name.len == 0 or name[0] == '-') return null;
        const result = try self.run(dir, &.{ "rev-parse", "--verify", "--quiet", try self.arena.print("{s}^{{commit}}", .{name}) });
        return if (result.passed and result.stdout.len > 0) result.stdout else null;
    }

    /// Whether files in `dir` differ from its last commit, or are in none. Null
    /// when `git` cannot tell.
    pub fn isDirty(self: *const Git, dir: []const u8) !?bool {
        const result = self.run(dir, &.{ "status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none" }) catch |err| switch (err) {
            // Too many to list.
            error.StreamTooLong => return true,
            else => return err,
        };
        return if (result.passed) result.stdout.len > 0 else null;
    }

    /// Whether one of `commits` leads to work that would be lost with `branch`:
    /// a commit that neither `base` nor any other branch, tag or remote has.
    /// Null when `git` cannot tell.
    pub fn hasUnmerged(self: *const Git, common_dir: []const u8, commits: []const []const u8, branch: ?[]const u8, base: ?[]const u8) !?bool {
        if (commits.len == 0) return false;
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(self.arena, &.{ "rev-list", "--max-count=1" });
        try args.appendSlice(self.arena, commits);
        try args.append(self.arena, "--not");
        if (base) |start| try args.append(self.arena, start);
        // Counts for the next option only.
        if (branch) |name| try args.append(self.arena, try self.arena.print("--exclude={s}", .{name}));
        try args.appendSlice(self.arena, &.{ "--branches", "--tags", "--remotes" });
        const result = try self.run(common_dir, args.items);
        return if (result.passed) result.stdout.len > 0 else null;
    }
};

const testing = std.testing;

test "the main worktree is found from the shared directory" {
    const linked: Repo = .{ .top = "/w/fix", .common_dir = "/r/app/.git" };
    try testing.expectEqualStrings("/r/app", linked.main());
    const submodule: Repo = .{ .top = "/r/app/lib", .common_dir = "/r/app/.git/modules/lib" };
    try testing.expectEqualStrings("/r/app/lib", submodule.main());
}
