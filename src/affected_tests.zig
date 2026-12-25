//! Affected-test selection from the module import graph.
//!
//! A `Graph` reads every file a test target can reach through `@import` and
//! `@embedFile`, and gives each target one SHA-256 digest over that set. A
//! target whose digest matches its last recorded pass can be skipped.
//!
//! Named imports only have a meaning inside `build.zig`, so the caller maps
//! them with `addModule` or `addExternal`. A target that reaches an unmapped
//! name, a path outside the root, or a computed `@embedFile` path is always
//! run: a skip must never hide an input that was not hashed.
//!
//! Not tracked: files a test opens at run time, environment variables, and
//! C headers, unless they are passed as modules or inputs.
//!
//! All storage is reserved up front by `Graph.create` and `Cache.init`, and
//! traversal uses worklists instead of recursion.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

pub const MAX_FILES = 4096;
pub const MAX_EDGES = 32 * 1024;
pub const MAX_PATH_BYTES = 512;
pub const MAX_NAME_BYTES = 128;
pub const MAX_TARGETS = 256;
pub const MAX_MODULES = 512;
pub const MAX_INPUTS = 64;
pub const MAX_BUILD_FILES = 8;
pub const MAX_SOURCE_BYTES = 4 * 1024 * 1024;
pub const MAX_CACHE_ENTRIES = 1024;
pub const MAX_CACHE_BYTES = cache_header.len + MAX_CACHE_ENTRIES * (MAX_NAME_BYTES + digest_hex_bytes + 2);

pub const default_cache_path = ".jig-cache/affected-tests.tsv";

pub const Digest = [Sha256.digest_length]u8;
const digest_hex_bytes = Sha256.digest_length * 2;
const cache_header = "affected-tests\tv1\n";

/// Bump when the digest input layout changes, so old passes stop matching.
const digest_layout = "jig affected-tests digest v2";

/// Names supplied by the compiler, which `Salt` covers.
const toolchain_modules = [_][]const u8{ "std", "builtin", "root" };

pub const Error = error{
    TooManyFiles,
    TooManyEdges,
    TooManyModules,
    TooManyTargets,
    TooManyInputs,
    PathTooLong,
    PathOutsideRoot,
    InvalidName,
    DuplicateTarget,
    SourceTooLarge,
    EntryNotFound,
};

pub const NodeKind = enum {
    /// Zig source whose imports are followed.
    source,
    /// Any other file, hashed as bytes.
    data,
    /// A path that names no regular file. Creating it changes the digest.
    missing,
    /// A named import without a mapping.
    unresolved,
    /// A path outside the root, or one that only the compiler can compute.
    untracked,

    fn isHashed(kind: NodeKind) bool {
        return kind != .unresolved and kind != .untracked;
    }
};

const Node = struct {
    kind: NodeKind,
    /// Set on names without a hashed file that prevent a skip.
    needed: bool = false,
    path_len: u16,
    edge_first: u32,
    edge_count: u32,
    digest: Digest,
    path_buf: [MAX_PATH_BYTES]u8,

    fn path(node: *const Node) []const u8 {
        return node.path_buf[0..node.path_len];
    }

    /// The path without the prefix that marks names without a hashed file.
    fn displayName(node: *const Node) []const u8 {
        return node.path()[if (node.kind.isHashed()) 0 else unhashed_prefix_len..];
    }
};

/// Names without a hashed file share the path index. No resolved path starts
/// with `//`, and each kind has its own prefix because the same text can be
/// outside the root for one file and inside it for another.
const untracked_prefix = "//p:";
const unresolved_prefix = "//u:";
const unhashed_prefix_len = unresolved_prefix.len;
comptime {
    assert(untracked_prefix.len == unhashed_prefix_len);
}

/// Listed in place of the name of a computed `@embedFile`.
const computed_embed_name = "@embedFile(computed)";

const Name = struct {
    len: u8,
    buf: [MAX_NAME_BYTES]u8,

    fn init(text: []const u8) Error!Name {
        if (!isValidName(text)) return error.InvalidName;
        var name: Name = .{ .len = @intCast(text.len), .buf = undefined };
        @memcpy(name.buf[0..text.len], text);
        return name;
    }

    fn slice(name: *const Name) []const u8 {
        return name.buf[0..name.len];
    }
};

const Module = struct {
    name: Name,
    /// Null for a module declared external.
    node: ?u32,
};

const Target = struct {
    name: Name,
    node: u32,
};

/// Names appear in the cache file and in command lines, so they are limited to
/// characters that need no escaping in either.
pub fn isValidName(text: []const u8) bool {
    if (text.len == 0 or text.len > MAX_NAME_BYTES) return false;
    if (text[0] == '-') return false;
    for (text) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        else => return false,
    };
    return true;
}

/// Package directories use `-` where Zig module names use `_`.
fn moduleNamesMatch(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const left = if (x == '-') '_' else x;
        const right = if (y == '-') '_' else y;
        if (left != right) return false;
    }
    return true;
}

/// Resolves `relative` against the directory `base` without touching the file
/// system. Both use `/`. The result is relative to the graph root.
pub fn resolvePath(buffer: *[MAX_PATH_BYTES]u8, base: []const u8, relative: []const u8) Error![]const u8 {
    if (relative.len == 0 or std.fs.path.isAbsolute(relative)) return error.PathOutsideRoot;
    var len: usize = 0;
    for ([_][]const u8{ base, relative }) |part| {
        var segments = std.mem.tokenizeScalar(u8, part, '/');
        while (segments.next()) |segment| {
            if (std.mem.eql(u8, segment, ".")) continue;
            if (std.mem.eql(u8, segment, "..")) {
                if (len == 0) return error.PathOutsideRoot;
                len = std.mem.lastIndexOfScalar(u8, buffer[0..len], '/') orelse 0;
                continue;
            }
            const separator: usize = @intFromBool(len != 0);
            if (len + separator + segment.len > buffer.len) return error.PathTooLong;
            if (separator == 1) buffer[len] = '/';
            @memcpy(buffer[len + separator ..][0..segment.len], segment);
            len += separator + segment.len;
        }
    }
    return buffer[0..len];
}

fn parentPath(path: []const u8) []const u8 {
    const end = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[0..end];
}

pub const Reference = struct {
    kind: Kind,
    /// The literal argument. For `embed_computed`, its leading literal, if any.
    text: []const u8,

    pub const Kind = enum { import, embed, embed_computed };
};

/// Yields the `@import` and `@embedFile` calls in Zig source. Working on tokens
/// keeps calls quoted in comments and strings out of the graph.
pub const ReferenceIterator = struct {
    source: [:0]const u8,
    tokenizer: std.zig.Tokenizer,
    literal: [MAX_PATH_BYTES]u8 = undefined,

    pub fn init(source: [:0]const u8) ReferenceIterator {
        return .{ .source = source, .tokenizer = .init(source) };
    }

    /// The returned text is valid until the next call.
    pub fn next(it: *ReferenceIterator) Error!?Reference {
        while (true) {
            const token = it.tokenizer.next();
            if (token.tag == .eof) return null;
            if (token.tag != .builtin) continue;
            const name = it.source[token.loc.start..token.loc.end];
            const is_import = std.mem.eql(u8, name, "@import");
            if (!is_import and !std.mem.eql(u8, name, "@embedFile")) continue;

            // Look ahead on a copy: the argument may contain another call.
            var ahead = it.tokenizer;
            if (ahead.next().tag != .l_paren) continue;
            const argument = ahead.next();
            if (argument.tag != .string_literal) {
                if (is_import) continue; // Not valid Zig.
                return .{ .kind = .embed_computed, .text = "" };
            }
            const text = try it.parseLiteral(it.source[argument.loc.start..argument.loc.end]) orelse continue;
            const end = ahead.next().tag;
            if (is_import) return .{ .kind = .import, .text = text };
            const whole = end == .r_paren or end == .comma;
            return .{ .kind = if (whole) .embed else .embed_computed, .text = text };
        }
    }

    fn parseLiteral(it: *ReferenceIterator, quoted: []const u8) Error!?[]const u8 {
        var writer: Writer = .fixed(&it.literal);
        const result = std.zig.string_literal.parseWrite(&writer, quoted) catch return error.PathTooLong;
        return switch (result) {
            .success => writer.buffered(),
            .failure => null,
        };
    }
};

/// Settings outside the source files that also decide whether a pass counts.
pub const Salt = struct {
    /// Identifies the compiler that runs the tests. A version is not enough,
    /// because a patched compiler can report that of the original.
    compiler: []const u8,
    platform: []const u8 = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag),
    optimize: []const u8 = "",
    command: []const u8 = "",
};

pub const Graph = struct {
    gpa: Allocator,
    io: Io,
    root: Dir,

    nodes: []Node,
    node_count: u32 = 0,
    /// Edge targets. Each node owns one contiguous range.
    edges: []u32,
    edge_count: u32 = 0,
    /// Nodes before this index have been read.
    loaded_count: u32 = 0,
    index: std.StringHashMapUnmanaged(u32) = .empty,

    modules: []Module,
    module_count: u32 = 0,
    targets: []Target,
    target_count: u32 = 0,
    inputs: [MAX_INPUTS]u32 = undefined,
    input_count: u32 = 0,
    build_files: [MAX_BUILD_FILES]u32 = undefined,
    build_file_count: u32 = 0,

    source: []u8,
    order: []u32,
    seen: []bool,
    /// The path being handled when a call failed, for error messages.
    failed_buf: [MAX_PATH_BYTES]u8 = undefined,
    failed_len: usize = 0,

    /// `root` must stay open for the lifetime of the graph.
    pub fn create(gpa: Allocator, io: Io, root: Dir) Allocator.Error!Graph {
        const nodes = try gpa.alloc(Node, MAX_FILES);
        errdefer gpa.free(nodes);
        const edges = try gpa.alloc(u32, MAX_EDGES);
        errdefer gpa.free(edges);
        const modules = try gpa.alloc(Module, MAX_MODULES);
        errdefer gpa.free(modules);
        const targets = try gpa.alloc(Target, MAX_TARGETS);
        errdefer gpa.free(targets);
        const source = try gpa.alloc(u8, MAX_SOURCE_BYTES + 1);
        errdefer gpa.free(source);
        const order = try gpa.alloc(u32, MAX_FILES);
        errdefer gpa.free(order);
        const seen = try gpa.alloc(bool, MAX_FILES);
        errdefer gpa.free(seen);
        var index: std.StringHashMapUnmanaged(u32) = .empty;
        try index.ensureTotalCapacity(gpa, MAX_FILES);
        return .{
            .gpa = gpa,
            .io = io,
            .root = root,
            .nodes = nodes,
            .edges = edges,
            .modules = modules,
            .targets = targets,
            .source = source,
            .order = order,
            .seen = seen,
            .index = index,
        };
    }

    pub fn destroy(graph: *Graph) void {
        const gpa = graph.gpa;
        graph.index.deinit(gpa);
        gpa.free(graph.seen);
        gpa.free(graph.order);
        gpa.free(graph.source);
        gpa.free(graph.targets);
        gpa.free(graph.modules);
        gpa.free(graph.edges);
        gpa.free(graph.nodes);
        graph.* = undefined;
    }

    pub fn failedPath(graph: *const Graph) []const u8 {
        return graph.failed_buf[0..graph.failed_len];
    }

    fn noteFailure(graph: *Graph, path: []const u8) void {
        graph.failed_len = @min(path.len, graph.failed_buf.len);
        @memmove(graph.failed_buf[0..graph.failed_len], path[0..graph.failed_len]);
    }

    /// Adds a test target. Its name also resolves named imports.
    pub fn addTarget(graph: *Graph, name: []const u8, entry: []const u8) !void {
        assert(graph.loaded_count == 0);
        // Checked first: a directory without an entry file is not a package,
        // so its name does not have to be valid or unique.
        try graph.checkEntry(entry);
        errdefer graph.noteFailure(name);
        const stored: Name = try .init(name);
        for (graph.targets[0..graph.target_count]) |*target| {
            if (std.mem.eql(u8, target.name.slice(), name)) return error.DuplicateTarget;
        }
        if (graph.target_count == graph.targets.len) return error.TooManyTargets;
        const node = try graph.addExistingFile(entry);
        graph.targets[graph.target_count] = .{ .name = stored, .node = node };
        graph.target_count += 1;
        try graph.addModule(name, entry);
    }

    /// Maps the named import `name` to a file. Several files may share a name:
    /// an import then depends on all of them.
    pub fn addModule(graph: *Graph, name: []const u8, path: []const u8) !void {
        assert(graph.loaded_count == 0);
        const node = try graph.addExistingFile(path);
        for (graph.modules[0..graph.module_count]) |*module| {
            if (module.node == node and std.mem.eql(u8, module.name.slice(), name)) return;
        }
        try graph.appendModule(name, node);
    }

    /// Declares that `name` is covered elsewhere: generated from `build.zig`,
    /// or fetched at a hash pinned in `build.zig.zon`.
    pub fn addExternal(graph: *Graph, name: []const u8) !void {
        assert(graph.loaded_count == 0);
        try graph.appendModule(name, null);
    }

    fn appendModule(graph: *Graph, name: []const u8, node: ?u32) !void {
        errdefer graph.noteFailure(name);
        if (graph.module_count == graph.modules.len) return error.TooManyModules;
        graph.modules[graph.module_count] = .{ .name = try .init(name), .node = node };
        graph.module_count += 1;
    }

    /// Adds a file that every target depends on. Files it imports by path are
    /// included, and an unresolved import in any of them prevents every skip.
    pub fn addInput(graph: *Graph, path: []const u8) !void {
        assert(graph.loaded_count == 0);
        if (graph.input_count == graph.inputs.len) return error.TooManyInputs;
        graph.inputs[graph.input_count] = try graph.addExistingFile(path);
        graph.input_count += 1;
    }

    /// Like `addInput`, for `build.zig` and `build.zig.zon`. Names imported by
    /// these are dependencies pinned in `build.zig.zon`, so they need no mapping.
    pub fn addBuildFile(graph: *Graph, path: []const u8) !void {
        assert(graph.loaded_count == 0);
        if (graph.build_file_count == graph.build_files.len) return error.TooManyInputs;
        graph.build_files[graph.build_file_count] = try graph.addExistingFile(path);
        graph.build_file_count += 1;
    }

    pub fn sortTargets(graph: *Graph) void {
        std.sort.heap(Target, graph.targets[0..graph.target_count], {}, struct {
            fn lessThan(_: void, a: Target, b: Target) bool {
                return std.mem.lessThan(u8, a.name.slice(), b.name.slice());
            }
        }.lessThan);
    }

    fn addExistingFile(graph: *Graph, path: []const u8) !u32 {
        errdefer graph.noteFailure(path);
        var buffer: [MAX_PATH_BYTES]u8 = undefined;
        const resolved = try resolvePath(&buffer, "", path);
        if (!try graph.isFile(resolved)) return error.EntryNotFound;
        return graph.addPath(resolved);
    }

    fn checkEntry(graph: *Graph, path: []const u8) !void {
        errdefer graph.noteFailure(path);
        var buffer: [MAX_PATH_BYTES]u8 = undefined;
        if (!try graph.isFile(try resolvePath(&buffer, "", path))) return error.EntryNotFound;
    }

    fn isFile(graph: *Graph, path: []const u8) !bool {
        if (path.len == 0) return false;
        const stat = graph.root.statFile(graph.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return false,
            else => |e| return e,
        };
        return stat.kind != .directory;
    }

    fn addPath(graph: *Graph, path: []const u8) Error!u32 {
        const kind: NodeKind = if (std.mem.endsWith(u8, path, ".zig")) .source else .data;
        return graph.addNode(kind, "", path);
    }

    fn addUnresolved(graph: *Graph, name: []const u8) Error!u32 {
        return graph.addNode(.unresolved, unresolved_prefix, name);
    }

    fn addUntracked(graph: *Graph, name: []const u8) Error!u32 {
        return graph.addNode(.untracked, untracked_prefix, name);
    }

    fn addNode(graph: *Graph, kind: NodeKind, prefix: []const u8, text: []const u8) Error!u32 {
        const len = prefix.len + text.len;
        if (len > MAX_PATH_BYTES) return error.PathTooLong;
        var key: [MAX_PATH_BYTES]u8 = undefined;
        @memcpy(key[0..prefix.len], prefix);
        @memcpy(key[prefix.len..len], text);
        if (graph.index.get(key[0..len])) |found| return found;
        if (graph.node_count == graph.nodes.len) return error.TooManyFiles;
        const id = graph.node_count;
        const node = &graph.nodes[id];
        node.* = .{
            .kind = kind,
            .path_len = @intCast(len),
            .edge_first = 0,
            .edge_count = 0,
            .digest = @splat(0),
            .path_buf = key,
        };
        graph.index.putAssumeCapacityNoClobber(node.path(), id);
        graph.node_count += 1;
        return id;
    }

    /// Reads every reachable file. Nodes found on the way join the end of the
    /// node list, which doubles as the worklist, so import cycles terminate.
    pub fn load(graph: *Graph) !void {
        while (graph.loaded_count < graph.node_count) : (graph.loaded_count += 1) {
            const node = &graph.nodes[graph.loaded_count];
            errdefer graph.noteFailure(node.path());
            node.edge_first = graph.edge_count;
            switch (node.kind) {
                .source => try graph.loadSource(node),
                .data => try graph.loadData(node),
                .missing, .unresolved, .untracked => {},
            }
            node.edge_count = graph.edge_count - node.edge_first;
        }
    }

    fn loadSource(graph: *Graph, node: *Node) !void {
        const bytes = graph.root.readFile(graph.io, node.path(), graph.source) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => {
                node.kind = .missing;
                return;
            },
            else => |e| return e,
        };
        if (bytes.len > MAX_SOURCE_BYTES) return error.SourceTooLarge;
        Sha256.hash(bytes, &node.digest, .{});
        graph.source[bytes.len] = 0;
        const directory = parentPath(node.path());
        var references: ReferenceIterator = .init(graph.source[0..bytes.len :0]);
        while (try references.next()) |reference| switch (reference.kind) {
            .import => try graph.addImport(directory, reference.text),
            .embed => try graph.addEmbed(directory, reference.text),
            // A literal prefix proves nothing: the rest may hold `..`.
            .embed_computed => try graph.addEdge(try graph.addUntracked(computed_embed_name)),
        };
    }

    fn loadData(graph: *Graph, node: *Node) !void {
        var file = graph.root.openFile(graph.io, node.path(), .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => {
                node.kind = .missing;
                return;
            },
            else => |e| return e,
        };
        defer file.close(graph.io);
        var reader = file.reader(graph.io, &.{});
        var hasher: Sha256 = .init(.{});
        while (true) {
            const count = reader.interface.readSliceShort(graph.source) catch |err| switch (err) {
                error.ReadFailed => switch (reader.err.?) {
                    error.IsDir => {
                        node.kind = .missing;
                        return;
                    },
                    else => |e| return e,
                },
            };
            hasher.update(graph.source[0..count]);
            if (count < graph.source.len) break;
        }
        hasher.final(&node.digest);
    }

    fn addEdge(graph: *Graph, to: u32) Error!void {
        if (graph.edge_count == graph.edges.len) return error.TooManyEdges;
        graph.edges[graph.edge_count] = to;
        graph.edge_count += 1;
    }

    /// Adds an edge for every mapping of `name`. False when there is none.
    fn addNamedEdges(graph: *Graph, name: []const u8) Error!bool {
        var found = false;
        for (graph.modules[0..graph.module_count]) |*module| {
            if (!moduleNamesMatch(module.name.slice(), name)) continue;
            found = true;
            if (module.node) |node| try graph.addEdge(node);
        }
        return found;
    }

    fn addImport(graph: *Graph, directory: []const u8, text: []const u8) Error!void {
        for (toolchain_modules) |name| {
            if (std.mem.eql(u8, name, text)) return;
        }
        // Mappings apply to every file, but in the compiler a name is only
        // visible to modules that declare it. Where a name could also be a
        // relative path, depend on both, so neither hides a change in the other.
        const named = try graph.addNamedEdges(text);
        const is_path = std.mem.endsWith(u8, text, ".zig") or std.mem.endsWith(u8, text, ".zon");
        if (!is_path) {
            if (!named) try graph.addEdge(try graph.addUnresolved(text));
            return;
        }
        var buffer: [MAX_PATH_BYTES]u8 = undefined;
        const path = resolvePath(&buffer, directory, text) catch |err| switch (err) {
            error.PathOutsideRoot => return graph.addEdge(try graph.addUntracked(text)),
            else => |e| return e,
        };
        try graph.addEdge(try graph.addPath(path));
    }

    /// The relative file comes first. A mapping of the same name is added to it
    /// and never replaces it, see `addImport`.
    fn addEmbed(graph: *Graph, directory: []const u8, text: []const u8) !void {
        var buffer: [MAX_PATH_BYTES]u8 = undefined;
        const path = resolvePath(&buffer, directory, text) catch |err| switch (err) {
            error.PathOutsideRoot => return graph.addEdge(try graph.addUntracked(text)),
            else => |e| return e,
        };
        const is_file = try graph.isFile(path);
        if (is_file) try graph.addEdge(try graph.addPath(path));
        const named = try graph.addNamedEdges(text);
        // A named module and a missing file look the same here.
        if (!is_file and !named) try graph.addEdge(try graph.addUnresolved(text));
    }

    const Reach = struct {
        digest: Digest,
        file_count: u32,
    };

    /// Sorts what `reach` hashes in list order. Node numbers depend on
    /// discovery order, so everything is compared by name and path.
    fn canonicalize(graph: *Graph) void {
        const nodes: []const Node = graph.nodes;
        std.sort.heap(Module, graph.modules[0..graph.module_count], nodes, struct {
            fn lessThan(all: []const Node, a: Module, b: Module) bool {
                return switch (std.mem.order(u8, a.name.slice(), b.name.slice())) {
                    .lt => true,
                    .gt => false,
                    .eq => std.mem.lessThan(u8, modulePath(all, a), modulePath(all, b)),
                };
            }
            fn modulePath(all: []const Node, module: Module) []const u8 {
                return if (module.node) |node| all[node].path() else "";
            }
        }.lessThan);
        std.sort.heap(u32, graph.inputs[0..graph.input_count], nodes, pathLessThan);
        std.sort.heap(u32, graph.build_files[0..graph.build_file_count], nodes, pathLessThan);
    }

    fn pathLessThan(nodes: []const Node, a: u32, b: u32) bool {
        return std.mem.lessThan(u8, nodes[a].path(), nodes[b].path());
    }

    /// Digests everything reachable from `roots`. Files are ordered by path, and
    /// `canonicalize` orders `roots` and the modules, so neither discovery order
    /// nor directory order affects the result.
    fn reach(graph: *Graph, roots: []const u32, seed: *const Digest) Reach {
        assert(graph.loaded_count == graph.node_count);
        const seen = graph.seen[0..graph.node_count];
        @memset(seen, false);
        var count: u32 = 0;
        for (roots) |root| {
            if (seen[root]) continue;
            seen[root] = true;
            graph.order[count] = root;
            count += 1;
        }
        var cursor: u32 = 0;
        while (cursor < count) : (cursor += 1) {
            const node = &graph.nodes[graph.order[cursor]];
            for (graph.edges[node.edge_first..][0..node.edge_count]) |to| {
                if (seen[to]) continue;
                seen[to] = true;
                graph.order[count] = to;
                count += 1;
            }
        }
        const order = graph.order[0..count];
        std.sort.heap(u32, order, @as([]const Node, graph.nodes), pathLessThan);

        var result: Reach = .{ .digest = undefined, .file_count = 0 };
        var hasher: Sha256 = .init(.{});
        hashField(&hasher, digest_layout);
        hasher.update(seed);
        for (roots) |root| hashField(&hasher, graph.nodes[root].path());
        for (order) |id| {
            const node = &graph.nodes[id];
            hashField(&hasher, @tagName(node.kind));
            hashField(&hasher, node.path());
            hasher.update(&node.digest);
            result.file_count += @intFromBool(node.kind.isHashed());
        }
        // Pointing a name at another reachable file changes what is compiled.
        for (graph.modules[0..graph.module_count]) |*module| {
            const node = module.node orelse continue;
            if (!seen[node]) continue;
            hashField(&hasher, module.name.slice());
            hashField(&hasher, graph.nodes[node].path());
        }
        hasher.final(&result.digest);
        return result;
    }

    /// Digests the salt and the files every target depends on, and marks in
    /// `blocked` the nodes among them that prevent every skip.
    fn seedDigest(graph: *Graph, salt: Salt, blocked: *Blocked) Digest {
        var hasher: Sha256 = .init(.{});
        hashField(&hasher, salt.compiler);
        hashField(&hasher, salt.platform);
        hashField(&hasher, salt.optimize);
        hashField(&hasher, salt.command);
        var digest: Digest = undefined;
        hasher.final(&digest);
        const nodes = graph.nodes[0..graph.node_count];
        digest = graph.reach(graph.build_files[0..graph.build_file_count], &digest).digest;
        for (nodes, 0..) |*node, i| {
            // Unresolved names here are pinned in build.zig.zon.
            if (graph.seen[i] and node.kind == .untracked) blocked.set(i);
        }
        digest = graph.reach(graph.inputs[0..graph.input_count], &digest).digest;
        for (nodes, 0..) |*node, i| {
            if (graph.seen[i] and !node.kind.isHashed()) blocked.set(i);
        }
        return digest;
    }

    const Blocked = std.StaticBitSet(MAX_FILES);

    /// Decides what to run. The plan borrows names and paths from the graph.
    pub fn makePlan(graph: *Graph, salt: Salt, cache: *const Cache, force_all: bool) Plan {
        graph.canonicalize();
        var shared_blocked: Blocked = .empty;
        const seed = graph.seedDigest(salt, &shared_blocked);
        var plan: Plan = .{ .count = graph.target_count };
        for (graph.targets[0..graph.target_count], plan.items[0..plan.count]) |*target, *item| {
            const reached = graph.reach(&.{target.node}, &seed);
            var unresolved_count: u32 = 0;
            var first: ?*const Node = null;
            for (graph.nodes[0..graph.node_count], 0..) |*node, i| {
                if (node.kind.isHashed()) continue;
                if (!graph.seen[i] and !shared_blocked.isSet(i)) continue;
                node.needed = true;
                unresolved_count += 1;
                if (first == null or std.mem.lessThan(u8, node.path(), first.?.path())) first = node;
            }
            const reason: Reason = if (force_all)
                .forced_all
            else if (unresolved_count != 0)
                .unresolved_import
            else if (cache.get(target.name.slice())) |passed|
                if (std.mem.eql(u8, &passed, &reached.digest)) .cached else .hash_changed
            else
                .uncached;
            item.* = .{
                .name = target.name.slice(),
                .entry = graph.nodes[target.node].path(),
                .digest = reached.digest,
                .reason = reason,
                .file_count = reached.file_count,
                .unresolved_count = unresolved_count,
                .unresolved_name = if (first) |node| node.displayName() else "",
            };
        }
        return plan;
    }

    /// Finds the files behind one target, or behind the inputs and build files
    /// that every target shares. Read the result with `isReached` and
    /// `reachedFiles` before the next call or plan.
    pub fn markReached(graph: *Graph, from: union(enum) { target: []const u8, shared }) void {
        var roots: [MAX_INPUTS + MAX_BUILD_FILES]u32 = undefined;
        var count: usize = 0;
        switch (from) {
            .target => |name| for (graph.targets[0..graph.target_count]) |*target| {
                if (!std.mem.eql(u8, target.name.slice(), name)) continue;
                roots[0] = target.node;
                count = 1;
            } else assert(count == 1),
            .shared => for ([_][]const u32{
                graph.inputs[0..graph.input_count],
                graph.build_files[0..graph.build_file_count],
            }) |nodes| {
                @memcpy(roots[count..][0..nodes.len], nodes);
                count += nodes.len;
            },
        }
        _ = graph.reach(roots[0..count], &@splat(0));
    }

    /// `path` is relative to the root, as returned by `resolvePath`.
    pub fn isReached(graph: *const Graph, path: []const u8) bool {
        return graph.seen[graph.index.get(path) orelse return false];
    }

    pub fn reachedFiles(graph: *const Graph) ReachedIterator {
        return .{ .graph = graph };
    }

    /// Skips names without a file.
    pub const ReachedIterator = struct {
        graph: *const Graph,
        cursor: usize = 0,

        pub fn next(it: *ReachedIterator) ?struct { path: []const u8, is_source: bool } {
            while (it.cursor < it.graph.node_count) {
                const node = &it.graph.nodes[it.cursor];
                it.cursor += 1;
                if (!it.graph.seen[it.cursor - 1]) continue;
                if (node.kind != .source and node.kind != .data) continue;
                return .{ .path = node.path(), .is_source = node.kind == .source };
            }
            return null;
        }
    };

    /// The unresolved names behind the last plan. Names that only `build.zig`
    /// imports are left out: they do not prevent a skip.
    pub fn unresolvedNames(graph: *const Graph) UnresolvedIterator {
        return .{ .nodes = graph.nodes[0..graph.node_count] };
    }

    pub const UnresolvedIterator = struct {
        nodes: []const Node,
        cursor: usize = 0,

        pub fn next(it: *UnresolvedIterator) ?[]const u8 {
            while (it.cursor < it.nodes.len) {
                const node = &it.nodes[it.cursor];
                it.cursor += 1;
                if (node.needed) return node.displayName();
            }
            return null;
        }
    };
};

fn isGeneratedDirectory(name: []const u8) bool {
    return name[0] == '.' or std.mem.eql(u8, name, "zig-out") or std.mem.eql(u8, name, "zig-pkg");
}

/// Length-prefixed, so adjacent fields cannot be confused.
fn hashField(hasher: *Sha256, bytes: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, bytes.len, .little);
    hasher.update(&len);
    hasher.update(bytes);
}

pub const Action = enum { run, skip };

pub const Reason = enum {
    /// No recorded pass.
    uncached,
    /// The inputs differ from the last recorded pass.
    hash_changed,
    /// The caller asked for every target.
    forced_all,
    /// The target or a shared input reaches a name without a hashed file, so
    /// changes to it would go unnoticed.
    unresolved_import,
    /// The inputs match the last recorded pass.
    cached,

    pub fn action(reason: Reason) Action {
        return if (reason == .cached) .skip else .run;
    }
};

pub const Item = struct {
    name: []const u8,
    entry: []const u8,
    digest: Digest,
    reason: Reason,
    file_count: u32,
    unresolved_count: u32,
    /// The first unresolved name, or empty.
    unresolved_name: []const u8,

    pub fn action(item: *const Item) Action {
        return item.reason.action();
    }
};

pub const Plan = struct {
    items: [MAX_TARGETS]Item = undefined,
    count: u32 = 0,

    pub fn slice(plan: *const Plan) []const Item {
        return plan.items[0..plan.count];
    }

    pub fn find(plan: *const Plan, name: []const u8) ?*const Item {
        for (plan.slice()) |*item| {
            if (std.mem.eql(u8, item.name, name)) return item;
        }
        return null;
    }

    pub fn runCount(plan: *const Plan) u32 {
        var count: u32 = 0;
        for (plan.slice()) |*item| count += @intFromBool(item.action() == .run);
        return count;
    }

    pub fn writeText(plan: *const Plan, writer: *Writer) Writer.Error!void {
        for (plan.slice()) |*item| {
            try writer.print("{s:<4} {s:<24} {s:<17} files={d:<4} {x}", .{
                @tagName(item.action()),
                item.name,
                @tagName(item.reason),
                item.file_count,
                item.digest[0..6],
            });
            if (item.unresolved_count != 0) {
                try writer.print(" unresolved={d} first={s}", .{ item.unresolved_count, item.unresolved_name });
            }
            try writer.writeByte('\n');
        }
        const run_count = plan.runCount();
        try writer.print("plan: {d} targets, {d} run, {d} skip\n", .{
            plan.count, run_count, plan.count - run_count,
        });
    }
};

/// The digest of the last pass of each target.
///
/// The file is a header line followed by `name<TAB>sha256-hex` lines.
pub const Cache = struct {
    gpa: Allocator,
    entries: []Entry,
    count: u32 = 0,

    const Entry = struct { name: Name, digest: Digest };

    pub const LoadStatus = enum { loaded, missing, malformed };

    pub fn init(gpa: Allocator) Allocator.Error!Cache {
        return .{ .gpa = gpa, .entries = try gpa.alloc(Entry, MAX_CACHE_ENTRIES) };
    }

    pub fn deinit(cache: *Cache) void {
        cache.gpa.free(cache.entries);
        cache.* = undefined;
    }

    fn findIndex(cache: *const Cache, name: []const u8) ?usize {
        for (cache.entries[0..cache.count], 0..) |*entry, i| {
            if (std.mem.eql(u8, entry.name.slice(), name)) return i;
        }
        return null;
    }

    pub fn get(cache: *const Cache, name: []const u8) ?Digest {
        const i = cache.findIndex(name) orelse return null;
        return cache.entries[i].digest;
    }

    pub fn put(cache: *Cache, name: []const u8, digest: Digest) error{ InvalidName, CacheFull }!void {
        const stored = Name.init(name) catch return error.InvalidName;
        const i = cache.findIndex(name) orelse blk: {
            if (cache.count == cache.entries.len) return error.CacheFull;
            cache.count += 1;
            break :blk cache.count - 1;
        };
        cache.entries[i] = .{ .name = stored, .digest = digest };
    }

    pub fn remove(cache: *Cache, name: []const u8) void {
        const i = cache.findIndex(name) orelse return;
        cache.count -= 1;
        cache.entries[i] = cache.entries[cache.count];
    }

    /// Drops entries for targets that are not in `plan`.
    pub fn prune(cache: *Cache, plan: *const Plan) void {
        var kept: u32 = 0;
        for (cache.entries[0..cache.count]) |entry| {
            if (plan.find(entry.name.slice()) == null) continue;
            cache.entries[kept] = entry;
            kept += 1;
        }
        cache.count = kept;
    }

    /// Replaces the contents with `bytes`. A file with any defect is dropped as
    /// a whole: the cost is a rerun, never a wrong skip.
    pub fn parse(cache: *Cache, bytes: []const u8) LoadStatus {
        cache.count = 0;
        if (cache.parseEntries(bytes)) return .loaded;
        cache.count = 0;
        return .malformed;
    }

    fn parseEntries(cache: *Cache, bytes: []const u8) bool {
        if (!std.mem.startsWith(u8, bytes, cache_header)) return false;
        var rest = bytes[cache_header.len..];
        while (rest.len != 0) {
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return false;
            const line = rest[0..end];
            rest = rest[end + 1 ..];
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return false;
            const hex = line[tab + 1 ..];
            if (hex.len != digest_hex_bytes) return false;
            var digest: Digest = undefined;
            _ = std.fmt.hexToBytes(&digest, hex) catch return false;
            if (cache.findIndex(line[0..tab]) != null) return false;
            cache.put(line[0..tab], digest) catch return false;
        }
        return true;
    }

    pub fn load(cache: *Cache, io: Io, dir: Dir, path: []const u8) !LoadStatus {
        cache.count = 0;
        const buffer = try cache.gpa.alloc(u8, MAX_CACHE_BYTES + 1);
        defer cache.gpa.free(buffer);
        const bytes = dir.readFile(io, path, buffer) catch |err| switch (err) {
            error.FileNotFound => return .missing,
            else => |e| return e,
        };
        if (bytes.len > MAX_CACHE_BYTES) return .malformed;
        return cache.parse(bytes);
    }

    /// Writes a temporary file and renames it over `path`, so a reader or an
    /// interrupted run never sees a partial cache.
    pub fn save(cache: *Cache, io: Io, dir: Dir, path: []const u8) !void {
        std.sort.heap(Entry, cache.entries[0..cache.count], {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.name.slice(), b.name.slice());
            }
        }.lessThan);
        if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
        var atomic = try dir.createFileAtomic(io, path, .{ .replace = true });
        defer atomic.deinit(io);
        var buffer: [4096]u8 = undefined;
        var file_writer = atomic.file.writer(io, &buffer);
        const writer = &file_writer.interface;
        cache.write(writer) catch return file_writer.err.?;
        writer.flush() catch return file_writer.err.?;
        try atomic.replace(io);
    }

    fn write(cache: *const Cache, writer: *Writer) Writer.Error!void {
        try writer.writeAll(cache_header);
        for (cache.entries[0..cache.count]) |*entry| {
            try writer.print("{s}\t{x}\n", .{ entry.name.slice(), &entry.digest });
        }
    }
};

pub const NamedPath = struct { name: []const u8, path: []const u8 };

pub const StepOptions = struct {
    step_name: []const u8 = "test-affected",
    description: []const u8 = "Run the tests affected by changes since their last pass (-- --all runs every target)",
    optimize: std.builtin.Optimize = .debug,
    /// Command per target, see `--exec`. Null runs `zig test` on the entry file.
    exec: ?[]const u8 = null,
    /// Empty discovers `packages/*/root.zig` and `src/root.zig`.
    targets: []const NamedPath = &.{},
    modules: []const NamedPath = &.{},
    externals: []const []const u8 = &.{},
    inputs: []const []const u8 = &.{},
};

/// For `build.zig`: adds a step that runs `cli`, the affected-tests executable,
/// in the build root. Arguments after `--` are passed on to it.
pub fn addTestAffectedStep(b: *std.Build, cli: *std.Build.Step.Compile, options: StepOptions) *std.Build.Step.Run {
    const run = addTestAffectedRun(b, cli, options);
    run.addPassthruArgs();
    b.step(options.step_name, options.description).dependOn(&run.step);
    return run;
}

/// The command behind `addTestAffectedStep`, without a named step.
pub fn addTestAffectedRun(b: *std.Build, cli: *std.Build.Step.Compile, options: StepOptions) *std.Build.Step.Run {
    const run = b.addRunArtifact(cli);
    run.setCwd(b.path("."));
    // The tool keeps its own cache, so the build system must always start it.
    run.has_side_effects = true;
    run.addArg("--zig");
    run.addFileArg(.zig_exe);
    run.addArgs(&.{ "--optimize", @tagName(options.optimize) });
    if (options.exec) |exec| run.addArgs(&.{ "--exec", exec });
    for (options.targets) |target| run.addArgs(&.{ "--target", b.fmt("{s}={s}", .{ target.name, target.path }) });
    for (options.modules) |module| run.addArgs(&.{ "--module", b.fmt("{s}={s}", .{ module.name, module.path }) });
    for (options.externals) |name| run.addArgs(&.{ "--external", name });
    for (options.inputs) |path| run.addArgs(&.{ "--input", path });
    return run;
}

const testing = std.testing;
const test_salt: Salt = .{ .compiler = "a" };

const TestRepo = struct {
    tmp: testing.TmpDir,

    const File = struct { []const u8, []const u8 };

    fn init(files: []const File) !TestRepo {
        var repo: TestRepo = .{ .tmp = testing.tmpDir(.{}) };
        errdefer repo.tmp.cleanup();
        for (files) |file| try repo.write(file[0], file[1]);
        return repo;
    }

    fn deinit(repo: *TestRepo) void {
        repo.tmp.cleanup();
    }

    fn write(repo: *TestRepo, path: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try repo.tmp.dir.createDirPath(testing.io, parent);
        try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    }

    /// A loaded graph with each name in `packages` mapped to `<name>/root.zig`.
    fn graph(repo: *TestRepo, packages: []const []const u8) !Graph {
        var result: Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
        errdefer result.destroy();
        for (packages) |name| {
            var buffer: [MAX_PATH_BYTES]u8 = undefined;
            try result.addTarget(name, try std.fmt.bufPrint(&buffer, "{s}/root.zig", .{name}));
        }
        try result.load();
        return result;
    }

    fn digests(repo: *TestRepo, comptime packages: []const []const u8) ![packages.len]Digest {
        var loaded = try repo.graph(packages);
        defer loaded.destroy();
        var cache: Cache = try .init(testing.allocator);
        defer cache.deinit();
        const plan = loaded.makePlan(test_salt, &cache, false);
        var result: [packages.len]Digest = undefined;
        for (&result, plan.slice()) |*digest, item| digest.* = item.digest;
        return result;
    }

    /// Records a pass of every package as the repository stands now.
    fn recordAll(repo: *TestRepo, cache: *Cache, packages: []const []const u8) !void {
        var loaded = try repo.graph(packages);
        defer loaded.destroy();
        const plan = loaded.makePlan(test_salt, cache, false);
        for (plan.slice()) |item| try cache.put(item.name, item.digest);
    }

    fn expectReasons(repo: *TestRepo, cache: *const Cache, packages: []const []const u8, force_all: bool, expected: []const Reason) !void {
        var loaded = try repo.graph(packages);
        defer loaded.destroy();
        const plan = loaded.makePlan(test_salt, cache, force_all);
        try testing.expectEqual(expected.len, plan.slice().len);
        for (expected, plan.slice()) |reason, item| try testing.expectEqual(reason, item.reason);
    }
};

fn expectChanged(before: Digest, after: Digest) !void {
    try testing.expect(!std.mem.eql(u8, &before, &after));
}

test "references come from calls, not from comments or strings" {
    var it: ReferenceIterator = .init(
        \\// @import("comment.zig")
        \\const text = "@import(\"string.zig\")";
        \\const multi =
        \\    \\@import("multiline.zig")
        \\;
        \\const a = @import("a.zig");
        \\const b = @import("std").mem;
        \\const c = @import("\x62.zig");
        \\const d = @embedFile("d.txt",);
        \\const e = @embedFile("data/" ++ name ++ ".txt");
        \\const f = @embedFile(@import("f.zig").path);
    );
    const expected = [_]Reference{
        .{ .kind = .import, .text = "a.zig" },
        .{ .kind = .import, .text = "std" },
        .{ .kind = .import, .text = "b.zig" },
        .{ .kind = .embed, .text = "d.txt" },
        .{ .kind = .embed_computed, .text = "data/" },
        .{ .kind = .embed_computed, .text = "" },
        .{ .kind = .import, .text = "f.zig" },
    };
    for (expected) |want| {
        const got = (try it.next()).?;
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqualStrings(want.text, got.text);
    }
    try testing.expectEqual(null, try it.next());
}

test "resolvePath normalizes and stays inside the root" {
    var buffer: [MAX_PATH_BYTES]u8 = undefined;
    try testing.expectEqualStrings("a/c.zig", try resolvePath(&buffer, "a/b", "../c.zig"));
    try testing.expectEqualStrings("a/c.zig", try resolvePath(&buffer, "", "./a//c.zig"));
    try testing.expectEqualStrings("", try resolvePath(&buffer, "a", ".."));
    try testing.expectError(error.PathOutsideRoot, resolvePath(&buffer, "a", "../../c.zig"));
    try testing.expectError(error.PathOutsideRoot, resolvePath(&buffer, "a", "/c.zig"));
    const long: [MAX_PATH_BYTES]u8 = @splat('x');
    try testing.expectEqual(MAX_PATH_BYTES, (try resolvePath(&buffer, "", &long)).len);
    try testing.expectError(error.PathTooLong, resolvePath(&buffer, "a", &long));
}

test "linear graph: a leaf change reaches the root" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const b = @import(\"b.zig\");" },
        .{ "a/b.zig", "const c = @import(\"sub/c.zig\");" },
        .{ "a/sub/c.zig", "const x = 1;" },
        .{ "a/unused.zig", "const x = 1;" },
    });
    defer repo.deinit();
    const before = try repo.digests(&.{"a"});
    try testing.expectEqual(before, try repo.digests(&.{"a"}));
    try repo.write("a/unused.zig", "const x = 2;");
    try testing.expectEqual(before, try repo.digests(&.{"a"}));
    try repo.write("a/sub/c.zig", "const x = 2;");
    try expectChanged(before[0], (try repo.digests(&.{"a"}))[0]);
    try repo.write("a/sub/c.zig", "const x = 1;");
    try testing.expectEqual(before, try repo.digests(&.{"a"}));
}

test "diamond graph: the shared leaf is read once and reaches the root" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const l = @import(\"l.zig\"); const r = @import(\"r.zig\");" },
        .{ "a/l.zig", "const leaf = @import(\"leaf.zig\");" },
        .{ "a/r.zig", "const leaf = @import(\"./leaf.zig\");" },
        .{ "a/leaf.zig", "" },
    });
    defer repo.deinit();
    var loaded = try repo.graph(&.{"a"});
    defer loaded.destroy();
    try testing.expectEqual(4, loaded.node_count);
    try testing.expectEqual(4, loaded.edge_count);
    const before = try repo.digests(&.{"a"});
    try repo.write("a/leaf.zig", "// changed");
    try expectChanged(before[0], (try repo.digests(&.{"a"}))[0]);
}

test "cyclic graph: every member depends on every other" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const b = @import(\"b\"); const self = @import(\"root.zig\");" },
        .{ "b/root.zig", "const c = @import(\"c\");" },
        .{ "c/root.zig", "const a = @import(\"a\");" },
    });
    defer repo.deinit();
    const packages: []const []const u8 = &.{ "a", "b", "c" };
    const before = try repo.digests(packages);
    try expectChanged(before[0], before[1]);
    try repo.write("b/root.zig", "const c = @import(\"c\"); // changed");
    for (before, try repo.digests(packages)) |old, new| try expectChanged(old, new);
}

test "a leaf change runs its dependents and skips siblings" {
    var repo: TestRepo = try .init(&.{
        .{ "app/root.zig", "const mid = @import(\"mid\");" },
        .{ "mid/root.zig", "const core = @import(\"core_io\");" },
        .{ "core-io/root.zig", "const std = @import(\"std\"); const n = @import(\"n.zig\");" },
        .{ "core-io/n.zig", "" },
        .{ "sibling/root.zig", "const builtin = @import(\"builtin\");" },
    });
    defer repo.deinit();
    const packages: []const []const u8 = &.{ "app", "mid", "core-io", "sibling" };
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    try repo.expectReasons(&cache, packages, false, &.{ .uncached, .uncached, .uncached, .uncached });
    try repo.recordAll(&cache, packages);
    try repo.expectReasons(&cache, packages, false, &.{ .cached, .cached, .cached, .cached });
    try repo.write("core-io/n.zig", "// changed");
    try repo.expectReasons(&cache, packages, false, &.{ .hash_changed, .hash_changed, .hash_changed, .cached });
    try repo.expectReasons(&cache, packages, true, &.{ .forced_all, .forced_all, .forced_all, .forced_all });
}

test "an unmapped named import always runs until it is mapped or declared" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const x = @import(\"options\"); const y = @import(\"../../outside.zig\");" },
        .{ "gen.zig", "" },
    });
    defer repo.deinit();
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    try repo.recordAll(&cache, &.{"a"});
    var loaded = try repo.graph(&.{"a"});
    defer loaded.destroy();
    const item = loaded.makePlan(test_salt, &cache, false).items[0];
    try testing.expectEqual(.unresolved_import, item.reason);
    try testing.expectEqual(2, item.unresolved_count);
    try testing.expectEqualStrings("../../outside.zig", item.unresolved_name);

    var mapped: Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
    defer mapped.destroy();
    try mapped.addTarget("a", "a/root.zig");
    try mapped.addModule("options", "gen.zig");
    try repo.write("a/root.zig", "const x = @import(\"options\"); const y = @import(\"pinned\");");
    try mapped.addExternal("pinned");
    try mapped.load();
    const mapped_item = mapped.makePlan(test_salt, &cache, false).items[0];
    try testing.expectEqual(.hash_changed, mapped_item.reason);
    try testing.expectEqual(2, mapped_item.file_count);
}

test "embedded files are inputs" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const x = @embedFile(\"x.txt\"); const y = @embedFile(\"data/y.txt\");" },
        .{ "a/x.txt", "1" },
        .{ "a/data/y.txt", "1" },
        .{ "a/other.txt", "1" },
    });
    defer repo.deinit();
    const first = try repo.digests(&.{"a"});
    try repo.write("a/other.txt", "2");
    try testing.expectEqual(first, try repo.digests(&.{"a"}));
    try repo.write("a/x.txt", "2");
    const second = try repo.digests(&.{"a"});
    try expectChanged(first[0], second[0]);
    try repo.write("a/data/y.txt", "2");
    try expectChanged(second[0], (try repo.digests(&.{"a"}))[0]);
}

test "computed and escaping embed paths always run" {
    var repo: TestRepo = try .init(&.{.{ "a/data/x.txt", "1" }});
    defer repo.deinit();
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    const Case = struct { source: []const u8, name: []const u8 };
    for ([_]Case{
        .{ .source = "const x = @embedFile(\"data/\" ++ \"../../b.txt\");", .name = computed_embed_name },
        .{ .source = "const x = @embedFile(\"data/\" ++ n);", .name = computed_embed_name },
        .{ .source = "const x = @embedFile(n);", .name = computed_embed_name },
        .{ .source = "const x = @embedFile(\"../../b.txt\");", .name = "../../b.txt" },
        .{ .source = "const x = @embedFile(\"/b.txt\");", .name = "/b.txt" },
    }) |case| {
        try repo.write("a/root.zig", case.source);
        try repo.recordAll(&cache, &.{"a"});
        var loaded = try repo.graph(&.{"a"});
        defer loaded.destroy();
        const item = loaded.makePlan(test_salt, &cache, false).items[0];
        try testing.expectEqual(.unresolved_import, item.reason);
        try testing.expectEqual(1, item.unresolved_count);
        try testing.expectEqualStrings(case.name, item.unresolved_name);
    }
}

test "module names do not shadow relative files" {
    const sources = [_][]const u8{ "const x = @embedFile(\"dep.zig\");", "const x = @import(\"dep.zig\");" };
    for (sources) |source| {
        var repo: TestRepo = try .init(&.{
            .{ "a/root.zig", source },
            .{ "a/dep.zig", "// 1" },
            .{ "dep.zig/root.zig", "// 1" },
        });
        defer repo.deinit();
        const packages: []const []const u8 = &.{ "a", "dep.zig" };
        var cache: Cache = try .init(testing.allocator);
        defer cache.deinit();
        try repo.recordAll(&cache, packages);
        try repo.expectReasons(&cache, packages, false, &.{ .cached, .cached });
        try repo.write("a/dep.zig", "// 2");
        try repo.expectReasons(&cache, packages, false, &.{ .hash_changed, .cached });
        // The compiler picks the module when the importer declares it.
        try repo.recordAll(&cache, packages);
        try repo.write("dep.zig/root.zig", "// 2");
        try repo.expectReasons(&cache, packages, false, &.{ .hash_changed, .hash_changed });
    }
}

test "a missing import is not an error and its creation is a change" {
    var repo: TestRepo = try .init(&.{.{ "a/root.zig", "const x = @import(\"later.zig\");" }});
    defer repo.deinit();
    const before = try repo.digests(&.{"a"});
    try repo.write("a/later.zig", "");
    try expectChanged(before[0], (try repo.digests(&.{"a"}))[0]);
}

test "salt and shared inputs change every digest" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "" },
        .{ "build.zig", "const dep = @import(\"dependency\"); const h = @import(\"helper.zig\");" },
        .{ "helper.zig", "" },
    });
    defer repo.deinit();
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    var digests: [6]Digest = undefined;
    const salts = [_]Salt{
        test_salt,
        .{ .compiler = "a", .optimize = "safe" },
        .{ .compiler = "a", .command = "safe" },
        .{ .compiler = "b" },
        .{ .compiler = "a", .platform = "other" },
        test_salt,
    };
    for (&digests, salts, 0..) |*digest, salt, i| {
        if (i == 5) try repo.write("helper.zig", "// changed");
        var graph: Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
        defer graph.destroy();
        try graph.addTarget("a", "a/root.zig");
        try graph.addBuildFile("build.zig");
        try graph.load();
        const item = graph.makePlan(salt, &cache, false).items[0];
        try testing.expectEqual(.uncached, item.reason);
        digest.* = item.digest;
    }
    for (digests, 0..) |a, i| {
        for (digests[i + 1 ..]) |b| try expectChanged(a, b);
    }
}

test "unresolved names in shared inputs prevent every skip" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "" },
        .{ "b/root.zig", "const x = @import(\"options\");" },
        .{ "shared.zig", "const h = @import(\"helper.zig\");" },
        .{ "helper.zig", "const x = @import(\"options\");" },
        .{ "computed.zig", "const x = @embedFile(n);" },
        .{ "gen.zig", "" },
    });
    defer repo.deinit();
    const Case = struct {
        file: []const u8,
        is_build_file: bool = false,
        is_mapped: bool = false,
        reasons: [2]Reason,
    };
    for ([_]Case{
        .{ .file = "shared.zig", .reasons = .{ .unresolved_import, .unresolved_import } },
        .{ .file = "shared.zig", .is_mapped = true, .reasons = .{ .cached, .cached } },
        .{ .file = "shared.zig", .is_build_file = true, .reasons = .{ .cached, .unresolved_import } },
        .{ .file = "computed.zig", .is_build_file = true, .reasons = .{ .unresolved_import, .unresolved_import } },
    }) |case| {
        var cache: Cache = try .init(testing.allocator);
        defer cache.deinit();
        var graph: Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
        defer graph.destroy();
        try graph.addTarget("a", "a/root.zig");
        try graph.addTarget("b", "b/root.zig");
        if (case.is_mapped) try graph.addModule("options", "gen.zig");
        if (case.is_build_file) try graph.addBuildFile(case.file) else try graph.addInput(case.file);
        try graph.load();
        const before = graph.makePlan(test_salt, &cache, false);
        for (before.slice()) |item| try cache.put(item.name, item.digest);
        const plan = graph.makePlan(test_salt, &cache, false);
        for (case.reasons, plan.slice()) |reason, item| {
            try testing.expectEqual(reason, item.reason);
            try testing.expectEqual(reason == .unresolved_import, item.unresolved_count != 0);
        }
        // A name that the target and the input share is counted once.
        if (std.mem.eql(u8, case.file, "shared.zig") and !case.is_mapped) {
            try testing.expectEqual(1, plan.items[1].unresolved_count);
        }
    }
}

test "registration order does not change digests" {
    var repo: TestRepo = try .init(&.{
        .{ "a/root.zig", "const x = @import(\"x\"); const y = @import(\"y\");" },
        .{ "b/root.zig", "const a = @import(\"a\");" },
        .{ "x1.zig", "" },
        .{ "x2.zig", "" },
        .{ "y.zig", "" },
        .{ "in1.zig", "" },
        .{ "in2.zig", "" },
        .{ "build.zig", "" },
        .{ "build.zig.zon", "" },
    });
    defer repo.deinit();
    const targets = [_]NamedPath{ .{ .name = "a", .path = "a/root.zig" }, .{ .name = "b", .path = "b/root.zig" } };
    const modules = [_]NamedPath{
        .{ .name = "x", .path = "x1.zig" },
        .{ .name = "x", .path = "x2.zig" },
        .{ .name = "y", .path = "y.zig" },
    };
    const inputs = [_][]const u8{ "in1.zig", "in2.zig" };
    const build_files = [_][]const u8{ "build.zig", "build.zig.zon" };
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    for ([_]bool{ false, true }) |reversed| {
        var graph: Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
        defer graph.destroy();
        for (0..build_files.len) |i| try graph.addBuildFile(build_files[if (reversed) build_files.len - 1 - i else i]);
        for (0..inputs.len) |i| try graph.addInput(inputs[if (reversed) inputs.len - 1 - i else i]);
        for (0..modules.len) |i| {
            const module = modules[if (reversed) modules.len - 1 - i else i];
            try graph.addModule(module.name, module.path);
        }
        for (0..targets.len) |i| {
            const target = targets[if (reversed) targets.len - 1 - i else i];
            try graph.addTarget(target.name, target.path);
        }
        try graph.load();
        const plan = graph.makePlan(test_salt, &cache, false);
        for (plan.slice()) |item| {
            if (reversed) try testing.expectEqual(cache.get(item.name).?, item.digest);
            try cache.put(item.name, item.digest);
        }
    }
}

test "a target without an entry file is reported before its name" {
    var repo: TestRepo = try .init(&.{ .{ "a/root.zig", "" }, .{ "not a package/notes.txt", "" } });
    defer repo.deinit();
    var graph: Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
    defer graph.destroy();
    try graph.addTarget("a", "a/root.zig");
    try testing.expectError(error.EntryNotFound, graph.addTarget("not a package", "not a package/root.zig"));
    try testing.expectEqualStrings("not a package/root.zig", graph.failedPath());
    try testing.expectError(error.EntryNotFound, graph.addTarget("a", "none/root.zig"));
    try testing.expectEqual(1, graph.target_count);
    try testing.expectEqual(1, graph.node_count);
}

test "invalid targets are rejected with the failing path" {
    var repo: TestRepo = try .init(&.{.{ "a/root.zig", "" }});
    defer repo.deinit();
    var graph: Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
    defer graph.destroy();
    try graph.addTarget("a", "a/root.zig");
    try testing.expectError(error.DuplicateTarget, graph.addTarget("a", "a/root.zig"));
    try testing.expectError(error.InvalidName, graph.addTarget("a\tb", "a/root.zig"));
    try testing.expectError(error.PathOutsideRoot, graph.addModule("b", "../b.zig"));
    try testing.expectError(error.EntryNotFound, graph.addModule("b", "a"));
    try testing.expectError(error.EntryNotFound, graph.addModule("b", "a/none.zig"));
    try testing.expectEqualStrings("a/none.zig", graph.failedPath());
}

test "node and edge limits are errors" {
    var repo: TestRepo = try .init(&.{.{ "a/root.zig", "const b = @import(\"b.zig\"); const c = @import(\"b.zig\");" }});
    defer repo.deinit();
    var graph: Graph = try .create(testing.allocator, testing.io, repo.tmp.dir);
    defer graph.destroy();
    try graph.addTarget("a", "a/root.zig");
    graph.node_count = MAX_FILES;
    try testing.expectError(error.TooManyFiles, graph.addPath("new.zig"));
    graph.node_count = 1;
    graph.edge_count = MAX_EDGES - 1;
    try testing.expectError(error.TooManyEdges, graph.load());
    try testing.expectEqualStrings("a/root.zig", graph.failedPath());
}

test "cache survives a save and load" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    const path = "nested/dir/cache.tsv";
    try testing.expectEqual(.missing, try cache.load(testing.io, tmp.dir, path));
    try cache.put("b", @splat(2));
    try cache.put("a", @splat(1));
    try cache.put("b", @splat(3));
    try cache.save(testing.io, tmp.dir, path);
    try cache.save(testing.io, tmp.dir, path);
    var loaded: Cache = try .init(testing.allocator);
    defer loaded.deinit();
    try testing.expectEqual(.loaded, try loaded.load(testing.io, tmp.dir, path));
    try testing.expectEqual(2, loaded.count);
    try testing.expectEqual(@as(Digest, @splat(1)), loaded.get("a").?);
    try testing.expectEqual(@as(Digest, @splat(3)), loaded.get("b").?);
    loaded.remove("a");
    try testing.expectEqual(null, loaded.get("a"));
}

test "malformed cache files are dropped as a whole" {
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    const hex: [digest_hex_bytes]u8 = @splat('a');
    const good = cache_header ++ "a\t" ++ hex ++ "\n";
    try testing.expectEqual(.loaded, cache.parse(good));
    try testing.expectEqual(1, cache.count);
    for ([_][]const u8{
        "",
        "garbage",
        "affected-tests\tv2\n",
        good[0 .. good.len - 1],
        good ++ "b\n",
        good ++ "b\tabc\n",
        good ++ "b\t" ++ @as([digest_hex_bytes]u8, @splat('z')) ++ "\n",
        good ++ "\t" ++ hex ++ "\n",
        good ++ "a\t" ++ hex ++ "\n",
        good ++ "\x00\xff",
    }) |bytes| {
        try testing.expectEqual(.malformed, cache.parse(bytes));
        try testing.expectEqual(0, cache.count);
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const oversized = try testing.allocator.alloc(u8, MAX_CACHE_BYTES + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c", .data = oversized });
    try testing.expectEqual(.malformed, try cache.load(testing.io, tmp.dir, "c"));
}

test "a full cache rejects new names until it is pruned" {
    var cache: Cache = try .init(testing.allocator);
    defer cache.deinit();
    for (0..MAX_CACHE_ENTRIES) |i| {
        var buffer: [16]u8 = undefined;
        try cache.put(try std.fmt.bufPrint(&buffer, "t{d}", .{i}), @splat(0));
    }
    try testing.expectError(error.CacheFull, cache.put("new", @splat(0)));
    var plan: Plan = .{ .count = 1 };
    plan.items[0] = .{
        .name = "t7",
        .entry = "",
        .digest = @splat(0),
        .reason = .cached,
        .file_count = 1,
        .unresolved_count = 0,
        .unresolved_name = "",
    };
    cache.prune(&plan);
    try testing.expectEqual(1, cache.count);
    try cache.put("new", @splat(0));
}

test "graph creation releases everything when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var graph: Graph = try .create(gpa, testing.io, .cwd());
            graph.destroy();
        }
    }.run, .{});
}
