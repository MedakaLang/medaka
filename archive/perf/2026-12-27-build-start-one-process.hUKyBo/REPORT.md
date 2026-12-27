# A build reads its sources for its fingerprints with one process

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement
**Sources:** base `f0fe2bc51`; candidate the pull request this report is filed with
**Related work:** [the build's other fixed costs, one module changed](../2026-12-27-part-heads-and-plain-link.KRkAAr/REPORT.md)

## Conclusion

Every `make medaka` starts by hashing its sources five times over (the emitter's
closure, the compiler and stdlib, the runtime, the backend, and the stdlib again for
the package). Each hash read its files with a shell loop that ran one `cat` a file:
1,265 processes before a build did anything, 1.1 s of it. One `cat` now writes each
stream, and the bytes hashed are the same, so no fingerprint and no cache key moved.

Every build also ended by counting the objects of the partition cache to see whether
it was over its cap: 0.4 s at the 70,000 objects this box holds. It is now counted
once an hour.

| | before | after |
|---|---|---|
| four fingerprints of a tree, wall, three runs | 1.14, 1.03, 1.13 s | 0.35, 0.35, 0.35 s |
| a build with nothing to do, wall, six runs | 2.10, 1.87, 1.81, 2.14, 2.32, 2.00 s | 0.76, 0.77, 0.83, 0.92, 0.96, 0.86 s |
| the same, CPU (user + system), mean | 2.08 s | 0.94 s |

A build with nothing to do takes 0.85 s where it took 2.04 s. Every other build
saves the same 1.2 s: 6% of the 21 s a one-module build took on this box over the
last twelve hours (255 of them; 132 more had nothing to do).

## Method and controls

A build with nothing to do was traced with `sh -x`, each line stamped: 2.86 s under
the trace, of which 1.56 s were the 1,270 `read` steps of the per-file loops and
0.40 s the `ls -f` of the partition cache and the count of its 70,773 lines.

The timings are of two built worktrees of the same sources but for this change and
one unrelated loader change, three runs each, interleaved, twice, at a load average
of 4 to 7. [`fp_vals.sh.txt`](fp_vals.sh.txt) prints the four fingerprints by the
functions of the tree it is given; it timed the first row, and its output before and
after the change is the same four values.

## Results

The stream a fingerprint hashes is, for each file, its name on a line and then its
bytes. `liveSourceFingerprint` in the compiler builds the same stream to tell a stale
binary, so the stream could not change. `named_contents` has the shell write each
name line to a file of its own, which takes no process, and hands `cat` those files
in turn with the sources. It was compared with the loop it replaced on a missing
file, a file with no final newline, an empty list, a single file and a name with a
space: the same bytes each time.

What is left of a build with nothing to do is 0.15 s for the emitter's closure
(`test/emitter_source_set.awk`), 0.1 s finding the collector's library, 0.1 s asking
the toolchain its versions, and the hashing itself.

## Evidence and validation

`test/check_fingerprint_parity.sh` passes: a binary built by the script reads fresh
under `MEDAKA_STRICT=1`, which holds the script's stream to the compiler's.
`test/diff_compiler_partition_stability.sh` holds the count to once an hour (a
second look within the hour trims nothing, a look after it does) and goes red when
the hourly skip is removed. `test/diff_compiler_preflight_base.sh` and
`compiler/driver/emitter_stamp_test.mdk`, which read the same fingerprints, pass.

## Limits and follow-up

- The partition cache can pass its cap by what an hour's builds add before the next
  look trims it back.
- macOS was not timed. `xargs -0`, `mktemp -d` and `find -mmin` are in its base
  system; the nightly macOS smoke builds with this script.
