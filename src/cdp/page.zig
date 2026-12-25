//! One tab of a browser, and what a test does with it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const Connection = @import("connection.zig").Connection;
const member = @import("connection.zig").member;
const string = @import("connection.zig").string;
const milliseconds = @import("websocket.zig").milliseconds;

/// Most errors kept. Later ones are only counted.
pub const MAX_ERRORS: usize = 256;
const POLL_MS: i64 = 25;

pub const PageError = struct {
    kind: Kind,
    text: []const u8,
    /// Script or resource that it is about, or empty.
    url: []const u8,

    pub const Kind = enum {
        /// `console.error`, or a failed `console.assert`.
        console,
        /// An exception or a rejected promise that nothing caught.
        page_error,
        /// Written to the console by the browser, such as a file that failed to load.
        browser,
    };
};

pub const Ready = enum {
    /// The document is parsed.
    dom_content_loaded,
    /// Its images, styles and scripts are there as well.
    load,
};

pub const Page = struct {
    gpa: Allocator,
    io: Io,
    connection: Connection,
    /// Limit for each command.
    timeout_ms: u32,
    main_frame: []u8 = &.{},
    /// Documents that the main frame showed since `navigate` began.
    documents: std.ArrayList(Document) = .empty,
    error_arena: std.heap.ArenaAllocator,
    error_list: std.ArrayList(PageError) = .empty,
    /// Errors that did not fit in the list.
    errors_dropped: usize = 0,
    is_crashed: bool = false,

    const Document = struct {
        loader: []u8,
        ready: ?Ready = null,
    };

    /// For `Browser.openPage`.
    pub fn open(gpa: Allocator, io: Io, port: u16, target: []const u8, timeout_ms: u32) !Page {
        const path = try std.mem.concat(gpa, u8, &.{ "/devtools/page/", target });
        defer gpa.free(path);
        var self: Page = .{
            .gpa = gpa,
            .io = io,
            .connection = try .open(gpa, io, port, path, milliseconds(io, timeout_ms)),
            .timeout_ms = timeout_ms,
            .error_arena = .init(gpa),
        };
        errdefer self.destroy();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for ([_][]const u8{ "Page.enable", "Runtime.enable", "Log.enable", "Inspector.enable" }) |method| _ = try self.call(arena, method, struct {}{});
        _ = try self.call(arena, "Page.setLifecycleEventsEnabled", .{ .enabled = true });
        const tree = try self.call(arena, "Page.getFrameTree", struct {}{});
        const main_frame = string(member(member(member(tree, "frameTree"), "frame"), "id")) orelse return error.UnexpectedReply;
        self.main_frame = try gpa.dupe(u8, main_frame);
        return self;
    }

    /// Closes the tab.
    pub fn deinit(self: *Page) void {
        _ = self.connection.post("Page.close", struct {}{}) catch {};
        self.destroy();
    }

    fn destroy(self: *Page) void {
        self.connection.deinit();
        self.forgetDocuments();
        self.documents.deinit(self.gpa);
        self.gpa.free(self.main_frame);
        self.error_arena.deinit();
        self.* = undefined;
    }

    fn assertInvariants(self: *const Page) void {
        std.debug.assert(self.error_list.items.len <= MAX_ERRORS);
        std.debug.assert(self.errors_dropped == 0 or self.error_list.items.len == MAX_ERRORS);
    }

    /// What the page or the browser said about the last call that failed. Valid
    /// until the next one that fails.
    pub fn problem(self: *const Page) []const u8 {
        return self.connection.problem;
    }

    /// Goes to `url` and waits until it is loaded, as are pages that it moves on
    /// to by itself before that.
    pub fn navigate(self: *Page, url: []const u8) !void {
        return self.navigateUntil(url, .load);
    }

    pub fn navigateUntil(self: *Page, url: []const u8, ready: Ready) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.forgetDocuments();
        const timeout = milliseconds(self.io, self.timeout_ms);
        const result = try self.connection.call(arena, "Page.navigate", .{ .url = url }, timeout, self);
        if (string(member(result, "errorText"))) |text| if (text.len > 0) {
            try self.connection.setProblem(text);
            return error.PageUnreachable;
        };
        // A move within the same document has no loader.
        const loader = string(member(result, "loaderId")) orelse return;
        while (!self.isReady(loader, ready)) {
            if (self.is_crashed) return error.PageCrashed;
            _ = try self.connection.receive(arena, timeout, self);
        }
    }

    fn isReady(self: *const Page, loader: []const u8, ready: Ready) bool {
        const count = self.documents.items.len;
        for (self.documents.items) |document| {
            if (std.mem.eql(u8, document.loader, loader)) break;
        } else return false;
        const last = self.documents.items[count - 1].ready orelse return false;
        return @backingInt(last) >= @backingInt(ready);
    }

    /// The value of a JavaScript expression as JSON, or `null` for one that JSON
    /// does not have, such as `undefined`. Waits for promises. The caller frees it.
    /// After `error.ScriptFailed`, `problem` has the exception.
    pub fn evalJson(self: *Page, expression: []const u8) ![]u8 {
        return self.evalJsonUntil(expression, milliseconds(self.io, self.timeout_ms));
    }

    fn evalJsonUntil(self: *Page, expression: []const u8, timeout: Io.Timeout) ![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (self.is_crashed) return error.PageCrashed;
        const reply = try self.connection.call(arena, "Runtime.evaluate", .{
            .expression = expression,
            .returnByValue = true,
            .awaitPromise = true,
            .userGesture = true,
        }, timeout, self);
        if (member(reply, "exceptionDetails")) |details| {
            try self.connection.setProblem(try describeException(arena, details));
            return error.ScriptFailed;
        }
        const object = member(reply, "result") orelse return error.UnexpectedReply;
        if (string(member(object, "unserializableValue"))) |text| {
            if (std.mem.eql(u8, text, "-0")) return self.gpa.dupe(u8, "0");
            if (!std.mem.endsWith(u8, text, "n")) return self.gpa.dupe(u8, "null"); // NaN and the infinities.
            try self.connection.setProblem("JSON has no BigInt");
            return error.ScriptFailed;
        }
        const value = member(object, "value") orelse return self.gpa.dupe(u8, "null");
        return std.json.Stringify.valueAlloc(self.gpa, value, .{});
    }

    /// The value of a JavaScript expression as a `T`. Free it with `deinit`.
    pub fn eval(self: *Page, comptime T: type, expression: []const u8) !std.json.Parsed(T) {
        const text = try self.evalJson(expression);
        defer self.gpa.free(text);
        return std.json.parseFromSlice(T, self.gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    /// Waits until an expression is true, or until a function returns something
    /// true. Fails with `error.Timeout` when that takes longer, and at once when it
    /// throws. The page may move on to another one in the meantime.
    pub fn waitForFunction(self: *Page, expression: []const u8, timeout_ms: u32) !void {
        const script = try std.fmt.allocPrint(self.gpa, "(async () => {{ const value = ({s}\n); return Boolean(await (typeof value === 'function' ? value() : value)); }})()", .{expression});
        defer self.gpa.free(script);
        const timeout = milliseconds(self.io, timeout_ms);
        while (true) {
            if (self.evalJsonUntil(script, timeout)) |text| {
                defer self.gpa.free(text);
                if (std.mem.eql(u8, text, "true")) return;
            } else |err| if (err != error.BrowserRefused or !isBetweenPages(self.problem())) return err;
            if (timeout.toDurationFromNow(self.io).?.raw.nanoseconds <= 0) return error.Timeout;
            try self.io.sleep(.fromMilliseconds(POLL_MS), .awake);
        }
    }

    /// Size of the page in CSS pixels, with `dpr` device pixels for each.
    pub fn setViewport(self: *Page, width: u32, height: u32, dpr: f64) !void {
        try self.command("Emulation.setDeviceMetricsOverride", .{ .width = width, .height = height, .deviceScaleFactor = dpr, .mobile = false });
    }

    /// Scrolls to the first element that matches, and clicks on its middle. Fails
    /// when there is none, or when a person could not click on it.
    pub fn clickSelector(self: *Page, selector: []const u8) !void {
        const quoted = try std.json.Stringify.valueAlloc(self.gpa, selector, .{});
        defer self.gpa.free(quoted);
        const script = try std.mem.concat(self.gpa, u8, &.{ find_script, "(", quoted, ")" });
        defer self.gpa.free(script);
        const found = try self.eval(Found, script);
        defer found.deinit();
        const x, const y = found.value.at orelse {
            const text = try std.fmt.allocPrint(self.gpa, "{s}: {s}", .{ selector, found.value.problem });
            defer self.gpa.free(text);
            try self.connection.setProblem(text);
            return if (found.value.exists) error.ElementNotClickable else error.ElementNotFound;
        };
        try self.clickPoint(x, y);
    }

    /// Presses and releases the left button, in CSS pixels from the top left.
    pub fn clickPoint(self: *Page, x: f64, y: f64) !void {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.InvalidPoint;
        try self.command("Input.dispatchMouseEvent", .{ .type = "mouseMoved", .x = x, .y = y });
        try self.command("Input.dispatchMouseEvent", .{ .type = "mousePressed", .x = x, .y = y, .button = "left", .buttons = 1, .clickCount = 1 });
        try self.command("Input.dispatchMouseEvent", .{ .type = "mouseReleased", .x = x, .y = y, .button = "left", .buttons = 0, .clickCount = 1 });
    }

    /// Presses and releases a key, given as `KeyboardEvent.key` and `.code`, such
    /// as `("a", "KeyA")` or `("Enter", "Enter")`. A single character is typed too.
    pub fn dispatchKey(self: *Page, key: []const u8, code: []const u8) !void {
        const typed = typedText(key);
        const number = keyNumber(key, code);
        try self.command("Input.dispatchKeyEvent", .{
            .type = if (typed != null) "keyDown" else "rawKeyDown",
            .key = key,
            .code = code,
            .windowsVirtualKeyCode = number,
            .text = typed,
        });
        try self.command("Input.dispatchKeyEvent", .{ .type = "keyUp", .key = key, .code = code, .windowsVirtualKeyCode = number });
    }

    /// Everything that went wrong since the page was opened, or since
    /// `clearErrors`. Valid until the next call to the page.
    pub fn errors(self: *Page) ![]const PageError {
        // The reply comes after all events that the page caused before.
        const text = try self.evalJson("0");
        self.gpa.free(text);
        return self.error_list.items;
    }

    pub fn clearErrors(self: *Page) void {
        self.error_list = .empty;
        self.errors_dropped = 0;
        _ = self.error_arena.reset(.free_all);
    }

    /// What the page looks like, as the bytes of a PNG file. The caller frees them.
    pub fn screenshotPng(self: *Page) ![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const reply = try self.call(arena_state.allocator(), "Page.captureScreenshot", .{ .format = "png" });
        const data = string(member(reply, "data")) orelse return error.UnexpectedReply;
        const decoder = std.base64.standard.Decoder;
        const png = try self.gpa.alloc(u8, decoder.calcSizeForSlice(data) catch return error.UnexpectedReply);
        errdefer self.gpa.free(png);
        decoder.decode(png, data) catch return error.UnexpectedReply;
        return png;
    }

    /// Sends any command of the protocol. The result lives in `arena`.
    pub fn call(self: *Page, arena: Allocator, method: []const u8, params: anytype) !Value {
        if (self.is_crashed) return error.PageCrashed;
        return self.connection.call(arena, method, params, milliseconds(self.io, self.timeout_ms), self);
    }

    fn command(self: *Page, method: []const u8, params: anytype) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        _ = try self.call(arena_state.allocator(), method, params);
    }

    /// For `Connection`.
    pub fn onEvent(self: *Page, method: []const u8, params: ?Value) !void {
        const Event = enum {
            @"Inspector.targetCrashed",
            @"Log.entryAdded",
            @"Page.frameNavigated",
            @"Page.javascriptDialogOpening",
            @"Page.lifecycleEvent",
            @"Runtime.consoleAPICalled",
            @"Runtime.exceptionThrown",
        };
        switch (std.meta.stringToEnum(Event, method) orelse return) {
            .@"Inspector.targetCrashed" => {
                self.is_crashed = true;
                return error.PageCrashed;
            },
            // The page stands still until someone answers.
            .@"Page.javascriptDialogOpening" => _ = try self.connection.post("Page.handleJavaScriptDialog", .{ .accept = true }),
            .@"Page.frameNavigated" => {
                const frame = member(params, "frame");
                if (!std.mem.eql(u8, string(member(frame, "id")) orelse return, self.main_frame)) return;
                try self.addDocument(string(member(frame, "loaderId")) orelse return);
            },
            .@"Page.lifecycleEvent" => {
                if (!std.mem.eql(u8, string(member(params, "frameId")) orelse return, self.main_frame)) return;
                const name = string(member(params, "name")) orelse return;
                const ready: Ready = if (std.mem.eql(u8, name, "load")) .load else if (std.mem.eql(u8, name, "DOMContentLoaded")) .dom_content_loaded else return;
                const loader = string(member(params, "loaderId")) orelse return;
                for (self.documents.items) |*document| {
                    if (std.mem.eql(u8, document.loader, loader) and document.ready != .load) document.ready = ready;
                }
            },
            .@"Runtime.consoleAPICalled" => {
                const kind = string(member(params, "type")) orelse return;
                if (!std.mem.eql(u8, kind, "error") and !std.mem.eql(u8, kind, "assert")) return;
                const arena = self.error_arena.allocator();
                const frames = member(member(params, "stackTrace"), "callFrames");
                const top = if (frames != null and frames.? == .array and frames.?.array.items.len > 0) frames.?.array.items[0] else null;
                try self.addError(.console, try describeArguments(arena, member(params, "args")), string(member(top, "url")) orelse "");
            },
            .@"Runtime.exceptionThrown" => {
                const details = member(params, "exceptionDetails") orelse return;
                try self.addError(.page_error, try describeException(self.error_arena.allocator(), details), string(member(details, "url")) orelse "");
            },
            .@"Log.entryAdded" => {
                const entry = member(params, "entry");
                if (!std.mem.eql(u8, string(member(entry, "level")) orelse return, "error")) return;
                try self.addError(.browser, string(member(entry, "text")) orelse "", string(member(entry, "url")) orelse "");
            },
        }
    }

    fn addDocument(self: *Page, loader: []const u8) Allocator.Error!void {
        const own = try self.gpa.dupe(u8, loader);
        errdefer self.gpa.free(own);
        try self.documents.append(self.gpa, .{ .loader = own });
    }

    fn forgetDocuments(self: *Page) void {
        for (self.documents.items) |document| self.gpa.free(document.loader);
        self.documents.clearRetainingCapacity();
    }

    fn addError(self: *Page, kind: PageError.Kind, text: []const u8, url: []const u8) Allocator.Error!void {
        defer self.assertInvariants();
        if (self.error_list.items.len == MAX_ERRORS) {
            self.errors_dropped += 1;
            return;
        }
        const arena = self.error_arena.allocator();
        try self.error_list.append(arena, .{ .kind = kind, .text = try arena.dupe(u8, text), .url = try arena.dupe(u8, url) });
    }
};

const Found = struct {
    exists: bool,
    at: ?struct { f64, f64 } = null,
    problem: []const u8 = "",
};

const find_script =
    \\((selector) => {
    \\  const element = document.querySelector(selector);
    \\  if (!element) return { exists: false, problem: "nothing matches" };
    \\  element.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
    \\  const box = [...element.getClientRects()].find((one) => one.width > 0 && one.height > 0);
    \\  if (!box) return { exists: true, problem: "it takes no space on the page" };
    \\  const at = [box.left + box.width / 2, box.top + box.height / 2];
    \\  const top = document.elementFromPoint(...at);
    \\  if (!top) return { exists: true, problem: "it is outside of the page" };
    \\  if (top !== element && !element.contains(top)) return { exists: true, problem: `<${top.localName}> covers it` };
    \\  return { exists: true, at };
    \\})
;

/// Whether the browser refused because the old page is gone and the next one is
/// not there yet.
fn isBetweenPages(problem: []const u8) bool {
    return for ([_][]const u8{ "xecution context", "context with specified id", "navigated or closed" }) |part| {
        if (std.mem.find(u8, problem, part) != null) break true;
    } else false;
}

fn describeException(arena: Allocator, details: Value) Allocator.Error![]const u8 {
    const exception = member(details, "exception");
    if (string(member(exception, "description"))) |text| return text;
    const text = string(member(details, "text")) orelse "Uncaught";
    const object = exception orelse return text;
    return std.mem.concat(arena, u8, &.{ text, " ", try describe(arena, object) });
}

fn describeArguments(arena: Allocator, args: ?Value) Allocator.Error![]const u8 {
    const list = args orelse return "";
    if (list != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (list.array.items, 0..) |arg, index| {
        if (index > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, try describe(arena, arg));
    }
    return out.items;
}

/// A `RemoteObject` as the console would show it.
fn describe(arena: Allocator, object: Value) Allocator.Error![]const u8 {
    if (member(object, "value")) |value| return string(value) orelse std.json.Stringify.valueAlloc(arena, value, .{});
    for ([_][]const u8{ "description", "unserializableValue", "type" }) |name| if (string(member(object, name))) |text| return text;
    return "";
}

/// What a key types, if it types anything.
fn typedText(key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, key, "Enter")) return "\r";
    if (key.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(key[0]) catch return null;
    return if (len == key.len) key else null;
}

/// The old `KeyboardEvent.keyCode`, which many pages still read, or 0.
fn keyNumber(key: []const u8, code: []const u8) u16 {
    const named = [_]struct { []const u8, u16 }{
        .{ "Backspace", 8 },    .{ "Tab", 9 },           .{ "Enter", 13 },      .{ "NumpadEnter", 13 },  .{ "ShiftLeft", 16 },  .{ "ShiftRight", 16 },
        .{ "ControlLeft", 17 }, .{ "ControlRight", 17 }, .{ "AltLeft", 18 },    .{ "AltRight", 18 },     .{ "Pause", 19 },      .{ "CapsLock", 20 },
        .{ "Escape", 27 },      .{ "Space", 32 },        .{ "PageUp", 33 },     .{ "PageDown", 34 },     .{ "End", 35 },        .{ "Home", 36 },
        .{ "ArrowLeft", 37 },   .{ "ArrowUp", 38 },      .{ "ArrowRight", 39 }, .{ "ArrowDown", 40 },    .{ "Insert", 45 },     .{ "Delete", 46 },
        .{ "MetaLeft", 91 },    .{ "MetaRight", 92 },    .{ "Semicolon", 186 }, .{ "Equal", 187 },       .{ "Comma", 188 },     .{ "Minus", 189 },
        .{ "Period", 190 },     .{ "Slash", 191 },       .{ "Backquote", 192 }, .{ "BracketLeft", 219 }, .{ "Backslash", 220 }, .{ "BracketRight", 221 },
        .{ "Quote", 222 },
    };
    for (named) |own| if (std.mem.eql(u8, own[0], code)) return own[1];
    if (std.mem.cutPrefix(u8, code, "Key")) |letter| if (letter.len == 1 and std.ascii.isUpper(letter[0])) return letter[0];
    if (std.mem.cutPrefix(u8, code, "Digit")) |digit| if (digit.len == 1 and std.ascii.isDigit(digit[0])) return digit[0];
    if (std.mem.cutPrefix(u8, code, "Numpad")) |digit| if (digit.len == 1 and std.ascii.isDigit(digit[0])) return 96 + @as(u16, digit[0] - '0');
    if (code.len >= 2 and code[0] == 'F') if (std.fmt.parseInt(u8, code[1..], 10)) |number| {
        if (number >= 1 and number <= 24) return 111 + @as(u16, number);
    } else |_| {};
    return if (key.len == 1 and std.ascii.isAlphanumeric(key[0])) std.ascii.toUpper(key[0]) else 0;
}

const testing = std.testing;

test "a key has the number that browsers give it" {
    for ([_]struct { []const u8, []const u8, u16 }{
        .{ "a", "KeyA", 65 },  .{ "7", "Digit7", 55 },   .{ "!", "Digit1", 49 },        .{ "F1", "F1", 112 }, .{ "F24", "F24", 135 },
        .{ " ", "Space", 32 }, .{ "5", "Numpad5", 101 }, .{ "ArrowUp", "ArrowUp", 38 }, .{ "x", "", 88 },
        .{ "é", "", 0 },
        .{ "Fn", "Fn", 0 },    .{ "F25", "F25", 0 },     .{ "?", "Slash", 191 },
    }) |case| try testing.expectEqual(case[2], keyNumber(case[0], case[1]));
}

test "only single characters and Enter type something" {
    try testing.expectEqualStrings("a", typedText("a").?);
    try testing.expectEqualStrings("é", typedText("é").?);
    try testing.expectEqualStrings("\r", typedText("Enter").?);
    for ([_][]const u8{ "", "Escape", "ab", "F1" }) |key| try testing.expectEqual(null, typedText(key));
}

test "console arguments and exceptions become text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try std.json.parseFromSliceLeaky(Value, arena,
        \\[{"type":"string","value":"got"},{"type":"number","value":1.50},{"type":"object","value":{"a":null}},
        \\ {"type":"object","description":"Error: x\n    at y"},{"type":"number","unserializableValue":"NaN","description":"NaN"},{"type":"undefined"}]
    , .{ .parse_numbers = false });
    try testing.expectEqualStrings("got 1.50 {\"a\":null} Error: x\n    at y NaN undefined", try describeArguments(arena, args));
    try testing.expectEqualStrings("", try describeArguments(arena, null));
    for ([_]struct { []const u8, []const u8 }{
        .{ "{\"text\":\"Uncaught\",\"exception\":{\"description\":\"TypeError: no\"}}", "TypeError: no" },
        .{ "{\"text\":\"Uncaught\",\"exception\":{\"type\":\"string\",\"value\":\"plain\"}}", "Uncaught plain" },
        .{ "{\"text\":\"Uncaught SyntaxError: x\"}", "Uncaught SyntaxError: x" },
    }) |case| {
        const details = try std.json.parseFromSliceLeaky(Value, arena, case[0], .{});
        try testing.expectEqualStrings(case[1], try describeException(arena, details));
    }
}
