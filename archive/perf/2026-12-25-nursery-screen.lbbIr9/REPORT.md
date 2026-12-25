# What a copying nursery would have to do, and what it could add

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** measurement; no change proposed. A copying nursery under
conservative stack roots is feasible by every count taken here: few cells
pinned, few older cells pointing in, a small stack. But the generational mode
already in the tree takes the largest part of what a nursery would: on `check`
of the compiler it cuts marking from 25.7% of CPU cycles to 11.1% and the
whole run by 13.5% of cycles. What a nursery could still add is the allocation
path and the sweep, at most about 13% of cycles.
**Sources:** cycle profiles: `main` `4dba53a74`, the default build of a fresh
checkout. Census: `main` `660290411` with the prototype of the
[frame lifetime report](../2026-12-25-frame-lifetime-of-cells.tvkbgn/REPORT.md)
and the patch attached here.
**Related work:** the
[generational mode, stage 1](../2026-12-24-generational-mode-stage1.cEdUho/REPORT.md),
which reported the mode in instructions and made no claim on time; the
[collector alternatives report](../2026-12-24-gc-options-generational-refcount-sizing.yWJRRb/REPORT.md).

## Conclusion

**Where the collector's time goes.** Share of CPU cycles, one marker thread,
kernel included:

| | `check`, mode off | `check`, mode on | emitter, mode off | emitter, mode on |
|---|---:|---:|---:|---:|
| marking | 25.7% | 11.1% | 25.2% | 16.0% |
| allocating (with the lock a free-list refill takes) | 9.3% | 10.8% | 8.0% | 8.6% |
| sweeping | 3.9% | 6.1% | 3.7% | 6.0% |
| collector, other | 0.1% | 1.6% | 0.1% | 1.3% |
| compiled Medaka code | 41.0% | 48.0% | 39.9% | 43.8% |
| cycles, user | 68.5 G | 59.2 G | 205.5 G | 194.8 G |
| instructions | 62.93 G | 58.39 G | 176.1 G | 164.3 G |

The mode is `MEDAKA_GC_GENERATIONAL=1`. On `check` it saves 13.5% of cycles
and 13.7% of CPU seconds over three interleaved runs an arm, about twice what
the instruction count says (7.2%), because marking misses the cache. On the
emitter two runs an arm give about 5% and overlap at the edge.

**What a nursery would meet.** A forced full collection every 64 MiB of
allocation, 154 times on `check` and 371 on the emitter:

| | `check` | emitter |
|---|---:|---:|
| live heap at a collection: mean, largest | 383 MiB, 592 MiB | 572 MiB, 1.61 GiB |
| cells of at most 2 KiB allocated in the last 4 MiB that are live (bytes) | 10.7% | 20.0% |
| the same, last 16 MiB | 9.0% | 18.3% |
| the same, last 64 MiB | 7.6% | 16.9% |
| young cells a stack or register word points at, 4 MiB window | 110 | 80 |
| the same, 16 MiB window | 211 | 191 |
| older cells holding a pointer into the 4 MiB window | 69 | 41 |
| the same, 16 MiB window | 245 | 123 |
| stack and registers to scan: mean, largest | 39 KiB, 176 KiB | 52 KiB, 3.7 MiB |

1. **Nothing here stands in the way.** A cell the stack points at cannot move.
   There are about a hundred of them in a 4 MiB nursery, so at most 110 pages
   of 4 KiB (a tenth of it) stay put, or 28 KiB if a pin holds a 256-byte line.
   The older cells that point at young ones are `Ref` cells in 95% of cases,
   and those already have a write barrier. The stack is tens of kilobytes.
2. **What survives a small nursery mostly lives long.** On `check` 10.7% of
   bytes survive 4 MiB and 7.6% survive 64 MiB. The emitter keeps twice as
   much, 17 to 20% at every window: it builds data it keeps.
3. **The mode has the marking already.** A nursery's largest saving is that
   the old heap is not marked at every collection. The mode does that with
   mark bits it keeps: 36 of its 37 collections on `check` are partial. In
   cycles, marking falls from 17.6 G to 6.6 G.
4. **What is left for a nursery is allocation and sweeping.** With the mode
   on, `check` spends 6.4 G cycles allocating (10.8%) and 3.6 G sweeping
   (6.1%), 16.9% between them. A bump allocator still costs a few cycles a
   cell and the old heap is still swept, which leaves perhaps 13% of cycles
   to gain, if copying 1.0 GiB of survivors costs no more than the 6.6 G
   cycles of marking it replaces. That condition is not measured, and copying
   does more work a surviving byte than marking. On the emitter the same two
   rows are 14.6% and the survivors are 4.5 GiB.
5. **The cost is a moving collector.** Every cell would need a size the
   collector can read without libgc's block tables, heap words would have to
   be told from pointers exactly, and runtime C that holds a cell's address
   outside the stack would have to be found.

## Method and controls

- **Cycle profiles:** `perf record -e cycles` with `GC_MARKERS=1`, symbols
  grouped by `split.py.txt` (`raw/cycle-split.txt`). Totals from `perf stat`
  (`raw/totals.txt`). The lock is libc's mutex; a call-graph profile of a
  small `check` puts it under `GC_generic_malloc_many`, called from the
  runtime's free-list refill. Output equal across the three modes.
- **Census:** the compiler's plain optimised IR linked with the shadow
  runtime, whose allocation hook stamps each cell with the bytes allocated so
  far (`nursery-runtime.patch.txt`). Every 64 MiB a full collection is
  forced, and before it reclaims:
  - every marked cell is visited; one allocated within the last 256 KiB, 1,
    4, 16 or 64 MiB is a survivor of that window;
  - each marked cell with fields is read for pointers to younger cells, and
    counts once for each window it is older than and points into;
  - the stack is read from the census's own frame to its base, callee-saved
    registers spilled first; a word inside a young cell pins it.
- **Controls:** output equal to the plain compiler's on both workloads. The
  census allocates 9.68 GiB on `check`, against 11.8 GB written by the IR
  before LLVM's deletions.
- Box: the shared development box, load 4 to 13.

## Results

Survival by window, all cells and cells of at most 2 KiB, bytes
(`raw/census-check.txt`, `raw/census-emitter.txt`, with cell sizes):

| window | `check`, all | `check`, small | emitter, all | emitter, small |
|---|---:|---:|---:|---:|
| 256 KiB | 29.6% | 18.7% | 88.2% | 27.0% |
| 1 MiB | 18.7% | 14.1% | 66.4% | 23.1% |
| 4 MiB | 13.2% | 10.7% | 40.0% | 20.0% |
| 16 MiB | 10.0% | 9.0% | 25.1% | 18.3% |
| 64 MiB | 8.1% | 7.6% | 18.9% | 16.9% |

Cells larger than 2 KiB are 2.7% of the bytes `check` allocates and 5.0% of
the emitter's, and nearly all survive a small window: the emitter's output
buffers.

The collector's own heap on `check` grows to 2.06 GB with the mode off, for a
live maximum of 592 MiB. With the mode on the process peaks at 1.44 to
1.54 GB against 2.12 GB.

With the mode on from a 64 MiB heap (`=64`) `check` takes 58.2 G instructions
and 25 of 27 collections are partial; its three cycle counts (64.4, 63.6,
55.4 G) do not agree well enough to place it.

## Limits and follow-up

- Shares are of sampled cycles on a loaded box. The default build links
  units; a release build inlines more of the runtime into compiled code.
- One marker thread. With the default markers the marking is spread over
  cores and costs the same CPU.
- A census sample is a point in time every 64 MiB, not every possible
  nursery boundary.
- Pins are counted as cells. The lines and pages in `raw/` include large
  cells, which a nursery would not hold.
- Global variables that hold a young cell were not counted.
- The estimate in point 4 is arithmetic on measured shares, not a build.
- Next within the collector as it is: the allocation path (a refill takes a
  lock and sweeps a block) and the sweep in the mode, 17% of `check`'s cycles
  between them.
