//! Records passes of a test command under a digest of everything it can read,
//! so that repeating it without a change needs neither a build nor a run.
//!
//! The digest covers the bytes, path, and permissions of every file in the
//! project tree, not only those in the import graph, because tests also read
//! fixtures, C headers, and golden files. It also covers the command line, the
//! working directory, the whole environment passed to the command, and the
//! identity of its executable and of the compiler behind `zig`. Path
//! dependencies in `build.zig.zon` and linked directories are followed out of
//! the tree. A build script or an argument that
//! names another existing path, outside of the tree or in a directory that is
//! skipped as build state, makes the command uncacheable, since a skip must
//! never hide an input that was not hashed.
//!
//! File and directory times never replace hashing. They only detect that an
//! input was touched, created, or deleted while the command ran, in which case
//! the pass is not recorded.
//!
//! Not covered: files read from outside the tree that neither `build.zig` nor
//! the command line names (system headers and libraries, paths computed at run
//! time), the network, the clock, and the contents of the compiler's `lib`
//! directory, unless they are passed as inputs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Blake3 = std.crypto.hash.Blake3;
const Dir = std.Io.Dir;
const Environ = std.process.Environ;
const File = std.Io.File;
const Io = std.Io;
const path_ns = std.fs.path;

pub const MAX_FILES: usize = 64 * 1024;
/// Trees hashed for one command: the project, path dependencies, and inputs.
pub const MAX_ROOTS: usize = 64;
/// Recorded passes kept per project. Reaching it drops all older ones.
pub const MAX_RECORDS: usize = 256;
/// Largest `build.zig` or `build.zig.zon`.
pub const MAX_BUILD_FILE_BYTES: usize = 4 * 1024 * 1024;
pub const MAX_WORKERS: usize = 8;
const READ_BUFFER_BYTES = 64 * 1024;
/// Words looked at in one argument, and shells quoted inside each other in it.
const MAX_WORDS: usize = 16 * 1024;
const MAX_QUOTING: usize = 8;

pub const Digest = [Blake3.digest_length]u8;

/// Bump when the digest input layout changes, so old passes stop matching.
const digest_layout = "jig test cache v2";
const record_directory = ".jig-cache/ztest";
const invalidated_directory = ".jig-cache/ztest-invalidated";
const record_header = "jig test pass v1\n";

/// Set by shells for bookkeeping. Removed from the environment of the command
/// instead of only from the digest, so it cannot depend on them.
pub const removed_variables = [_][]const u8{ "_", "SHLVL", "PWD", "OLDPWD" };

/// Tool state found anywhere in a tree. `zig-out` counts only beside a
/// `build.zig`.
const state_directories = [_][]const u8{ ".git", ".zig-cache", ".jig-cache" };

pub const Request = struct {
    /// Absolute paths without links.
    root: []const u8,
    cwd: []const u8,
    argv: []const []const u8,
    environ: *const Environ.Map,
    /// Executables and the library directory of the compiler, identified by path
    /// and metadata because of their size.
    tools: []const []const u8 = &.{},
    /// More absolute files or directories to hash.
    inputs: []const []const u8 = &.{},
    /// Absolute paths the command writes, which are not hashed.
    outputs: []const []const u8 = &.{},
    /// Absolute directories whose entries the caller observes by name while the
    /// command runs, with `isIgnored`. Their times are left out of the stamp,
    /// because they also change with every output created in them.
    watched: []const []const u8 = &.{},

    fn isOutput(request: *const Request, path: []const u8) bool {
        for (request.outputs) |output| if (isWithin(path, output)) return true;
        return false;
    }

    /// Whether the entry `name` of `directory` is an output or build state, so
    /// that creating or deleting it does not change an input.
    pub fn isIgnored(request: *const Request, arena: Allocator, io: Io, dir: Dir, directory: []const u8, name: []const u8, is_directory: bool) Allocator.Error!bool {
        if (isState(name) or request.isOutput(try path_ns.join(arena, &.{ directory, name }))) return true;
        if (!is_directory or !std.mem.eql(u8, name, "zig-out")) return false;
        dir.access(io, try path_ns.join(arena, &.{ directory, "build.zig" }), .{}) catch return false;
        return true;
    }
};

pub const Fingerprint = struct {
    key: Digest,
    /// Digest of file and directory times, to notice a change that was reverted.
    stamp: Digest,
    file_count: usize,
};

pub const Error = error{ Uncacheable, OutOfMemory, Canceled };

const Entry = struct {
    path: []const u8,
    kind: Kind,
    link: []const u8 = "",
    digest: Digest = @splat(0),
    stamp: Digest = @splat(0),
    failure: ?anyerror = null,

    const Kind = enum { file, directory, link, other, missing };

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

/// Digests every input of the command. After `error.Uncacheable`, `problem`
/// says why. Everything is allocated in `arena`.
pub fn fingerprint(arena: Allocator, io: Io, dir: Dir, request: *const Request, problem: *[]const u8) Error!Fingerprint {
    var scan: Scan = .{ .arena = arena, .io = io, .dir = dir, .request = request };
    return scan.run() catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.Uncacheable => |e| {
            problem.* = scan.problem;
            return e;
        },
        else => {
            problem.* = try std.fmt.allocPrint(arena, "{s}: {t}", .{ scan.current, err });
            return error.Uncacheable;
        },
    };
}

const Scan = struct {
    arena: Allocator,
    io: Io,
    dir: Dir,
    request: *const Request,
    roots: std.ArrayList([]const u8) = .empty,
    pending: std.ArrayList([]const u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    /// Path being read, for error messages.
    current: []const u8 = "",
    problem: []const u8 = "",

    fn assertInvariants(scan: *const Scan) void {
        std.debug.assert(scan.roots.items.len <= MAX_ROOTS);
        std.debug.assert(scan.entries.items.len <= MAX_FILES);
    }

    fn run(scan: *Scan) !Fingerprint {
        defer scan.assertInvariants();
        const request = scan.request;
        try scan.addRoot(request.root);
        if (!scan.isCovered(request.cwd)) try scan.addRoot(request.cwd);
        for (request.inputs) |path| if (!scan.isCovered(path)) try scan.addRoot(path);
        var next: usize = 0;
        while (next < scan.pending.items.len) : (next += 1) try scan.walk(scan.pending.items[next]);
        for (request.argv[1..]) |argument| try scan.checkArgument(argument);

        std.mem.sort(Entry, scan.entries.items, {}, Entry.lessThan);
        try scan.hashFiles();
        return scan.combine();
    }

    fn refuse(scan: *Scan, comptime format: []const u8, args: anytype) error{ OutOfMemory, Uncacheable } {
        scan.problem = try std.fmt.allocPrint(scan.arena, format, args);
        return error.Uncacheable;
    }

    fn addRoot(scan: *Scan, path: []const u8) !void {
        scan.current = path;
        if (scan.roots.items.len == MAX_ROOTS) return scan.refuse("more than {d} input trees", .{MAX_ROOTS});
        if (path.len == 1) return scan.refuse("the whole file system would be an input", .{});
        try scan.roots.append(scan.arena, path);
        const stat = scan.dir.statFile(scan.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return scan.addMissing(path),
            else => |e| return e,
        };
        if (stat.kind == .directory) return scan.pending.append(scan.arena, path);
        try scan.addEntry(.{ .path = path, .kind = .file });
    }

    fn addEntry(scan: *Scan, entry: Entry) !void {
        if (scan.entries.items.len == MAX_FILES) return scan.refuse("more than {d} input files", .{MAX_FILES});
        try scan.entries.append(scan.arena, entry);
    }

    /// Records that `path` does not exist. The stamp is that of the closest
    /// directory above it, which changes when the path exists for a while.
    fn addMissing(scan: *Scan, path: []const u8) !void {
        var entry: Entry = .{ .path = path, .kind = .missing };
        var above = path_ns.dirname(path);
        while (above) |directory| : (above = path_ns.dirname(directory)) {
            const stat = scan.dir.statFile(scan.io, directory, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.NameTooLong, error.BadPathName => continue,
                else => |e| return e,
            };
            entry.stamp = stampOf(&stat);
            break;
        }
        try scan.addEntry(entry);
    }

    /// Whether `path` is hashed by a walk that is already planned, or declared
    /// as an output.
    fn isCovered(scan: *const Scan, path: []const u8) bool {
        if (scan.request.isOutput(path)) return true;
        outer: for (scan.roots.items) |root| {
            if (!isWithin(path, root)) continue;
            var names = std.mem.tokenizeScalar(u8, path[root.len..], '/');
            while (names.next()) |name| {
                if (isState(name) or std.mem.eql(u8, name, "zig-out")) continue :outer;
            }
            return true;
        }
        return false;
    }

    fn walk(scan: *Scan, directory: []const u8) !void {
        scan.current = directory;
        var dir = try scan.dir.openDir(scan.io, directory, .{ .iterate = true });
        defer dir.close(scan.io);
        // Taken before listing, so a later creation or deletion changes it.
        const is_watched = for (scan.request.watched) |watched| {
            if (std.mem.eql(u8, watched, directory)) break true;
        } else false;
        const stamp: Digest = if (is_watched) @splat(0) else stampOf(&try dir.stat(scan.io));
        try scan.addEntry(.{ .path = directory, .kind = .directory, .stamp = stamp });
        var has_build_script = false;
        var output: ?[]const u8 = null;
        var iterator = dir.iterate();
        while (try iterator.next(scan.io)) |item| {
            if (isState(item.name)) continue;
            const path = try path_ns.join(scan.arena, &.{ directory, item.name });
            if (scan.request.isOutput(path)) continue;
            scan.current = path;
            const kind = if (item.kind != .unknown) item.kind else (try dir.statFile(scan.io, item.name, .{ .follow_symlinks = false })).kind;
            switch (kind) {
                .directory => if (std.mem.eql(u8, item.name, "zig-out")) {
                    output = path;
                } else try scan.pending.append(scan.arena, path),
                .file => {
                    try scan.addEntry(.{ .path = path, .kind = .file });
                    const is_script = std.mem.eql(u8, item.name, "build.zig");
                    if (is_script) has_build_script = true;
                    if (is_script or std.mem.eql(u8, item.name, "build.zig.zon")) try scan.followBuildFile(directory, path, is_script);
                },
                .sym_link => try scan.addLink(dir, item.name, path),
                else => try scan.addEntry(.{ .path = path, .kind = .other }),
            }
        }
        if (output) |path| if (!has_build_script) try scan.pending.append(scan.arena, path);
    }

    fn addLink(scan: *Scan, dir: Dir, name: []const u8, path: []const u8) !void {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const link = try scan.arena.dupe(u8, buffer[0..try dir.readLink(scan.io, name, &buffer)]);
        const stat = dir.statFile(scan.io, name, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => {
                return scan.addEntry(.{ .path = path, .kind = .link, .link = link });
            },
            else => |e| return e,
        };
        if (stat.kind != .directory) {
            const kind: Entry.Kind = if (stat.kind == .file) .file else .other;
            return scan.addEntry(.{ .path = path, .kind = kind, .link = link });
        }
        try scan.addEntry(.{ .path = path, .kind = .link, .link = link });
        const target = try scan.arena.dupe(u8, buffer[0..try dir.realPathFile(scan.io, name, &buffer)]);
        if (!scan.isCovered(target)) try scan.addRoot(target);
    }

    /// Finds what a build script or manifest refers to outside the hashed trees.
    fn followBuildFile(scan: *Scan, directory: []const u8, path: []const u8, is_script: bool) !void {
        const source = try scan.dir.readFileAllocOptions(scan.io, path, scan.arena, .limited(MAX_BUILD_FILE_BYTES), .of(u8), 0);
        // Fetched packages are pinned by hash and can only name system paths.
        const is_fetched = std.mem.find(u8, directory, "/zig-pkg/") != null;
        var tokenizer: std.zig.Tokenizer = .init(source);
        var is_path_field = false;
        var previous: std.zig.Token.Tag = .invalid;
        while (true) {
            const token = tokenizer.next();
            const text = source[token.loc.start..token.loc.end];
            switch (token.tag) {
                .eof => return,
                .identifier => is_path_field = previous == .period and
                    (std.mem.eql(u8, text, "path") or std.mem.eql(u8, text, "@\"path\"")),
                .equal => {},
                .string_literal => {
                    const literal = std.zig.string_literal.parseAlloc(scan.arena, text) catch |err| switch (err) {
                        error.OutOfMemory => |e| return e,
                        error.InvalidLiteral => continue,
                    };
                    if (!is_script) {
                        if (!is_path_field) continue;
                        const target = try path_ns.resolveAlloc(scan.arena, &.{ directory, literal });
                        if (!scan.isCovered(target)) try scan.addRoot(target);
                        // A build directory named here may be written or read, so it
                        // has to be declared as one or the other.
                    } else if (!is_fetched) try scan.checkArgumentAt(directory, literal, path);
                },
                else => is_path_field = false,
            }
            previous = token.tag;
        }
    }

    /// Looks for paths in an argument: all of it, its parts, as in `--dep=../x`
    /// or `-I/usr/include`, and the words of the shell command that it may be, as
    /// in `sh -c "cd ../x && cat '../a b'"`. A path can contain any separator, so
    /// longer readings are checked before the parts they fall into.
    fn checkArgument(scan: *Scan, argument: []const u8) !void {
        return scan.checkArgumentAt(scan.request.cwd, argument, "the command");
    }

    fn checkArgumentAt(scan: *Scan, base: []const u8, argument: []const u8, origin: []const u8) !void {
        var words: std.ArrayList([]const u8) = .empty;
        try words.append(scan.arena, argument);
        var first: usize = 0;
        for (0..MAX_QUOTING) |_| {
            const last = words.items.len;
            if (first == last) return;
            for (first..last) |i| {
                const word = words.items[i];
                try scan.checkPartAt(base, word, origin);
                if (std.mem.findScalar(u8, word, '=')) |at| try scan.checkPartAt(base, word[at + 1 ..], origin);
                for ([_][]const u8{ "=:,;", " \t\n=:,;'\"()&|<>" }) |separators| {
                    var parts = std.mem.tokenizeAny(u8, word, separators);
                    while (parts.next()) |part| try scan.checkPartAt(base, part, origin);
                }
                try scan.unquote(word, &words);
            }
            first = last;
        }
        if (first < words.items.len) return scan.refuse("an argument has more than {d} levels of quoting", .{MAX_QUOTING});
    }

    /// Appends the shell words of `text` that contain quotes or escapes, without
    /// them. The others are found by splitting alone.
    fn unquote(scan: *Scan, text: []const u8, words: *std.ArrayList([]const u8)) !void {
        if (std.mem.findAny(u8, text, "'\"\\") == null) return;
        var word: std.ArrayList(u8) = .empty;
        var is_quoted = false;
        var quote: u8 = 0;
        var i: usize = 0;
        while (i <= text.len) : (i += 1) {
            const byte = if (i < text.len) text[i] else 0;
            const next = if (i + 1 < text.len) text[i + 1] else 0;
            const is_end = i == text.len or (quote == 0 and std.mem.findScalar(u8, " \t\n;&|<>()", byte) != null);
            if (is_end) {
                if (is_quoted and word.items.len > 0) {
                    if (words.items.len == MAX_WORDS) return scan.refuse("an argument has more than {d} quoted words", .{MAX_WORDS});
                    try words.append(scan.arena, try word.toOwnedSlice(scan.arena));
                }
                word.clearRetainingCapacity();
                is_quoted = false;
            } else if (byte == '\\' and next != 0 and (quote == 0 or (quote == '"' and std.mem.findScalar(u8, "$`\"\\\n", next) != null))) {
                is_quoted = true;
                i += 1;
                if (next != '\n') try word.append(scan.arena, next);
            } else if (byte == quote or (quote == 0 and (byte == '\'' or byte == '"'))) {
                is_quoted = true;
                quote = if (quote == 0) byte else 0;
            } else try word.append(scan.arena, byte);
        }
    }

    fn checkPartAt(scan: *Scan, base: []const u8, part: []const u8, origin: []const u8) !void {
        try scan.checkPath(base, part, origin);
        if (part.len < 2 or part[0] != '-') return;
        // `-I/usr/include` and `-Izig-out/include`
        if (std.mem.findAny(u8, part, "/.")) |start| try scan.checkPath(base, part[start..], origin);
        if (part[1] != '-') try scan.checkPath(base, part[2..], origin);
    }

    /// Refuses an existing path that no walk hashes.
    fn checkPath(scan: *Scan, base: []const u8, text: []const u8, origin: []const u8) !void {
        if (text.len == 0 or text.len > Dir.max_path_bytes or std.mem.findScalar(u8, text, 0) != null) return;
        const path = try path_ns.resolveAlloc(scan.arena, &.{ base, text });
        // A lone `/` is a separator, not an input.
        if (path.len == 1 or scan.isCovered(path)) return;
        scan.current = path;
        const stat = scan.dir.statFile(scan.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.NameTooLong, error.BadPathName => {
                try scan.checkPattern(base, text, origin);
                return scan.addMissing(path);
            },
            else => |e| return e,
        };
        switch (stat.kind) {
            .file, .directory => return scan.refuse("{s} refers to {s}; pass it as --input or --output", .{ origin, path }),
            else => {},
        }
    }

    /// Refuses a pattern, such as `../*.txt` or the format string `../{s}`, when
    /// what it stands for is only known at run time and may exist.
    fn checkPattern(scan: *Scan, base: []const u8, text: []const u8, origin: []const u8) !void {
        const end = std.mem.findAny(u8, text, "*?[{$") orelse return;
        const slash = std.mem.findScalarLast(u8, text[0..end], '/') orelse return;
        const directory = try path_ns.resolveAlloc(scan.arena, &.{ base, text[0 .. slash + 1] });
        if (directory.len == 1 or scan.isCovered(directory)) return;
        scan.dir.access(scan.io, directory, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NameTooLong, error.BadPathName => return,
            else => |e| return e,
        };
        return scan.refuse("{s} refers to files in {s}; pass it as --input or --output", .{ origin, directory });
    }

    fn hashFiles(scan: *Scan) !void {
        const entries = scan.entries.items;
        const cpu_bound = @min(MAX_WORKERS, entries.len / 32 + 1);
        var next: std.atomic.Value(usize) = .init(0);
        var group: Io.Group = .init;
        defer group.cancel(scan.io);
        for (0..cpu_bound) |_| group.async(scan.io, hashNext, .{ scan.io, scan.dir, entries, &next });
        try group.await(scan.io);
        for (entries) |entry| if (entry.failure) |err| {
            scan.current = entry.path;
            return err;
        };
    }

    fn combine(scan: *const Scan) !Fingerprint {
        const request = scan.request;
        var key: Blake3 = .init(.{});
        var stamp: Blake3 = .init(.{});
        hashField(&key, digest_layout);
        hashField(&key, request.root);
        hashField(&key, request.cwd);
        hashList(&key, request.argv);
        hashList(&key, request.outputs);

        const names = try scan.arena.dupe([]const u8, request.environ.keys());
        std.mem.sort([]const u8, names, {}, lessThanText);
        hashCount(&key, names.len);
        for (names) |name| {
            hashField(&key, name);
            hashField(&key, request.environ.get(name).?);
        }
        hashCount(&key, request.tools.len);
        for (request.tools) |tool| {
            hashField(&key, tool);
            const stat = try scan.dir.statFile(scan.io, tool, .{});
            hashField(&key, &stampOf(&stat));
        }

        var previous: []const u8 = "";
        var file_count: usize = 0;
        for (scan.entries.items) |*entry| {
            // Trees overlap when an example depends on the package around it.
            if (std.mem.eql(u8, entry.path, previous)) continue;
            previous = entry.path;
            file_count += @intFromBool(entry.kind == .file);
            hashField(&key, entry.path);
            hashField(&key, @tagName(entry.kind));
            hashField(&key, entry.link);
            key.update(&entry.digest);
            stamp.update(&entry.stamp);
        }
        var result: Fingerprint = .{ .key = undefined, .stamp = undefined, .file_count = file_count };
        key.final(&result.key);
        stamp.final(&result.stamp);
        return result;
    }
};

fn hashNext(io: Io, dir: Dir, entries: []Entry, next: *std.atomic.Value(usize)) void {
    while (true) {
        const index = next.fetchAdd(1, .monotonic);
        if (index >= entries.len) return;
        const entry = &entries[index];
        if (entry.kind == .file) hashFile(io, dir, entry) catch |err| {
            entry.failure = err;
        };
    }
}

fn hashFile(io: Io, dir: Dir, entry: *Entry) !void {
    var file = try dir.openFile(io, entry.path, .{});
    defer file.close(io);
    // Taken before reading, so a later write changes it.
    const stat = try file.stat(io);
    entry.stamp = stampOf(&stat);
    var hasher: Blake3 = .init(.{});
    hashField(&hasher, std.mem.asBytes(&stat.permissions));
    var reader = file.reader(io, &.{});
    var buffer: [READ_BUFFER_BYTES]u8 = undefined;
    while (true) {
        const len = reader.interface.readSliceShort(&buffer) catch return reader.err.?;
        hasher.update(buffer[0..len]);
        if (len < buffer.len) break;
    }
    hasher.final(&entry.digest);
}

fn stampOf(stat: *const File.Stat) Digest {
    var hasher: Blake3 = .init(.{});
    hashField(&hasher, std.mem.asBytes(&stat.inode));
    hashCount(&hasher, stat.size);
    for ([_]Io.Timestamp{ stat.mtime, stat.ctime }) |time| hashField(&hasher, std.mem.asBytes(&time.nanoseconds));
    var digest: Digest = undefined;
    hasher.final(&digest);
    return digest;
}

fn hashCount(hasher: *Blake3, count: u64) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, count, .little);
    hasher.update(&bytes);
}

/// Length-prefixed, so adjacent fields cannot be confused.
fn hashField(hasher: *Blake3, bytes: []const u8) void {
    hashCount(hasher, bytes.len);
    hasher.update(bytes);
}

fn hashList(hasher: *Blake3, items: []const []const u8) void {
    hashCount(hasher, items.len);
    for (items) |item| hashField(hasher, item);
}

fn lessThanText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn isState(name: []const u8) bool {
    for (state_directories) |state| if (std.mem.eql(u8, name, state)) return true;
    return false;
}

fn isWithin(path: []const u8, directory: []const u8) bool {
    if (!std.mem.startsWith(u8, path, directory)) return false;
    return path.len == directory.len or path[directory.len] == '/' or std.mem.endsWith(u8, directory, "/");
}

/// The recorded passes of one project. Each is a file named by its digest, so
/// concurrent runs cannot overwrite each other's results.
pub const Store = struct {
    arena: Allocator,
    io: Io,
    dir: Dir,
    root: []const u8,
    fallback_root: ?[]const u8 = null,

    fn recordPath(store: *const Store, key: *const Digest) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(store.arena, "{s}/" ++ record_directory ++ "/{x}", .{ store.root, key });
    }

    fn invalidatedPath(store: *const Store, key: *const Digest) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(store.arena, "{s}/" ++ invalidated_directory ++ "/{x}", .{ store.root, key });
    }

    fn fallbackInvalidatedPath(store: *const Store, key: *const Digest) Allocator.Error!?[]const u8 {
        const base = store.fallback_root orelse return null;
        return try std.fmt.allocPrint(store.arena, "{s}/{x}", .{ base, key });
    }

    fn recordText(key: *const Digest) [record_header.len + 2 * key.len + 1]u8 {
        return (record_header ++ std.fmt.bytesToHex(key.*, .lower) ++ "\n").*;
    }

    fn hasMarker(store: *const Store, path: []const u8) !bool {
        store.dir.access(store.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return true;
    }

    pub fn isInvalidated(store: *const Store, key: *const Digest) !bool {
        if (try store.hasMarker(try store.invalidatedPath(key))) return true;
        if (try store.fallbackInvalidatedPath(key)) |fallback| {
            if (try store.hasMarker(fallback)) return true;
        }
        return false;
    }

    fn writeMarker(store: *const Store, path: []const u8, key: *const Digest) !void {
        try store.dir.createDirPath(store.io, path_ns.dirname(path).?);
        var atomic = try store.dir.createFileAtomic(store.io, path, .{ .replace = true });
        defer atomic.deinit(store.io);
        try atomic.file.writeStreamingAll(store.io, &recordText(key));
        try atomic.replace(store.io);
    }

    pub fn markInvalidated(store: *const Store, key: *const Digest) !void {
        store.writeMarker(try store.invalidatedPath(key), key) catch |primary_err| {
            const fallback = (try store.fallbackInvalidatedPath(key)) orelse return primary_err;
            try store.writeMarker(fallback, key);
        };
    }

    fn clearInvalidated(store: *const Store, key: *const Digest) Allocator.Error!void {
        store.dir.deleteFile(store.io, try store.invalidatedPath(key)) catch {};
        if (try store.fallbackInvalidatedPath(key)) |fallback| {
            store.dir.deleteFile(store.io, fallback) catch {};
        }
    }

    /// A missing or damaged record is not a pass. Any error but `OutOfMemory` and
    /// `Canceled` means that the storage is unavailable.
    pub fn contains(store: *const Store, key: *const Digest) !bool {
        if (try store.isInvalidated(key)) return false;
        const expected = recordText(key);
        var buffer: [expected.len + 1]u8 = undefined;
        const found = store.dir.readFile(store.io, try store.recordPath(key), &buffer) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return std.mem.eql(u8, found, &expected);
    }

    pub fn put(store: *const Store, key: *const Digest) !void {
        const path = try store.recordPath(key);
        try store.dir.createDirPath(store.io, path_ns.dirname(path).?);
        try store.makeRoom(path_ns.dirname(path).?);
        var atomic = try store.dir.createFileAtomic(store.io, path, .{ .replace = true });
        defer atomic.deinit(store.io);
        try atomic.file.writeStreamingAll(store.io, &recordText(key));
        try atomic.replace(store.io);
        try store.clearInvalidated(key);
    }

    pub fn remove(store: *const Store, key: *const Digest) !void {
        store.dir.deleteFile(store.io, try store.recordPath(key)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
        try store.clearInvalidated(key);
    }

    fn makeRoom(store: *const Store, path: []const u8) !void {
        var dir = try store.dir.openDir(store.io, path, .{ .iterate = true });
        defer dir.close(store.io);
        var names: [MAX_RECORDS][]const u8 = undefined;
        var count: usize = 0;
        var iterator = dir.iterate();
        while (count < names.len) {
            const item = try iterator.next(store.io) orelse return;
            if (item.name.len != 2 * Blake3.digest_length) continue;
            names[count] = try store.arena.dupe(u8, item.name);
            count += 1;
        }
        for (names) |name| dir.deleteFile(store.io, name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }
};

const testing = std.testing;

const TestTree = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    environ: Environ.Map,
    root: []const u8 = "",
    outside: []const u8 = "",

    fn init(tree: *TestTree) !void {
        tree.* = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .environ = .init(testing.allocator) };
        try tree.write("p/build.zig", "// build\n");
        try tree.write("p/build.zig.zon", ".{ .paths = .{\"src\"} }\n");
        try tree.write("p/src/a.zig", "const a = 1;\n");
        try tree.write("p/src/b.zig", "const b = 1;\n");
        try tree.write("p/src/golden.txt", "one\n");
        try tree.write("o/lib.zig", "const o = 1;\n");
        try tree.write("tool", "tool\n");
        try tree.environ.put("MODE", "x");
        tree.root = try tree.tmp.dir.realPathFileAlloc(testing.io, "p", tree.arena.allocator());
        tree.outside = path_ns.dirname(tree.root).?;
    }

    fn deinit(tree: *TestTree) void {
        tree.environ.deinit();
        tree.arena.deinit();
        tree.tmp.cleanup();
    }

    fn write(tree: *TestTree, path: []const u8, data: []const u8) !void {
        if (path_ns.dirname(path)) |parent| try tree.tmp.dir.createDirPath(testing.io, parent);
        try tree.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn request(tree: *TestTree) !Request {
        const tools = try tree.arena.allocator().alloc([]const u8, 1);
        tools[0] = try path_ns.join(tree.arena.allocator(), &.{ tree.outside, "tool" });
        return .{ .root = tree.root, .cwd = tree.root, .argv = &.{ "zig", "build", "test" }, .environ = &tree.environ, .tools = tools };
    }

    fn print(tree: *TestTree, wanted: Request) !Fingerprint {
        var problem: []const u8 = "";
        errdefer std.debug.print("problem: {s}\n", .{problem});
        return fingerprint(tree.arena.allocator(), testing.io, tree.tmp.dir, &wanted, &problem);
    }

    fn expectRefused(tree: *TestTree, wanted: Request, part: []const u8) !void {
        var problem: []const u8 = "";
        const result = fingerprint(tree.arena.allocator(), testing.io, tree.tmp.dir, &wanted, &problem);
        try testing.expectError(error.Uncacheable, result);
        try testing.expect(std.mem.find(u8, problem, part) != null);
    }
};

test "every source, build, and data change alters the key, and undoing it restores the key" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const base = (try tree.print(try tree.request())).key;
    const Edit = struct { []const u8, []const u8, []const u8 };
    for ([_]Edit{
        .{ "p/src/a.zig", "const a = 2;\n", "const a = 1;\n" },
        .{ "p/src/b.zig", "", "const b = 1;\n" },
        .{ "p/build.zig", "// built\n", "// build\n" },
        .{ "p/build.zig.zon", ".{ .paths = .{\"srk\"} }\n", ".{ .paths = .{\"src\"} }\n" },
        .{ "p/src/golden.txt", "two\n", "one\n" },
    }) |edit| {
        try tree.write(edit[0], edit[1]);
        try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
        try tree.write(edit[0], edit[2]);
        try testing.expectEqual(base, (try tree.print(try tree.request())).key);
    }

    // Moving bytes between files, and adding or removing a file.
    try tree.write("p/src/a.zig", "const b = 1;\n");
    try tree.write("p/src/b.zig", "const a = 1;\n");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
    try tree.write("p/src/a.zig", "const a = 1;\n");
    try tree.write("p/src/b.zig", "const b = 1;\n");
    try tree.write("p/src/new.h", "");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
    try tree.tmp.dir.deleteFile(testing.io, "p/src/new.h");
    try testing.expectEqual(base, (try tree.print(try tree.request())).key);
    try tree.tmp.dir.deleteFile(testing.io, "p/src/golden.txt");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
}

test "an edit that keeps size and times alters the key" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const before = try tree.print(try tree.request());
    const stat = try tree.tmp.dir.statFile(testing.io, "p/src/a.zig", .{});
    try tree.write("p/src/a.zig", "const a = 9;\n");
    try tree.tmp.dir.setTimestamps(testing.io, "p/src/a.zig", .{ .modify_timestamp = .init(stat.mtime) });
    try testing.expectEqual(stat.mtime, (try tree.tmp.dir.statFile(testing.io, "p/src/a.zig", .{})).mtime);
    try testing.expect(!std.mem.eql(u8, &before.key, &(try tree.print(try tree.request())).key));
}

test "an edit that was undone keeps the key but alters the stamp" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const before = try tree.print(try tree.request());
    try testing.expectEqual(before, try tree.print(try tree.request()));
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try tree.write("p/src/a.zig", "const a = 2;\n");
    try tree.write("p/src/a.zig", "const a = 1;\n");
    const after = try tree.print(try tree.request());
    try testing.expectEqual(before.key, after.key);
    try testing.expect(!std.mem.eql(u8, &before.stamp, &after.stamp));
}

test "flags, environment, directory, and tools alter the key" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const base = (try tree.print(try tree.request())).key;
    for ([_][]const []const u8{
        &.{ "zig", "build", "test", "-Doptimize=ReleaseSafe" },
        &.{ "zig", "build", "test", "-Dtarget=aarch64-linux" },
        &.{ "zig", "build", "testx" },
        &.{ "zig", "build", "te", "st" },
        &.{ "zig", "test", "build" },
    }) |argv| {
        var changed = try tree.request();
        changed.argv = argv;
        try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(changed)).key));
    }
    var moved = try tree.request();
    moved.cwd = try path_ns.join(tree.arena.allocator(), &.{ tree.root, "src" });
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(moved)).key));

    try tree.environ.put("MODE", "y");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
    try tree.environ.put("MODE", "x");
    try tree.environ.put("MORE", "");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
    _ = tree.environ.swapRemove("MORE");
    try testing.expectEqual(base, (try tree.print(try tree.request())).key);
    try tree.write("tool", "tool v2\n");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
}

test "path dependencies and linked directories are followed out of the tree" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.write("p/build.zig.zon", ".{ .dependencies = .{ .o = .{ .path = \"../o\" } } }\n");
    try tree.write("o/build.zig.zon", ".{ .dependencies = .{ .q = .{ .@\"path\" = \"../q\" }, .p = .{ .path = \"../p\" } } }\n");
    try tree.write("q/q.zig", "const q = 1;\n");
    try tree.write("linked/l.zig", "const l = 1;\n");
    try tree.tmp.dir.symLink(testing.io, "../linked", "p/link", .{ .is_directory = true });
    const base = (try tree.print(try tree.request())).key;
    for ([_][2][]const u8{
        .{ "o/lib.zig", "const o = 1;\n" },
        .{ "q/q.zig", "const q = 1;\n" },
        .{ "linked/l.zig", "const l = 1;\n" },
    }) |file| {
        try tree.write(file[0], "changed\n");
        try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
        try tree.write(file[0], file[1]);
        try testing.expectEqual(base, (try tree.print(try tree.request())).key);
    }
}

test "an example can depend on the package around it" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.write("p/examples/demo/build.zig", "");
    try tree.write("p/examples/demo/build.zig.zon", ".{ .dependencies = .{ .p = .{ .path = \"../..\" } } }\n");
    var wanted = try tree.request();
    wanted.root = try path_ns.join(tree.arena.allocator(), &.{ tree.root, "examples/demo" });
    wanted.cwd = wanted.root;
    const base = try tree.print(wanted);
    // Both files of the example are counted once.
    try testing.expectEqual(7, base.file_count);
    try tree.write("p/src/a.zig", "const a = 2;\n");
    try testing.expect(!std.mem.eql(u8, &base.key, &(try tree.print(wanted)).key));
}

test "paths that no walk hashes are refused until they are declared" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const arena = tree.arena.allocator();
    const library = try path_ns.join(arena, &.{ tree.outside, "o" });
    try tree.write("p/.zig-cache/bin", "stale\n");
    for ([_][]const u8{
        "--dep=../o",
        try std.fmt.allocPrint(arena, "-I{s}", .{library}),
        "cd ../o && make",
        "--runner=.zig-cache/bin",
    }) |argument| {
        var wanted = try tree.request();
        const argv = try arena.dupe([]const u8, &.{ "zig", argument });
        wanted.argv = argv;
        try tree.expectRefused(wanted, "the command refers to ");
    }
    var declared = try tree.request();
    declared.argv = &.{ "zig", "--dep=../o" };
    declared.inputs = &.{library};
    const base = (try tree.print(declared)).key;
    try tree.write("o/lib.zig", "const o = 2;\n");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(declared)).key));

    // An output is excluded, wherever it is.
    declared.inputs = &.{};
    declared.outputs = &.{library};
    const with_output = (try tree.print(declared)).key;
    try tree.write("o/lib.zig", "const o = 3;\n");
    try testing.expectEqual(with_output, (try tree.print(declared)).key);

    try tree.write("p/build.zig", "const x = b.pathJoin(&.{ \"../o\", \"lib.zig\" });\n");
    try tree.expectRefused(try tree.request(), "build.zig refers to ");
}

test "build state is not an input, but a source directory called zig-out is" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const base = (try tree.print(try tree.request())).key;
    for ([_][]const u8{ "p/.zig-cache/o/x", "p/zig-out/bin/x", "p/.git/HEAD", "p/src/.zig-cache/x" }) |path| {
        try tree.write(path, "x");
    }
    try testing.expectEqual(base, (try tree.print(try tree.request())).key);
    try tree.write("p/src/zig-out/x.zig", "x");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(try tree.request())).key));
}

test "records survive only intact, are removed, and are bounded" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const store: Store = .{ .arena = tree.arena.allocator(), .io = testing.io, .dir = tree.tmp.dir, .root = tree.root };
    var key: Digest = @splat(7);
    try testing.expect(!try store.contains(&key));
    try store.put(&key);
    try testing.expect(try store.contains(&key));
    for ([_][]const u8{ "", record_header, "jig test pass v1\n0" }) |damaged| {
        try tree.tmp.dir.writeFile(testing.io, .{ .sub_path = try store.recordPath(&key), .data = damaged });
        try testing.expect(!try store.contains(&key));
    }
    try store.put(&key);
    try store.remove(&key);
    try store.remove(&key);
    try testing.expect(!try store.contains(&key));
    for (0..MAX_RECORDS + 1) |i| {
        std.mem.writeInt(u64, key[0..8], i, .little);
        try store.put(&key);
    }
    try testing.expect(try store.contains(&key));
    std.mem.writeInt(u64, key[0..8], 0, .little);
    try testing.expect(!try store.contains(&key));
}

test "arguments pointing into build.zig.zon path dependencies are accepted after walk" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.write("o/lib.zig", "pub const o = 1;\n");
    try tree.write("p/build.zig.zon", ".{ .dependencies = .{ .o = .{ .path = \"../o\" } } }\n");
    var req = try tree.request();
    req.argv = &.{ "zig", "test", "../o/lib.zig" };
    const base = (try tree.print(req)).key;
    try tree.write("o/lib.zig", "pub const o = 2;\n");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(req)).key));
}

test "build-script option values referencing excluded files are refused unless declared" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    try tree.write("p/.zig-cache/fixture.txt", "good\n");
    try tree.write("p/build.zig", "const arg = \"--file=.zig-cache/fixture.txt\";\n");
    const req = try tree.request();
    try tree.expectRefused(req, "build.zig refers to ");
    var declared = req;
    const fixture = try path_ns.join(tree.arena.allocator(), &.{ tree.root, ".zig-cache/fixture.txt" });
    declared.inputs = &.{fixture};
    const base = (try tree.print(declared)).key;
    try tree.write("p/.zig-cache/fixture.txt", "bad\n");
    try testing.expect(!std.mem.eql(u8, &base, &(try tree.print(declared)).key));
}

test "invalidation marker blocks stale pass records until remove or put succeeds" {
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const fallback = try path_ns.join(tree.arena.allocator(), &.{ tree.outside, "inv" });
    const store: Store = .{
        .arena = tree.arena.allocator(),
        .io = testing.io,
        .dir = tree.tmp.dir,
        .root = tree.root,
        .fallback_root = fallback,
    };
    const key: Digest = @splat(9);
    try store.put(&key);
    try testing.expect(try store.contains(&key));
    try store.markInvalidated(&key);
    try testing.expect(!try store.contains(&key));
    try store.remove(&key);
    try testing.expect(!try store.isInvalidated(&key));
    try store.put(&key);
    try testing.expect(try store.contains(&key));
}

test "inaccessible invalidation marker directory propagates error instead of returning false" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var tree: TestTree = undefined;
    try tree.init();
    defer tree.deinit();
    const store: Store = .{
        .arena = tree.arena.allocator(),
        .io = testing.io,
        .dir = tree.tmp.dir,
        .root = tree.root,
    };
    const key: Digest = @splat(11);
    try store.put(&key);
    try store.markInvalidated(&key);
    var inv_dir = try tree.tmp.dir.openDir(testing.io, "p/" ++ invalidated_directory, .{ .iterate = true });
    defer inv_dir.close(testing.io);
    try inv_dir.setPermissions(testing.io, .fromMode(0o000));
    defer inv_dir.setPermissions(testing.io, .fromMode(0o755)) catch {};
    try testing.expectError(error.AccessDenied, store.isInvalidated(&key));
    try testing.expectError(error.AccessDenied, store.contains(&key));
}
