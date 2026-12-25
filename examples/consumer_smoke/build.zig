//! A small project that depends on jig through its public build API.
//! Run it from the root of jig with `zig build test-consumer`.

const std = @import("std");
const jig = @import("jig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("consumer_smoke", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // `zig build test-affected` finds `src/root.zig` by itself.
    _ = jig.addTestAffected(b, b.dependency("jig", .{}), .{ .optimize = optimize });

    // `zig build check` type-checks without emitting a binary.
    _ = jig.fast_check.addCheckStep(b, .{
        .roots = &.{.{ .name = "consumer-check", .root_module = mod }},
    });
}
