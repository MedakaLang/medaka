# The compiler's ThinLTO link imports only hot runtime functions

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement, with a measured cost
**Sources:** base `2d1a57fac64f` (`main` after PR #5831); candidate is the commit that adds this report
**Related work:** PR #5831 (one-stage build); earlier report [compiler build time](../2026-12-22-build-speed.jWHS1Q/REPORT.md)

## Conclusion

`test/build_native_medaka.sh` now links `./medaka` and `./medaka_emitter` with lld's
cross-module import limit at zero, and compiles the C runtime with six of its functions
marked `always_inline` (`__mdk_apply`, `mdk_string_eq`, `mdk_string_compare_raw`,
`mdk_string_append_n`, `mdk_list_append`, `mdk_cons`), which lld imports whatever the limit.
A partition's ThinLTO cache entry then depends on its own text and the runtime's, and no
longer on every module it used to import a function from.

On this box, at 4 codegen jobs and a load of 4 to 12, a rebuild after an edit to a module
many others import (`compiler/support/util.mdk`) falls from 247 to 130 CPU-seconds and from
2:00 to 1:31; after an edit inside the typechecker from 130 to 100 CPU-seconds; a link with
empty caches from 477 to 370 CPU-seconds. The price is an emitter that executes 4.2% more
instructions on the compiler's own graph (about 2 CPU-seconds of every one-stage build),
because small Medaka functions are no longer inlined across modules by LLVM. `medaka check`
of the compiler is unchanged (+0.1%). The binary is 2.3 MB smaller.

`MEDAKA_LTO_IMPORT=full` restores lld's default. macOS keeps the default, since the flag's
spelling for Apple's `ld` is untested. `medaka build` of a user program is not affected: it
does not go through this script and never defines `MDK_LTO_IMPORT_HOT`.

## Method and controls

One tree, two arms selected by `MEDAKA_LTO_IMPORT` (`full`, `hot`), each with a private
`MEDAKA_SCRATCH` (its own ThinLTO and partition caches, empty at the start) and
`MEDAKA_BUILD_CACHE_DIR=` (no whole-binary cache). Debian clang 21.1.8, lld from the same
release, `MEDAKA_CODEGEN_JOBS=4`. The box is shared; the load average at the end of each
build is in the raw files.

Each arm ran [`raw/series.sh.txt`](raw/series.sh.txt): a two-stage build (which also pins
that arm's binary as the builder of its one-stage builds), then one-stage builds after no
change, a one-line body edit of `compiler/tools/mcp.mdk` (a leaf), of
`compiler/types/tc_unify.mdk` (inside the typechecker's closure) and of
`compiler/support/util.mdk` (imported by most of the compiler), each edit reverted before the
next, then a build of the restored tree. Build figures are `/usr/bin/time -v` wall time and
user + system CPU-seconds of the whole `test/build_native_medaka.sh` run, one run each.

Compiler speed is `perf stat -e instructions:u` with `GC_MARKERS=1`, two runs each, of
`medaka check compiler/driver/medaka_cli.mdk` and of the CLI graph's emit
(`MEDAKA_EMITTER_MODE=1 MEDAKA_CORE_LINT=0`), with the binary each arm built.

The first arm's two-stage build also rebuilt the emitter (the runtime had changed), so the
cold figures below come from a second pair of runs ([`raw/cold.sh.txt`](raw/cold.sh.txt))
in which both arms skip stage A and link the CLI from empty caches.

## Results

| Workload | Metric and unit | `full` | `hot` | Change |
|---|---|---:|---:|---:|
| Link `./medaka` from empty caches (stage B) | wall / CPU-s | 2:41 / 477 | 2:08 / 370 | −22% CPU |
| Rebuild, no change | wall / CPU-s | 0:59 / 76 | 1:08 / 85 | +9 CPU-s (see below) |
| Rebuild, leaf edit | wall / CPU-s | 1:06 / 84 | 1:09 / 86 | +2 CPU-s |
| Rebuild, typechecker edit | wall / CPU-s | 1:33 / 130 | 1:24 / 100 | −23% CPU |
| Rebuild, hub edit | wall / CPU-s | 2:00 / 247 | 1:31 / 130 | −47% CPU |
| Rebuild, tree restored | wall / CPU-s | 1:31 / 107 | 1:22 / 98 | −9 CPU-s |
| ThinLTO link step, hub edit | wall s | 41 | 13 | −68% |
| ThinLTO link step, typechecker edit | wall s | 11 | 6 | |
| `check` of the CLI graph | G instructions | 67.25 | 67.32 | +0.1% |
| Emit of the CLI graph | G instructions | 152.76 | 159.20 | +4.2% |
| `./medaka` size | bytes | 29,275,288 | 26,982,984 | −7.8% |

The no-change and restored builds bracket the noise of one CPU-second reading at this load:
the two rows disagree in sign and differ by about 9 CPU-seconds, while the emitter's extra
instructions account for about 2. The instruction counts are the reliable measure of the
cost; the hub and typechecker rows are well outside that noise.

Every build in both arms was followed by `medaka run` and `medaka build` of a three-line
program, each printing `[2, 3, 4]`. The two arms' binaries wrote byte-identical output for
the `check` and for the emit (the `out=` digests in the raw files).

## Evidence and validation

- [`raw/full.txt`](raw/full.txt), [`raw/hot.txt`](raw/hot.txt): the two series.
- [`raw/full-cold-stage-b.txt`](raw/full-cold-stage-b.txt),
  [`raw/hot-cold-stage-b.txt`](raw/hot-cold-stage-b.txt): the cold links.
- [`raw/sweep-results.txt`](raw/sweep-results.txt): an earlier sweep, on an earlier commit
  of PR #5831's branch, which chose this policy. Its rows are `A` (default), `B0`, `B10`,
  `B30` (import limit 0, 10, 30), `C` (no LTO), `D1` (`-O1` partitions), `D2` (`--lto-O1`),
  `F_cgo1`, `F_o0`, `F_nopre`, `E_official` (the LLVM project's own clang build) and
  `G_B0hot` (this policy). Limit 0 alone made `check` 14% slower; the six runtime functions
  bring that back. Limits 10 and 30 kept more of a hub edit's cost and gave a slower `check`
  than this policy.
  The paths in it are machine-local.

Why the six: under the default policy they are the runtime functions most partitions import
that are not error paths (`__mdk_apply` 215 partitions, `mdk_string_eq` 180,
`mdk_string_append_n` 145, `mdk_string_compare_raw` 135, `mdk_list_append` 111), plus
`mdk_cons`, which `mdk_list_append` calls. A profile of the emitter under the new policy
shows no function of `runtime/medaka_rt.c` above 0.5% of samples except the allocator entry
`mdk_alloc_fields` (3.7%), which is `noinline` by design under either policy.

Not run: the gate suite and the self-compile fixpoint, which CI runs on the PR. Neither
reads the linked binary's machine code; the fixpoint compares IR text.

## Limits and follow-up

- One run per build row, on a shared box.
- The 4.2% is LLVM-level inlining of small Medaka functions across modules. Getting it back
  without the link cost means inlining them in the Medaka optimizer, where a caller's
  partition changes only when the inlined body does. Not attempted.
- A runtime edit still re-runs the back end for every partition that inlines one of the
  six. That was already so, and such an edit takes two stages anyway.
- Apple's `ld` is untested and unchanged.
