//! The programs that come first in the `PATH` of a lane.
//!
//! Each is a copy of `jig` under the name of the program that it stands in for,
//! because a link needs special rights on Windows. A table next to the copies
//! says what each name does. A copy finds it by its own path, so it works in an
//! environment that was cleaned too.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const path = std.fs.path;
const config = @import("config.zig");
const place = @import("place.zig");
const wrap = @import("../wrap/root.zig");

pub const table_name = ".jig-lane-shims.json";
/// Largest table read.
pub const MAX_TABLE_BYTES: usize = 4 * 1024 * 1024;
/// Most entries of the search path that are tried.
pub const MAX_PATH_ENTRIES: usize = 1024;

/// What a shell reports for a command that it may not run, or cannot find.
pub const EXIT_DENIED: u8 = 126;
pub const EXIT_NOT_FOUND: u8 = 127;

const table_version: u32 = 1;
const Table = struct { version: u32 = table_version, shims: []const config.Shim };

/// Copies the running program to `bin` once for each shim.
pub fn install(owner: *const place.Place, layout: *const place.Layout, shims: []const config.Shim) !void {
    const io = owner.io;
    const arena = owner.arena;
    const own = try arena.dupe(config.Shim, shims);
    for (own) |*shim| switch (shim.action) {
        .exec => |*hook| hook.argv = try owner.anchor(hook.argv),
        else => {},
    };
    var bin = try Io.Dir.cwd().openDir(io, layout.bin, .{});
    defer bin.close(io);
    try bin.writeFile(io, .{ .sub_path = table_name, .data = try std.json.Stringify.valueAlloc(arena, Table{ .shims = own }, .{}) });
    const self = try std.process.executablePathAlloc(io, arena);
    for (own) |*shim| try Io.Dir.cwd().copyFile(self, bin, try fileName(arena, shim.name), io, .{});
}

fn fileName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ name, builtin.target.exeFileExt() });
}

/// The copy that `program` stands for in this lane, or null.
pub fn find(arena: Allocator, layout: *const place.Layout, shims: []const config.Shim, program: []const u8) Allocator.Error!?[]const u8 {
    if (!place.isBare(program)) return null;
    const shim = match(shims, program) orelse return null;
    return try path.join(arena, &.{ layout.bin, try fileName(arena, shim.name) });
}

fn match(shims: []const config.Shim, program: []const u8) ?*const config.Shim {
    const base = path.basename(program);
    if (builtin.os.tag != .windows) {
        for (shims) |*shim| if (std.mem.eql(u8, shim.name, base)) return shim;
        return null;
    }
    const stem = if (std.ascii.endsWithIgnoreCase(base, ".exe")) base[0 .. base.len - ".exe".len] else base;
    for (shims) |*shim| if (std.ascii.eqlIgnoreCase(shim.name, stem)) return shim;
    return null;
}

/// How often `name` was started.
pub fn countHits(io: Io, layout: *const place.Layout, name: []const u8) !u64 {
    var hits = try Io.Dir.cwd().openDir(io, layout.hits, .{});
    defer hits.close(io);
    const stat = hits.statFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    return stat.size;
}

/// One byte for each start. The lock keeps two at the same time apart.
fn recordHit(io: Io, dir: Io.Dir, name: []const u8) !void {
    const file = try dir.createFile(io, name, .{ .truncate = false, .lock = .exclusive });
    defer file.close(io);
    try file.writePositionalAll(io, ".", try file.length(io));
}

/// Acts as the shim that this program was started as, and returns its exit code.
/// Null when it is `jig` itself.
pub fn dispatch(gpa: Allocator, arena: Allocator, io: Io, environ: *Environ.Map, argv: []const []const u8) !?u8 {
    const self = try std.process.executablePathAlloc(io, arena);
    const bin = path.dirname(self) orelse return null;
    const source = Io.Dir.cwd().readFileAlloc(io, try path.join(arena, &.{ bin, table_name }), arena, .limited(MAX_TABLE_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const table = try std.json.parseFromSliceLeaky(Table, arena, source, .{});
    if (table.version != table_version) return error.UnknownShimTable;
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const log = &stderr.interface;
    // A program can be started under a name that is not its own.
    const shim = (if (argv.len > 0) match(table.shims, argv[0]) else null) orelse match(table.shims, self) orelse {
        try log.print("jig lane: {s} is no shim of this lane\n", .{path.basename(self)});
        return EXIT_DENIED;
    };

    count: {
        const lane = path.dirname(bin) orelse break :count;
        const result = if (Io.Dir.cwd().openDir(io, try path.join(arena, &.{ lane, "hits" }), .{})) |opened| recorded: {
            var hits = opened;
            defer hits.close(io);
            break :recorded recordHit(io, hits, shim.name);
        } else |err| err;
        // The receipt will be wrong then, which is no reason to change the result.
        result catch |err| try log.print("jig lane: a start of {s} is not counted: {t}\n", .{ shim.name, err });
    }

    const args = argv[@min(argv.len, 1)..];
    switch (shim.action) {
        .wrap_zig => return try wrap.run.run(gpa, arena, io, .{ .args = args, .is_stand_in = true, .environ = environ }),
        .deny => |deny| {
            try log.print("jig lane: {s} is denied here: {s}\n", .{ shim.name, deny.message });
            return EXIT_DENIED;
        },
        .exec => |hook| {
            const own = try std.mem.concat(arena, []const u8, &.{ hook.argv, args });
            if (place.isBare(own[0])) own[0] = try search(arena, io, environ.get("PATH") orelse "", bin, own[0]) orelse {
                try log.print("jig lane: {s} stands for {s}, which is not in PATH\n", .{ shim.name, own[0] });
                return EXIT_NOT_FOUND;
            };
            return try become(io, own, environ, log);
        },
    }
}

/// Looks for `program` everywhere in `PATH` but in `own`, and in the shims of
/// other lanes only after `own`. In a lane inside of a lane, each shim so hands
/// on to the next one, and never back.
fn search(arena: Allocator, io: Io, search_path: []const u8, own: []const u8, program: []const u8) !?[]const u8 {
    const extensions: []const []const u8 = if (builtin.os.tag == .windows) &.{ "", ".exe", ".com", ".bat", ".cmd" } else &.{""};
    const cwd = Io.Dir.cwd();
    const real_own = cwd.realPathFileAlloc(io, own, arena) catch own;
    var dirs: std.ArrayList([]const u8) = .empty;
    // How many come before the end of `own`.
    var passed: usize = 0;
    var entries = std.mem.tokenizeScalar(u8, search_path, path.delimiter);
    for (0..MAX_PATH_ENTRIES) |_| {
        const entry = entries.next() orelse break;
        const real = cwd.realPathFileAlloc(io, entry, arena) catch continue;
        if (place.isInside(real_own, real)) {
            passed = dirs.items.len;
        } else try dirs.append(arena, entry);
    }
    for (dirs.items, 0..) |entry, index| {
        if (index < passed and try place.exists(io, try path.join(arena, &.{ entry, table_name }))) continue;
        for (extensions) |extension| {
            // Windows does not start a file without one.
            if (builtin.os.tag == .windows and extension.len == 0 and path.extension(program).len == 0) continue;
            const candidate = try path.join(arena, &.{ entry, try std.mem.concat(arena, u8, &.{ program, extension }) });
            cwd.access(io, candidate, .{ .execute = true }) catch continue;
            const stat = cwd.statFile(io, candidate, .{}) catch continue;
            if (stat.kind == .file) return candidate;
        }
    }
    return null;
}

/// Replaces this process where the system can do that.
fn become(io: Io, argv: []const []const u8, environ: *const Environ.Map, log: *Io.Writer) !u8 {
    const err = failed: {
        if (std.process.can_replace) break :failed std.process.replace(io, .{ .argv = argv, .environ_map = environ });
        var child = std.process.spawn(io, .{ .argv = argv, .environ_map = environ }) catch |err| break :failed err;
        return switch (try child.wait(io)) {
            .exited => |code| code,
            else => EXIT_DENIED,
        };
    };
    try log.print("jig lane: cannot start {s}: {t}\n", .{ argv[0], err });
    return if (err == error.FileNotFound) EXIT_NOT_FOUND else EXIT_DENIED;
}

const testing = std.testing;

test "a shim is found by its name and by nothing else" {
    const shims = [_]config.Shim{ .{ .name = "npm", .action = .{ .deny = .{ .message = "x" } } }, .{ .name = "zig", .action = .wrap_zig } };
    const s = path.sep_str;
    try testing.expectEqualStrings("npm", match(&shims, "a" ++ s ++ "npm").?.name);
    try testing.expectEqualStrings("zig", match(&shims, "zig").?.name);
    for ([_][]const u8{ "npx", "npm2", "", "npm" ++ s ++ "x" }) |program| try testing.expectEqual(null, match(&shims, program));
    try testing.expectEqual(builtin.os.tag == .windows, match(&shims, "NPM.EXE") != null);
}

test "only the name alone is taken over, not a path to the real program" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const layout: place.Layout = try .of(arena, "root", "a");
    const shims = [_]config.Shim{.{ .name = "zig", .action = .wrap_zig }};
    try testing.expect(place.isInside(layout.bin, (try find(arena, &layout, &shims, "zig")).?));
    try testing.expectEqual(null, try find(arena, &layout, &shims, "." ++ path.sep_str ++ "zig"));
    try testing.expectEqual(null, try find(arena, &layout, &shims, "git"));
}

test "a table is read back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table: Table = .{ .shims = &.{
        .{ .name = "zig", .action = .wrap_zig },
        .{ .name = "npm", .action = .{ .deny = .{ .message = "say \"no\"" } } },
        .{ .name = "cc", .action = .{ .exec = .{ .argv = &.{ "zig", "cc" } } } },
    } };
    const text = try std.json.Stringify.valueAlloc(arena, table, .{});
    try testing.expectEqualDeep(table, try std.json.parseFromSliceLeaky(Table, arena, text, .{}));
}

test "every start is counted, also at the same time" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const starts = 32;
    const count = struct {
        fn count(dir: Io.Dir, failed: *std.atomic.Value(bool)) void {
            recordHit(testing.io, dir, "npm") catch failed.store(true, .release);
        }
    }.count;
    var failed: std.atomic.Value(bool) = .init(false);
    var group: Io.Group = .init;
    defer group.cancel(testing.io);
    for (0..starts) |_| group.async(testing.io, count, .{ tmp.dir, &failed });
    try group.await(testing.io);
    try testing.expect(!failed.load(.acquire));
    try testing.expectEqual(starts, (try tmp.dir.statFile(testing.io, "npm", .{})).size);
}

test "the search passes over the shims" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const file = try fileName(arena, "tool");
    for ([_][]const u8{ "bin", "outer", "real" }) |dir| {
        try tmp.dir.createDirPath(testing.io, dir);
        if (!std.mem.eql(u8, dir, "real")) try tmp.dir.writeFile(testing.io, .{ .sub_path = try path.join(arena, &.{ dir, table_name }), .data = "" });
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = try path.join(arena, &.{ dir, file }),
            .data = "",
            .flags = if (builtin.os.tag == .windows) .{} else .{ .permissions = .fromMode(0o755) },
        });
    }
    const bin = try path.join(arena, &.{ root, "bin" });
    const real = try path.join(arena, &.{ root, "real" });
    const both = try std.mem.join(arena, &.{path.delimiter}, &.{ bin, real });
    try testing.expectEqualStrings(try path.join(arena, &.{ real, file }), (try search(arena, testing.io, both, bin, "tool")).?);
    try testing.expectEqual(null, try search(arena, testing.io, bin, bin, "tool"));

    // From one lane to the one around it, and from there to the real program,
    // wherever that is.
    const outer = try path.join(arena, &.{ root, "outer" });
    for ([_][3][]const u8{ .{ bin, outer, real }, .{ real, bin, outer } }, [_][]const u8{ outer, real }) |dirs, next| {
        const nested = try std.mem.join(arena, &.{path.delimiter}, &dirs);
        try testing.expectEqualStrings(try path.join(arena, &.{ next, file }), (try search(arena, testing.io, nested, bin, "tool")).?);
        try testing.expectEqualStrings(try path.join(arena, &.{ real, file }), (try search(arena, testing.io, nested, outer, "tool")).?);
    }
    const shims = try std.mem.join(arena, &.{path.delimiter}, &.{ bin, outer });
    try testing.expectEqual(null, try search(arena, testing.io, shims, outer, "tool"));
}
