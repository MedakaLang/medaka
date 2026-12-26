# `medaka build` keeps what its ThinLTO link compiled

**Status:** CLOSED RECORD.
**Date:** 2026-12-26 (UTC)
**Outcome:** improvement for a program built more than once on one machine; no change for a first build
**Sources:** base `eb40a8303` (main); candidate = this report's commit on `perf/lto-link-cache`
**Related work:** `archive/perf/2026-12-26-test-probe-units.odQ6jL/REPORT.md` (the same idea for a unit build's objects)

## Conclusion

A default `medaka build` ends in one `clang -O2 -flto=thin -fuse-ld=lld` call
over the program's IR and the runtime's bitcode. The link compiled both
modules every time, the runtime's included, whether or not the same program
had been linked before. It now passes lld a cache directory
(`--thinlto-cache-dir`, under the object cache), as the compiler's own build
has done for its partitions. A program built a second time, by any checkout
whose code generator prints the same IR for it, takes 57% less CPU for the
whole `medaka build`, and the binary is the same bytes. A first build costs
what it did.

Most small builds on a development box are repeats: in a 30-minute sample of
this box (2026-12-26, 19:56 to 20:26 UTC, a 0.5 s `ps` loop), 2,553 `medaka
build` processes were seen, of which 1,868 built files of five fixture
directories (`test/dict_fixtures` 750, `test/engine_fixtures` 738,
`test/shadow_fixtures` 297, `test/exec_bound_fixtures` 57,
`test/containment_fixtures` 26). A gate builds its fixtures again at every
run, in every checkout.

## Method and controls

`perf stat -e instructions:u,task-clock`, children included, over a loop that
builds 48 engine fixtures (every eighth file of `test/engine_fixtures`), one
`medaka build --allow-internal <file> -o <out>` each (`loop.sh.txt`). One
binary, built from the candidate by `make medaka`. `MEDAKA_CACHE_DIR` named a
private directory, so the runtime's objects were cached in every arm and the
link cache started empty.

- **base**: `CC` names a wrapper that drops the two cache flags and runs clang
  (`strip.sh.txt`), so the link is the one main makes.
- **cold**: the first run with the flags, into an empty link cache.
- **warm**: the same loop again.

The runtime object cache keys on the compiler's name, so the cold arm, the
first under `CC=clang`, also compiled the runtime's objects once; its cost
over base is that, not the link cache (one link alone: 1.63 G without the
flags, 1.64 G with them into an empty directory). Shared box at load 10 to 11.

## Results

Instructions (G = 10^9), CPU seconds and wall seconds for the 48 builds.

| Arm | Instructions | CPU | Wall |
|---|---:|---:|---:|
| base | 104.6 G | 36.1 s | 38.7 s |
| cold (also compiles the runtime's objects once) | 121.3 G | 40.6 s | 43.3 s |
| warm | 34.9 G | 15.4 s | 19.9 s |
| base, again | 104.6 G | 34.3 s | 38.6 s |
| warm, again | 34.9 G | 15.0 s | 22.7 s |

Warm against base: -67% instructions, -57% CPU, -45% wall. All 48 binaries of
the warm arm are byte-identical to the base arm's (`cmp`).

The final clang call alone, for `test/engine_fixtures/adt_deriving_ord.mdk`
(68 KB of IR): 1.63 G and 0.47 to 0.61 CPU-s without the flags, 0.19 G and
0.10 to 0.12 CPU-s served from the cache. Most of the first figure is the
runtime's module, which is why a small program gains most.

The directory held 97 entries in 4.2 MB after the 48 programs, about 90 KB a
program. The policy passed to lld bounds it at 1 GB and drops an entry unused
for 48 hours.

## What it does not reach

- A program not built before. lld keys the runtime's module on the symbols the
  link keeps of it, which differ from program to program, so a new program
  compiles the runtime's module again.
- A checkout whose code generator or stdlib prints other IR for the program.
- `medaka test` probes, which are built at `-O0` without LTO.
- macOS, where the link is ld64's: its flag is `-cache_path_lto`, untested here.
- A CI runner, which starts with an empty cache; programs built twice within
  one job are served.
