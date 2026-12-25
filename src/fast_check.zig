//! Standardized `zig build check` fast path for build scripts.
//!
//! The step runs semantic analysis over each root and requests no binary, so
//! the build system passes `-fno-emit-bin`: codegen and linking are skipped.
//! Roots are bounded by `MAX_CHECK_ROOTS`.
//!
//! One-shot:  `zig build check`
//! Resident:  `zig build check --watch -fincremental`
//!
//! Incremental state lives in the compiler process on Zig 0.17.1. Without
//! `--watch`, `-Dincremental=true` adds cost and does not speed up later runs.

const std = @import("std");
const Build = std.Build;
const Compile = Build.Step.Compile;

/// Upper bound on compilations attached to one check step.
pub const MAX_CHECK_ROOTS: usize = 64;

/// Upper bound on the byte length of a root name.
pub const MAX_ROOT_NAME_BYTES: usize = 128;

/// One compilation to analyze.
pub const CheckRoot = struct {
    /// Artifact name shown in the build summary.
    name: []const u8,
    /// Module to analyze. It needs a resolved target, and may be shared with
    /// the regular test or executable artifact.
    root_module: *Build.Module,
    /// Test roots also analyze `test` blocks.
    kind: Compile.Kind = .@"test",
};

/// Configuration for `addCheckStep`. Only `roots` is required.
pub const CheckOptions = struct {
    /// Compilations to analyze: at least one, at most `MAX_CHECK_ROOTS`.
    roots: []const CheckRoot,
    /// Name of the top-level step.
    step_name: []const u8 = "check",
    /// Help text of the top-level step.
    description: []const u8 = "Type-check without emitting binaries",
    /// Used when `-Dincremental` is absent. Null defers to the `-fincremental`
    /// flag of `zig build`.
    incremental: ?bool = null,
    /// Used when `-Duse-llvm` is absent. Null defers to the compiler, which
    /// picks the self-hosted backend for x86_64 Linux Debug builds.
    use_llvm: ?bool = null,
    /// Set to true to run codegen and linking as well. This catches backend and
    /// linker failures that semantic analysis cannot see. On Zig 0.17.1 avoid
    /// combining it with incremental compilation for roots that link C archives.
    emit_bin: bool = false,
};

pub const ValidateError = error{
    NoRoots,
    TooManyRoots,
    EmptyName,
    NameTooLong,
};

/// Registers the check step together with the `-Dincremental` and `-Duse-llvm`
/// options. Call at most once per build script: option names are unique.
pub fn addCheckStep(b: *Build, options: CheckOptions) *Build.Step {
    validate(options) catch |err| std.debug.panic("invalid CheckOptions: {t}", .{err});

    const incremental = b.option(
        bool,
        "incremental",
        "Force incremental compilation on or off for the check step",
    ) orelse options.incremental;
    const use_llvm = b.option(
        bool,
        "use-llvm",
        "Force the LLVM (true) or self-hosted (false) backend for the check step",
    ) orelse options.use_llvm;

    const step = b.step(options.step_name, options.description);
    for (options.roots) |root| {
        const compile = Compile.create(b, .{
            .name = root.name,
            .root_module = root.root_module,
            .kind = root.kind,
            .use_llvm = use_llvm,
        });
        compile.incremental = incremental;
        // Requesting the binary path is what makes the build system emit one.
        if (options.emit_bin) _ = compile.getEmittedBin();
        step.dependOn(&compile.step);
    }
    return step;
}

/// Checks the bounds documented on `CheckOptions`.
pub fn validate(options: CheckOptions) ValidateError!void {
    if (options.roots.len == 0) return error.NoRoots;
    if (options.roots.len > MAX_CHECK_ROOTS) return error.TooManyRoots;
    if (options.step_name.len == 0) return error.EmptyName;
    for (options.roots) |root| {
        if (root.name.len == 0) return error.EmptyName;
        if (root.name.len > MAX_ROOT_NAME_BYTES) return error.NameTooLong;
    }
}

fn testRoot(name: []const u8) CheckRoot {
    // `validate` never dereferences the module.
    return .{ .name = name, .root_module = undefined };
}

test "defaults skip emission and defer to the toolchain" {
    const roots = [_]CheckRoot{testRoot("unit")};
    const options: CheckOptions = .{ .roots = &roots };
    try validate(options);
    try std.testing.expectEqualStrings("check", options.step_name);
    try std.testing.expect(!options.emit_bin);
    try std.testing.expectEqual(null, options.incremental);
    try std.testing.expectEqual(null, options.use_llvm);
    try std.testing.expectEqual(Compile.Kind.@"test", roots[0].kind);
}

test "root count is bounded" {
    try std.testing.expectError(error.NoRoots, validate(.{ .roots = &.{} }));
    const roots: [MAX_CHECK_ROOTS + 1]CheckRoot = @splat(testRoot("unit"));
    try validate(.{ .roots = roots[0..MAX_CHECK_ROOTS] });
    try std.testing.expectError(error.TooManyRoots, validate(.{ .roots = &roots }));
}

test "names are non-empty and bounded" {
    const long: [MAX_ROOT_NAME_BYTES + 1]u8 = @splat('a');
    try validate(.{ .roots = &.{testRoot(long[0..MAX_ROOT_NAME_BYTES])} });
    try std.testing.expectError(error.NameTooLong, validate(.{ .roots = &.{testRoot(&long)} }));
    try std.testing.expectError(error.EmptyName, validate(.{ .roots = &.{testRoot("")} }));
    try std.testing.expectError(error.EmptyName, validate(.{
        .roots = &.{testRoot("unit")},
        .step_name = "",
    }));
}

test "addCheckStep is analyzed" {
    _ = &addCheckStep;
}
