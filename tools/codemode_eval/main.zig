//! Measures what one script saves over single calls. Both ways make the same three
//! calls on a copy of the same files, through the same MCP server: list the
//! declarations, rename one everywhere, check the result. One way sends each call
//! on its own and gets its whole result back. The other sends one script that
//! returns what the task asks for.
//!
//! Run it from the root of jig with `zig build eval-codemode`. It fails when both
//! ways do not leave the same files, or when the script saves nothing.

const std = @import("std");
const jig = @import("jig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const codemode = jig.codemode;

const sources = "src/non_zig";
const files = [_][]const u8{ "check.zig", "cli.zig", "repo.zig", "root.zig" };

const symbols_call = "jig.symbols({ path: \"" ++ sources ++ "\" })";
const edit_call = "jig.edit({ dry_run: false, ops: [{ kind: \"rename_ident\", path: \"" ++ sources ++ "\", old: \"isBanned\", new: \"hasBannedExtension\" }] })";
const check_call = "jig.check({ kind: \"static_check\", path: \"" ++ sources ++ "\", exempt: [\"" ++ sources ++ "/cli.zig\", \"" ++ sources ++ "/repo.zig\"] })";

const chained =
    "let found = " ++ symbols_call ++ ".rows.filter(s => s.name == \"isBanned\")\n" ++
    "if len(found) != 1 { fail(\"expected one declaration\") }\n" ++
    "let edited = " ++ edit_call ++ "\n" ++
    "if !edited.ok { return edited.problems }\n" ++
    "let checked = " ++ check_call ++ "\n" ++
    "return { changed: edited.files_changed, lines: edited.diff_lines, passed: checked.passed, findings: checked.findings }";

const Total = struct {
    requests: usize = 0,
    sent: usize = 0,
    received: usize = 0,

    fn bytes(self: Total) usize {
        return self.sent + self.received;
    }

    fn print(self: Total, out: *Io.Writer, name: []const u8) !void {
        try out.print("{s:<14} {d:>8} {d:>10} {d:>14} {d:>11}\n", .{ name, self.requests, self.sent, self.received, self.bytes() });
    }
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    var random: [8]u8 = undefined;
    io.random(&random);
    const cwd = Io.Dir.cwd();
    const base = try arena.print(".zig-cache/codemode-eval-{x}", .{&random});
    defer cwd.deleteTree(io, base) catch {};

    const direct = try measure(init.gpa, arena, io, try std.fs.path.join(arena, &.{ base, "direct" }), &.{ symbols_call, edit_call, check_call });
    const script = try measure(init.gpa, arena, io, try std.fs.path.join(arena, &.{ base, "script" }), &.{chained});
    for (files) |name| {
        var texts: [2][]const u8 = undefined;
        for (&texts, [_][]const u8{ "direct", "script" }) |*text, way| {
            text.* = try cwd.readFileAlloc(io, try std.fs.path.join(arena, &.{ base, way, sources, name }), arena, .limited(1 << 20));
        }
        if (!std.mem.eql(u8, texts[0], texts[1])) return error.DifferentResults;
        if (std.mem.eql(u8, name, "check.zig") and std.mem.find(u8, texts[0], "fn hasBannedExtension") == null) return error.NothingRenamed;
    }

    var buffer: [1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    try out.print("symbols -> edit -> check   requests bytes sent bytes received bytes total\n", .{});
    try direct.print(out, "single calls");
    try script.print(out, "one script");
    try out.print("saved: {d:.1}% of the requests, {d:.1}% of the bytes\n", .{
        saved(direct.requests, script.requests), saved(direct.bytes(), script.bytes()),
    });
    try out.flush();
    return if (script.requests < direct.requests and script.bytes() < direct.bytes()) 0 else 1;
}

fn saved(before: usize, after: usize) f64 {
    return 100 * (1 - @as(f64, @floatFromInt(after)) / @as(f64, @floatFromInt(before)));
}

/// Counts the JSON-RPC lines that `scripts` take, one request each.
fn measure(gpa: Allocator, arena: Allocator, io: Io, path: []const u8, scripts: []const []const u8) !Total {
    const cwd = Io.Dir.cwd();
    var root = try cwd.createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } });
    defer root.close(io);
    try root.createDirPath(io, sources);
    for (files) |name| {
        const file = try std.fs.path.join(arena, &.{ sources, name });
        try root.writeFile(io, .{ .sub_path = file, .data = try cwd.readFileAlloc(io, file, arena, .limited(1 << 20)) });
    }
    var front: codemode.Front = .init(.{ .gpa = gpa, .io = io, .root = root, .options = .{ .allow_mutate = true } });
    defer front.deinit();
    var server: codemode.mcp.Server = .init(&front, jig.version);
    defer server.deinit();
    var total: Total = .{};
    for (scripts, 1..) |script, id| {
        const request = try std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "tools/call",
            .params = .{ .name = "exec", .arguments = .{ .script = script } },
        }, .{});
        const answer = (try server.handle(arena, request)).?;
        if (std.mem.find(u8, answer, "\"isError\"") != null) {
            std.debug.print("{s}\n", .{answer});
            return error.ScriptFailed;
        }
        total.requests += 1;
        // Each line ends with a newline.
        total.sent += request.len + 1;
        total.received += answer.len + 1;
    }
    return total;
}
