# Emitted cells come from a kind libgc does not clear: mapbench −8.3%, check −3.4%

**Status:** CLOSED RECORD.
**Date:** 2026-12-18
**Outcome:** improvement. Constructor, closure, dictionary and array cells that
emitted code allocates no longer pay for libgc zeroing their blocks. `mapbench`
−8.3%, `listsum` −4.6%, `hashbench` −2.8%, `listops` −2.2%, `bintrees` −1.7%,
`typeclass` −1.6%, `exprsimp` −1.2% of instructions; `medaka check` of the
compiler −3.4%. No benchmark moves the other way by more than noise.
**Sources:** suite baseline `1523f7f086` (the sigaltstack commit); self-check
baseline `c62ffa622e` (`main`); candidate is the commit that adds this report.
**Related work:** [the alternate stack is not a GC root](../2026-12-18-sigaltstack-root.qmc6uf/REPORT.md),
the step before this one on `listsum` and `exprsimp`, the two allocation-heavy
gaps in the [2026-12-15 gap table](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md).

## Conclusion

Every word of a constructor, closure, dictionary or array cell is stored by
the code that allocates it, before its next allocation. libgc's normal kind
zeroes each cell anyway: a block is cleared when it is carved into a free list,
and that clearing is most of a refill (`GC_build_fl` was about 1,180 of the
2,300 instructions a `listsum` refill cost). The emitter now calls a new entry
point, `mdk_alloc_fields`, at those seven sites. It allocates from
`mdk_fields_kind`, a pointer-bearing kind created with clearing off, through
the same inline free-list scheme `mdk_alloc_atomic` uses. The IR declaration
says `allockind("alloc,uninitialized")`, so LLVM keeps every store; with
`"alloc,zeroed"` it would delete stores of zero.

An uncleared cell holds stale words, and a stale word the collector traces keeps
dead cells alive. Two kinds of stale word had to be closed off:

- **Padding.** A cell is a whole number of 16-byte granules, so a request of
  8 mod 16 bytes (a cons cell's 24) leaves the last word to no field. A census
  that poisoned every fresh cell found this the only unwritten word of a live
  cell. The allocator clears each cell's last word; when a field owns it, the
  caller's store follows. Without that clear, `exprsimp`'s heap grew from 2 MiB
  to 33 MiB and the program ran 13.6% slower.
- **Listed cells.** A cell waiting on a free list is all stale. The list heads
  live in `calloc`'d blocks the collector never scans, and a collection-start
  callback (`GC_set_start_callback`) empties every list, so their cells are
  swept like any other unreachable cell.

Two TRMC sites (`emitTrmcCtor`, `emitGDispCells`) hand a cell's tail field to a
later iteration to fill. They now store 0 there first; the zeroed allocator
used to supply it.

## Method and controls

- Benchmarks: each 2026-11-10 benchmark built by `./medaka` of this tree at
  the baseline and the candidate, run once for output identity and three times
  per arm under `perf stat -e instructions:u` with `GC_MARKERS=1`, ASLR off;
  medians reported. The harness is the sigaltstack report's
  [suite_ab.sh](../2026-12-18-sigaltstack-root.qmc6uf/suite_ab.sh), with that
  report's [bench_renames.sh](../2026-12-18-sigaltstack-root.qmc6uf/bench_renames.sh)
  for the stdlib names renamed since the suite was written (fixed here to rename
  `setInPlace` only when it comes from `hash_map`; `sieve` uses `array`'s).
- Self-check: `medaka check compiler/driver/medaka_cli.mdk`, same conditions.
  The two compilers must check the **same workload**: see the trap below.
  Measured both ways: each arm in its own clean worktree at paths of equal
  length, under 8 environment-padding sizes per arm; and `main`'s binary
  copied into this worktree beside the candidate, three runs each.
- Retention: `GC_PRINT_STATS=1`, the largest heap size reported over the run.
- Emitter changes need two rebuilds before measuring (benchmark-emitter skill);
  each candidate was rebuilt twice.

## Results

| Program | Before | After | Change | Output |
|---|---:|---:|---:|---|
| mapbench | 704,729,124 | 646,494,587 | −8.26% | same |
| listsum | 1,535,841,504 | 1,464,620,540 | −4.64% | same |
| hashbench | 136,577,847 | 132,823,662 | −2.75% | same |
| listops | 661,953,278 | 647,456,782 | −2.19% | same |
| bintrees | 1,353,473,565 | 1,330,910,113 | −1.67% | same |
| typeclass | 977,862,128 | 962,715,750 | −1.55% | same |
| exprsimp | 1,486,486,176 | 1,468,037,460 | −1.24% | same |
| wordfreq | 820,865,483 | 817,541,069 | −0.40% | same |
| nqueens | 1,074,599,402 | 1,071,564,718 | −0.28% | same |
| startup | 725,658 | 728,391 | +0.38% | same |
| closures, collatz, fib, mandel, sieve | | | within ±0.01% | same |

Self-check, against `main` (which also lacks the sigaltstack commit):

| Comparison | `main` | Candidate | Change | Collections |
|---|---:|---:|---:|---|
| Clean worktrees, equal-length paths, mean of 8 layouts | 77,627M | 74,976M | −3.41% | 29 / 29 |
| Both binaries in this worktree, median of 3 | 82,413M | 79,652M | −3.35% | 31 / 30 |
| Clean worktrees, `GC_INITIAL_HEAP_SIZE=8 GiB` (median of 5) | 57,861M | 57,021M | −1.45% | |

The 8 GiB row shows the part of the saving that is not collection work: with
the heap that large, `check` hardly collects, and what remains is the cheaper
refill.

## Rejected variants

- **Mark listed cells instead of dropping them.** A push-other-roots callback
  set the mark bit of every cell on a list, so the collector kept them without
  tracing their stale words. Self-check: 78,680M, +1.36% over `main`. When
  libgc's mark stack overflows it rescans marked cells' contents, so a cell
  marked untraced is traced after all, and the self-check heap overflows often.
- **Clear the whole cell in the allocator.** Self-check 81.5G. Clearing
  per cell on the hot path costs more than libgc's block-at-a-time clear.
- **Leave the padding word.** `exprsimp` +13.6% from retention (above).
- **A larger initial heap** (`GC_INITIAL_HEAP_SIZE`, 8 to 64 MiB) is no default
  win: `listsum` and `typeclass` get worse, `mapbench` and `listops` better at
  64 MiB.

## Measurement trap: the checked tree's path moves `check` by 6%

Comparing this worktree's compiler against `main` built in a scratch worktree
showed +0.5% to +2.5%, the opposite sign. The two were not checking the same
input: the compiler's strings carry the absolute paths of the files it reads,
this worktree's path is longer, and the extra bytes push `check` over one more
collection threshold (30 collections against 29). The longer path costs
4.7 G instructions with the candidate and 4.8 G with `main`, almost all of it
those extra collections. Run on the same tree, the two compilers differ by −3.4% at every
path tried. Environment size, by contrast, moved neither arm. Compare compilers
on the same tree, or at paths of equal length.

## Evidence and validation

- `diff_compiler_gc_stress` has a new row, `stale_words`, that builds,
  differentiates, simplifies and drops expression trees and fails when the heap
  exceeds 8 MiB (2,172 KiB as built). Seeded mutants in
  `scripts/perf_alloc/arms.py`, each run against the gate:
  `mut_fields_padding_kept` (no padding clear) is red on the heap bound
  (16.9 MiB); `mut_fields_lists_kept` (no start callback) is red on three rows
  with wrong output, a hang and a crash.
- The change moved where `MDK_GC_STRESS` collections land, and
  `mut_ptrfree_skip_top`, red on `main`, went green: `string_sizes` caught it
  only at some cadences. The row now runs at three (4, 5 and 6), each red on the
  mutant; `mut_ptrfree_roots_unpushed` stays red.
- Passed locally: `diff_compiler_gc_stress`, `diff_compiler_llvm_typed_ir`
  (62 goldens re-captured: one new `declare`, 16 renamed calls, one TRMC
  `store i64 0`), `diff_compiler_llvm_typed`, `diff_compiler_llvm_modules`,
  `diff_compiler_emitted_code_floor`, `diff_compiler_runtime_c_abi`,
  `diff_compiler_rt_obj`, `diff_compiler_stack_overflow`,
  `selfcompile_fixpoint`, snapshot check.
- `test/alloc_census/escape.py` counts `mdk_alloc_fields` sites;
  `rt_copy.sh` needs no change, since with the inline paths off the new entry
  forwards to the counted `mdk_alloc`.

## Limits and follow-up

- Correctness rests on emitted code storing every word of a cell before its next
  allocation; a site that reads a field before writing it would see garbage.
  The census that poisoned fresh cells is the evidence; no gate pins it per site.
  A stale word in a cell that is filled late (a closure patched after
  allocation) only retains, never frees early.
- Emptying the lists at collection start assumes only the thread that allocates
  can start a collection; today only the main worker allocates. A second
  allocating thread needs the lists made safe first.
- `listsum`'s largest remaining collector cost is taking a block (callgrind,
  candidate build). A collection returns every empty block to libgc's block
  free lists, where they coalesce into one large chunk. A refill then misses the
  exact-size list, and `GC_allochblk` probes the lists one index at a time:
  4,656,272 `GC_allochblk_nth` calls for 156,980 refills, about 30 each.
  Taking blocks (`GC_generic_malloc_many` and below) is 18.4% of `listsum`'s
  1,603 M instructions. The loop is inside libgc, which builds link from the
  system's copy; fixing it means patching or vendoring libgc.
- In `listsum`'s summing loop, 9 of the 14 instructions per element find which
  constructor the list holds. `List` lowers as `RepTwoSplit`: a compare against
  Nil's word, the guarded header load, a `select`, then one test per
  constructor. A list is Nil's word or a Cons pointer, so two instructions could
  decide it. Every discriminant is total on an arbitrary word by design
  (#2848), so a representation proof is never a soundness premise; a shorter
  lowering must keep that, or change it deliberately.
