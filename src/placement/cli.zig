//! Command line front end for the placement contract.
//!
//! Exit codes: 0 when nothing is wrong, 1 when a check failed, 2 when the
//! arguments or the input could not be used.

const std = @import("std");
const placement = @import("jig").placement;
const static_check = @import("jig").static_check;
const contract = placement.contract;
const prove = placement.prove;
const render = placement.render;
const scan = placement.scan;
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Most files, and most directories, below one root.
const MAX_ENTRIES: usize = 256 * 1024;
/// Largest `AGENTS.md`, contract, package manifest or allowance file read.
const MAX_TEXT_BYTES: usize = 1024 * 1024;
/// Most findings printed for one rule in one file.
const MAX_LISTED: usize = 5;
/// Most paths given to one `git check-ignore`.
const MAX_GIT_PATHS: usize = 128;
const OUTPUT_BUFFER_BYTES: usize = 16 * 1024;

const usage =
    \\usage: placement [--config <file>] <command>
    \\
    \\  render <full|public>   write the block for AGENTS.md
    \\  render --check <file>  compare the block in a file with the contract
    \\  check <dir>            find misplaced code in a repo
    \\  brief <repo>           write the header of a launch prompt
    \\  prove                  prove every rule of the contract
    \\
    \\The contract is `placement.zon` in the checked directory, next to the checked
    \\file, or else in the working directory. Every command proves it first.
    \\
;

const Command = union(enum) {
    help,
    render: render.Audience,
    render_check: []const u8,
    check: []const u8,
    brief: []const u8,
    prove,
};

const Arguments = struct {
    /// The contract, when it is not where the command expects it.
    config: ?[]const u8 = null,
    command: Command,

    fn parse(all: []const []const u8) error{Usage}!Arguments {
        if (all.len > 0 and std.mem.eql(u8, all[0], "--config")) {
            if (all.len < 2) return error.Usage;
            return .{ .config = all[1], .command = try parseCommand(all[2..]) };
        }
        return .{ .command = try parseCommand(all) };
    }

    fn parseCommand(args: []const []const u8) error{Usage}!Command {
        if (args.len == 1 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "help"))) return .help;
        if (args.len == 1 and std.mem.eql(u8, args[0], "prove")) return .prove;
        if (args.len == 3 and std.mem.eql(u8, args[0], "render") and std.mem.eql(u8, args[1], "--check")) return .{ .render_check = args[2] };
        if (args.len != 2) return error.Usage;
        if (std.mem.eql(u8, args[0], "render")) return .{ .render = std.meta.stringToEnum(render.Audience, args[1]) orelse return error.Usage };
        if (std.mem.eql(u8, args[0], "check")) return .{ .check = args[1] };
        if (std.mem.eql(u8, args[0], "brief")) return .{ .brief = args[1] };
        return error.Usage;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const arguments = Arguments.parse(if (args.len > 0) args[1..] else args) catch {
        std.debug.print("{s}", .{usage});
        return 2;
    };
    var buffer: [OUTPUT_BUFFER_BYTES]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const code = run(init.gpa, init.io, arguments, &stdout.interface) catch |err| {
        try stdout.interface.flush();
        std.debug.print("placement: {t}\n", .{err});
        return 2;
    };
    try stdout.interface.flush();
    return code;
}

/// Fails with `error.UnprovedContract` when the contract cannot be trusted, so
/// that no command ever reports a pass by it.
fn run(gpa: Allocator, io: Io, arguments: Arguments, out: *Io.Writer) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const beside: []const u8 = switch (arguments.command) {
        .help => {
            try out.writeAll(usage);
            return 0;
        },
        .check => |path| path,
        .render_check => |path| std.fs.path.dirname(path) orelse ".",
        .render, .brief, .prove => ".",
    };
    const path = arguments.config orelse try std.fs.path.join(arena, &.{ beside, scan.config_file });
    const config = try readConfig(gpa, io, arena, path);
    var report: Io.Writer.Allocating = .init(arena);
    if (!try prove.proveConfig(gpa, &config, &report.writer)) {
        std.debug.print("{s}placement: the contract in {s} is not proved\n", .{ report.written(), path });
        return error.UnprovedContract;
    }
    switch (arguments.command) {
        .help => unreachable, // Handled above.
        .render => |audience| try render.writeBlock(out, &config, audience),
        .brief => |repo| try render.writeBrief(out, &config, repo),
        .render_check => |file| return checkBlock(io, arena, &config, file, out),
        .check => |dir| return checkRepo(gpa, io, arena, &config, dir, out),
        .prove => for (config.rules) |*rule| {
            const tally = try prove.proveRule(gpa, &config, rule, out);
            try out.print("{s}: ", .{rule.id});
            try tally.write(out);
            try out.writeByte('\n');
        },
    }
    return 0;
}

fn readConfig(gpa: Allocator, io: Io, arena: Allocator, path: []const u8) !contract.Config {
    const source = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| {
        std.debug.print("placement: cannot read the contract {s}; name another one with --config\n", .{path});
        return err;
    };
    return parseZon(contract.Config, gpa, arena, source, path);
}

fn parseZon(comptime T: type, gpa: Allocator, arena: Allocator, source: [:0]const u8, path: []const u8) !T {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseZon => {
            std.debug.print("{f}", .{diagnostics.fmt(path)});
            return error.InvalidZon;
        },
    };
}

fn checkBlock(io: Io, arena: Allocator, config: *const contract.Config, path: []const u8, out: *Io.Writer) !u8 {
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_TEXT_BYTES)) catch |err| {
        std.debug.print("placement: cannot read {s}\n", .{path});
        return err;
    };
    var dir = try Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{});
    defer dir.close(io);
    const repo = try repoName(io, arena, dir);

    const update = "write it again with `placement render full`, or `public` in a public repo";
    try out.print("{s}: ", .{path});
    switch (try render.checkFile(config, text, repo)) {
        .current => |audience| {
            try out.print("the {t} block is current\n", .{audience});
            return 0;
        },
        .differs => |line| try out.print("line {d} differs from the contract; {s}\n", .{ line, update }),
        .missing => try out.print("there is no generated block; {s}\n", .{update}),
        .unknown_audience => try out.print("the first line of the block names no known audience; {s}\n", .{update}),
        .unterminated => try out.print("the block has no end; {s}\n", .{update}),
        .duplicate => try out.writeAll("there is more than one generated block; keep one\n"),
        .leaks => |name| try out.print("this file is for a public repo and holds the private name '{s}'\n", .{name}),
        .full_in_public => try out.writeAll("this repo is public and holds the full block; use `placement render public`\n"),
    }
    return 1;
}

/// The package name of the repo in `dir`.
fn repoName(io: Io, arena: Allocator, dir: Io.Dir) !?[]const u8 {
    const manifest = dir.readFileAllocOptions(io, scan.manifest_name, arena, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return static_check.packageName(manifest);
}

fn checkRepo(gpa: Allocator, io: Io, arena: Allocator, config: *const contract.Config, path: []const u8, out: *Io.Writer) !u8 {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        std.debug.print("placement: cannot open the directory {s}\n", .{path});
        return err;
    };
    defer dir.close(io);

    var scanner: scan.Scanner = .{
        .gpa = gpa,
        .arena = arena,
        .rules = config.rules,
        .repo = try repoName(io, arena, dir),
    };
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (try collectFiles(gpa, io, arena, config.rules, dir)) |file| {
        defer _ = scratch.reset(.retain_capacity);
        const text: [:0]const u8 = if (!scan.needsText(file)) "" else dir.readFileAllocOptions(io, file, scratch.allocator(), .limited(scan.MAX_SOURCE_BYTES + 1), .of(u8), 0) catch |err| switch (err) {
            error.StreamTooLong => {
                try scanner.skipped(file, 1, 1, "file is larger than MAX_SOURCE_BYTES");
                continue;
            },
            else => {
                std.debug.print("placement: cannot read {s}\n", .{file});
                return err;
            },
        };
        try scanner.file(file, text);
    }

    const findings = try dropIgnored(gpa, io, arena, dir, scanner.findings.items);
    const problems = try scan.judge(arena, config.rules, findings, try readAllowances(gpa, io, arena, dir));
    for (problems) |problem| try writeProblem(out, config, problem);
    try out.print("placement: {d} files, {d} problems\n", .{ scanner.files, problems.len });
    return if (problems.len > 0) 1 else 0;
}

fn readAllowances(gpa: Allocator, io: Io, arena: Allocator, dir: Io.Dir) ![]const scan.Allowance {
    const source = dir.readFileAllocOptions(io, scan.allowance_file, arena, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    return (try parseZon(scan.AllowanceList, gpa, arena, source, scan.allowance_file)).allow;
}

/// All files that can matter, as paths from `root` in a fixed order. Links are
/// not followed. A copied package is reported once, by its manifest, so its other
/// files are left out.
fn collectFiles(gpa: Allocator, io: Io, arena: Allocator, rules: []const contract.Rule, root: Io.Dir) ![]const []const u8 {
    var files: std.ArrayList([]const u8) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    try pending.append(arena, "");
    var next: usize = 0;
    while (next < pending.items.len) : (next += 1) {
        const parent = pending.items[next];
        var dir = try root.openDir(io, if (parent.len == 0) "." else parent, .{ .iterate = true });
        defer dir.close(io);
        if (try copiedManifest(gpa, io, arena, rules, dir, parent)) |manifest| {
            try files.append(arena, manifest);
            continue;
        }
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| {
            const kind = if (entry.kind != .unknown) entry.kind else (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind;
            const list = switch (kind) {
                .directory => if (isSkippedDir(entry.name)) continue else &pending,
                .file => &files,
                else => continue,
            };
            if (list.items.len == MAX_ENTRIES) return error.TooManyEntries;
            try list.append(arena, try joined(arena, parent, entry.name));
        }
    }
    std.mem.sort([]const u8, files.items, {}, lessThanPath);
    return files.items;
}

fn copiedManifest(gpa: Allocator, io: Io, arena: Allocator, rules: []const contract.Rule, dir: Io.Dir, parent: []const u8) !?[]const u8 {
    if (parent.len == 0) return null;
    const text = dir.readFileAllocOptions(io, scan.manifest_name, gpa, .limited(MAX_TEXT_BYTES), .of(u8), 0) catch |err| switch (err) {
        // The scan reads it again and reports any other trouble.
        error.FileNotFound, error.StreamTooLong, error.IsDir => return null,
        else => return err,
    };
    defer gpa.free(text);
    const path = try joined(arena, parent, scan.manifest_name);
    return if (scan.vendoredPackage(rules, path, text) != null) path else null;
}

fn joined(arena: Allocator, parent: []const u8, name: []const u8) ![]const u8 {
    return if (parent.len == 0) arena.dupe(u8, name) else std.mem.concat(arena, u8, &.{ parent, "/", name });
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Tool state and fetched packages.
fn isSkippedDir(name: []const u8) bool {
    if (name[0] == '.') return true;
    for ([_][]const u8{ "zig-out", "zig-pkg", "zig-cache", "node_modules" }) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    }
    return false;
}

/// Removes findings in files that git ignores, such as build output. Without
/// git, or outside a repo, all of them stay.
fn dropIgnored(gpa: Allocator, io: Io, arena: Allocator, dir: Io.Dir, findings: []scan.Finding) ![]scan.Finding {
    var ignored: std.StringHashMapUnmanaged(void) = .empty;
    var argv: std.ArrayList([]const u8) = .empty;
    const command = [_][]const u8{ "git", "-c", "core.fsmonitor=false", "-c", "core.quotePath=false", "check-ignore", "--" };
    try argv.appendSlice(arena, &command);
    for (findings, 0..) |finding, index| {
        // Findings of one file follow each other.
        const is_last = index + 1 == findings.len;
        if (is_last or !std.mem.eql(u8, finding.path, findings[index + 1].path)) {
            // Without the `./`, a path such as `:a` has a meaning of its own.
            try argv.append(arena, try std.mem.concat(arena, u8, &.{ "./", finding.path }));
        }
        if (!is_last and argv.items.len < command.len + MAX_GIT_PATHS) continue;
        const result = std.process.run(gpa, io, .{ .argv = argv.items, .cwd = .{ .dir = dir } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return findings,
        };
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        var paths = std.mem.tokenizeScalar(u8, result.stdout, '\n');
        while (paths.next()) |path| {
            const plain = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
            try ignored.put(arena, try arena.dupe(u8, plain), {});
        }
        argv.shrinkRetainingCapacity(command.len);
    }
    var kept: usize = 0;
    for (findings) |finding| {
        if (ignored.contains(finding.path)) continue;
        findings[kept] = finding;
        kept += 1;
    }
    return findings[0..kept];
}

fn writeProblem(out: *Io.Writer, config: *const contract.Config, problem: scan.Problem) !void {
    const file = scan.allowance_file;
    try out.print("{s}: [{s}] ", .{ problem.path, problem.rule });
    switch (problem.kind) {
        .unknown_rule => return out.print("{s} names a rule that does not exist\n", .{file}),
        .missing_reason => return out.print("the entry in {s} needs a reason\n", .{file}),
        .duplicate => return out.print("{s} has more than one entry for this rule and file\n", .{file}),
        .stale => return if (problem.found == 0)
            out.print("nothing found; remove the entry from {s}\n", .{file})
        else
            out.print("{d} found, {d} allowed; lower the count in {s} to {d}\n", .{ problem.found, problem.allowed, file, problem.found }),
        .violation => {},
    }
    try out.print("{d} found, {d} allowed\n", .{ problem.found, problem.allowed });
    for (problem.findings, 0..) |finding, index| {
        if (index == MAX_LISTED) {
            try out.print("  and {d} more\n", .{problem.findings.len - index});
            break;
        }
        try out.print("  {s}:{d}:{d}: {s}\n", .{ finding.path, finding.line, finding.column, finding.subject });
    }
    if (contract.findRule(config, problem.rule)) |rule| {
        try out.writeAll("  use instead: ");
        try render.writeUse(out, config, rule, .full);
        try out.writeByte('\n');
    }
}

const testing = std.testing;

test "commands are parsed, and anything else is an error" {
    try testing.expectEqual(Arguments{ .command = .{ .render = .public } }, try Arguments.parse(&.{ "render", "public" }));
    try testing.expectEqualStrings("A.md", (try Arguments.parse(&.{ "render", "--check", "A.md" })).command.render_check);
    try testing.expectEqualStrings(".", (try Arguments.parse(&.{ "check", "." })).command.check);
    const brief = try Arguments.parse(&.{ "--config", "a.zon", "brief", "acme-ui" });
    try testing.expectEqualStrings("a.zon", brief.config.?);
    try testing.expectEqualStrings("acme-ui", brief.command.brief);
    try testing.expectEqual(.prove, std.meta.activeTag((try Arguments.parse(&.{"prove"})).command));
    for ([_][]const []const u8{
        &.{},           &.{"render"},              &.{ "render", "secret" }, &.{ "render", "--check" },      &.{"check"}, &.{ "check", "a", "b" }, &.{ "fleet", "x" },
        &.{"--config"}, &.{ "--config", "a.zon" }, &.{ "prove", "x" },       &.{ "check", ".", "--config" },
    }) |args| try testing.expectError(error.Usage, Arguments.parse(args));
}

const contract_text = @embedFile("fixture.zon");

const Fixture = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = scan.config_file, .data = contract_text });
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirnamePosix(path)) |dir| try self.tmp.dir.createDirPath(testing.io, dir);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn expect(self: *Fixture, command: std.meta.Tag(Command), path: []const u8, code: u8, parts: []const []const u8) !void {
        const full = try std.fs.path.join(testing.allocator, &.{ self.root, path });
        defer testing.allocator.free(full);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        errdefer std.debug.print("got:\n{s}", .{out.written()});
        const got = try run(testing.allocator, testing.io, .{ .command = switch (command) {
            .check => .{ .check = full },
            .render_check => .{ .render_check = full },
            else => unreachable,
        } }, &out.writer);
        try testing.expectEqual(code, got);
        for (parts) |part| {
            errdefer std.debug.print("missing: {s}\n", .{part});
            try testing.expect(std.mem.find(u8, out.written(), part) != null);
        }
    }

    fn git(self: *Fixture, args: []const []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.append(testing.allocator, "git");
        try argv.appendSlice(testing.allocator, args);
        const result = std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .cwd = .{ .dir = self.tmp.dir } }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expect(result.term.success());
    }
};

const client_file = "const c = @import(\"std\").http.Client;\n";

test "check finds each kind of misplaced code in a repo and skips tool state" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.git(&.{ "init", "-q" });
    try fixture.write("build.zig.zon", ".{ .name = .some_app }");
    try fixture.write("src/clean.zig", "const a = 1;\n");
    try fixture.expect(.check, "", 0, &.{"placement: 3 files, 0 problems"});

    try fixture.write("src/net.zig", client_file);
    try fixture.write("web/overlay.js", "1");
    try fixture.write("game/Data.luau", "store:WriteRaw(1)");
    try fixture.write("vendor/ui/build.zig.zon", ".{ .name = .acme_ui }");
    try fixture.write("vendor/ui/src/x.zig", client_file);
    try fixture.write("vendor/ui/host.js", "1");
    try fixture.write("zig-pkg/a/x.zig", client_file);
    try fixture.write(".zig-cache/x.zig", client_file);
    try fixture.expect(.check, "", 1, &.{
        "src/net.zig: [http.client] 1 found, 0 allowed\n  src/net.zig:1:11: std.http.Client\n  use instead: `acme_net.client.request`",
        "web/overlay.js: [lang.script]",
        "game/Data.luau: [store.raw]",
        "vendor/ui/build.zig.zon: [deps.copied]",
        "placement: 7 files, 4 problems",
    });
}

test "check holds a repo to its allowances and leaves out ignored files" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    try fixture.git(&.{ "init", "-q" });
    try fixture.write("src/net.zig", client_file);
    try fixture.write(".gitignore", "/dist/\n");
    try fixture.write("dist/app.js", "1");
    // More files than one git command gets.
    for (0..MAX_GIT_PATHS + 2) |index| {
        var name: [32]u8 = undefined;
        try fixture.write(try std.fmt.bufPrint(&name, "dist/{d}.js", .{index}), "1");
    }
    const list = ".{{ .allow = .{{ .{{ .rule = \"http.client\", .path = \"src/net.zig\", .count = {d}, .reason = \"{s}\" }} }} }}";
    var buffer: [256]u8 = undefined;
    try fixture.write(scan.allowance_file, try std.fmt.bufPrint(&buffer, list, .{ 1, "waits for one call with TLS" }));
    try fixture.expect(.check, "", 0, &.{"0 problems"});
    try fixture.write("src/net.zig", client_file ++ "const d = c;\n");
    try fixture.expect(.check, "", 1, &.{"2 found, 1 allowed"});
    try fixture.write(scan.allowance_file, try std.fmt.bufPrint(&buffer, list, .{ 3, "waits for one call with TLS" }));
    try fixture.expect(.check, "", 1, &.{"2 found, 3 allowed; lower the count in placement.allow.zon to 2"});
    try fixture.write(scan.allowance_file, try std.fmt.bufPrint(&buffer, list, .{ 2, "" }));
    try fixture.expect(.check, "", 1, &.{ "needs a reason", "2 found, 0 allowed" });
}

test "render --check reads the repo beside the file" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try render.writeBlock(&out.writer, &contract.fixture, .full);
    try fixture.write("AGENTS.md", out.written());
    try fixture.expect(.render_check, "AGENTS.md", 0, &.{"the full block is current"});
    try fixture.write("build.zig.zon", ".{ .name = .acme_net }");
    try fixture.expect(.render_check, "AGENTS.md", 1, &.{"this repo is public"});
    try fixture.write("build.zig.zon", ".{ .name = .some_app }");
    try out.writer.writeAll("mine\n");
    try fixture.write("AGENTS.md", out.written());
    try fixture.expect(.render_check, "AGENTS.md", 0, &.{});
    const never = std.mem.find(u8, out.written(), "std.http.Client").?;
    out.written()[never] = 'S';
    try fixture.write("AGENTS.md", out.written());
    try fixture.expect(.render_check, "AGENTS.md", 1, &.{"line 8 differs from the contract"});
    try fixture.write("AGENTS.md", "# Mine\n");
    try fixture.expect(.render_check, "AGENTS.md", 1, &.{"there is no generated block"});
}

test "a contract that is not proved stops every command" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const path = try std.fs.path.join(testing.allocator, &.{ fixture.root, scan.config_file });
    defer testing.allocator.free(path);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(0, try run(testing.allocator, testing.io, .{ .config = path, .command = .prove }, &out.writer));
    try testing.expect(std.mem.find(u8, out.written(), "http.client: 3/3 planted mistakes caught, 2/2 bans proved, 1/1 lookalikes silent\n") != null);

    // Nothing plants this name, so the ban could be dead without anyone knowing.
    const dead = try std.mem.replaceOwned(u8, testing.allocator, contract_text, "\"legacy.writeRaw\"", "\"legacy.writeRow\"");
    defer testing.allocator.free(dead);
    try fixture.write(scan.config_file, dead);
    out.clearRetainingCapacity();
    for ([_]Command{ .prove, .{ .check = fixture.root }, .{ .render = .public }, .{ .brief = "acme-ui" } }) |command| {
        try testing.expectError(error.UnprovedContract, run(testing.allocator, testing.io, .{ .config = path, .command = command }, &out.writer));
    }
    try testing.expectEqual(0, out.written().len);
}

test "the contract may be elsewhere, and must be somewhere" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    // The repo around this one ignores the directory of the fixture.
    try fixture.git(&.{ "init", "-q" });
    try fixture.write("shared/rules.zon", contract_text);
    try fixture.write("repo/src/net.zig", client_file);
    const root = try std.fs.path.join(testing.allocator, &.{ fixture.root, "repo" });
    defer testing.allocator.free(root);
    const shared = try std.fs.path.join(testing.allocator, &.{ fixture.root, "shared", "rules.zon" });
    defer testing.allocator.free(shared);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(1, try run(testing.allocator, testing.io, .{ .config = shared, .command = .{ .check = root } }, &out.writer));
    try testing.expect(std.mem.find(u8, out.written(), "[http.client] 1 found") != null);
    try testing.expectError(error.FileNotFound, run(testing.allocator, testing.io, .{ .command = .{ .check = root } }, &out.writer));
}
