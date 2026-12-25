# Foldable scans of a known container, and local loops with a dictionary

**Status:** CLOSED RECORD.
**Date:** 2026-12-25 (UTC)
**Outcome:** improvement. A native scan of a `List` by `any`, `all`, `elem`,
`find`, `count` or a literal `foldUntil` costs 14 to 15 instructions per element
where it cost 54 to 137, and of an `Array` 8 to 9 where it cost 53 to 131. On the
VM a `where` loop used at one type runs 3.3 times fewer instructions. `check` of
the compiler runs 10.3% fewer instructions and emitting it 14.3% fewer.
**Sources:** base `511666653`; the candidate is the commit that adds this report.
**Related work:** #4921 (a `where`-local `go` is let-generalised), #5451 (a fold
with a literal step stays a closure call), #5405 (a `Foldable` scan of an `Array`),
[loop copies](../2026-12-15-static-argument-copies.1WJs0R/REPORT.md),
[lambda-to-loop chain](../2026-12-15-lambda-to-loop-chain.EBYnV1/REPORT.md).

## Conclusion

The static-argument pass already turned a loop handed a known lambda into a
first-order loop. The prelude's scans did not reach it. Five things were in the way:

1. `any f = foldUntil step False` was written without its container, so a call
   `any f xs` had one argument more than the definition takes and no pass treated
   it as saturated. The prelude's five scans now name the container.
   `take-tail-params`, the existing eta pass run a second time before the
   optimising ones and allowed to count a top-level head, gives any other such
   definition the parameters it lacks. It may not do so through a dictionary
   parameter unless the program is a whole one: an importing program's impl can
   take fewer parameters and do work before its last argument, which the added
   parameter would repeat.
2. A step kept in a `where` that reads its own dictionary (`elem`, `count`)
   blocked every later pass. `settle-local-functions`
   (`compiler/ir/core_opt_local_functions.mdk`, the one new pass) drops a local
   function's dictionary when every use passes the same one, and writes a function
   read once, as an argument, as the lambda it is.
3. The dictionary specializer took one dictionary at most, and only a call with a
   lambda or of a recursive function. It takes several, and a call of a function
   that hands a step to a method of its given (`elem`, `sum`).
4. The inliner's rule for a lambda argument (P7) left out impl entries. It takes
   one that passes the lambda on when called. One that returns a closure over the
   lambda (a monadic bind) is left to P5, which gives better code there.
5. `match (if hit then Break True else anyMiss)` was not simplified, since
   `anyMiss` is a top-level value and not a constructor. Case-of-case reads
   through such a value.

The typing rules do not change. On native, clang had already propagated the one
dictionary of the #4921 probe, so its loop is 18.06 either way; the VM and any
loop clang does not see through had the full cost.

A dictionary made constant leaves calls of `Num Int`'s methods where the source
wrote an operator. `inline-trivial-calls` writes them as the operator with the
call's location; without that an overflow in such a loop was reported with no
place.

## Method and controls

Native probes make 2,000 scans of 10,000 elements, and the figure is
`perf stat -e instructions:u` of the whole process divided by 20,000,000. The
scan's key changes on every call. Both arms are `make medaka` builds in worktrees
of their own, on one machine, clang 21.1.8. VM probes make 200 scans under
`medaka run` with `MEDAKA_NO_RUN_CACHE=1`; start-up, about 330 M, is included.
`check` ran three times per arm with `GC_MARKERS=1` and an 8 GiB initial heap over
the base's sources; the spread was under 0.02%. Emission is the emitter mode of
the units-built `medaka` in both arms, over the base's sources.

## Results

Instructions per element, native:

| Scan | List before | List after | Array before | Array after |
|---|---:|---:|---:|---:|
| `any`, lambda | 54.09 | 14.06 | 53.07 | 8.06 |
| `all`, lambda | 54.09 | 14.06 | 53.07 | 8.06 |
| `find`, lambda | 59.09 | 15.06 | 56.07 | 9.06 |
| `elem` | 57.09 | 14.06 | 56.07 | 8.06 |
| `count`, lambda | 137.07 | 14.06 | 131.08 | 8.06 |
| `foldUntil`, literal step | 84.80 | 15.06 | 70.34 | 8.06 |
| `fold`, lambda | 14.05 | 14.06 | 23.07 | 8.06 |
| `sum` | 43.06 | 16.06 | 37.07 | 11.06 |
| `any`, partial application of a named function | 54.09 | 31.06 | 53.07 | 24.07 |
| `find`, predicate known only at run time | | | 60.07 | 29.07 |
| `maximum` | 190.69 | 108.85 | | |
| loop written by hand | 14.06 | 14.05 | | |
| `array.find`, lambda | | | 9.06 | 9.06 |

Whole workloads:

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| #4921 `where` probe, native | instructions per step | 18.06 | 18.06 | 0 |
| #4921 `where` probe, VM | instructions | 7,980 M | 2,421 M | -69.7% |
| `any` over a `List`, VM | instructions | 2,895 M | 2,881 M | -0.5% |
| `count` over a `List`, VM | instructions | 3,061 M | 2,872 M | -6.2% |
| `maximum`, VM | instructions | 634 M | 455 M | -28.3% |
| `check compiler/frontend/lexer.mdk` | instructions | 1,791.8 M | 1,469.9 M | -18.0% |
| `check compiler/driver/medaka_cli.mdk` | instructions | 53,961 M | 48,417 M | -10.3% |
| emit `compiler/driver/medaka_cli.mdk` | instructions | 162.2 G | 139.1 G | -14.3% |
| IR of `medaka_cli.mdk` | bytes | 140,555,338 | 140,166,695 | -0.3% |
| `medaka` binary | bytes | 29,031,488 | 28,810,416 | -0.8% |

The specializer's worker budget went from 64 a program and 6 a function to 128 and
12: at the old limits seven workers of the compiler's build were refused, five of
them copies of `elem`. The body-size limit, 96 nodes, and the total of 4,096 added nodes are
as they were.

Most of the `check` row is one runtime cost. `mdk_find_tail_vector` looked a
function up by scanning a table with a row for each function the program names as a
value, on every tail call of a partial application. Sampled by instructions over
`check compiler/driver/medaka_cli.mdk`, that scan is 8.0% of the base and under
0.01% of the candidate, whose code no longer takes that path there. Other programs
still did: emitting a chain of 320 user-written binds took 10,977 M against the
base's 4,884 M. The lookup now keeps recent answers, and that emission takes
4,897 M. The base with this lookup was not built, so the share of the row left to
the passes, about 2.5%, is derived and not measured.

## Evidence and validation

- [per-element.tsv](per-element.tsv) holds every native probe,
  [probes.mdk.txt](probes.mdk.txt) the sources.
- `test/diff_compiler_dispatch_shape_test.mdk` holds the property: five scans call
  no dictionary slot and no closure and allocate nothing.
- `test/engine_fixtures/fold_step_known_container.mdk` and
  `local_loop_dictionary.mdk` hold hand-derived answers on every engine: a name an
  inlined step rebinds, one step at two types, a read before a write the step
  makes, the elements seen and their order.
- 341 generated programs of nested scans, folds and local loops, with printed
  traces, agreed with a Python model on the VM, native (whole program) and Wasm.
  The generator makes no program that traps. Ten hand-written ones that
  do were compared with the base on the VM, the tree evaluator and native; two of
  them lost the operator's location on native until the change above.

## Limits and follow-up

- The VM calls every step as a closure, because its programs get no loop copies.
  A scan there gains only where a dictionary goes.
- A step that is a partial application of a named function, or known only at run
  time, stays a call.
- `maximum` keeps its `Option` accumulator, a cell per element.
- A local function used at two instances keeps its dictionary.
