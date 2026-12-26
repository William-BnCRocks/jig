//! Command line front end for the `non_zig` gate.
//!
//! Exit codes: 0 when the repo passes, 1 when it does not, 2 when the arguments
//! or the input could not be used.

const std = @import("std");
const non_zig = @import("root.zig");
const rules = non_zig.check;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const OUTPUT_BUFFER_BYTES: usize = 16 * 1024;

const usage =
    \\usage: non-zig [options] [DIR]
    \\
    \\Checks that DIR (default: .) holds no files of other languages, except for
    \\those that its non_zig_allow.zon lists with a reason.
    \\
    \\  --allow-file PATH  the list, as a path from DIR (default: non_zig_allow.zon)
    \\  --allow-stale      do not fail for listed files that are gone
    \\  --max-legacy-remove N
    \\                     fail unless exactly N entries are legacy_remove, instead of
    \\                     the max_legacy_remove of the list
    \\  --base-list PATH   the list of the base branch, as a path from DIR; fail when
    \\                     its max_legacy_remove is lower, or there is none any more
    \\  --ext .EXT         ban this extension; the first one replaces the default list
    \\  --exclude DIR      also leave out directories of this name, or at this path
    \\  --summary          count the listed files by category
    \\  --help             show this message
    \\
;

const Arguments = struct {
    dir: []const u8 = ".",
    allow_file: ?[]const u8 = null,
    base_list: ?[]const u8 = null,
    is_help: bool = false,
    has_summary: bool = false,
    options: rules.Options = .{},

    fn parse(arena: Allocator, args: []const []const u8) (Allocator.Error || error{Usage})!Arguments {
        var arguments: Arguments = .{};
        var extensions: std.ArrayList([]const u8) = .empty;
        var excluded: std.ArrayList([]const u8) = .empty;
        try excluded.appendSlice(arena, &rules.default_excluded);
        var has_dir = false;
        var index: usize = 0;
        while (index < args.len) : (index += 1) {
            const arg = args[index];
            if (std.mem.eql(u8, arg, "--help")) {
                arguments.is_help = true;
            } else if (std.mem.eql(u8, arg, "--summary")) {
                arguments.has_summary = true;
            } else if (std.mem.eql(u8, arg, "--allow-stale")) {
                arguments.options.allow_stale = true;
            } else if (std.mem.eql(u8, arg, "--allow-file")) {
                arguments.allow_file = try value(args, &index);
            } else if (std.mem.eql(u8, arg, "--base-list")) {
                arguments.base_list = try value(args, &index);
            } else if (std.mem.eql(u8, arg, "--max-legacy-remove")) {
                const number = try value(args, &index);
                arguments.options.max_legacy_remove = std.fmt.parseInt(usize, number, 10) catch return error.Usage;
            } else if (std.mem.eql(u8, arg, "--ext")) {
                const extension = try value(args, &index);
                if (extension.len < 2 or extension[0] != '.') return error.Usage;
                try extensions.append(arena, extension);
            } else if (std.mem.eql(u8, arg, "--exclude")) {
                try excluded.append(arena, try value(args, &index));
            } else {
                if (has_dir or std.mem.startsWith(u8, arg, "-")) return error.Usage;
                has_dir = true;
                arguments.dir = arg;
            }
        }
        if (extensions.items.len > 0) arguments.options.extensions = extensions.items;
        arguments.options.excluded = excluded.items;
        return arguments;
    }

    fn value(args: []const []const u8, index: *usize) error{Usage}![]const u8 {
        index.* += 1;
        if (index.* == args.len or args[index.*].len == 0) return error.Usage;
        return args[index.*];
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const arguments = Arguments.parse(arena, if (args.len > 0) args[1..] else args) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Usage => {
            std.debug.print("{s}", .{usage});
            return 2;
        },
    };
    var buffer: [OUTPUT_BUFFER_BYTES]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    var stderr = Io.File.stderr().writerStreaming(init.io, &.{});
    const code = run(init.gpa, init.io, arena, &arguments, &stdout.interface, &stderr.interface) catch |err| {
        try stdout.interface.flush();
        std.debug.print("non-zig: {s}: {t}\n", .{ arguments.dir, err });
        return 2;
    };
    try stdout.interface.flush();
    return code;
}

fn run(gpa: Allocator, io: Io, arena: Allocator, arguments: *const Arguments, out: *Io.Writer, log: *Io.Writer) !u8 {
    if (arguments.is_help) {
        try out.writeAll(usage);
        return 0;
    }
    var root = try Io.Dir.cwd().openDir(io, arguments.dir, .{});
    defer root.close(io);
    var options = arguments.options;
    if (arguments.base_list) |path| options.base_max_legacy_remove = try non_zig.repo.readBaseMax(gpa, io, arena, root, path, log);
    const report = try non_zig.repo.checkRepo(gpa, io, arena, root, arguments.allow_file, options, log);
    for (report.problems) |problem| try problem.write(out);
    try out.print("non-zig: {d} files, {d} non-Zig files, {d} problems\n", .{ report.summary.files, report.summary.non_zig, report.problems.len });
    if (arguments.has_summary) try report.summary.write(out);
    return if (report.passed()) 0 else 1;
}

const testing = std.testing;

test "options are parsed, and anything else is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try Arguments.parse(arena, &.{});
    try testing.expectEqualStrings(".", plain.dir);
    try testing.expectEqualDeep(@as([]const []const u8, &rules.default_extensions), plain.options.extensions);

    const full = try Arguments.parse(arena, &.{ "--ext", ".lua", "app", "--exclude", "web/vendor", "--ext", ".rb", "--allow-stale", "--summary", "--allow-file", "a.zon" });
    try testing.expectEqualStrings("app", full.dir);
    try testing.expectEqualStrings("a.zon", full.allow_file.?);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ ".lua", ".rb" }), full.options.extensions);
    try testing.expectEqualDeep(@as([]const []const u8, &(rules.default_excluded ++ .{"web/vendor"})), full.options.excluded);
    try testing.expect(full.options.allow_stale and full.has_summary);
    const ratchet = try Arguments.parse(arena, &.{ "--max-legacy-remove", "7", "--base-list", "base.zon" });
    try testing.expectEqual(7, ratchet.options.max_legacy_remove);
    try testing.expectEqualStrings("base.zon", ratchet.base_list.?);

    for ([_][]const []const u8{ &.{"--ext"}, &.{ "--ext", "js" }, &.{ "--ext", "." }, &.{"--exclude"}, &.{"--allow-file"}, &.{"--strict"}, &.{ "a", "b" }, &.{"--base-list"}, &.{ "--max-legacy-remove", "-1" }, &.{ "--max-legacy-remove", "x" } }) |args| {
        try testing.expectError(error.Usage, Arguments.parse(arena, args));
    }
}

test "the exit code and the output tell whether the repo passes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(arena);
    const arguments: Arguments = .{ .dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena), .has_summary = true };

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "" });
    try testing.expectEqual(0, try run(testing.allocator, testing.io, arena, &arguments, &out.writer, &out.writer));
    try testing.expectStringStartsWith(out.written(), "non-zig: 1 files, 0 non-Zig files, 0 problems\n  platform_shim: 0\n");

    out.clearRetainingCapacity();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.py", .data = "" });
    try testing.expectEqual(1, try run(testing.allocator, testing.io, arena, &arguments, &out.writer, &out.writer));
    try testing.expectStringStartsWith(out.written(), "a.py: not Zig, and not listed;");
}

test "one legacy file more or less fails, and so does a number above the base branch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: Io.Writer.Allocating = .init(arena);
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    for ([_][]const u8{ "a.py", "b.py" }) |path| try tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });

    const Step = struct { max: usize, base: usize, code: u8, says: []const u8 };
    for ([_]Step{
        .{ .max = 2, .base = 2, .code = 0, .says = "0 problems" },
        .{ .max = 1, .base = 2, .code = 1, .says = "2 legacy_remove entries, but max_legacy_remove is 1;" },
        .{ .max = 3, .base = 3, .code = 1, .says = "lower max_legacy_remove to 2" },
        .{ .max = 2, .base = 1, .code = 1, .says = "max_legacy_remove is 2, but 1 in the base list" },
    }) |step| {
        out.clearRetainingCapacity();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = rules.allow_file, .data = try arena.print(
            \\.{{ .max_legacy_remove = {d}, .entries = .{{
            \\    .{{ .path = "a.py", .category = .legacy_remove, .reason = "x" }},
            \\    .{{ .path = "b.py", .category = .legacy_remove, .reason = "x" }},
            \\}} }}
        , .{step.max}) });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "base.zon", .data = try arena.print(".{{ .max_legacy_remove = {d} }}", .{step.base}) });
        const arguments = try Arguments.parse(arena, &.{ dir, "--base-list", "base.zon" });
        try testing.expectEqual(step.code, try run(testing.allocator, testing.io, arena, &arguments, &out.writer, &out.writer));
        try testing.expect(std.mem.find(u8, out.written(), step.says) != null);
    }
}
