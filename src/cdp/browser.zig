//! Starts a headless Chromium, and makes sure that nothing of it stays behind.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Io = std.Io;
const connection = @import("connection.zig");
const Page = @import("page.zig").Page;
const milliseconds = @import("websocket.zig").milliseconds;

/// Most bytes kept of what Chromium writes to stderr.
const MAX_LOG_BYTES: usize = 64 * 1024;
/// Longest time to wait for all processes of Chromium to leave.
const LEAVE_MS: u32 = 5_000;
const WIPE_TRIES: usize = 40;
const WIPE_PAUSE_MS: i64 = 50;

/// Names the executable instead of the usual places.
pub const env_name = "CHROME";

pub const Options = struct {
    /// Chromium to start. Null looks for one with `findExecutable`.
    executable: ?[]const u8 = null,
    /// Needed as root and in containers without user namespaces. Only for pages
    /// that you trust.
    has_no_sandbox: bool = false,
    /// Given to Chromium after the arguments of its own.
    extra_args: []const []const u8 = &.{},
    /// Directory for the profile, which is made there and removed in `deinit`.
    profile_parent: []const u8 = ".zig-cache/cdp",
    /// Limit for the start, and for each command of a page.
    timeout_ms: u32 = 30_000,
    /// Gets the last words of a Chromium that did not start.
    log: ?*Io.Writer = null,
};

pub const Browser = struct {
    gpa: Allocator,
    io: Io,
    process: std.process.Child,
    /// Absolute path of the directory that belongs to this browser alone.
    profile: []u8,
    stderr: *Stderr,
    port: u16,
    control: connection.Connection,
    timeout_ms: u32,

    /// Starts Chromium, which gets the environment `environ_map` as well.
    pub fn launch(gpa: Allocator, io: Io, environ_map: *const Environ.Map, options: Options) !Browser {
        const executable = if (options.executable) |path| try gpa.dupe(u8, path) else try findExecutable(gpa, io, environ_map);
        defer gpa.free(executable);
        const profile = try makeProfile(gpa, io, options.profile_parent);
        errdefer gpa.free(profile);
        errdefer wipe(io, profile);

        const profile_arg = try std.mem.concat(gpa, u8, &.{ "--user-data-dir=", profile });
        defer gpa.free(profile_arg);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, executable);
        try argv.appendSlice(gpa, &fixed_args);
        try argv.append(gpa, profile_arg);
        if (options.has_no_sandbox) try argv.append(gpa, "--no-sandbox");
        try argv.appendSlice(gpa, options.extra_args);
        try argv.append(gpa, "about:blank");
        var process = try std.process.spawn(io, .{
            .argv = argv.items,
            .environ_map = environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .pipe,
        });
        errdefer end(io, &process);

        const stderr = try gpa.create(Stderr);
        errdefer gpa.destroy(stderr);
        stderr.* = .{ .file = process.stderr.? };
        stderr.task = try io.concurrent(Stderr.drain, .{ stderr, io });
        // The task has to be over before `end` closes the pipe.
        errdefer stop(io, &process, stderr);

        const timeout = milliseconds(io, options.timeout_ms);
        const port, const path = stderr.waitForAddress(io, timeout) catch |err| {
            if (options.log) |log| try log.print("chromium: {t}: {s}\n{s}\n", .{ err, executable, stderr.text() });
            return err;
        };
        return .{
            .gpa = gpa,
            .io = io,
            .process = process,
            .profile = profile,
            .stderr = stderr,
            .port = port,
            .control = try .open(gpa, io, port, path, timeout),
            .timeout_ms = options.timeout_ms,
        };
    }

    /// Closes Chromium with all its processes, and removes the profile.
    pub fn deinit(self: *Browser) void {
        // Leaving in good order takes Chromium seconds, and saves a profile that is
        // about to be removed. Only where it cannot be killed at once is it asked.
        if (builtin.os.tag == .windows) _ = self.control.post("Browser.close", struct {}{}) catch {};
        stop(self.io, &self.process, self.stderr);
        end(self.io, &self.process);
        self.control.deinit();
        self.gpa.destroy(self.stderr);
        dropSocket(self.io, self.profile);
        wipe(self.io, self.profile);
        self.gpa.free(self.profile);
        self.* = undefined;
    }

    /// Opens an empty tab with cookies and storage of its own. Close it with `Page.deinit` before the browser.
    pub fn openPage(self: *Browser) !Page {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const timeout = milliseconds(self.io, self.timeout_ms);
        // Such a context lives in memory. The databases of a new profile are written
        // through to the disk first, which held up the first request for seconds.
        const context = try self.control.call(arena, "Target.createBrowserContext", struct {}{}, timeout, {});
        const context_id = connection.string(connection.member(context, "browserContextId")) orelse return error.UnexpectedReply;
        const made = try self.control.call(arena, "Target.createTarget", .{ .url = "about:blank", .browserContextId = context_id }, timeout, {});
        const target = connection.string(connection.member(made, "targetId")) orelse return error.UnexpectedReply;
        return Page.open(self.gpa, self.io, self.port, target, self.timeout_ms);
    }
};

/// The debugger listens on a port that the system picks.
const fixed_args = [_][]const u8{
    "--headless",
    "--remote-debugging-port=0",
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-background-networking",
    "--disable-background-timer-throttling",
    "--disable-backgrounding-occluded-windows",
    "--disable-breakpad",
    "--disable-component-update",
    "--disable-default-apps",
    "--disable-extensions",
    "--disable-renderer-backgrounding",
    "--disable-sync",
    "--force-color-profile=srgb",
    "--password-store=basic",
    "--use-mock-keychain",
    "--mute-audio",
    "--autoplay-policy=no-user-gesture-required",
    // WebGL without a graphics card.
    "--use-angle=swiftshader",
    "--enable-unsafe-swiftshader",
};

/// Kills Chromium if it is still there, and ends the task that reads its stderr.
fn stop(io: Io, process: *std.process.Child, stderr: *Stderr) void {
    if (!stderr.left.isSet()) {
        kill(process);
        // The helpers leave when they notice that the browser has gone, or on
        // Windows when it has done what it was asked.
        stderr.left.waitTimeout(io, milliseconds(io, LEAVE_MS)) catch {};
    }
    stderr.task.cancel(io);
}

/// `Child.kill` only asks, and then waits as long as it takes.
fn kill(process: *std.process.Child) void {
    if (builtin.os.tag == .windows) return;
    if (process.id) |id| _ = std.posix.system.kill(id, .KILL);
}

fn end(io: Io, process: *std.process.Child) void {
    kill(process);
    process.kill(io);
}

/// Reads stderr to its end. All processes of Chromium share it, so the end says
/// that the last one has gone.
const Stderr = struct {
    file: Io.File,
    task: Io.Future(void) = undefined,
    /// Set for the address, and when there is not going to be one.
    told: Io.Event = .unset,
    left: Io.Event = .unset,
    /// Written before `told` is set, and not after.
    address: ?struct { u16, []const u8 } = null,
    len: std.atomic.Value(usize) = .init(0),
    buffer: [MAX_LOG_BYTES]u8 = undefined,

    fn text(self: *const Stderr) []const u8 {
        return self.buffer[0..self.len.load(.acquire)];
    }

    fn drain(self: *Stderr, io: Io) void {
        defer self.left.set(io);
        defer self.told.set(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = self.file.readerStreaming(io, &read_buffer);
        var rest: [1024]u8 = undefined;
        while (true) {
            const len = self.len.raw;
            const is_full = len == self.buffer.len;
            const count = reader.interface.readSliceShort(if (is_full) &rest else self.buffer[len..][0..1]) catch return;
            if (count == 0) return;
            if (is_full) continue;
            self.len.store(len + count, .release);
            if (self.address != null or self.buffer[len] != '\n') continue;
            self.address = parseAddress(self.buffer[0..len]) orelse continue;
            self.told.set(io);
        }
    }

    fn waitForAddress(self: *Stderr, io: Io, timeout: Io.Timeout) !struct { u16, []const u8 } {
        try self.told.waitTimeout(io, timeout);
        const port, const path = self.address orelse return error.BrowserExited;
        return .{ port, path };
    }
};

/// The port and the path in the last line of `text`, if that line has them.
fn parseAddress(text: []const u8) ?struct { u16, []const u8 } {
    const line = std.mem.trimEnd(u8, text[if (std.mem.findScalarLast(u8, text, '\n')) |at| at + 1 else 0..], "\r");
    _, const address = std.mem.cut(u8, line, "DevTools listening on ws://") orelse return null;
    const slash = std.mem.findScalar(u8, address, '/') orelse return null;
    _, const port = std.mem.cutScalarLast(u8, address[0..slash], ':') orelse return null;
    return .{ std.fmt.parseInt(u16, port, 10) catch return null, address[slash..] };
}

fn makeProfile(gpa: Allocator, io: Io, parent: []const u8) ![]u8 {
    var token: [8]u8 = undefined;
    io.random(&token);
    const path = try std.fmt.allocPrint(gpa, "{s}/{x}", .{ parent, &token });
    defer gpa.free(path);
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, path);
    errdefer wipe(io, path);
    const real = try cwd.realPathFileAlloc(io, path, gpa);
    defer gpa.free(real);
    return gpa.dupe(u8, real);
}

/// Some builds of Chromium keep the socket that finds a second start of the same
/// profile in a directory of its own elsewhere, and leave it there when killed.
fn dropSocket(io: Io, profile: []const u8) void {
    const name = "SingletonSocket";
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const link = std.mem.print(&path_buffer, "{s}/" ++ name, .{profile}) catch return;
    var target_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = Io.Dir.cwd().readLink(io, link, &target_buffer) catch return;
    const target = target_buffer[0..len];
    if (!std.fs.path.isAbsolute(target) or !std.mem.eql(u8, std.fs.path.basename(target), name)) return;
    const parent = std.fs.path.dirname(target) orelse return;
    var dir = Io.Dir.cwd().openDir(io, parent, .{}) catch return;
    for ([_][]const u8{ name, "SingletonCookie" }) |own| dir.deleteFile(io, own) catch {};
    dir.close(io);
    // Stays if there is anything else in it.
    Io.Dir.cwd().deleteDir(io, parent) catch {};
}

fn wipe(io: Io, profile: []const u8) void {
    var tries: usize = 1;
    while (true) : (tries += 1) {
        Io.Dir.cwd().deleteTree(io, profile) catch |err| {
            // Some systems let go of a file only some time after its process ended.
            if (tries == WIPE_TRIES) return std.log.warn("the browser profile {s} stays behind: {t}", .{ profile, err });
            io.sleep(.fromMilliseconds(WIPE_PAUSE_MS), .awake) catch return;
            continue;
        };
        return;
    }
}

const path_names = switch (builtin.os.tag) {
    .windows => [_][]const u8{ "chrome.exe", "chromium.exe", "msedge.exe" },
    else => [_][]const u8{ "google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "chrome", "chrome-headless-shell", "microsoft-edge" },
};

/// A path below the directory that an environment variable names, or absolute.
const Place = struct { ?[]const u8, []const u8 };

const places = switch (builtin.os.tag) {
    .windows => [_]Place{
        .{ "ProgramFiles", "Google\\Chrome\\Application\\chrome.exe" },
        .{ "ProgramFiles(x86)", "Google\\Chrome\\Application\\chrome.exe" },
        .{ "LocalAppData", "Google\\Chrome\\Application\\chrome.exe" },
        .{ "LocalAppData", "Chromium\\Application\\chrome.exe" },
        .{ "ProgramFiles(x86)", "Microsoft\\Edge\\Application\\msedge.exe" },
        .{ "ProgramFiles", "Microsoft\\Edge\\Application\\msedge.exe" },
    },
    .macos => [_]Place{
        .{ null, "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" },
        .{ null, "/Applications/Chromium.app/Contents/MacOS/Chromium" },
        .{ "HOME", "Applications/Google Chrome.app/Contents/MacOS/Google Chrome" },
        .{ "HOME", "Applications/Chromium.app/Contents/MacOS/Chromium" },
        .{ null, "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" },
    },
    else => [_]Place{
        .{ null, "/opt/google/chrome/chrome" },
        .{ null, "/usr/bin/google-chrome" },
        .{ null, "/usr/bin/chromium" },
        .{ null, "/usr/bin/chromium-browser" },
        .{ null, "/usr/lib/chromium/chromium" },
        .{ null, "/snap/bin/chromium" },
    },
};

/// The Chromium that `CHROME` names, or else the first one in `PATH` or in the
/// usual places. The caller frees the path.
pub fn findExecutable(gpa: Allocator, io: Io, environ_map: *const Environ.Map) ![]u8 {
    if (environ_map.get(env_name)) |named| if (named.len > 0) {
        if (std.mem.findAny(u8, named, "/\\") != null) return if (isExecutable(io, named)) gpa.dupe(u8, named) else error.BrowserNotFound;
        return try inPath(gpa, io, environ_map, named) orelse error.BrowserNotFound;
    };
    for (path_names) |name| if (try inPath(gpa, io, environ_map, name)) |found| return found;
    for (places) |place| {
        const base = if (place[0]) |name| environ_map.get(name) orelse continue else "";
        const path = if (base.len == 0) try gpa.dupe(u8, place[1]) else try std.fs.path.join(gpa, &.{ base, place[1] });
        if (isExecutable(io, path)) return path;
        gpa.free(path);
    }
    return error.BrowserNotFound;
}

fn inPath(gpa: Allocator, io: Io, environ_map: *const Environ.Map, name: []const u8) Allocator.Error!?[]u8 {
    var dirs = std.mem.tokenizeScalar(u8, environ_map.get("PATH") orelse return null, std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        const path = try std.fs.path.join(gpa, &.{ dir, name });
        if (isExecutable(io, path)) return path;
        gpa.free(path);
    }
    return null;
}

fn isExecutable(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

const testing = std.testing;

test "the address is found in the last line" {
    const port, const path = parseAddress("[1:2] some warning\nDevTools listening on ws://127.0.0.1:4321/devtools/browser/ab-c\r").?;
    try testing.expectEqual(4321, port);
    try testing.expectEqualStrings("/devtools/browser/ab-c", path);
    for ([_][]const u8{ "", "DevTools listening on ws://127.0.0.1", "DevTools listening on ws://127.0.0.1:x/a", "DevTools listening on ws://127.0.0.1:1/a\nlast" }) |text| {
        try testing.expectEqual(null, parseAddress(text));
    }
}

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    environ: Environ.Map,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator), .environ = .init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.environ.deinit();
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A program that is only a script.
    fn program(self: *Fixture, name: []const u8, script: []const u8) ![]u8 {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = script, .flags = .{ .permissions = .executable_file } });
        return std.fs.path.join(testing.allocator, &.{ self.root, name });
    }
};

test "CHROME comes first, then PATH, and a wrong CHROME is an error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const chromium = try fixture.program("chromium", "");
    defer testing.allocator.free(chromium);
    const own = try fixture.program("my-browser", "");
    defer testing.allocator.free(own);
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "google-chrome", .data = "not executable" });

    try fixture.environ.put("PATH", fixture.root);
    for ([_]struct { []const u8, []const u8 }{ .{ "", chromium }, .{ "my-browser", own }, .{ own, own } }) |case| {
        try fixture.environ.put(env_name, case[0]);
        const found = try findExecutable(testing.allocator, testing.io, &fixture.environ);
        defer testing.allocator.free(found);
        try testing.expectEqualStrings(case[1], found);
    }
    for ([_][]const u8{ "no-such-browser", "/no/such/browser", fixture.root }) |name| {
        try fixture.environ.put(env_name, name);
        try testing.expectError(error.BrowserNotFound, findExecutable(testing.allocator, testing.io, &fixture.environ));
    }
}

test "the socket directory of a killed browser is removed, unless it holds more" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    const socket = try std.fs.path.join(testing.allocator, &.{ fixture.root, "elsewhere", "SingletonSocket" });
    defer testing.allocator.free(socket);
    const profile = try std.fs.path.join(testing.allocator, &.{ fixture.root, "profile" });
    defer testing.allocator.free(profile);
    try dir.createDirPath(testing.io, "profile");
    dropSocket(testing.io, profile);
    try dir.symLink(testing.io, socket, "profile/SingletonSocket", .{});
    for ([_]bool{ true, false }) |has_more| {
        try dir.createDirPath(testing.io, "elsewhere");
        for ([_][]const u8{ "elsewhere/SingletonSocket", "elsewhere/SingletonCookie" }) |path| try dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
        if (has_more) try dir.writeFile(testing.io, .{ .sub_path = "elsewhere/more", .data = "" });
        dropSocket(testing.io, profile);
        if (!has_more) break;
        try dir.access(testing.io, "elsewhere/more", .{});
        try testing.expectError(error.FileNotFound, dir.access(testing.io, "elsewhere/SingletonSocket", .{}));
        try dir.deleteFile(testing.io, "elsewhere/more");
    }
    try testing.expectError(error.FileNotFound, dir.access(testing.io, "elsewhere", .{}));
}

test "a browser that does not start says why and leaves nothing behind" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const parent = try std.fs.path.join(testing.allocator, &.{ fixture.root, "profiles" });
    defer testing.allocator.free(parent);
    for ([_]struct { []const u8, u32, anyerror, []const u8 }{
        .{ "#!/bin/sh\necho no usable sandbox >&2\nexit 1\n", 10_000, error.BrowserExited, "no usable sandbox" },
        .{ "#!/bin/sh\necho thinking >&2\nexec sleep 60\n", 300, error.Timeout, "thinking" },
    }) |case| {
        const path = try fixture.program("broken", case[0]);
        defer testing.allocator.free(path);
        var log: Io.Writer.Allocating = .init(testing.allocator);
        defer log.deinit();
        const result = Browser.launch(testing.allocator, testing.io, &fixture.environ, .{ .executable = path, .timeout_ms = case[1], .profile_parent = parent, .log = &log.writer });
        try testing.expectError(case[2], result);
        try testing.expect(std.mem.find(u8, log.written(), case[3]) != null);
        var profiles = try Io.Dir.cwd().openDir(testing.io, parent, .{ .iterate = true });
        defer profiles.close(testing.io);
        var entries = profiles.iterate();
        try testing.expectEqual(null, try entries.next(testing.io));
    }
}
