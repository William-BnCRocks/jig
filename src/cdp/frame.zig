//! WebSocket frames and messages (RFC 6455), without sockets.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Longest frame header: two bytes, a 64 bit length and a mask.
pub const MAX_HEADER_BYTES: usize = 14;
/// Longest payload of a close, ping or pong frame.
pub const MAX_CONTROL_BYTES: usize = 125;

const accept_salt = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    pub fn isControl(opcode: Opcode) bool {
        return @backingInt(opcode) >= 8;
    }
};

pub const Mask = [4]u8;

pub const Header = struct {
    is_final: bool = true,
    opcode: Opcode,
    mask: ?Mask = null,
    payload_len: u64,

    /// The header written at the start of `buffer`.
    pub fn encode(self: *const Header, buffer: *[MAX_HEADER_BYTES]u8) []const u8 {
        buffer[0] = @as(u8, if (self.is_final) 0x80 else 0) | @backingInt(self.opcode);
        const mask_bit: u8 = if (self.mask != null) 0x80 else 0;
        var len: usize = 2;
        if (self.payload_len < 126) {
            buffer[1] = mask_bit | @as(u8, @intCast(self.payload_len));
        } else if (self.payload_len <= std.math.maxInt(u16)) {
            buffer[1] = mask_bit | 126;
            std.mem.writeInt(u16, buffer[2..4], @intCast(self.payload_len), .big);
            len = 4;
        } else {
            buffer[1] = mask_bit | 127;
            std.mem.writeInt(u64, buffer[2..10], self.payload_len, .big);
            len = 10;
        }
        if (self.mask) |mask| {
            buffer[len..][0..4].* = mask;
            len += 4;
        }
        return buffer[0..len];
    }
};

pub const Decoded = struct {
    header: Header,
    /// Bytes that the header takes.
    len: usize,
};

/// The header at the start of `bytes`, or null when some of it is missing.
pub fn decode(bytes: []const u8) error{ProtocolViolation}!?Decoded {
    if (bytes.len < 2) return null;
    if (bytes[0] & 0x70 != 0) return error.ProtocolViolation; // No extension was agreed on.
    const opcode: Opcode = @fromBackingInt(@as(u4, @truncate(bytes[0])));
    switch (opcode) {
        .continuation, .text, .binary, .close, .ping, .pong => {},
        _ => return error.ProtocolViolation,
    }
    var len: usize = 2;
    const short: u7 = @truncate(bytes[1]);
    const payload_len: u64 = switch (short) {
        126 => long: {
            if (bytes.len < 4) return null;
            len = 4;
            const value = std.mem.readInt(u16, bytes[2..4], .big);
            if (value < 126) return error.ProtocolViolation;
            break :long value;
        },
        127 => long: {
            if (bytes.len < 10) return null;
            len = 10;
            const value = std.mem.readInt(u64, bytes[2..10], .big);
            if (value <= std.math.maxInt(u16) or value >> 63 != 0) return error.ProtocolViolation;
            break :long value;
        },
        else => short,
    };
    const is_final = bytes[0] & 0x80 != 0;
    if (opcode.isControl() and (!is_final or payload_len > MAX_CONTROL_BYTES)) return error.ProtocolViolation;
    var mask: ?Mask = null;
    if (bytes[1] & 0x80 != 0) {
        if (bytes.len < len + 4) return null;
        mask = bytes[len..][0..4].*;
        len += 4;
    }
    return .{ .header = .{ .is_final = is_final, .opcode = opcode, .mask = mask, .payload_len = payload_len }, .len = len };
}

/// Masks `bytes`, or takes the mask off again.
pub fn applyMask(mask: Mask, bytes: []u8) void {
    for (bytes, 0..) |*byte, index| byte.* ^= mask[index % 4];
}

/// One final frame with its payload masked, as a client has to send it.
pub fn encodeMasked(gpa: Allocator, opcode: Opcode, mask: Mask, payload: []const u8) Allocator.Error![]u8 {
    var buffer: [MAX_HEADER_BYTES]u8 = undefined;
    const header = (Header{ .opcode = opcode, .mask = mask, .payload_len = payload.len }).encode(&buffer);
    const out = try gpa.alloc(u8, header.len + payload.len);
    @memcpy(out[0..header.len], header);
    @memcpy(out[header.len..], payload);
    applyMask(mask, out[header.len..]);
    return out;
}

/// What a server answers to the key of a client.
pub fn acceptKey(key: []const u8) [28]u8 {
    var hash: std.crypto.hash.Sha1 = .init(.{});
    hash.update(key);
    hash.update(accept_salt);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &hash.finalResult());
    return out;
}

pub const Event = union(enum) {
    text: []const u8,
    binary: []const u8,
    ping: []const u8,
    pong: []const u8,
    /// The status code, if the peer gave one.
    close: ?u16,
};

/// Puts messages together from frames, between which control frames may come.
pub const Assembler = struct {
    max_bytes: usize,
    /// Kind of the message that waits for its last frame.
    pending: ?Opcode = null,
    bytes: std.ArrayList(u8) = .empty,

    pub const Error = Allocator.Error || error{ ProtocolViolation, MessageTooLarge };

    pub fn deinit(self: *Assembler, gpa: Allocator) void {
        self.bytes.deinit(gpa);
        self.* = undefined;
    }

    fn assertInvariants(self: *const Assembler) void {
        std.debug.assert(self.bytes.items.len <= self.max_bytes);
        std.debug.assert(self.pending == null or !self.pending.?.isControl());
    }

    /// Takes a frame with its mask already off. The event refers to `payload` or
    /// to the assembler, and is valid until the next call.
    pub fn push(self: *Assembler, gpa: Allocator, opcode: Opcode, is_final: bool, payload: []const u8) Error!?Event {
        defer self.assertInvariants();
        switch (opcode) {
            .ping => return .{ .ping = payload },
            .pong => return .{ .pong = payload },
            .close => {
                if (payload.len == 1) return error.ProtocolViolation;
                return .{ .close = if (payload.len == 0) null else std.mem.readInt(u16, payload[0..2], .big) };
            },
            .text, .binary => {
                if (self.pending != null) return error.ProtocolViolation;
                if (payload.len > self.max_bytes) return error.MessageTooLarge;
                if (is_final) return try message(opcode, payload);
                self.bytes.clearRetainingCapacity();
                try self.bytes.appendSlice(gpa, payload);
                self.pending = opcode;
                return null;
            },
            .continuation => {
                const kind = self.pending orelse return error.ProtocolViolation;
                if (payload.len > self.max_bytes - self.bytes.items.len) return error.MessageTooLarge;
                try self.bytes.appendSlice(gpa, payload);
                if (!is_final) return null;
                self.pending = null;
                return try message(kind, self.bytes.items);
            },
            _ => return error.ProtocolViolation,
        }
    }

    fn message(kind: Opcode, bytes: []const u8) error{ProtocolViolation}!Event {
        if (kind == .binary) return .{ .binary = bytes };
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.ProtocolViolation;
        return .{ .text = bytes };
    }
};

const testing = std.testing;

test "the examples of RFC 6455 are decoded" {
    const hello = (try decode(&.{ 0x81, 0x05, 'H', 'e', 'l', 'l', 'o' })).?;
    try testing.expectEqual(Decoded{ .header = .{ .opcode = .text, .payload_len = 5 }, .len = 2 }, hello);

    var masked = [_]u8{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    const decoded = (try decode(&masked)).?;
    try testing.expectEqual(6, decoded.len);
    applyMask(decoded.header.mask.?, masked[decoded.len..]);
    try testing.expectEqualStrings("Hello", masked[decoded.len..]);

    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
}

test "a masked frame has the bytes of the RFC example" {
    const frame = try encodeMasked(testing.allocator, .text, .{ 0x37, 0xfa, 0x21, 0x3d }, "Hello");
    defer testing.allocator.free(frame);
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, frame);
}

test "headers of every length survive the round trip, and a cut one asks for more" {
    var buffer: [MAX_HEADER_BYTES]u8 = undefined;
    for ([_]u64{ 0, 1, 125, 126, 127, 65535, 65536, 1 << 40 }) |payload_len| {
        for ([_]?Mask{ null, .{ 1, 2, 3, 4 } }) |mask| {
            for ([_]bool{ true, false }) |is_final| {
                const header: Header = .{ .is_final = is_final, .opcode = .binary, .mask = mask, .payload_len = payload_len };
                const bytes = header.encode(&buffer);
                try testing.expectEqual(Decoded{ .header = header, .len = bytes.len }, (try decode(bytes)).?);
                for (0..bytes.len) |cut| try testing.expectEqual(null, try decode(bytes[0..cut]));
            }
        }
    }
}

test "headers that break the protocol are refused" {
    for ([_][]const u8{
        &.{ 0xc1, 0x00 }, // reserved bit
        &.{ 0x83, 0x00 }, // unknown opcode
        &.{ 0x8b, 0x00 }, // unknown control opcode
        &.{ 0x09, 0x00 }, // fragmented ping
        &.{ 0x89, 0x7e, 0x00, 0x7e }, // ping that is too long
        &.{ 0x81, 0x7e, 0x00, 0x7d }, // length that fits in one byte
        &.{ 0x81, 0x7f, 0, 0, 0, 0, 0, 0, 0xff, 0xff }, // length that fits in two bytes
        &.{ 0x81, 0x7f, 0x80, 0, 0, 0, 0, 0, 0, 0 }, // length with its top bit set
    }) |bytes| try testing.expectError(error.ProtocolViolation, decode(bytes));
}

test "a message is put together around the control frames inside it" {
    var assembler: Assembler = .{ .max_bytes = 16 };
    defer assembler.deinit(testing.allocator);
    const gpa = testing.allocator;
    try testing.expectEqual(null, try assembler.push(gpa, .text, false, "Hel"));
    try testing.expectEqualStrings("now", (try assembler.push(gpa, .ping, true, "now")).?.ping);
    try testing.expectEqual(null, try assembler.push(gpa, .continuation, false, ""));
    try testing.expectEqualStrings("Hello", (try assembler.push(gpa, .continuation, true, "lo")).?.text);
    try testing.expectEqualStrings("\xff", (try assembler.push(gpa, .binary, true, "\xff")).?.binary);
    try testing.expectEqualStrings("again", (try assembler.push(gpa, .text, true, "again")).?.text);
    // One character in two frames.
    try testing.expectEqual(null, try assembler.push(gpa, .text, false, "\xc3"));
    try testing.expectEqualStrings("\xc3\xa9", (try assembler.push(gpa, .continuation, true, "\xa9")).?.text);
}

test "a close frame may give a code" {
    var assembler: Assembler = .{ .max_bytes = 16 };
    defer assembler.deinit(testing.allocator);
    try testing.expectEqual(Event{ .close = null }, (try assembler.push(testing.allocator, .close, true, "")).?);
    try testing.expectEqual(Event{ .close = 1000 }, (try assembler.push(testing.allocator, .close, true, "\x03\xe8bye")).?);
    try testing.expectError(error.ProtocolViolation, assembler.push(testing.allocator, .close, true, "\x03"));
}

test "messages out of order, too large or not UTF-8 are refused" {
    const gpa = testing.allocator;
    var assembler: Assembler = .{ .max_bytes = 4 };
    defer assembler.deinit(gpa);
    try testing.expectError(error.ProtocolViolation, assembler.push(gpa, .continuation, true, "a"));
    try testing.expectError(error.ProtocolViolation, assembler.push(gpa, .text, true, "\xff"));
    try testing.expectError(error.MessageTooLarge, assembler.push(gpa, .text, true, "12345"));
    try testing.expectEqual(null, try assembler.push(gpa, .text, false, "123"));
    try testing.expectError(error.ProtocolViolation, assembler.push(gpa, .text, true, "a"));
    try testing.expectError(error.MessageTooLarge, assembler.push(gpa, .continuation, true, "45"));
}
