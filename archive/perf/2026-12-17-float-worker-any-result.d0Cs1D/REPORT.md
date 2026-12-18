# Float worker for any result type: Mandelbrot −84.6%

**Status:** CLOSED RECORD.
**Date:** 2026-12-17
**Outcome:** improvement; `mandel` 1,710.7 M → 263.1 M instructions, the other
benchmarks unchanged.
**Sources:** baseline `6a9cf21379` (`main` after #5628); candidate is the commit
that adds this report.
**Related work:** #5070 (step 1 of its three), epic #5058, the 2026-12-15 suite
table ([report](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/suite-2026-12-15.md)).

## Conclusion

The LLVM emitter's worker/wrapper for float parameters gave a self-recursive
function a `double`-taking worker only when the function returned `Float`.
Mandelbrot's `escape : Float -> Float -> Float -> Float -> Int -> Int` returns
an `Int`, so each iteration boxed its two new floats (two 16-byte cells) and
unboxed them on entry: 64% of its instructions were in the allocator and the
collector.

The worker now serves any result type: a `Float` result is still returned as a
`double` and boxed by the wrapper; any other result is the ordinary `i64` word,
which the wrapper returns as it is. The eligibility test otherwise stays the
same (one clause of plain variables, no dictionary, a `Float` parameter, every
self call a saturated tail call), and a function returning another type is
also kept out when it is a dispatch-group member or a TRMC loop, as the raw
worker already is.

`mandel` goes from 1,710.7 M to 263.1 M instructions (−84.6%) and from 234 ms to
53 ms of CPU; the 2026-12-15 suite measured OCaml at 597.5 M, so Medaka moves
from 2.95× to about 0.44× of OCaml's instructions. The thirteen other programs
that build move by −0.9% to +0.35% with the same output (allocation-heavy
programs move by a few tenths of a percent with where the collections fall).

This is #5070's step 1. `row` and `grid` still box `cr`, `ci` and the step at
each call of `escape`'s wrapper (once per pixel, not per iteration); passing
known `double`s straight to a worker is the issue's general form, the scalar
representation in Core IR (the Integers epic's N5).

## Method and controls

- Two compilers: `./medaka` of a worktree at the baseline and of this tree,
  the latter rebuilt twice with `FORCE_EMITTER_REBUILD=1 make medaka`
  (benchmark-emitter procedure).
- Each 2026-11-10 benchmark built by both, run once for output identity and
  once under `perf stat -e instructions:u` with `GC_MARKERS=1`
  ([suite_fw.sh](suite_fw.sh)); the float bench fixtures the same way
  ([floatfix.sh](floatfix.sh)). Both scripts name a machine-local scratch
  directory.

## Results

| Program | Before (instructions) | After | Change | Output |
|---|---:|---:|---:|---|
| mandel | 1,710,738,210 | 263,104,535 | −84.62% | same |
| listsum | 1,691,498,479 | 1,678,971,346 | −0.74% | same |
| exprsimp | 1,513,347,212 | 1,511,001,432 | −0.16% | same |
| bintrees | 1,367,003,605 | 1,365,605,082 | −0.10% | same |
| typeclass | 1,012,657,068 | 1,016,167,118 | +0.35% | same |
| mapbench | 710,318,119 | 710,761,583 | +0.06% | same |
| hashbench | 137,303,856 | 137,345,391 | +0.03% | same |
| closures, collatz, fib, listops, nqueens, sieve, wordfreq | | | within ±0.02% | same |
| startup | 725,325 | 719,050 | −0.87% | same |
| floatsum (fixture) | 75,726,332 | 75,729,744 | +0.00% | same |
| floatsum_guard (fixture) | 60,727,322 | 60,737,648 | +0.02% | same |
| comp_ho_float, floatlet_stress (fixtures) | ~0.73 M | | +0.4%, +1.1% (start-up only) | same |

`wordfreq_hash` does not build with either compiler (noted in the 2026-12-15
report).

## Evidence and validation

- New tests in `compiler/backend/llvm_emit_tail_call_test.mdk`: a 40-million-step
  self tail call with `Float` parameters and an `Int` result, and a
  million-step run of it allocating under 64 KiB. Under the baseline compiler
  the second fails (31,998,048 bytes); both pass at `-O0` and `-O2`.
- Gates passed locally: `selfcompile_fixpoint`, `diff_compiler_llvm_typed_ir`,
  `diff_compiler_llvm_typed`, `diff_compiler_llvm_modules`,
  `diff_compiler_emitted_code_floor` and the three `diff_compiler_engines`
  parts. The typed LLVM IR goldens did not move.

## Limits and follow-up

- Steps 2 and 3 of #5070 remain: `match`-bodied workers beyond the two-arm
  literal form, and unboxed `Float` arguments across calls between functions.
- The suite was not rerun against OCaml and GHC; the ratio above uses the
  2026-12-15 OCaml figure.
