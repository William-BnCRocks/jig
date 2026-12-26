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
| `jig wrap` | runs `zig`, and says next to its errors what to write instead |
| `jig lane` | runs a command in a workspace of its own, and leaves a receipt |
| `non-zig` | fails for files of other languages that the repo does not list with a reason |

A tool never reports a pass that it cannot vouch for. When in doubt it runs the
tests, or exits with an error.

## Install

    zig build --release=safe

builds all tools into `zig-out/bin/`. To use jig from a build script instead, add
it to `build.zig.zon`:

    zig fetch --save https://github.com/William-BnCRocks/jig/archive/refs/tags/v0.1.0.tar.gz

Besides the steps below, `jig.fast_check.addCheckStep` adds a `zig build check`
that only type-checks, for use with `--watch -fincremental`.
[`examples/consumer_smoke`](examples/consumer_smoke/build.zig) is a small project
that uses both.

## Platform support

All tools need Zig `0.17.1` or newer.

| Tool | Linux | macOS | Windows |
|---|---|---|---|
| `affected-tests`, `static-check`, `placement`, `non-zig`, `jig wrap`, `jig lane` | yes | yes | yes |
| `ztest` | yes | yes | no |
| `zloop` | yes | without resident checks | no |
| `zbox build` | needs `bwrap` | no, exits `125` | no |
| `zbox audit-deps`, `zbox check-policy` | yes | yes | no |

`zloop` uses POSIX sockets, and `ztest` uses POSIX process control. On Windows,
`zig build` leaves out `ztest`, `zloop` and `zbox`. The full test suite runs on
Linux only.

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
- `zloop hook-post-edit` - same check, worded for editor and agent hooks; anything
  but a pass goes to stderr
- `--hook-exit-2`, for both - exit `2` on stderr for everything but a pass
- `zloop show <id>` - full diagnostics behind one cause of the last failure
- `zloop log on|off`, `zloop doctor` - local command log and its analyzer
- `zloop stop` - stop the daemon, which also exits after 15 idle minutes

Many agent hook runners show the output of a hook to the agent only when it exits
with `2`, and take `1` for a hook that is itself broken. Register such a hook as

    zloop hook-post-edit --hook-exit-2

`placement --hook-exit-2 check .` does the same for the placement rules.

Keep the step compile-only: a step that also runs programs needs a plain
`zig build` on every pass. State lives in `.loop/`, which ignores itself in git.
Resident checks need Linux; elsewhere `zloop` falls back to a plain `zig build`.

Optional compiler flags, such as `--error-format=json-compact`, are probed at
run time. A compiler without them works the same through its text diagnostics.

## static-check

- `static-check [--format text|json] [--exempt PATH]... [--allow-env NAME]... [PATH]...` -
  check Zig sources (default `src/`); exits `1` on any finding of error severity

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
share one. With `--hook-exit-2`, a failed check exits `2` instead of `1` and is
reported on stderr, see [zloop](#zloop).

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

## jig wrap

Everyone who writes Zig runs `zig` and reads what it prints, so that is where a
hint is seen. `jig wrap` runs the real `zig` and leaves its exit code, stdout and
stderr as they are. When a command fails, it adds up to five lines to the end of
stderr:

    src/main.zig:4:13: error: root source file struct 'std' has no member named 'io'
    ...
    jig hint: src/main.zig:4:13: std.io.getStdOut() is gone: `var w = std.Io.File.stdout().writer(io, &buffer);`, ...

- `jig wrap [--config <file>] -- <zig args...>` - run one command
- `ln -s <path of jig> <dir>/zig` - stand in for `zig`, with `<dir>` early in
  `PATH`; the next `zig` in `PATH` that is not `jig` is the real one
- `jig wrap [--config <file>] --prove` - compile the examples of every hint

| Variable | Does |
|---|---|
| `JIG_REAL_ZIG` | names the real `zig` instead of searching `PATH` |
| `JIG_WRAP_CONFIG` | same as `--config`, for the stand-in |
| `JIG_WRAP_QUIET=1` | turns the hints off |

The built-in hints map names that the standard library had before Zig 0.17.1 to
the current ones. Each comes with code that fails with exactly that error and
code that compiles, both proved with the real compiler. Add your own, which are
tried first:

```zig
.{
    .hints = .{
        .{
            .id = "log.scope",
            .any = .{"has no member named 'debugLog'"},
            .near = .{"src/log.zig"},
            .say = "use log.scoped(.name).debug(...)",
        },
    },
    .placement = "placement.zon",
}
```

`any` lists phrases of the message, of which one must occur. All phrases in `near`
must occur in the whole error with its excerpt and notes. `.defaults = false`
drops the built-in hints. `src/wrap/hints.zig` documents every field.

With a [placement](#placement) contract, files that the compiler names or that git
sees as changed are also checked against it. After `zig build` and `zig test` that
happens even when they pass. The contract is the closest `placement.zon` in or
above the working directory, up to the top of the repo, or the one that the config
names. A command that passes in a repo without misplaced code gets no extra line.

These are left alone entirely: commands that compile nothing, `--watch`,
`--webui`, `--fuzz`, `--listen`, `--error-format=json*`, a `zig` started by
another watched one, and the stand-in on a terminal, which would lose its
progress display. Hints take 500 ms at most, and a few milliseconds usually. A
broken config costs a line, never the command.

Stderr of a watched command passes through a pipe. When it goes to the same file
as stdout, lines of the two can change places. `zloop` and `zbox` pass over the
stand-in and need the real `zig` in `PATH`.

## jig lane

Runs one command in a workspace of its own, with its own temp directory and `PATH`,
and leaves a receipt. For work that must not touch the checkout, and for commands
that should see only some files.

- `jig lane run [--profile P] [--config F] [--root DIR] [--name N] [workspace] -- <cmd...>`
- `jig lane list` - name, state, mode, profile and workspace of each lane
- `jig lane remove <name> [--force]` - refuses while the lane runs, and without
  `--force` when changes, or commits that no other branch, tag or remote has, would
  be lost. Files that git ignores do not count, because most are build output
- `jig lane reveal --key <file>` - print which staged file is which

| Mode | Option | Workspace |
|---|---|---|
| `.git_worktree` | `--base REF` | a new worktree on the branch `lane/<name>`, from `HEAD` or `REF` |
| `.in_place` | `--in-place DIR` | a directory that exists, for a caller with a sandbox of its own |
| `.staged_files` | `--stage FILE...`, `--pair A B...` | copies of these files, in a directory that no git repository holds |

Profiles come from the closest `jig.zon` in or above the working directory, up to
the top of the repo. Without one, `jig lane run -- <cmd...>` makes a worktree:

```zig
.{
    .lane = .{
        .default = "work",
        .profiles = .{
            .{
                .name = "work",
                .mode = .git_worktree,
                .base = "origin/main",
                .env = .{.{ .name = "CI", .value = "1" }},
                .unset = .{"DISPLAY"},
                .shims = .{
                    .{ .name = "zig", .action = .wrap_zig },
                    .{ .name = "npm", .action = .{ .deny = .{ .message = "use zig build" } } },
                    .{ .name = "cc", .action = .{ .exec = .{ .argv = .{ "zig", "cc" } } } },
                },
                .before = .{.{ .argv = .{ "zig", "build", "--fetch" } }},
                .after = .{.{ .argv = .{ "git", "status", "--short" } }},
            },
            .{
                .name = "blind",
                .mode = .staged_files,
                .neutral_names = true,
                .shuffle_pairs = true,
            },
        },
    },
}
```

- **Directories.** Lanes are kept in `.jig-lanes/<repo>` next to the main checkout,
  or in `.root` or `--root`, and never inside of a git repository. `TMPDIR`, `TEMP`
  and `TMP` name a directory in the lane. That is next to the workspace, except with
  `.in_place`, where the two can be on different file systems.
- **Shims** come first in `PATH`. `.wrap_zig` is [`jig wrap`](#jig-wrap), `.deny`
  prints its message and exits `126`, and `.exec` runs another program with the
  arguments added. Each is a copy of `jig`, so they work on Windows too. A program
  that is started by its full path is not caught.
- **Hooks** are a program and its arguments, never a line for a shell. They run in
  the workspace. When one in `.before` fails, the command does not start. Those in
  `.after` always run. Their output goes to stderr.
- **Exit code** is the one of the command. `125` means that the lane could not be
  made or that a hook failed.
- **Staged files** keep their path below the working directory. With
  `.neutral_names`, they are called `file-01.zig` and `pair-01/A.zig`, and with
  `.shuffle_pairs`, the system's random numbers decide which file of a pair is A.
  All have the same date. Links are refused, also as a directory in the path. The
  key that tells them apart is outside of the lane, in `.keys` of the lanes
  directory. It has a digest of each, by which `remove` notices a changed file.

`receipt.json` in the lane has the profile, the base and head commit, whether
there were changes left, how the command and each hook ended, and how often each
shim was started. Of variables it has the names, and of commands the program and
the number of arguments, never a value or an argument.

A lane keeps things apart, and is no sandbox: the command has your permissions, and
could look for the key. Git 2.31 or newer is needed.

## non-zig

Keeps a repo in Zig. A file of another language fails the check unless
`non_zig_allow.zon` lists it with a reason:

```zig
.{
    .max_legacy_remove = 1,
    .entries = .{
        .{ .path = "web/loader.js", .reason = "a browser starts WebAssembly only from JavaScript" },
        .{ .path = "tools/bake.py", .category = .legacy_remove, .reason = "waits for the port" },
        .{ .path = "src/page.zig", .embeds = .javascript, .reason = "asks the page where a button is" },
    },
}
```

- `non-zig [DIR]` - exit `1` for an unlisted file, a listed file that is gone, a
  path listed twice, or an empty reason
- `--summary` - count the listed files by category, to watch `legacy_remove` fall
- `--ext .EXT`, repeatable - ban these extensions instead of `.py`, `.js`, `.mjs`,
  `.cjs`, `.ts`, `.html`, `.htm`, `.css`, `.sh`, `.bat`, `.ps1`, `.pl` and `.rb`
- `--exclude DIR`, repeatable - leave out directories of this name, or at this path
  when it contains a `/`; `.git`, `.zig-cache`, `zig-out`, `zig-pkg`, `.jig-cache`
  and `.loop` always are
- `--allow-file PATH`, `--allow-stale` - another list, and no failure for listed
  files that are gone

With `.max_legacy_remove = N` next to `.entries`, the check also fails unless
exactly `N` entries are `legacy_remove`. One more is a new file that should be
Zig. One less asks for the lower number, so that nothing takes the free place.
Listed files that are gone count too, with `--allow-stale` as well.

- `--base-list PATH` - the list of the branch that a change goes to; exit `1` when
  the number is higher than there, or gone. In CI:

      git show origin/main:non_zig_allow.zon > base.zon
      non-zig --base-list base.zon

- `--max-legacy-remove N` - use this number instead of the one in the list

`NonZigOptions` has both as `base_list` and `max_legacy_remove`.

A category is `platform_shim`, `legacy_remove`, `embedded_shim` or `fixture`.
Without one, an entry with `.embeds` counts as `embedded_shim` and any other as
`platform_shim`. The check goes by file names: it does not look for other languages
inside Zig files, which [placement](#placement) can do, and it does not read
`.gitignore`.

In `build.zig`, this adds a `check-non-zig` step:

```zig
_ = jig.addNonZigCheck(b, b.dependency("jig", .{}), .{ .excluded = &.{"vendor"} });
```

As a library it is `jig.non_zig.check.check` for lists of paths, and
`jig.non_zig.repo.checkRepo` for a directory.

## Developing jig

- `zig build audit` - run the tests, the static checks, the proofs and the
  example project; macOS and Windows run `test-portable` in place of `test`
- `zig build test` - unit tests
- `zig build test-portable` - only the unit tests that do not need Linux
- `zig build test-consumer` - build the example project that depends on jig
- `zig build test-wrap` - only the tests of `jig wrap` around the real compiler
- `zig build test-lane` - only the tests of `jig lane` in real git repositories
- `zig build check-non-zig` - hold jig to Zig
- `zig build prove-hints` - prove every built-in hint with the real compiler
- `zig build check-static` - hold jig to its own static checks
- `zig build prove-placement` - prove the example contract, and hold jig to it
- `zig build check --watch -fincremental` - keep the compiler resident between edits
- `zloop check --step check-zloop` - the same through `zloop`

`git config core.hooksPath .githooks` turns on the hooks, which check each commit
and run the audit before each push.

## Security

See [SECURITY.md](SECURITY.md) for how to report a vulnerability.

## License

MIT, see [LICENSE](LICENSE).
