//! Command line for `affected_tests`: plans, runs and records test targets.
//!
//! Exit codes: 0 when every target passed or was skipped, 1 when a target
//! failed, 2 for usage and setup errors.

const std = @import("std");
const builtin = @import("builtin");
const affected_tests = @import("affected_tests.zig");
const compiler_ns = @import("test_loop/compiler.zig");
const test_deps_graph = @import("test_deps_graph.zig");
const Allocator = std.mem.Allocator;
const Cache = affected_tests.Cache;
const Compiler = compiler_ns.Compiler;
const Dir = std.Io.Dir;
const Graph = affected_tests.Graph;
const Io = std.Io;
const Item = affected_tests.Item;
const NamedPath = affected_tests.NamedPath;
const Plan = affected_tests.Plan;
const Salt = affected_tests.Salt;
const TestDeps = test_deps_graph.TestDeps;
const Writer = std.Io.Writer;

pub const MAX_COMMAND_ARGS = 64;
pub const MAX_COMMAND_BYTES = 8 * 1024;
/// More affected tests than this are not worth a filter each.
pub const MAX_TEST_FILTERS = 256;
/// Fits the command line limit of every platform.
pub const MAX_TEST_FILTER_BYTES = 16 * 1024;
pub const MAX_GIT_OUTPUT_BYTES = 32 * 1024 * 1024;

const default_exec = "{zig} test -O {optimize} {entry}";
const filters_word = "{test_filters}";
/// Every target depends on these, whether they exist or not.
const build_paths = [_][]const u8{ "build.zig", "build.zig.zon" };

const usage =
    \\Usage: zig build test-affected -- [options]
    \\
    \\Runs the test targets whose sources changed since their last pass.
    \\
    \\  --root <dir>              Repository root (default: .)
    \\  --cache <path>            Recorded passes, relative to the root
    \\                            (default: .jig-cache/affected-tests.tsv)
    \\  --target <name=entry.zig> Test target, repeatable (default: discover
    \\                            packages/*/root.zig and src/root.zig)
    \\  --module <name=path>      File behind a named import, repeatable. A name
    \\                            may be given several files
    \\  --external <name>         Named import covered by build.zig or
    \\                            build.zig.zon, repeatable
    \\  --input <path>            File every target depends on, repeatable
    \\                            (build.zig and build.zig.zon always are)
    \\  --all                     Run every target
    \\  --dry-run                 Print the plan only
    \\  --record-pass <name>      Record a pass without running, repeatable
    \\  --exec <template>         Command per target, split at spaces, run in the
    \\                            root without a shell. Replaces {name}, {entry},
    \\                            {zig} and {optimize}. The word {test_filters}
    \\                            becomes a --test-filter per selected test, and
    \\                            is implied at the end of the default
    \\                            (default: {zig} test -O {optimize} {entry}).
    \\                            Without {zig} the compiler is unknown, so
    \\                            every target runs and no pass is recorded
    \\  --optimize <mode>         Value of {optimize} (default: debug)
    \\  --zig <path>              Value of {zig} (default: zig). A recorded pass
    \\                            counts only for this very compiler, not for
    \\                            another one that reports the same version
    \\  --format <text|json>      Output format (default: text)
    \\  --test-deps-graph <path>  Graph written by --emit-test-deps, relative to
    \\                            the root. Selects the tests affected by the
    \\                            changes since the revision it was made from.
    \\                            It has to come from the same compiler and
    \\                            options as the tests, run in the root. Without
    \\                            a usable graph every test of a target runs.
    \\                            A pass of selected tests is not recorded
    \\  --test-deps-revision <r>  Git revision of the graph (default: HEAD)
    \\  --test-deps-target <name> Target of the graph. Needed when there are
    \\                            several, the others run unfiltered
    \\  --help                    Print this help
    \\
;

fn BoundedList(comptime T: type, comptime capacity: usize) type {
    return struct {
        items: [capacity]T = undefined,
        len: usize = 0,

        fn append(list: *@This(), item: T) error{TooManyArguments}!void {
            if (list.len == capacity) return error.TooManyArguments;
            list.items[list.len] = item;
            list.len += 1;
        }

        fn slice(list: *const @This()) []const T {
            return list.items[0..list.len];
        }
    };
}

pub const Options = struct {
    root: []const u8 = ".",
    cache: []const u8 = affected_tests.default_cache_path,
    targets: BoundedList(NamedPath, affected_tests.MAX_TARGETS) = .{},
    modules: BoundedList(NamedPath, affected_tests.MAX_MODULES) = .{},
    externals: BoundedList([]const u8, affected_tests.MAX_MODULES) = .{},
    inputs: BoundedList([]const u8, affected_tests.MAX_INPUTS) = .{},
    record: BoundedList([]const u8, affected_tests.MAX_TARGETS) = .{},
    all: bool = false,
    dry_run: bool = false,
    help: bool = false,
    exec: []const u8 = default_exec,
    optimize: []const u8 = "debug",
    zig: []const u8 = "zig",
    format: Format = .text,
    test_deps_graph: ?[]const u8 = null,
    test_deps_revision: ?[]const u8 = null,
    test_deps_target: ?[]const u8 = null,

    const Format = enum { text, json };

    const ParseError = error{
        UnknownOption,
        MissingValue,
        InvalidValue,
        ConflictingOptions,
        TooManyArguments,
    };

    /// `args` excludes the program name. `failed` names the argument at fault.
    pub fn parse(options: *Options, args: []const []const u8, failed: *[]const u8) ParseError!void {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            failed.* = arg;
            const Flag = enum { @"--all", @"--dry-run", @"--help" };
            if (std.meta.stringToEnum(Flag, arg)) |flag| {
                switch (flag) {
                    .@"--all" => options.all = true,
                    .@"--dry-run" => options.dry_run = true,
                    .@"--help" => options.help = true,
                }
                continue;
            }
            const Setting = enum {
                @"--root",
                @"--cache",
                @"--target",
                @"--module",
                @"--external",
                @"--input",
                @"--record-pass",
                @"--exec",
                @"--optimize",
                @"--zig",
                @"--format",
                @"--test-deps-graph",
                @"--test-deps-revision",
                @"--test-deps-target",
            };
            const setting = std.meta.stringToEnum(Setting, arg) orelse return error.UnknownOption;
            i += 1;
            if (i == args.len) return error.MissingValue;
            const value = args[i];
            if (value.len == 0) return error.InvalidValue;
            switch (setting) {
                .@"--root" => options.root = value,
                .@"--cache" => options.cache = value,
                .@"--target" => try options.targets.append(try parseNamedPath(value)),
                .@"--module" => try options.modules.append(try parseNamedPath(value)),
                .@"--external" => try options.externals.append(value),
                .@"--input" => try options.inputs.append(value),
                .@"--record-pass" => try options.record.append(value),
                .@"--exec" => options.exec = value,
                .@"--optimize" => options.optimize = value,
                .@"--zig" => options.zig = value,
                .@"--format" => options.format = std.meta.stringToEnum(Format, value) orelse
                    return error.InvalidValue,
                .@"--test-deps-graph" => options.test_deps_graph = value,
                .@"--test-deps-revision" => options.test_deps_revision = value,
                .@"--test-deps-target" => options.test_deps_target = value,
            }
        }
        if (options.test_deps_graph == null) {
            if (options.test_deps_revision != null or options.test_deps_target != null) {
                failed.* = "--test-deps-graph";
                return error.MissingValue;
            }
        } else if (options.record.len != 0) {
            failed.* = "--test-deps-graph";
            return error.ConflictingOptions;
        }
        if (options.record.len != 0 and (options.dry_run or options.all)) {
            failed.* = "--record-pass";
            return error.ConflictingOptions;
        }
    }

    fn parseNamedPath(value: []const u8) ParseError!NamedPath {
        const split = std.mem.indexOfScalar(u8, value, '=') orelse return error.InvalidValue;
        if (split == 0 or split + 1 == value.len) return error.InvalidValue;
        return .{ .name = value[0..split], .path = value[split + 1 ..] };
    }

    /// Whether the command runs the compiler that `--zig` names.
    fn usesCompiler(options: *const Options) bool {
        return std.mem.indexOf(u8, options.exec, "{zig}") != null;
    }

    /// Whether the command has a place for `--test-filter`.
    fn takesFilters(options: *const Options) bool {
        if (std.mem.eql(u8, options.exec, default_exec)) return true;
        var words = std.mem.tokenizeScalar(u8, options.exec, ' ');
        while (words.next()) |word| if (std.mem.eql(u8, word, filters_word)) return true;
        return false;
    }

    /// `compiler` is empty or a digest of `Compiler`.
    fn salt(options: *const Options, compiler: []const u8) Salt {
        return .{
            .compiler = compiler,
            .optimize = options.optimize,
            .command = options.exec,
        };
    }
};

/// An argument vector built from an `--exec` template.
const Command = struct {
    bytes: [MAX_COMMAND_BYTES]u8 = undefined,
    argv: [MAX_COMMAND_ARGS + 2 * MAX_TEST_FILTERS][]const u8 = undefined,
    argc: usize = 0,

    const ExpandError = error{ InvalidTemplate, CommandTooLong };

    /// The result borrows `filters`.
    fn expand(command: *Command, options: *const Options, item: *const Item, filters: []const []const u8) ExpandError![]const []const u8 {
        const placeholders = [_]struct { []const u8, []const u8 }{
            .{ "{name}", item.name },
            .{ "{entry}", item.entry },
            .{ "{zig}", options.zig },
            .{ "{optimize}", options.optimize },
        };
        var writer: Writer = .fixed(&command.bytes);
        command.argc = 0;
        var word_count: usize = 0;
        var words = std.mem.tokenizeScalar(u8, options.exec, ' ');
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, filters_word)) {
                try command.appendFilters(filters);
                continue;
            }
            const start = writer.end;
            var rest = word;
            outer: while (rest.len != 0) {
                for (placeholders) |placeholder| {
                    if (!std.mem.startsWith(u8, rest, placeholder[0])) continue;
                    writer.writeAll(placeholder[1]) catch return error.CommandTooLong;
                    rest = rest[placeholder[0].len..];
                    continue :outer;
                }
                // A misspelled placeholder must not reach the command.
                if (rest[0] == '{' or rest[0] == '}') return error.InvalidTemplate;
                writer.writeByte(rest[0]) catch return error.CommandTooLong;
                rest = rest[1..];
            }
            if (word_count == MAX_COMMAND_ARGS) return error.CommandTooLong;
            word_count += 1;
            try command.append(command.bytes[start..writer.end]);
        }
        if (word_count == 0) return error.InvalidTemplate;
        if (std.mem.eql(u8, options.exec, default_exec)) try command.appendFilters(filters);
        return command.argv[0..command.argc];
    }

    fn append(command: *Command, arg: []const u8) ExpandError!void {
        if (command.argc == command.argv.len) return error.CommandTooLong;
        command.argv[command.argc] = arg;
        command.argc += 1;
    }

    fn appendFilters(command: *Command, filters: []const []const u8) ExpandError!void {
        for (filters) |filter| {
            try command.append("--test-filter");
            try command.append(filter);
        }
    }
};

const Outcome = struct {
    status: Status = .not_run,
    milliseconds: i64 = 0,

    const Status = enum {
        not_run,
        passed,
        /// Passed, but the digest cannot vouch for it.
        passed_unrecorded,
        failed,
    };
};

const Tool = struct {
    gpa: Allocator,
    io: Io,
    options: *const Options,
    root: Dir,
    out: *Writer,
    err: *Writer,

    fn openGraph(tool: *const Tool) !Graph {
        var graph: Graph = try .create(tool.gpa, tool.io, tool.root);
        errdefer graph.destroy();
        tool.fillGraph(&graph) catch |err| {
            try tool.err.print("error: {s}: {t}\n", .{ graph.failedPath(), err });
            return error.Reported;
        };
        return graph;
    }

    fn fillGraph(tool: *const Tool, graph: *Graph) !void {
        const options = tool.options;
        for (options.targets.slice()) |target| try graph.addTarget(target.name, target.path);
        try tool.discover(graph, options.targets.len == 0);
        for (options.modules.slice()) |module| try graph.addModule(module.name, module.path);
        for (options.externals.slice()) |name| try graph.addExternal(name);
        for (build_paths) |path| {
            graph.addBuildFile(path) catch |err| switch (err) {
                error.EntryNotFound => {},
                else => |e| return e,
            };
        }
        for (options.inputs.slice()) |path| try graph.addInput(path);
        graph.sortTargets();
        try graph.load();
    }

    /// Packages are always mapped for named imports, and are only targets when
    /// none were given.
    fn discover(tool: *const Tool, graph: *Graph, as_targets: bool) !void {
        try discoverEntry(graph, as_targets, "root", "src/root.zig");
        var packages = tool.root.openDir(tool.io, "packages", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => |e| return e,
        };
        defer packages.close(tool.io);
        var iterator = packages.iterate();
        while (try iterator.next(tool.io)) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link) continue;
            var buffer: [affected_tests.MAX_PATH_BYTES]u8 = undefined;
            const path = std.fmt.bufPrint(&buffer, "packages/{s}/root.zig", .{entry.name}) catch
                return error.PathTooLong;
            try discoverEntry(graph, as_targets, entry.name, path);
        }
    }

    fn discoverEntry(graph: *Graph, as_target: bool, name: []const u8, path: []const u8) !void {
        const added = if (as_target) graph.addTarget(name, path) else graph.addModule(name, path);
        added catch |err| switch (err) {
            error.EntryNotFound => {},
            else => |e| return e,
        };
    }

    /// The compiler that `--zig` runs, which need not be the one this tool was
    /// built with.
    fn locateCompiler(tool: *const Tool, arena: Allocator) !Compiler {
        const zig = tool.options.zig;
        return compiler_ns.locate(arena, tool.io, .{ .zig = zig, .dir = tool.root }) catch |err| {
            try tool.err.print("error: cannot identify the compiler {s}: {t}\n", .{ zig, err });
            return error.Reported;
        };
    }

    fn run(tool: *const Tool) !u8 {
        const options = tool.options;
        var arena: std.heap.ArenaAllocator = .init(tool.gpa);
        defer arena.deinit();
        // Other commands must work without a compiler. It is then unknown, so
        // recorded passes are neither read nor written.
        const uses_compiler = options.usesCompiler();
        if (!uses_compiler and options.record.len != 0) {
            try tool.err.print("error: --record-pass needs {{zig}} in --exec: the compiler is unknown\n", .{});
            return 2;
        }
        const compiler: ?Compiler = if (uses_compiler) try tool.locateCompiler(arena.allocator()) else null;
        const digest: ?compiler_ns.Digest = if (compiler) |*c| try c.digest(tool.io) else null;
        const salt = options.salt(if (digest) |*d| d else "");
        var cache: Cache = try .init(tool.gpa);
        defer cache.deinit();
        if (uses_compiler) {
            const status = try cache.load(tool.io, tool.root, options.cache);
            if (status == .malformed) {
                try tool.err.print("warning: ignoring malformed cache {s}\n", .{options.cache});
            }
        }

        var graph = try tool.openGraph();
        defer graph.destroy();
        if (graph.target_count == 0) {
            try tool.err.print("error: no targets: use --target, or add packages/*/root.zig or src/root.zig\n", .{});
            return 2;
        }
        const plan = graph.makePlan(salt, &cache, options.all);
        if (options.record.len != 0) return tool.recordPasses(&plan, &cache);

        var report: ?DepsReport = null;
        if (options.test_deps_graph) |graph_path| {
            if (options.test_deps_target) |name| if (plan.find(name) == null) {
                try tool.err.print("error: --test-deps-target {s}: no such target\n", .{name});
                return 2;
            };
            var selector: DepsSelector = .{
                .tool = tool,
                .arena = arena.allocator(),
                .graph = &graph,
                .plan = &plan,
                .graph_path = graph_path,
            };
            report = selector.run();
        }

        if (options.format == .text) {
            try plan.writeText(tool.out);
            try tool.writeUnresolvedNames(&graph);
            if (report) |*r| try r.writeText(tool.out);
            try tool.out.flush();
        }
        var outcomes: [affected_tests.MAX_TARGETS]Outcome = @splat(.{});
        var failed_count: u32 = 0;
        if (!options.dry_run) {
            for (plan.slice(), outcomes[0..plan.count]) |*item, *outcome| {
                if (item.action() == .skip) continue;
                const filters = if (report) |*r| r.filtersFor(item) else &.{};
                outcome.* = try tool.runTarget(&plan, item, &cache, salt, if (compiler) |*c| c else null, filters);
                failed_count += @intFromBool(outcome.status == .failed);
            }
        }
        switch (options.format) {
            .text => if (!options.dry_run) {
                try tool.out.print("result: {d} run, {d} failed, {d} skipped\n", .{
                    plan.runCount(), failed_count, plan.count - plan.runCount(),
                });
            },
            .json => try writeJson(tool.out, &plan, outcomes[0..plan.count], if (report) |*r| r else null),
        }
        return @intFromBool(failed_count != 0);
    }

    fn writeUnresolvedNames(tool: *const Tool, graph: *const Graph) !void {
        var names = graph.unresolvedNames();
        const first = names.next() orelse return;
        try tool.out.print("note: computed or outside paths always run; map other imports with --module or --external to allow skips: {s}", .{first});
        while (names.next()) |name| try tool.out.print(" {s}", .{name});
        try tool.out.writeByte('\n');
    }

    fn recordPasses(tool: *const Tool, plan: *const Plan, cache: *Cache) !u8 {
        for (tool.options.record.slice()) |name| {
            const item = plan.find(name) orelse {
                try tool.err.print("error: --record-pass {s}: no such target\n", .{name});
                return 2;
            };
            if (item.unresolved_count != 0) {
                try tool.err.print("error: --record-pass {s}: unresolved import {s}\n", .{ name, item.unresolved_name });
                return 2;
            }
            try putPass(cache, plan, item);
        }
        try cache.save(tool.io, tool.root, tool.options.cache);
        if (tool.options.format == .json) {
            const outcomes: [affected_tests.MAX_TARGETS]Outcome = @splat(.{});
            const recorded = plan.*;
            try writeJson(tool.out, &recorded, outcomes[0..plan.count], null);
        } else for (tool.options.record.slice()) |name| {
            try tool.out.print("recorded {s}\n", .{name});
        }
        return 0;
    }

    fn putPass(cache: *Cache, plan: *const Plan, item: *const Item) !void {
        cache.put(item.name, item.digest) catch |err| switch (err) {
            error.CacheFull => {
                cache.prune(plan);
                try cache.put(item.name, item.digest);
            },
            else => |e| return e,
        };
    }

    fn runTarget(tool: *const Tool, plan: *const Plan, item: *const Item, cache: *Cache, salt: Salt, compiler: ?*const Compiler, filters: []const []const u8) !Outcome {
        var command: Command = .{};
        const argv = try command.expand(tool.options, item, filters);
        const started: Io.Timestamp = .now(tool.io, .awake);
        const succeeded = try tool.execute(argv);
        var outcome: Outcome = .{
            .status = if (succeeded) .passed else .failed,
            .milliseconds = started.untilNow(tool.io, .awake).toMilliseconds(),
        };
        if (!succeeded) {
            // A recorded pass of the same inputs is no longer evidence.
            const passed = cache.get(item.name);
            if (passed != null and std.mem.eql(u8, &passed.?, &item.digest)) {
                cache.remove(item.name);
                try cache.save(tool.io, tool.root, tool.options.cache);
            }
        } else if (filters.len != 0 or compiler == null or item.unresolved_count != 0 or
            !try tool.isUnchanged(item, salt) or !try tool.isSameCompiler(compiler.?))
        {
            outcome.status = .passed_unrecorded;
        } else {
            // Saved per target, so an interrupted run keeps earlier passes.
            try putPass(cache, plan, item);
            try cache.save(tool.io, tool.root, tool.options.cache);
        }
        if (tool.options.format == .text) {
            try tool.out.print("{t} {s} {d}ms\n", .{ outcome.status, item.name, outcome.milliseconds });
            try tool.out.flush();
        }
        return outcome;
    }

    /// A file edited while the test ran may not be what the test saw.
    fn isUnchanged(tool: *const Tool, item: *const Item, salt: Salt) !bool {
        var graph = tool.openGraph() catch |err| switch (err) {
            error.Reported => return false,
            else => |e| return e,
        };
        defer graph.destroy();
        var empty: Cache = try .init(tool.gpa);
        defer empty.deinit();
        const plan = graph.makePlan(salt, &empty, false);
        const now = plan.find(item.name) orelse return false;
        return std.mem.eql(u8, &now.digest, &item.digest);
    }

    /// Nor may a compiler that was replaced in the meantime be the one it ran.
    fn isSameCompiler(tool: *const Tool, compiler: *const Compiler) !bool {
        var arena: std.heap.ArenaAllocator = .init(tool.gpa);
        defer arena.deinit();
        const now = tool.locateCompiler(arena.allocator()) catch |err| switch (err) {
            error.Reported => return false,
            else => |e| return e,
        };
        return compiler.eql(&now);
    }

    fn execute(tool: *const Tool, argv: []const []const u8) !bool {
        try tool.err.flush();
        // Standard output carries the report, so test output goes to stderr.
        // On Windows, `.file` opens the file again by its handle, which fails
        // when stderr is a pipe, as it is under `zig build`.
        const relays = builtin.os.tag == .windows;
        var child = std.process.spawn(tool.io, .{
            .argv = argv,
            .cwd = .{ .dir = tool.root },
            .stdin = .ignore,
            .stdout = if (relays) .pipe else .{ .file = .stderr() },
        }) catch |err| {
            try tool.err.print("error: cannot start {s}: {t}\n", .{ argv[0], err });
            return error.Reported;
        };
        defer child.kill(tool.io);
        if (relays) try relay(tool.io, child.stdout.?, .stderr());
        const term = try child.wait(tool.io);
        return term.success();
    }

    /// Copies until the end of `from`. Keeps reading when `to` fails, because
    /// lost output must not change the result of a test.
    fn relay(io: Io, from: Io.File, to: Io.File) !void {
        var buffer: [4096]u8 = undefined;
        var can_write = true;
        while (true) {
            const len = from.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
                error.EndOfStream => return,
                else => |e| return e,
            };
            if (!can_write) continue;
            to.writeStreamingAll(io, buffer[0..len]) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => can_write = false,
            };
        }
    }
};

/// What `--test-deps-graph` led to. Borrows from an arena and from the plan.
const DepsReport = struct {
    graph_path: []const u8,
    /// The commit the working tree was compared with, once known.
    revision: ?[]const u8 = null,
    target: ?[]const u8 = null,
    /// Null if the graph was used.
    fallback: ?Fallback = null,
    /// The path or error behind `fallback`, or empty.
    detail: []const u8 = "",
    test_count: usize = 0,
    tests: []const []const u8 = &.{},
    filters: []const []const u8 = &.{},
    unfiltered: ?Unfiltered = null,

    /// Why the graph cannot prove anything.
    const Fallback = enum {
        ambiguous_target,
        unresolved_import,
        graph_unreadable,
        graph_too_large,
        malformed_graph,
        unsupported_version,
        index_out_of_bounds,
        empty_graph,
        duplicate_path,
        entry_not_in_graph,
        revision_unavailable,
        git_failed,
        /// `build.zig`, or another file that every target depends on, changed.
        shared_input_changed,
        /// Git does not watch a file that the target depends on.
        untracked_file,
        unmapped_file,
        graph_mismatch,
        source_unreadable,
        source_too_large,
        work_limit,
        invalid_test_name,
        /// A test without a name may be new, and no filter can name it.
        anonymous_test,
        out_of_memory,
    };

    /// Why the target runs all of its tests.
    const Unfiltered = enum {
        static_fallback,
        forced_all,
        /// Run anyway: this finds compile errors, and a graph from another
        /// revision looks the same.
        nothing_affected,
        too_many_filters,
        /// The `--exec` template has no `{test_filters}`.
        no_filter_placeholder,
    };

    fn filtersFor(report: *const DepsReport, item: *const Item) []const []const u8 {
        if (report.unfiltered != null or !std.mem.eql(u8, report.target.?, item.name)) return &.{};
        return report.filters;
    }

    fn sourceName(report: *const DepsReport) []const u8 {
        return if (report.fallback == null) "test-deps" else "static";
    }

    /// Names and paths can hold any character, so they are written as JSON.
    fn writeText(report: *const DepsReport, out: *Writer) Writer.Error!void {
        try out.print("test-deps: source={s}", .{report.sourceName()});
        if (report.target) |name| try out.print(" target={s}", .{name});
        if (report.fallback) |reason| {
            try out.print(" fallback={t} detail={f}\n", .{ reason, std.json.fmt(report.detail, .{}) });
        } else {
            try out.print(" selected={d} graph_tests={d}\n", .{ report.tests.len, report.test_count });
            for (report.tests) |name| try out.print("test-deps: affected {f}\n", .{std.json.fmt(name, .{})});
        }
        if (report.unfiltered) |reason| try out.print("test-deps: running all tests: {t}\n", .{reason});
    }

    fn writeJson(report: *const DepsReport, json: *std.json.Stringify) Writer.Error!void {
        const used = report.fallback == null;
        try json.write(.{
            .source = report.sourceName(),
            .fallback_reason = report.fallback,
            .fallback_detail = if (used) null else report.detail,
            .graph = report.graph_path,
            .revision = report.revision,
            .target = report.target,
            .filtered = report.unfiltered == null,
            .unfiltered_reason = report.unfiltered,
            // Null rather than an empty list, which would read as "run nothing".
            .graph_test_count = if (used) report.test_count else null,
            .selected_count = if (used) report.tests.len else null,
            .tests = if (used) report.tests else null,
        });
    }
};

/// Applies a `--emit-test-deps` graph to the changes that git reports. Anything
/// that leaves a doubt ends in a fallback, never in a smaller selection.
const DepsSelector = struct {
    tool: *const Tool,
    arena: Allocator,
    graph: *Graph,
    plan: *const Plan,
    graph_path: []const u8,
    detail: []const u8 = "",
    /// Absolute, or empty if the platform cannot tell.
    root_path: []const u8 = "",
    revision: ?[]const u8 = null,
    item: ?*const Item = null,

    const PathSet = std.StringArrayHashMapUnmanaged(void);

    const Error = test_deps_graph.Selection.Error || TestDeps.ParseError || error{
        AmbiguousTarget,
        UnresolvedImport,
        GraphUnreadable,
        EntryNotInGraph,
        RevisionUnavailable,
        GitFailed,
        SharedInputChanged,
        UntrackedFile,
        SourceUnreadable,
    };

    fn run(s: *DepsSelector) DepsReport {
        var report = s.select() catch |err| DepsReport{
            .graph_path = s.graph_path,
            .detail = s.detail,
            .unfiltered = .static_fallback,
            .fallback = switch (err) {
                error.OutOfMemory => .out_of_memory,
                error.UnmappedFile => .unmapped_file,
                error.GraphMismatch => .graph_mismatch,
                error.SourceTooLarge => .source_too_large,
                error.WorkLimit => .work_limit,
                error.InvalidTestName => .invalid_test_name,
                error.AnonymousTest => .anonymous_test,
                error.GraphTooLarge => .graph_too_large,
                error.MalformedGraph => .malformed_graph,
                error.UnsupportedVersion => .unsupported_version,
                error.IndexOutOfBounds => .index_out_of_bounds,
                error.EmptyGraph => .empty_graph,
                error.DuplicatePath => .duplicate_path,
                error.AmbiguousTarget => .ambiguous_target,
                error.UnresolvedImport => .unresolved_import,
                error.GraphUnreadable => .graph_unreadable,
                error.EntryNotInGraph => .entry_not_in_graph,
                error.RevisionUnavailable => .revision_unavailable,
                error.GitFailed => .git_failed,
                error.SharedInputChanged => .shared_input_changed,
                error.UntrackedFile => .untracked_file,
                error.SourceUnreadable => .source_unreadable,
            },
        };
        report.revision = s.revision;
        report.target = if (s.item) |item| item.name else null;
        return report;
    }

    /// Notes what `err` is about.
    fn fail(s: *DepsSelector, err: Error, detail: []const u8) Error {
        s.detail = s.arena.dupe(u8, detail) catch "";
        return err;
    }

    fn select(s: *DepsSelector) Error!DepsReport {
        const options = s.tool.options;
        // A graph describes one compilation. Its names say nothing about others.
        const item = if (options.test_deps_target) |name|
            s.plan.find(name).?
        else if (s.plan.count == 1)
            &s.plan.items[0]
        else
            return s.fail(error.AmbiguousTarget, "use --test-deps-target");
        s.item = item;
        if (item.unresolved_count != 0) return s.fail(error.UnresolvedImport, item.unresolved_name);

        const io = s.tool.io;
        const bytes = s.tool.root.readFileAlloc(io, s.graph_path, s.arena, .limited(test_deps_graph.MAX_GRAPH_BYTES + 1)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return s.fail(error.GraphTooLarge, s.graph_path),
            else => return s.fail(error.GraphUnreadable, @errorName(err)),
        };
        var root_buffer: [Dir.max_path_bytes]u8 = undefined;
        s.root_path = try s.arena.dupe(u8, root_buffer[0 .. s.tool.root.realPath(io, &root_buffer) catch 0]);
        const deps = try s.arena.create(TestDeps);
        deps.* = TestDeps.parse(s.arena, bytes, s.root_path) catch |err| return s.fail(err, s.graph_path);
        if (deps.find(item.entry) == null) return s.fail(error.EntryNotInGraph, item.entry);

        const changed = try s.findChanges();
        const watched = try s.findWatched();

        // A deleted build file is in neither graph.
        for (build_paths) |path| {
            if (changed.contains(path)) return s.fail(error.SharedInputChanged, path);
        }
        s.graph.markReached(.shared);
        for (changed.keys()) |path| {
            if (s.graph.isReached(path)) return s.fail(error.SharedInputChanged, path);
        }
        try s.checkReached(&changed, &watched);
        s.graph.markReached(.{ .target = item.name });
        try s.checkReached(&changed, &watched);
        for (deps.by_path.keys()) |path| try s.checkWatched(&changed, &watched, path);

        var selection: test_deps_graph.Selection = try .init(s.arena, s.tool.gpa, deps);
        var embedded: PathSet = .empty;
        try s.scanReached(deps, &changed, &selection, &embedded);
        for (changed.keys()) |path| {
            if (deps.find(path) == null) {
                // The tool's own files are not sources.
                if (!s.graph.isReached(path) and (s.isOwnFile(path) or isZig(path))) continue;
                return s.fail(error.UnmappedFile, path);
            }
            s.addChange(&selection, path, embedded.contains(path)) catch |err|
                return if (s.detail.len == 0) s.fail(err, path) else err;
        }

        const is_affected = selection.isAffected();
        selection.addCompanions() catch |err| return s.fail(err, s.graph_path);
        var report: DepsReport = .{
            .graph_path = s.graph_path,
            .test_count = deps.tests.len,
            .tests = try selection.names(),
        };
        report.unfiltered = if (options.all)
            .forced_all
        else if (!is_affected)
            .nothing_affected
        else if (!options.takesFilters())
            .no_filter_placeholder
        else if (try s.makeFilters(report.tests)) |filters| blk: {
            report.filters = filters;
            break :blk null;
        } else .too_many_filters;
        return report;
    }

    /// Null if the names do not fit a command line.
    fn makeFilters(s: *DepsSelector, tests: []const []const u8) Allocator.Error!?[]const []const u8 {
        var filters: PathSet = .empty;
        var byte_count: usize = 0;
        for (tests) |name| {
            const filter = test_deps_graph.filterName(name);
            if ((try filters.getOrPut(s.arena, filter)).found_existing) continue;
            byte_count += filter.len;
            if (filters.count() > MAX_TEST_FILTERS or byte_count > MAX_TEST_FILTER_BYTES) return null;
            // Would end the argument early.
            if (std.mem.indexOfScalar(u8, filter, 0) != null) return null;
        }
        return filters.keys();
    }

    fn isZig(path: []const u8) bool {
        return std.mem.endsWith(u8, path, ".zig") or std.mem.endsWith(u8, path, ".zon");
    }

    fn isOwnFile(s: *const DepsSelector, path: []const u8) bool {
        for ([_][]const u8{ s.graph_path, s.tool.options.cache }) |own| {
            var buffer: [affected_tests.MAX_PATH_BYTES]u8 = undefined;
            const resolved = test_deps_graph.normalizePath(&buffer, s.root_path, own) catch continue;
            if (std.mem.eql(u8, resolved orelse continue, path)) return true;
        }
        return false;
    }

    /// Paths that differ from the revision, including new files.
    fn findChanges(s: *DepsSelector) Error!PathSet {
        const revision = s.tool.options.test_deps_revision orelse "HEAD";
        const commit = try std.fmt.allocPrint(s.arena, "{s}^{{commit}}", .{revision});
        const id = s.git(&.{ "rev-parse", "--verify", "--quiet", "--end-of-options", commit }) catch |err| switch (err) {
            error.GitFailed => return s.fail(error.RevisionUnavailable, revision),
            else => |e| return e,
        };
        const hash = std.mem.trim(u8, id, "\r\n");
        s.revision = hash;
        var changed: PathSet = .empty;
        for ([_][]const []const u8{
            &.{ "diff", "--name-only", "--no-renames", "--no-ext-diff", "--ignore-submodules=none", "--relative", "-z", hash, "--" },
            &.{ "ls-files", "--others", "--exclude-standard", "-z" },
        }) |args| {
            var paths = std.mem.tokenizeScalar(u8, try s.git(args), 0);
            while (paths.next()) |path| try changed.put(s.arena, path, {});
        }
        return changed;
    }

    /// Regular files whose changes git reports: not ignored, not links, and
    /// without the assume-unchanged and skip-worktree bits.
    fn findWatched(s: *DepsSelector) Error!PathSet {
        var watched: PathSet = .empty;
        var entries = std.mem.tokenizeScalar(u8, try s.git(&.{ "ls-files", "--stage", "-v", "-z" }), 0);
        while (entries.next()) |entry| {
            const tab = std.mem.indexOfScalar(u8, entry, '\t') orelse return s.fail(error.GitFailed, "ls-files");
            if (std.mem.startsWith(u8, entry, "H 100")) try watched.put(s.arena, entry[tab + 1 ..], {});
        }
        return watched;
    }

    fn checkReached(s: *DepsSelector, changed: *const PathSet, watched: *const PathSet) Error!void {
        var files = s.graph.reachedFiles();
        while (files.next()) |file| try s.checkWatched(changed, watched, file.path);
    }

    /// A change that git does not report must not pass for no change.
    fn checkWatched(s: *DepsSelector, changed: *const PathSet, watched: *const PathSet, path: []const u8) Error!void {
        if (!watched.contains(path) and !changed.contains(path)) return s.fail(error.UntrackedFile, path);
    }

    /// Finds tests in unchanged files that an edit elsewhere may have added to
    /// the compilation, and Zig files that are also embedded as text.
    fn scanReached(
        s: *DepsSelector,
        deps: *const TestDeps,
        changed: *const PathSet,
        selection: *test_deps_graph.Selection,
        embedded: *PathSet,
    ) Error!void {
        var files = s.graph.reachedFiles();
        while (files.next()) |file| {
            if (!file.is_source) continue;
            const source = try s.readSource(file.path) orelse return s.fail(error.SourceUnreadable, file.path);
            defer s.tool.gpa.free(source);
            if (!changed.contains(file.path)) {
                const origin: test_deps_graph.Selection.FileOrigin =
                    if (deps.find(file.path)) |mapped| .{ .unchanged = mapped } else .absent;
                selection.addFileTests(source, origin) catch |err| return s.fail(err, file.path);
            }
            var references: affected_tests.ReferenceIterator = .init(source);
            while (references.next() catch return s.fail(error.SourceUnreadable, file.path)) |reference| {
                if (reference.kind != .embed) continue;
                var buffer: [affected_tests.MAX_PATH_BYTES]u8 = undefined;
                const path = affected_tests.resolvePath(&buffer, std.fs.path.dirnamePosix(file.path) orelse "", reference.text) catch continue;
                if (changed.contains(path)) try embedded.put(s.arena, try s.arena.dupe(u8, path), {});
            }
        }
    }

    fn addChange(s: *DepsSelector, selection: *test_deps_graph.Selection, path: []const u8, is_embedded: bool) Error!void {
        // Every byte of an embedded file counts, comments included.
        if (is_embedded) try selection.addWholeFile(path);
        if (selection.deps.find(path).?.decls == null and !isZig(path)) return selection.addWholeFile(path);
        const object = try std.fmt.allocPrint(s.arena, "{s}:./{s}", .{ s.revision.?, path });
        // The graph has the file, so the revision must have it, too.
        const old = s.gitOutput(s.tool.gpa, &.{ "cat-file", "blob", object }) catch |err| switch (err) {
            error.GitFailed => return s.fail(error.GraphMismatch, path),
            else => |e| return e,
        };
        defer s.tool.gpa.free(old);
        const new = try s.readSource(path);
        defer if (new) |source| s.tool.gpa.free(source);
        try selection.addChange(path, old, new);
    }

    /// Null if there is no such file. The caller owns the result.
    fn readSource(s: *DepsSelector, path: []const u8) Error!?[:0]u8 {
        const limit: Io.Limit = .limited(affected_tests.MAX_SOURCE_BYTES + 1);
        return s.tool.root.readFileAllocOptions(s.tool.io, path, s.tool.gpa, limit, .of(u8), 0) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound, error.NotDir => null,
            error.StreamTooLong => s.fail(error.SourceTooLarge, path),
            else => s.fail(error.SourceUnreadable, path),
        };
    }

    fn git(s: *DepsSelector, args: []const []const u8) Error![]const u8 {
        return s.gitOutput(s.arena, args);
    }

    fn gitOutput(s: *DepsSelector, gpa: Allocator, args: []const []const u8) Error![]const u8 {
        var argv: [16][]const u8 = undefined;
        argv[0] = "git";
        argv[1] = "--no-optional-locks";
        @memcpy(argv[2..][0..args.len], args);
        const result = std.process.run(gpa, s.tool.io, .{
            .argv = argv[0 .. args.len + 2],
            .cwd = .{ .dir = s.tool.root },
            .stdout_limit = .limited(MAX_GIT_OUTPUT_BYTES),
            .stderr_limit = .limited(MAX_COMMAND_BYTES),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return s.fail(error.GitFailed, @errorName(err)),
        };
        gpa.free(result.stderr);
        if (result.term.success()) return result.stdout;
        gpa.free(result.stdout);
        return s.fail(error.GitFailed, args[0]);
    }
};

fn writeJson(out: *Writer, plan: *const Plan, outcomes: []const Outcome, report: ?*const DepsReport) Writer.Error!void {
    const run_count = plan.runCount();
    var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("target_count");
    try json.write(plan.count);
    try json.objectField("run_count");
    try json.write(run_count);
    try json.objectField("skip_count");
    try json.write(plan.count - run_count);
    try json.objectField("targets");
    try json.beginArray();
    for (plan.slice(), outcomes) |*item, outcome| {
        const digest = std.fmt.bytesToHex(item.digest, .lower);
        try json.write(.{
            .name = item.name,
            .entry = item.entry,
            .action = item.action(),
            .reason = item.reason,
            .digest = @as([]const u8, &digest),
            .file_count = item.file_count,
            .unresolved_count = item.unresolved_count,
            .status = outcome.status,
            .milliseconds = outcome.milliseconds,
        });
    }
    try json.endArray();
    if (report) |r| {
        try json.objectField("test_deps");
        try r.writeJson(&json);
    }
    try json.endObject();
    try out.writeByte('\n');
}

/// Runs the tool and returns its exit code. `args` excludes the program name.
pub fn runWithArgs(gpa: Allocator, io: Io, args: []const []const u8, out: *Writer, err: *Writer) !u8 {
    const options = try gpa.create(Options);
    defer gpa.destroy(options);
    options.* = .{};
    var failed: []const u8 = "";
    options.parse(args, &failed) catch |parse_error| {
        try err.print("error: {s}: {t}\n\n{s}", .{ failed, parse_error, usage });
        return 2;
    };
    if (options.help) {
        try out.writeAll(usage);
        return 0;
    }
    var root = Dir.cwd().openDir(io, options.root, .{}) catch |open_error| {
        try err.print("error: --root {s}: {t}\n", .{ options.root, open_error });
        return 2;
    };
    defer root.close(io);
    const tool: Tool = .{ .gpa = gpa, .io = io, .options = options, .root = root, .out = out, .err = err };
    return tool.run() catch |run_error| {
        if (run_error != error.Reported) try err.print("error: {t}\n", .{run_error});
        return 2;
    };
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const plain = try init.arena.allocator().alloc([]const u8, args.len -| 1);
    for (plain, 1..) |*arg, i| arg.* = args[i];

    var out_buffer: [4096]u8 = undefined;
    var out: Io.File.Writer = .init(.stdout(), init.io, &out_buffer);
    var err_buffer: [1024]u8 = undefined;
    var err: Io.File.Writer = .init(.stderr(), init.io, &err_buffer);
    const code = try runWithArgs(init.gpa, init.io, plain, &out.interface, &err.interface);
    try out.interface.flush();
    try err.interface.flush();
    return code;
}

const testing = std.testing;

const TestRun = struct {
    tmp: testing.TmpDir,
    out: Writer.Allocating,
    err: Writer.Allocating,

    fn init() !TestRun {
        var self: TestRun = .{
            .tmp = testing.tmpDir(.{}),
            .out = .init(testing.allocator),
            .err = .init(testing.allocator),
        };
        errdefer self.deinit();
        try self.write("packages/core-io/root.zig", "");
        try self.write("packages/app/root.zig", "const c = @import(\"core_io\");\n");
        try self.write("packages/lone/root.zig", "");
        try self.write("build.zig", "");
        return self;
    }

    fn deinit(self: *TestRun) void {
        self.err.deinit();
        self.out.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *TestRun, path: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(path)) |parent| try self.tmp.dir.createDirPath(testing.io, parent);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    }

    /// Runs with `--root` set and returns the exit code. Output replaces that
    /// of the previous call.
    fn call(self: *TestRun, args: []const []const u8) !u8 {
        var root_buffer: [256]u8 = undefined;
        const root = try std.fmt.bufPrint(&root_buffer, ".zig-cache/tmp/{s}", .{&self.tmp.sub_path});
        var all: [16][]const u8 = undefined;
        all[0] = "--root";
        all[1] = root;
        @memcpy(all[2..][0..args.len], args);
        self.out.clearRetainingCapacity();
        self.err.clearRetainingCapacity();
        return runWithArgs(testing.allocator, testing.io, all[0 .. args.len + 2], &self.out.writer, &self.err.writer);
    }

    fn expectOutput(self: *TestRun, text: []const u8) !void {
        if (std.mem.indexOf(u8, self.out.written(), text) != null) return;
        std.debug.print("missing: {s}\nin: {s}\nerr: {s}\n", .{ text, self.out.written(), self.err.written() });
        return error.TestExpectedOutput;
    }
};

// `{zig} version` and a format check of no file stand in for a passing and a failing
// test, because `zig` is on every platform that can run these tests.
const pass_exec = "{zig} version";
const fail_exec = "{zig} fmt --check no-such-file-{name}";

test "options are parsed and bad ones are named" {
    const options = try testing.allocator.create(Options);
    defer testing.allocator.destroy(options);
    options.* = .{};
    var failed: []const u8 = "";
    try options.parse(&.{ "--all", "--target", "a=b=c.zig", "--format", "json" }, &failed);
    try testing.expect(options.all);
    try testing.expectEqual(.json, options.format);
    try testing.expectEqualStrings("a", options.targets.items[0].name);
    try testing.expectEqualStrings("b=c.zig", options.targets.items[0].path);
    try testing.expectError(error.UnknownOption, options.parse(&.{"--al"}, &failed));
    try testing.expectEqualStrings("--al", failed);
    try testing.expectError(error.MissingValue, options.parse(&.{"--root"}, &failed));
    try testing.expectError(error.InvalidValue, options.parse(&.{ "--target", "a" }, &failed));
    try testing.expectError(error.InvalidValue, options.parse(&.{ "--format", "xml" }, &failed));
    try testing.expectError(error.ConflictingOptions, options.parse(&.{ "--record-pass", "a", "--dry-run" }, &failed));
}

test "command templates fill placeholders and reject unknown ones" {
    const options = try testing.allocator.create(Options);
    defer testing.allocator.destroy(options);
    options.* = .{ .exec = "{zig}  build test-{name} -O{optimize} {entry}", .zig = "/a b/zig" };
    const item: Item = .{
        .name = "tls",
        .entry = "packages/tls/root.zig",
        .digest = @splat(0),
        .reason = .uncached,
        .file_count = 1,
        .unresolved_count = 0,
        .unresolved_name = "",
    };
    var command: Command = .{};
    const argv = try command.expand(options, &item, &.{});
    const expected = [_][]const u8{ "/a b/zig", "build", "test-tls", "-Odebug", "packages/tls/root.zig" };
    try testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |want, got| try testing.expectEqualStrings(want, got);
    options.exec = "zig {nam}";
    try testing.expectError(error.InvalidTemplate, command.expand(options, &item, &.{}));
    options.exec = "  ";
    try testing.expectError(error.InvalidTemplate, command.expand(options, &item, &.{}));
    const too_many: [MAX_COMMAND_ARGS + 1][2]u8 = @splat("a ".*);
    options.exec = std.mem.sliceAsBytes(&too_many);
    try testing.expectError(error.CommandTooLong, command.expand(options, &item, &.{}));
}

test "record, edit and bypass through the command line" {
    var t: TestRun = try .init();
    defer t.deinit();
    try testing.expectEqual(0, try t.call(&.{"--dry-run"}));
    try t.expectOutput("plan: 3 targets, 3 run, 0 skip");
    try testing.expectEqual(0, try t.call(&.{ "--record-pass", "app", "--record-pass", "core-io", "--record-pass", "lone" }));
    try testing.expectEqual(0, try t.call(&.{"--dry-run"}));
    try t.expectOutput("plan: 3 targets, 0 run, 3 skip");
    try t.write("packages/core-io/root.zig", "// changed");
    try testing.expectEqual(0, try t.call(&.{"--dry-run"}));
    try t.expectOutput("run  app                      hash_changed");
    try t.expectOutput("run  core-io                  hash_changed");
    try t.expectOutput("skip lone                     cached");
    try testing.expectEqual(0, try t.call(&.{ "--dry-run", "--all" }));
    try t.expectOutput("plan: 3 targets, 3 run, 0 skip");
    try testing.expectEqual(2, try t.call(&.{ "--record-pass", "none" }));
}

test "only a zero exit status is recorded" {
    var t: TestRun = try .init();
    defer t.deinit();
    try testing.expectEqual(1, try t.call(&.{ "--exec", fail_exec }));
    try t.expectOutput("result: 3 run, 3 failed, 0 skipped");
    try testing.expectEqual(1, try t.call(&.{ "--exec", fail_exec }));
    try t.expectOutput("result: 3 run, 3 failed, 0 skipped");
    try testing.expectEqual(0, try t.call(&.{ "--exec", pass_exec }));
    try t.expectOutput("result: 3 run, 0 failed, 0 skipped");
    try testing.expectEqual(0, try t.call(&.{ "--exec", pass_exec }));
    try t.expectOutput("result: 0 run, 0 failed, 3 skipped");
    try testing.expectEqual(2, try t.call(&.{ "--exec", "./no-such-program" }));
}

test "a failure with unchanged inputs withdraws the recorded pass" {
    var t: TestRun = try .init();
    defer t.deinit();
    // The digest covers the template, so one template has to do both.
    const exec = "{zig} fmt --check {entry}";
    try testing.expectEqual(0, try t.call(&.{ "--exec", exec }));
    try t.write("packages/lone/root.zig", "const  a = 1;\n");
    try testing.expectEqual(0, try t.call(&.{ "--exec", exec, "--record-pass", "lone" }));
    try testing.expectEqual(0, try t.call(&.{ "--exec", exec }));
    try testing.expectEqual(1, try t.call(&.{ "--exec", exec, "--all" }));
    try testing.expectEqual(1, try t.call(&.{ "--exec", exec }));
    try t.expectOutput("result: 1 run, 1 failed, 2 skipped");
}

test "inputs edited during a run are not recorded" {
    var t: TestRun = try .init();
    defer t.deinit();
    // The command rewrites its own entry file.
    try t.write("packages/lone/root.zig", "const  a = 1;\n");
    const exec = "{zig} fmt {entry}";
    try testing.expectEqual(0, try t.call(&.{ "--exec", exec }));
    try t.expectOutput("passed_unrecorded lone");
    try testing.expectEqual(0, try t.call(&.{ "--exec", exec }));
    try t.expectOutput("result: 1 run, 0 failed, 2 skipped");
    try testing.expectEqual(0, try t.call(&.{ "--exec", exec }));
    try t.expectOutput("result: 0 run, 0 failed, 3 skipped");
}

test "a malformed cache is reported and everything runs" {
    var t: TestRun = try .init();
    defer t.deinit();
    try t.write(affected_tests.default_cache_path, "not a cache");
    try testing.expectEqual(0, try t.call(&.{"--dry-run"}));
    try t.expectOutput("plan: 3 targets, 3 run, 0 skip");
    try testing.expect(std.mem.indexOf(u8, t.err.written(), "malformed") != null);
}

test "json output is one valid document" {
    var t: TestRun = try .init();
    defer t.deinit();
    try testing.expectEqual(0, try t.call(&.{ "--exec", pass_exec, "--format", "json" }));
    const Document = struct {
        target_count: u32,
        run_count: u32,
        skip_count: u32,
        targets: []const struct { name: []const u8, action: []const u8, reason: []const u8, status: []const u8 },
    };
    const parsed = try std.json.parseFromSlice(Document, testing.allocator, t.out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqual(3, parsed.value.run_count);
    try testing.expectEqualStrings("app", parsed.value.targets[0].name);
    try testing.expectEqualStrings("uncached", parsed.value.targets[0].reason);
    try testing.expectEqualStrings("passed", parsed.value.targets[0].status);
}

test "unresolved imports are listed and refuse a recorded pass" {
    var t: TestRun = try .init();
    defer t.deinit();
    try t.write("build.zig", "const x = @import(\"only_in_build\");");
    try t.write("packages/lone/root.zig", "const x = @import(\"options\"); const y = @import(\"pinned\");");
    try testing.expectEqual(0, try t.call(&.{ "--dry-run", "--external", "pinned" }));
    try t.expectOutput("to allow skips: options\n");
    try testing.expectEqual(2, try t.call(&.{ "--record-pass", "lone" }));
    try testing.expectEqual(0, try t.call(&.{ "--exec", pass_exec }));
    try t.expectOutput("passed_unrecorded lone");
}

test "explicit targets still resolve discovered packages" {
    var t: TestRun = try .init();
    defer t.deinit();
    try testing.expectEqual(0, try t.call(&.{ "--dry-run", "--target", "only=packages/app/root.zig" }));
    try t.expectOutput("run  only                     uncached          files=2");
    try testing.expectEqual(2, try t.call(&.{ "--dry-run", "--target", "only=none.zig" }));
    try testing.expect(std.mem.indexOf(u8, t.err.written(), "EntryNotFound") != null);
}

/// Writes a script that stands in for a compiler and accepts every command.
/// `exe` is the executable that it claims to be.
fn writeCompiler(t: *TestRun, path: []const u8, exe: []const u8, version: []const u8, body: []const u8) !void {
    var buffer: [512]u8 = undefined;
    try t.write(path, try std.fmt.bufPrint(&buffer,
        \\#!/bin/sh
        \\[ "$1" = env ] && echo '.{{ .version = "{s}", .zig_exe = "{s}", .lib_dir = "." }}' && exit
        \\{s}
        \\
    , .{ version, exe, body }));
    try t.tmp.dir.setFilePermissions(testing.io, path, .fromMode(0o755), .{});
}

test "a pass does not count for another compiler that reports the same version" {
    // The stand-in compilers are shell scripts.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: TestRun = try .init();
    defer t.deinit();
    try writeCompiler(&t, "stock", "stock", "1.0.0", "true # stock");
    try writeCompiler(&t, "patched", "patched", "1.0.0", "true # patched");
    const Step = struct { zig: []const u8, result: []const u8 };
    const ran = "result: 3 run, 0 failed, 0 skipped";
    const skipped = "result: 0 run, 0 failed, 3 skipped";
    // One cache file holds one pass per target, so going back runs again.
    for ([_]Step{
        .{ .zig = "./stock", .result = ran },
        .{ .zig = "./stock", .result = skipped },
        .{ .zig = "./patched", .result = ran },
        .{ .zig = "./patched", .result = skipped },
        .{ .zig = "./stock", .result = ran },
    }) |step| {
        try testing.expectEqual(0, try t.call(&.{ "--zig", step.zig }));
        try t.expectOutput(step.result);
    }

    // A wrapper that stays the same while the compiler behind it changes.
    const dispatch = "read name < current\nexec ./$name \"$@\"";
    try t.write("wrapper", "#!/bin/sh\n" ++ dispatch ++ "\n");
    try t.tmp.dir.setFilePermissions(testing.io, "wrapper", .fromMode(0o755), .{});
    try t.write("current", "stock\n");
    try testing.expectEqual(0, try t.call(&.{ "--zig", "./wrapper" }));
    try t.expectOutput(skipped);
    try t.write("current", "patched\n");
    try testing.expectEqual(0, try t.call(&.{ "--zig", "./wrapper" }));
    try t.expectOutput(ran);
}

test "a pass of a compiler that was replaced during the run is not recorded" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: TestRun = try .init();
    defer t.deinit();
    try writeCompiler(&t, "zig", "zig", "1.0.0", "echo >> next; mv next zig");
    try writeCompiler(&t, "next", "zig", "1.0.0", "true");
    const args = [_][]const u8{ "--zig", "./zig", "--target", "lone=packages/lone/root.zig" };
    try testing.expectEqual(0, try t.call(&args));
    try t.expectOutput("passed_unrecorded lone");
    try testing.expectEqual(0, try t.call(&args));
    try t.expectOutput("result: 1 run, 0 failed, 0 skipped");
    try testing.expectEqual(0, try t.call(&args));
    try t.expectOutput("result: 0 run, 0 failed, 1 skipped");
}

test "another compiler version does not reuse recorded passes" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: TestRun = try .init();
    defer t.deinit();
    try writeCompiler(&t, "fake-zig", "fake-zig", "1.0.0", "true");
    const record = [_][]const u8{ "--zig", "./fake-zig", "--record-pass", "lone" };
    const plan = [_][]const u8{ "--zig", "./fake-zig", "--dry-run" };
    try testing.expectEqual(0, try t.call(&record));
    try testing.expectEqual(0, try t.call(&plan));
    try t.expectOutput("skip lone                     cached");
    try testing.expectEqual(0, try t.call(&.{"--dry-run"}));
    try t.expectOutput("run  lone                     hash_changed");
    // The same path after an upgrade.
    try writeCompiler(&t, "fake-zig", "fake-zig", "1.0.1", "true");
    try testing.expectEqual(0, try t.call(&plan));
    try t.expectOutput("run  lone                     hash_changed");
    for ([_][]const u8{ "#!/bin/sh\nexit 1\n", "#!/bin/sh\necho 1.0.1\n" }) |script| {
        try t.write("fake-zig", script);
        try testing.expectEqual(2, try t.call(&plan));
        try testing.expect(std.mem.indexOf(u8, t.err.written(), "cannot identify the compiler ./fake-zig") != null);
    }
    try testing.expectEqual(2, try t.call(&.{ "--zig", "./no-such-zig", "--dry-run" }));
}

test "a command without the compiler placeholder runs without a compiler" {
    // The custom command is a shell script.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: TestRun = try .init();
    defer t.deinit();
    try t.write("run-tests", "#!/bin/sh\necho x >> runs\nexit 0\n");
    try t.tmp.dir.setFilePermissions(testing.io, "run-tests", .fromMode(0o755), .{});
    const cache_path = affected_tests.default_cache_path;
    // An unreadable cache shows that these runs leave the file alone.
    try t.write(cache_path, "not a cache");
    const no_zig = [_][]const u8{ "--zig", "./no-such-zig", "--target", "lone=packages/lone/root.zig" };
    const custom = no_zig ++ [_][]const u8{ "--exec", "./run-tests" };
    try testing.expectEqual(0, try t.call(&(custom ++ [_][]const u8{"--all"})));
    try t.expectOutput("passed_unrecorded lone");
    try t.expectOutput("result: 1 run, 0 failed, 0 skipped");
    // Nothing was recorded, so the same inputs run again.
    try testing.expectEqual(0, try t.call(&custom));
    try t.expectOutput("result: 1 run, 0 failed, 0 skipped");
    try testing.expectEqualStrings("", t.err.written());
    try testing.expectEqual(2, try t.call(&(custom ++ [_][]const u8{ "--record-pass", "lone" })));
    try testing.expect(std.mem.indexOf(u8, t.err.written(), "--record-pass needs {zig}") != null);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("not a cache", try t.tmp.dir.readFile(testing.io, cache_path, &buffer));
    try testing.expectEqualStrings("x\nx\n", try t.tmp.dir.readFile(testing.io, "runs", &buffer));
    // A failing command is still a failure.
    try t.write("run-tests", "#!/bin/sh\nexit 1\n");
    try testing.expectEqual(1, try t.call(&custom));

    // Commands that do use the compiler still need one.
    const compiler_commands = [_][]const []const u8{ &.{"--all"}, &.{ "--all", "--exec", "{zig} build test" } };
    for (compiler_commands) |command| {
        var args: [8][]const u8 = undefined;
        @memcpy(args[0..no_zig.len], &no_zig);
        @memcpy(args[no_zig.len..][0..command.len], command);
        try testing.expectEqual(2, try t.call(args[0 .. no_zig.len + command.len]));
        try testing.expect(std.mem.indexOf(u8, t.err.written(), "cannot identify the compiler ./no-such-zig") != null);
    }
}

test "directories without an entry file are not packages" {
    var t: TestRun = try .init();
    defer t.deinit();
    try t.write("src/root.zig", "");
    try t.write("packages/not a package/notes.txt", "");
    try t.write("packages/-docs/notes.txt", "");
    // Would clash with the target for src/root.zig if it were a package.
    try t.write("packages/root/notes.txt", "");
    try testing.expectEqual(0, try t.call(&.{"--dry-run"}));
    try t.expectOutput("plan: 4 targets, 4 run, 0 skip");
    try testing.expectEqual(0, try t.call(&.{ "--dry-run", "--target", "only=packages/app/root.zig" }));
    try t.expectOutput("plan: 1 targets, 1 run, 0 skip");
    // A package that cannot be named is still an error, not a silent omission.
    try t.write("packages/not a package/root.zig", "");
    try testing.expectEqual(2, try t.call(&.{"--dry-run"}));
    try testing.expect(std.mem.indexOf(u8, t.err.written(), "InvalidName") != null);
}

test "unresolved imports in --input files prevent every skip" {
    var t: TestRun = try .init();
    defer t.deinit();
    try t.write("shared.zig", "const x = @import(\"options\");");
    const args = [_][]const u8{ "--exec", pass_exec, "--input", "shared.zig" };
    for (0..2) |_| {
        try testing.expectEqual(0, try t.call(&args));
        try t.expectOutput("result: 3 run, 0 failed, 0 skipped");
        try t.expectOutput("passed_unrecorded lone");
        try t.expectOutput("to allow skips: options\n");
    }
    const mapped = args ++ [_][]const u8{ "--external", "options" };
    try testing.expectEqual(0, try t.call(&mapped));
    try testing.expectEqual(0, try t.call(&mapped));
    try t.expectOutput("result: 0 run, 0 failed, 3 skipped");
}

/// A repository with one target, a graph of its first commit, and git.
const DepsRun = struct {
    t: TestRun,

    const source =
        \\const util = @import("util.zig");
        \\
        \\fn one() u32 {
        \\    return 1;
        \\}
        \\
        \\fn two() u32 {
        \\    return 2;
        \\}
        \\
        \\test "one" {
        \\    if (one() == 0) return error.One;
        \\}
        \\
        \\test "two" {
        \\    if (two() == 2) return error.AlwaysFails;
        \\}
        \\
        \\test "util" {
        \\    if (util.three != 3) return error.Three;
        \\}
        \\
    ;
    const graph =
        \\{"version": 1, "tests": ["root.test.one", "root.test.two", "root.test.util"],
        \\ "files": [
        \\  {"path": "src/root.zig", "tests": 0, "decls": [
        \\    {"name": "one", "lines": [3, 5], "tests": 1},
        \\    {"name": "two", "lines": [7, 9], "tests": 2},
        \\    {"name": "test.one", "lines": [11, 13], "tests": 1},
        \\    {"name": "test.two", "lines": [15, 17], "tests": 2},
        \\    {"name": "test.util", "lines": [19, 21], "tests": 3}]},
        \\  {"path": "./src/util.zig", "tests": 3, "decls": [{"name": "three", "lines": [1, 1], "tests": 3}]}],
        \\ "sets": [[[0, 2]], [0], [1], [2]]}
    ;

    fn init() !DepsRun {
        var self: DepsRun = .{ .t = .{
            .tmp = testing.tmpDir(.{}),
            .out = .init(testing.allocator),
            .err = .init(testing.allocator),
        } };
        errdefer self.deinit();
        try self.t.write("build.zig", "");
        try self.t.write(".gitignore", ".zig-cache/\n.jig-cache/\nignored.zig\n");
        try self.t.write("src/root.zig", source);
        try self.t.write("src/util.zig", "pub const three = 3;\n");
        try self.t.write("README.txt", "");
        try self.git(&.{ "init", "-q" });
        try self.commit();
        try self.t.write("deps.json", graph);
        return self;
    }

    fn deinit(self: *DepsRun) void {
        self.t.deinit();
    }

    fn git(self: *DepsRun, args: []const []const u8) !void {
        var argv: [12][]const u8 = undefined;
        const prefix = [_][]const u8{ "git", "-c", "user.name=t", "-c", "user.email=t@example.com" };
        @memcpy(argv[0..prefix.len], &prefix);
        @memcpy(argv[prefix.len..][0..args.len], args);
        const result = std.process.run(testing.allocator, testing.io, .{
            .argv = argv[0 .. prefix.len + args.len],
            .cwd = .{ .dir = self.t.tmp.dir },
        }) catch |err| switch (err) {
            error.FileNotFound => return error.SkipZigTest,
            else => |e| return e,
        };
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        if (!result.term.success()) {
            std.debug.print("git {s}: {s}\n", .{ args[0], result.stderr });
            return error.GitFailed;
        }
    }

    fn commit(self: *DepsRun) !void {
        try self.git(&.{ "add", "-A" });
        try self.git(&.{ "commit", "-q", "--no-gpg-sign", "--no-verify", "-m", "x" });
    }

    /// Replaces text in the committed `src/root.zig`.
    fn edit(self: *DepsRun, find: []const u8, replacement: []const u8) !void {
        const text = try std.mem.replaceOwned(u8, testing.allocator, source, find, replacement);
        defer testing.allocator.free(text);
        try self.t.write("src/root.zig", text);
    }

    const Document = struct {
        test_deps: struct {
            source: []const u8,
            fallback_reason: ?[]const u8,
            fallback_detail: ?[]const u8,
            revision: ?[]const u8,
            target: ?[]const u8,
            filtered: bool,
            unfiltered_reason: ?[]const u8,
            graph_test_count: ?u32,
            selected_count: ?u32,
            tests: ?[]const []const u8,
        },
    };

    fn plan(self: *DepsRun, extra: []const []const u8) !std.json.Parsed(Document) {
        var args: [12][]const u8 = undefined;
        const prefix = [_][]const u8{ "--dry-run", "--format", "json", "--test-deps-graph", "deps.json" };
        @memcpy(args[0..prefix.len], &prefix);
        @memcpy(args[prefix.len..][0..extra.len], extra);
        const code = try self.t.call(args[0 .. prefix.len + extra.len]);
        errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ self.t.out.written(), self.t.err.written() });
        try testing.expectEqual(0, code);
        return std.json.parseFromSlice(Document, testing.allocator, self.t.out.written(), .{ .ignore_unknown_fields = true });
    }

    fn expectTests(self: *DepsRun, extra: []const []const u8, expected: []const []const u8) !void {
        const parsed = try self.plan(extra);
        defer parsed.deinit();
        const deps = parsed.value.test_deps;
        errdefer std.debug.print("{s}\n", .{self.t.out.written()});
        try testing.expectEqualStrings("test-deps", deps.source);
        try testing.expectEqualDeep(@as(?[]const u8, null), deps.fallback_reason);
        try testing.expectEqualDeep(expected, deps.tests.?);
        try testing.expectEqual(expected.len, deps.selected_count.?);
        try testing.expectEqual(expected.len != 0, deps.filtered);
    }

    fn expectFallback(self: *DepsRun, extra: []const []const u8, reason: []const u8) !void {
        const parsed = try self.plan(extra);
        defer parsed.deinit();
        const deps = parsed.value.test_deps;
        errdefer std.debug.print("want {s}: {s}\n", .{ reason, self.t.out.written() });
        try testing.expectEqualStrings("static", deps.source);
        try testing.expectEqualStrings(reason, deps.fallback_reason orelse "");
        try testing.expectEqual(null, deps.tests);
        try testing.expect(!deps.filtered);
        try testing.expectEqualStrings("static_fallback", deps.unfiltered_reason.?);
    }
};

test "a graph selects exactly the affected tests" {
    var d: DepsRun = try .init();
    defer d.deinit();
    try d.expectTests(&.{}, &.{});
    try d.edit("return 1;", "return 4;");
    try d.expectTests(&.{}, &.{"root.test.one"});
    try d.edit("return 2;", "return 4;");
    try d.expectTests(&.{}, &.{"root.test.two"});
    try d.t.write("src/util.zig", "pub const three = 1 + 2;\n");
    try d.expectTests(&.{ "--test-deps-target", "root" }, &.{ "root.test.two", "root.test.util" });
    // Staged and committed changes count too, seen from the revision of the graph.
    try d.git(&.{ "add", "src" });
    try d.expectTests(&.{}, &.{ "root.test.two", "root.test.util" });
    try d.git(&.{ "commit", "-q", "--no-gpg-sign", "--no-verify", "-m", "x" });
    try d.expectTests(&.{ "--test-deps-revision", "HEAD~1" }, &.{ "root.test.two", "root.test.util" });
    try d.edit("fn one() u32 {\n    return 1;\n}\n", "fn one() u32 {\n    return 1;\n}\n\ntest \"new\" {}\n");
    try d.expectTests(&.{ "--test-deps-revision", "HEAD~1" }, &.{ "root.test.util", "test.new" });
}

test "selected tests become filters and are not recorded" {
    var d: DepsRun = try .init();
    defer d.deinit();
    const args = [_][]const u8{ "--test-deps-graph", "deps.json" };
    try d.edit("return 1;", "return 4;");
    // Test "two" always fails, so a pass shows that it did not run.
    for (0..2) |_| {
        try testing.expectEqual(0, try d.t.call(&args));
        try d.t.expectOutput("test-deps: source=test-deps target=root selected=1 graph_tests=3\n");
        try d.t.expectOutput("test-deps: affected \"root.test.one\"\n");
        try d.t.expectOutput("passed_unrecorded root");
    }
    const exec = [_][]const u8{ "--exec", "{zig} test {test_filters} {entry}" };
    try testing.expectEqual(0, try d.t.call(&(args ++ exec)));
    try testing.expectEqual(1, try d.t.call(&exec));
    try testing.expectEqual(1, try d.t.call(&(args ++ [_][]const u8{"--all"})));
    try d.t.expectOutput("running all tests: forced_all");
    try testing.expectEqual(1, try d.t.call(&(args ++ [_][]const u8{ "--exec", "{zig} test {entry}" })));
    try d.t.expectOutput("running all tests: no_filter_placeholder");
    try d.edit("return 2;", "return 1 + 1;");
    try testing.expectEqual(1, try d.t.call(&args));
    // Nothing affected, and a graph that cannot be used.
    try d.t.write("src/root.zig", DepsRun.source);
    try testing.expectEqual(1, try d.t.call(&args));
    try d.t.expectOutput("running all tests: nothing_affected");
    try d.t.write("deps.json", "{\"version\": 1, \"tests\": [");
    try d.edit("return 1;", "return 4;");
    try testing.expectEqual(1, try d.t.call(&args));
    try d.t.expectOutput("test-deps: source=static target=root fallback=malformed_graph detail=\"deps.json\"\n");
    try testing.expectEqual(1, try d.t.call(&.{}));
    try testing.expect(std.mem.indexOf(u8, d.t.out.written(), "test-deps") == null);
}

test "unusable graphs fall back with a reason" {
    var d: DepsRun = try .init();
    defer d.deinit();
    try d.edit("return 1;", "return 4;");
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "malformed_graph", "" },
        .{ "malformed_graph", DepsRun.graph[0 .. DepsRun.graph.len - 1] },
        .{ "unsupported_version", "{\"version\":2}" },
        .{ "empty_graph", "{\"version\":1,\"tests\":[],\"files\":[],\"sets\":[]}" },
        .{ "index_out_of_bounds", "{\"version\":1,\"tests\":[\"a\"],\"files\":[{\"path\":\"src/root.zig\",\"tests\":0}],\"sets\":[[[0,1]]]}" },
        .{ "entry_not_in_graph", "{\"version\":1,\"tests\":[\"a\"],\"files\":[{\"path\":\"x.zig\",\"tests\":0}],\"sets\":[[]]}" },
        .{ "graph_mismatch", "{\"version\":1,\"tests\":[\"a\"],\"files\":[{\"path\":\"src/root.zig\",\"tests\":0,\"decls\":[{\"name\":\"a\",\"lines\":[1,99],\"tests\":0}]}],\"sets\":[[]]}" },
    }) |case| {
        try d.t.write("deps.json", case[1]);
        try d.expectFallback(&.{}, case[0]);
    }
    try d.t.tmp.dir.deleteFile(testing.io, "deps.json");
    try d.expectFallback(&.{}, "graph_unreadable");
    try d.t.write("deps.json", DepsRun.graph);
    try d.expectFallback(&.{ "--test-deps-revision", "no-such-revision" }, "revision_unavailable");
    try d.expectFallback(&.{ "--test-deps-revision", "--all" }, "revision_unavailable");
    try d.t.write("packages/other/root.zig", "");
    try d.expectFallback(&.{}, "ambiguous_target");
    try testing.expectEqual(2, try d.t.call(&.{ "--dry-run", "--test-deps-graph", "deps.json", "--test-deps-target", "none" }));
}

test "changes the graph cannot explain fall back" {
    var d: DepsRun = try .init();
    defer d.deinit();
    // Not reached by the target.
    try d.t.write("src/unrelated.zig", "test \"x\" {}");
    try d.expectTests(&.{}, &.{});
    try d.t.write("notes.txt", "");
    try d.expectFallback(&.{}, "unmapped_file");
    try d.t.tmp.dir.deleteFile(testing.io, "notes.txt");
    try d.t.write("build.zig", "// changed");
    try d.expectFallback(&.{}, "shared_input_changed");
    try d.t.write("build.zig", "");
    try d.t.write("src/root.zig", "const u = @import(\"unrelated.zig\");\n" ++ DepsRun.source);
    try d.expectFallback(&.{}, "unmapped_file");
    try d.t.write("src/root.zig", "const o = @import(\"options\");\n" ++ DepsRun.source);
    try d.expectFallback(&.{}, "unresolved_import");
    // Git never reports a change of an ignored file.
    try d.t.write("src/root.zig", "const i = @import(\"ignored.zig\");\n" ++ DepsRun.source);
    try d.t.write("src/ignored.zig", "");
    try d.expectFallback(&.{}, "untracked_file");
    try d.t.write("src/root.zig", DepsRun.source);
    try d.git(&.{ "update-index", "--assume-unchanged", "src/util.zig" });
    try d.expectFallback(&.{}, "untracked_file");
}

test "deleted, newly reached and embedded files" {
    var d: DepsRun = try .init();
    defer d.deinit();
    try d.t.write("src/old.zig", "test \"dormant\" {}\nconst S = struct {\n    test \"nested\" {}\n};\n");
    try d.commit();
    try d.t.tmp.dir.deleteFile(testing.io, "src/util.zig");
    try d.expectTests(&.{}, &.{"root.test.util"});
    try d.t.write("src/util.zig", "pub const three = 3;\n");
    // An unchanged file that an edit brings into the compilation.
    try d.edit("test \"one\" {\n", "test \"one\" {\n    _ = @import(\"old.zig\");\n");
    try d.expectTests(&.{}, &.{ "root.test.one", "test.dormant", "test.nested" });
    // A comment does not change the code, but it changes the embedded text.
    try d.edit("test \"util\" {\n", "test \"util\" {\n    _ = @embedFile(\"util.zig\");\n");
    try d.t.write("src/util.zig", "pub const three = 3;\n// a\n");
    try d.commit();
    try d.t.write("src/util.zig", "pub const three = 3;\n// b\n");
    try d.expectTests(&.{}, &.{"root.test.util"});
}

test "deleted build files change every target" {
    var d: DepsRun = try .init();
    defer d.deinit();
    const args = [_][]const u8{ "--test-deps-graph", "deps.json" };
    try d.t.write("build.zig.zon", ".{}\n");
    try d.commit();
    try d.edit("return 1;", "return 4;");
    try d.expectTests(&.{}, &.{"root.test.one"});
    try testing.expectEqual(0, try d.t.call(&args));
    for (build_paths) |path| {
        try d.t.tmp.dir.deleteFile(testing.io, path);
        try d.expectFallback(&.{}, "shared_input_changed");
        // Test "two" always fails, so it did run.
        try testing.expectEqual(1, try d.t.call(&args));
        try d.t.write(path, if (std.mem.eql(u8, path, "build.zig")) "" else ".{}\n");
        try d.expectTests(&.{}, &.{"root.test.one"});
    }
    // Deleted in a commit after the one of the graph.
    try d.git(&.{ "rm", "-q", "build.zig.zon" });
    try d.git(&.{ "commit", "-q", "--no-gpg-sign", "--no-verify", "-m", "x" });
    try d.expectFallback(&.{ "--test-deps-revision", "HEAD~1" }, "shared_input_changed");
}

test "a container used for the first time runs a test whose name is taken" {
    var d: DepsRun = try .init();
    defer d.deinit();
    const containers =
        \\pub const A = struct {
        \\    test "check" {}
        \\};
        \\pub const B = struct {
        \\    test "check" {
        \\        return error.AlwaysFails;
        \\    }
        \\};
        \\
    ;
    const user = "test \"user\" {\n    _ = c.A;\n}\n";
    const edited_user = "test \"user\" {\n    _ = c.A;\n    _ = c.B;\n}\n";
    const args = [_][]const u8{ "--test-deps-graph", "deps.json" };
    const tests = "{\"version\": 1, \"tests\": [\"root.test.user\", \"root.A.test.check\", \"c.A.test.check\"], \"sets\": [[0], [1], [2], []],";
    const others = "\"found_by\": [null, 0, 0], \"others\": [\"test.check\"],";

    // In the edited file.
    const c = "const c = @This();\n";
    try d.t.write("src/root.zig", c ++ containers ++ user);
    try d.commit();
    try d.t.write("src/root.zig", c ++ containers ++ edited_user);
    const same_file = "\"files\": [{\"path\": \"src/root.zig\", \"tests\": 0, \"decls\": [" ++
        "{\"name\": \"A.test.check\", \"lines\": [3, 3], \"tests\": 1}, {\"name\": \"test.user\", \"lines\": [10, 12], \"tests\": 0}]}]}";
    for ([_][]const u8{ tests ++ same_file, tests ++ others ++ same_file }) |graph| {
        try d.t.write("deps.json", graph);
        try d.expectTests(&.{}, &.{ "root.test.user", "test.check" });
        try testing.expectEqual(1, try d.t.call(&args));
        try d.t.expectOutput("failed root");
    }

    // In an unchanged file.
    const import = "const c = @import(\"c.zig\");\n";
    try d.t.write("src/c.zig", containers);
    try d.t.write("src/root.zig", import ++ user);
    try d.commit();
    const two_files = "\"files\": [{\"path\": \"src/root.zig\", \"tests\": 0, \"decls\": [{\"name\": \"test.user\", \"lines\": [2, 4], \"tests\": 0}]}," ++
        "{\"path\": \"src/c.zig\", \"tests\": 0, \"decls\": [{\"name\": \"A.test.check\", \"lines\": [2, 2], \"tests\": 2}]}]}";
    for ([_][]const u8{ tests ++ two_files, tests ++ others ++ two_files }) |graph| {
        try d.t.write("deps.json", graph);
        try d.t.write("src/root.zig", import ++ user);
        try d.expectTests(&.{}, &.{});
        try d.t.write("src/root.zig", import ++ edited_user);
        try d.expectTests(&.{}, &.{ "root.test.user", "test.check" });
        try testing.expectEqual(1, try d.t.call(&args));
        try d.t.expectOutput("failed root");
    }
}

test "tests without a name run everything" {
    var d: DepsRun = try .init();
    defer d.deinit();
    const args = [_][]const u8{ "--test-deps-graph", "deps.json" };
    // Only the new test fails.
    const passing = try std.mem.replaceOwned(u8, testing.allocator, DepsRun.source, "two() == 2", "two() != 2");
    defer testing.allocator.free(passing);
    const edited = try std.mem.replaceOwned(u8, testing.allocator, passing, "return 1;", "return 4;");
    defer testing.allocator.free(edited);
    try d.t.write("src/root.zig", passing);
    try d.t.write("src/old.zig", "test {\n    return error.AlwaysFails;\n}\n");
    try d.commit();
    try d.t.write("src/root.zig", edited);
    try d.expectTests(&.{}, &.{"root.test.one"});
    try testing.expectEqual(0, try d.t.call(&args));
    for ([_][]const u8{
        "\ntest {\n    return error.AlwaysFails;\n}\n",
        // An unchanged file that the graph does not have.
        "\ntest \"new\" {\n    _ = @import(\"old.zig\");\n}\n",
    }) |addition| {
        const text = try std.mem.concat(testing.allocator, u8, &.{ edited, addition });
        defer testing.allocator.free(text);
        try d.t.write("src/root.zig", text);
        try d.expectFallback(&.{}, "anonymous_test");
        try testing.expectEqual(1, try d.t.call(&args));
        try d.t.expectOutput("fallback=anonymous_test");
    }

    // A container in an unchanged file, first unused and then in the graph.
    const user = "const c = @import(\"c.zig\");\ntest \"user\" {\n    _ = c;\n}\n";
    try d.t.write("src/c.zig", "pub const S = struct {\n    test {}\n};\n");
    try d.t.write("src/root.zig", user);
    try d.commit();
    try d.t.write("src/root.zig", "const c = @import(\"c.zig\");\ntest \"user\" {\n    _ = c.S;\n}\n");
    const head = "{\"version\": 1, \"tests\": [\"root.test.user\", \"c.S.test_0\"], \"sets\": [[0], [1]], \"files\": [" ++
        "{\"path\": \"src/root.zig\", \"tests\": 0, \"decls\": [{\"name\": \"test.user\", \"lines\": [2, 4], \"tests\": 0}]}," ++
        "{\"path\": \"src/c.zig\", \"tests\": 0, \"decls\": [";
    try d.t.write("deps.json", head ++ "]}]}");
    try d.expectFallback(&.{}, "anonymous_test");
    try d.t.write("deps.json", head ++ "{\"name\": \"S.test_0\", \"lines\": [2, 2], \"tests\": 1}]}]}");
    try d.expectTests(&.{}, &.{"root.test.user"});
}

test "tests that lead to an affected test become filters" {
    var d: DepsRun = try .init();
    defer d.deinit();
    try d.t.write("src/root.zig", "test \"finder\" {\n    _ = @import(\"c.zig\");\n}\n");
    try d.t.write("src/c.zig", "test \"found\" {}\n");
    try d.commit();
    try d.t.write("src/c.zig", "test \"found\" { return error.AlwaysFails; }\n");
    const head = "{\"version\": 1, \"tests\": [\"root.test.finder\", \"c.test.found\"], \"sets\": [[0], [1], []], \"files\": [" ++
        "{\"path\": \"src/root.zig\", \"tests\": 0}, {\"path\": \"src/c.zig\", \"tests\": 1, \"found_by\": 0," ++
        "\"decls\": [{\"name\": \"test.found\", \"lines\": [1, 1], \"tests\": 1}]}]";
    const args = [_][]const u8{ "--test-deps-graph", "deps.json" };
    try d.t.write("deps.json", head ++ ", \"found_by\": [null, 0], \"others\": []}");
    try d.expectTests(&.{}, &.{ "c.test.found", "root.test.finder", "test.found" });
    try testing.expectEqual(1, try d.t.call(&args));
    // Nothing leads to the test.
    try d.t.write("deps.json", head ++ ", \"found_by\": [null, 2], \"others\": []}");
    try d.expectFallback(&.{}, "malformed_graph");
}

test "more affected tests than filters run everything" {
    var d: DepsRun = try .init();
    defer d.deinit();
    var text: Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.writeAll(DepsRun.source);
    for (0..MAX_TEST_FILTERS + 1) |i| try text.writer.print("test \"n{d}\" {{}}\n", .{i});
    try d.t.write("src/root.zig", text.written());
    const parsed = try d.plan(&.{});
    defer parsed.deinit();
    try testing.expectEqual(MAX_TEST_FILTERS + 1, parsed.value.test_deps.selected_count.?);
    try testing.expect(!parsed.value.test_deps.filtered);
    try testing.expectEqualStrings("too_many_filters", parsed.value.test_deps.unfiltered_reason.?);
}

test "test-deps options are checked" {
    var t: TestRun = try .init();
    defer t.deinit();
    try testing.expectEqual(2, try t.call(&.{ "--test-deps-revision", "HEAD" }));
    try testing.expectEqual(2, try t.call(&.{ "--test-deps-target", "app" }));
    try testing.expectEqual(2, try t.call(&.{ "--test-deps-graph", "g.json", "--record-pass", "app" }));
    // The option adds nothing to the output unless it is given.
    try testing.expectEqual(0, try t.call(&.{ "--dry-run", "--format", "json" }));
    try testing.expect(std.mem.indexOf(u8, t.out.written(), "test_deps") == null);
}
