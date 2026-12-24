# Collector alternatives screened: generational mode, reference counts, heap sizing

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** three rejected or parked attempts and one repaired tool. Boehm's
generational mode with a write barrier saves CPU and memory on `check` but not
wall-clock, and is parked. Reference counting would cost more CPU than the
collector it replaces. No heap-sizing setting returns memory cheaply. The
retention census (`make retain-census`) failed on `main` and is repaired here.
**Sources:** `main` `6602904113535b0d9d127db83ceb04755e1a4e35` for the three
screens, with the prototypes attached as patches and sources (none is merged).
`main` `9c676fa7261c97d7d9e9b7b1ff978f947aaf9d5c` for the census.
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
   typechecking starts, and typecheck state adds 250 MB by the peak of 722 MB.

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

### Retention census

`sh test/retain_census.sh` on `9c676fa726` with this PR's change, in a
memory-capped scope. The referrer runs used `RETAIN_REF_SITES` with the sites of
one allocating function.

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
    `ast_walk.mapChildExprs` under desugar's binder stamping rebuilds every
    expression node the same way: 1.62 M nodes, 54 MB, live to the end. A walk
    that returns its argument when no child changed needs either an
    `Option`-returning rewrite of each walker or a physical-equality primitive.
  - The trees of the whole graph stay reachable to the end of the run from the
    driver's own values and from the desugar memo
    (`moduleDesugarCacheRef` in `compiler/driver/diagnostics.mdk`), which
    spares a later call from desugaring a module again. Releasing a module's trees when its typecheck ends
    is the redesign #4090 describes; it would remove most of 355 MB.
  - `tc_pat.recordLocalBind` keeps a record of every local binder for hover
    (241,000 records, 21 MB at the peak) on a plain `check` that never reads
    them.
  - 839,000 strings made by `mdk_string_from_chars` are live from parsing on:
    41 MB. Their callers were not traced; if they are one per token, interning
    would reduce them to the distinct spellings.
  - 885,000 source-location records are live: 57 MB.
