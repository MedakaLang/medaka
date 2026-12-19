# libgc probes every empty block list on a refill: one line saves up to 13%

**Status:** CLOSED RECORD. The patch is carried: `runtime/bdwgc` vendors
libgc 8.2.8 with it, and a checkout's builds link that copy
([runtime/bdwgc/README.md](../../../runtime/bdwgc/README.md)). Release
tarballs do not carry it yet.
**Date:** 2026-12-18
**Outcome:** a one-line patch to libgc 8.2.8 cuts `listops` −13.4%, `listsum`
−11.5%, `wordfreq` −8.1%, `hashbench` −7.8%, `bintrees` −6.1%, `typeclass`
−4.4%, `exprsimp` −4.1% and `medaka check` of the compiler −1.5% of
instructions, with identical output. The same change is on bdwgc's `master`
(the 8.3 development line) but in no release: 8.2.10 and 8.2.12 lack it.
**Sources:** `ac90a90cd5` (`main`). libgc is Debian's 8.2.8-1 source package,
which carries no Debian patches, built with Debian's configure flags as a
static archive, once as released and once with
[allchblk-skip-empty-lists.patch](allchblk-skip-empty-lists.patch).
**Related work:** [the uncleared cell kind](../2026-12-18-uncleared-cell-kind.nIu3Se/REPORT.md),
whose follow-up section found this cost.

## Conclusion

A collection returns every empty block to libgc's block free lists, indexed by
size, where neighbours coalesce. In a program whose data mostly dies, the free
blocks end up in a few large chunks at high indices. A refill needs one block:
`GC_allochblk` tries the exact-size list, misses, then calls
`GC_allochblk_nth` once for every index up to the chunk's, and each call on an
empty list returns at once. Callgrind on `listsum` counted 4,656,272 such calls
over 156,980 refills, about 30 per refill. Taking blocks was 18.4% of
`listsum`'s instructions.

The patch tests each list head before the call. An empty list's
`GC_allochblk_nth` returns `NULL` with no side effect, so behaviour is
unchanged. bdwgc `master` has the same test, with a comment describing this
case.

## Method and controls

- Three builds of each 2026-11-10 benchmark by one compiler: the system libgc
  (Debian 8.2.8-1, `pkg-config`), the self-built copy as released, and the
  patched copy. The last two are linked with `GC_PREFIX`. Output compared with
  the system build; instructions are the median of 3 runs, `GC_MARKERS=1`,
  ASLR off.
- Self-check: two worktrees of `main` at paths of equal length, each compiler
  built against one self-built libgc with the build cache disabled. Three
  interleaved runs of `medaka check compiler/driver/medaka_cli.mdk`; both took
  29 collections.
- Each compiler's `GC_allochblk` was checked by an opcode-sequence hash against
  the two archives, so each binary is known to link the libgc it was built
  against.

## Results

| Program | System | Self-built | Patched | Patched vs self-built | Output |
|---|---:|---:|---:|---:|---|
| listops | 647,451,464 | 646,064,032 | 559,618,831 | −13.38% | same |
| listsum | 1,478,786,231 | 1,472,316,182 | 1,303,328,218 | −11.48% | same |
| wordfreq | 817,607,119 | 814,013,608 | 748,255,457 | −8.08% | same |
| hashbench | 132,833,039 | 132,449,847 | 122,083,195 | −7.83% | same |
| bintrees | 1,330,522,595 | 1,328,627,717 | 1,247,030,130 | −6.14% | same |
| typeclass | 962,940,694 | 961,334,954 | 919,257,497 | −4.38% | same |
| exprsimp | 1,468,133,161 | 1,465,827,193 | 1,406,191,811 | −4.07% | same |
| mapbench | 646,861,522 | 644,558,945 | 635,686,107 | −1.38% | same |
| nqueens | 1,071,626,783 | 1,071,268,385 | 1,065,789,864 | −0.51% | same |
| startup | 722,178 | 718,492 | 716,500 | −0.28% | same |
| closures, collatz, fib, mandel, sieve | | | | within ±0.01% | same |

The self-built copy is within 0.51% of the system one on every program, so
building libgc ourselves costs nothing by itself.

| Self-check | Self-built | Patched | Change |
|---|---:|---:|---:|
| `medaka check` of the compiler, median of 3 | 74,732,747,150 | 73,643,223,193 | −1.46% |

## Limits and follow-up

- The gain is taken by vendoring: `runtime/bdwgc` holds the 8.2.8 release
  tarball and this patch, `runtime/bdwgc/build.sh` builds them during
  `make medaka`, and `medaka build` links that copy before any installed
  libgc. A release tarball does not carry it yet, so a released `medaka build`
  still links the installed libgc. When bdwgc 8.3 is released the patch can
  be dropped.
- The build cache's key recorded whether libgc was linked statically or
  shared, not which install was linked, so a `GC_PREFIX` build could be served
  a binary linked against a different libgc. The key now carries the linked
  archive's checksum. These measurements disabled the cache
  (`MEDAKA_BUILD_CACHE_DIR=`).
- Only x86_64 Linux was measured.
