# Carrying a lambda through a wrapper into the loop it reaches

**Status:** CLOSED RECORD.
**Date:** 2026-12-15
**Outcome:** improvement. `check` of `frontend/lexer.mdk` runs 0.37% fewer
instructions with the heap pinned, `check` of `types/tc_infer.mdk` 0.41% fewer;
the self-check runs 0.13% fewer instructions at the default heap and 0.23%
fewer at an 8 GiB heap, but 1.1% more at a 2 GiB heap, where the collector
marks 5% longer over the same six collections. The `medaka` binary is 0.71% larger.
**Sources:** base `f824d78d5f` (worktree build); the change is the commit after
it on the local branch `perf/tracking-20261214`.
**Related work:** #5451 (optimizer: static-argument specialisation),
[the static-argument copies](../2026-12-15-static-argument-copies.1WJs0R/REPORT.md),
[the OCaml/GHC gap table](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md).

## Conclusion

`flatMap (x => …) xs` on a `List` (1,514 calls in the compiler) reached
`andThen` through a runtime dictionary, and `andThen` called the lambda through
a closure for every element from its local loop `collect`. Five changes, each a
standard GHC step, now carry the lambda to the loop:

1. **Dictionary specialization of a wrapper.** A call in the program's own code
   that passes a lambda selects a worker of a non-recursive constrained
   function too (`core_specialize`); before, only recursive ones qualified. The
   worker of `flatMap` at `List` calls `andThen` at `List` directly.
2. **Inlining a callee that reads no dictionary.** The inliner takes a call
   `CDict f [route]` of a function whose body reads none of its dictionaries, the
   dictionaries dropped (`core_opt_inline`, `dictCalleeTable`).
3. **P7: a lambda argument passed on.** A small function given a lambda that its
   body passes to another call is inlined, as GHC's inliner discounts a lambda
   argument. A body that only calls the lambda is left to clang.
4. **A lambda read once moves to its read.** `simplify` substitutes a `let` of a
   lambda read once, outside every lambda and local function, at that read
   (GHC's pre-inline-unconditionally), so the loop's call sees the lambda.
5. **Copying a function whose local loop applies the parameter.** The
   static-argument pass now also copies a non-recursive function when a local
   function applies the parameter, and moves a closed local function (`revOnto`
   in `andThen`) to the top level once, so the copies share it (GHC's float-out).

The chain needed two fixes to the static-argument copies already on the
branch. A copy kept its function's local-function names, so the program defined
each such name twice, and the lift pass (which requires a name defined once)
left both the original's and the copies' local functions as closures. Copies
now give local functions a digest suffix. Renaming them showed that
`core_walk.renameBinders` renamed a local function's binder but not its `CDict`
call heads (a call of a local constrained function); it now renames both.

The specializer change was first made for every call site. That made the
binary 1.3% larger for no gain alone: `flatMap eagerRefs es` became a direct
call that clang inlined `andThen` into at about 1,200 sites. Restricting it to
calls that pass a lambda keeps the gain (variant D below).

## Method and controls

Each arm is its own worktree build by `make medaka`. Probe counts are callgrind
Ir of `medaka check <file>` with one GC marker and the heap pinned at 4 GiB
(mutator only). Self-check counts are `perf stat -e instructions:u` with
`GC_MARKERS=1` and the heap at 2 GiB, 8 GiB or unset, rounds interleaved
after one discarded warm-up, run with no source edits in either worktree. Size is the
`medaka` file; `nm` per-symbol sizes split the growth by kind.

## Results

Variants, each against the base (base: lexer 1,766,966,669, tc_infer
11,892,916,068, binary 25,398,936 bytes):

| Variant | lexer Ir | tc_infer Ir | binary |
|---|---:|---:|---:|
| A: changes 1–5 without the copy fixes, specializer at every site | +0.58% | — | +1.17% |
| B: A + copy fixes, without rule 5 | −0.14% | −0.16% | +1.38% |
| A + copy fixes | −0.38% | −0.42% | +2.21% |
| C: as above without change 1 | −0.06% | −0.07% | +0.22% |
| D: change 1 only at calls passing a lambda | −0.27% | −0.31% | +1.28% |
| **E: D + float-out (committed)** | **−0.37%** | **−0.41%** | **+0.71%** |

Variant A lost because every `andThen` copy left `collect` a closure (the
duplicated-name lift refusal), and the original `andThen`'s `collect` with it.

Self-check (`medaka check compiler/driver/medaka_cli.mdk`), base against E,
by heap setting:

| Heap | Rounds | Base instructions | E instructions | Change |
|---|---:|---:|---:|---:|
| default (unset) | 6 | 79.606 G | 79.500 G | −0.13% |
| 8 GiB | 3 | 57.283 G | 57.152 G | −0.23% |
| 2 GiB | 10 | 66.879 G mean, 66.792 G median | 67.618 G mean, 67.619 G median | +1.1% |

At 2 GiB both arms collect six times (`GC_PRINT_STATS=1`), and world-stopped
marking totals 6,623 ms in the base and 6,944 ms with the change: the heap
first grows after 277.6 MB of allocation in the base and after 265.8 MB with
it, so the collections fall at different points of the run and find
different amounts of live data. The base arm's rounds at 2 GiB spread over
1.0 G (66.71 to 67.75 G) and the change's over 6 M. At 8 GiB, where the
collector does least, the change is 131 M fewer instructions per round in
every round. Read as mutator work, the change saves 0.2% to 0.4%. Which
collections fall where is not something the change controls. CPU time did
not separate at any setting (2 GiB: 18.67 s base mean, 18.55 s; default heap:
23.75 s, 24.37 s; rounds of the same arm vary by up to 4 s).

The binary growth is mostly lambda bodies that clang now inlines a loop into
(`mdk.gen.lambda.*`, the largest +5.4 KB) and the callers that received
them; no single class dominates.

## Evidence and validation

- IR unit suites: `core_specialize_test` 23/23, `core_opt_inline_test` 45/45,
  `core_opt_simplify_test` 89/89, `core_opt_static_args_test` 13/13,
  `core_walk_test` 27/27; snapshots blessed for the five modules.
- 22 gates pass on the change: `selfcompile_fixpoint`,
  `diff_compiler_selfproc`, `diff_compiler_llvm_modules`, `diff_native_cli`,
  `native_fixtures_run`, the three `diff_compiler_engines` parts, the four
  `wasm_diff_wasm*` gates, `diff_compiler_perf_scaling`,
  `diff_compiler_core_ir_typed_modules`, `diff_compiler_dispatch_shape`,
  `diff_compiler_emitted_code_floor`, `diff_compiler_lint_baseline`,
  `stage_counts` and the four `pds_test_constant_time_*` gates.
- A probe over `span`, `findIndex`, `mapWithIndex` and `flatMap` with lambdas
  gives the same output natively and on the VM; it is the program that found
  the `CDict` renaming bug.
- The full suite is owed to CI.
- Rounds: `selfcheck-2gib-10x.txt`, `selfcheck-default-heap-6x.txt`.

## Limits and follow-up

- `any`, `all` and `elem` are defined point-free (`any f = foldUntil … False`),
  so a call `any p xs` passes more arguments than the definition takes and the
  specializer refuses it as unsaturated (355 such calls in the compiler). The
  eta pass would give them their list parameter but runs last, after every
  optimisation, and refuses a lambda argument as not atomic.
- A local function whose arithmetic the typechecker generalises (`go i … =
  … i + 1 …` with no signature) takes a `Num` dictionary, and every
  iteration dispatches `+` through it: `findIndex`'s `go` does. GHC's
  MonoLocalBinds would not generalise a local that captures a lambda-bound
  name. This is a typechecker question, not an optimiser one.
- A call of `flatMap` with a named function (`flatMap eagerRefs es`) still
  reaches `andThen` through a dictionary.
