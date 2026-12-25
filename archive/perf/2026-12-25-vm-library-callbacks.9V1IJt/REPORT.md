# A library callback enters the VM for a third to a half of what it cost

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** base `257d0157902339a8e5e5dc03e5845c68744d600c`; the candidate is the commit that adds this report.
**Related work:** #5689 (a library callback re-enters the VM per element), #5243 (recursion through a
library callback overflows the C stack).

## Conclusion

Programs that hand small callbacks to library loops run in 13% to 72% fewer
instructions, and the hash-map counting step of #5689 is 1.9 times OCaml's bytecode
interpreter in user cycles where it was 2.5 times. Programs without callbacks run in
9% fewer instructions, since dispatch lost a check.

Recursion through a library callback goes about 300,000 levels deep where it went
110,000. A native build goes past 4 million, so a limit remains; the engines chapter
of the user documentation states it.

## Method and controls

`perf stat -e instructions:u,cycles:u` of `medaka run <program>` with a warm run cache,
on x86-64 Linux; each program in `evidence/` (copied to a `.mdk` file) runs its loop over a million elements
(`sort` and `tmap` over 100,000). Start-up, about 40 million instructions, is
included. Per-function costs come from callgrind over the same programs at a tenth of
the size. Instruction counts repeat to under 1%; cycles on this shared machine vary by
up to 30%, so the counting step gives the least and the median of 11 runs.

The counting step is `hs` minus `h0`, and `step.ml` minus `step0.ml` for OCaml 5
bytecode: the same words without the counting.

## Results

| Workload | Before, M instructions | After | Change |
|---|---:|---:|---:|
| `fold` over a list | 1776.5 | 886.5 | -50% |
| `any` | 1795.5 | 907.5 | -49% |
| `map` | 1827.0 | 938.0 | -49% |
| `filter` | 1800.7 | 912.7 | -49% |
| `sortBy`, 100,000 | 361.7 | 313.8 | -13% |
| `fold` over an array | 3431.3 | 951.3 | -72% |
| fold over a tree map, 100,000 | 549.3 | 287.4 | -48% |
| hash-map update per element | 5893.2 | 3870.9 | -34% |
| word count, both maps | 8994.2 | 6327.8 | -30% |
| list loop in bytecode, no callback | 1326.5 | 1203.5 | -9% |
| `fib 30`, no callback | 1092.2 | 994.3 | -9% |

| Counting step of #5689, M user cycles | Before | After | OCaml bytecode |
|---|---:|---:|---:|
| least of 11 | 1473 | 1121 | 586 |
| median of 11 | 1505 | 1196 | 646 |

| Depth reached | Before | After |
|---|---:|---:|
| through `fold` or `map` | 111,344 | 321,292 |
| through `any` | 109,391 | 309,574 |
| through `Map.foldWithKey` | 108,415 | 297,856 |

One crossing cost about 1,075 instructions. By cause:

| Cause | Before | What changed |
|---|---:|---|
| frame set-up and arguments | 116 | a direct path for an exact call of a closure |
| proving the closure and its owner | 188 | one size lookup, then a memo that holds until a collection |
| budget entry and leave | 140 | call sites are borrowed, not cleared per entry |
| stack reservation and release | 189 | word and frame stacks start in the caller's free space |
| C prologues, result record, scopes | 209 | the entry keeps its cold paths and records out of its frame |
| bytecode of the body | 133 | leaf callbacks run without an execution |

A leaf callback, one that calls and writes nothing, now costs about 200. The word count
also gained from a closure without captures being made once per program, from a larger
memo of static cells, and from a wider filter in front of the adapter search, whose
false positives cost 100 instructions a call.

The mutex of #5689's fourth lever is the collector's: in a callgrind profile of both
counting steps, two thirds of the `pthread_mutex_trylock` calls come from
`GC_acquire_mark_lock` and one third from `GC_generic_malloc_many`, which refills a
thread's free list. It is not taken per element.

## Evidence and validation

The programs are in [evidence](evidence/). `test/vm/callback_test.c` runs leaf callbacks
with and without the leaf path under every small limit of words, frames and steps, and
compares value, counts and fault. `test/diff_compiler_eval_scaling.sh` holds ceilings of
instructions per element for both kinds of callback. 303 generated programs, two
thirds of them ending in a trap, and 151 generated programs dense in library callbacks printed
what their generator's model expects, apart from those `check` refuses and one where
the model is contradicted alike by the VM before and after, the evaluator and the
native build.

## Limits and follow-up

Pre-specialised string and integer keys, the third lever of #5689, were not tried. A
callback that calls anything, such as the `each` callback of the counting step, is an
execution as before: in the gate's programs an element costs 1,658 instructions with one
and 844 with a leaf, the list included (2,180 and 1,736 before).
