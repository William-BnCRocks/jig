//! Commands and events of the Chrome DevTools Protocol on one WebSocket.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const websocket = @import("websocket.zig");

/// Longest text kept about a failure. A script can throw one of any length.
pub const MAX_PROBLEM_BYTES: usize = 64 * 1024;

pub const Connection = struct {
    gpa: Allocator,
    socket: websocket.Client,
    last_id: u32 = 0,
    /// What the browser said about the last command that failed.
    problem: []u8 = &.{},

    pub fn open(gpa: Allocator, io: Io, port: u16, path: []const u8, timeout: Io.Timeout) !Connection {
        return .{ .gpa = gpa, .socket = try .connect(gpa, io, port, path, timeout) };
    }

    pub fn deinit(self: *Connection) void {
        self.socket.deinit();
        self.gpa.free(self.problem);
        self.* = undefined;
    }

    pub fn setProblem(self: *Connection, text: []const u8) Allocator.Error!void {
        const own = try self.gpa.dupe(u8, text[0..@min(text.len, MAX_PROBLEM_BYTES)]);
        self.gpa.free(self.problem);
        self.problem = own;
    }

    /// Sends a command without waiting for the reply, and returns its id.
    pub fn post(self: *Connection, method: []const u8, params: anytype) !u32 {
        self.last_id += 1;
        const command = try std.json.Stringify.valueAlloc(self.gpa, .{ .id = self.last_id, .method = method, .params = params }, .{ .emit_null_optional_fields = false });
        defer self.gpa.free(command);
        try self.socket.send(.text, command);
        return self.last_id;
    }

    /// Sends a command and waits for its result, which lives in `arena`. Events
    /// that come first go to `listener.onEvent`, unless it is `{}`.
    pub fn call(self: *Connection, arena: Allocator, method: []const u8, params: anytype, timeout: Io.Timeout, listener: anytype) !Value {
        const id = try self.post(method, params);
        while (true) {
            const message = try self.receive(arena, timeout, listener);
            const answered = integer(message.get("id")) orelse continue;
            if (answered != id) continue;
            if (message.get("error")) |refusal| {
                try self.setProblem(string(member(refusal, "message")) orelse "no reason given");
                return error.BrowserRefused;
            }
            return message.get("result") orelse error.UnexpectedReply;
        }
    }

    /// Waits for one message, and hands it to `listener` if it is an event.
    pub fn receive(self: *Connection, arena: Allocator, timeout: Io.Timeout, listener: anytype) !std.json.ObjectMap {
        const message = try self.socket.receive(timeout);
        // Numbers stay text, so that none of them loses digits on the way.
        const value = std.json.parseFromSliceLeaky(Value, arena, message.bytes, .{ .parse_numbers = false, .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return error.UnexpectedReply,
        };
        if (value != .object) return error.UnexpectedReply;
        if (@TypeOf(listener) != void) {
            if (string(value.object.get("method"))) |method| try listener.onEvent(method, value.object.get("params"));
        }
        return value.object;
    }
};

/// `value.name`, when `value` is an object that has it.
pub fn member(value: ?Value, name: []const u8) ?Value {
    const own = value orelse return null;
    return if (own == .object) own.object.get(name) else null;
}

pub fn string(value: ?Value) ?[]const u8 {
    const own = value orelse return null;
    return if (own == .string) own.string else null;
}

pub fn integer(value: ?Value) ?i64 {
    return switch (value orelse return null) {
        .integer => |own| own,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}

const testing = std.testing;

test "members are read from whatever the browser sends" {
    const parsed = try std.json.parseFromSlice(Value, testing.allocator, "{\"a\":{\"b\":\"c\"},\"n\":12,\"f\":1.5}", .{ .parse_numbers = false });
    defer parsed.deinit();
    try testing.expectEqualStrings("c", string(member(member(parsed.value, "a"), "b")).?);
    try testing.expectEqual(12, integer(member(parsed.value, "n")).?);
    try testing.expectEqual(null, integer(member(parsed.value, "f")));
    try testing.expectEqual(null, string(member(parsed.value, "n")));
    try testing.expectEqual(null, member(member(parsed.value, "n"), "b"));
}
