//! Tells apart compilers that report the same version.
//!
//! A patched build of Zig prints the version it was made from, so the version
//! cannot decide whether a pass still counts. `locate` asks the command itself,
//! with `zig env`, which executable and library directory are behind it. That
//! also sees through wrapper scripts and version managers, which stay the same
//! while the compiler behind them changes. `digest` then covers every byte of
//! that executable.
//!
//! Not covered: edits inside the library directory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Environ = std.process.Environ;
const File = std.Io.File;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const MAX_ENV_BYTES: usize = 64 * 1024;
const READ_BUFFER_BYTES: usize = 64 * 1024;

pub const Digest = [Sha256.digest_length]u8;

pub const Request = struct {
    /// The command, as it will be started.
    zig: []const u8,
    /// Where it will be started. A wrapper may choose a compiler by directory.
    dir: Dir,
    /// Null for the environment of this process.
    environ: ?*const Environ.Map = null,
};

pub const Compiler = struct {
    version: []const u8,
    /// Absolute paths without links.
    exe: []const u8,
    lib_dir: []const u8,
    stat: File.Stat,

    /// Whether both are the same installation, untouched in between.
    pub fn eql(a: *const Compiler, b: *const Compiler) bool {
        return std.mem.eql(u8, a.version, b.version) and
            std.mem.eql(u8, a.exe, b.exe) and
            std.mem.eql(u8, a.lib_dir, b.lib_dir) and
            a.stat.inode == b.stat.inode and
            a.stat.size == b.stat.size and
            a.stat.mtime.nanoseconds == b.stat.mtime.nanoseconds and
            a.stat.ctime.nanoseconds == b.stat.ctime.nanoseconds;
    }

    /// Covers the version, the contents of the executable, and the path of the
    /// library directory, because one executable can be run with another one.
    pub fn digest(compiler: *const Compiler, io: Io) !Digest {
        var contents: Sha256 = .init(.{});
        var file = try Dir.cwd().openFile(io, compiler.exe, .{});
        defer file.close(io);
        var reader = file.reader(io, &.{});
        var buffer: [READ_BUFFER_BYTES]u8 = undefined;
        while (true) {
            const len = reader.interface.readSliceShort(&buffer) catch return reader.err.?;
            contents.update(buffer[0..len]);
            if (len < buffer.len) break;
        }
        var hasher: Sha256 = .init(.{});
        for ([_][]const u8{ compiler.version, &contents.finalResult(), compiler.lib_dir }) |field| {
            var length: [8]u8 = undefined;
            std.mem.writeInt(u64, &length, field.len, .little);
            hasher.update(&length);
            hasher.update(field);
        }
        return hasher.finalResult();
    }
};

/// Finds the compiler that `request.zig` runs. The result is allocated in
/// `arena`.
pub fn locate(arena: Allocator, io: Io, request: Request) !Compiler {
    const result = try std.process.run(arena, io, .{
        .argv = &.{ request.zig, "env" },
        .cwd = .{ .dir = request.dir },
        .environ_map = request.environ,
        .stdout_limit = .limited(MAX_ENV_BYTES),
        .stderr_limit = .limited(MAX_ENV_BYTES),
    });
    if (!result.term.success()) return error.NoCompilerInfo;
    const Info = struct { version: []const u8, zig_exe: []const u8, lib_dir: []const u8 };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const info = std.zon.parse.fromSlice(Info, .{
        .gpa = arena,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, result.stdout, 0),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => return error.NoCompilerInfo,
    };
    if (info.version.len == 0) return error.NoCompilerInfo;
    // Zig prints paths relative to its working directory where that is shorter.
    const exe = try request.dir.realPathFileAlloc(io, info.zig_exe, arena);
    const stat = try Dir.cwd().statFile(io, exe, .{});
    if (stat.kind != .file) return error.NoCompilerInfo;
    return .{
        .version = info.version,
        .exe = exe,
        .lib_dir = try request.dir.realPathFileAlloc(io, info.lib_dir, arena),
        .stat = stat,
    };
}

const testing = std.testing;

/// Stands in for a compiler: a script that describes itself as `exe`.
fn writeCompiler(dir: Dir, path: []const u8, exe: []const u8, lib_dir: []const u8, comment: []const u8) !void {
    var buffer: [512]u8 = undefined;
    const script = try std.fmt.bufPrint(&buffer,
        \\#!/bin/sh
        \\# {s}
        \\echo '.{{ .version = "1.0.0", .zig_exe = "{s}", .lib_dir = "{s}", .target = "t" }}'
        \\
    , .{ comment, exe, lib_dir });
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = script });
    try dir.setFilePermissions(testing.io, path, .fromMode(0o755), .{});
}

test "compilers with one version differ by contents and library, not by name or time" {
    // The stand-in compilers are shell scripts.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "lib-a");
    try tmp.dir.createDirPath(testing.io, "lib-b");
    try writeCompiler(tmp.dir, "stock", "stock", "lib-a", "stock");
    try writeCompiler(tmp.dir, "patched", "patched", "lib-a", "patched");
    try writeCompiler(tmp.dir, "other-lib", "stock", "lib-b", "");
    try writeCompiler(tmp.dir, "wrapper", "stock", "lib-a", "wrapper");

    var found: [4]Compiler = undefined;
    var digests: [4]Digest = undefined;
    for ([_][]const u8{ "./stock", "./patched", "./other-lib", "./wrapper" }, &found, &digests) |zig, *compiler, *digest| {
        compiler.* = try locate(arena, testing.io, .{ .zig = zig, .dir = tmp.dir });
        digest.* = try compiler.digest(testing.io);
        try testing.expectEqualStrings("1.0.0", compiler.version);
    }
    for (1..3) |i| {
        try testing.expect(!found[0].eql(&found[i]));
        try testing.expect(!std.mem.eql(u8, &digests[0], &digests[i]));
    }
    try testing.expect(found[0].eql(&found[3]));
    try testing.expectEqual(digests[0], digests[3]);

    // The same compiler installed again.
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try writeCompiler(tmp.dir, "stock", "stock", "lib-a", "stock");
    const again = try locate(arena, testing.io, .{ .zig = "./stock", .dir = tmp.dir });
    try testing.expect(!found[0].eql(&again));
    try testing.expectEqual(digests[0], try again.digest(testing.io));
}

test "a command that does not describe a compiler is refused" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{
        "exit 1",
        "",
        "echo 1.0.0",
        "echo '.{ .version = \"1.0.0\" }'",
        "echo '.{ .version = \"\", .zig_exe = \"zig\", .lib_dir = \".\" }'",
        "echo '.{ .version = \"1.0.0\", .zig_exe = \".\", .lib_dir = \".\" }'",
    }) |body| {
        const script = try std.fmt.allocPrint(arena_state.allocator(), "#!/bin/sh\n{s}\n", .{body});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "zig", .data = script });
        try tmp.dir.setFilePermissions(testing.io, "zig", .fromMode(0o755), .{});
        try testing.expectError(error.NoCompilerInfo, locate(arena_state.allocator(), testing.io, .{ .zig = "./zig", .dir = tmp.dir }));
    }
}
