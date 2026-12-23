# Workers for functions that return a wrapped function (the parser's `ParserE`)

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement, with a build-side cost. `medaka check` of the compiler's CLI
graph runs 2.9% fewer instructions with the collector on, 2.1% fewer mutator
instructions and allocates 4.0% fewer bytes. Emitting the same graph costs 1.0% more
instructions and writes 0.5% more LLVM IR.
**Sources:** base `d307c1eac` (`main`); candidate is branch `perf/parser-workers`, the
commit "perf(ir): workers for functions that return a wrapped function".
**Related work:** follows
[`check` outside the typechecker](../2026-12-23-frontend-parse-resolve-string-compare.EwiFpm/REPORT.md),
which left the parser's combinator overhead as the largest untouched frontend cost.

## Conclusion

The parser is written over `ParserE (ParseContext -> Int -> PR a)`. Before this change
every production that takes a parameter built a closure and a `ParserE` cell per call,
and every run of a parser went through an out-of-line `runPWith` and a closure call.
The Core optimizer already fused `defer` blocks; it did nothing about the wrapper.

Three additions to the emitting lowering, for a whole program on the native backend:

1. `split-wrapped-functions` (`compiler/ir/core_opt_wrapper.mdk`). A top-level
   `f a = K (x => body)`, `K` a constructor of one field, becomes
   `$worker$f a x = body` and `f a = K (x => $worker$f a x)`; a top-level value
   `v = K (x => body)` becomes `$worker$v x = body` and `v = K $worker$v`.
2. Two inliner rules under a new reach `ThroughWrappers`: a wrapper is always taken
   (P9), and so is a callee that takes a constructor parameter apart and calls a field
   of it, such as `runPWith` (P10). P10's copy binds the field without testing the
   constructor, which is the only one of its type.
3. `simplify` reads a top-level value through even on a may-reach cycle when its
   fields are all names of top-level functions. `rewrap-forwards` then turns each
   inlined wrapper that was not consumed back into the call it was.

In the Core of the compiler's own parser entry (`compiler/entries/parse_main.mdk`),
reads of `runPWith` fall from 846 to 0, 182 workers are defined, 584 sites call one
directly, and the lambdas left in the program fall from 590 to 448. The parser modules' own instructions fall
by 26%, the frontend's by 9.6%, and the typechecker's by 5.2% (its own wrapped-function
types take the same path).

The claim is instructions and bytes on one workload. No wall-clock claim is made: the
box is shared.

## Method and controls

- Workload: `medaka check compiler/driver/medaka_cli.mdk` on the base tree's source,
  for both binaries, so both check identical input. `check` standard output is
  byte-identical between the two (`md5 2f9c4a5fbce177918cfa461d25c0757d`).
- Binaries: `./medaka` of each tree, built with `make medaka`. The candidate is a
  two-stage build (an edit under `compiler/ir` forces one), so the candidate compiler
  is itself compiled by the new passes.
- Mutator instructions and bytes: collections off, `GC_MARKERS=1
  GC_INITIAL_HEAP_SIZE=12884901888`, `perf stat -e instructions:u`; peak RSS is then
  the bytes allocated. Repeatable to the last reported digit.

  ```sh
  GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=12884901888 systemd-run --quiet --scope -p MemoryMax=13G \
    perf stat -x, -e instructions:u /usr/bin/time -f %M \
    <tree>/medaka check <base tree>/compiler/driver/medaka_cli.mdk
  ```
- Collector on: the same command with `GC_MARKERS=1` alone and the default heap, runs
  interleaved base and candidate.
- Build side: `medaka_emitter stdlib/runtime.mdk stdlib/core.mdk
  compiler/driver/medaka_cli.mdk compiler stdlib`, same heap settings as the mutator
  run, instructions and bytes of IR written.
- Attribution: `perf record -e instructions:u -c 1000003` flat profiles of `check`, and
  `callgrind` inclusive counts of the emit of `compiler/entries/parse_main.mdk`.
- The measurements ran on the commit named under Sources. A later commit on the
  branch limits the passes to a whole-program lowering (see Limits); the Core of
  `parse_main` after the last pass is byte-identical before and after it.

## Results

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| `check` of the CLI graph, collector on | instructions, G (4 runs each: 54.899 to 55.032; 53.302 to 53.320) | 54.90 | 53.31 | −2.9% |
| same | peak RSS, MB | 2,160 | 2,042 | −5.5% |
| `check`, collections off | mutator instructions, G | 44.076 | 43.146 | −2.1% |
| same | bytes allocated, MB | 9,877 | 9,482 | −4.0% |
| `check`, flat profile | parser modules' own samples | 2,039 | 1,500 | −26% |
| same | `frontend.*` samples | 7,119 | 6,433 | −9.6% |
| same | `types.*` samples | 8,135 | 7,708 | −5.2% |
| emit of the CLI graph | instructions, G | 136.272 | 137.606 | +1.0% |
| same | LLVM IR, bytes | 133,632,516 | 134,310,814 | +0.5% |
| same | functions defined | 37,571 | 37,754 | +183 |
| emit of `parse_main` | instructions, G | 10.983 | 11.099 | +1.1% |
| same | LLVM IR, bytes | 7,555,271 | 7,940,235 | +5.1% |
| `./medaka` | size, bytes | 27,578,800 | 27,623,360 | +0.16% |

### Steps

| Step | `check` mutator, G | allocated, MB | `parse_main` IR, bytes |
|---|---:|---:|---:|
| base | 44.076 | 9,877 | 7,555,271 |
| functions split; unwrap inlined with a constructor test | 43.277 | 9,491 | 8,340,305 |
| values split too; cyclic function-holding values read through; no test | 43.146 | 9,482 | 7,940,235 |

The first step left each inlined unwrap with a constructor test that branches to
`mdk_let_refute`: 729 such sites in the CLI's IR against 74 on the base. A constructor
parameter the inliner admits is the only constructor of its type, so the test can never
fail; the emitter binds a leaf-only decision without one. The final IR has 93.

### Where the build-side cost goes

`callgrind` on the emit of `parse_main`, total 11,254 M → 11,391 M instructions, taken
one step before the last (the last step saved a further 17 M):

| Part | Change, M |
|---|---:|
| IR lint (two more passes, each linted, and more IR) | +114.5 |
| `emitProgram` (more IR) | +91.1 |
| `splitWrappedFunctions` | +70.6 |
| `rewrapForwards` | +24.0 |
| `inlineCallsFor`, inclusive (the inliner is itself compiled by the new passes) | −324.9 |

The lint that runs after every pass is 809 M of the base's 11,254 M, 7.2% of this emit.

## Evidence and validation

- `compiler/ir/core_opt_wrapper_test.mdk`: 13 tests, each pinning a before and after
  Core form with the interpreter's answer on both. Eleven mutants of the pass, the
  inliner rules and the simplifier rule each turn at least one of them red.
- `compiler/ir/core_opt_simplify_test.mdk` and `compiler/backend/global_plan_test.mdk`
  each gain a row for the cyclic function-holding value; the second asserts the
  initialisation-order validator accepts the program after the value left its cycle,
  and that it did leave it.
- The candidate compiler builds itself in two stages with the per-pass IR lint and the
  initialisation-order validator on, and its `check` output equals the base's.

## Dead ends and limits

- The split asks `simplify` which values it would copy a lambda out of, and leaves those
  alone. Computing all of `simplify`'s facts for that cost 58 M on `parse_main`;
  restricting the cycle search to the values that hold a small lambda saved 17 M of it,
  since a small production still reaches most of the grammar.
- A combinator that takes parsers as arguments (`orElse p q`, `many p`) still receives
  each argument as a built `ParserE` when the argument is not a top-level value.
  `$worker$orElse` is now the hottest parser symbol. Removing those cells needs a worker
  specialised on a known wrapper argument (call-pattern specialisation); not attempted.
- The passes run only for a whole program lowered for the native backend. The bytecode
  VM and Wasm lowerings are unchanged, apart from the `simplify` rule, which they share.
  A library package is left as written as well: the VM follows a tail call of an export
  or of a callback by the shape of the body it is in, and a call inlined through a
  wrapper no longer has that shape. The first push ran the passes on the stdlib package
  and `test/diff_compiler_vm_split_test.mdk` caught it: a parser alternative that
  tail-calls its bytecode fallback overflowed the stack after a million steps. The
  prelude-object halves (`MEDAKA_PRELUDE_OBJ`) are not whole programs either, so a build
  that uses them does not get the passes.
- The two new passes cost one lint run each. Folding them into `simplify` and
  `resimplify` would save that and hide them from `MEDAKA_DUMP_CORE_AFTER`; not done.
