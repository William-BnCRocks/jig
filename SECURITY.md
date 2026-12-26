# Security policy

## Supported versions

| Version | Supported |
|---|---|
| `0.1.0` | yes |
| `main` | yes |

Fixes land on `main` and go into the next release.

## Report a vulnerability

Report it privately through
[GitHub Private Vulnerability Reporting](https://github.com/William-BnCRocks/jig/security/advisories/new).
Do not open a public issue.

Include the version or commit, the platform, the output of `zig version`, and the
smallest project or command that shows the problem.

- Within 48 hours: we confirm that we got the report.
- Within 7 days: we tell you whether we accept it, how severe it is, and what
  happens next.

Please keep the details private until a fix is out.

## In scope

- **`zbox` confinement.** A build that reaches the network, or writes outside the
  project and the private cache. A build that changes the files `zbox` protects,
  such as `build.zig` or `.git`. Any case where `zbox build` runs the build
  without a working `bwrap` instead of exiting with `125`.
- **Dependency policy.** A package that gets permissions which `deps.policy.zon`
  does not grant to its exact hash, or a wrong hash from `zbox audit-deps`.
- **Scanners.** Code that `static-check`, `placement` or `zbox audit-deps`
  accepts although their documented rules forbid it. A crash or a hang on
  hostile source files.
- **`zloop` socket.** Another user who can reach the Unix socket in `.loop/`,
  which is meant for its owner only (directory mode `0700`, socket mode `0600`).
  A request that makes the daemon run something other than the requested check.
- **`jig wrap` subprocesses.** Starting a program other than the `zig` that
  `JIG_REAL_ZIG` or `PATH` selects, changing its arguments, or reporting success
  for a command that failed.
- **`jig lane` files.** A receipt that holds the value of a variable or an argument
  of a command, a staged link, a key below the lane, or `jig lane remove` deleting
  something that is not part of the lane.

## Out of scope

- The limits that the README and the source files of the scanners document. The
  scanners read syntax only. They support a review and do not replace it.
- Vulnerabilities in the kernel, `bwrap` or Zig itself. Report those upstream.
- Plain `zig build`, `ztest`, `affected-tests`, `zloop`, `jig wrap` and `jig lane` on code you
  do not trust. They run it with your permissions. Only `zbox build` confines it.
- Attackers who already control your account, your `PATH` or your environment.
