# The stdlib package emit: one quadratic constant

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement
**Sources:** base `75712c845` (PR #5857's head before this change); candidate is the commit that adds this report
**Related work:** PR #5857; reports [closing series](../2026-12-23-build-time-closing-series.zyqL8c/REPORT.md), [no-change build](../2026-12-23-no-change-build.Uj9NBm/REPORT.md)

## Conclusion

Every build emits the stdlib as a package (`MEDAKA_EMIT_HALF=package`), and a
one-stage build does it after the link, with the new binary, whenever the edit is
inside what the emitter imports: the typechecker and the shared modules, about half
of the compiler. That emit took 24 to 25 s of such a build and was given a 3 GiB heap
because it was bound by collection.

63% of its samples were in `escBytes` (`compiler/backend/llvm_emit.mdk`), which wrote
a text constant by appending each byte's `\HH` escape to the escaped rest: about
3 * n * n / 2 bytes copied for a constant of n. The package holds its interface text
as one constant of 268,434 bytes, so that is about 108 GB copied and collected.

`escBytes` is now one concatenation over a table of the 256 escapes. The emitted
package is byte-identical.

| The package emit | Before | After |
|---|---:|---:|
| instructions, one marker, 3 GiB | 35.46 G, 35.81 G | 18.94 G, 18.94 G |
| CPU-seconds, one marker, 3 GiB | 17.6, 18.8 | 6.3, 6.4 |
| inside a build after an edit, wall | 24 to 25 s | 7 to 8 s |
| peak memory as the build runs it | 3.4 GB at 3 GiB | 1.3 GB at 1 GiB |

With the copying gone the emit is no longer bound by collection: 7.0 to 7.3 s at
1 GiB, 7.3 at 2 GiB, 8.3 to 8.4 at 3 GiB. The build script's separate 3 GiB heap for it
is removed, which takes 2.3 GB off the peak of every build that emits a package.

A build after the hub edit of the closing series (`compiler/support/util.mdk`) took
1:27 and 125 CPU-seconds, against 2:04 and 167 there. Both are one run, and the two
stores were not in the same state, so only the package line is a like-for-like figure.

The emit of the compiler itself does not change (135.75 G against 135.96 G
instructions, the same IR): its constants are short.

## Method and controls

This tree, the same sources on disk for both binaries, `perf stat`, `GC_MARKERS=1`,
`MEDAKA_GC_HEADROOM=1` as the build sets it.

- `raw/profile-before.txt`: call-stack profile of the package emit, by phase and by
  the first compiler function on each stack.
- `raw/ab.txt`: the package emit twice with the binary from before and after, then
  the compiler's own graph once each.
- `raw/heap.txt`: the emit after the change at 1, 2, 3, 1 and 3 GiB with the build's
  default markers, under `/usr/bin/time`.
- `raw/real.txt`, `raw/real-hub.txt`: `make medaka` after the typechecker edit and
  after a hub edit; the second ran with the 3 GiB heap removed.

## Evidence and validation

- The package IR has the same digest before and after (`8d5e5209b199`, 19,732,881
  bytes), and so does the compiler's (`7eaadce0e7a8`, 131,414,940 bytes).
- `compiler/tools/package_build_test.mdk`, 18 of 18, two of them new: the constant of
  a text with a non-ASCII character and a newline, byte for byte, and a constant
  twice as long allocating less than three times as much (20,000 and 40,000 bytes).
  With `escBytes` put back as it was, the second fails and the other 17 pass.
- `make snapshot-check` after blessing `compiler/backend/llvm_emit.mdk`;
  `test/diff_compiler_lint_baseline.sh`.

## Limits and follow-up

- `compiler/PERF-BASELINE.md` records this emit at 8 to 10 s when the package was
  introduced. It grew with the interface text and nothing graded it: the quadratic
  detector (`test/diff_compiler_perf_scaling.sh`) has no row whose input is one long
  constant. The new test covers this function only.
- A sample count inside the collector names the allocation that crossed the
  threshold. The same function showed 3.4% of samples in the compiler's own emit and
  the change moved that emit by 0.1%; in the package emit it showed 63% and the change
  halved the instructions. The profile of the workload that pays is the one to read.
