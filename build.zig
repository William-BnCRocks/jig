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

const non_zig_cli_name = "non-zig";

pub const NonZigOptions = struct {
    step_name: []const u8 = "check-non-zig",
    /// Replaces the default list of banned extensions when it is not empty.
    extensions: []const []const u8 = &.{},
    /// Names or paths of directories to leave out, besides tool state.
    excluded: []const []const u8 = &.{},
    /// Path of the list from the build root. Null reads `non_zig_allow.zon` if it exists.
    allow_file: ?[]const u8 = null,
    allow_stale: bool = false,
};

/// Adds a `check-non-zig` step to a project that depends on jig. It fails for
/// files of other languages that `non_zig_allow.zon` does not list.
/// `jig` is `b.dependency("jig", .{})`.
pub fn addNonZigCheck(b: *std.Build, jig: *std.Build.Dependency, options: NonZigOptions) *std.Build.Step.Run {
    return addNonZigStep(b, jig.artifact(non_zig_cli_name), options);
}

fn addNonZigStep(b: *std.Build, cli: *std.Build.Step.Compile, options: NonZigOptions) *std.Build.Step.Run {
    const run = b.addRunArtifact(cli);
    run.setCwd(b.path("."));
    // It reads the whole tree, which the build system does not track.
    run.has_side_effects = true;
    run.addArg("--summary");
    for (options.extensions) |extension| run.addArgs(&.{ "--ext", extension });
    for (options.excluded) |dir| run.addArgs(&.{ "--exclude", dir });
    if (options.allow_file) |path| run.addArgs(&.{ "--allow-file", path });
    if (options.allow_stale) run.addArg("--allow-stale");
    b.step(options.step_name, "Check that every file of another language is listed with a reason").dependOn(&run.step);
    return run;
}

/// Re-exported so dependents can call `@import("jig").fast_check` from
/// their own build script.
pub const fast_check = @import("src/fast_check.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os = target.result.os.tag;
    // `ztest`, `zloop`, `zbox` and the full library tests need POSIX and do not
    // compile for Windows. The other tools do.
    const has_posix = os != .windows;

    const mod = b.addModule("jig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The script engine behind `jig exec` and `jig mcp`.
    const turret = b.dependency("turret", .{ .target = target, .optimize = optimize }).module("turret");
    mod.addImport("turret", turret);

    const ztest = b.addExecutable(.{
        .name = "ztest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_loop/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (has_posix) b.installArtifact(ztest);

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
        "--exempt", "src/non_zig/cli.zig",
        "--exempt", "src/non_zig/repo.zig",
        "--exempt", "src/placement/cli.zig",
        "--exempt", "src/placement/repo.zig",
        "--exempt", "src/affected_tests_cli.zig",
        "--exempt", "src/codemode/checks.zig",
        "--exempt", "src/codemode/cli.zig",
        "--exempt", "src/sandbox/cli.zig",
        "--exempt", "src/sandbox/runner.zig",
        "--exempt", "src/test_loop/cli.zig",
        "--exempt", "src/test_loop/compiler.zig",
        "--exempt", "src/test_loop/runner.zig",
        "--exempt", "src/test_loop/witness.zig",
        "--exempt", "src/zloop/cli.zig",
        "--exempt", "src/zloop/client.zig",
        "--exempt", "src/zloop/daemon.zig",
        "--exempt", "src/wrap/cli.zig",
        "--exempt", "src/wrap/e2e_test.zig",
        "--exempt", "src/wrap/locate.zig",
        "--exempt", "src/wrap/placement_check.zig",
        "--exempt", "src/wrap/run.zig",
        "--exempt", "src/wrap/signals.zig",
    });
    // `jig wrap` takes the place of `zig`, so it has no options of its own.
    run_static_check.addArgs(&.{
        "--allow-env", "JIG_REAL_ZIG",
        "--allow-env", "JIG_WRAP_CHAIN",
        "--allow-env", "JIG_WRAP_CONFIG",
        "--allow-env", "JIG_WRAP_QUIET",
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
    if (has_posix) b.installArtifact(zbox);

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

    // Runs on the build host, also when the project is built for another one.
    const non_zig = b.addExecutable(.{
        .name = non_zig_cli_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/non_zig/cli.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    b.installArtifact(non_zig);
    const run_non_zig = addNonZigStep(b, non_zig, .{});

    // Runs around every compiler command, so it is always optimized.
    const jig = b.addExecutable(.{
        .name = "jig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wrap/cli.zig"),
            .target = target,
            .optimize = .safe,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    b.installArtifact(jig);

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

    const non_zig_cli_tests = b.addTest(.{ .root_module = non_zig.root_module });
    const run_non_zig_cli_tests = b.addRunArtifact(non_zig_cli_tests);

    const jig_cli_tests = b.addTest(.{ .root_module = jig.root_module });
    const run_jig_cli_tests = b.addRunArtifact(jig_cli_tests);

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

    // These run the built `jig` around the compiler of this build.
    const wrap_paths = b.addOptions();
    wrap_paths.addOptionPath("jig", jig.getEmittedBin());
    wrap_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    const wrap_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wrap/e2e_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    wrap_tests.root_module.addOptions("paths", wrap_paths);
    wrap_tests.root_module.addAnonymousImport("placement_fixture", .{ .root_source_file = b.path("src/placement/fixture.zon") });
    const run_wrap_tests = b.addRunArtifact(wrap_tests);
    run_wrap_tests.setCwd(b.path("."));

    const wrap_test_step = b.step("test-wrap", "Run only the tests of `jig wrap` around the real compiler");
    wrap_test_step.dependOn(&run_jig_cli_tests.step);
    wrap_test_step.dependOn(&run_wrap_tests.step);

    // These run the built `jig` and `affected-tests` on small projects.
    const codemode_paths = b.addOptions();
    codemode_paths.addOptionPath("jig", jig.getEmittedBin());
    codemode_paths.addOptionPath("affected_tests", cli.getEmittedBin());
    codemode_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    const codemode_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/codemode/e2e_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    codemode_tests.root_module.addOptions("paths", codemode_paths);
    const run_codemode_tests = b.addRunArtifact(codemode_tests);
    run_codemode_tests.setCwd(b.path("."));

    const codemode_eval = b.addExecutable(.{
        .name = "codemode-eval",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/codemode_eval/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "jig", .module = mod }},
        }),
    });
    const run_codemode_eval = b.addRunArtifact(codemode_eval);
    run_codemode_eval.setCwd(b.path("."));
    run_codemode_eval.has_side_effects = true;
    b.step("eval-codemode", "Measure what one script saves over single calls").dependOn(&run_codemode_eval.step);

    const codemode_test_step = b.step("test-codemode", "Run only the tests of `jig exec` and `jig mcp` as programs");
    codemode_test_step.dependOn(&run_codemode_tests.step);
    codemode_test_step.dependOn(&run_codemode_eval.step);

    const prove_hints = b.addRunArtifact(jig);
    prove_hints.addArgs(&.{ "wrap", "--prove" });
    prove_hints.setEnvironmentVariable("JIG_REAL_ZIG", b.graph.zig_exe);
    prove_hints.setCwd(b.path("."));
    prove_hints.has_side_effects = true;
    const prove_hints_step = b.step("prove-hints", "Prove every built-in hint of `jig wrap` with the compiler");
    prove_hints_step.dependOn(&prove_hints.step);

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
    test_step.dependOn(&run_non_zig_cli_tests.step);
    test_step.dependOn(&run_non_zig.step);
    test_step.dependOn(wrap_test_step);
    test_step.dependOn(codemode_test_step);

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
    if (has_posix) b.getInstallStep().dependOn(&mod_tests.step);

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
    if (has_posix) b.installArtifact(zloop);

    // `zloop` writes `.loop/runner.zig` before it requests this step; kept
    // separate from `check` so standalone `zig build check` needs no runner file.
    const zloop_check = b.addTest(.{
        .root_module = mod,
        .test_runner = .{ .path = b.path(".loop/runner.zig"), .mode = .simple },
    });
    const zloop_check_step = b.step("check-zloop", "Compile the unit tests for `zloop check --step check-zloop`");
    zloop_check_step.dependOn(&zloop_check.step);

    b.step("test-root", "Run only the tests of the library").dependOn(&run_mod_tests.step);
    b.step("test-affected-tests-cli", "Run only the tests of `affected-tests`").dependOn(&run_cli_tests.step);

    // The CLI is a second root file, which default discovery does not find.
    const affected_options: TestAffectedOptions = .{
        .optimize = optimize,
        // Only the build script knows where `turret` is.
        .exec = "{zig} build test-{name} -Doptimize={optimize}",
        .externals = &.{"turret"},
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

    // On Linux, `test` runs these with the rest of the library.
    const portable_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/portable_tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "turret", .module = turret }},
        }),
    });
    const run_portable_tests = b.addRunArtifact(portable_tests);

    const portable_test_step = b.step("test-portable", "Run the unit tests that do not need Linux");
    portable_test_step.dependOn(&run_static_check_cli_tests.step);
    portable_test_step.dependOn(&run_placement_cli_tests.step);
    portable_test_step.dependOn(&run_cli_tests.step);
    portable_test_step.dependOn(&run_jig_cli_tests.step);
    portable_test_step.dependOn(&run_non_zig_cli_tests.step);
    portable_test_step.dependOn(&run_portable_tests.step);
    portable_test_step.dependOn(codemode_test_step);

    // A package of its own, which uses jig the way a dependent project does.
    const consumer_smoke = std.Build.Step.Run.create(b, "build the example consumer");
    consumer_smoke.addFileArg(.zig_exe);
    consumer_smoke.addArgs(&.{ "build", "check", "test-affected", "--", "--all" });
    consumer_smoke.setCwd(b.path("examples/consumer_smoke"));
    consumer_smoke.has_side_effects = true;
    const consumer_smoke_step = b.step("test-consumer", "Build the example project that depends on jig");
    consumer_smoke_step.dependOn(&consumer_smoke.step);

    const audit_step = b.step("audit", "Run every check of jig that this platform supports");
    audit_step.dependOn(check_static_step);
    audit_step.dependOn(&run_non_zig.step);
    audit_step.dependOn(prove_hints_step);
    audit_step.dependOn(prove_placement_step);
    audit_step.dependOn(consumer_smoke_step);
    if (os == .linux) {
        audit_step.dependOn(test_step);
        audit_step.dependOn(wrap_test_step);
    } else {
        audit_step.dependOn(portable_test_step);
    }
}
