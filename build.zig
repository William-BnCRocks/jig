const std = @import("std");
const affected_tests = @import("src/affected_tests.zig");

const affected_tests_cli_name = "affected-tests";

pub const TestAffectedOptions = affected_tests.StepOptions;

/// Adds a `test-affected` step to a project that depends on jig.
/// `jig` is `b.dependency("jig", .{})`.
pub fn addTestAffected(
    b: *std.Build,
    jig: *std.Build.Dependency,
    options: TestAffectedOptions,
) *std.Build.Step.Run {
    return affected_tests.addTestAffectedStep(b, jig.artifact(affected_tests_cli_name), options);
}

/// Re-exported so dependents can call `@import("jig").fast_check` from
/// their own build script.
pub const fast_check = @import("src/fast_check.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("jig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const ztest = b.addExecutable(.{
        .name = "ztest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_loop/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(ztest);

    const static_check = b.addExecutable(.{
        .name = "static-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/static_check_cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    b.installArtifact(static_check);

    const run_static_check = b.addRunArtifact(static_check);
    run_static_check.setCwd(b.path("."));
    run_static_check.has_side_effects = true;
    // CLI entry points and OS-boundary wrappers legitimately perform direct I/O.
    run_static_check.addArgs(&.{
        "--exempt", "src/static_check_cli.zig",
        "--exempt", "src/placement/cli.zig",
        "--exempt", "src/affected_tests_cli.zig",
        "--exempt", "src/sandbox/cli.zig",
        "--exempt", "src/sandbox/runner.zig",
        "--exempt", "src/test_loop/cli.zig",
        "--exempt", "src/test_loop/compiler.zig",
        "--exempt", "src/test_loop/runner.zig",
        "--exempt", "src/test_loop/witness.zig",
        "--exempt", "src/zloop/cli.zig",
        "--exempt", "src/zloop/client.zig",
        "--exempt", "src/zloop/daemon.zig",
    });
    run_static_check.addPassthruArgs();

    const check_static_step = b.step("check-static", "Check Zig sources (-- [--format text|json] [paths...])");
    check_static_step.dependOn(&run_static_check.step);

    const zbox = b.addExecutable(.{
        .name = "zbox",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/sandbox/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(zbox);

    // Reads every source file of a repo, so it is always optimized.
    const placement = b.addExecutable(.{
        .name = "placement",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/placement/cli.zig"),
            .target = target,
            .optimize = .safe,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    b.installArtifact(placement);

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const static_check_cli_tests = b.addTest(.{
        .root_module = static_check.root_module,
    });
    const run_static_check_cli_tests = b.addRunArtifact(static_check_cli_tests);

    const placement_cli_tests = b.addTest(.{ .root_module = placement.root_module });
    const run_placement_cli_tests = b.addRunArtifact(placement_cli_tests);

    // Runs on the build host, and hashes every source file, so it is always
    // optimized.
    const cli = b.addExecutable(.{
        .name = affected_tests_cli_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/affected_tests_cli.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    b.installArtifact(cli);

    // Most of these tests hash the compiler, so they are always optimized too.
    const cli_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/affected_tests_cli.zig"),
            .target = target,
            .optimize = .safe,
        }),
    });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    const test_step = b.step("test", "Run jig unit tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_static_check_cli_tests.step);
    test_step.dependOn(&run_placement_cli_tests.step);
    test_step.dependOn(&run_cli_tests.step);

    // The example is a package of its own, as a project with a contract would be.
    const prove_placement = std.Build.Step.Run.create(b, "prove the example contract");
    prove_placement.addFileArg(.zig_exe);
    prove_placement.addArgs(&.{ "build", "prove" });
    prove_placement.setCwd(b.path("tools/placement_proof"));
    prove_placement.has_side_effects = true;

    const prove_placement_step = b.step("prove-placement", "Prove the example placement contract, and hold jig to it");
    prove_placement_step.dependOn(&prove_placement.step);
    // The same through the command line, which reads the contract at run time.
    const example = "tools/placement_proof/";
    for ([_][]const []const u8{
        &.{"prove"},
        &.{ "render", "--check", example ++ "AGENTS.example.md" },
        &.{ "check", "." },
    }) |args| {
        const run = b.addRunArtifact(placement);
        run.addArgs(&.{ "--config", example ++ "placement.zon" });
        run.addArgs(args);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        prove_placement_step.dependOn(&run.step);
    }

    // Compile the library in a plain `zig build` too, without running tests.
    b.getInstallStep().dependOn(&mod_tests.step);

    _ = fast_check.addCheckStep(b, .{
        .roots = &.{.{ .name = "jig-check", .root_module = mod }},
    });

    const zloop = b.addExecutable(.{
        .name = "zloop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zloop/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(zloop);

    // `zloop` writes `.loop/runner.zig` before it requests this step; kept
    // separate from `check` so standalone `zig build check` needs no runner file.
    const zloop_check = b.addTest(.{
        .root_module = mod,
        .test_runner = .{ .path = b.path(".loop/runner.zig"), .mode = .simple },
    });
    const zloop_check_step = b.step("check-zloop", "Compile the unit tests for `zloop check --step check-zloop`");
    zloop_check_step.dependOn(&zloop_check.step);

    // The CLI is a second root file, which default discovery does not find.
    const affected_options: TestAffectedOptions = .{
        .optimize = optimize,
        .targets = &.{
            .{ .name = "root", .path = "src/root.zig" },
            .{ .name = "affected-tests-cli", .path = "src/affected_tests_cli.zig" },
        },
    };
    _ = affected_tests.addTestAffectedStep(b, cli, affected_options);

    // Fails when `test-affected` no longer covers both suites.
    const check_targets = affected_tests.addTestAffectedRun(b, cli, affected_options);
    check_targets.addArg("--dry-run");
    check_targets.expectStdOutMatch(" root ");
    check_targets.expectStdOutMatch(" affected-tests-cli ");
    test_step.dependOn(&check_targets.step);
}
