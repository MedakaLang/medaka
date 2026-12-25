# Compact regions for the compiler's long-lived data: a screen

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** rejected attempt; nothing was built. A compact region would spare
the collector the repeated marking of data that never dies. The generational
mode already spares it: with the mode on, `check` of the compiler spends 0.35 s
of about 12 s in the one full mark a region could shorten, and that mark runs
before the data a region would hold is complete. On the code generator the
full marks left are 2.6 s of 44 s, an upper bound that no region reaches.
**Sources:** `main` `551879223aa0ce8e1e4f2ee3f6bed0f9c0a0ac4e` (the tree
measured also carried a commit that changes documents only).
**Related work:** the generational mode,
[stage 1](../2026-12-24-generational-mode-stage1.cEdUho/REPORT.md), and the
census of what `check` keeps live in the
[collector alternatives report](../2026-12-24-gc-options-generational-refcount-sizing.yWJRRb/REPORT.md);
`compiler/RUNTIME-DESIGN.md` section 9.1.

## Conclusion

A compact region (GHC's `Data.Compact`) is a block of memory that holds a
finished, immutable structure, copied in once. The collector does not trace
inside it and frees it whole. The idea suits this compiler on paper: the
earlier census found that the syntax trees of the whole module graph are live
from the end of the front end to the end of the run, and the syntax tree
(`compiler/frontend/ast.mdk`) holds no `Ref`.

The measurement asks what such a region could save, in two settings.

- **With the default collector**, every collection marks everything live.
  Marking is 17.6% of `check`'s instructions and 3.7 s of its 13.9 s. The four
  collections after the front end are 77% of that time. A region for the front
  end's trees (about 190 MB of pointer-bearing cells, from the earlier census)
  would take about 35% of the marked data away, some 1.3 s, and cost one copy
  of those trees, which is at least what one mark of them costs (0.4 s).
  Estimated gain: 0.6 to 0.9 s of 13.9 s. This is an estimate from measured
  marking times; no region was built.
- **With the generational mode** (`MEDAKA_GC_GENERATIONAL=64`), a cell that has
  survived one collection is not marked again until a full mark. `check` runs
  8.0% fewer instructions in 27% less memory, marking falls to 1.4 s, and one
  full mark is left, of 0.34 s. That mark runs 2.4 GB into the run; by the
  earlier census the front end finishes near 3 GB, so the trees are not all
  there yet to put in a region. Were they, a region would take at most 0.28 s
  off that mark and cost a copy of 0.4 s. After it every collection is
  partial. A region saves nothing here.
- **The code generator under the generational mode** keeps four full marks,
  2.6 s of 44 s. That is the most a region could save there if it held
  everything those marks trace and cost nothing to fill. There is no census of
  what the code generator keeps live, so no closer figure.

So the region is a second way to do what the generational mode does, at less
than half the gain on `check` (the mode takes 2.3 s off marking) and with a
copy to pay for. The mode is built, and is
to be the default for the compiler's own verbs after its soak.

A region would still have a use where the mode cannot run: a built user
binary without the mode, the bytecode VM (which has no barrier), and a program
with a large immutable table it builds once. No workload in the tree shows
that need, and this screen did not measure one.

## Method and controls

- One binary for every arm: `./medaka` and `./medaka_emitter` of the tree
  above, a default build (one stage, units linked). The arms differ by
  environment only, so no arm needs its own tree.
- Workloads: `medaka check compiler/driver/medaka_cli.mdk` with
  `MEDAKA_NO_CHECK_STORE=1`, and `medaka_emitter` over the compiler and the
  stdlib with `MEDAKA_CORE_LINT=0`. `GC_MARKERS=1` throughout.
- Arms: the default collector; `MEDAKA_GC_GENERATIONAL=64` (the mode once 64
  MiB of heap are in use); `MEDAKA_GC_GENERATIONAL=1` (from the first call);
  and the last two with `GC_FULL_FREQUENCY=1000000`, which asks libgc for no
  periodic full mark.
- Each run under `perf stat` (`instructions:u`, `task-clock`) with
  `GC_PRINT_STATS=1`, which gives the stopped marking time and the data in use
  for every collection. `check`: two runs an arm, interleaved. Code generator:
  one run an arm. One further run an arm under
  `perf record -e instructions:u` gives the share of instructions by symbol.
- The box was loaded (load average 8 to 12 on 12 cores). Instructions repeat
  to 0.1%; CPU seconds and marking times vary by 10 to 15% between runs and
  are given as measured.
- Every run exited 0 and printed the same output as the default arm.

## Results

`check` of the compiler, both runs:

| Arm | Instructions (G) | Peak resident (MB) | Collections | Full marks | Marking (s) | In full marks (s) |
|---|---:|---:|---:|---:|---:|---:|
| default | 53.07, 53.07 | 2,094 | 12 | all 12 | 3.70, 4.21 | all |
| mode at 64 MiB | 48.84, 48.79 | 1,512 | 22 | 1 | 1.42, 1.60 | 0.34, 0.37 |
| mode at 64 MiB, no periodic full mark | 48.83, 48.82 | 1,518 | 22 | 1 | 1.54, 1.49 | |
| mode from the first call | 49.42, 49.42 | 1,542 | 32 | 5 | 1.94, 1.68 | 0.62 |
| mode from the first call, no periodic full mark | 49.09, 49.07 | 1,512 | 31 | 4 | 1.57, 1.46 | |

The code generator over the compiler, one run:

| Arm | Instructions (G) | Peak resident (MB) | Collections | Full marks | Marking (s) | In full marks (s) |
|---|---:|---:|---:|---:|---:|---:|
| default | 145.72 | 4,100 | 21 | all 21 | 12.22 | all |
| mode at 64 MiB | 134.11 | 3,346 | 37 | 4 | 6.57 | 2.60 |
| mode at 64 MiB, no periodic full mark | 136.05 | 3,369 | 37 | 5 | 7.46 | |
| mode from the first call | 136.52 | 3,321 | 47 | 9 | 7.39 | 3.64 |
| mode from the first call, no periodic full mark | 134.19 | 3,877 | 45 | 6 | 6.19 | |

Share of instructions, percent:

| Workload | Arm | Marking | Sweeping | Allocation | Barrier |
|---|---|---:|---:|---:|---:|
| `check` | default | 17.6 | 2.9 | 9.7 | 0.0 |
| `check` | mode at 64 MiB | 7.2 | 4.4 | 11.1 | 1.4 |
| code generator | default | 19.6 | 2.9 | 9.4 | 0.0 |
| code generator | mode at 64 MiB | 10.8 | 4.1 | 10.3 | 0.9 |

Marking by collection, `check`, default collector (stopped time, then
pointer-bearing data in use): 14 ms / 13 MB, 30 / 24, 51 / 35, 81 / 52,
127 / 87, 199 / 125, 337 / 226, then 520 / 336, 653 / 374, 794 / 418 and
889 / 464. The front end has finished by 3 GB of allocation, which falls
between the 8th collection (2.4 GB) and the 9th (3.4 GB). The last four
collections mark 1,592 of the run's 2,159 MB and take 2.86 of its 3.70 s.

Under the mode at 64 MiB the same run has one full mark, at collection 14
(2.4 GB allocated, 0.34 s, 229 MB in use), and eight partial collections after
it of 0.07 to 0.15 s each while the data in use grows from 317 to 491 MB.

Two other things the runs show:

- The full marks under the mode are not the periodic ones. Asking libgc for no
  periodic full mark leaves `check` its one and the code generator four or
  five.
- Three of the code generator's four full marks fall within five collections
  (27, 29 and 31: 0.93, 0.66 and 0.67 s). The data in use after them is 494,
  354 and 360 MB, so the last of the three found almost nothing to free. Why
  libgc asks for it was not looked into.

## Evidence and validation

- [measurements.txt](measurements.txt): every run's line, the shares by phase,
  and marking by collection for each arm.
- [arms.sh.txt](arms.sh.txt) runs the arms; [gcsum.mdk.txt](gcsum.mdk.txt) and
  [gcrows.mdk.txt](gcrows.mdk.txt) read libgc's statistics. The script as kept
  clears `GC_PRINT_STATS` for the summariser, which the one that ran did not
  (its lines were picked out of the log by prefix).
- The size of the front end's trees is the earlier census's: 145 MB from the
  parser and 100 MB from desugar at the end of the run, counted with that
  census's 8-byte header on every cell. The collector's own figure for the
  same point was about three quarters of the census's, which gives 190 MB.
  That census was taken on `main` of 2026-12-24, before `Option` lost its cell.
- Nothing was built, so no gate was run.

## Limits and follow-up

- The gain under the default collector is an estimate. A region's copy was
  costed as one mark of the same data; a real copy also allocates and keeps a
  table of what it has moved, so the estimate is the favourable end.
- Peak memory under a region was not estimated.
- The screen covers the compiler's own two heaviest verbs. It says nothing of
  a long-running user program.
- A region written to disk and mapped back is a different question, a cache
  of the front end's result. For scale: `check` of the compiler with the check
  store warm is 20.4 G instructions and 5.2 s, which is the front end over 415
  modules and the store's own work, and `check` of a one-line program is 0.09
  G instructions and 20 to 30 ms. Neither was broken down further.
- If the generational mode's soak fails and the mode stays off, the default
  collector row above is the case for a region.
