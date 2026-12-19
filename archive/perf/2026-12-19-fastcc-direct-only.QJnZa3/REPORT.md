# fastcc for functions only their module calls directly

**Status:** CLOSED RECORD.
**Date:** 2026-12-19
**Outcome:** adopted. `fib` −6.06%, `bintrees` −3.15%, `exprsimp` −2.32%
instructions; the other eleven suite programs within ±0.01%; outputs identical.
**Sources:** base `ab705f5789` (`main`); the change is
`compiler/backend/llvm_text_coverage.mdk` (`fastDefines`, `retuneCoverage`),
`compiler/backend/llvm_symbols.mdk` (`FastCC`, `retuneRegistry`) and
`compiler/backend/llvm_emit.mdk` (`fastHeaders`).
**Related work:** the
[collector and convention knobs report](../2026-12-19-collector-and-convention-knobs.8jgBYK/REPORT.md),
whose item 1 measured the same rule as a text pass over kept IR and set it
aside for the compiler's own runs (−0.14%).

## Conclusion

Every emitted Medaka function was `tailcc`. On x86-64 a `tailcc` callee pops
its argument area, padded to 8 bytes even when empty, so it returns with
`ret $8` and every caller adjusts `%rsp` after the call. `fastcc` has no such
padding. `swifttailcc` pads the same way as `tailcc` (`fib`: same
instructions), so the convention has to change per function.

The emitter now gives `fastcc` to a `define internal` function whose address no
instruction uses (`checkRef`), that makes no `musttail` call through a pointer,
and whose `musttail` partners all qualify with one signature. LLVM requires one
convention across a `musttail` call and, outside `tailcc`, one prototype, so a
`musttail` group changes together or not at all.

The decision reads facts the emitter already keeps: the registry's prototypes,
linkage and address uses, and the call receipts, which now record the define
they sit in. The final audit checks the rewritten text against the rewritten
registry. It also refuses a `fastcc` function named outside a receipt anywhere
but its own `define`, so an address use that bypassed `checkRef` is a build
defect, not a convention mismatch at run time.

The gain is in user programs whose hot functions recurse without a tail call.
The compiler's own hot functions escape as closures or sit in `musttail`
groups with mixed prototypes, as the earlier text-pass measurement found.

## Method and controls

- Both arms link kept IR with the same command (`clang -O2`, vendored libgc,
  the runtime sources), so only the emitted text differs. The old arm is the
  kept IR of `main`'s emitter; the new arm is the same program emitted by a
  two-generation rebuild of this branch (`FORCE_EMITTER_REBUILD=1 make medaka`
  twice).
- Instructions are `instructions:u` with `GC_MARKERS=1` under `setarch -R`.
- Script: [fast_suite.sh](fast_suite.sh.txt).

## Results

| Program | main | fastcc | Change | fastcc / tailcc defines |
|---|---:|---:|---:|---|
| bintrees | 1,246,723,046 | 1,207,401,659 | −3.15% | 291 / 133 |
| closures | 480,748,512 | 480,748,561 | +0.00% | 289 / 138 |
| collatz | 1,631,959,220 | 1,631,959,166 | −0.00% | 291 / 133 |
| exprsimp | 1,405,345,977 | 1,372,804,278 | −2.32% | 294 / 137 |
| fib | 2,087,866,109 | 1,961,374,199 | −6.06% | 291 / 131 |
| hashbench | 129,811,122 | 129,811,138 | +0.00% | 322 / 199 |
| listops | 551,131,670 | 551,131,654 | −0.00% | 300 / 135 |
| listsum | 1,303,499,891 | 1,303,573,804 | +0.01% | 291 / 133 |
| mandel | 263,132,485 | 263,132,497 | +0.00% | 294 / 133 |
| mapbench | 696,113,735 | 696,027,520 | −0.01% | 352 / 287 |
| nqueens | 1,065,912,726 | 1,065,912,760 | +0.00% | 290 / 134 |
| sieve | 428,468,513 | 428,468,340 | −0.00% | 297 / 138 |
| typeclass | 914,667,626 | 914,667,669 | +0.00% | 297 / 145 |
| wordfreq | 913,376,421 | 913,371,345 | −0.00% | 350 / 293 |

## Evidence and validation

- `bash test/selfcompile_fixpoint.sh`: C3a and C3b YES.
- `compiler/backend/llvm_text_coverage_test.mdk` (37/37) tests the decision
  rule and the audit; `compiler/backend/llvm_emit_fastcc_test.mdk` (3/3) tests
  emitted programs, whose `musttail` calls were confirmed in kept IR.
- Gates that read emitted IR for call shapes now read `fastcc` as `tailcc`
  (`diff_compiler_call_arity`, `diff_compiler_dict_semantics_ir`) or accept
  either (`diff_compiler_closure_alloc`, SA-4c of
  `diff_compiler_check_cli_modules`).

## Limits and follow-up

- Only x86-64 Linux was measured. Other targets were not looked at; the macOS
  smoke run checks that the change builds and runs there.
- Modules emitted in halves (`MEDAKA_PRELUDE_OBJ`) write external defines, so
  they keep `tailcc`.
