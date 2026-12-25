# jig

Command line tools that give people and coding agents fast, trustworthy feedback
on Zig projects. Needs Zig 0.17.1 or newer and nothing else.

| Tool | Does |
|---|---|
| `affected-tests` | runs only the test targets whose inputs changed since their last pass |
| `ztest` | skips test commands that already passed, runs one test, checks tests by mutation |
| `zloop` | answers "does it still compile?" from a resident incremental compiler |
| `static-check` | reports direct I/O, unbounded allocation, unused imports and more |
| `placement` | keeps code where the project wants it, from one contract file |
| `zbox` | builds without network or stray writes, and audits dependencies |

A tool never reports a pass that it cannot vouch for. When in doubt it runs the
tests, or exits with an error.

## Install

    zig build --release=safe

builds all tools into `zig-out/bin/`. To use jig from a build script instead, add
it to `build.zig.zon`:

    zig fetch --save <url or path of jig>

Besides the steps below, `jig.fast_check.addCheckStep` adds a `zig build check`
that only type-checks, for use with `--watch -fincremental`.

## affected-tests

```zig
const jig = @import("jig");

_ = jig.addTestAffected(b, b.dependency("jig", .{}), .{
    .exec = "{zig} build test-{name}",
    .modules = &.{.{ .name = "framing", .path = "packages/wire/framing.zig" }},
    .externals = &.{"build_options"},
});
```

- `zig build test-affected` - test what changed since the last pass
- `zig build test-affected -- --all` - test everything, for CI
- `zig build test-affected -- --help` - all options

A target is skipped when the digest of every file it reaches through `@import`
and `@embedFile` matches its last recorded pass. The digest also covers
`build.zig`, `build.zig.zon`, the compiler, the platform, the optimize mode and
the test command.

The compiler is identified by the contents of the executable that `zig env`
names and by its library directory, not by its version. A pass from stock Zig
never counts for a patched build that reports the same version, or the other way
around, even behind a wrapper script. Edits inside the library directory are not
noticed.

Targets default to `packages/*/root.zig` and `src/root.zig`, and those packages
also resolve named imports (`core-io` matches `core_io`). Map any other named
import with `modules`, or list it in `externals` when `build.zig` or
`build.zig.zon` already covers it. A target that reaches an unmapped name always
runs. Files that tests open at run time and C headers are not tracked unless
they are passed as `modules` or `inputs`.

## ztest

- `ztest cached [--input <path>]... [--output <path>]... [--force] -- <test-cmd...>` -
  run a test command, or skip it when it already passed with the same inputs
- `ztest list --runner <test-binary>` - list tests with their indexes
- `ztest run-one --index <n> --runner <test-binary>` - run one test without
  recompiling and print a compact record if it fails
- `ztest witness --range <file:start-end> --cmd <test-cmd>` - mutate the given
  lines one change at a time and report mutants the tests miss; use
  `--diff <file|->` for a unified diff, run from the directory it is relative to

`<test-binary>` is any compiled Zig test, such as the output of
`zig test --test-no-exec -femit-bin=<path> <file>`. `witness` edits files in
place and restores them, including on Ctrl-C; only a forced kill can leave a
mutation behind.

`cached` hashes every file in the project (the closest directory with a
`build.zig`), path dependencies, the command line, the environment, and the
identity of the executable and of the compiler behind `zig`. Only a pass during
which no input was touched is recorded, in `.jig-cache/`. A skipped command
produces no output files. Pass files that a test reads from elsewhere with
`--input`, and project files that the command writes with `--output`. A command
or `build.zig` that names an existing path in `.zig-cache/` or `zig-out/` is not
cached until that path is declared either way. System
libraries, the network, and edits inside the compiler's own `lib` directory are
not tracked.

## zloop

`zloop check` returns a verdict on the current sources, usually in well under a
second. Exit codes: `0` pass, `1` fail, `125` unsettled (no trustworthy answer,
never a pass).

Give the project a `check` step whose compile steps use the generated runner:

```zig
const check = b.addTest(.{
    .root_module = mod,
    .test_runner = .{ .path = b.path(".loop/runner.zig"), .mode = .simple },
});
b.step("check", "Compile check for zloop").dependOn(&check.step);
```

- `zloop check [--step <name>] [--target <triple>] [-D...] [--format compact|json] [--session <id>]`
- `zloop hook-post-edit` - same check, worded for editor and agent hooks
- `zloop show <id>` - full diagnostics behind one cause of the last failure
- `zloop log on|off`, `zloop doctor` - local command log and its analyzer
- `zloop stop` - stop the daemon, which also exits after 15 idle minutes

Keep the step compile-only: a step that also runs programs needs a plain
`zig build` on every pass. State lives in `.loop/`, which ignores itself in git.
Resident checks need Linux; elsewhere `zloop` falls back to a plain `zig build`.

Optional compiler flags, such as `--error-format=json-compact`, are probed at
run time. A compiler without them works the same through its text diagnostics.

## static-check

- `static-check [--format text|json] [--exempt PATH]... [PATH]...` - check Zig
  sources (default `src/`); exits `1` on any finding of error severity

Rules, exemptions, and limits are documented at the top of
`src/static_check.zig`, which is also usable as the library `jig.static_check`.

## placement

The project writes its rules into a `placement.zon`. The text that people and
agents read, and the scanner that enforces it, both come from that file. Nothing
is built in: which APIs, languages, file types and packages are banned, and what
to use instead, is up to the project.
[`tools/placement_proof/placement.zon`](tools/placement_proof/placement.zon) is a
complete example to copy from, and `src/placement/contract.zig` documents every
field.

```zig
.{
    .rules = .{
        .{
            .id = "http.client",
            .need = "An HTTP client",
            .owner = "my-http",
            .use = .{.{ .module = "my_http", .path = "client.request" }},
            .bans = .{.{ .zig_path = "std.http.Client" }},
            .planted = .{.{ .path = "src/a.zig", .text = "const C = @import(\"std\").http.Client;" }},
            .lookalike = .{.{ .path = "src/a.zig", .text = "const s = @import(\"std\").http.Status.ok;" }},
        },
    },
    .packages = .{.{ .name = "my-http", .owns = "Everything that talks HTTP" }},
}
```

| Ban | Finds |
|---|---|
| `.zig_path = "std.http.Client"` | a std path and all below it, through aliases |
| `.embedded = .{ .language, .marks }` | another language inside Zig strings, by phrases that give it away |
| `.extension = ".js"` | files by the end of their name |
| `.call = .{ .language, .name }` | reads and calls of a member such as `legacy.connect`, in `.zig` or `.luau` code |
| `.assign = .{ .language, .name }` | a value given to a member, such as a callback |
| `.vendored_package = "my_http"` | a copy of a package below the root of the repo |

- `placement prove` - prove every rule
- `placement check <dir>` - find misplaced code in a repo; files that git
  ignores are left out
- `placement render <full|public>` - write the block for an `AGENTS.md`
- `placement render --check <file>` - exit `1` when the block in a file is not
  current, or when a public file holds a private name
- `placement brief <repo>` - write the header for a launch prompt

`placement --config <file> ..` names a contract elsewhere, so that many repos can
share one.

A rule counts only when it is proved: every ban must catch a planted mistake,
and code that only looks like the mistake must pass. Every command proves the
contract first and exits `2` when that fails. The compiler can also check that
the recommended names exist:

```zig
const placement = @import("jig").placement;
const config: placement.contract.Config = @import("placement.zon");

test "the contract recommends what exists" {
    _ = comptime placement.prove.resolveNames(config, struct {
        pub const std = @import("std");
        pub const my_http = @import("my_http");
    });
}
```

Rules, packages and notes are public unless they say `.visibility = .private`.
The public text leaves private ones out, and a contract whose public text would
still leak a private name is not proved. The contract itself holds those names,
so keep it out of public repos and pass it with `--config`.

A repo lists the violations it still has in `placement.allow.zon`:

    .{
        .allow = .{
            .{ .rule = "http.client", .path = "src/http.zig", .count = 4, .reason = "waits for HTTPS in one call" },
        },
    }

The count is exact, so it can only shrink. The scanner follows std aliases within
one file. It does not see a banned name that another file hands on, a name built
at run time, a member behind an alias, or a copied package without its
`build.zig.zon`.

## zbox

Runs builds inside `bwrap`, with no network and only the project and a private
cache writable:

- `zbox build [--policy deps.policy.zon] [--cache-dir <dir>] -- <zig build args...>`
- `zbox audit-deps [--policy deps.policy.zon] <dep-dir...>`
- `zbox check-policy <deps.policy.zon>`

There is no unsandboxed fallback: without a working `bwrap`, `zbox build` exits
`125`. Dependencies get no extra permissions unless `deps.policy.zon` lists
their exact package hash, as printed by `zbox audit-deps`:

    .{
        .version = 1,
        .packages = .{
            .{ .hash = "<full package hash>", .native = true, .std = .{"Io"} },
        },
    }

## Developing jig

- `zig build test` - unit tests
- `zig build check-static` - hold jig to its own static checks
- `zig build prove-placement` - prove the example contract, and hold jig to it
- `zig build check --watch -fincremental` - keep the compiler resident between edits
- `zloop check --step check-zloop` - the same through `zloop`

## License

MIT, see [LICENSE](LICENSE).
