# WasmGC: one inline round, not two (playground session −2.3%)

**Status:** CLOSED RECORD.
**Date:** 2026-12-17
**Outcome:** improvement on the playground; a jitted lowering skips
`reinline-small-calls` and `resimplify`. Session instructions −2.30%, page load
−1.02%, `playground.wasm` −0.13%. Native lowerings are unchanged.
**Sources:** `main` at `6a9cf21379` (PR #5628 merged) and the commit that adds
this report.
**Related work:** [multi-clause inlining](../2026-12-15-multi-clause-inlining.7hez5P/REPORT.md)
(which added the second round), epic #5058, `PassConfig.jitted` (the static-argument
pass already skips a jitted lowering for the same reason).

## Conclusion

PR #5628 made the playground slower in V8 (session +1.82%, page load +1.53% of
instructions against the build before it) while it made the native compiler
faster. Its inliner work had three parts, so each was turned off in turn in
a playground build:

| Variant (each against #5628's build) | Page load | Session |
|---|---:|---:|
| no second inline round (`reinline-small-calls`, `resimplify`) | −1.09% | −2.16% |
| no multi-clause callees | +1.12%* | +2.35%* |
| no arm copying | −0.39% | +0.10% |

\* worse: the multi-clause reading pays on the playground as well.

The second round exists to reduce the copies `specialize-static-args` makes,
and a jitted lowering already makes none; what else it inlines, V8's own
inliner takes from call feedback, at less code. So a jitted lowering now runs
one round. Measured on the playground built with exactly that change:

| Build | Page load (median of 6) | Session (median of 6) | wasm bytes |
|---|---:|---:|---:|
| before #5628 | 7.903 G | 149.41 G | |
| `main` (#5628) | 8.028 G | 152.15 G | 3,326,830 |
| this change | 7.947 G (−1.02%) | 148.65 G (−2.30%) | 3,322,629 |

The session is now 0.5% under the build before #5628; page load is 0.6% over
it. The LLVM and bytecode lowerings still run both rounds, so the native
compiler keeps #5628's gain (its binary is the same as before this change).

## Method and controls

- Playground builds by `playground/build_playground_wasm.sh` in one scratch
  worktree, each variant a source patch on the same base; instructions of a
  headless page load and of a fixed edit-and-run session in node, six runs each,
  one arm per process, interleaved. The scripts live in a machine-local scratch
  directory (`pg_instr2.sh`, `pgvariant.sh`, `pg_gated.sh`).
- Spread: the six runs of an arm span under 0.8%; the steps reported are
  several times that.

## Evidence and validation

- New test in `compiler/ir/core_opt_inline_test.mdk`: a callee over the node
  budget until the first round's `simplify` settles its branch is inlined by
  the second round in a whole-program lowering and kept as a call in a jitted
  one. It fails with the gate removed.
- Passed locally: `diff_compiler_engines_part1..3`,
  `diff_compiler_core_ir_typed_modules`, `test/wasm/diff_wasm_typed.sh`,
  `test/wasm/diff_wasm_ffi_wall.sh`, the snapshot wasm-input test, and the
  inliner, static-argument, lowering and pass-config test files.

## Limits and follow-up

- Page load stays 0.6% over the pre-#5628 build; multi-clause callees are the
  part that pays there and were kept.
- Measured in node's V8 only, not in a browser.
