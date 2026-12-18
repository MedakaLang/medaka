# Boehm's incremental (generational) mode on the benchmark programs

**Status:** CLOSED RECORD.
**Date:** 2026-12-17
**Outcome:** rejected; up to +112% instructions, one program −2%.
**Sources:** `./medaka` built at `b35383637e` (`main` `6a9cf21379` plus the
resolver scope change); the programs are the 2026-11-10 suite's
([sources](../2026-11-10-ocaml-haskell-baseline.1uUYEL/mdk)).
**Related work:** the 2026-12-15 suite table
([report](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/suite-2026-12-15.md)),
where `listsum` and `mandel` spend 64–67% of their instructions in the
allocator and collector against OCaml's 0–6%.

## Conclusion

OCaml's minor heap makes short-lived cells nearly free; Boehm marks and sweeps
in proportion to what is allocated. Boehm's incremental mode, which it runs as
a generational collector using the kernel's soft-dirty page bits, can be
switched on from the environment, so it was measured before anything else.

It does not help. `mandel` runs 112% more instructions, `mapbench` 51% more,
`bintrees` 21–38% more and `exprsimp` 3% more; only `listsum` improves, by
1–2%. A generational collector for Medaka still means the precise collector
the 2026-11-09 entry of `compiler/PERF-RESULTS.md` proposes, not Boehm's mode.

**Trap:** Boehm enables incremental mode when `GC_ENABLE_INCREMENTAL` is set
to any value, `0` included. A "default" arm must leave the variable unset; a
first round here set it to `0` and so compared the mode with itself.

## Method and controls

- Each program built once with `./medaka build`; the same binary ran in both
  arms, with `GC_MARKERS=1` and the variable unset (default) or set to `1`.
- `perf stat -e instructions:u`, two runs per arm.
- `GC_PRINT_STATS=1` confirms the mode: with the variable set, libgc reports
  "Using soft-dirty bit feature" and per-collection dirty-page counts.

## Results

| Program | Default (instructions) | Incremental | Change |
|---|---:|---:|---:|
| listsum | 1,678.6 M; 1,679.7 M | 1,660.8 M; 1,640.9 M | −1.1%; −2.3% |
| mandel | 1,711.3 M; 1,711.7 M | 3,627.6 M; 3,629.8 M | +112% |
| exprsimp | 1,510.9 M; 1,510.8 M | 1,556.2 M; 1,565.7 M | +3.0%; +3.6% |
| bintrees | 1,365.6 M; 1,365.8 M | 1,889.0 M; 1,649.3 M | +38%; +21% |
| mapbench | 710.7 M; 710.4 M | 1,072.0 M; 1,073.4 M | +51% |

## Evidence and validation

Measured on the development box; the binaries were scratch builds and are not
kept. No source was changed.

## Limits and follow-up

- Only the environment switch was tried; libgc's other knobs for the mode
  (full-collection frequency, time limit) were left at their defaults.
- The compiler's own runs were not measured under the mode.
