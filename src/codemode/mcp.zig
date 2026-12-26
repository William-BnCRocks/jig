//! An MCP server on stdin and stdout with the tools `discover`, `exec` and
//! `resume`. The protocol around them is that of `turret`.
//!
//! The first text of an answer is the result of the script, or why it failed. The
//! second one is the receipt, and is there whenever something changed, was refused
//! or was logged.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Data = turret.data.Data;
const Io = std.Io;
const Json = std.json.Stringify;
const Writer = std.Io.Writer;
const front_ns = @import("front.zig");
const Front = front_ns.Front;
const Raw = front_ns.Raw;

const Tool = enum { discover, exec, @"resume" };

const DiscoverArgs = struct { query: []const u8 = "" };

const discover_text = "Show the signatures of the jig functions, with their results. No query: all of them.";
const exec_text = "Run one script that works on this repo, and return only what you need, as JSON. Do steps that follow each other in one script: search, edit, check, then return a few rows.\n" ++
    turret.mcp.LANGUAGE ++ "\n";
const reads_text = "This server only reads: jig.edit takes dry_run: true only.";
const writes_text = "This server may write files. A script that fails later keeps the edits it made; the receipt lists them.";
const example =
    \\let r = jig.edit({ dry_run: true, ops: [{ kind: "rename_ident", path: "src", old: "count", new: "total" }] })
    \\if !r.ok { return r.problems }
    \\return { files: r.files_changed, left: jig.find({ query: "count", path: "src" }).total }
;
const resume_text = "Continue a script that jig.pause stopped, once. It survives a restart of the server.";

fn schemaOf(tool: Tool) Raw {
    return .{ .text = switch (tool) {
        .discover =>
        \\{"type":"object","properties":{"query":{"type":"string"}}}
        ,
        .exec =>
        \\{"type":"object","properties":{"script":{"type":"string"},"gas":{"type":"integer"},"memory":{"type":"integer","description":"Bytes"},"ms":{"type":"integer","description":"Time for the whole script"}},"required":["script"]}
        ,
        .@"resume" =>
        \\{"type":"object","properties":{"snapshot":{"type":"string"},"wait_key":{"type":"string"},"value":{"description":"What jig.pause returns"},"error":{"type":"string","description":"Or what it raises"},"ms":{"type":"integer"}},"required":["snapshot","wait_key"]}
        ,
    } };
}

pub const Server = struct {
    front: *Front,
    /// Answers everything but the list of tools and the calls. It has no functions
    /// of its own to call.
    base: turret.mcp.Server,

    pub fn init(front: *Front, version: []const u8) Server {
        return .{ .front = front, .base = .{
            .engine = .{ .gpa = front.host.gpa, .registry = .{ .signatures = &.{}, .invokers = &.{} } },
            .store = .{ .gpa = front.host.gpa },
            .name = "jig",
            .version = version,
        } };
    }

    pub fn deinit(self: *Server) void {
        self.base.store.deinit();
    }

    /// Answers one message, or returns null if it needs no answer.
    pub fn handle(self: *Server, arena: Allocator, line: []const u8) Allocator.Error!?[]const u8 {
        const request = try requestOf(arena, line) orelse return self.base.handle(arena, line);
        var out: Writer.Allocating = .init(arena);
        self.answer(arena, &request, &out.writer) catch return error.OutOfMemory;
        return out.written();
    }

    const Request = struct { id: Data, method: union(enum) { list, call: struct { tool: Tool, args: Data } } };

    /// Returns null for all that the base has to answer, or to refuse.
    fn requestOf(arena: Allocator, line: []const u8) Allocator.Error!?Request {
        const message = turret.data.parseJson(arena, line) catch |err| return switch (err) {
            error.OutOfMemory => |e| e,
            error.InvalidJson, error.NestingTooDeep => null,
        };
        const id = message.get("id") orelse return null;
        switch (id) {
            .null, .string, .int => {},
            // As in the base: past this, the number would come back changed.
            .float => |number| if (@abs(number) >= 1 << 53) return null,
            else => return null,
        }
        if (!isText(message.get("jsonrpc"), "2.0")) return null;
        const params = message.get("params") orelse Data{ .record = &.{} };
        if (params != .record) return null;
        if (isText(message.get("method"), "tools/list")) return .{ .id = id, .method = .list };
        if (!isText(message.get("method"), "tools/call")) return null;
        const name = params.get("name") orelse return null;
        if (name != .string) return null;
        const tool = std.meta.stringToEnum(Tool, name.string) orelse return null;
        const args = params.get("arguments") orelse Data{ .record = &.{} };
        if (args != .record) return null;
        return .{ .id = id, .method = .{ .call = .{ .tool = tool, .args = args } } };
    }

    fn isText(data: ?Data, text: []const u8) bool {
        const own = data orelse return false;
        return own == .string and std.mem.eql(u8, own.string, text);
    }

    fn answer(self: *Server, arena: Allocator, request: *const Request, out: *Writer) !void {
        var id: Writer.Allocating = .init(arena);
        try turret.data.writeJson(request.id, &id.writer);
        var json: Json = .{ .writer = out, .options = .{ .emit_null_optional_fields = false } };
        try json.beginObject();
        try json.objectField("jsonrpc");
        try json.write("2.0");
        try json.objectField("id");
        try json.write(Raw{ .text = id.written() });
        try json.objectField("result");
        switch (request.method) {
            .list => try self.list(arena, &json),
            .call => |call| try self.invoke(arena, call.tool, call.args, &json),
        }
        try json.endObject();
    }

    fn list(self: *const Server, arena: Allocator, json: *Json) !void {
        const may_write = self.front.host.options.allow_mutate;
        var signatures: Writer.Allocating = .init(arena);
        for (@import("api.zig").registry.signatures) |signature| {
            var own = signature;
            // `discover` shows the results, which are long.
            own.returns = .any;
            const text = try arena.print("{f}", .{own});
            try signatures.writer.print("{s}  // {s}\n", .{ std.mem.cutSuffix(u8, text, " -> any").?, own.doc });
        }
        const exec_whole = try std.mem.concat(arena, u8, &.{ exec_text, signatures.written(), if (may_write) writes_text else reads_text, "\nExample:\n", example });
        try json.beginObject();
        try json.objectField("tools");
        try json.beginArray();
        for (std.enums.values(Tool)) |tool| try json.write(.{
            .name = tool,
            .description = switch (tool) {
                .discover => discover_text,
                .exec => exec_whole,
                .@"resume" => resume_text,
            },
            .inputSchema = schemaOf(tool),
            .annotations = .{ .readOnlyHint = tool == .discover or !may_write, .destructiveHint = tool != .discover and may_write },
        });
        try json.endArray();
        try json.endObject();
    }

    fn invoke(self: *Server, arena: Allocator, tool: Tool, args: Data, json: *Json) !void {
        var problem: Writer.Allocating = .init(arena);
        const result = switch (tool) {
            .discover => blk: {
                const own = turret.registry.read(DiscoverArgs, arena, args, &problem.writer) catch |err| break :blk err;
                var text: Writer.Allocating = .init(arena);
                try self.front.discover(own.query, &text.writer);
                return finish(json, &.{text.written()}, false);
            },
            .exec => if (turret.registry.read(front_ns.ExecArgs, arena, args, &problem.writer)) |own| self.front.exec(arena, &own) else |err| err,
            .@"resume" => if (turret.registry.read(front_ns.ResumeArgs, arena, args, &problem.writer)) |own| self.front.@"resume"(arena, &own) else |err| err,
        } catch |err| switch (err) {
            // An agent can correct wrong arguments only if it sees them as a result.
            error.TypeMismatch => return finish(json, &.{problem.written()}, true),
            else => |e| return e,
        };
        const text = switch (result.outcome) {
            .done, .failed => |text| text,
            .paused => |paused| try Json.valueAlloc(arena, .{
                .paused = true,
                .snapshot = paused.snapshot,
                .wait_key = paused.wait_key,
                .show = paused.show,
            }, .{ .emit_null_optional_fields = false }),
        };
        const receipt = try Json.valueAlloc(arena, result.receipt, .{ .emit_null_optional_fields = false });
        const texts = [_][]const u8{ text, receipt };
        try finish(json, texts[0..if (result.receipt.hasNews()) 2 else 1], result.outcome == .failed);
    }

    fn finish(json: *Json, texts: []const []const u8, is_error: bool) !void {
        try json.beginObject();
        try json.objectField("content");
        try json.beginArray();
        for (texts) |text| try json.write(.{ .type = "text", .text = text });
        try json.endArray();
        if (is_error) {
            try json.objectField("isError");
            try json.write(true);
        }
        try json.endObject();
    }
};

/// Answers lines until the input ends. The buffer of `in` is the longest line that
/// is accepted, and `turret.mcp.MAX_LINE` fits every script.
pub fn serve(server: *Server, gpa: Allocator, in: *Io.Reader, out: *Writer) error{ ReadFailed, WriteFailed }!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.{ .retain_with_limit = 1 << 20 });
        const line = in.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            error.StreamTooLong => {
                try refuse(out, -32600, "the line is too long");
                _ = in.discardDelimiterInclusive('\n') catch |e| switch (e) {
                    error.EndOfStream => return,
                    error.ReadFailed => |failed| return failed,
                };
                continue;
            },
        } orelse return;
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0) continue;
        const answer = server.handle(arena.allocator(), text) catch {
            try refuse(out, -32603, "the server is out of memory");
            continue;
        } orelse continue;
        try out.writeAll(answer);
        try out.writeByte('\n');
        try out.flush();
    }
}

fn refuse(out: *Writer, code: i32, message: []const u8) Writer.Error!void {
    try Json.value(.{ .jsonrpc = "2.0", .id = null, .@"error" = .{ .code = code, .message = message } }, .{}, out);
    try out.writeByte('\n');
    try out.flush();
}

const testing = std.testing;
const Fixture = front_ns.Fixture;

const Client = struct {
    server: Server,
    arena: Allocator,

    fn request(self: *Client, line: []const u8) !Data {
        return turret.data.parseJson(self.arena, (try self.server.handle(self.arena, line)).?);
    }

    fn call(self: *Client, tool: []const u8, args: anytype) !Data {
        const line = try Json.valueAlloc(self.arena, .{ .jsonrpc = "2.0", .id = 1, .method = "tools/call", .params = .{ .name = tool, .arguments = args } }, .{});
        return (try self.request(line)).get("result").?;
    }

    fn textOf(result: Data, index: usize) []const u8 {
        return result.get("content").?.list[index].get("text").?.string;
    }
};

test "the protocol, and three tools with the whole API in one description" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var front: Front = .init(f.host(.{}));
    defer front.deinit();
    var client: Client = .{ .server = .init(&front, "1"), .arena = f.arena.allocator() };
    defer client.server.deinit();
    const hello = try client.request("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}");
    try testing.expectEqualStrings("jig", hello.get("result").?.get("serverInfo").?.get("name").?.string);
    const line = (try client.server.handle(client.arena, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\"}")).?;
    try testing.expect(line.len < 6000);
    const listed = try turret.data.parseJson(client.arena, line);
    try testing.expectEqual(7, listed.get("id").?.int);
    const tools = listed.get("result").?.get("tools").?.list;
    try testing.expectEqual(3, tools.len);
    for ([_][]const u8{ "jig.find({", "jig.symbols({", "jig.read({", "jig.edit({", "jig.check({", "jig.pause({", reads_text }) |part| {
        try testing.expect(std.mem.find(u8, tools[1].get("description").?.string, part) != null);
    }
    try testing.expect(tools[1].get("annotations").?.get("readOnlyHint").?.bool);

    // Whatever is malformed is refused, also when it names one of the tools.
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "{", "-32700" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":[],\"method\":\"tools/list\"}", "-32600" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1e300,\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":{\"script\":\"1\"}}}", "-32600" },
        .{ "{\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":{\"script\":\"1\"}}}", "-32600" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"rm\"}}", "-32602" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":3}}", "-32602" },
    }) |case| try testing.expect(std.mem.find(u8, (try client.server.handle(client.arena, case[0])).?, case[1]) != null);
    try testing.expectEqual(null, try client.server.handle(client.arena, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":{\"script\":\"1\"}}}"));
}

test "results and receipts are apart, and the examples work" {
    var f: Fixture = try .init(&.{.{ .path = "src/a.zig", .text = "const count = 1;\n" }});
    defer f.deinit();
    var front: Front = .init(f.host(.{ .allow_mutate = true }));
    defer front.deinit();
    var client: Client = .{ .server = .init(&front, "1"), .arena = f.arena.allocator() };
    defer client.server.deinit();

    const shown = try client.call("exec", .{ .script = example });
    try testing.expectEqualStrings("{\"files\":1,\"left\":1}", Client.textOf(shown, 0));
    try testing.expectEqual(1, shown.get("content").?.list.len);

    const failed = try client.call("exec", .{ .script = "jig.edit({ dry_run: false, ops: [{ kind: \"exact\", path: \"src/a.zig\", old: \"1\", new: \"2\" }] })\nfail(\"x\")" });
    try testing.expect(failed.get("isError").?.bool);
    const receipt = try turret.data.parseJson(client.arena, Client.textOf(failed, 1));
    try testing.expectEqualStrings("src/a.zig", receipt.get("files").?.list[0].get("path").?.string);
    try f.expectFile("src/a.zig", "const count = 2;\n");

    const paused = try turret.data.parseJson(client.arena, Client.textOf(try client.call("exec", .{ .script = "jig.pause({ key: \"k\", show: [1] })" }), 0));
    try testing.expectEqual(1, paused.get("show").?.list[0].int);
    const resumed = try client.call("resume", .{ .snapshot = paused.get("snapshot").?.string, .wait_key = "k", .value = 5 });
    try testing.expectEqualStrings("5", Client.textOf(resumed, 0));

    const wrong = try client.call("exec", .{ .scrip = "1" });
    try testing.expect(wrong.get("isError").?.bool);
    try testing.expect(std.mem.find(u8, Client.textOf(wrong, 0), "did you mean `script`") != null);
    const found = Client.textOf(try client.call("discover", .{ .query = "jig.edit" }), 0);
    try testing.expectStringStartsWith(found, "jig.edit({ ops: [");
}

test "the server goes on after lines it cannot use" {
    var f: Fixture = try .init(&.{});
    defer f.deinit();
    var front: Front = .init(f.host(.{}));
    defer front.deinit();
    var server: Server = .init(&front, "1");
    defer server.deinit();
    const long: [300]u8 = @splat('x');
    const input = "\n{\n" ++ long ++ "\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\r\n";
    var source: Io.Reader = .fixed(input);
    var buffer: [128]u8 = undefined;
    var limited = source.limited(.unlimited, &buffer);
    var out: Writer.Allocating = .init(f.arena.allocator());
    try serve(&server, testing.allocator, &limited.interface, &out.writer);
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    for ([_][]const u8{ "-32700", "-32600", "\"result\"" }) |expected| try testing.expect(std.mem.find(u8, lines.next().?, expected) != null);
}
