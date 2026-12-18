# VM byte loops: fold `otherwise`, run single-opcode runtime calls in place

**Status:** CLOSED RECORD.
**Date:** 2026-12-17
**Outcome:** improvement
**Sources:** baseline `620be65b67` (branch `vm/round38`); candidate is that
commit plus the `vm/b2-vm-loops` change to `compiler/ir/core_opt_simplify.mdk`
and `compiler/backend/bc_emit_extern.mdk`.
**Related work:** the round-36 dogfood finding that a byte loop over
`readAllBytes` costs about 100 ns per byte per pass under `medaka run`.

## Conclusion

On the VM, a guarded tail-recursive loop over an `Array Int` costs 32% fewer
instructions per element (1281 to 866), and the same loop reading `bytes[i]`
costs 22% fewer (1840 to 1426). The two changes:

- The simplifier folds `if otherwise then a else b` to `a` wherever no binder
  rebinds the prelude's `otherwise`. A linked VM program is compiled apart from
  the prelude, so the value table that folds it in a whole-program build never
  saw it, and each `| otherwise` arm cost a global read and a branch.
- A saturated call of a runtime primitive whose VM lowering is one opcode with
  no operands (`arrayLength`, `arrayGetUnsafe`, `stringLength`, `charCode`,
  `intToFloat`, ...) emits that opcode instead of a call to its wrapper
  function, which cost a frame push, two dispatches and a return.

`fold` over an array is unchanged (1031 per element): its cost is the callback
call. Native builds are unaffected: they already folded `otherwise`, and the
second change is bytecode-only.

## Method and controls

Programs (beside this report): `read.mdk` reads stdin with `readAllBytes`;
`loop.mdk` counts with guards `i >= length bytes`, `i == 7`, `otherwise`;
`idx2.mdk` is `loop.mdk` with the middle guard `bytes[i] == 0`; `fold.mdk`
folds the array. Inputs are random bytes, 100 000 and 500 000 long.

Each arm is a binary built from its own tree (`make medaka`; the baseline with
a `clang -g` wrapper, which does not change code generation) running against
its own stdlib. `sh ir.sh <base> <candidate> <input>` runs each program once to fill the run cache, then
counts whole-process instructions with `GC_MARKERS=1 valgrind --tool=callgrind`
at both sizes. The per-element figure is the difference divided by 400 000,
which removes startup and the cached compile.

## Results

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| `read.mdk` | instructions per byte | 3 | 3 | 0 |
| `loop.mdk` | instructions per element | 1281 | 866 | -32% |
| `idx2.mdk` | instructions per element | 1840 | 1426 | -22% |
| `fold.mdk` | instructions per element | 1031 | 1031 | 0 |

Wall time on 5 MB (one run each, shared box, indicative only): `loop.mdk`
0.54 s to 0.44 s, `idx2.mdk` 0.80 s to 0.52 s.

## Evidence and validation

Raw counts: `ir.txt`. A line-level callgrind profile of the bare loop on the
baseline (machine-local) put about 25 instructions per dispatch in the checks
every instruction pays (operand underflow, step budget, opcode validity,
fetch), which this change leaves in place; the gain comes from executing fewer
instructions.

Emitter tests pin both shapes (`bc_emit_test`, `core_opt_simplify_test`,
`core_opt_inline_test`), and `bc_vm_test`'s peak frame depth for programs
calling these primitives falls from 2 to 1.

## Limits and follow-up

- `xs[i]` on the VM still calls the prelude's `arrayIndexAt` across the package
  boundary, about 560 instructions per read.
- `fold`'s cost is its callback call path.
- A tail call clears the callee's slots with a `memset` call, about 4% of the
  bare loop.
