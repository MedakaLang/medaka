# libgc: start the mark stack at 1,048,576 entries

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement, adopted as `runtime/bdwgc/initial-mark-stack.patch`.
`medaka check` of the compiler's CLI graph: 8.6% fewer instructions, 14% fewer
CPU-seconds and 20% less wall time with the default markers; stopped-world marking
falls from 4.7 to 1.1 seconds. The emitter on the same graph runs 6% fewer
instructions. Peak RSS does not move.
**Sources:** base `290ababcd0` (`main`). The stack-only arm is the base source linked
against the vendored libgc built with `-DINITIAL_MARK_STACK_SIZE=1048576`; the
candidate arm is branch `perf/check-map-builds`, which carries the patch and the
compiler changes of the
[map builds and shared indexes report](../2026-12-23-check-map-builds-and-shared-indexes.1Qv834/REPORT.md).
**Related work:** the
[collector and convention knobs report](../2026-12-19-collector-and-convention-knobs.8jgBYK/REPORT.md)
(collection headroom).

## Conclusion

libgc's mark stack starts at 4,096 entries and grows only after it has overflowed: the
overflow sets a flag, and the stack doubles when the marker next finds it empty. An
overflow is not cheap. It drops entries (512 of the global stack under one marker; a
whole local stack under parallel marking, where the log line is "No room to copy back
mark stack"), sets the mark state to invalid, and the marker then walks the heap's
blocks for objects already marked and pushes them again. A heap whose marking needs a
deep stack overflows again and again within one collection, and the stack catches up
by one doubling at a time across collections.

`check` of the compiler's 437 files reaches 500 MB live and a 1.9 GB heap. With the
default markers it logged 706 overflows, 644 of them in collections 14 and 15, and
collections 13 to 15 took 3.4 of the run's 4.7 seconds of stopped-world marking;
collection 16, with more live data and a stack that had by then reached 262,144
entries, took 0.35 seconds. Under `GC_MARKERS=1` (what the gates and oracles set) the
same run overflowed 133 or 288 times and marked for 9.9 or 11.7 seconds.

The patch makes `GC_mark_init` allocate 256 times the upstream size: 1,048,576
entries, 16 MiB of address space whose pages are untouched until used. The run then
does not overflow in either mode. `INITIAL_MARK_STACK_SIZE` itself is left alone,
because libgc also uses it as the size of the overflow discard and of two push
thresholds, and a discard of an eighth of 1,048,576 entries would be larger than a
marker thread's 4,096-entry local stack.

The claim is for heaps of this shape and size. A program with a small heap never
overflowed the 4,096-entry stack and is unchanged, and a heap that needs more than
1,048,576 entries still grows the stack by doubling after overflows.

## Method and controls

Workload: `./medaka check compiler/driver/medaka_cli.mdk`, every arm checking the base
tree's sources with the stdlib interface files beside its own binary, first run in a
tree discarded. Debian 13 x86_64, 12 cores, clang 19, default `make medaka` build.
`perf stat -e instructions:u,cycles:u,task-clock` around `/usr/bin/time` for wall time
and peak RSS. The box is shared (load average 4 to 10 during these runs), so arms were
run in interleaved pairs and the median is reported; instructions are the metric that
does not depend on the load. `GC_PRINT_STATS=1` gave collections, mark times and
overflow lines.

Arms:

- **base**: `290ababcd0`.
- **stack only**: the same source, linked through `GC_PREFIX` against bdwgc 8.2.8 with
  the tree's three patches, built with `CFLAGS="-O2 -DINITIAL_MARK_STACK_SIZE=1048576"`.
  This differs from the patch in the discard size and the push thresholds, which only
  matter once the stack overflows; it did not.
- **candidate**: the branch, with the patch as committed and the compiler changes.

Emitter: `MEDAKA_CORE_LINT=0 MEDAKA_EMITTER_MODE=1 ./medaka stdlib/runtime.mdk
stdlib/core.mdk compiler/driver/medaka_cli.mdk compiler stdlib`, one run per arm and
marker setting, with a build running beside it.

## Results

`check` of the CLI graph, default markers, medians of interleaved pairs. In each set
the second arm is ahead of the first in every pair on instructions, cycles, CPU and
wall.

| Arms (pairs) | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| base, stack only (6) | instructions, G | 68.57 | 62.64 | −8.6% |
| | cycles, G | 79.12 | 67.99 | −14.1% |
| | CPU-seconds | 28.24 | 24.27 | −14.1% |
| | wall seconds | 21.52 | 17.12 | −20.4% |
| | peak RSS, MB | 2,124 | 2,125 | 0% |
| base, candidate (7) | instructions, G | 68.61 | 57.27 | −16.5% |
| | cycles, G | 79.64 | 68.57 | −13.9% |
| | CPU-seconds | 27.82 | 24.53 | −11.8% |
| | wall seconds | 21.56 | 18.35 | −14.9% |
| | peak RSS, MB | 2,123 | 2,040 | −3.9% |
| stack only, candidate (8) | instructions, G | 62.62 | 57.26 | −8.6% |
| | CPU-seconds | 25.29 | 23.57 | −6.8% |

The second and third sets ran under a higher load than the first, which is why the
candidate's CPU-seconds against base (−11.8%) are not the product of the two steps
measured separately (−14.1%, then −6.8%). The instruction counts are consistent across
the three sets.

Marking, one run per arm:

| Arm | Markers | Collections | Overflows | Stopped-world marking |
|---|---|---:|---:|---:|
| base | 1 | 17 | 133 or 288 | 9.9 or 11.7 s |
| base | default | 17 | 706 | 4.7 s |
| stack only | 1 | 17 | 0 | 7.4 s |
| stack only | default | 17 | 0 | 1.1 s |
| candidate | 1 | 16 | 0 | 6.9 s |
| candidate | default | 16 | 0 | 1.1 s |

`GC_MARKERS=1`, total instructions, each repeatable to 0.01%: base 67.56 G or 69.81 G,
stack only 61.97 G, candidate 56.66 G. The baseline's two readings are the same binary
on the same sources. Their collector logs differ in where the overflows fall: in the
lower one collection 7 overflows, so the stack is larger by collection 13. The reading
moved from the lower to the higher after a lint run left cache directories in the
checked tree; that this is what moved it is an inference, not a controlled result.

Emitter on the CLI graph, one run each, same output in every arm:

| Markers | Metric and unit | Base | Stack only | Change |
|---|---|---:|---:|---:|
| 1 | instructions, G | 159.20 | 149.66 | −6.0% |
| default | instructions, G | 163.86 | 153.86 | −6.1% |
| default | peak RSS, MB | 3,542 | 3,553 | +0.3% |
| 1 | peak RSS, MB | 3,549 | 3,764 | +6.1% |

Small programs: `medaka check` of a one-line file peaks at 38.7 MB (base) and 39.4 MB
(stack only); `medaka run` of it at 75.9 MB and 75.4 MB.

## Evidence and validation

- [`raw/collections.txt`](raw/collections.txt): per-collection allocation, heap, live
  size, mark time and overflow count for the six rows of the marking table.
- [`raw/default-markers-base-vs-stack-only.txt`](raw/default-markers-base-vs-stack-only.txt),
  [`raw/default-markers-base-vs-candidate.txt`](raw/default-markers-base-vs-candidate.txt),
  [`raw/default-markers-stack-only-vs-candidate.txt`](raw/default-markers-stack-only-vs-candidate.txt):
  the interleaved pairs. [`raw/single-marker.txt`](raw/single-marker.txt),
  [`raw/emit.txt`](raw/emit.txt): the remaining series.
- `check` prints the same bytes in every arm, and the emitter's output has the same
  sha256 in both of its arms.
- A program built by `medaka build` against the patched prefix (a 300,000-entry map of
  lists) prints the same result as `medaka run`, also under `MDK_GC_STRESS=200`.
- The patched libgc was not measured alone with the patch's own discard size; the
  stack-only arm used the `-D` build described above. The candidate arm is the patch
  as committed.

## Limits and follow-up

- One emitter run under one marker peaked 6% higher in RSS with the larger stack;
  the default-marker run did not. It is a single sample beside a running build and was
  not repeated.
- The size is a constant. A heap several times larger than this one can need more
  than 1,048,576 entries and would again pay one overflowing collection per doubling.
  Growing by more than a factor of two after an overflow, or sizing the stack from the
  heap at the start of a collection, would bound that; neither was tried.
- A link against a libgc other than the vendored one (`GC_PREFIX`, or the system
  fallback) does not have the patch.
- The other platforms were not measured. The patch has no platform-specific code.
