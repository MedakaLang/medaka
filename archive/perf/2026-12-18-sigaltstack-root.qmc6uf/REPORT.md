# The fault handler's alternate stack is not a GC root: listsum −8.5%

**Status:** CLOSED RECORD.
**Date:** 2026-12-18
**Outcome:** improvement; every collection skips scanning 256 KiB of static
data. `listsum` −8.5%, `typeclass` −3.5%, `exprsimp` −1.9% of instructions; no
benchmark moves the other way.
**Sources:** baseline `c62ffa622e` (`main`); candidate is the commit that adds
this report.
**Related work:** the 2026-12-15 gap table
([report](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md)), where
`listsum` was the largest gap to OCaml (4.0×).

## Conclusion

Boehm scans the program's data and bss segments as roots at every
collection. A Medaka binary's bss is 517 KiB, and half of it is
`mdk_sigaltstack`, the 256 KiB alternate stack the stack-overflow handler runs
on (`GC_arrays`, the next largest, is Boehm's own and already excluded). The
handler allocates nothing and never returns to Medaka code, so nothing on that
stack is a pointer the collector needs. `mdk_install_fault_handler` now
excludes it with `GC_exclude_static_roots`.

A program whose live data stays small collects often: `listsum` keeps at most
one 1000-cell list live, its heap stays near 1 MiB, and it collects 589 times.
Callgrind on a tenth of the run put 420 k instructions of marking into each
collection, most of it this zeroed stack. Programs with large heaps collect
rarely and hardly move.

## Method and controls

- Each 2026-11-10 benchmark built by `./medaka` of a `main` worktree and of
  this tree, run once for output identity and three times per arm under
  `perf stat -e instructions:u` with `GC_MARKERS=1`; the median is reported
  ([suite_ab.sh](suite_ab.sh)). `hashbench`, `mapbench` and `wordfreq` use
  stdlib names renamed since the suite was written, so they were built from
  copies with the new names ([bench_renames.sh](bench_renames.sh)).
- `nm -S --size-sort` on a built benchmark for the bss layout; callgrind on
  `listsum` at 2,000 iterations for per-collection marking cost.

## Results

| Program | Before | After | Change | Output |
|---|---:|---:|---:|---|
| listsum | 1,679,697,355 | 1,536,505,140 | −8.52% | same |
| typeclass | 1,015,878,049 | 980,524,355 | −3.48% | same |
| exprsimp | 1,513,462,840 | 1,484,050,759 | −1.94% | same |
| startup | 726,212 | 719,314 | −0.95% | same |
| bintrees | 1,365,696,603 | 1,353,468,581 | −0.90% | same |
| mapbench | 710,378,608 | 704,771,891 | −0.79% | same |
| nqueens | 1,080,162,960 | 1,074,293,740 | −0.54% | same |
| hashbench | 137,309,528 | 136,619,905 | −0.50% | same |
| wordfreq | 823,383,312 | 820,809,821 | −0.31% | same |
| listops | 662,913,053 | 661,928,271 | −0.15% | same |
| closures, collatz, fib, mandel, sieve | | | within ±0.01% | same |

`wordfreq_hash` does not build with either compiler.

## Evidence and validation

- Passed locally: `diff_compiler_gc_stress`, `selfcompile_fixpoint`, and the
  stack-overflow, runtime C ABI, stdout-flush and native-test test files.
- No test pins the exclusion: Boehm's `GC_DUMP_REGULARLY` dump reports the
  registered root size, which exclusions do not change, and nothing else
  exposes the scanned set.

## Limits and follow-up

- What remains of `listsum`'s collector cost is per block: each 4 KiB refill
  costs about 1,150 instructions in `GC_allochblk_nth` and 1,180 in
  `GC_build_fl`, about 20 per 24-byte cell, because a collection returns every
  empty block to the block free list.
- Boehm's own 64 KiB `load_segs` (a static in `dyn_load.c`) is still scanned;
  its address is not visible to the runtime.
