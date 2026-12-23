# A build with nothing to do no longer rewrites the stdlib's interface files

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement, with one rejected attempt recorded below
**Sources:** base `45d45801a` (the head of PR #5853); candidate is the commit that adds this report
**Related work:** PR #5851, PR #5853; reports [new worktree builds](../2026-12-23-new-worktree-builds.mlt9AS/REPORT.md), [box module store](../2026-12-23-box-module-store.LJWrTw/REPORT.md)

## Conclusion

`make medaka` in a tree where nothing changed took 11.3 s and 12.2 CPU-seconds. A
trace of the script shows 8.9 s of it in one step: `medaka interface write --stdlib`,
which every build ran last and which checks the whole stdlib to write the `.mdki`,
`.mdke` and `.mdkd` file of each of its 93 modules.

The build now skips that step when it would rewrite what is there: a stamp names the
binary that wrote the files (by digest), the sources that binary was built from and
the number of files, and nothing below `stdlib/` is newer than the stamp. A build
with nothing to do takes **1.6 to 2.8 s and 1.6 to 2.6 CPU-seconds**.

This is the build agents run most: before a test, after a checkout, at the start of
preflight. It does not change a build that compiled something. There the binary is
new, the files name the compiler that wrote them, and the write is taken as before.

## Method and controls

This tree at the base commit, 4 codegen jobs, through the box's build queue, load
about 10. Each row is one `make medaka` under `/usr/bin/time -v`.

- `raw/trace.sh.txt` runs the script under `sh -x` with a wall-clock stamp on every
  traced line; `raw/trace-slow-steps.txt` lists each step of 0.1 s or more.
- `raw/cases.sh.txt` runs the cases of the table in order in one tree, and prints
  digests of two interface files and the number of files after each build.

## Results

| State before the build | Write | Wall | CPU-s |
|---|---|---:|---:|
| nothing changed, before this change | taken | 11.26 | 12.24 |
| nothing changed | skipped | 1.60 to 2.77 | 1.60 to 2.59 |
| nothing changed, after a `medaka run` | skipped | 2.18 | 1.94 |
| `stdlib/list.mdki` deleted | taken | 13.10 | 13.76 |
| one byte appended to `stdlib/list.mdki` | taken | 14.17 | 13.50 |
| the compiler named in `stdlib/core.mdki` edited | taken | 13.22 | 13.06 |
| the stamp removed | taken | 14.21 | 14.39 |

After every row the two files have the digests they started with and there are 279
files.

## Evidence and validation

- `test/diff_compiler_preflight_base.sh` holds 13 cases of the rule over a made-up
  stdlib directory and binary: no stamp, the same state, other sources, a binary
  whose sources moved, another binary, a file deleted, added, rewritten in a nested
  directory, a new file that is not an interface file, an empty stamp, no binary.
  With the comparison of the stamp's line removed from `iface_fresh` two cases fail,
  and with the newer-than-the-stamp test removed two others fail.
- `medaka gate verify`, `test/diff_compiler_ci_shard_coverage.sh` and `make gen-ci`
  (no change) for the new library file.

## Limits and follow-up

- A file's time is compared with the stamp's. A file rewritten in the same clock tick
  as the stamp, a few milliseconds, is not seen as newer. Nothing in a build writes
  below `stdlib/` after the stamp.
- A rewrite that restores a file's old time, as `cp -p` over it does, is not seen.
- The skip is off where only `cksum` is available, since it cannot tell two binaries
  apart.
- CI is unaffected: its binary arrives without the stamp, and it runs `interface
  write` and `interface verify` itself.
- After an edit the write still costs 9 s of a build of about a minute. Narrowing
  what the files depend on to the modules the writer imports was looked at earlier
  and is not sound as it stands: start-up code outside that set can set state the
  typechecker reads.

## Rejected in the same session: string literal escapes

A call-stack profile of the emit put 3.4% of samples in `hex2` and 2.5% in `emitLit`
(`compiler/backend/llvm_emit.mdk`), nearly all inside the collector. `escBytes` builds
a literal's `\HH` escapes by appending each to the rest, which copies a literal of n
bytes about n * n / 2 times over. Replacing it with one concatenation over a table of
the 256 escapes left the output byte-identical and moved the emit of the compiler from
139.27 G to 139.10 G instructions (-0.12%, two runs each, `raw/literal-escapes.txt`).
The samples were collections that those allocations happened to start, not work done
there. Not kept. A function's share of samples taken inside the collector says which
allocation crossed the threshold, and is not a measure of what removing it saves.
