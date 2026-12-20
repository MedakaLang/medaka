# libgc: keep a busy size's empty blocks, list an unmarked block in one pass

**Status:** CLOSED RECORD.
**Date:** 2026-12-20
**Outcome:** adopted as `runtime/bdwgc/reuse-busy-empty-blocks.patch`. `listsum`
−10.28%, `bintrees` −3.72%, `typeclass` −3.66%, `exprsimp` −3.14%, `wordfreq`
−1.82%, `hashbench` −1.14% instructions; the other gap-suite programs within
±0.03% except `wordfreq_hash` +0.93%; outputs identical. The compiler's own
checks total −0.23% over nine targets, between −6.62% and +4.93% each.
**Sources:** base `a04561eabc` (`main`); the change is the patch above and its
entry in `runtime/bdwgc/build.sh`.
**Related work:** the
[collector and convention knobs report](../2026-12-19-collector-and-convention-knobs.8jgBYK/REPORT.md)
(the gap table this works from), the
[empty block lists report](../2026-12-18-libgc-empty-block-lists.KdasVc/REPORT.md).

## Where `listsum`'s collector time went

`listsum` builds and sums 20 million cons cells with about 1,000 live at a time.
It collects 589 times, once per 1.09 MB allocated. Callgrind (`GC_MARKERS=1`) on
1,430 M instructions: the allocator's fast path 339 M (17 per cell), marking
130 M, and a block round trip of about 100 M: after each collection
`GC_reclaim_block` hands every block with no marked object back to the block
heap (`GC_freehblk` 18 M), and the next refill of the same size takes one out
again (`GC_allochblk` and `GC_allochblk_nth` 64 M, `setup_header`, `get_index`)
and links its objects (`GC_build_fl` 74 M).

Two dead ends first:

- **Roots.** Skipping libc's, libm's and ld.so's writable segments with
  `GC_register_has_static_roots_callback` cut `listsum` 2.66%. The binary's
  own data is already small once libgc excludes `GC_arrays` and `load_segs`
  and the runtime excludes `mdk_sigaltstack`; the worker's stack is 3.4 KB at a
  collection. Not pursued: the gain is small, and a user FFI library linked as
  a shared object would need to stay a root.
- **Keeping empty blocks alone.** Putting a busy size's empty blocks on its
  lazy-sweep list, the first half of the change, removed the round trip but
  `GC_reclaim_generic` then tested every object's mark bit: 186 M against
  `GC_build_fl`'s 74 M. `listsum` −2.39%.

## The change

1. In `GC_reclaim_block`, an empty block goes back to the block heap only when
   its size had no use since the previous collection (`hb_last_reclaimed` older
   than `GC_gc_no - 1`; set when the block is allocated or swept). Otherwise it
   joins its size's lazy-sweep list, as a partly full block does. An empty
   block idle for a whole cycle still returns at the next collection, so a size
   that falls out of use gives its blocks back.
2. In `GC_reclaim_generic`, a block with `hb_n_marks == 0` (no disclaim
   procedure, not uncollectable, no debugging) is linked by `GC_build_fl`, as a
   new block is, and counted as `HBLKSIZE - HBLKSIZE % sz` bytes found, the
   count `GC_generic_malloc_many` uses for a new block. libgc documents the
   zero count as exact even under parallel marking ("a zero value does
   guarantee that the block contains no marked objects", `gc_priv.h`), and
   upstream relies on the same test to free a block.

## Results

Programs: the gap suite (`ccsuite` copies, with imports updated for the
abstract `Map`), each program's kept IR linked against the tree's libgc and the
patched one ([gc_suite.sh](gc_suite.sh.txt)). Instructions with
`GC_MARKERS=1`; CPU is the minimum user+sys of 5 runs; RSS the maximum.

| Program | Base instr | Patched | Δ | CPU s | RSS MB |
|---|---:|---:|---:|---|---|
| bintrees | 1,207,408,931 | 1,162,501,885 | −3.72% | 0.13 → 0.12 | 7 → 7 |
| closures | 480,749,498 | 480,749,647 | +0.00% | 0.12 → 0.12 | 3 → 2 |
| collatz | 1,631,960,704 | 1,631,960,194 | −0.00% | 0.25 → 0.24 | 3 → 2 |
| exprsimp | 1,372,812,766 | 1,329,750,923 | −3.14% | 0.28 → 0.27 | 5 → 5 |
| fib | 1,961,375,037 | 1,961,375,580 | +0.00% | 0.17 → 0.17 | 3 → 3 |
| hashbench | 129,812,729 | 128,329,925 | −1.14% | 0.05 → 0.05 | 21 → 23 |
| listops | 551,133,178 | 551,133,191 | +0.00% | 0.12 → 0.12 | 168 → 168 |
| listsum | 1,303,651,338 | 1,169,634,835 | −10.28% | 0.24 → 0.24 | 4 → 4 |
| mandel | 263,133,555 | 263,133,377 | −0.00% | 0.04 → 0.04 | 3 → 3 |
| mapbench | 696,031,341 | 696,260,006 | +0.03% | 0.24 → 0.23 | 23 → 23 |
| nqueens | 1,065,917,194 | 1,060,960,225 | −0.47% | 0.12 → 0.12 | 4 → 4 |
| sieve | 428,468,752 | 428,469,378 | +0.00% | 0.09 → 0.06 | 79 → 79 |
| typeclass | 914,689,612 | 881,199,897 | −3.66% | 0.09 → 0.09 | 4 → 4 |
| wordfreq | 913,362,469 | 896,743,104 | −1.82% | 0.15 → 0.13 | 38 → 38 |
| wordfreq_hash | 280,337,048 | 282,955,417 | +0.93% | 0.03 → 0.03 | 28 → 32 |

`test/bench_fixtures` agrees: `listsum` −10.27%, `bintrees` −3.43%, the rest
within ±0.05%.

The compiler (`./medaka` built against each libgc, `check` of nine compiler
modules, [cc_multi.sh](cc_multi.sh.txt)):

| Target | Δ instr | RSS MB |
|---|---:|---|
| parser.mdk | −6.62% | 253 → 303 |
| resolve.mdk | −1.10% | 238 → 251 |
| typecheck.mdk | −1.10% | 1015 → 1010 |
| tc_infer.mdk | +4.93% | 718 → 767 |
| llvm_emit.mdk | −4.45% | 864 → 835 |
| lint.mdk | −2.88% | 1306 → 1312 |
| lsp.mdk | −0.79% | 1213 → 1220 |
| build_cmd.mdk | −0.82% | 1358 → 1356 |
| medaka_cli.mdk | +2.18% | 2063 → 2199 |
| total | −0.23% | |

CPU (minimum of 3, default markers): `tc_infer.mdk` 3.66 → 3.56 s,
`medaka_cli.mdk` 19.73 → 18.72 s.

The compiler's checks collect 9 to 15 times each, and the patched libgc
collects later: reusing busy blocks in place leaves the free-block pool full
longer, and libgc collects only when that pool runs out. `tc_infer.mdk`'s
collections come after 565.8 MB in the base and 605.5 MB patched; marking cost
depends on what is live at each of those few points, so single targets move
either way while the total does not. Peak RSS follows the same shift.

## Correctness

- libgc's own suite (`make check`, 16 tests, parallel marking) passes with all
  three vendored patches, with and without `--enable-gc-assertions`
  ([gc_check.sh](gc_check.sh.txt)).
- Every suite program's output is identical under both libgc builds.
