//! A package of its own, as a project that uses `jig.placement` would be.
//! `placement.zon` is an example contract, and the modules in `example/` stand
//! in for the packages that it recommends. In a real project they come from
//! `b.dependency`. Run it from the root of jig with
//! `zig build prove-placement`.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.graph.host;
    const proof = b.addExecutable(.{
        .name = "placement-proof",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "jig", .module = b.dependency("jig", .{ .target = target }).module("jig") },
                .{ .name = "example_http", .module = b.createModule(.{ .root_source_file = b.path("example/http.zig"), .target = target }) },
                .{ .name = "example_ui", .module = b.createModule(.{ .root_source_file = b.path("example/ui.zig"), .target = target }) },
                .{ .name = "example_store", .module = b.createModule(.{ .root_source_file = b.path("example/store.zig"), .target = target }) },
            },
        }),
    });
    const run = b.addRunArtifact(proof);
    run.has_side_effects = true;
    b.step("prove", "Prove the example contract").dependOn(&run.step);
}
