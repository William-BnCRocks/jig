//! Finds the real `zig` behind a wrapper that is itself called `zig`.
//!
//! Every wrapper adds its own path to a chain in the environment of the command
//! it starts, and never starts anything in that chain. So a second copy of the
//! wrapper on the search path is passed over too, and wrappers that reach each
//! other through a script stop at `MAX_CHAIN`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Most wrappers inside each other. A build that starts `zig` again adds one.
pub const MAX_CHAIN: usize = 16;
/// Most entries of the search path that are tried.
pub const MAX_PATH_ENTRIES: usize = 1024;
const delimiter = std.fs.path.delimiter;

pub const Search = struct {
    /// Absolute path of the running wrapper, without links.
    self: []const u8,
    /// The compiler to use, if the caller names one.
    explicit: ?[]const u8 = null,
    /// The value of `PATH`.
    path: []const u8,
    /// The value that `extendChain` returned to the wrapper around this one.
    chain: []const u8 = "",
};

pub const Error = Allocator.Error || error{
    /// There is no other `zig` on the search path.
    ZigNotFound,
    /// The named compiler is not an executable file.
    ExplicitNotFound,
    /// The named compiler is this wrapper, or one around it.
    ExplicitIsWrapper,
};

/// Returns a path that can be started. It may be a link, because some version
/// managers look at the name they are called by.
pub fn find(arena: Allocator, io: Io, search: Search) Error![]const u8 {
    if (search.explicit) |path| {
        const real = realExecutable(arena, io, path) orelse return error.ExplicitNotFound;
        if (isWrapper(search, real)) return error.ExplicitIsWrapper;
        // Without a separator it would be looked up on the search path.
        return if (std.fs.path.dirname(path) == null) real else path;
    }
    var entries = std.mem.tokenizeScalar(u8, search.path, delimiter);
    for (0..MAX_PATH_ENTRIES) |_| {
        const candidate = try std.fs.path.join(arena, &.{ entries.next() orelse break, name });
        const real = realExecutable(arena, io, candidate) orelse continue;
        if (!isWrapper(search, real)) return candidate;
    }
    return error.ZigNotFound;
}

const name = "zig" ++ builtin.target.exeFileExt();

/// Whether a program started as `arg0` stands in for `zig`.
pub fn isZigName(arg0: []const u8) bool {
    const base = std.fs.path.basename(arg0);
    if (builtin.os.tag != .windows) return std.mem.eql(u8, base, "zig");
    return std.ascii.eqlIgnoreCase(base, "zig") or std.ascii.eqlIgnoreCase(base, "zig.exe");
}

/// The chain to hand to the command that the wrapper starts.
pub fn extendChain(arena: Allocator, search: Search) (Allocator.Error || error{WrapperLoop})![]const u8 {
    if (search.chain.len == 0) return search.self;
    if (std.mem.countScalar(u8, search.chain, delimiter) + 1 >= MAX_CHAIN) return error.WrapperLoop;
    return arena.print("{s}{c}{s}", .{ search.chain, delimiter, search.self });
}

fn isWrapper(search: Search, real: []const u8) bool {
    if (std.mem.eql(u8, real, search.self)) return true;
    var links = std.mem.tokenizeScalar(u8, search.chain, delimiter);
    while (links.next()) |link| if (std.mem.eql(u8, real, link)) return true;
    return false;
}

fn realExecutable(arena: Allocator, io: Io, path: []const u8) ?[]const u8 {
    const cwd = Io.Dir.cwd();
    cwd.access(io, path, .{ .execute = true }) catch return null;
    const stat = cwd.statFile(io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    return cwd.realPathFileAlloc(io, path, arena) catch null;
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    /// `a/zig` and `b/zig` are links to the wrapper, `copy/zig` is another copy
    /// of it, and `real/zig` the compiler.
    fn init() !Fixture {
        if (builtin.os.tag == .windows) return error.SkipZigTest;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        for ([_][]const u8{ "a", "b", "bin", "copy", "real", "odd/zig" }) |dir| try tmp.dir.createDirPath(testing.io, dir);
        for ([_][]const u8{ "bin/jig", "copy/zig", "real/zig" }) |file| {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = file, .flags = .{ .permissions = .fromMode(0o755) } });
        }
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain", .data = "" });
        try tmp.dir.symLink(testing.io, "../bin/jig", "a/zig", .{});
        try tmp.dir.symLink(testing.io, "../a/zig", "b/zig", .{});
        return .{ .tmp = tmp, .arena = .init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Fixture, sub_path: []const u8) ![]const u8 {
        const arena = self.arena.allocator();
        return std.fs.path.join(arena, &.{ try self.tmp.dir.realPathFileAlloc(testing.io, ".", arena), sub_path });
    }

    fn paths(self: *Fixture, comptime dirs: []const []const u8) ![]const u8 {
        var all: [dirs.len][]const u8 = undefined;
        for (&all, dirs) |*to, dir| to.* = try self.path(dir);
        return std.mem.join(self.arena.allocator(), &.{delimiter}, &all);
    }
};

test "links to the wrapper are passed over, wherever they are" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const self = try fixture.path("bin/jig");
    const real = try fixture.path("real/zig");
    try testing.expectEqualStrings(real, try find(arena, testing.io, .{ .self = self, .path = try fixture.paths(&.{ "none", "odd", "a", "b", "real" }) }));
    try testing.expectEqualStrings(real, try find(arena, testing.io, .{ .self = self, .path = try fixture.paths(&.{ "real", "a" }) }));
    try testing.expectError(error.ZigNotFound, find(arena, testing.io, .{ .self = self, .path = try fixture.paths(&.{ "a", "b" }) }));
    try testing.expectError(error.ZigNotFound, find(arena, testing.io, .{ .self = self, .path = "" }));
}

test "two copies of the wrapper do not start each other" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const outer: Search = .{ .self = try fixture.path("bin/jig"), .path = try fixture.paths(&.{ "a", "copy", "real" }) };
    const copy = try fixture.path("copy/zig");
    try testing.expectEqualStrings(copy, try find(arena, testing.io, outer));
    const inner: Search = .{ .self = copy, .path = outer.path, .chain = try extendChain(arena, outer) };
    try testing.expectEqualStrings(try fixture.path("real/zig"), try find(arena, testing.io, inner));
}

test "a named compiler is used, unless it is a wrapper" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    var search: Search = .{ .self = try fixture.path("bin/jig"), .path = "", .explicit = try fixture.path("real/zig") };
    try testing.expectEqualStrings(search.explicit.?, try find(arena, testing.io, search));
    search.explicit = try fixture.path("b/zig");
    try testing.expectError(error.ExplicitIsWrapper, find(arena, testing.io, search));
    search.explicit = try fixture.path("copy/zig");
    search.chain = search.explicit.?;
    try testing.expectError(error.ExplicitIsWrapper, find(arena, testing.io, search));
    for ([_][]const u8{ "none", "plain", "odd/zig" }) |sub_path| {
        search.explicit = try fixture.path(sub_path);
        try testing.expectError(error.ExplicitNotFound, find(arena, testing.io, search));
    }
}

test "a chain of wrappers ends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var search: Search = .{ .self = "/a/jig", .path = "" };
    for (0..MAX_CHAIN) |_| {
        search.chain = try extendChain(arena_state.allocator(), search);
    }
    try testing.expectError(error.WrapperLoop, extendChain(arena_state.allocator(), search));
}

test "the wrapper knows when it stands in for zig" {
    for ([_][]const u8{ "zig", "/usr/bin/zig", "./zig" }) |arg0| try testing.expect(isZigName(arg0));
    for ([_][]const u8{ "", "jig", "/opt/zig/jig", "zigx", "zig/" ++ "x" }) |arg0| try testing.expect(!isZigName(arg0));
}
