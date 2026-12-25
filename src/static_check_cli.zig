//! Command line front end for `static_check`.
//!
//! Exit codes: 0 when no error-severity finding was reported, 1 when at least
//! one was, 2 when the arguments or the input could not be used.

const std = @import("std");
const builtin = @import("builtin");
const static_check = @import("jig").static_check;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Most positional paths, and most values of each option, in one invocation.
const MAX_PATHS: usize = 256;
/// Most source files, and most directories, visited below one path.
const MAX_ENTRIES: usize = 16 * 1024;
/// Most parent directories searched for a build script.
const MAX_ANCESTORS: usize = 64;
/// Largest package manifest read.
const MAX_MANIFEST_BYTES: usize = 64 * 1024;
/// Most files checked at the same time.
const MAX_WORKERS: usize = 16;
const OUTPUT_BUFFER_BYTES: usize = 16 * 1024;

const usage =
    \\usage: static-check [--format text|json] [--exempt PATH]... [--allow-env NAME]... [PATH]...
    \\
    \\Checks .zig files under each PATH (default: src/).
    \\
    \\  --format text|json  output format (default: text)
    \\  --exempt PATH       treat a file or directory as entry-point code
    \\  --allow-env NAME    allow an environment variable that no-env-flag reports
    \\  --help              show this message
    \\
;

const Format = enum { text, json };

const Arguments = struct {
    format: Format = .text,
    help: bool = false,
    path_storage: [MAX_PATHS][]const u8 = undefined,
    path_count: usize = 0,
    exempt_storage: [MAX_PATHS][]const u8 = undefined,
    exempt_count: usize = 0,
    env_storage: [MAX_PATHS][]const u8 = undefined,
    env_count: usize = 0,

    const Error = error{ UnknownOption, MissingValue, UnknownFormat, TooManyPaths };

    fn parse(self: *Arguments, args: []const []const u8) Error!void {
        defer self.assertInvariants();
        var only_paths = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (only_paths or !std.mem.startsWith(u8, arg, "-")) {
                try push(&self.path_storage, &self.path_count, arg);
            } else if (std.mem.eql(u8, arg, "--")) {
                only_paths = true;
            } else if (std.mem.eql(u8, arg, "--help")) {
                self.help = true;
            } else if (try optionValue(args, &i, "--format")) |value| {
                self.format = std.meta.stringToEnum(Format, value) orelse return error.UnknownFormat;
            } else if (try optionValue(args, &i, "--exempt")) |value| {
                try push(&self.exempt_storage, &self.exempt_count, value);
            } else if (try optionValue(args, &i, "--allow-env")) |value| {
                try push(&self.env_storage, &self.env_count, value);
            } else return error.UnknownOption;
        }
    }

    fn assertInvariants(self: *const Arguments) void {
        std.debug.assert(self.path_count <= self.path_storage.len);
        std.debug.assert(self.exempt_count <= self.exempt_storage.len);
        std.debug.assert(self.env_count <= self.env_storage.len);
    }

    fn paths(self: *const Arguments) []const []const u8 {
        return if (self.path_count == 0) &.{"src/"} else self.path_storage[0..self.path_count];
    }

    fn exemptPaths(self: *const Arguments) []const []const u8 {
        return self.exempt_storage[0..self.exempt_count];
    }

    fn allowedEnv(self: *const Arguments) []const []const u8 {
        return self.env_storage[0..self.env_count];
    }

    fn push(storage: [][]const u8, count: *usize, value: []const u8) Error!void {
        if (count.* == storage.len) return error.TooManyPaths;
        storage[count.*] = value;
        count.* += 1;
    }

    /// Accepts both `--name value` and `--name=value`.
    fn optionValue(args: []const []const u8, i: *usize, name: []const u8) Error!?[]const u8 {
        const arg = args[i.*];
        if (!std.mem.startsWith(u8, arg, name)) return null;
        if (arg.len > name.len) return if (arg[name.len] == '=') arg[name.len + 1 ..] else null;
        if (i.* + 1 == args.len) return error.MissingValue;
        i.* += 1;
        return args[i.*];
    }
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    const arguments = try arena.create(Arguments);
    arguments.* = .{};
    arguments.parse(if (args.len > 0) args[1..] else args) catch |err| {
        std.debug.print("static-check: {s}\n{s}", .{ @errorName(err), usage });
        return 2;
    };

    var buffer: [OUTPUT_BUFFER_BYTES]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &stdout.interface;
    if (arguments.help) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }

    var report = try static_check.Report.init(init.gpa);
    defer report.deinit(init.gpa);
    const started = Io.Clock.awake.now(io);
    for (arguments.paths()) |path| {
        checkRoot(init.gpa, io, path, arguments, &report) catch |err| {
            std.debug.print("static-check: {s}: {s}\n", .{ path, @errorName(err) });
            return 2;
        };
    }
    const elapsed_ns = Io.Clock.awake.now(io).nanoseconds - started.nanoseconds;

    switch (arguments.format) {
        .text => try report.writeText(out),
        .json => try report.writeJson(out),
    }
    try out.flush();
    std.debug.print("static-check: finished in {d} ms\n", .{@divTrunc(elapsed_ns, std.time.ns_per_ms)});
    return if (report.hasErrors()) 1 else 0;
}

/// Checks a file, or every `.zig` file below a directory, in path order.
fn checkRoot(
    gpa: Allocator,
    io: Io,
    raw_root: []const u8,
    arguments: *const Arguments,
    report: *static_check.Report,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = normalizeRoot(raw_root);
    const cwd = Io.Dir.cwd();
    const absolute = try cwd.realPathFileAlloc(io, root, arena);
    const project = try findProjectRoot(io, arena, absolute);

    var options: static_check.Options = .{ .exempt_paths = arguments.exemptPaths(), .allowed_env = arguments.allowedEnv() };
    var prefix_buffer: [static_check.MAX_SUBJECT_BYTES]u8 = undefined;
    if (project) |dir| {
        const manifest_path = try std.fs.path.join(arena, &.{ dir, "build.zig.zon" });
        if (cwd.readFileAllocOptions(io, manifest_path, arena, .limited(MAX_MANIFEST_BYTES), .of(u8), 0)) |manifest| {
            options.project_env_prefix = static_check.projectEnvPrefix(manifest, &prefix_buffer);
        } else |err| if (err != error.FileNotFound) return err;
    }

    const files = try collectFiles(io, arena, root);
    if (files.len == 0) return error.NoZigFiles;
    // Without a project, keep the name of the root itself as the first component.
    const scope_base = project orelse std.fs.path.dirname(absolute) orelse absolute;
    const work = try arena.alloc(FileWork, files.len);
    for (files, work) |path, *item| {
        const full = try std.mem.concat(arena, u8, &.{ absolute, path[root.len..] });
        item.* = .{ .path = path, .scope_path = std.mem.trimStart(u8, full[scope_base.len..], "/\\") };
    }
    try checkFiles(gpa, io, arena, work, options, report);
}

const FileWork = struct {
    path: []const u8,
    scope_path: []const u8,
    findings: []const static_check.Diagnostic = &.{},
    failure: ?anyerror = null,
};

/// Checks files on several threads. Each worker has its own report, and the
/// findings are joined in file order, so the output does not depend on timing.
fn checkFiles(
    gpa: Allocator,
    io: Io,
    arena: Allocator,
    work: []FileWork,
    options: static_check.Options,
    report: *static_check.Report,
) !void {
    const cpu_count = std.Thread.getCpuCount() catch 1;
    const reports = try arena.alloc(static_check.Report, @min(work.len, cpu_count, MAX_WORKERS));
    var ready: usize = 0;
    defer for (reports[0..ready]) |*part| part.deinit(gpa);
    for (reports) |*part| {
        part.* = try .init(gpa);
        ready += 1;
    }

    var next: std.atomic.Value(usize) = .init(0);
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (reports) |*part| group.async(io, checkNext, .{ gpa, io, work, &next, options, part });
    try group.await(io);

    for (work) |item| if (item.failure) |err| return err;
    for (reports) |*part| report.addCounts(part);
    for (work) |item| report.copyFindings(item.findings);
}

fn checkNext(
    gpa: Allocator,
    io: Io,
    work: []FileWork,
    next: *std.atomic.Value(usize),
    options: static_check.Options,
    report: *static_check.Report,
) void {
    // Reused between files, so each one does not map and unmap its memory.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    while (true) {
        const index = next.fetchAdd(1, .monotonic);
        if (index >= work.len) return;
        const item = &work[index];
        const first = report.len;
        checkFile(scratch.allocator(), io, item, options, report) catch |err| {
            item.failure = err;
        };
        item.findings = report.diagnostics()[first..];
        _ = scratch.reset(.retain_capacity);
    }
}

fn checkFile(
    arena: Allocator,
    io: Io,
    item: *const FileWork,
    options: static_check.Options,
    report: *static_check.Report,
) !void {
    const limit: Io.Limit = .limited(static_check.MAX_SOURCE_BYTES + 2);
    const text = Io.Dir.cwd().readFileAllocOptions(io, item.path, arena, limit, .of(u8), 0) catch |err| switch (err) {
        error.StreamTooLong => return static_check.reportOversized(item.path, report),
        else => return err,
    };
    try static_check.checkSource(arena, .{ .path = item.path, .scope_path = item.scope_path, .text = text }, options, report);
}

/// Drops trailing separators, except from a file system root. A backslash
/// separates only on Windows; elsewhere it is part of a file name.
fn normalizeRoot(raw_root: []const u8) []const u8 {
    const separators = if (builtin.os.tag == .windows) "/\\" else "/";
    const trimmed = std.mem.trimEnd(u8, raw_root, separators);
    if (trimmed.len == 0) return raw_root;
    // On Windows `C:` is the current directory of that drive, not its root.
    const is_drive = builtin.os.tag == .windows and trimmed.len == 2 and trimmed[1] == ':';
    if (is_drive and raw_root.len > trimmed.len) return raw_root[0 .. trimmed.len + 1];
    return trimmed;
}

/// Outermost directory at or above `start` that holds a build script, so nested
/// packages such as `examples/demo` keep their position in the project. The
/// search stops at the repository root.
fn findProjectRoot(io: Io, arena: Allocator, start: []const u8) !?[]const u8 {
    var found: ?[]const u8 = null;
    var current: ?[]const u8 = start;
    for (0..MAX_ANCESTORS) |_| {
        const dir = current orelse break;
        const script = try std.fs.path.join(arena, &.{ dir, "build.zig" });
        if (Io.Dir.cwd().access(io, script, .{})) |_| {
            found = dir;
        } else |_| {}
        const repository = try std.fs.path.join(arena, &.{ dir, ".git" });
        if (Io.Dir.cwd().access(io, repository, .{})) |_| break else |_| {}
        current = std.fs.path.dirname(dir);
    }
    return found;
}

/// Walks with an explicit worklist. Linked directories are not entered, so the
/// walk cannot cycle.
fn collectFiles(io: Io, arena: Allocator, root: []const u8) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    const cwd = Io.Dir.cwd();
    const root_stat = try cwd.statFile(io, root, .{});
    if (root_stat.kind != .directory) {
        if (!std.mem.endsWith(u8, root, ".zig")) return error.NotZigSource;
        try files.append(arena, root);
        return files.items;
    }

    var pending: std.ArrayList([]const u8) = .empty;
    try pending.append(arena, root);
    var next: usize = 0;
    while (next < pending.items.len) : (next += 1) {
        const parent = pending.items[next];
        var dir = try cwd.openDir(io, parent, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            const is_source = std.mem.endsWith(u8, entry.name, ".zig");
            var kind = entry.kind;
            if (kind == .unknown or (kind == .sym_link and is_source)) {
                kind = (try dir.statFile(io, entry.name, .{ .follow_symlinks = entry.kind == .sym_link })).kind;
                if (entry.kind == .sym_link and kind == .directory) continue;
            }
            const list = switch (kind) {
                .directory => if (isSkippedDir(entry.name)) continue else &pending,
                .file => if (is_source) &files else continue,
                else => continue,
            };
            if (list.items.len == MAX_ENTRIES) return error.TooManyEntries;
            try list.append(arena, try std.mem.concat(arena, u8, &.{
                parent, if (std.fs.path.isSep(parent[parent.len - 1])) "" else "/", entry.name,
            }));
        }
    }
    std.mem.sort([]const u8, files.items, {}, lessThanPath);
    return files.items;
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn isSkippedDir(name: []const u8) bool {
    return name[0] == '.' or std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "zig-pkg") or std.mem.eql(u8, name, "zig-cache");
}

test "arguments default to src and text" {
    var arguments: Arguments = .{};
    try arguments.parse(&.{});
    try std.testing.expectEqual(Format.text, arguments.format);
    try std.testing.expectEqual(1, arguments.paths().len);
    try std.testing.expectEqualStrings("src/", arguments.paths()[0]);
}

test "arguments accept options before and after paths" {
    var arguments: Arguments = .{};
    try arguments.parse(&.{ "--exempt", "src/a.zig", "lib", "--format=json", "--", "-odd" });
    try std.testing.expectEqual(Format.json, arguments.format);
    try std.testing.expectEqual(2, arguments.paths().len);
    try std.testing.expectEqualStrings("-odd", arguments.paths()[1]);
    try std.testing.expectEqualStrings("src/a.zig", arguments.exemptPaths()[0]);
}

test "arguments reject bad input" {
    const cases = [_]struct { []const []const u8, Arguments.Error }{
        .{ &.{"--formats"}, error.UnknownOption },
        .{ &.{"--format"}, error.MissingValue },
        .{ &.{ "--format", "xml" }, error.UnknownFormat },
    };
    for (cases) |case| {
        var arguments: Arguments = .{};
        try std.testing.expectError(case[1], arguments.parse(case[0]));
    }
}

test "walk finds nested files in order, skips caches, and honors project-relative exemptions" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The leading `tools` lies outside the project and must not exempt it.
    try tmp.dir.createDirPath(io, "tools/app/src/deep");
    try tmp.dir.createDirPath(io, "tools/app/cmd");
    try tmp.dir.createDirPath(io, "tools/app/.zig-cache");
    try tmp.dir.createDirPath(io, "tools/app/.git");
    const violation = "pub fn f() void {\n    @import(\"std\").process.exit(1);\n}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/app/build.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/app/build.zig.zon", .data = ".{ .name = .demo_app }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/app/src/z.zig", .data = violation });
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/app/src/deep/a.zig", .data = "const v = getenv(\"DEMO_APP_X\");\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/app/cmd/main.zig", .data = violation });
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/app/.zig-cache/c.zig", .data = violation });

    const root = try tmp.dir.realPathFileAlloc(io, "tools/app", gpa);
    defer gpa.free(root);
    var report = try static_check.Report.init(gpa);
    defer report.deinit(gpa);
    try checkRoot(gpa, io, root, &.{}, &report);

    try std.testing.expectEqual(4, report.files);
    try std.testing.expectEqual(2, report.total());
    try std.testing.expect(std.mem.endsWith(u8, report.diagnostics()[0].path, "src/deep/a.zig"));
    try std.testing.expectEqual(static_check.Rule.no_env_flag, report.diagnostics()[0].rule);
    try std.testing.expect(std.mem.endsWith(u8, report.diagnostics()[1].path, "src/z.zig"));
    try std.testing.expectError(error.FileNotFound, checkRoot(gpa, io, "no-such-dir", &.{}, &report));
}

test "an oversized file is reported and the walk continues" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app/.git");
    const violation = "pub fn f() void {\n    @import(\"std\").process.exit(1);\n}\n";
    // One byte over the bound is still read; the second size is past the read limit.
    const large = try gpa.alloc(u8, static_check.MAX_SOURCE_BYTES + 4096);
    defer gpa.free(large);
    @memset(large, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "app/a.zig", .data = violation });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/b.zig", .data = large });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/c.zig", .data = large[0 .. static_check.MAX_SOURCE_BYTES + 1] });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/d.zig", .data = violation });

    const root = try tmp.dir.realPathFileAlloc(io, "app", gpa);
    defer gpa.free(root);
    var report = try static_check.Report.init(gpa);
    defer report.deinit(gpa);
    try checkRoot(gpa, io, root, &.{}, &report);

    const Rule = static_check.Rule;
    const rules = [_]Rule{ .no_direct_io, .limit_exceeded, .limit_exceeded, .no_direct_io };
    const names = [_][]const u8{ "a.zig", "b.zig", "c.zig", "d.zig" };
    try std.testing.expectEqual(4, report.files);
    try std.testing.expectEqual(rules.len, report.diagnostics().len);
    for (rules, names, report.diagnostics()) |rule, name, diagnostic| {
        try std.testing.expectEqual(rule, diagnostic.rule);
        try std.testing.expectEqualStrings(name, std.fs.path.basename(diagnostic.path));
    }
}

test "trailing separators of the platform are trimmed from a root" {
    const common = [_][2][]const u8{
        .{ "src", "src" }, .{ "src/", "src" }, .{ "src//", "src" }, .{ "/", "/" }, .{ "\\", "\\" },
    };
    const windows = [_][2][]const u8{
        .{ "src\\", "src" }, .{ "src\\/\\", "src" }, .{ "a\\src\\", "a\\src" }, .{ "C:\\", "C:\\" }, .{ "C:/", "C:/" },
    };
    const posix = [_][2][]const u8{
        .{ "src\\", "src\\" }, .{ "src\\/", "src\\" }, .{ "a\\src\\", "a\\src\\" }, .{ "C:\\", "C:\\" }, .{ "C:/", "C:" },
    };
    for (common) |case| try std.testing.expectEqualStrings(case[1], normalizeRoot(case[0]));
    const native = if (builtin.os.tag == .windows) windows else posix;
    for (native) |case| try std.testing.expectEqualStrings(case[1], normalizeRoot(case[0]));
}

test "a POSIX directory whose name ends in a backslash is walked" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app\\");
    try tmp.dir.writeFile(io, .{ .sub_path = "app\\/a.zig", .data = "const v = getenv(\"FEATURE_X\");\n" });
    const root = try tmp.dir.realPathFileAlloc(io, "app\\", gpa);
    defer gpa.free(root);
    var report = try static_check.Report.init(gpa);
    defer report.deinit(gpa);
    try checkRoot(gpa, io, root, &.{}, &report);
    try std.testing.expectEqual(1, report.files);
    try std.testing.expectEqual(1, report.count(.no_env_flag));
}
