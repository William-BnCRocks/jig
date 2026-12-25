//! Serves files to a browser on a loopback port, and remembers what it asked for.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const net = Io.net;
const Header = std.http.Header;

/// Largest file served.
pub const MAX_FILE_BYTES: usize = 512 * 1024 * 1024;
/// Most requests remembered. Later ones are answered and only counted.
pub const MAX_REQUESTS: usize = 64 * 1024;
const HEAD_BYTES: usize = 32 * 1024;
const WRITE_BYTES: usize = 16 * 1024;

/// With these a page may use `SharedArrayBuffer` and threads.
pub const cross_origin_isolation = [_]Header{
    .{ .name = "Cross-Origin-Opener-Policy", .value = "same-origin" },
    .{ .name = "Cross-Origin-Embedder-Policy", .value = "require-corp" },
};

/// A file that is not on disk.
pub const MemoryFile = struct {
    /// Path from the root, without a `/` at the start.
    path: []const u8,
    body: []const u8,
    /// Defaults to what the extension says.
    content_type: ?[]const u8 = null,
};

pub const Options = struct {
    /// Directory to serve. It must have been opened by the caller, who keeps it
    /// open until `deinit`.
    dir: ?Io.Dir = null,
    /// Found before files in `dir`. They must outlive the server.
    files: []const MemoryFile = &.{},
    /// Added to every response. One that the server sets itself replaces it.
    headers: []const Header = &.{},
    /// Answer 404 for `/` and `/docs/` instead of their `index.html`, as plain
    /// file hosts do. A page that works here links to every file by its name.
    has_no_directory_index: bool = false,
    /// 0 takes any free port.
    port: u16 = 0,
};

pub const Request = struct {
    method: std.http.Method,
    /// Path and query, as the browser sent them.
    target: []const u8,
    status: std.http.Status,
};

/// Serves the directory at `path`. Free it with `deinit`.
pub fn serveDir(gpa: Allocator, io: Io, path: []const u8, headers: []const Header) !*Server {
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    errdefer dir.close(io);
    const server = try Server.start(gpa, io, .{ .dir = dir, .headers = headers });
    server.owns_dir = true;
    return server;
}

/// Serves files from memory. Free it with `deinit`.
pub fn serveFiles(gpa: Allocator, io: Io, files: []const MemoryFile, headers: []const Header) !*Server {
    return Server.start(gpa, io, .{ .files = files, .headers = headers });
}

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    options: Options,
    owns_dir: bool = false,
    /// Holds the headers and the requests.
    arena: std.heap.ArenaAllocator,
    listener: net.Server,
    port: u16,
    accepting: Io.Future(void) = undefined,
    connections: Io.Group = .init,
    mutex: Io.Mutex = .init,
    log: std.ArrayList(Request) = .empty,
    dropped: usize = 0,

    pub fn start(gpa: Allocator, io: Io, options: Options) !*Server {
        for (options.headers) |header| if (!isValidHeader(header)) return error.InvalidHeader;
        const self = try gpa.create(Server);
        errdefer gpa.destroy(self);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const headers = try arena.allocator().alloc(Header, options.headers.len);
        for (headers, options.headers) |*own, header| own.* = .{
            .name = try arena.allocator().dupe(u8, header.name),
            .value = try arena.allocator().dupe(u8, header.value),
        };
        const address: net.IpAddress = .{ .ip4 = .loopback(options.port) };
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        self.* = .{ .gpa = gpa, .io = io, .options = options, .arena = arena, .listener = listener, .port = listener.socket.address.getPort() };
        self.options.headers = headers;
        self.accepting = try io.concurrent(accept, .{self});
        return self;
    }

    /// Ends every connection and frees the server.
    pub fn deinit(self: *Server) void {
        const gpa = self.gpa;
        self.accepting.cancel(self.io);
        self.connections.cancel(self.io);
        self.listener.deinit(self.io);
        if (self.owns_dir) self.options.dir.?.close(self.io);
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn assertInvariants(self: *const Server) void {
        std.debug.assert(self.log.items.len <= MAX_REQUESTS);
        std.debug.assert(self.dropped == 0 or self.log.items.len == MAX_REQUESTS);
    }

    /// The address of `path`, which starts with a `/`. The caller frees it.
    pub fn url(self: *const Server, gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}{s}", .{ self.port, path });
    }

    /// A copy of all requests so far, oldest first. Each one is there before its
    /// response is sent.
    pub fn requests(self: *Server, arena: Allocator) Allocator.Error![]const Request {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const out = try arena.dupe(Request, self.log.items);
        for (out) |*request| request.target = try arena.dupe(u8, request.target);
        return out;
    }

    /// How many requests there were for exactly `target`.
    pub fn requestCount(self: *Server, target: []const u8) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var count: usize = 0;
        for (self.log.items) |request| count += @intFromBool(std.mem.eql(u8, request.target, target));
        return count;
    }

    pub fn clearRequests(self: *Server) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.log.clearRetainingCapacity();
        self.dropped = 0;
    }

    fn remember(self: *Server, method: std.http.Method, target: []const u8, status: std.http.Status) Allocator.Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        defer self.assertInvariants();
        if (self.log.items.len == MAX_REQUESTS) {
            self.dropped += 1;
            return;
        }
        const arena = self.arena.allocator();
        try self.log.append(arena, .{ .method = method, .target = try arena.dupe(u8, target), .status = status });
    }

    fn accept(self: *Server) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.ConnectionAborted => continue,
                error.Canceled => return,
                else => return std.log.err("the file server stopped: {t}", .{err}),
            };
            // A browser holds idle connections open, so each one gets its own task.
            self.connections.concurrent(self.io, serve, .{ self, stream }) catch {
                std.log.err("the file server has no task left for a connection", .{});
                stream.close(self.io);
            };
        }
    }

    fn serve(self: *Server, stream: net.Stream) void {
        defer stream.close(self.io);
        const buffers = self.gpa.create(struct { in: [HEAD_BYTES]u8, out: [WRITE_BYTES]u8 }) catch return;
        defer self.gpa.destroy(buffers);
        var reader = stream.reader(self.io, &buffers.in);
        var writer = stream.writer(self.io, &buffers.out);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        while (http.reader.state == .ready) {
            // A connection that ends or breaks is the browser's business.
            var request = http.receiveHead() catch return;
            self.answer(scratch.allocator(), &request) catch return;
            _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
        }
    }

    fn answer(self: *Server, arena: Allocator, request: *std.http.Server.Request) !void {
        const response = try self.respondTo(arena, request.head.method, request.head.target);
        try self.remember(request.head.method, request.head.target, response.status);
        var headers: std.ArrayList(Header) = .empty;
        if (response.content_type) |value| try headers.append(arena, .{ .name = "Content-Type", .value = value });
        if (response.location) |value| try headers.append(arena, .{ .name = "Location", .value = value });
        const own = headers.items.len;
        for (self.options.headers) |header| {
            for (headers.items[0..own]) |set| {
                if (std.ascii.eqlIgnoreCase(set.name, header.name)) break;
            } else try headers.append(arena, header);
        }
        if (!hasHeader(self.options.headers, "cache-control")) try headers.append(arena, .{ .name = "Cache-Control", .value = "no-store" });
        try request.respond(response.body, .{ .status = response.status, .extra_headers = headers.items });
    }

    const Response = struct {
        status: std.http.Status,
        body: []const u8 = "",
        content_type: ?[]const u8 = null,
        location: ?[]const u8 = null,
    };

    fn respondTo(self: *Server, arena: Allocator, method: std.http.Method, target: []const u8) !Response {
        if (method != .GET and method != .HEAD) return plain(.method_not_allowed);
        const path = switch (try route(arena, target, !self.options.has_no_directory_index)) {
            .file => |path| path,
            .missing => return plain(.not_found),
            .invalid => return plain(.bad_request),
        };
        var is_dir = false;
        for (self.options.files) |file| {
            if (std.mem.eql(u8, file.path, path)) return .{ .status = .ok, .body = file.body, .content_type = file.content_type orelse contentType(path) };
            if (file.path.len > path.len and file.path[path.len] == '/' and std.mem.startsWith(u8, file.path, path)) is_dir = true;
        }
        if (self.options.dir) |dir| {
            if (dir.readFileAlloc(self.io, path, arena, .limited(MAX_FILE_BYTES))) |body| {
                return .{ .status = .ok, .body = body, .content_type = contentType(path) };
            } else |err| switch (err) {
                error.IsDir => is_dir = true,
                error.FileNotFound, error.NotDir, error.BadPathName, error.NameTooLong => {},
                error.OutOfMemory, error.Canceled => |e| return e,
                else => {
                    std.log.err("the file server cannot read {s}: {t}", .{ path, err });
                    return plain(.internal_server_error);
                },
            }
        }
        if (is_dir and !self.options.has_no_directory_index) {
            const bare, const query = std.mem.cutScalar(u8, target, '?') orelse .{ target, "" };
            return .{
                .status = .moved_permanently,
                .location = try std.mem.concat(arena, u8, &.{ bare, "/", if (query.len > 0) "?" else "", query }),
            };
        }
        // Browsers ask for it on their own, and a 404 would look like an error of the page.
        return if (std.mem.eql(u8, path, "favicon.ico")) .{ .status = .no_content } else plain(.not_found);
    }

    fn plain(status: std.http.Status) Response {
        return .{ .status = status, .body = status.phrase() orelse "", .content_type = "text/plain; charset=utf-8" };
    }
};

fn hasHeader(headers: []const Header, name: []const u8) bool {
    return for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) break true;
    } else false;
}

fn isValidHeader(header: Header) bool {
    if (header.name.len == 0) return false;
    for (header.name) |byte| if (byte <= ' ' or byte >= 0x7f or byte == ':') return false;
    return std.mem.findAny(u8, header.value, "\r\n\x00") == null;
}

const content_types = [_]struct { []const u8, []const u8 }{
    .{ ".html", "text/html; charset=utf-8" },
    .{ ".htm", "text/html; charset=utf-8" },
    .{ ".js", "text/javascript" },
    .{ ".mjs", "text/javascript" },
    .{ ".css", "text/css; charset=utf-8" },
    .{ ".wasm", "application/wasm" },
    .{ ".json", "application/json" },
    .{ ".map", "application/json" },
    .{ ".webmanifest", "application/manifest+json" },
    .{ ".txt", "text/plain; charset=utf-8" },
    .{ ".xml", "text/xml" },
    .{ ".svg", "image/svg+xml" },
    .{ ".png", "image/png" },
    .{ ".jpg", "image/jpeg" },
    .{ ".jpeg", "image/jpeg" },
    .{ ".gif", "image/gif" },
    .{ ".webp", "image/webp" },
    .{ ".avif", "image/avif" },
    .{ ".ico", "image/x-icon" },
    .{ ".wav", "audio/wav" },
    .{ ".mp3", "audio/mpeg" },
    .{ ".ogg", "audio/ogg" },
    .{ ".mp4", "video/mp4" },
    .{ ".webm", "video/webm" },
    .{ ".woff", "font/woff" },
    .{ ".woff2", "font/woff2" },
    .{ ".ttf", "font/ttf" },
    .{ ".pdf", "application/pdf" },
};

pub fn contentType(path: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    return for (content_types) |known| {
        if (std.ascii.eqlIgnoreCase(known[0], extension)) break known[1];
    } else "application/octet-stream";
}

pub const Route = union(enum) {
    /// Path from the root, without a `/` at the start.
    file: []const u8,
    /// A directory, and those have no index.
    missing,
    invalid,
};

/// The file that `target` asks for. No path leaves the root.
pub fn route(arena: Allocator, target: []const u8, has_index: bool) Allocator.Error!Route {
    const raw = target[0 .. std.mem.findAny(u8, target, "?#") orelse target.len];
    if (raw.len == 0 or raw[0] != '/') return .invalid;
    var path: std.ArrayList(u8) = try .initCapacity(arena, raw.len + "index.html".len);
    var index: usize = 1;
    while (index < raw.len) : (index += 1) {
        const byte = if (raw[index] != '%') raw[index] else decoded: {
            if (raw.len - index < 3) return .invalid;
            const value = std.fmt.parseInt(u8, raw[index + 1 ..][0..2], 16) catch return .invalid;
            if (raw[index + 1] == '+' or raw[index + 1] == '-') return .invalid;
            index += 2;
            break :decoded value;
        };
        // A drive, a stream or a separator on some systems.
        if (byte < ' ' or byte == '\\' or byte == ':') return .invalid;
        path.appendAssumeCapacity(byte);
    }
    const is_dir = path.items.len == 0 or path.items[path.items.len - 1] == '/';
    var parts = std.mem.splitScalar(u8, if (is_dir) path.items[0..path.items.len -| 1] else path.items, '/');
    if (path.items.len > 0) while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return .invalid;
    };
    if (is_dir) {
        if (!has_index) return .missing;
        path.appendSliceAssumeCapacity("index.html");
    }
    return .{ .file = path.items };
}

const testing = std.testing;

test "the type follows the extension" {
    try testing.expectEqualStrings("application/wasm", contentType("a/game.wasm"));
    try testing.expectEqualStrings("text/javascript", contentType("a.js"));
    try testing.expectEqualStrings("text/javascript", contentType("a.min.MJS"));
    try testing.expectEqualStrings("text/html; charset=utf-8", contentType("index.html"));
    try testing.expectEqualStrings("application/octet-stream", contentType("a.d/LICENSE"));
}

test "a target is a file below the root, or nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, []const u8 }{
        .{ "/", "index.html" },
        .{ "/?a=1", "index.html" },
        .{ "/docs/", "docs/index.html" },
        .{ "/docs", "docs" },
        .{ "/a%20b/c.js?v=../2#x", "a b/c.js" },
        .{ "/.well-known/x", ".well-known/x" },
        .{ "/a..b", "a..b" },
    }) |case| try testing.expectEqualStrings(case[1], (try route(arena, case[0], true)).file);
    for ([_][]const u8{ "", "a", "*", "/..", "/../a", "/a/../b", "/%2e%2e/a", "/a/%2e./b", "/./a", "//a", "//", "/a//b", "/a\\b", "/%5c", "/c:/x", "/%", "/%2", "/%zz", "/%+1", "/%00", "/a%0a" }) |target| {
        try testing.expectEqual(Route.invalid, try route(arena, target, true));
    }
    for ([_][]const u8{ "/", "/docs/", "/?x" }) |target| try testing.expectEqual(Route.missing, try route(arena, target, false));
    try testing.expectEqualStrings("index.html", (try route(arena, "/index.html", false)).file);
}

/// One response, read to its end.
fn fetch(arena: Allocator, server: *const Server, method: []const u8, target: []const u8) ![]const u8 {
    const address: net.IpAddress = .{ .ip4 = .loopback(server.port) };
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var writer = stream.writer(testing.io, &.{});
    try writer.interface.print("{s} {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", .{ method, target });
    var reader = stream.reader(testing.io, &.{});
    return reader.interface.allocRemaining(arena, .limited(1024 * 1024));
}

fn expectParts(text: []const u8, parts: []const []const u8) !void {
    for (parts) |part| {
        errdefer std.debug.print("missing '{s}' in:\n{s}\n", .{ part, text });
        try testing.expect(std.mem.find(u8, text, part) != null);
    }
}

test "files, headers, redirects and the log" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "docs");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "docs/index.html", .data = "from disk" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.wasm", .data = "\x00asm" });

    const server = try Server.start(testing.allocator, testing.io, .{
        .dir = tmp.dir,
        .files = &.{ .{ .path = "index.html", .body = "from memory" }, .{ .path = "gen/index.html", .body = "generated" } },
        .headers = &(cross_origin_isolation ++ .{ Header{ .name = "X-Test", .value = "1" }, Header{ .name = "content-type", .value = "text/wrong" } }),
    });
    defer server.deinit();

    const home = try fetch(arena, server, "GET", "/");
    try expectParts(home, &.{ "HTTP/1.1 200 OK\r\n", "Content-Type: text/html; charset=utf-8\r\n", "Cross-Origin-Opener-Policy: same-origin\r\n", "Cross-Origin-Embedder-Policy: require-corp\r\n", "X-Test: 1\r\n", "Cache-Control: no-store\r\n", "\r\n\r\nfrom memory" });
    try testing.expectEqual(null, std.mem.find(u8, home, "text/wrong"));
    try expectParts(try fetch(arena, server, "GET", "/a.wasm?v=1"), &.{ "200 OK", "Content-Type: application/wasm\r\n", "\r\n\r\n\x00asm" });
    const head = try fetch(arena, server, "HEAD", "/a.wasm");
    try expectParts(head, &.{ "200 OK", "content-length: 4\r\n" });
    try testing.expectStringEndsWith(head, "\r\n\r\n");
    try expectParts(try fetch(arena, server, "GET", "/docs?x=1"), &.{ "301 Moved Permanently", "Location: /docs/?x=1\r\n" });
    try expectParts(try fetch(arena, server, "GET", "/gen"), &.{ "301 Moved Permanently", "Location: /gen/\r\n" });
    try expectParts(try fetch(arena, server, "GET", "/docs/"), &.{ "200 OK", "from disk" });
    try expectParts(try fetch(arena, server, "GET", "/none.js"), &.{ "404 Not Found", "X-Test: 1\r\n" });
    try expectParts(try fetch(arena, server, "GET", "/%2e%2e/build.zig"), &.{"400 Bad Request"});
    try expectParts(try fetch(arena, server, "DELETE", "/a.wasm"), &.{"405 Method Not Allowed"});
    try expectParts(try fetch(arena, server, "GET", "/favicon.ico"), &.{"204 No Content"});

    const log = try server.requests(arena);
    try testing.expectEqual(10, log.len);
    try testing.expectEqualDeep(Request{ .method = .GET, .target = "/a.wasm?v=1", .status = .ok }, log[1]);
    try testing.expectEqualDeep(Request{ .method = .GET, .target = "/none.js", .status = .not_found }, log[6]);
    try testing.expectEqual(1, server.requestCount("/docs/"));
    try testing.expectEqual(0, server.requestCount("/docs"));
    server.clearRequests();
    try testing.expectEqual(0, (try server.requests(arena)).len);
}

test "without a directory index only files are found" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const server = try Server.start(testing.allocator, testing.io, .{
        .files = &.{ .{ .path = "index.html", .body = "home" }, .{ .path = "docs/index.html", .body = "docs" } },
        .has_no_directory_index = true,
    });
    defer server.deinit();
    for ([_][]const u8{ "/", "/docs/", "/docs" }) |target| try expectParts(try fetch(arena, server, "GET", target), &.{"404 Not Found"});
    try expectParts(try fetch(arena, server, "GET", "/index.html"), &.{ "200 OK", "home" });
    try expectParts(try fetch(arena, server, "GET", "/docs/index.html"), &.{ "200 OK", "docs" });
}

test "one connection serves several requests, and an idle one does not hold up the end" {
    const server = try serveFiles(testing.allocator, testing.io, &.{.{ .path = "a.txt", .body = "abc" }}, &.{});
    defer server.deinit();
    const address: net.IpAddress = .{ .ip4 = .loopback(server.port) };
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var writer = stream.writer(testing.io, &.{});
    var buffer: [1024]u8 = undefined;
    var reader = stream.reader(testing.io, &buffer);
    for (0..2) |_| {
        try writer.interface.writeAll("GET /a.txt HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        while (std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n").len > 0) {}
        try testing.expectEqualStrings("abc", try reader.interface.take(3));
    }
    try testing.expectEqual(2, server.requestCount("/a.txt"));
}

test "a header that could split the response is refused" {
    for ([_]Header{ .{ .name = "", .value = "a" }, .{ .name = "a b", .value = "a" }, .{ .name = "a", .value = "b\r\nc: d" } }) |header| {
        try testing.expectError(error.InvalidHeader, Server.start(testing.allocator, testing.io, .{ .headers = &.{header} }));
    }
}

test "a directory is served by its path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.css", .data = "x" });
    const server = try serveDir(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", arena), &.{});
    defer server.deinit();
    try expectParts(try fetch(arena, server, "GET", "/a.css"), &.{ "200 OK", "text/css" });
    try testing.expectError(error.FileNotFound, serveDir(testing.allocator, testing.io, "no/such/dir", &.{}));
}
