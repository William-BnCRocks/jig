//! Proves that a contract works: every planted mistake is reported, every ban
//! has one, every lookalike stays silent, and the public text leaks nothing.
//!
//! The other half of the proof, that each recommended name still exists, needs
//! the compiler. `resolveNames` does it for the modules that a caller imports,
//! see `tools/placement_proof`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const contract = @import("contract.zig");
const render = @import("render.zig");
const scan = @import("scan.zig");
const Config = contract.Config;

pub const Tally = struct {
    caught: usize = 0,
    planted: usize = 0,
    silent: usize = 0,
    lookalikes: usize = 0,
    bans_caught: usize = 0,
    bans: usize = 0,

    pub fn isProved(tally: Tally) bool {
        return tally.planted > 0 and tally.caught == tally.planted and
            tally.lookalikes > 0 and tally.silent == tally.lookalikes and
            tally.bans > 0 and tally.bans_caught == tally.bans;
    }

    pub fn write(tally: Tally, writer: *Writer) Writer.Error!void {
        try writer.print("{d}/{d} planted mistakes caught, {d}/{d} bans proved, {d}/{d} lookalikes silent", .{
            tally.caught, tally.planted, tally.bans_caught, tally.bans, tally.silent, tally.lookalikes,
        });
    }
};

pub const Error = scan.Error || Writer.Error;

/// Whether the contract is valid and every rule in it is proved. Writes a line
/// for each reason why not, and nothing else.
pub fn proveConfig(gpa: Allocator, config: *const Config, writer: *Writer) Error!bool {
    // The scanner relies on this.
    if (!try contract.validate(config, writer)) return false;
    var is_proved = true;
    for (config.rules) |*rule| {
        if (!(try proveRule(gpa, config, rule, writer)).isProved()) is_proved = false;
    }
    if (!try proveText(gpa, config, writer)) is_proved = false;
    return is_proved;
}

/// Scans the examples of `rule` with all rules, and writes a line for each one
/// that fails. The config must be valid.
pub fn proveRule(gpa: Allocator, config: *const Config, rule: *const contract.Rule, writer: *Writer) Error!Tally {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tally: Tally = .{ .planted = rule.planted.len, .lookalikes = rule.lookalike.len, .bans = rule.bans.len };
    const seen = try arena.allocator().alloc(bool, rule.bans.len);
    @memset(seen, false);
    for (rule.planted) |planted| {
        var is_caught = false;
        for (try findingsIn(gpa, arena.allocator(), config, planted)) |finding| {
            if (!std.mem.eql(u8, finding.rule, rule.id)) continue;
            is_caught = true;
            seen[finding.ban] = true;
        }
        if (is_caught) tally.caught += 1 else try writer.print("{s}: the planted mistake in {s} was not caught:\n{s}\n", .{ rule.id, planted.path, planted.text });
    }
    for (seen, 0..) |is_seen, index| {
        if (is_seen) tally.bans_caught += 1 else try writer.print("{s}: no planted mistake proves ban {d}, {t}\n", .{ rule.id, index + 1, rule.bans[index] });
    }
    for (rule.lookalike) |lookalike| {
        const findings = try findingsIn(gpa, arena.allocator(), config, lookalike);
        if (findings.len == 0) tally.silent += 1;
        for (findings) |finding| {
            try writer.print("{s}: the lookalike in {s}:{d} was reported by {s} as {s}\n", .{ rule.id, lookalike.path, finding.line, finding.rule, finding.subject });
        }
    }
    return tally;
}

fn findingsIn(gpa: Allocator, arena: Allocator, config: *const Config, example: contract.Example) scan.Error![]const scan.Finding {
    var scanner: scan.Scanner = .{ .gpa = gpa, .arena = arena, .rules = config.rules };
    try scanner.file(example.path, example.text);
    return scanner.findings.items;
}

/// Renders every text. All of them must fit, and the public ones must hold no
/// private name and no rule without content.
fn proveText(gpa: Allocator, config: *const Config, writer: *Writer) Error!bool {
    const buffer = try gpa.alloc(u8, render.MAX_TEXT_BYTES);
    defer gpa.free(buffer);
    var is_proved = true;
    for (config.rules) |*rule| {
        if (rule.visibility == .private or render.isPublicRuleWhole(config, rule)) continue;
        is_proved = false;
        try writer.print("{s}: is public, but all that it recommends or all that it bans is private\n", .{rule.id});
    }
    for (std.enums.values(render.Audience)) |audience| {
        var text: Writer = .fixed(buffer);
        const result = render.writeBlock(&text, config, audience);
        if (!try proveOne(config, writer, "the block", @tagName(audience), audience == .public, result, text.buffered())) is_proved = false;
    }
    for (config.packages) |package| {
        var text: Writer = .fixed(buffer);
        const result = render.writeBrief(&text, config, package.name);
        if (!try proveOne(config, writer, "the brief", package.name, package.visibility == .public, result, text.buffered())) is_proved = false;
    }
    if (config.others.visibility == .public) {
        if (contract.findPrivateName(config, config.others.owns)) |name| {
            is_proved = false;
            try writer.print("others: `owns` is public and names '{s}'\n", .{name});
        }
    }
    return is_proved;
}

fn proveOne(
    config: *const Config,
    writer: *Writer,
    kind: []const u8,
    name: []const u8,
    is_public: bool,
    result: render.BriefError!void,
    text: []const u8,
) Writer.Error!bool {
    result catch |err| {
        try writer.print("{s} for {s} cannot be written: {s}\n", .{ kind, name, switch (err) {
            error.WriteFailed => "it is larger than MAX_TEXT_BYTES",
            error.InvalidRepoName => "the name is not valid",
        } });
        return false;
    };
    if (!is_public) return true;
    const leaked = contract.findPrivateName(config, text) orelse return true;
    try writer.print("{s} for {s} is public and names '{s}'\n", .{ kind, name, leaked });
    return false;
}

/// Fails to compile when a recommended Zig name or a banned std path does not
/// exist. `modules` holds one public declaration for each module that the config
/// names, such as `pub const net = @import("net");`, and always one for `std`.
/// Returns how many names of each rule were resolved: those in other languages are not.
pub fn resolveNames(comptime config: Config, comptime modules: type) [config.rules.len]usize {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var counts: [config.rules.len]usize = @splat(0);
        for (config.rules, &counts) |rule, *count| {
            for (rule.use) |symbol| {
                if (symbol.language != .zig) continue;
                if (!@hasDecl(modules, symbol.module)) @compileError("placement rule '" ++ rule.id ++ "' uses the module '" ++ symbol.module ++ "', which was not given");
                resolve(@field(modules, symbol.module), rule.id, symbol.module, symbol.path);
                count.* += 1;
            }
            for (rule.bans) |ban| switch (ban) {
                .zig_path => |path| resolve(modules.std, rule.id, "std", path["std.".len..]),
                else => {},
            };
        }
        break :blk counts;
    };
}

fn resolve(comptime root: type, comptime rule: []const u8, comptime module: []const u8, comptime path: []const u8) void {
    var container = root;
    var names = std.mem.splitScalar(u8, path, '.');
    while (names.next()) |name| {
        if (!@hasDecl(container, name)) @compileError("placement rule '" ++ rule ++ "': '" ++ name ++ "' in '" ++ module ++ "." ++ path ++ "' does not exist");
        if (names.peek() == null) {
            _ = @TypeOf(@field(container, name));
        } else container = @field(container, name);
    }
}

const testing = std.testing;
const fixture = contract.fixture;

test "the fixture is proved, without a word" {
    var buffer: [4096]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    errdefer std.debug.print("{s}", .{writer.buffered()});
    try testing.expect(try proveConfig(testing.allocator, &fixture, &writer));
    try testing.expectEqual(0, writer.buffered().len);
}

fn expectUnproved(config: Config, reason: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    errdefer std.debug.print("want: {s}\ngot: {s}", .{ reason, writer.buffered() });
    try testing.expect(!try proveConfig(testing.allocator, &config, &writer));
    try testing.expect(std.mem.find(u8, writer.buffered(), reason) != null);
}

test "a dead ban, a missed mistake and a noisy lookalike each fail the proof" {
    const good = fixture.rules[0];
    const quiet: contract.Example = .{ .path = "a.zig", .text = "const a = 1;" };
    var dead = good;
    dead.bans = &.{ good.bans[0], good.bans[1], .{ .zig_path = "std.http.Klient" } };
    var missed = good;
    missed.planted = &.{ good.planted[0], good.planted[1], quiet };
    var noisy = good;
    noisy.lookalike = &.{ quiet, good.planted[0] };
    const packages = fixture.packages;
    try expectUnproved(.{ .rules = &.{dead}, .packages = packages }, "http.client: no planted mistake proves ban 3, zig_path");
    try expectUnproved(.{ .rules = &.{missed}, .packages = packages }, "http.client: the planted mistake in a.zig was not caught");
    try expectUnproved(.{ .rules = &.{noisy}, .packages = packages }, "http.client: the lookalike in src/a.zig:2 was reported by http.client");
    // A lookalike must be silent for all rules, and not only for its own.
    noisy.lookalike = &.{.{ .path = "web/a.js" }};
    try expectUnproved(.{ .rules = &.{ noisy, fixture.rules[2] }, .packages = packages }, "was reported by lang.script as .js");
    try expectUnproved(.{ .rules = &.{} }, "has no rules");
}

test "a private name in public text fails the proof" {
    var rule = fixture.rules[0];
    const packages = fixture.packages;
    rule.need = "What the Acme Vault does";
    try expectUnproved(.{ .rules = &.{rule}, .packages = packages }, "the block for public is public and names 'acme-vault'");
    rule = fixture.rules[0];
    rule.use = rule.use[1..];
    try expectUnproved(.{ .rules = &.{rule}, .packages = packages }, "http.client: is public, but all that it recommends");
    rule = fixture.rules[0];
    const owns = [_]contract.Package{ .{ .name = "acme-net", .owns = "What acme-vault needs" }, packages[2] };
    try expectUnproved(.{ .rules = &.{rule}, .packages = &owns }, "the brief for acme-net is public and names 'acme-vault'");
    try expectUnproved(.{ .rules = &.{rule}, .packages = packages, .others = .{ .owns = "Not acme-vault" } }, "others: `owns` is public");
    try expectUnproved(.{ .rules = &.{rule}, .packages = packages, .notes = &.{.{ .text = "Ask acme-vault" }} }, "the block for public is public");
}

test "a contract whose text does not fit fails the proof" {
    try expectUnproved(.{
        .rules = &.{fixture.rules[0]},
        .packages = fixture.packages,
        .notes = &.{.{ .text = &@as([render.MAX_TEXT_BYTES]u8, @splat('x')) }},
    }, "the block for full cannot be written: it is larger than MAX_TEXT_BYTES");
}

test "recommended names are resolved by the compiler" {
    const modules = struct {
        pub const std = @import("std");
        pub const acme_net = struct {
            pub const client = struct {
                pub fn request() void {}
            };
            pub fn serve() void {}
        };
        pub const acme_ui = struct {
            pub const html = struct {};
        };
        pub const acme_vault = struct {
            pub fn signedRequest() void {}
            pub fn update() void {}
        };
    };
    try testing.expectEqualSlices(usize, &.{ 2, 1, 1, 1, 1 }, &comptime resolveNames(fixture, modules));
}
