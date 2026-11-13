# Known-instance monad binds: entry unfolding, beta and known-constructor-through-binding

**Status:** CLOSED RECORD.
**Date:** 2026-11-12
**Outcome:** improvement
**Sources:** base `b034f99a4e3280669c1a5bca72470d32ef988d13`; candidate sprint head `bc9096692ebca260a38146a4e801c88c6f3b578c` (branch `sprint/core-known-monad`)
**Related work:** #5219 (core-known-monad sprint), epic #5058, #5081 (P4 callee that branches only by `match`), #4040 (parser peek-guards, known-closure `ParserE`)

## Conclusion

A bind on a known monad instance now compiles to a direct call: the inliner unfolds
single-clause, dictionary-free impl entries at constant-`RKey` method calls, and the
simplifier reduces the resulting lambda applications and constructor decisions. On the
lexer check, total cells fall 11.28% (bar 4.0%) and `deferThen` closures go from
598,866 to 0. `check` of the compiler on itself is 3.9% to 5.1% cheaper in instructions.
The build-cost guard holds: LLVM text +1.906% and emit+clang +0.61% (instructions) over
base, both under the +2% limit. The CPU-seconds reading is load-sensitive (+1.06% mean,
pairs -2.1% and +4.5%). The `ParserE` residual is 1.412% of cells, above the contract's
1% close condition, so the emitter-side paragraph of #4040 stays open.

Four changes carry the result. The first three are Core passes and the fourth is an
emitter fix that the first three exposed.
- Simplifier rules R6 (beta reduction) and R8 (case of a known constructor through a
  `let`, a top-level value, or a zero-parameter constructor CAF), plus R9 (an arm that
  rebuilds its scrutinee returns it), run once after the rounds settle.
- Inliner: size counting that sees lambdas and decisions, entry rows keyed by route word,
  P4 judging "the decision is gone" structurally, and P5 (entry-only trials with a
  nested-call gate on settled constructor-parameter decisions).
- Emitter: `emitCmp` honours a `"String"` stamp. After the inliner unfolds `Ord String`'s
  `compare` into map specialisations the binders carry no type, and the comparison had
  fallen back to the type-erased `mdk_value_lt/gt`, which caused +11.8% emit instructions.

## Method and controls

Base is `git archive b034f99a4` in its own tree with its own stdlib and `MEDAKA_ROOT`
(D-TWO-ARM-STDLIB). Head is the sprint tree. Instruction counts are the primary reading
(`perf stat -e instructions:u`); the box was at load about 26 on 12 cores during most runs,
so seconds are context only. Arms are interleaved. Scripts and raw results are beside this
report in `scripts/` and `results/`. Scratch paths quoted in the sprint reports are
machine-local and not reproduction inputs.

- Cells: `sh scripts/cells.sh <tree> <label> <workdir>` (histogram harness from
  `archive/perf/2026-11-11-core-pass-ceilings.huvSpf/histarm.py`, then
  `check compiler/frontend/lexer.mdk`). Types are resolved by name, not by tid.
- `check`: `[GC_MARKERS=1] sh scripts/check_cpu.sh <base> <head> <pairs> <out>`; each arm
  checks the head tree's `compiler/driver/medaka_cli.mdk`, one untimed warm-up per arm.
- Emit: `sh scripts/emit_size.sh <tree> <label> <workdir> <rep>` (stage-B emit of
  `medaka_cli.mdk`, `GC_MARKERS=1`) and `sh scripts/emit_prof.sh` with `scripts/prof_delta.py`.
- Cold forced build: `sh scripts/build_cold.sh <tree> <label> <workdir>`
  (`FORCE_EMITTER_REBUILD=1 MEDAKA_CODEGEN_JOBS=4 make medaka`, fresh `MEDAKA_SCRATCH` per
  run so the ThinLTO and partition caches are empty), instructions split by process name
  with `scripts/comm_split.py`.
- The emitter fix was benchmarked after two forced rebuilds and two `refresh_seed.sh` runs
  (T-EMITTER-BENCH).

## Results

Before the emitter fix, at `95303a772` (sprint head without `S-cmp-trace`), against base:

| Workload | Metric | Base | Head | Change |
|---|---|---:|---:|---:|
| `check` of the compiler, 4 pairs, `GC_MARKERS=1` | instructions (G) | 106.94 | 114.34 | +6.92% |
| stage-B emit, 3 reps | instructions (G) | 192.8 | 215.9 | +11.8% |
| cold forced build, 2 pairs | emit+clang instructions | | | +1.93% |
| cold forced build, 2 pairs | `user+sys` seconds | | | +3.14% |

At the final head `bc9096692` (`S-cmp-trace` merged), against base:

| Workload | Metric | Base | Head | Change |
|---|---|---:|---:|---:|
| lexer check | total cells | 20,356,292 | 18,059,245 | -11.28% |
| lexer check | closures | 3,056,074 | 2,068,358 | -987,716 |
| lexer check | `deferThen` closures | 598,866 | 0 | -100% |
| lexer check | `deferPure` closures | 190,336 | 3,498 | -98.2% |
| lexer check | `ParserE` cells | 929,787 (4.568%) | 254,932 (1.412%) | -72.6% |
| lexer check | `PR` cells | 1,064,598 (5.230%) | 476,018 (2.636%) | -55.3% |
| `check` of the compiler, 3 pairs, default GC | instructions (G, mean) | 116.52 | 111.98 | -3.9% |
| `check` of the compiler, 3 pairs, `GC_MARKERS=1` | instructions (G, mean) | 108.08 | 102.55 | -5.1% |
| stage-B emit, interleaved reps 2 and 3 | instructions (G) | 188.34 / 188.10 | 190.00 / 189.97 | +0.9% / +1.0% |
| stage-B emit | LLVM text (bytes) | 90,412,973 | 92,136,190 | +1.906% |
| cold forced build, 2 valid pairs | emit+clang instructions | | | +0.31% / +0.91% (mean +0.61%) |
| cold forced build, 2 valid pairs | `user+sys` seconds, mean | 672.7 | 679.8 | +1.06% (pairs -2.1% / +4.5%) |
| `pm.mdk` `two` | `deferThen` calls, `CLam` count | 1, 2 | 0, 1 | fused, prints `3` |

Binary size was measured at `95303a772`: `medaka` 17,234,008 to 17,134,600 bytes (-0.58%),
`medaka_emitter` 9,580,648 to 9,469,152 (-1.16%). The seed `compiler/seed/emitter.ll.gz`
grew 5,331,485 to 5,528,777 bytes (+3.7%), mostly from compiler/ir changes that earlier
sprint commits had not re-minted into it.

## Evidence and validation

Raw outputs: `results/item1_pm.txt` ... `results/item7_parsere_sites.txt`, `results/cells_*.hist*`,
`results/prof_*.txt`, `results/cold_*`, `results/emit_*`. The final-head `check`, emit and
cold-build numbers come from `reports/S-cmp-trace.md` of the sprint directory, driven by the
scripts in `scripts/`; they are not duplicated under `results/`.

Correctness: a program with rebinding, a ten-bind chain and ordered effects prints
`110 55 132` on eval, native and wasm. `medaka test compiler/ir` is green.
`compiler/backend/bc_vm_test.mdk:455` and `:458` fail identically at the sprint head before
and after the emitter fix (VM peak frame count 2, pinned 3); the cause is likely the
inliner unfolding a local lambda, and it is tracked for the sprint review.

Where the first emit regression sat: `mdk_value_cmp_raw` went 0 to 15,656 M instructions and
`memcmp` +10,358 M, 113% of the delta (`results/item6_emit_prof_delta.txt`). The earlier
conclusion that these were "real extra map work" was wrong. That experiment measured an
emitter binary compiled by the old codegen after only one rebuild.

## Limits and follow-up

- The ParserE residual is 1.412%. Which sites produce the remaining 254,932 dynamic cells
  was not measured; the histogram has no per-site counts for non-closure cells.
- Multi-clause entries (4,802 of 6,788 constant-`RKey` sites) are not unfolded by design.
- Arity raising (a parser function returning `ParserE (ctx pos => ...)` taking `ctx pos`
  directly) is the next step for the residual and is its own sprint.
- A `"Float"`-stamped comparison over type-less binders would take the same erased route as
  `String` did; no such site remains in `medaka_cli`'s IR, so it was left alone.
- Two cold-build pairs with different load; the CPU-seconds spread straddles the 2% line.
  The instruction reading is the conclusion.
