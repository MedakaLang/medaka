# Collector alternatives screened: generational mode, reference counts, heap sizing

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** three rejected or parked attempts, one repaired tool and one small
change. Boehm's generational mode with a write barrier saves CPU and memory on
`check` but not wall-clock, and is parked. Reference counting would cost more
CPU than the collector it replaces. No heap-sizing setting returns memory
cheaply. Stack allocation after escape analysis could reach about 6% of
`check`'s allocations. The retention census (`make retain-census`) failed on
`main` and is repaired here. One thing it found is changed here: the
typechecker's end-of-graph queue no longer keeps every module's hover locals
and import seed, which lowers live data late in a whole-compiler `check` by 5
to 9%.
**Sources:** `main` `6602904113535b0d9d127db83ceb04755e1a4e35` for the three
screens, with the prototypes attached as patches and sources (none is merged).
`main` `9c676fa7261c97d7d9e9b7b1ff978f947aaf9d5c` for the two censuses and as
the base of the retention change.
**Related work:** #4090 (retention census of `check`), #4093 (box throughput),
#5068 (retention census of the emitter), #5072 (bump allocator screen, not run),
[collector knobs](../2026-12-19-collector-and-convention-knobs.8jgBYK/REPORT.md),
[Boehm incremental mode](../2026-12-17-boehm-incremental-mode.Hq4cS7/REPORT.md),
[initial mark stack](../2026-12-23-libgc-initial-mark-stack.YfthVZ/REPORT.md).

## Conclusion

The question was what would cut the collector's share of the compiler's own
runs and the memory they use. On `check compiler/driver/medaka_cli.mdk` the
collector takes 33% of cycles with one marker thread, and the heap reaches
2.2 GB for about 0.6 GB of live data.

1. **Boehm generational mode with a manual write barrier (parked).** The
   barrier is a call in emitted code at the four places a cell is written after
   it is built, plus the runtime's own stores. On `check` of the compiler it
   saves 15 to 16% of CPU-seconds and 28% of peak RSS, and on the emitter 5 to
   11% of CPU-seconds and 7% of RSS. Wall-clock does not improve: 16.0 to 16.4 s
   on `check`, 44.1 to 47.3 s on the emitter. Marking already runs on eleven
   threads, and the mode pays for what it saves with serial work on the mutator
   thread. `runtime/vm/` has no barriers in the prototype, so `medaka run` is
   unsound in the mode. Of the three screens it is the only one that reduced
   CPU and memory together.
2. **Reference counting (rejected for speed).** A pass over the compiler's
   emitted LLVM IR inserted the count operations a Koka or Lean 4 compiler
   would, and a runtime kept the counts beside the heap while Boehm went on
   freeing. The model is sound on the compiler's own workloads: no operation
   reached a cell whose count was zero, and the collector found no cell that
   the counts had lost. Counting would free 95 to 97% of cells promptly, and
   peak live by count is a third to a half of the collector's heap. The price
   is 7 count updates per allocated cell with the best borrow inference, and
   13 to 15 without. Timed with the operations inlined and nothing else added,
   `check` goes from 22.2 to 39.5 CPU-seconds and the emitter from 61.8 to
   109.0. The walk that releases the children of each dead cell costs about as
   much as the collector does now, before any count is updated in the program.
   In-place reuse would serve about 16% of allocations. Every cycle of garbage
   is two to four closures.
3. **Heap sizing (no cheap point).** Ten settings of the free-space divisor,
   the collection headroom and the initial heap, on the built `./medaka`. Every
   setting that returns memory costs CPU out of proportion: 17% less RSS for 14%
   more CPU-seconds, 23% less for 28% more. A fixed 2 GiB initial heap is 13%
   faster than the default on the whole-compiler check at the same peak, and
   takes 2.6 times the memory on a medium check. The setting PR #5714 chose
   stands.
4. **What is live (census repaired, leads listed).** The census's hidden header
   word puts every cell 8 bytes inside its block, and the runtime turns interior
   pointers off (since `f9ee83edd`, 2026-11-10), so the instrumented `check`
   freed cells in use and exited 1. It now registers the offset as a
   displacement. On
   current `main` the whole graph's syntax trees are 355 of the 465 MB live when
   typechecking starts, and typecheck state adds 250 MB by the peak of 722 MB
   (with the census's header on every cell; the collector's own figure for the
   same point is about 550 MB).
5. **The end-of-graph queue held what it never reads (changed).** A module's
   typecheck state stays reachable until the graph's last module is checked,
   because the queue of stamping contexts (`StampCtx`) keeps each module's
   record. Three of its cells are read only from the last module's record: the
   locals a hover shows and the import seed. The queued copy now leaves them
   out. On a whole-compiler `check` the live data at the last five collections
   falls by 2 to 9% (472 to 429 MB of pointer-bearing cells at the last one);
   on a medium `check` peak RSS falls 5% and instructions 0.8%. The
   whole-compiler run shows no gain in CPU or RSS: its 15th collection now
   falls just inside the run where it fell just outside.
6. **Escape analysis (small).** The allocation census classifies each
   allocation site of the emitted IR by where the cell goes. On `check` of the
   compiler 5.7% of allocations (5.1% of bytes) never leave the function that
   made them, and another 5.1% (3.6% of bytes) are returned to a caller that
   drops them. Stack allocation could reach the first group; the second needs
   inlining or unboxed returns first. The largest single site is 2.5% of
   allocations.

## Method and controls

All runs on the shared box (12 cores, load 5 to 14 during the series), so
instruction counts back every direction and CPU-seconds are medians of
interleaved runs. Every run was held in a memory-capped scope
(`systemd-run --scope -p MemoryMax=…`). Output identity: every arm's stdout was
compared with its baseline's and was identical in every run reported here.

Workloads:

- `check`: `medaka check compiler/driver/medaka_cli.mdk` (the CLI's whole
  import graph).
- emitter: the emitter on `stdlib/runtime.mdk stdlib/core.mdk
  compiler/driver/medaka_cli.mdk compiler stdlib` with `MEDAKA_CORE_LINT=0`,
  writing the whole compiler's IR.
- small: `medaka check stdlib/list.mdk`; medium:
  `medaka check compiler/types/tc_infer.mdk`.

### Generational mode

[generational-barrier.patch.txt](generational-barrier.patch.txt) on
`6602904113`. `MEDAKA_GC_GENERATIONAL=1` turns the mode on, `=N` turns it on
once N MiB of heap blocks are in use after a collection. Same binary, mode off
against on, interleaved, medians. What it took, each a measured step:

- libgc hands back one cell per refill under manual dirty bits; a vendored
  patch restores a full list, and makes a partial collection mark from a
  quarter-full stack (upstream overflowed it and rescanned the heap).
- Every inline free list is dropped at `GC_EVENT_MARK_START`.
- The barrier dirties only marked (old) cells; dirtying every written cell left
  half the heap dirty.
- A tail-construction fill skips the barrier when no collection has run since
  the cell it fills was allocated.
- `LOG_PHT_ENTRIES=21`.

Controls: output identical in every arm; under `GC_FREE_SPACE_DIVISOR=40`
(3,039 collections) output identical; with the barrier compiled out
(`MEDAKA_GC_GEN_NOBARRIER=1`) the same run dies with a non-exhaustive match in
`stdlib/map.mdk`, so the barrier is what keeps it correct.

### Shadow reference counts

The pass is [instrument.py.txt](instrument.py.txt), the statistics runtime
[medaka_shadow_rc.c.txt](medaka_shadow_rc.c.txt), the timing runtime
[medaka_shadow_rc_time.c.txt](medaka_shadow_rc_time.c.txt) with
[its header](medaka_shadow_rc_time.h.txt), and the hooks in
`runtime/medaka_rt.c` are
[shadow-count-runtime-hooks.patch.txt](shadow-count-runtime-hooks.patch.txt).

Pipeline: emit the compiler's IR; hoist allocas; `opt-21
-passes=mem2reg,early-cse`; insert the operations; `opt-21 -passes=verify`;
link with a runtime built `-DMDK_SHADOW_RC`
([srcprep.sh.txt](srcprep.sh.txt), [srcarm.sh.txt](srcarm.sh.txt),
[srclink.sh.txt](srclink.sh.txt), [srcall.sh.txt](srcall.sh.txt)). The scripts
name machine-local scratch paths.

- **Counts.** One 32-bit entry per 16 bytes of heap in a table beside it. Boehm
  still frees. A count that reaches zero marks the entry dead and releases the
  cell's children; any later operation on that cell is counted as an error.
- **Three policies.** `--owned`: every parameter owned, the callee releases it
  (Koka's default). `--lean`: Lean 4's `InferBorrow` rules over the whole
  program (a parameter starts borrowed and becomes owned when it is stored,
  passed to an unknown callee, could be reused, or reaches an owned parameter).
  Default: Lean's rules without "a field is owned, so its cell is owned"; a
  field read out of a borrowed cell is itself borrowed. The pass has no types,
  so whether such a cell is a `Ref` or an array, whose fields can change under
  the borrow, is tested at run time.
- **Take.** The last use of a cell whose fields were read is a `take`: if the
  cell is unique its fields move to the reader and the cell is released without
  touching them, else the count falls by one. `--fuse` moves the copies of the
  fields after that test, so a unique cell copies nothing.
- **Reuse.** A unique cell released by `take` leaves its size in a slot of the
  activation; an allocation of the same size later in the same activation
  counts as served by reuse. One slot, matched dynamically: an upper bound for
  a static pairing.
- **Ground truth.** At every collection the runtime compares its counts with
  the collector's marks. A cell counted live that the collector did not mark is
  garbage the counts cannot free; references among such cells are withdrawn and
  the rest classified by Tarjan's algorithm into cycles and what hangs behind
  them. A cell left with a count no garbage explains would be a fault in the
  model: there were none.
- **Runtime functions.** A hand-written table says, for each C entry point,
  whether it allocates, borrows its arguments or keeps them. A result that is a
  counted cell from a function listed as returning none is reported.

Timing build: the same instrumented IR with `--fuse --time` (no statistics, no
reuse slot), the operations of the timing runtime compiled to IR and linked
into the program's module with `llvm-link-21` so they are inlined, `clang -O2`
([srctlink.sh.txt](srctlink.sh.txt), [srctarm.sh.txt](srctarm.sh.txt),
[srctime.sh.txt](srctime.sh.txt)). The baseline is the uninstrumented IR with
the same allocator wrappers and empty operations (`-DMDK_SRC_TIME_NULL`). The
timed arm frees exactly the cells the statistics build frees (339,184,200 on
`check`, 4,071,396 on the small check).

### Heap sizing

The `./medaka` built from `6602904113`, each setting from the environment
([gcsweep.sh.txt](gcsweep.sh.txt), settings in
[raw/heap-sizing-settings.txt](raw/heap-sizing-settings.txt)): one run with
`GC_MARKERS=1 GC_PRINT_STATS=1` for instructions and the collection count, then
three runs with the default markers for CPU-seconds, wall-clock and peak RSS,
settings interleaved.

### Retention census, referrers and the allocation census

`sh test/retain_census.sh` on `9c676fa726` with this PR's change, in a
memory-capped scope. The referrer runs used `RETAIN_REF_SITES` with the sites of
one allocating function ([whoholds.sh.txt](whoholds.sh.txt) for the later ones).
`sh test/alloc_census.sh` on the same commit gave the escape classes.

### Marker threads

`./medaka` of `9c676fa726` with `GC_MARKERS` at 1, 2, 3, 4, 6 and unset (12 cores,
so 11 helper threads), four interleaved runs of each on both checks
([gcmark.sh.txt](gcmark.sh.txt)). Other sessions held the box's load between 8
and 20 during these runs.

### Stamping contexts without the entry cells

Base `9c676fa726` against the same tree with the change to
`compiler/types/tc_state.mdk` and `compiler/types/tc_stamp.mdk`, each binary in
its own worktree, runs interleaved, `GC_MARKERS=1`
([ab.sh.txt](ab.sh.txt), [abtab.py.txt](abtab.py.txt)). Live data per
collection is the collector's own `In-use heap` line under `GC_PRINT_STATS=1`
([gcstat.py.txt](gcstat.py.txt)), which counts no census header.

## Results

### Generational mode, off against on

| Workload | Markers | CPU-seconds | Peak RSS | Wall-clock |
|---|---|---:|---:|---:|
| `check` | one | −16% (instructions −8%) | 2,196 → 1,520–1,590 MB | |
| `check` | default | −15% | −28% | 16.0 → 16.4 s |
| emitter | one | −8 to −11% | −7% | |
| emitter | default | −5% | −8% | 44.1 → 47.3 s |
| medium check | default | unchanged | −33% | |

On the 2026-11-10 benchmark programs the mode always on costs 8 to 41% more
instructions on the allocating ones (collections double); switched on at 64 MiB
it leaves all of them unchanged.

### Shadow reference counts

Plain compiler from the same IR, one marker: `check` 65.0 G instructions,
25.3 CPU-s, 2,173 MB heap, 15 collections; emitter 164.1 G, 69.0 CPU-s,
4,141 MB, 22 collections.

| | `check` owned | lean | default | emitter owned | lean | default |
|---|---:|---:|---:|---:|---:|---:|
| Cells allocated (M) | 357 | | | 737 | | |
| Count updates (M) | 4,745 | 3,200 | 2,584 | 10,887 | 5,860 | 5,145 |
| Count updates per cell | 13.3 | 9.0 | 7.2 | 14.8 | 8.0 | 7.0 |
| Operations on a word that is not counted (M) | 1,812 | 1,510 | 1,448 | 3,472 | 2,630 | 2,537 |
| Field reads a borrow made free (M) | 0 | 767 | 1,081 | | | |
| Cells unique when taken | 15.2% | 21.0% | 30.2% | 14.4% | 21.7% | 27.9% |
| Allocations served by reuse | 16.0% | 15.9% | 15.4% | 16.6% | 16.6% | 16.3% |
| Cells freed by counting | 95.0% | | | 96.7% | | |
| Peak live by count (MB) | 702 | | | 2,025 | | |
| Collector heap at that moment (MB) | 2,150 | | | 3,839–4,082 | | |
| Garbage the counts cannot free (MB) | 66 | | | 639 | | |
| Cycles, all through closures only | 25,375 | | | 223,592 | | |
| Operations on a dead cell | 0 | 0 | 0 | 0 | 0 | 0 |

Full tables: [check](raw/shadow-count/table_check.txt),
[emitter](raw/shadow-count/table_emit.txt),
[small check](raw/shadow-count/table_list.txt); per-run reports beside them.
`--fuse` cut copies on counted cells by 13% on `check` (1,330 → 1,154 M).

Cycles: every one is two to four closures, mutually recursive local functions
used as values (`levelsBelow` and `levelsFrom` in `compiler/types/tc_groups.mdk`
account for all 603 on the small check). None goes through a `Ref` or an array.
The memory is mostly what hangs behind them: 2.8 MB in the cycles and 62 MB
behind on `check`.

Timing, counting against the empty-operation baseline
([raw/timing-table.txt](raw/timing-table.txt), runs in
[raw/timing.txt](raw/timing.txt)):

| Workload | Markers | Policy | Instructions | CPU-seconds | Wall-clock |
|---|---|---|---:|---:|---:|
| `check`, n=5 | one | default | 70.9 → 175.3 G (+147%) | 22.2 → 39.5 (+78%) | 22.6 → 39.7 s |
| `check` | one | lean | +153% | +81% | |
| `check` | one | owned | +174% | +92% | |
| `check`, n=5 | default | default | +146% | 24.6 → 46.0 (+87%) | 19.2 → 39.5 s |
| emitter, n=2 | one | default | 177.3 → 382.3 G (+116%) | 61.8 → 109.0 (+76%) | 62.6 → 109.9 s |
| emitter, n=2 | default | default | +115% | 64.5 → 107.8 (+67%) | 50.0 → 93.1 s |

Cycles of `check` by where they are spent (`perf record -e cycles:u`, one
marker; [baseline](raw/timing-profile-cycles-baseline.txt),
[counting](raw/timing-profile-cycles-counting.txt)):

| | Baseline | Counting | Added |
|---|---:|---:|---:|
| Total | 66.7 G | 121.2 G | 54.5 G |
| Collector (`GC_*`) | 22.2 G | 26.0 G | 3.8 G |
| Release walk over dead cells | | 18.4 G | 18.4 G |
| Program code, count operations inlined in it | 27.0 G | 55.0 G | 28.0 G |
| `mdk_alloc*` | 4.6 G | 7.0 G | 2.4 G |

The three policies differ by a factor of two in count updates and by 8% in
time. Without types the borrowing policies replace a count update with a
run-time test of whether the value was borrowed, so the harness pays about the
same per field read either way.

### Heap sizing

Against the default (divisor 1, headroom `min(3N, N + 512 MiB)`, 128 MiB
initial heap). `k` is the headroom factor (`MEDAKA_GC_HEADROOM`), `d` the
divisor (`GC_FREE_SPACE_DIVISOR`), `h` a fixed initial heap in MiB with no
headroom. Full table: [raw/heap-sizing-table.txt](raw/heap-sizing-table.txt).

| Setting | `check` collections | instructions | CPU-s | wall | peak RSS | medium check CPU-s | peak RSS |
|---|---:|---:|---:|---:|---:|---:|---:|
| default | 14 | 58.1 G | 21.1 | 15.6 s | 2,195 MB | 3.83 | 850 MB |
| k=2 | 16 | +1% | +7% | +9% | −2% | +13% | −25% |
| d=2 | 20 | +7% | +14% | +6% | −17% | +19% | −37% |
| k=1 | 26 | +15% | +28% | +10% | −23% | +25% | −50% |
| d=4 | 32 | +26% | +40% | +14% | −33% | +61% | −55% |
| d=2, k=1 | 44 | +47% | +74% | +23% | −43% | +94% | −62% |
| d=8 | 56 | +70% | +108% | +28% | −48% | +127% | −65% |
| d=3, k=1 | 62 | +80% | +145% | +54% | −49% | +165% | −67% |
| h=1536 | 10 | +3% | +8% | +5% | −19% | −11% | +97% |
| h=2048 | 7 | −4% | −13% | −10% | +3% | −3% | +162% |

`d=3, k=1` is libgc's own policy from the same initial heap: half the memory
for two and a half times the CPU.

### Marker threads

Medians of four runs against the default (11 helper threads).

| `GC_MARKERS` | `check` of the compiler: CPU-s | wall | medium check: CPU-s | wall |
|---|---:|---:|---:|---:|
| 1 | 21.3 (−6%) | 21.4 s (+21%) | 4.12 (−5%) | 4.17 s (+13%) |
| 2 | 22.2 (−2%) | 19.4 s (+10%) | 4.51 (+4%) | 4.14 s (+12%) |
| 3 | 22.0 (−3%) | 18.3 s (+4%) | 4.15 (−5%) | 3.67 s (−1%) |
| 4 | 22.4 (−1%) | 18.2 s (+3%) | 4.11 (−6%) | 3.54 s (−4%) |
| 6 | 22.1 (−2%) | 17.5 s (−1%) | 4.10 (−6%) | 3.54 s (−4%) |
| default | 22.6 | 17.7 s | 4.35 | 3.69 s |

Peak RSS is the same at every count. Helper threads buy about 4 s of wall-clock
on the large check for about 1 CPU-second, and nothing past four. The gate
harness already runs its compilers with one marker (`test/run_gates.sh`). On a
box this loaded the differences between 3, 4, 6 and 11 threads are inside the
spread of the runs. Rows: [raw/marker-threads.txt](raw/marker-threads.txt).

### Retention census of `check`, current `main`

Live bytes include the census's 8-byte header per cell.

| Bytes allocated | 1 GB | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Live (MB) | 150 | 317 | 465 | 519 | 575 | 623 | 676 | 722 | 425 |

The front end has loaded, parsed, desugared and resolved the whole graph by
3 GB; typechecking runs from there to 8 GB; the last census is after it.

| Allocated by | at 3 GB | at 8 GB (peak) | at the end |
|---|---:|---:|---:|
| Parser, parse engine, lexer | 145 MB | 145 | 145 |
| Desugar and the other front-end passes | 111 | 113 | 100 |
| Resolve | 57 | 57 | 2 |
| Token and name strings (`mdk_string_from_chars`) | 41 | 41 | 41 |
| Source text (`mdk_read_to_end`) | 14 | 14 | 14 |
| Typechecker (`types.*`) | 28 | 217 | 59 |
| `map` nodes | 44 | 93 | 36 |
| Other strings and arrays made by the runtime | 21 | 37 | 25 |
| Lists and the rest | 5 | 5 | 3 |
| Total | 465 | 722 | 425 |

Output: [raw/retain-census.txt](raw/retain-census.txt).

Of the 722 MB at the peak, 334 MB is gone at the last census. By allocating
function, the largest of what is live at the peak and not at the end:

| Allocated by | MB | Cells | Held until the graph ends by |
|---|---:|---:|---|
| `resolve.unqualExpr` | 41.1 | 1,240,000 | the resolved program |
| `tc_pat.recordLocalBind` | 21.2 | 482,000 | each module's `localBindRefs` cell |
| `tc_occurrence.pushSiteGoal` | 14.2 | 273,000 | the graph's goal list, which the drain reads |
| `map` nodes (`buildRange`, `bin`, `balanceL`, `balanceR`, `insert`) | 45 | 950,000 | name scopes and export indexes of resolve; about fourteen cells of each module's typecheck record |
| `typecheck.moduleSeedFor` | 10.8 | 336,000 | each module's `seedOut` cell |
| `tc_pat.inferPatNode` | 10.4 | 325,000 | the local-binder records and the schemes made from them |
| `tc_occurrence.pushPendingObl` | 9.8 | 222,000 | the graph's goal list |
| a lambda of `tc_module` (`mapLocalSchemes`) | 9.6 | 241,000 | each module's `localSchemesOut` cell |
| `tc_unify.quantifyFree` | 9.1 | 143,000 | the same schemes |

The cells of a module's typecheck record are reachable from the stamping
context the module queues for the end-of-graph drain (415 modules, one context
each). Referrer tables: [raw/retain-referrers.txt](raw/retain-referrers.txt).

### Stamping contexts without the entry cells

Pointer-bearing live data at each of the last collections of
`check compiler/driver/medaka_cli.mdk`, one marker:

| Collection | 10 | 11 | 12 | 13 | 14 | 15 |
|---|---:|---:|---:|---:|---:|---:|
| Base: live (MB) | 307 | 347 | 389 | 430 | 472 | none |
| Change: live (MB) | 302 | 331 | 365 | 400 | 429 | 270 |
| Base: heap (MB) | 1,264 | 1,536 | 1,664 | 1,808 | 1,920 | |
| Change: heap (MB) | 1,256 | 1,520 | 1,624 | 1,728 | 1,824 | 1,968 |

The change reaches its 15th collection at 9.79 GB allocated, shortly before the
run ends; the base's would fall after the end. That one collection costs what
the smaller live set saved:

| | Base | Change | |
|---|---:|---:|---:|
| `check` of the compiler: instructions | 58.60 G | 59.28 G | +1.2% |
| CPU-seconds (median of 4) | 22.38 | 22.11 | −1.2% |
| peak RSS | 2,129 MB | 2,146 MB | +0.8% |
| collections | 14 | 15 | |
| Medium check (`tc_infer.mdk`): instructions | 12.32 G | 12.22 G | −0.8% |
| CPU-seconds (median of 3) | 4.15 | 3.73 | −10% |
| peak RSS | 825 MB | 780 MB | −5.4% |
| collections | 8 | 8 | |
| live at the last collection | 121 MB | 109 MB | −10% |

The medium check's CPU-seconds spread over 0.6 s in the base arm, so the −10%
is not established; the instruction count and RSS repeat to four digits.
`check` prints the same bytes in both arms on both targets. Rows:
[raw/stamp-context-ab.txt](raw/stamp-context-ab.txt),
[raw/stamp-context-live.txt](raw/stamp-context-live.txt).

### Escape classes of `check`'s allocations

`sh test/alloc_census.sh`, `check compiler/driver/medaka_cli.mdk`: 319.0 M
allocations, 10.66 GB.

| Where the cell goes | Allocations | Bytes |
|---|---:|---:|
| Stored into another cell | 43.5% | 38.9% |
| Returned | 26.0% | 27.9% |
| Does not escape its function | 5.7% | 5.1% |
| Returned to a caller that does not let it escape | 5.1% | 3.6% |
| Passed to a callee that lets it escape | 4.3% | 4.6% |
| Passed to an unknown call | 1.8% | 2.1% |
| Allocated by the runtime's C code | 12.8% | 14.5% |

By kind: constructor and record cells 31%, list cells 26%, tuples 10%, `Some`
10%, closures 6%. The largest sites are `map.get`'s `Some` (8.1 M, 2.5%),
`map.balanceR` and `map.balanceL` (8.0 M and 6.9 M) and `List.andThen`'s cells
(two sites of 3.8 M). Output: [raw/alloc-census.txt](raw/alloc-census.txt).

## Evidence and validation

- Generational mode: output identity in every arm, the stress run and the
  no-barrier mutant above. Gates, goldens, `fmt` and `lint` were not run on the
  prototype.
- Shadow counts: `opt-21 -passes=verify` on every instrumented module; nine
  runs (three policies, three workloads) with stdout identical to the plain
  compiler, zero operations on a dead cell, zero cells left counted by a
  reference the model lost, zero cells excluded for an unknown runtime call or
  a count overflow. Two sample programs end with every counted cell freed.
- Timing: the timed arm's count of freed cells equals the statistics build's;
  stdout identical in all 60 timed runs.
- Heap sizing: stdout identical in all 80 runs.
- Stamping contexts: a `test` in `compiler/types/tc_stamp_test.mdk` holds a
  queued context to none of the three cells, and fails when the context is given
  the module's own; `medaka test` of `tc_state_test.mdk`, `tc_stamp_test.mdk` and
  `test/diff_compiler_lsp_test.mdk` (123 tests, hover included) pass; the
  self-processing golden of `types.tc_state` moves by the two changed
  signatures only.
- Census: `python3 test/alloc_census/report_names_test.py` passes; the
  instrumented and plain `check` print the same bytes, where before the change
  the instrumented run exited 1 with a non-exhaustive match in
  `compiler/support/stage_count.mdk`.

## Limits and follow-up

- **The count harness overstates the inline cost and understates the rest.**
  It works on untyped IR: about 60% of the 6.2 G inline operations it executes
  on `check` are tests on integers, on static cells and on borrow flags that a
  typed compiler would not emit, and a count in the cell header is cheaper to
  reach than the table. An estimate, not a measurement: the 28 G cycles of
  inline cost fall to about 10 G. Against that, the build frees nothing, so the
  cost of returning each cell to a free list is not in it, and the release
  walk does not shrink: every dead cell is visited once. That leaves about 28 G
  cycles spent to remove 22 G, on one thread where marking uses eleven.
- **Reuse is an upper bound**, and the VM (`runtime/vm`), Wasm and the process
  worker were not exercised by either count build.
- **Generational mode** is unfinished where listed above.
- **Heap sizing** was measured on two checks. The emitter's settings were set
  by the build-speed work and were not swept again.
- **Leads from the census, none acted on:**
  - `resolve.unqualExpr` rebuilds the whole tree of every module that declares
    an import alias, 159 of the compiler's 503 modules outside tests, changing
    almost none of it: 1.24 M nodes, 41 MB, live from resolve to the end of typechecking.
    `ast_walk.mapChildExprs` under desugar's sugar lowering rebuilds every
    expression node the same way: 1.62 M nodes, 54 MB, live to the end. A walk
    that returns its argument when no child changed needs either an
    `Option`-returning rewrite of each walker or a physical-equality primitive.
    The alias walk also fills the head of every constructor pattern and record
    expression, so the spine above each of those would still be rebuilt: the
    part that could be shared was not measured.
  - The trees of the whole graph stay reachable to the end of the run from the
    driver's own values and from the desugar memo
    (`moduleDesugarCacheRef` in `compiler/driver/diagnostics.mdk`), which
    spares a later call from desugaring a module again. Releasing a module's trees when its typecheck ends
    is the redesign #4090 describes; it would remove most of 355 MB.
  - The rest of what the stamping contexts hold. After this PR a queued context
    still shares about a hundred cells with its module's record. The drain reads
    some of them (an experiment that queued an empty record failed with an
    evidence hole in the stdlib), and for each of the others the claim that
    nothing the drain runs reads it rests on the drain's call graph. The goals
    themselves, about 40 MB, are the drain's input. A `check` builds no tree,
    yet it still generalizes every local binder for hover and queues every
    binder's type for the emitter's runtime-type table.
  - 839,000 strings made by `mdk_string_from_chars` are live from parsing on:
    41 MB. Their callers were not traced; if they are one per token, interning
    would reduce them to the distinct spellings.
  - 885,000 source-location records are live: 57 MB.
