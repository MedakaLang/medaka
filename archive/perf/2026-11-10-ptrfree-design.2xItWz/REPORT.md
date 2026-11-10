# An inline allocation path for pointer-free cells (#5060)

**Status:** CLOSED RECORD.
**Date:** 2026-11-10
**Outcome:** design chosen: candidate (c), per-thread PTRFREE free lists marked from a
push-other-roots callback. Prototype `ptrfree_roots` measured; no ship decision here.
**Sources:** base `408dbc851977da1be0e707bcd355f2482308e3f4` (sprint `alloc-size-and-kind`); the
arms are patch functions in `scripts/perf_alloc/arms.py` (`ptrfree_roots`, `ptrfree_kind` and their
mutants) applied to that commit's `runtime/medaka_rt.c`.
**Related work:** #5060 (pointer-free cells skip the inline free lists), #5074, epic #5058.

## Conclusion

Use **candidate (c)**. Pointer-free cells below `MDK_ALLOC_INLINE_LIMIT` (385 bytes) come from
per-thread inline free lists of the ordinary `GC_I_PTRFREE` kind. A thread's list heads sit in an
uncollectable block, and every such block is chained on one global list. A callback installed with
`GC_set_push_other_roots` first calls the previous callback, then walks every block's lists while
the world is stopped and scans each listed cell's link word with `GC_push_all_eager`. The hit path
is `mdk_alloc`'s hit path without the store that clears word 0: 14 instructions, identical code
otherwise.

On `mandel` the prototype cuts user instructions by 43.1% (3.008 G to 1.712 G, two runs agree to
0.1%). Cycles fall 3.0% and 5.3%, and CPU seconds fall 3.3% and 7.9%. Allocator plus collector cost
per float box falls from about 64.6 instructions to 33.8 (callgrind). `wordfreq` instructions fall
8.7%, peak RSS does not move, and `listsum` is unchanged. Digests are equal everywhere. The
stress gate is green on the arm and red on its seeded mutant.

Candidate (b), a private kind whose descriptor traces word 0, is also sound and has the same hit
path. It loses on measurement: libgc counts a kind with a non-zero descriptor as pointer-bearing
when it paces collections, and it puts every such cell on the mark stack. On `wordfreq`, peak RSS
grows 62-65%, the mark stack overflows 891 times, and CPU rises 8-16%.

## The mechanism, point by point

**(i) What keeps list cells 2..n alive.** The chain from a scanned root is as follows:

1. Each allocating thread's head block comes from `GC_malloc_uncollectable` and is
   `(GC_TINY_FREELISTS + 1)` words. Per `/usr/include/gc/gc.h:535-538`, such a block "is scanned
   for pointers to collectible objects … even if it does not appear to be reachable". Scanning
   word `g` marks list `g`'s first cell, so cell 1 is marked.
2. In the prototype, `mdk_atomic_blocks` is a static global. Each new block is pushed onto it with
   one CAS, linked through the block's last word, and blocks are never unlinked. The callback walks
   that chain. For every slot it follows the links and calls
   `GC_push_all_eager(p, p + 8)` on each listed cell. `gc_mark.h:296-301` documents that call
   as "Push everything in the given range onto the mark stack … GC_push_all_eager also ensures
   that stack is scanned immediately". Scanning cell k's link word marks cell k+1. A pointee of
   kind PTRFREE is only marked, never pushed, so the walk needs no mark-stack space. The probe
   holds 261,632 cells on one list without overflow.
3. The callback calls the previous callback first. `gc_mark.h:307-312` says "A client supplied
   procedure should also call the original procedure". In this libgc the original is
   `GC_default_push_other_roots`, a local symbol in `libgc.a` (`nm`). Pushing the thread stacks
   from it is my reading of libgc; I did not check it against libgc's source. The probe and the
   gate both run with the chain in place.

The chain is the same for every thread kind. The main thread and the `GC_pthread_create`
program worker (`runtime/medaka_rt.c` `main`) each register their own block on their first
pointer-free refill. The process submission worker (`runtime/medaka_process.c:640`) calls no
allocator (sprint §4), so it never creates a block, and its stack is covered by the previous
callback as before. A thread that allocates later registers on its first refill. A block is
registered (CAS) before it is stored into the thread-local variable, and before any list in it is
filled, so a stop mid-registration sees only empty lists. Evidence: the probe
`retention.c` fills one list per thread, on the main thread and on a `GC_pthread_create` worker,
then runs collections and churns the same kind. In `eager` mode, 15,616 and 261,632 cells per
list stay intact with 0 collisions, also under `GC_MARKERS=4`. The PTRFREE control (`ptrfree`
mode, the head-only list) gives BROKEN with 664,440 collisions.

**Stopped in the middle of a pop.** The hit path does `next = *r; *slot = next; return r`, and
`*slot = next` is one aligned 8-byte store. Before that store the walk starts at `r`, and `r`'s
link still points at `next`. After it, the walk starts at `next`. Both states keep the whole list
reachable. This is why the hit path must **not** clear word 0 as `mdk_alloc` does: clang may sink
`*r = 0` above `*slot = next`. A thread stopped between the two stores would then leave the slot
at `r` with a null link. `next` would be held only by a register, and for a PTRFREE cell that marks
`next` but not the cells behind it. `GC_FAST_MALLOC_GRANS` has the same rule for PTRFREE: its init
argument is `(void)0` (`gc_inline.h:186-187`).

**(ii) Word 0 at a collection.** The collector traces no word of a pointer-free cell. Only the
callback scans word 0, and only for cells that are on a list at that moment. For those cells word 0
is the link, a heap cell or 0. A cell that has been handed out may hold any of the following in
word 0:

- a stale link, until its caller writes it;
- a tag (String 1, Float 2, the U64, I64 and byte-block headers);
- a raw count (`mdk_string_to_chars`) or raw bytes (`mdk_string_from_utf8_bytes`, `mdk_debug_*`).

None of these is traced, so a stale or reused cell causes no false retention. A stack word that
still points at a listed cell marks a cell the list already holds.

**(iii) The `allockind("alloc,uninitialized")` contract** (`compiler/backend/llvm_preamble.mdk:117-122`)
still holds:

- *uninitialized*: the payload is stale and word 0 is a stale link, which is exactly the
  unspecified content the attribute promises.
- *noalias*: once `*slot = next` runs, no list reaches the cell. The runtime keeps no other pointer
  to it.
- *align 8 / allocsize(0)*: cells are whole 16-byte granules of at least `n` bytes.
- *alloc-family*: nothing frees a cell explicitly.

LLVM deleting an unused call leaves the list untouched. Callers already fully initialise the
cell, because `GC_malloc_atomic` does not zero either.

**(iv) A libgc that is not 8.2, or is built differently.**

- *Not 8.2*: the hit path copies 8.2's free-list encoding, so the design keeps `mdk_alloc`'s
  version guard. Under `#else`, `mdk_alloc_atomic` stays `mdk_gc_stress_tick(); GC_malloc_atomic`
  and no callback is installed.
- *`GC_ALL_INTERIOR_POINTERS=1`*: the refill checks `mdk_inline_alloc_ok`, so no list is ever
  filled and the callback walks nothing. Shown by the gate's interior-pointer pass on the arm.
- *Incremental or generational mode* (`GC_ENABLE_INCREMENTAL=1` in the environment, read
  inside `GC_INIT`): this was not measured. The callback's guarantee is per mark cycle, and a list
  refilled between increments is not shown to be covered. The design therefore requires one more
  guard that the prototype lacks: after `GC_INIT`, set the inline pointer-free path off when
  `GC_is_incremental_mode()` (`gc.h:889`) reads 1. The runtime never calls
  `GC_enable_incremental` itself.
- *Manual-VDB builds*: the `GC_end_stubborn_change` argument in `mdk_alloc`'s comment applies
  unchanged.
- *Parallel markers*: the callback runs during root pushing. The gate ran with libgc's default
  marker count on a 12-core box, and the probe ran with `GC_MARKERS=4`, both green.

**(v) Per-thread lifetime.** A block is never freed or unlinked. Each thread that allocates
pointer-free cells keeps:

- 26 words of uncollectable block;
- the cells on its 25 lists, at most one `GC_generic_malloc_many` batch per class (about one heap
  block per class);
- one link in the chain, which every collection walks.

This is the same per-thread leak `mdk_alloc`'s NORMAL lists already have, plus the walk. Today
that means two threads. If short-lived allocating threads appear, the implementation needs a
thread-exit hook that empties and unlinks the block. Walk cost on `mandel`: `GC_push_all_eager`
self cost is 4,420,601 instructions on the arm against 4,385,297 on base, across 510 collections,
so about 70 instructions per collection.

**(vi) `MDK_GC_STRESS`.** The hit path does not tick; the pointer-free refill does, as
`mdk_alloc_refill` does. A forced collection therefore runs when one class of one thread's list
has just run dry. Every other class, and every other thread's lists, still hold cells, so the
callback's retention is exercised. The seeded mutant `mut_ptrfree_roots_unpushed` is the arm with
the callback not installed, so it is head-only, with the same refill-only cadence. The gate goes
red on it: `word_counts` prints 100432 against 100560. The knob still reaches this retention.
Collections under N=1 rows are now less frequent for pointer-free-heavy programs. That is the
price of the shorter hit path, the same price `mdk_alloc` already pays.

**(vii) Why the other candidates lose.**

- **(a) `GC_generic_malloc_many(lb, PTRFREE, &list)` alone** is the refill primitive, not a
  retention mechanism. `gc_inline.h:68-69` reads: "The caller must make sure that *result is
  traced even if objects are ptrfree." Both (b) and (c) use it on refill.
- **(b) private kind, descriptor `8 | GC_DS_LENGTH`** (`GC_new_kind`, `gc_mark.h:183-191`) is
  sound. Its probe gives intact lists with 0 collisions, and the gate is 22 rows, 0 failing; its
  mutant `mut_ptrfree_kind_untraced` is red with 100450. It is rejected on measurement.
  `wordfreq` RSS is +62.4% and +64.9%. With `GC_PRINT_STATS`, the heap grows from 34,244 KiB to
  55,948 KiB, and in-use is reported as "12746 KiB pointers + 3 KiB other" where base reports
  "6499 KiB pointers + 6251 KiB other". libgc paces a kind with a non-zero descriptor as
  pointer-bearing, so collections fall from 15 to 9. Every live string becomes a mark-stack entry:
  891 "Mark stack overflow" events against 0, and the average marking time goes from 2 ms to
  5 ms. A long list of strings or floats needs mark-stack depth proportional to its length.
- **(c) with `GC_push_all` per link word** aborts: "Unexpected mark stack overflow", exit 134,
  at 31,232 listed cells. Root pushing does not tolerate one entry per cell.
- **(c) with `GC_set_mark_bit` per cell** survives the probe, but its correctness depends on mark
  bits not being cleared after root pushing. No installed header states that; `gc_mark.h:290-294`
  says only "The caller must hold the allocation lock". It was not chosen, because the eager scan
  rests on a documented call.
- **(d) libgc's own thread-local PTRFREE lists.** `GC_malloc_atomic` goes to `GC_malloc_kind`
  (`gc_inline.h:76-77`), and that path costs 45.1 instructions per float box before refills
  (callgrind: 2,270,588,706 inclusive less 685,287,931 in `GC_generic_malloc_many`, over
  35,173,239 calls). Those lists are kept alive by `GC_mark_thread_local_free_lists` /
  `GC_set_fl_marks`. `readelf -s libgc.a` shows those symbols, and `GC_thread_key`, as GLOBAL. No
  installed header declares any of them (`grep -rl` over `/usr/include/gc` finds nothing), and
  the list layout (`thread_local_freelists`, `DIRECT_GRANULES` encoding) is private. Reaching
  them would bind the runtime to an undeclared ABI, so this candidate is not reachable through
  public API.
- **Floats through `mdk_alloc` (NORMAL)** was not prototyped. It would scan the double payload
  conservatively, which risks false retention, and it covers only 16-byte cells, not strings.

## Method and controls

Arms were built with `python3 scripts/perf_alloc/arms.py --root <tree> --work <scratch> --progs-only
base ptrfree_kind ptrfree_roots …`, with `MEDAKA_CODEGEN_JOBS=4` and `nice`. Each arm is its own
`MEDAKA_ROOT` symlink farm with a patched runtime copy. Measurement used
`scripts/perf_alloc/measure.py --workloads <w> --rounds R base ptrfree_kind ptrfree_roots`:

- arms interleave every round;
- 5 reps per round;
- `perf stat -e instructions:u,cycles:u`;
- `GC_MARKERS=1`;
- instructions are the median, cycles and CPU seconds the minimum, RSS the maximum.

Callgrind ran on `mandel` with `GC_MARKERS=1`; the call counts come from the callgrind out file.
The heap statistics come from `GC_PRINT_STATS=1` runs of `wordfreq`. The probe is `retention.c`,
compiled with clang -O2 against `/usr/lib/x86_64-linux-gnu/libgc.a` (8.2.8); its output is in
`retention.out`. There is no libgc source on the box, so the libgc claims rest on the installed
headers, symbol tables and these probes.

## Results

| Workload | Metric | base | ptrfree_kind (b) | ptrfree_roots (c) |
|---|---|---:|---:|---:|
| mandel, run 3 (3 rounds) | instructions | 3,007,011,270 | -41.3% | -43.1% |
| | cycles (min) | 614,419,585 | -3.0% | -3.0% |
| | CPU s (min) | 0.241 | -2.1% | -3.3% |
| | peak RSS MiB | 18.5 | +0.5% | +0.0% |
| mandel, run 4 (3 rounds) | instructions | 3,007,795,065 | -41.3% | -43.1% |
| | cycles (min) | 612,558,400 | -1.3% | -5.3% |
| | CPU s (min) | 0.252 | -6.3% | -7.9% |
| | peak RSS MiB | 18.6 | -0.5% | -0.5% |
| wordfreq (3 rounds) | instructions | 1,002,169,694 | +2.2% | -8.7% |
| | cycles (min) | 413,278,220 | +5.5% | -8.7% |
| | CPU s (min) | 0.164 | +7.9% | -7.3% |
| | peak RSS MiB | 38.7 | +64.9% | -0.5% |
| listsum (3 rounds) | instructions | 1,679,370,037 | -0.3% | +0.0% |
| | cycles (min) | 437,862,939 | +1.1% | +0.1% |
| mandel (callgrind) | allocator + collector instr per float box | 64.6 | 35.3 | 33.8 (14.0 hit + 19.8 refill and collections) |

All digests are equal (mandel `3de1176abaa5`, wordfreq `0c275967553b`, listsum `fc31a36ba393`).
Single-round runs of wordfreq and listsum (runs `other` and `run5other` in `measure.json`) showed
±12-18% cycle swings on `listsum`, a program with no pointer-free cells. Read those single-round
cycle numbers as box noise.

The base per-box figure is 64.6, not the ~81 of the 2026-11-10 baseline report. That report
measured before the padding flip. 64.6 is `GC_malloc_kind`'s inclusive cost over its call count;
the 1-3 instructions of the wrapper are excluded.

## Evidence and validation

- `measure.json`: every measure.py run, plus the callgrind and heap-statistics figures quoted above.
- `retention.c` and `retention.out`: the libgc probe in every mode.
- Stress gate (`MEDAKA_ROOT=<arm>/root MEDAKA_BIN=<tree>/medaka sh test/diff_compiler_gc_stress.sh`):
  - `ptrfree_roots` 22 rows, 0 failing, including every `GC_ALL_INTERIOR_POINTERS=1` pass;
  - `mut_ptrfree_roots_unpushed` 1 failing (`word_counts` 100432);
  - `ptrfree_kind` 0 failing; `mut_ptrfree_kind_untraced` 1 failing (`word_counts` 100450);
  - sentinel `mut_ptrfree_head_only` 2 failing (100501 under STRESS=20, 100569 under interior
    pointers).
- Not run: the `check` and `emit` workloads (compiler-scale programs), macOS, a non-8.2 libgc, and
  `GC_ENABLE_INCREMENTAL=1`.

## Limits and follow-up

This records direction only, on three small programs; the implementation slice owes the
compiler-scale numbers. The prototype does not yet have three pieces the design requires: the
`GC_is_incremental_mode()` guard, a rewrite of the runtime comment that ends "...would lose all but
its head", and the gate's seeded-mutant reference moving to `mut_ptrfree_roots_unpushed`. The
prototype's `mdk_alloc_atomic` is `noinline`, as `mdk_alloc` is. Whether boxing helpers gain from
inlining it was not measured. On mandel, instructions fall 43% but cycles fall only 3-5%, so the
float-heavy loop is not instruction-bound after this change.
