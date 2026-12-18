# Inlining functions of several clauses, copying small arms, and a second inline round

**Status:** CLOSED RECORD.
**Date:** 2026-12-15
**Outcome:** improvement. `check` of `types/tc_infer.mdk` runs 1.53% fewer
instructions with the heap pinned (3.97% with the default heap), `check` of
`frontend/lexer.mdk` 1.44% fewer; allocation calls fall 3.0%. Generated
benchmark programs do not move.
**Sources:** base `1927df6c34` (worktree build); the change is the commit after
it on the local branch `perf/tracking-20261214`.
**Related work:** epic #5058, #5038 (multi-clause functions as one decision),
[the OCaml/GHC gap table](../2026-12-15-ocaml-ghc-optimisation-gaps.Hxt8iz/REPORT.md)
(rows "inline small functions", "case of case", "join points"), the
[2026-11-11 pass ceilings](../2026-11-11-core-pass-ceilings.huvSpf/REPORT.md)
(row "`Some` built by a callee and matched by its caller").

## Conclusion

The gap table named the `Option` a small helper returns and its caller matches
at once (`tabKeyOf` over `mkIdent` over `identOriginOf` and `Option`'s `map`).
GHC removes it with four things Medaka lacked. All four are now in the Core
optimiser:

1. **Multi-clause callees** (`core_opt_inline.mergedClauses`). A function, or an
   impl method with one entry per clause, whose clauses test one parameter by
   constructor patterns (fields variables or wildcards) and are exhaustive, or
   end in a variable, is read as one clause whose body is a decision on that
   parameter. The inliner's existing rules (P1 to P6) then apply to it. A clause
   whose body can fall through to the next clause is refused, and so is a
   literal pattern or a second tested parameter.
2. **Dupable arms in case-of-case (R7).** R7 refused when two results selected
   the same arm. It now copies an arm when its extra copies fit `copyBudget`
   (48 nodes); only one copy runs on any path.
3. **A `let` read once, as the scrutinee (R10).** `let x = e` followed at once
   by `match x`, whose arms do not read `x`, becomes `match e`. This is what an
   inlined call leaves when it binds its argument and the body matches it.
4. **A second inline round** (`reinline-small-calls`, `resimplify`). The callee
   table is built from the program the pass is given, so the first round judges
   `mkIdent` by its source body, a plain call. The second round sees the
   decision the first round made of it, as GHC's simplifier iterates over
   unfoldings it has already simplified.

`tabKeyOf` in the probe ([probe.mdk.txt](probe.mdk.txt)) is now one decision
on `origin`: no `Option`, no closure, no call ([probe-core.txt](probe-core.txt)).

Items 1 and 2 alone, without 3 and 4, moved nothing measurable (−0.04%, −0.01%
pinned): the helper chains in the compiler need all four.

## Method and controls

- **Arms.** Each arm is a full `make medaka` in its own worktree: base at
  `1927df6c34`; an R7-only arm (item 2 alone); the change. Instructions come
  from callgrind with `GC_MARKERS=1` ([chk3.sh](chk3.sh)), with the heap pinned
  (`GC_INITIAL_HEAP_SIZE=4GiB`, the mutator's work) and unpinned (the
  collector's work included).
- **Default-heap control.** The R7-only arm, whose pinned count is flat, reads
  −1.67% on `tc_infer` with the default heap: allocation changes move when the
  collector runs. The pinned counts carry the claim. The default-heap figure is
  indicative.
- **CPU time.** `check types/tc_infer.mdk`, base and change alternating, seven
  rounds each (`/usr/bin/time` user+sys, default heap, box otherwise idle).
- **Allocation calls.** Callers of `mdk_alloc` from a callgrind caller tree
  ([topalloc.py](topalloc.py)), base and change, `check frontend/lexer.mdk`
  pinned.
- **Benchmarks.** The 2026-11-10 programs built by each compiler; instructions
  under callgrind; outputs compared ([suite.tsv](suite.tsv): program, base
  output, base instructions, new output, new instructions).
- **Compile cost.** `build compiler/entries/lex_main.mdk` under callgrind (the
  driver: Core passes and LLVM emission, not clang) and its kept IR size
  ([emitab.sh](emitab.sh)).

## Results

| Workload | Base | R7 only | Change | Δ (change) |
|---|---:|---:|---:|---:|
| `check types/tc_infer.mdk`, pinned | 12,378,412,039 | 12,374,838,562 | 12,189,314,390 | −1.53% |
| `check frontend/lexer.mdk`, pinned | 1,834,690,278 | 1,834,361,524 | 1,808,194,661 | −1.44% |
| `check types/tc_infer.mdk`, default heap | 18,521,712,889 | 18,211,781,992 | 17,787,137,758 | −3.97% |
| `check types/tc_infer.mdk`, CPU s (median of 7) | 6.17 | | 5.91 | −4.2% |
| allocation calls, `check frontend/lexer.mdk` | 9,402,378 | | 9,120,481 | −3.0% |
| `build lex_main.mdk` driver instructions | 226,386,058 | | 225,421,925 | −0.4% |
| same, emitted IR bytes | 3,106,742 | | 3,103,305 | −0.1% |
| stdlib package IR bytes (stage B) | 14,613,737 | 14,631,664 | 14,572,662 | −0.3% |
| 14 benchmark programs | | | | within ±0.01%, same output |

CPU seconds per run (default heap): base 6.23 6.17 6.01 6.23 6.18 5.92 6.03;
change 5.84 6.06 7.18 5.56 6.04 5.91 5.62. The spread is the parallel
collector's; the means are 6.11 and 6.03.

Allocation calls removed, largest first ([alloc-callers-base.txt](alloc-callers-base.txt),
[alloc-callers-new.txt](alloc-callers-new.txt)): the lambda `mkIdent` passed to
`map` (98,885), `mkIdent`'s `Some` (32,553), `name_scope.bareBinding`
(18,827), `tc_unify.instantiateLegacyVarTracked` (41,132 to 24,567),
`tc_env.lookupMethodRowById` (12,193). Other rows are closures renumbered
between the two builds.

The second round does not cost compile time: the driver runs fewer
instructions on `lex_main`, because the compiler running it is itself faster.

Gates run on the change, all passing: `diff_compiler_dispatch_shape`,
`diff_compiler_selfproc`, `diff_compiler_engines_part1`/`2`/`3`,
`diff_compiler_lint_baseline`, `selfcompile_fixpoint`,
`diff_compiler_emitted_code_floor`, `pds/test/constant_time_parity`,
`pds/test/constant_time_public_key`, `pds/test/constant_time_reductions`,
`pds/test/constant_time_signing`. Unit tests: `core_opt_inline_test` 41/41,
`core_opt_simplify_test` 87/87, and the other `compiler/ir` siblings.

## Limits

- Two `check` workloads; both are typecheck-heavy. `build` of large programs
  was measured only through `lex_main`.
- Not covered: a decision on a tuple of calls (`conflict` in the probe,
  `sameTyConHead` in the compiler); a function testing two parameters; literal
  patterns; an arm too large to copy (a join point would be needed).
- The CPU-time sample is small and the collector's threads make it noisy; the
  instruction counts are the measurement.
- The full suite was not run locally; the gates above were.
- Machine-local: the scripts write under this session's scratch directory
  (`/var/tmp/medaka-scratch/claude-0/s/994869098313/scratchpad`), and the
  callgrind profiles stay there.
