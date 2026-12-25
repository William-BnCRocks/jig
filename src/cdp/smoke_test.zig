//! Runs the harness with a real Chromium, see `zig build test-browser`.

const std = @import("std");
const builtin = @import("builtin");
const cdp = @import("jig").cdp;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;

const profile_parent = ".zig-cache/cdp-smoke";

const index_page =
    \\<!doctype html>
    \\<html><head><title>first</title>
    \\<style>body { margin: 0; background: #08f } #far { margin-top: 3000px } #under { position: relative } #over { position: absolute; inset: 0 }</style>
    \\</head><body>
    \\<button id="go">go</button> <input id="field"> <button id="gone" style="display: none">x</button>
    \\<div id="under"><button id="below">y</button><div id="over"></div></div>
    \\<button id="far">far</button>
    \\<script src="app.js"></script>
    \\</body></html>
;

const app_script =
    \\window.clicks = [];
    \\for (const id of ["go", "far"]) document.getElementById(id).addEventListener("click", (event) => clicks.push([id, event.isTrusted]));
    \\window.keys = [];
    \\addEventListener("keydown", (event) => keys.push([event.key, event.code, event.keyCode]));
    \\setTimeout(() => { window.late = true; }, 150);
;

const files = [_]cdp.static_server.MemoryFile{
    .{ .path = "index.html", .body = index_page },
    .{ .path = "app.js", .body = app_script },
    .{ .path = "next/index.html", .body = "<!doctype html><title>second</title><p id=here>next</p>" },
    .{ .path = "moved.html", .body = "<!doctype html><title>moved</title><script>location.replace('next/')</script>" },
    .{ .path = "broken.html", .body = "<!doctype html><title>broken</title><script>console.log('fine'); console.error('bad', 7, { a: 1 }); Promise.reject(new Error('lost')); throw new TypeError('oops');</script><script src=missing.js></script>" },
};

const Stand = struct {
    server: *cdp.Server,
    browser: cdp.Browser,
    page: cdp.Page,

    fn init() !Stand {
        const server = try cdp.serveFiles(testing.allocator, testing.io, &files, &cdp.static_server.cross_origin_isolation);
        errdefer server.deinit();
        var browser = try launch();
        errdefer browser.deinit();
        return .{ .server = server, .browser = browser, .page = try browser.openPage() };
    }

    fn deinit(self: *Stand) void {
        self.page.deinit();
        self.browser.deinit();
        self.server.deinit();
    }

    fn goTo(self: *Stand, path: []const u8) !void {
        const url = try self.server.url(testing.allocator, path);
        defer testing.allocator.free(url);
        try self.page.navigate(url);
    }

    fn expect(self: *Stand, expression: []const u8, json: []const u8) !void {
        errdefer std.debug.print("{s}: {s}\n", .{ expression, self.page.problem() });
        const text = try self.page.evalJson(expression);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(json, text);
    }
};

fn launch() !cdp.Browser {
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    var stderr = Io.File.stderr().writerStreaming(testing.io, &.{});
    return cdp.Browser.launch(testing.allocator, testing.io, &environ, .{
        // The only pages are the ones above.
        .has_no_sandbox = true,
        .profile_parent = profile_parent,
        .log = &stderr.interface,
    });
}

test "a page is loaded, read, clicked and typed into" {
    var stand: Stand = try .init();
    defer stand.deinit();
    const page = &stand.page;
    try stand.goTo("/");
    try stand.expect("document.title", "\"first\"");
    try stand.expect("document.readyState", "\"complete\"");
    try stand.expect("crossOriginIsolated", "true");
    try stand.expect("fetch('/').then((r) => [r.headers.get('cross-origin-opener-policy'), r.headers.get('cross-origin-embedder-policy')])", "[\"same-origin\",\"require-corp\"]");
    try testing.expectEqual(2, stand.server.requestCount("/"));
    try testing.expectEqual(1, stand.server.requestCount("/app.js"));

    try page.waitForFunction("window.late", 10_000);
    try page.waitForFunction("() => Promise.resolve(late) // a comment", 10_000);
    try testing.expectError(error.Timeout, page.waitForFunction("window.never", 100));
    try testing.expectError(error.Timeout, page.waitForFunction("new Promise(() => {})", 100));

    try page.clickSelector("#go");
    try page.clickSelector("#far");
    try stand.expect("clicks", "[[\"go\",true],[\"far\",true]]");
    try testing.expectError(error.ElementNotFound, page.clickSelector("#none"));
    try testing.expectEqualStrings("#none: nothing matches", page.problem());
    try testing.expectError(error.ElementNotClickable, page.clickSelector("#gone"));
    try testing.expectError(error.ElementNotClickable, page.clickSelector("#below"));
    try testing.expectEqualStrings("#below: <div> covers it", page.problem());

    try page.clickSelector("#field");
    try page.dispatchKey("h", "KeyH");
    try page.dispatchKey("é", "");
    try page.dispatchKey("ArrowLeft", "ArrowLeft");
    try page.dispatchKey("!", "Digit1");
    try stand.expect("document.getElementById('field').value", "\"h!é\"");
    try stand.expect("keys", "[[\"h\",\"KeyH\",72],[\"é\",\"\",0],[\"ArrowLeft\",\"ArrowLeft\",37],[\"!\",\"Digit1\",49]]");
    try testing.expectEqual(0, (try page.errors()).len);
}

test "values and exceptions come back from scripts" {
    var stand: Stand = try .init();
    defer stand.deinit();
    const page = &stand.page;
    for ([_][2][]const u8{
        .{ "undefined", "null" },                                         .{ "[1, 'a\\n', null, 0.1]", "[1,\"a\\n\",null,0.1]" }, .{ "NaN", "null" }, .{ "-0", "0" },
        .{ "({ big: 9007199254740991 })", "{\"big\":9007199254740991}" },
        .{ "Promise.resolve('é')", "\"é\"" },
    }) |case| try stand.expect(case[0], case[1]);

    const parsed = try page.eval(struct { a: u8, b: []const u8 }, "({ a: 3, b: 'x', c: 1 })");
    defer parsed.deinit();
    try testing.expectEqual(3, parsed.value.a);
    try testing.expectEqualStrings("x", parsed.value.b);

    for ([_][2][]const u8{
        .{ "null.x", "TypeError: Cannot read properties of null" },
        .{ "1 +", "SyntaxError: Unexpected end of input" },
        .{ "Promise.reject(new RangeError('far'))", "RangeError: far" },
        .{ "(() => { throw 'plain' })()", "Uncaught plain" },
        .{ "10n", "JSON has no BigInt" },
    }) |case| {
        try testing.expectError(error.ScriptFailed, page.evalJson(case[0]));
        try testing.expectStringStartsWith(page.problem(), case[1]);
    }
    try testing.expectError(error.ScriptFailed, page.waitForFunction("nothing.here", 10_000));
    // A dialog would hold the page up.
    try stand.expect("confirm('sure?')", "true");
}

test "errors of a page are collected" {
    var stand: Stand = try .init();
    defer stand.deinit();
    const page = &stand.page;
    try stand.goTo("/broken.html");
    const all = try page.errors();
    var seen: std.enums.EnumArray(cdp.page.PageError.Kind, usize) = .initFill(0);
    for (all) |one| {
        errdefer std.debug.print("{t}: {s} ({s})\n", .{ one.kind, one.text, one.url });
        seen.getPtr(one.kind).* += 1;
        switch (one.kind) {
            .console => {
                try testing.expectStringStartsWith(one.text, "bad 7 ");
                try testing.expectStringEndsWith(one.url, "/broken.html");
            },
            .page_error => try testing.expect(std.mem.startsWith(u8, one.text, "TypeError: oops") or std.mem.startsWith(u8, one.text, "Error: lost")),
            .browser => try testing.expectStringEndsWith(one.url, "/missing.js"),
        }
    }
    try testing.expectEqual(1, seen.get(.console));
    try testing.expectEqual(2, seen.get(.page_error));
    try testing.expect(seen.get(.browser) >= 1);

    page.clearErrors();
    try stand.goTo("/");
    try testing.expectEqual(0, (try page.errors()).len);
}

test "navigation waits for the page that stays" {
    var stand: Stand = try .init();
    defer stand.deinit();
    const page = &stand.page;
    try stand.goTo("/moved.html");
    try page.waitForFunction("document.title === 'second'", 10_000);
    try stand.goTo("/next/");
    try stand.expect("document.getElementById('here').textContent", "\"next\"");
    // The same document, so that nothing is loaded.
    try stand.goTo("/next/#here");
    try stand.expect("location.hash", "\"#here\"");
    try testing.expectError(error.PageUnreachable, page.navigate("http://127.0.0.1:1/"));
    try testing.expect(page.problem().len > 0);
    const url = try stand.server.url(testing.allocator, "/");
    defer testing.allocator.free(url);
    try page.navigateUntil(url, .dom_content_loaded);
    try stand.expect("clicks", "[]");

    try stand.expect("localStorage.mark = 'mine'", "\"mine\"");

    // Two tabs do not get in each other's way.
    var other = try stand.browser.openPage();
    defer other.deinit();
    try other.navigate(url);
    const mark = try other.evalJson("localStorage.mark ?? 'none'");
    defer testing.allocator.free(mark);
    try testing.expectEqualStrings("\"none\"", mark);
    try other.clickSelector("#go");
    try stand.expect("clicks", "[]");
}

test "the viewport sets the size of a screenshot" {
    var stand: Stand = try .init();
    defer stand.deinit();
    try stand.goTo("/");
    for ([_]struct { u32, u32, f64, u32, u32 }{ .{ 320, 200, 1, 320, 200 }, .{ 200, 100, 2, 400, 200 } }) |case| {
        try stand.page.setViewport(case[0], case[1], case[2]);
        var buffer: [64]u8 = undefined;
        try stand.expect("[innerWidth, innerHeight, devicePixelRatio]", try std.mem.print(&buffer, "[{d},{d},{d}]", .{ case[0], case[1], case[2] }));
        const png = try stand.page.screenshotPng();
        defer testing.allocator.free(png);
        try testing.expectStringStartsWith(png, "\x89PNG\r\n\x1a\n");
        try testing.expectEqual(case[3], std.mem.readInt(u32, png[16..20], .big));
        try testing.expectEqual(case[4], std.mem.readInt(u32, png[20..24], .big));
    }
}

test "a page that crashes is an error and not a wait" {
    var stand: Stand = try .init();
    defer stand.deinit();
    try stand.goTo("/");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.PageCrashed, stand.page.call(arena_state.allocator(), "Page.crash", struct {}{}));
    try testing.expectError(error.PageCrashed, stand.page.evalJson("1"));
}

test "nothing of Chromium stays behind" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |is_killed| {
        var stand: Stand = try .init();
        const processes = family: {
            errdefer stand.deinit();
            try stand.goTo("/");
            const root = stand.browser.process.id.?;
            const found = try family(arena, root);
            // The browser, and at least one helper that draws pages.
            try testing.expect(found.len > 1);
            if (is_killed) try testing.expectEqual(0, std.posix.system.kill(root, .KILL));
            break :family found;
        };
        const profile = try arena.dupe(u8, stand.browser.profile);
        try Io.Dir.cwd().access(testing.io, profile, .{});
        stand.deinit();
        for (processes) |process| {
            errdefer std.debug.print("process {d} is still there\n", .{process.id});
            const now = try readProcess(arena, process.id) orelse continue;
            try testing.expect(now.started != process.started or now.state == 'Z' or now.state == 'X');
        }
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, profile, .{}));
    }
}

const Process = struct { id: i32, parent: i32, state: u8, started: u64 };

/// `/proc/<id>/stat`, or null when there is no such process.
fn readProcess(arena: Allocator, id: i32) !?Process {
    const path = try std.fmt.allocPrint(arena, "/proc/{d}/stat", .{id});
    const file = Io.Dir.cwd().openFile(testing.io, path, .{}) catch return null;
    defer file.close(testing.io);
    var reader = file.readerStreaming(testing.io, &.{});
    const text = reader.interface.allocRemaining(arena, .limited(4096)) catch return null;
    // The name before it may hold spaces and brackets.
    const rest = text[(std.mem.findScalarLast(u8, text, ')') orelse return error.InvalidStat) + 2 ..];
    var fields = std.mem.tokenizeScalar(u8, rest, ' ');
    var process: Process = .{ .id = id, .state = fields.next().?[0], .parent = try std.fmt.parseInt(i32, fields.next().?, 10), .started = 0 };
    for (0..17) |_| _ = fields.next();
    process.started = try std.fmt.parseInt(u64, fields.next().?, 10);
    return process;
}

/// `root` and all processes below it.
fn family(arena: Allocator, root: i32) ![]const Process {
    var all: std.ArrayList(Process) = .empty;
    var dir = try Io.Dir.cwd().openDir(testing.io, "/proc", .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        const id = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        if (try readProcess(arena, id)) |process| try all.append(arena, process);
    }
    var found: std.ArrayList(Process) = .empty;
    for (all.items) |process| if (process.id == root) try found.append(arena, process);
    var next: usize = 0;
    while (next < found.items.len) : (next += 1) {
        for (all.items) |process| if (process.parent == found.items[next].id) try found.append(arena, process);
    }
    return found.items;
}
