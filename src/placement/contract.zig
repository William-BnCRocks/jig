//! The placement contract: what a config file such as `placement.zon` says about
//! where code goes.
//!
//! Nothing here names a project. The rules, the packages and the names that must
//! stay private all come from the config of the caller, either at run time with
//! `std.zon.parse` or at compile time with
//! `const config: Config = @import("placement.zon");`.
//!
//! Each rule needs
//!
//! - `use`: what to use instead.
//! - `bans`: what the scanner reports.
//! - `planted`: a mistake for every ban, which the scanner must report.
//! - `lookalike`: code that only looks like the mistake and must stay silent.
//!
//! A rule that needs judgment to decide has no place in a contract. `validate`
//! rejects a rule that lacks one of these parts, and `prove.config` one whose
//! examples do not behave.

const std = @import("std");
const Writer = std.Io.Writer;

pub const MAX_RULES: usize = 1024;
/// Most `zig_path` bans in one contract.
pub const MAX_ZIG_PATHS: usize = 256;
/// Most entries in `packages`, and in `private_names`.
pub const MAX_NAMES: usize = 1024;
/// Longest package name.
pub const MAX_NAME_BYTES: usize = 100;

/// The rule of a file that could not be read as what it claims to be.
pub const unreadable = "scan.unreadable";

pub const Visibility = enum { public, private };

/// Everything that a config file holds.
pub const Config = struct {
    rules: []const Rule,
    /// Packages that own the subject of a rule, or that get a brief of their own.
    packages: []const Package = &.{},
    /// What holds for a repo that is not in `packages`.
    others: Others = .{},
    /// Lines below the table, such as the languages that are welcome.
    notes: []const Note = &.{},
    /// Names besides those of private packages that public text must not hold.
    /// See `findPrivateName`.
    private_names: []const []const u8 = &.{},
};

pub const Rule = struct {
    id: []const u8,
    need: []const u8,
    /// Name of the package whose own code may use what the rule bans everywhere
    /// else. Null when no repo is exempt.
    owner: ?[]const u8 = null,
    /// Words before the names in `use`.
    lead: []const u8 = "",
    use: []const Symbol,
    bans: []const Ban,
    /// What else never to do, which no scanner can decide.
    never: []const u8 = "",
    /// Directory names whose content comes from the owner.
    exempt_dirs: []const []const u8 = &.{},
    /// A private rule is left out of public text. So are the names and bans of a
    /// public rule that hold a private name.
    visibility: Visibility = .public,
    planted: []const Example,
    lookalike: []const Example,
};

pub const Language = enum {
    zig,
    /// Lua and Luau.
    luau,
};

/// A public name of a package, such as `net.client.request`.
pub const Symbol = struct {
    module: []const u8,
    path: []const u8,
    /// When to choose this one.
    note: []const u8 = "",
    /// Only Zig names can be proved, see `prove.resolveNames`.
    language: Language = .zig,
};

pub const Ban = union(enum) {
    /// A path in the Zig standard library and everything below it. Aliases are
    /// followed.
    zig_path: []const u8,
    /// String literals of a Zig file that hold another language.
    embedded: Embedded,
    /// A file name ending, with its dot.
    extension: []const u8,
    /// A member that code reads or calls. Aliases are not followed.
    call: Member,
    /// A member that code gives a value.
    assign: Member,
    /// The `.name` in a `build.zig.zon` below the root of the repo.
    vendored_package: []const u8,
};

pub const Embedded = struct {
    /// Only for people, such as `JavaScript`.
    language: []const u8,
    /// Phrases that hardly occur in a string unless it holds this language.
    marks: []const []const u8,
};

pub const Member = struct {
    language: Language,
    /// The member alone, as in `connect`, or with names before it, as in
    /// `legacy.connect`. A `:` in Luau code counts as the dot.
    name: []const u8,
};

/// A file for the scanner. `path` is relative to the root of the repo.
pub const Example = struct { path: []const u8, text: [:0]const u8 = "" };

pub const Package = struct {
    name: []const u8,
    visibility: Visibility = .public,
    owns: []const u8,
};

pub const Others = struct {
    visibility: Visibility = .public,
    owns: []const u8 = "Only what is specific to it. Nothing here is shared",
};

pub const Note = struct {
    text: []const u8,
    visibility: Visibility = .public,
};

pub fn findPackage(config: *const Config, name: []const u8) ?*const Package {
    for (config.packages) |*package| if (isSameName(package.name, name)) return package;
    return null;
}

pub fn findRule(config: *const Config, id: []const u8) ?*const Rule {
    for (config.rules) |*rule| if (std.mem.eql(u8, rule.id, id)) return rule;
    return null;
}

/// What is known about `name`. A package that the config only knows as a private
/// name is private.
pub fn visibilityOf(config: *const Config, name: []const u8) Visibility {
    if (findPackage(config, name)) |package| return package.visibility;
    return if (findPrivateName(config, name) != null) .private else config.others.visibility;
}

/// Repos are often called `my-kit` when their package has to be `my_kit`.
pub fn isSameName(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y and !(isDash(x) and isDash(y))) return false;
    return true;
}

fn isDash(byte: u8) bool {
    return byte == '-' or byte == '_';
}

/// Finds a private name in `text`. Case and the characters between words do not
/// matter: for `my-app`, both `my_app` and `My App` count. So does a longer word
/// that starts with the name, because a leak costs more than a false alarm.
pub fn findPrivateName(config: *const Config, text: []const u8) ?[]const u8 {
    for (0..text.len) |at| {
        if (!std.ascii.isAlphanumeric(text[at])) continue;
        if (at > 0 and std.ascii.isAlphanumeric(text[at - 1])) continue;
        for (config.packages) |package| {
            if (package.visibility == .private and startsWithName(text[at..], package.name)) return package.name;
        }
        for (config.private_names) |name| if (startsWithName(text[at..], name)) return name;
    }
    return null;
}

fn startsWithName(text: []const u8, name: []const u8) bool {
    var at: usize = 0;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) continue;
        while (at < text.len and isWordGap(text[at])) at += 1;
        if (at == text.len or std.ascii.toLower(text[at]) != std.ascii.toLower(byte)) return false;
        at += 1;
    }
    return true;
}

fn isWordGap(byte: u8) bool {
    return isDash(byte) or std.ascii.isWhitespace(byte);
}

/// Whether `name` can be the name of a package.
pub fn isPackageName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_NAME_BYTES) return false;
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
        else => return false,
    };
    return std.mem.trim(u8, name, ".-_").len > 0;
}

/// Whether the config can be used. Writes a line for each reason why not.
pub fn validate(config: *const Config, writer: *Writer) Writer.Error!bool {
    var check: Check = .{ .writer = writer };
    if (config.rules.len == 0) try check.fail("config", "has no rules", .{});
    if (config.rules.len > MAX_RULES) try check.fail("config", "has more than {d} rules", .{MAX_RULES});
    if (config.packages.len > MAX_NAMES) try check.fail("config", "has more than {d} packages", .{MAX_NAMES});
    if (config.private_names.len > MAX_NAMES) try check.fail("config", "has more than {d} private names", .{MAX_NAMES});
    // Everything below compares entries with each other.
    if (!check.is_valid) return false;

    for (config.packages, 0..) |package, index| {
        if (!isPackageName(package.name)) try check.fail(package.name, "is no name for a package", .{});
        for (config.packages[0..index]) |other| {
            if (isSameName(other.name, package.name)) try check.fail(package.name, "is in `packages` twice", .{});
        }
        try check.line(package.name, "owns", package.owns);
    }
    try check.line("others", "owns", config.others.owns);
    for (config.notes) |note| try check.line("notes", "text", note.text);
    for (config.private_names) |name| {
        // It would be found in every text.
        const has_word = for (name) |byte| {
            if (std.ascii.isAlphanumeric(byte)) break true;
        } else false;
        if (!has_word) try check.fail("private_names", "'{s}' has no letter or digit", .{name});
    }
    var zig_paths: usize = 0;
    for (config.rules, 0..) |*rule, index| {
        try checkRule(&check, config, rule);
        for (config.rules[0..index]) |other| {
            if (std.mem.eql(u8, other.id, rule.id)) try check.fail(rule.id, "exists twice", .{});
        }
        for (rule.bans) |ban| zig_paths += @intFromBool(ban == .zig_path);
    }
    if (zig_paths > MAX_ZIG_PATHS) try check.fail("config", "has more than {d} `zig_path` bans", .{MAX_ZIG_PATHS});
    return check.is_valid;
}

const Check = struct {
    writer: *Writer,
    is_valid: bool = true,

    fn fail(check: *Check, subject: []const u8, comptime format: []const u8, args: anytype) Writer.Error!void {
        check.is_valid = false;
        try check.writer.print("{s}: " ++ format ++ "\n", .{subject} ++ args);
    }

    /// Text that is there, and that fits into a line of generated Markdown.
    fn line(check: *Check, subject: []const u8, field: []const u8, text: []const u8) Writer.Error!void {
        if (std.mem.trim(u8, text, " \t").len == 0) return check.fail(subject, "`{s}` is empty", .{field});
        try check.optional(subject, field, text);
    }

    fn optional(check: *Check, subject: []const u8, field: []const u8, text: []const u8) Writer.Error!void {
        for (text) |byte| if (std.ascii.isControl(byte)) return check.fail(subject, "`{s}` has a line break or control character", .{field});
        // One ends a cell of the table, the other could end the generated block.
        for ([_][]const u8{ "|", "<!--" }) |mark| {
            if (std.mem.find(u8, text, mark) != null) try check.fail(subject, "`{s}` must not contain '{s}'", .{ field, mark });
        }
    }

    fn dotted(check: *Check, subject: []const u8, field: []const u8, text: []const u8) Writer.Error!void {
        var parts = std.mem.splitScalar(u8, text, '.');
        while (parts.next()) |part| {
            const is_name = for (part) |byte| {
                if (!std.ascii.isAlphanumeric(byte) and byte != '_') break false;
            } else part.len > 0;
            if (!is_name) return check.fail(subject, "`{s}` is not a dotted name: '{s}'", .{ field, text });
        }
    }
};

fn checkRule(check: *Check, config: *const Config, rule: *const Rule) Writer.Error!void {
    const id = rule.id;
    try check.line("rule", "id", id);
    if (std.mem.eql(u8, id, unreadable)) try check.fail(id, "is reserved", .{});
    try check.line(id, "need", rule.need);
    try check.optional(id, "lead", rule.lead);
    try check.optional(id, "never", rule.never);
    if (rule.owner) |owner| {
        if (findPackage(config, owner) == null) try check.fail(id, "the owner '{s}' is not in `packages`", .{owner});
    }
    if (rule.use.len == 0) try check.fail(id, "recommends nothing", .{});
    if (rule.bans.len == 0) try check.fail(id, "bans nothing", .{});
    if (rule.planted.len == 0) try check.fail(id, "has no planted mistake", .{});
    if (rule.lookalike.len == 0) try check.fail(id, "has no lookalike", .{});
    for (rule.use) |symbol| {
        try check.dotted(id, "module", symbol.module);
        try check.dotted(id, "path", symbol.path);
        try check.optional(id, "note", symbol.note);
    }
    for (rule.bans) |ban| switch (ban) {
        .zig_path => |path| {
            try check.dotted(id, "zig_path", path);
            if (!std.mem.startsWith(u8, path, "std.")) try check.fail(id, "`zig_path` can only ban paths below std, not '{s}'", .{path});
        },
        .embedded => |embedded| {
            try check.line(id, "language", embedded.language);
            if (embedded.marks.len == 0) try check.fail(id, "`embedded` has no marks", .{});
            for (embedded.marks) |mark| if (mark.len == 0) try check.fail(id, "`embedded` has an empty mark", .{});
        },
        .extension => |extension| {
            try check.line(id, "extension", extension);
            if (extension.len < 2 or extension[0] != '.') try check.fail(id, "`extension` needs a dot and a name: '{s}'", .{extension});
        },
        .call, .assign => |member| try check.dotted(id, "name", member.name),
        .vendored_package => |name| if (!isPackageName(name)) try check.fail(id, "`vendored_package` is no name for a package: '{s}'", .{name}),
    };
    for ([_][]const Example{ rule.planted, rule.lookalike }) |examples| for (examples) |example| {
        if (example.path.len == 0) try check.fail(id, "an example has no `path`", .{});
    };
}

const testing = std.testing;

/// The config that the tests of this directory share.
pub const fixture: Config = @import("fixture.zon");

test "private names are found however they are written, and public ones are not" {
    for ([_][]const u8{
        "see acme-vault",    "`acme_vault`",       "the Acme Vault", "AcmeVault", "a/acme-vault/b",
        "Project\nBluebird", "project-bluebird's", "ACME-VAULTS",
    }) |text| {
        errdefer std.debug.print("in: {s}\n", .{text});
        try testing.expect(findPrivateName(&fixture, text) != null);
    }
    for ([_][]const u8{ "", "acme", "acme, vault", "acme-net acme-ui", "a subproject bluebird", "acme.vault" }) |text| {
        errdefer std.debug.print("in: {s}\n", .{text});
        try testing.expectEqual(null, findPrivateName(&fixture, text));
    }
}

test "a package is known by both spellings, and a private name is never public" {
    try testing.expectEqualStrings("acme-net", findPackage(&fixture, "acme_net").?.name);
    try testing.expectEqual(null, findPackage(&fixture, "acme.net"));
    try testing.expectEqual(null, findPackage(&fixture, "acme-nets"));
    try testing.expectEqual(Visibility.public, visibilityOf(&fixture, "acme_net"));
    try testing.expectEqual(Visibility.private, visibilityOf(&fixture, "acme_vault"));
    try testing.expectEqual(Visibility.private, visibilityOf(&fixture, "project-bluebird"));
    try testing.expectEqual(Visibility.public, visibilityOf(&fixture, "something-else"));
}

test "validate accepts the fixture and names every kind of broken entry" {
    var buffer: [4096]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    errdefer std.debug.print("{s}", .{writer.buffered()});
    try testing.expect(try validate(&fixture, &writer));
    try testing.expectEqual(0, writer.buffered().len);

    const good = fixture.rules[0];
    const Broken = struct { Rule, []const u8 };
    var list: [15]Broken = @splat(.{ good, "" });
    list[0][0].id = " ";
    list[0][1] = "`id` is empty";
    list[1][0].id = unreadable;
    list[1][1] = "is reserved";
    list[2][0].need = "a | b";
    list[2][1] = "`need` must not contain '|'";
    list[3][0].never = "a\nb";
    list[3][1] = "`never` has a line break";
    list[4][0].owner = "nobody";
    list[4][1] = "the owner 'nobody' is not in `packages`";
    list[5][0].use = &.{};
    list[5][1] = "recommends nothing";
    list[6][0].bans = &.{};
    list[6][1] = "bans nothing";
    list[7][0].planted = &.{};
    list[7][1] = "has no planted mistake";
    list[8][0].lookalike = &.{};
    list[8][1] = "has no lookalike";
    list[9][0].bans = &.{.{ .zig_path = "http.Client" }};
    list[9][1] = "below std, not 'http.Client'";
    list[10][0].bans = &.{.{ .zig_path = "std." }};
    list[10][1] = "`zig_path` is not a dotted name";
    list[11][0].bans = &.{.{ .extension = "js" }};
    list[11][1] = "needs a dot";
    list[12][0].bans = &.{.{ .embedded = .{ .language = "SQL", .marks = &.{} } }};
    list[12][1] = "has no marks";
    list[13][0].bans = &.{.{ .call = .{ .language = .zig, .name = "a:b" } }};
    list[13][1] = "`name` is not a dotted name";
    list[14][0].bans = &.{.{ .vendored_package = "a b" }};
    list[14][1] = "is no name for a package";
    for (list) |broken| try expectInvalid(.{ .rules = &.{broken[0]}, .packages = fixture.packages }, broken[1]);

    try expectInvalid(.{ .rules = &.{} }, "has no rules");
    try expectInvalid(.{ .rules = &.{ good, good }, .packages = fixture.packages }, "exists twice");
    try expectInvalid(.{ .rules = &.{good}, .packages = fixture.packages ++ .{Package{ .name = "acme_net", .owns = "x" }} }, "in `packages` twice");
    try expectInvalid(.{ .rules = &.{good}, .packages = fixture.packages, .private_names = &.{"--"} }, "no letter or digit");
    try expectInvalid(.{ .rules = &.{good}, .packages = fixture.packages, .notes = &.{.{ .text = "<!-- END" }} }, "must not contain '<!--'");
    try expectInvalid(.{ .rules = &.{good}, .packages = &.{.{ .name = "..", .owns = "x" }} }, "is no name for a package");
}

fn expectInvalid(config: Config, reason: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    errdefer std.debug.print("want: {s}\ngot: {s}", .{ reason, writer.buffered() });
    try testing.expect(!try validate(&config, &writer));
    try testing.expect(std.mem.find(u8, writer.buffered(), reason) != null);
}
