//! Decides from the arguments alone whether a `zig` command is watched.
//!
//! Only commands that compile are. Everything else, and every command whose
//! output another program reads or that does not end by itself, is handed to
//! `zig` untouched.

const std = @import("std");

pub const Plan = enum {
    /// Hand over to `zig` and get out of the way.
    forward,
    /// Read along, and add hints when the command fails.
    on_failure,
    /// The same, and look for misplaced code even when the command passes.
    always,
};

/// `args` are the arguments of `zig`, without its own name.
pub fn of(args: []const []const u8) Plan {
    if (args.len == 0) return .forward;
    const commands: std.StaticStringMap(Plan) = .initComptime(.{
        .{ "build", .always },
        .{ "test", .always },
        .{ "test-obj", .on_failure },
        .{ "build-exe", .on_failure },
        .{ "build-lib", .on_failure },
        .{ "build-obj", .on_failure },
        .{ "run", .on_failure },
        .{ "ast-check", .on_failure },
    });
    const plan = commands.get(args[0]) orelse return .forward;
    for (args[1..], 1..) |arg, index| {
        // The rest is for the program that `zig` runs.
        if (std.mem.eql(u8, arg, "--")) break;
        for ([_][]const u8{ "-h", "--help", "-l", "--list-steps", "--watch", "--fuzz", "--webui", "--listen" }) |name| {
            if (isOption(arg, name)) return .forward;
        }
        if (!isOption(arg, "--error-format")) continue;
        const value = if (std.mem.cutPrefix(u8, arg, "--error-format=")) |value|
            value
        else if (index + 1 < args.len) args[index + 1] else "";
        if (std.mem.startsWith(u8, value, "json")) return .forward;
    }
    return plan;
}

fn isOption(arg: []const u8, name: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, arg, name) orelse return false;
    return rest.len == 0 or rest[0] == '=';
}

const testing = std.testing;

test "only commands that compile are watched" {
    const Case = struct { Plan, []const []const u8 };
    for ([_]Case{
        .{ .forward, &.{} },
        .{ .forward, &.{"version"} },
        .{ .forward, &.{ "env", "build" } },
        .{ .forward, &.{ "cc", "a.c" } },
        .{ .forward, &.{ "fmt", "--check", "." } },
        .{ .always, &.{"build"} },
        .{ .always, &.{ "build", "check", "-Dx" } },
        .{ .always, &.{ "test", "a.zig" } },
        .{ .on_failure, &.{ "build-exe", "a.zig" } },
        .{ .on_failure, &.{ "run", "a.zig" } },
    }) |case| try testing.expectEqual(case[0], of(case[1]));
}

test "machine readable and endless output is left alone" {
    for ([_][]const []const u8{
        &.{ "build", "--error-format=json" },
        &.{ "build-exe", "a.zig", "--error-format=json-compact" },
        &.{ "build", "--error-format", "json" },
        &.{ "build", "--watch", "-fincremental" },
        &.{ "build", "--webui=[::1]:0" },
        &.{ "test", "a.zig", "--listen=-" },
        &.{ "build", "--help" },
        &.{ "build", "-l" },
    }) |args| try testing.expectEqual(.forward, of(args));
}

test "arguments of the program that zig runs do not count" {
    try testing.expectEqual(.always, of(&.{ "build", "run", "--", "--watch", "--error-format=json" }));
    try testing.expectEqual(.always, of(&.{ "build", "--error-format=text", "--watchful" }));
    try testing.expectEqual(.always, of(&.{ "build", "--error-format" }));
}
