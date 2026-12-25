//! `deps.policy.zon` parsing, package identity, and exact-hash grant matching.
//!
//! Example policy:
//!
//!     .{
//!         .version = 1,
//!         .defaults = .{ .std = .{ "mem", "math", "fmt" } },
//!         .packages = .{
//!             .{
//!                 .hash = "zlib-1.3.1-AAAA...",
//!                 .build_script = .sandboxed,
//!                 .native = true,
//!                 .std = .{"Io"},
//!             },
//!         },
//!     }
//!
//! Grants only ever widen the defaults, and only for a package whose content
//! hash equals the listed hash byte for byte. Any other package, including a
//! new version of a granted one, gets the defaults.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const POLICY_VERSION: u32 = 1;
pub const DEFAULT_POLICY_BASENAME = "deps.policy.zon";

pub const MAX_POLICY_BYTES: usize = 256 * 1024;
pub const MAX_MANIFEST_BYTES: usize = 1024 * 1024;
pub const MAX_ZON_TOKENS: u32 = 256 * 1024;
pub const MAX_ZON_NESTING: u16 = 32;
pub const MAX_PACKAGES: usize = 1024;
pub const MAX_STD_NAMESPACES: usize = 128;
pub const MAX_NAMESPACE_LEN: usize = 64;
pub const MAX_PACKAGE_FILES: usize = 64 * 1024;
pub const MAX_PACKAGE_ENTRIES: usize = 256 * 1024;
pub const MAX_PACKAGE_BYTES: u64 = 2 * 1024 * 1024 * 1024;
pub const MAX_DIR_DEPTH: usize = 64;
pub const MAX_INCLUDE_PATHS: usize = 4096;
pub const MAX_PATH_DEPENDENCIES: usize = 256;
pub const MAX_PACKAGE_DEPENDENCIES: usize = 256;
pub const MAX_NAME_LEN: usize = 32;
pub const MAX_VERSION_LEN: usize = 32;

/// Length of the base64 tail that encodes id, size, and digest.
pub const HASH_TAIL_LEN: usize = 44;
pub const MAX_HASH_LEN: usize = MAX_NAME_LEN + 1 + MAX_VERSION_LEN + 1 + HASH_TAIL_LEN;

/// Upper bounds for `ShapeLimits`, sizing the fixed scan stack.
pub const MAX_SHAPE_NESTING: u16 = 256;

/// `std` namespaces any dependency may use without a grant.
pub const default_std_namespaces = [_][]const u8{
    "array_list", "ascii", "crypto", "debug",   "fmt",     "math",
    "mem",        "meta",  "sort",   "testing", "unicode",
};

/// How a dependency build script may run. There is deliberately no value that
/// runs it outside the sandbox.
pub const BuildScript = enum { sandboxed };

pub const Defaults = struct {
    build_script: BuildScript = .sandboxed,
    native: bool = false,
    std: []const []const u8 = &default_std_namespaces,
};

pub const PackageGrant = struct {
    hash: []const u8,
    build_script: BuildScript = .sandboxed,
    native: bool = false,
    /// Namespaces allowed in addition to `Defaults.std`.
    std: []const []const u8 = &.{},
};

/// Effective permissions of one package.
pub const Grants = struct {
    build_script: BuildScript,
    native: bool,
    std_defaults: []const []const u8,
    std_granted: []const []const u8,

    pub fn allowsNamespace(grants: Grants, name: []const u8) bool {
        for (grants.std_defaults) |allowed| if (std.mem.eql(u8, allowed, name)) return true;
        for (grants.std_granted) |allowed| if (std.mem.eql(u8, allowed, name)) return true;
        return false;
    }
};

pub const Policy = struct {
    version: u32,
    defaults: Defaults = .{},
    packages: []const PackageGrant = &.{},

    /// The policy in force when no policy file exists.
    pub const default_deny: Policy = .{ .version = POLICY_VERSION };

    /// Grants for every package that has no exact hash match.
    pub fn baseGrants(policy: Policy) Grants {
        return .{
            .build_script = policy.defaults.build_script,
            .native = false,
            .std_defaults = policy.defaults.std,
            .std_granted = &.{},
        };
    }

    /// `hash` is the computed content hash, or null when it is unknown.
    pub fn grantsFor(policy: Policy, hash: ?[]const u8) Grants {
        var grants = policy.baseGrants();
        const wanted = hash orelse return grants;
        for (policy.packages) |package| {
            if (!std.mem.eql(u8, package.hash, wanted)) continue;
            grants.build_script = package.build_script;
            grants.native = package.native;
            grants.std_granted = package.std;
            return grants;
        }
        return grants;
    }
};

pub const ParseError = error{ OutOfMemory, InvalidPolicy };

/// Parses and validates policy source. All results live in `arena`. On
/// `error.InvalidPolicy`, `message` holds a printable explanation.
pub fn parse(
    gpa: Allocator,
    arena: Allocator,
    path: []const u8,
    source: [:0]const u8,
    message: *[]const u8,
) ParseError!Policy {
    message.* = "";
    if (source.len > MAX_POLICY_BYTES) {
        message.* = try std.fmt.allocPrint(arena, "{s}: error: policy exceeds {d} bytes", .{ path, MAX_POLICY_BYTES });
        return error.InvalidPolicy;
    }
    if (checkShape(source, .{
        .tokens = MAX_ZON_TOKENS,
        .nesting = MAX_ZON_NESTING,
        .chain = MAX_ZON_NESTING,
    })) |violation| {
        const loc = std.zig.findLineColumn(source, violation.offset);
        message.* = try std.fmt.allocPrint(arena, "{s}:{d}:{d}: error: policy exceeds {t} limit", .{
            path, loc.line + 1, loc.column + 1, violation.kind,
        });
        return error.InvalidPolicy;
    }

    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const policy = std.zon.parse.fromSlice(Policy, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            message.* = try std.fmt.allocPrint(arena, "{f}", .{diagnostics.fmt(path)});
            return error.InvalidPolicy;
        },
    };
    if (try validate(arena, policy)) |problem| {
        message.* = try std.fmt.allocPrint(arena, "{s}: error: {s}", .{ path, problem });
        return error.InvalidPolicy;
    }
    return policy;
}

fn validate(arena: Allocator, policy: Policy) Allocator.Error!?[]const u8 {
    if (policy.version != POLICY_VERSION) {
        return try std.fmt.allocPrint(arena, "unsupported version {d}, expected {d}", .{ policy.version, POLICY_VERSION });
    }
    if (policy.defaults.native) return "defaults.native must be false: grant native per package hash";
    if (try validateNamespaces(arena, policy.defaults.std)) |problem| return problem;
    if (policy.packages.len > MAX_PACKAGES) {
        return try std.fmt.allocPrint(arena, "more than {d} packages", .{MAX_PACKAGES});
    }
    for (policy.packages, 0..) |package, index| {
        if (!isExactHash(package.hash)) {
            return try std.fmt.allocPrint(arena, "packages[{d}].hash is not a full package hash: \"{f}\"", .{
                index, std.zig.fmtString(package.hash),
            });
        }
        for (policy.packages[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.hash, package.hash)) {
                return try std.fmt.allocPrint(arena, "duplicate package hash {s}", .{package.hash});
            }
        }
        if (try validateNamespaces(arena, package.std)) |problem| return problem;
    }
    return null;
}

fn validateNamespaces(arena: Allocator, names: []const []const u8) Allocator.Error!?[]const u8 {
    if (names.len > MAX_STD_NAMESPACES) {
        return try std.fmt.allocPrint(arena, "more than {d} std namespaces in one list", .{MAX_STD_NAMESPACES});
    }
    for (names) |name| {
        if (name.len <= MAX_NAMESPACE_LEN and std.zig.isValidId(name)) continue;
        return try std.fmt.allocPrint(arena, "invalid std namespace \"{f}\"", .{std.zig.fmtString(name)});
    }
    return null;
}

/// Package id Zig records for a package without a manifest.
const ANONYMOUS_ID: u32 = 0xffff;

/// Package names that can appear in an identity: identifiers that may also
/// contain dashes. Dots are excluded, which keeps `name-version` unambiguous.
/// Zig keywords are valid because manifests can quote them, as in `.@"test"`.
fn isPackageName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_NAME_LEN) return false;
    for (name, 0..) |byte, index| switch (byte) {
        'a'...'z', 'A'...'Z', '_' => {},
        '0'...'9', '-' => if (index == 0) return false,
        else => return false,
    };
    return true;
}

/// True for a complete `name-version-tail` hash. Rejects prefixes, globs, and
/// missing identity fields, so an incomplete entry is an error instead of a
/// grant that never matches.
pub fn isExactHash(hash: []const u8) bool {
    if (!isPackageDirName(hash)) return false;
    const head = hash[0 .. hash.len - HASH_TAIL_LEN - 1];
    var tail: [33]u8 = undefined;
    std.base64.url_safe_no_pad.Decoder.decode(&tail, hash[hash.len - HASH_TAIL_LEN ..]) catch return false;
    const id = std.mem.readInt(u32, tail[0..4], .little);

    if (std.mem.eql(u8, head, "N-V")) return id == ANONYMOUS_ID;
    // Names have no dots and the major version has no dashes, so the last dash
    // before the first dot ends the name.
    const dot = std.mem.findScalar(u8, head, '.') orelse return false;
    const dash = std.mem.findScalarLast(u8, head[0..dot], '-') orelse return false;
    const name = head[0..dash];
    const version = head[dash + 1 ..];
    if (!isPackageName(name)) return false;
    if (version.len > MAX_VERSION_LEN) return false;
    _ = std.SemanticVersion.parse(version) catch return false;
    // Zig reserves both values as invalid fingerprints.
    return id != 0 and id != std.math.maxInt(u32);
}

/// Whether `hash` has the shape of a fetched package's directory name. The
/// result is a single path component, so joining it cannot traverse.
pub fn isPackageDirName(hash: []const u8) bool {
    if (hash.len > MAX_HASH_LEN or hash.len <= HASH_TAIL_LEN) return false;
    for (hash) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '+' => {},
        else => return false,
    };
    const head = hash[0 .. hash.len - HASH_TAIL_LEN];
    if (head[head.len - 1] != '-') return false;
    if (std.mem.countScalar(u8, head, '-') < 2) return false;
    var decoded: [33]u8 = undefined;
    std.base64.url_safe_no_pad.Decoder.decode(&decoded, hash[head.len..]) catch return false;
    return true;
}

pub const ShapeLimits = struct {
    tokens: u32,
    /// Maximum bracket depth, at most `MAX_SHAPE_NESTING`.
    nesting: u16,
    /// Maximum number of simultaneously open prefix constructs.
    chain: u32,
};

pub const ShapeViolation = struct {
    offset: usize,
    kind: Kind,

    pub const Kind = enum { token, nesting };
};

/// Bounds how deep `std.zig.Ast` can recurse on `source`, using only the
/// tokenizer and a fixed stack. The parser recurses on brackets, and also on
/// bracket-free constructs such as `- - - x`, `??T`, and `if (a) b else if`.
/// Those count as chain tokens until the statement or element holding them
/// ends.
pub fn checkShape(source: [:0]const u8, limits: ShapeLimits) ?ShapeViolation {
    std.debug.assert(limits.nesting <= MAX_SHAPE_NESTING);
    var chains: [@as(usize, MAX_SHAPE_NESTING) + 1]u32 = @splat(0);
    var depth: usize = 0;
    var chain_total: u32 = 0;
    var previous: std.zig.Token.Tag = .eof;
    var in_capture = false;
    var tokenizer: std.zig.Tokenizer = .init(source);

    var count: u32 = 0;
    while (true) : (count += 1) {
        const token = tokenizer.next();
        if (token.tag == .eof) return null;
        if (count >= limits.tokens) return .{ .offset = token.loc.start, .kind = .token };

        const ends_operand = switch (token.tag) {
            .semicolon => true,
            .comma => !in_capture,
            else => previous == .r_brace and startsStatement(token.tag),
        };
        if (ends_operand) {
            chain_total -= chains[depth];
            chains[depth] = 0;
        }
        in_capture = switch (token.tag) {
            .pipe => !in_capture and switch (previous) {
                .r_paren, .equal_angle_bracket_right, .keyword_else, .keyword_errdefer, .keyword_catch => true,
                else => false,
            },
            .identifier, .asterisk, .comma => in_capture,
            else => false,
        };
        if (isChainToken(token.tag)) {
            chains[depth] += 1;
            chain_total += 1;
            if (chain_total > limits.chain) return .{ .offset = token.loc.start, .kind = .nesting };
        }
        switch (token.tag) {
            .l_paren, .l_brace, .l_bracket => {
                if (depth >= limits.nesting) return .{ .offset = token.loc.start, .kind = .nesting };
                depth += 1;
            },
            .r_paren, .r_brace, .r_bracket => if (depth > 0) {
                chain_total -= chains[depth];
                chains[depth] = 0;
                depth -= 1;
            },
            else => {},
        }
        previous = token.tag;
    }
}

/// Tokens that can only begin something new when they follow a `}`.
fn startsStatement(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .identifier,
        .builtin,
        .doc_comment,
        .keyword_break,
        .keyword_comptime,
        .keyword_const,
        .keyword_continue,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_export,
        .keyword_extern,
        .keyword_fn,
        .keyword_for,
        .keyword_if,
        .keyword_inline,
        .keyword_noinline,
        .keyword_nosuspend,
        .keyword_pub,
        .keyword_return,
        .keyword_switch,
        .keyword_test,
        .keyword_threadlocal,
        .keyword_try,
        .keyword_var,
        .keyword_while,
        => true,
        else => false,
    };
}

fn isChainToken(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .ampersand,
        .asterisk,
        .bang,
        .l_bracket,
        .minus,
        .minus_percent,
        .question_mark,
        .tilde,
        .keyword_anyframe,
        .keyword_break,
        .keyword_comptime,
        .keyword_continue,
        .keyword_defer,
        .keyword_errdefer,
        .keyword_fn,
        .keyword_for,
        .keyword_if,
        .keyword_inline,
        .keyword_nosuspend,
        .keyword_resume,
        .keyword_return,
        .keyword_suspend,
        .keyword_switch,
        .keyword_try,
        .keyword_while,
        => true,
        else => false,
    };
}

/// The `build.zig.zon` fields that matter for identity and local inputs.
pub const Manifest = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    fingerprint: u64 = 0,
    /// Normalized inclusion rules. Null means the field was omitted, which
    /// includes everything. An explicit empty list includes nothing.
    paths: ?[]const []const u8 = null,
    /// Values of `.dependencies.*.path`.
    path_dependencies: []const []const u8 = &.{},
    /// Values of `.dependencies.*.hash`, not validated.
    package_hashes: []const []const u8 = &.{},
};

pub const ManifestError = error{ OutOfMemory, InvalidManifest };

pub fn parseManifest(gpa: Allocator, arena: Allocator, source: [:0]const u8) ManifestError!Manifest {
    if (source.len > MAX_MANIFEST_BYTES) return error.InvalidManifest;
    if (checkShape(source, .{
        .tokens = MAX_ZON_TOKENS,
        .nesting = MAX_ZON_NESTING,
        .chain = MAX_ZON_NESTING,
    }) != null) return error.InvalidManifest;

    var tree = try Ast.parse(gpa, source, .{ .mode = .zon });
    defer tree.deinit(gpa);
    if (tree.errors.len != 0) return error.InvalidManifest;

    var manifest: Manifest = .{};
    var buffer: [2]Ast.Node.Index = undefined;
    const root = tree.fullStructInit(&buffer, tree.nodeData(.root).node) orelse return error.InvalidManifest;
    for (root.ast.fields) |field| {
        const name = try fieldName(arena, tree, field);
        if (std.mem.eql(u8, name, "name")) {
            if (tree.nodeTag(field) != .enum_literal) return error.InvalidManifest;
            manifest.name = try decodeIdentifier(arena, tree.tokenSlice(tree.nodeMainToken(field)));
        } else if (std.mem.eql(u8, name, "version")) {
            manifest.version = try stringValue(arena, tree, field);
        } else if (std.mem.eql(u8, name, "fingerprint")) {
            if (tree.nodeTag(field) != .number_literal) return error.InvalidManifest;
            const text = tree.tokenSlice(tree.nodeMainToken(field));
            manifest.fingerprint = std.fmt.parseInt(u64, text, 0) catch return error.InvalidManifest;
        } else if (std.mem.eql(u8, name, "paths")) {
            manifest.paths = try pathList(arena, tree, field);
        } else if (std.mem.eql(u8, name, "dependencies")) {
            try parseDependencies(arena, tree, field, &manifest);
        }
    }
    return manifest;
}

fn pathList(arena: Allocator, tree: Ast, node: Ast.Node.Index) ManifestError![]const []const u8 {
    var buffer: [2]Ast.Node.Index = undefined;
    const array = tree.fullArrayInit(&buffer, node) orelse {
        // An empty `.{}` parses as a struct initializer without fields.
        const empty = tree.fullStructInit(&buffer, node) orelse return error.InvalidManifest;
        if (empty.ast.fields.len != 0) return error.InvalidManifest;
        return &.{};
    };
    if (array.ast.elements.len > MAX_INCLUDE_PATHS) return error.InvalidManifest;
    const paths = try arena.alloc([]const u8, array.ast.elements.len);
    for (paths, array.ast.elements) |*path, element| {
        path.* = try std.fs.path.resolve(arena, &.{try stringValue(arena, tree, element)});
    }
    return paths;
}

fn parseDependencies(arena: Allocator, tree: Ast, node: Ast.Node.Index, manifest: *Manifest) ManifestError!void {
    var outer_buffer: [2]Ast.Node.Index = undefined;
    // An empty `.{}` parses as an empty struct or array initializer.
    const outer = tree.fullStructInit(&outer_buffer, node) orelse return;
    var paths: std.ArrayList([]const u8) = .empty;
    var hashes: std.ArrayList([]const u8) = .empty;
    for (outer.ast.fields) |dependency| {
        var inner_buffer: [2]Ast.Node.Index = undefined;
        const inner = tree.fullStructInit(&inner_buffer, dependency) orelse return error.InvalidManifest;
        for (inner.ast.fields) |field| {
            const name = try fieldName(arena, tree, field);
            if (std.mem.eql(u8, name, "path")) {
                if (paths.items.len >= MAX_PATH_DEPENDENCIES) return error.InvalidManifest;
                try paths.append(arena, try stringValue(arena, tree, field));
            } else if (std.mem.eql(u8, name, "hash")) {
                if (hashes.items.len >= MAX_PACKAGE_DEPENDENCIES) return error.InvalidManifest;
                try hashes.append(arena, try stringValue(arena, tree, field));
            }
        }
    }
    manifest.path_dependencies = paths.items;
    manifest.package_hashes = hashes.items;
}

fn fieldName(arena: Allocator, tree: Ast, value: Ast.Node.Index) ManifestError![]const u8 {
    // Tokens before a field value are always `.`, name, `=`.
    const first = tree.firstToken(value);
    if (first < 3) return error.InvalidManifest;
    return decodeIdentifier(arena, tree.tokenSlice(first - 2));
}

fn stringValue(arena: Allocator, tree: Ast, node: Ast.Node.Index) ManifestError![]const u8 {
    if (tree.nodeTag(node) != .string_literal) return error.InvalidManifest;
    return std.zig.string_literal.parseAlloc(arena, tree.tokenSlice(tree.nodeMainToken(node))) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidManifest,
    };
}

fn decodeIdentifier(arena: Allocator, raw: []const u8) ManifestError![]const u8 {
    if (!std.mem.startsWith(u8, raw, "@\"")) return arena.dupe(u8, raw);
    return std.zig.string_literal.parseAlloc(arena, raw[1..]) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidManifest,
    };
}

/// Content-derived identity of a package directory.
pub const PackageIdentity = struct {
    hash: []const u8,
    /// Same meaning as `Manifest.paths`.
    include_paths: ?[]const []const u8,

    /// Whether `path` contributed to `hash`. Grants never extend to files the
    /// hash does not cover.
    pub fn covers(identity: PackageIdentity, path: []const u8) bool {
        return isIncluded(identity.include_paths, path);
    }
};

fn isIncluded(include_paths: ?[]const []const u8, path: []const u8) bool {
    const includes = include_paths orelse return true;
    for (includes) |include| {
        if (include.len == 0 or std.mem.eql(u8, include, ".")) return true;
        if (!std.mem.startsWith(u8, path, include)) continue;
        if (path.len == include.len or path[include.len] == std.fs.path.sep) return true;
    }
    return false;
}

const HashedFile = struct {
    path: []const u8,
    is_link: bool,

    fn lessThan(_: void, lhs: HashedFile, rhs: HashedFile) bool {
        return std.mem.lessThan(u8, lhs.path, rhs.path);
    }
};

/// Recomputes the hash Zig assigns to the package in `dir`, which must be
/// open for iteration. The directory name is never trusted, so edited package
/// contents lose their grants. Results live in `arena`.
pub fn identifyPackage(gpa: Allocator, arena: Allocator, io: Io, dir: Io.Dir) !PackageIdentity {
    const manifest: ?Manifest = manifest: {
        const source = dir.readFileAllocOptions(
            io,
            "build.zig.zon",
            gpa,
            .limited(MAX_MANIFEST_BYTES),
            .of(u8),
            0,
        ) catch |err| switch (err) {
            error.FileNotFound => break :manifest null,
            else => |e| return e,
        };
        defer gpa.free(source);
        break :manifest try parseManifest(gpa, arena, source);
    };
    const include_paths = if (manifest) |m| m.paths else null;

    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var files: std.ArrayList(HashedFile) = .empty;
    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit();
    var entry_count: usize = 0;
    while (try walker.next(io)) |entry| {
        entry_count += 1;
        if (entry_count > MAX_PACKAGE_ENTRIES) return error.PackageTooLarge;
        if (entry.kind == .directory) {
            if (entry.depth() > MAX_DIR_DEPTH) return error.PackageTooDeep;
            try walker.enter(io, entry);
            continue;
        }
        if (!isIncluded(include_paths, entry.path)) continue;
        if (entry.kind != .file and entry.kind != .sym_link) return error.UnsupportedFileKind;
        if (files.items.len >= MAX_PACKAGE_FILES) return error.PackageTooLarge;
        try files.append(scratch, .{
            .path = try scratch.dupe(u8, entry.path),
            .is_link = entry.kind == .sym_link,
        });
    }
    std.mem.sortUnstable(HashedFile, files.items, {}, HashedFile.lessThan);

    var total_size: u64 = 0;
    var package_hasher: Sha256 = .init(.{});
    for (files.items) |file| {
        const digest = try hashFile(io, dir, file, &total_size);
        package_hasher.update(&digest);
    }
    const digest = package_hasher.finalResult();
    return .{
        .hash = try formatHash(arena, manifest, digest, total_size),
        .include_paths = include_paths,
    };
}

fn hashFile(io: Io, dir: Io.Dir, file: HashedFile, total_size: *u64) ![Sha256.digest_length]u8 {
    var hasher: Sha256 = .init(.{});
    hasher.update(file.path);
    var buffer: [16 * 1024]u8 = undefined;
    if (file.is_link) {
        const length = try dir.readLink(io, file.path, &buffer);
        hasher.update(buffer[0..length]);
        return hasher.finalResult();
    }
    var handle = try dir.openFile(io, file.path, .{});
    defer handle.close(io);
    // Zig hashes a constant false executable bit here.
    hasher.update(&.{ 0, 0 });
    var offset: u64 = 0;
    while (true) {
        const length = try handle.readPositional(io, &.{&buffer}, offset);
        if (length == 0) break;
        offset += length;
        total_size.* += length;
        if (total_size.* > MAX_PACKAGE_BYTES) return error.PackageTooLarge;
        hasher.update(buffer[0..length]);
    }
    return hasher.finalResult();
}

fn formatHash(arena: Allocator, manifest: ?Manifest, digest: [Sha256.digest_length]u8, total_size: u64) ![]const u8 {
    var name: []const u8 = "N";
    var version: []const u8 = "V";
    var id: u32 = ANONYMOUS_ID;
    if (manifest) |m| {
        if (!isPackageName(m.name)) return error.InvalidManifest;
        if (m.version.len > MAX_VERSION_LEN) return error.InvalidManifest;
        const parsed = std.SemanticVersion.parse(m.version) catch return error.InvalidManifest;
        name = m.name;
        version = try std.fmt.allocPrint(arena, "{f}", .{parsed});
        id = @truncate(m.fingerprint);
    }
    var tail: [33]u8 = undefined;
    std.mem.writeInt(u32, tail[0..4], id, .little);
    std.mem.writeInt(u32, tail[4..8], std.math.cast(u32, total_size) orelse std.math.maxInt(u32), .little);
    tail[8..].* = digest[0..25].*;
    var encoded: [HASH_TAIL_LEN]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&encoded, &tail);
    return std.fmt.allocPrint(arena, "{s}-{s}-{s}", .{ name, version, &encoded });
}

const testing = std.testing;

fn Repeated(comptime text: []const u8, comptime count: usize) type {
    return struct {
        const value: [text.len * count:0]u8 = value: {
            @setEvalBranchQuota(1000 + count * 2);
            var buffer: [text.len * count:0]u8 = undefined;
            for (0..count) |index| @memcpy(buffer[index * text.len ..][0..text.len], text);
            buffer[buffer.len] = 0;
            break :value buffer;
        };
    };
}

/// Test helper: `text` concatenated `count` times at compile time.
pub inline fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return &Repeated(text, count).value;
}

const test_hash_a = "dep-0.1.0-UvyQKgECAABdXEtv5qco95o1BghlcIIMux0dmoFoPBDn";
const test_hash_b = "dep-0.1.1-UvyQKgECAABdXEtv5qco95o1BghlcIIMux0dmoFoPBDn";

fn testParse(arena: Allocator, source: [:0]const u8, message: *[]const u8) ParseError!Policy {
    return parse(testing.allocator, arena, "p.zon", source, message);
}

fn expectInvalid(source: [:0]const u8, needle: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidPolicy, testParse(arena_state.allocator(), source, &message));
    if (std.mem.find(u8, message, needle) == null) {
        std.debug.print("message: {s}\n", .{message});
        return error.TestUnexpectedResult;
    }
}

test "policy defaults deny" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var message: []const u8 = "";
    const policy = try testParse(arena_state.allocator(), ".{ .version = 1 }", &message);
    const grants = policy.grantsFor(test_hash_a);
    try testing.expectEqual(BuildScript.sandboxed, grants.build_script);
    try testing.expect(!grants.native);
    for (default_std_namespaces) |name| try testing.expect(grants.allowsNamespace(name));
    for ([_][]const u8{ "posix", "os", "fs", "Io", "process", "c", "net", "http", "me", "memx", "" }) |name| {
        try testing.expect(!grants.allowsNamespace(name));
    }
}

test "exact hash gets its grants and any mismatch drops them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var message: []const u8 = "";
    const policy = try testParse(arena_state.allocator(), ".{ .version = 1, .packages = .{ .{ .hash = \"" ++
        test_hash_a ++ "\", .build_script = .sandboxed, .native = true, .std = .{\"posix\"} } } }", &message);

    const granted = policy.grantsFor(test_hash_a);
    try testing.expect(granted.native);
    try testing.expect(granted.allowsNamespace("posix"));
    try testing.expect(granted.allowsNamespace("mem"));
    try testing.expect(!granted.allowsNamespace("fs"));

    // One flipped byte, a prefix, an extension, a version bump, and no hash.
    const flipped = test_hash_a[0 .. test_hash_a.len - 1] ++ "o";
    const mismatches = [_]?[]const u8{
        flipped,     test_hash_a[0 .. test_hash_a.len - 1], test_hash_a ++ "a",
        test_hash_b, "dep-0.1.0-",                          "",
        null,
    };
    for (mismatches) |hash| {
        const grants = policy.grantsFor(hash);
        try testing.expect(!grants.native);
        try testing.expect(!grants.allowsNamespace("posix"));
        try testing.expectEqual(@as(usize, 0), grants.std_granted.len);
    }
}

test "explicit default namespaces replace the builtin list" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var message: []const u8 = "";
    const policy = try testParse(arena_state.allocator(), ".{ .version = 1, .defaults = .{ .std = .{\"mem\"} } }", &message);
    try testing.expect(policy.grantsFor(null).allowsNamespace("mem"));
    try testing.expect(!policy.grantsFor(null).allowsNamespace("fmt"));
}

test "invalid policies are rejected with a reason" {
    try expectInvalid(".{}", "version");
    try expectInvalid(".{ .version = 2 }", "unsupported version 2");
    try expectInvalid(".{ .version = 1, .extra = 1 }", "p.zon:1:");
    try expectInvalid(".{ .version = 1, .defaults = .{ .native = true } }", "defaults.native");
    try expectInvalid(".{ .version = 1, .defaults = .{ .build_script = .trusted } }", "p.zon:1:");
    try expectInvalid(".{ .version = 1, .defaults = .{ .std = .{\"*\"} } }", "invalid std namespace");
    try expectInvalid(".{ .version = 1, .packages = .{ .{ .hash = \"dep-0.1.0-*\" } } }", "not a full package hash");
    try expectInvalid(".{ .version = 1, .packages = .{ .{ .hash = \"\" } } }", "not a full package hash");
    try expectInvalid(".{ .version = 1, .packages = .{ .{ .hash = \"" ++ test_hash_a ++ "\" }, .{ .hash = \"" ++
        test_hash_a ++ "\" } } }", "duplicate package hash");
    try expectInvalid(".{ .version = 1", "p.zon:1:");
    try expectInvalid(".{ .version = 1, .x = " ++ repeat(".{", 40) ++ repeat("}", 40) ++ " }", "nesting limit");
}

test "exact hash format" {
    try testing.expect(isExactHash(test_hash_a));
    try testing.expect(isExactHash("N-V-__8AAB0eQwD-0MdOEBmz7intriBReIsIDNlukNVoNu6o"));
    try testing.expect(!isExactHash(test_hash_a[0 .. test_hash_a.len - 1]));
    try testing.expect(!isExactHash(test_hash_a[10..]));
    try testing.expect(!isExactHash(repeat("a", 200)));
}

test "incomplete package identities are rejected" {
    const tail = test_hash_a[test_hash_a.len - HASH_TAIL_LEN ..];
    const anonymous_tail = "__8AAB0eQwD-0MdOEBmz7intriBReIsIDNlukNVoNu6o";
    const incomplete = [_][]const u8{
        tail,
        "-" ++ tail,
        "--" ++ tail,
        "--" ++ repeat("A", HASH_TAIL_LEN),
        "--1.0.0-" ++ tail,
        "my-dep-" ++ tail,
        "my.dep-1.0.0-" ++ tail,
        "dep--" ++ tail,
        "-0.1.0-" ++ tail,
        "dep-0.1-" ++ tail,
        "dep-V-" ++ tail,
        "N-V-" ++ tail,
        "0dep-0.1.0-" ++ tail,
        repeat("n", MAX_NAME_LEN + 1) ++ "-0.1.0-" ++ tail,
        // Reserved package ids: all zeroes and all ones.
        "dep-0.1.0-AAAAAAEC" ++ tail[8..],
        "dep-0.1.0-_____wEC" ++ tail[8..],
    };
    for (incomplete) |hash| {
        testing.expect(!isExactHash(hash)) catch |err| {
            std.debug.print("accepted: {s}\n", .{hash});
            return err;
        };
    }
    try testing.expect(isExactHash("N-V-" ++ anonymous_tail));
    try testing.expect(isExactHash("dvui-0.4.0-dev-AQFJmayi2gAKE7FeJoF61v5U1IV9-SupoEcFutIZYpkC"));
    try testing.expect(isExactHash("pulseaudio-16.1.1-9-mk_62MZkNwBaFwiZ7ZVrYRIf_3dTqqJR5PbMRCJzSuLw"));
    try expectInvalid(".{ .version = 1, .packages = .{ .{ .hash = \"dep--" ++ tail ++ "\" } } }", "not a full package hash");
    try expectInvalid(".{ .version = 1, .packages = .{ .{ .native = true } } }", "hash");
}

test "hyphenated and keyword package names round-trip through validation" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { name: []const u8, version: []const u8 }{
        .{ .name = "my-dep", .version = "1.0.0" },
        .{ .name = "my-dep-2", .version = "1.0.0-rc.1-x+b-2" },
        .{ .name = "test", .version = "1.0.0" },
    };
    for (cases) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try std.fmt.allocPrint(
            arena,
            ".{{ .name = .@\"{s}\", .version = \"{s}\", .fingerprint = 0xf81054302a90fc52, .paths = .{{\"build.zig.zon\"}} }}",
            .{ case.name, case.version },
        ) });
        const identity = try identifyPackage(testing.allocator, arena, io, tmp.dir);
        const head = try std.fmt.allocPrint(arena, "{s}-{s}-", .{ case.name, case.version });
        try testing.expect(std.mem.startsWith(u8, identity.hash, head));
        try testing.expect(isExactHash(identity.hash));

        try tmp.dir.writeFile(io, .{ .sub_path = "p.zon", .data = try std.fmt.allocPrint(
            arena,
            ".{{ .version = 1, .packages = .{{ .{{ .hash = \"{s}\" }} }} }}",
            .{identity.hash},
        ) });
        var out: Io.Writer.Allocating = .init(arena);
        var err: Io.Writer.Allocating = .init(arena);
        const code = try @import("cli.zig").run(.{
            .gpa = testing.allocator,
            .arena = arena,
            .io = io,
            .out = &out.writer,
            .err = &err.writer,
            .working_dir = try tmp.dir.realPathFileAlloc(io, ".", arena),
            .path_env = "",
            .home_dir = null,
        }, &.{ "check-policy", "p.zon" });
        try testing.expectEqualStrings("", err.written());
        try testing.expectEqual(@as(u8, 0), code);
    }

    // Names that validation rejects never get an identity.
    for ([_][]const u8{ "", "-", "-dep", "0dep", "a.b", "a/b", "a b", repeat("n", MAX_NAME_LEN + 1) }) |name| {
        const manifest: Manifest = .{ .name = name, .version = "1.0.0", .fingerprint = 1 };
        try testing.expectError(error.InvalidManifest, formatHash(arena, manifest, @splat(0), 0));
    }
}

const test_limits: ShapeLimits = .{ .tokens = 1024 * 1024, .nesting = 64, .chain = 128 };

test "shape check bounds every recursive construct" {
    const hostile = [_][:0]const u8{
        "const x = " ++ repeat("(", 200),
        "const x = " ++ repeat("[", 200),
        "const x = " ++ repeat("- ", 200) ++ "1;",
        "const x = " ++ repeat("!", 200) ++ "y;",
        "const x: " ++ repeat("?", 200) ++ "u8 = 1;",
        "const x: " ++ repeat("*const ", 200) ++ "u8 = 1;",
        "const x: " ++ repeat("[]", 200) ++ "u8 = 1;",
        "const x: " ++ repeat("error{A}!", 200) ++ "u8 = 1;",
        "const x: " ++ repeat("fn () ", 200) ++ "void = 1;",
        "const x = " ++ repeat("if (a) b else ", 200) ++ "c;",
        "const x = " ++ repeat("if (a) T{} + ", 200) ++ "c;",
        "test { " ++ repeat("for (a, b) |c, *d| ", 200) ++ "{} }",
        "test { " ++ repeat("defer ", 200) ++ "{} }",
        "test { " ++ repeat("if (a) {} else ", 200) ++ "{} }",
    };
    for (hostile) |source| {
        const violation = checkShape(source, test_limits) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(ShapeViolation.Kind.nesting, violation.kind);
    }
}

test "shape check resets between statements" {
    const clean = [_][:0]const u8{
        "test { " ++ repeat("if (a) {} ", 400) ++ "}",
        "test { " ++ repeat("x = -y; ", 400) ++ "}",
        "const t = .{ " ++ repeat("-1, ", 400) ++ "};",
        repeat("fn f(a: *u8) ?u8 { return 1; } ", 400),
    };
    for (clean) |source| try testing.expectEqual(@as(?ShapeViolation, null), checkShape(source, test_limits));
    const violation = checkShape("a b c d", .{ .tokens = 3, .nesting = 1, .chain = 1 }).?;
    try testing.expectEqual(ShapeViolation.Kind.token, violation.kind);
}

test "manifest parsing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const manifest = try parseManifest(testing.allocator, arena,
        \\.{ .name = .@"dep", .version = "0.1.0", .fingerprint = 0x10,
        \\   .dependencies = .{ .a = .{ .path = "../a" }, .b = .{ .url = "u", .hash = "h" } },
        \\   .paths = .{ "src/", "build.zig" } }
    );
    try testing.expectEqualStrings("dep", manifest.name);
    try testing.expectEqual(@as(u64, 0x10), manifest.fingerprint);
    try testing.expectEqual(@as(usize, 1), manifest.path_dependencies.len);
    try testing.expectEqualStrings("../a", manifest.path_dependencies[0]);
    try testing.expectEqual(@as(usize, 1), manifest.package_hashes.len);
    try testing.expectEqualStrings("h", manifest.package_hashes[0]);
    try testing.expect(isIncluded(manifest.paths, "src/x/y.zig"));
    try testing.expect(isIncluded(manifest.paths, "build.zig"));
    try testing.expect(!isIncluded(manifest.paths, "srcs/y.zig"));
    try testing.expectError(error.InvalidManifest, parseManifest(testing.allocator, arena, "1"));
    try testing.expectError(error.InvalidManifest, parseManifest(testing.allocator, arena, ".{ .name = 1 }"));
}

test "explicit empty paths include nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const head = ".{ .name = .dep, .version = \"0.1.0\", .fingerprint = 0xf81054302a90fc52";
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = head ++ ", .paths = .{} }" });
    const empty = try identifyPackage(testing.allocator, arena, io, tmp.dir);
    try testing.expectEqual(@as(usize, 0), empty.include_paths.?.len);
    try testing.expect(!empty.covers("build.zig"));

    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = head ++ " }" });
    const omitted = try identifyPackage(testing.allocator, arena, io, tmp.dir);
    try testing.expect(omitted.include_paths == null);
    try testing.expect(omitted.covers("build.zig"));

    const not_a_list = head ++ ", .paths = .{ .a = 1 } }";
    try testing.expectError(error.InvalidManifest, parseManifest(testing.allocator, arena, not_a_list));
}

test "computed hash matches zig fetch and changes with content" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ignored.txt", .data = "not in paths\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = test_manifest });
    const first = try identifyPackage(testing.allocator, arena, io, tmp.dir);
    try testing.expectEqualStrings(golden_hash, first.hash);
    try testing.expect(isExactHash(first.hash));
    try testing.expect(first.covers("src/root.zig"));
    try testing.expect(!first.covers("ignored.txt"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data = "pub const x = 2;\n" });
    const second = try identifyPackage(testing.allocator, arena, io, tmp.dir);
    try testing.expect(!std.mem.eql(u8, first.hash, second.hash));
}

const test_manifest =
    \\.{ .name = .dep, .version = "0.1.0", .fingerprint = 0xf81054302a90fc52, .paths = .{ "src", "build.zig.zon" } }
    \\
;
/// Printed by `zig fetch` 0.17.1 for the fixture above.
const golden_hash = "dep-0.1.0-UvyQKoAAAAC-Xz3Hlv2bdrQSz2YgwVTV0cUjdF05-tQb";
