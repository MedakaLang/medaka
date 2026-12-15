# Copies of a loop specialized on the function it is given

**Status:** CLOSED RECORD.
**Date:** 2026-12-15
**Outcome:** improvement. `check` of `frontend/lexer.mdk` runs 2.12% fewer
instructions with the heap pinned, `check` of `types/tc_infer.mdk` 2.35% fewer;
the whole self-check 1.44% fewer (mean of 10; median 1.58%). The `medaka` binary
is 2.4% smaller. Generated benchmark programs do not move.
**Sources:** base `412d99b331` (worktree build); the change is the commit after
it on the local branch `perf/tracking-20261214`.
**Related work:** #5451 (optimizer: static-argument specialisation),
[the OCaml/GHC gap table](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md)
(row "specialise a higher-order function to its function argument").

## Conclusion

A recursive function that passes one of its parameters on unchanged in every
recursive call, and only ever applies it, is now copied for each known function
a call gives that parameter (`compiler/ir/core_opt_static_args.mdk`, pass
`specialize-static-args`, between the first simplify and the second inline
round). The value is a lambda, a top-level function, a top-level function
partially applied to atoms, or a method at a constant instance. The copy drops
the parameter, takes the value's free locals as parameters of its own appended
after the others, and applies the value itself wherever the function applied
the parameter; the simplifier's R6 then reduces each application of a lambda
to a `let` and its body. GHC reaches the same code through its static-argument
transformation and SpecConstr, and OCaml's flambda by specialising a recursive
function to the closure a call passes.

`map (x => x + n) xs` becomes a call of a `map` copy whose recursive clause is
`(x + n) :: copy xs n`: no closure is allocated and no closure is called per
element. The functions are top-level bindings and the rows of an impl method at
one instance, so `List`'s `map`, `fold` and `filter` qualify.

The compiler's own build makes 3,520 copies of 53 functions, about 54,000 nodes
([copies.txt](copies.txt)): 1,677 of `map`, 412 of `filterList`, 401 of `fold`,
300 of `anyList`, 240 of `filter`. Each lambda they replace was a function of its
own plus the code that built its closure at the call, which is why the binary
shrinks.

A copy is made of a function body of at most 120 nodes, and a program's copies
add at most 262,144 nodes. Neither limit binds on the compiler: a build with the
total at 6,000 made 380 copies and gained 0.54% on the lexer probe, while
65,536 and 262,144 both make the same 3,520.

## Method and controls

Each arm runs from its own worktree with its own `medaka` built by
`make medaka`. Probe counts are callgrind Ir with one GC marker, with the heap
pinned at 4 GiB (mutator only) or left at its default. Self-check counts are
`perf stat -e instructions:u` with `GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=2147483648`,
rounds interleaved after one discarded warm-up, run with no source edits in
either worktree.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| `check frontend/lexer.mdk` | callgrind Ir, pinned heap | 1,805,943,164 | 1,767,669,453 | −2.12% |
| `check types/tc_infer.mdk` | callgrind Ir, pinned heap | 12,179,878,054 | 11,894,192,622 | −2.35% |
| `check frontend/lexer.mdk` | callgrind Ir, default heap | 1,960,163,640 | 1,856,690,413 | −5.28% |
| self-check | instructions:u, mean of 10 | 67.858 G | 66.880 G | −1.44% |
| self-check | instructions:u, median of 10 | 67.858 G | 66.784 G | −1.58% |
| self-check | user+sys CPU, mean of 10 | 19.31 s | 18.46 s | −4.4% |
| `medaka` binary | bytes | 26,023,864 | 25,398,936 | −2.40% |
| 14 generated benchmarks | instructions | — | — | within ±0.002% ([suite.tsv](suite.tsv)) |

The self-check rounds are in [selfcheck-10x.txt](selfcheck-10x.txt). The base
holds 67.856–67.861 G; the change is bimodal, nine rounds at 66.780–66.797 G and
one at 67.735 G, with no source edited in either worktree during the run. The
bimodality is the address-layout effect the 2026-12-14 `andThen` trial met; it
is reported, not explained. The default-heap figure includes the collector,
which has fewer closures to trace; it is one run per arm and noisier than the
pinned ones.

The generated benchmarks are single files built against the linked stdlib
package, so their calls of `map`, `filter` and `fold` reach no library body the
pass could copy (see Limits).

## Evidence and validation

`compiler/ir/core_opt_static_args_test.mdk` passes 10 of 10: a lambda with a
free local, the copy's body, a top-level function argument, two calls sharing a
copy, an impl row copied with every clause, and four refusals (a parameter
passed to another function, a recursive call that changes it, a wildcard clause
that recurses, a lambda reading a local constrained function). Each case also
runs the program in the Core interpreter before and after. The inliner,
simplifier, lowering, lift and dictionary-specializer suites pass (206 tests).

Twenty gates were run: the three engine shards, `selfcompile_fixpoint`,
`diff_compiler_selfproc`, `diff_compiler_core_ir_typed_modules`,
`diff_compiler_dispatch_shape`, `diff_compiler_emitted_code_floor`,
`diff_compiler_lint_baseline`, `diff_compiler_perf_scaling`, `stage_counts`,
`native_fixtures/run`, four Wasm gates and the four `pds_test_constant_time_*`
gates. One failed: `wasm/diff_wasm_modules` asserts that `w_dispatch_map_stack`
reaches the `List` `map` impl as a destination-passing loop, and the program's
`map (x => x * 2)` now calls a copy (which ran the 2,000,000-element list on V8
without overflowing). The fixture now calls `map` through an `@noinline` wrapper
whose function is a parameter, so it reaches the impl again; the gate and
`diff_compiler_llvm_modules` pass.

A probe capturing `U64`, `U32` and `Float` locals in lambdas passed to library
and user loops ([raw-probe.mdk.txt](raw-probe.mdk.txt)) prints the same
([raw-probe.out.txt](raw-probe.out.txt)) built by both compilers and run by the
VM; the new build makes 31 copies for it.

Two defects were found and fixed before measuring. Grouping an impl row's
entries by `entryIdentity` collapsed a row's clauses into its first, because the
identity leaves out the method; the copy of a two-clause method then lacked a
clause (caught by the impl-row test). And a lambda reading a local constrained
function was copied with a `CDict` naming a function out of scope (the emitter
refused it while building the compiler).

## Limits and follow-up

- A user program built against the linked stdlib package has no library bodies
  in its program, so its calls of `map` and the like are not copied; the
  compiler's own build and a whole-program `medaka build` are.
- A function that is not itself recursive is not copied, even when it hands the
  parameter to a local loop. `List`'s `andThen` (its local `collect`) is the
  largest such case in the compiler's profile. Most of its calls also go
  through `flatMap`, a constrained wrapper the dictionary specializer does not
  specialize (it is not recursive), so they reach `andThen` through a runtime
  dictionary. The same holds for `any`, `all` and `elem` (#5451's probe).
- A lambda that reads a local constrained function (`CDict` of a local) or a
  dictionary its caller was given is not specialized on.
