# Generational mode as an opt-in: what the barrier costs with the mode off, what the mode gives

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement, opt-in. With the mode off the write barrier costs
between nothing and 0.9% of instructions on the benchmark programs and 0.15%
on the compiler's `check` of itself. With the mode on (`MEDAKA_GC_GENERATIONAL=1`)
that `check` runs 7 to 8% fewer instructions in 25 to 31% less memory, and the
emitter 5% fewer instructions in 18% less memory. Small allocating programs
run 4 to 35% more instructions with the mode on from the first call, and are
unchanged when it turns on at 64 MiB of heap.
**Sources:** base `main` `f98f33bf2`; candidate the branch
`gc/generational-mode` at the commit that files this report.
**Related work:** the screen that parked the mode,
[collector alternatives](../2026-12-24-gc-options-generational-refcount-sizing.yWJRRb/REPORT.md);
design, `compiler/RUNTIME-DESIGN.md` section 9.1.

## Conclusion

The earlier screen measured the mode on a prototype and parked it: CPU and
memory fell, wall-clock did not, and nothing checked the barrier. This change
makes the mode something that can be left in the tree. It adds a check of the
barrier that runs at every collection, a nightly gate with a fault it must
find, and a barrier small enough that programs which never turn the mode on do
not pay for it.

Three things decided the cost with the mode off. Each was measured, and each
of the first forms is a dead end worth keeping on record.

1. **Barrier entry points behind a call cost 1.2% of `check`.** Generated code
   called three runtime functions. Moving their tests into the block of the
   runtime that is inlined into generated code brought that to 0.5%.
2. **A function that fills a cell it allocated needs no barrier at all.**
   libgc, in a threaded build, records dirty every cell a stack or a register
   points into when a collection runs (`GC_mark_and_push_stack`). So the
   tail-construction loops, the array builder and the closures of a recursive
   group, which hold the cell they fill, were given back their code as on
   `main`; only `setRef` and `arraySetUnsafe` keep a barrier. The list
   benchmark went from +4.0% to +0.4%. A libgc built without that line fails
   the gate's two fixtures that build lists and arrays, under the check.
3. **A 55% slowdown of the sieve loop was not the barrier.** The call that
   announces a program's barriers stands at the head of the entry function.
   Linked in, its body counted against what the optimizer would inline there,
   and the sieve's inner loop kept an overflow check and a bounds check that
   `main` proves away. Kept out of line, the loop is `main`'s again (+0.02%).
   The store barrier tests the stored word's tag in the IR, before its call,
   so a store of a constant folds to nothing before the link.

Wall-clock under the mode is no worse on `check` and about 5% better on the
emitter, on a loaded box; neither is a claim about a quiet one.

## Method and controls

Box: the shared 12-core development box, load average 15 to 17 from other
sessions during the final rounds, so CPU seconds and wall-clock are noisy and
instruction counts are the measure. Both compilers built with `make medaka`
(units, ThinLTO), the candidate in two stages from the committed seed.

- **Self-check:** `medaka check compiler/driver/medaka_cli.mdk` over the base
  tree's sources, `perf stat -e instructions:u,task-clock`, peak RSS from
  `/usr/bin/time`, capped at 12 GiB. Three rounds, the three arms interleaved
  (`m_abgc.sh.txt`). One further pair with collections off (a 12 GiB initial
  heap, one marker; `m_ab.sh.txt`), which isolates the barrier's instructions.
- **Emitter:** the binary as emitter over the compiler's CLI graph
  (`m_emit.sh.txt`), mode off against mode on, two rounds, same binary.
- **Benchmarks:** the programs of the
  [2026-11-10 baseline](../2026-11-10-ocaml-haskell-baseline.1uUYEL/REPORT.md),
  each built by both compilers, median of three instruction counts with one
  marker (`suite_off.sh.txt`); then the candidate's binary with the mode on
  from the first call and on at 64 MiB.
- **Correctness:** `test/gc_generational_test.mdk`; every program of
  `test/llvm_fixtures`, `test/bench_fixtures`, `test/closure_alloc_fixtures` and
  `test/construct_fixtures` built once and run plain and in the mode with the
  check on and collections forced (`corpus_one.sh.txt`, `corpus_all.sh.txt`).

The scripts name scratch paths of the measuring box; they are a record of the
commands, not something to run unchanged.

## Results

Mode off: the candidate against `main`.

| Workload | Metric | `main` | Candidate | Change |
|---|---|---:|---:|---:|
| self-check, default collector | instructions, median of 3 | 61.91 G | 62.01 G | +0.15% |
| self-check, default collector | peak RSS | 2,075 MB | 2,083 MB | +0.4% |
| self-check, collections off | instructions | 50.58 G | 50.81 G | +0.46% |
| bintrees | instructions | 1,162.4 M | 1,163.1 M | +0.07% |
| exprsimp | instructions | 1,324.0 M | 1,325.2 M | +0.09% |
| hashbench | instructions | 118.6 M | 119.6 M | +0.85% |
| listops | instructions | 549.2 M | 551.3 M | +0.39% |
| listsum | instructions | 1,168.4 M | 1,096.6 M | -6.15% |
| sieve | instructions | 206.9 M | 207.0 M | +0.02% |
| typeclass | instructions | 885.5 M | 887.7 M | +0.25% |
| startup | instructions | 739.6 k | 777.2 k | +5.09% |
| closures, collatz, fib, mandel, nqueens | instructions | | | within 0.01% |

The collections-off row was taken one runtime edit before the final tree (the
announcing call still inlined). `startup` is 38 thousand instructions of
reading the mode's environment. `listsum`'s fall was not looked into.

Mode on: the candidate against itself with the mode off.

| Workload | Metric | Off | On | Change |
|---|---|---:|---:|---:|
| self-check | instructions, median of 3 | 62.01 G | 57.16 G | -7.8% |
| self-check | CPU seconds, 3 runs | 21.3, 21.0, 21.8 | 20.2, 20.5, 18.5 | noisy, lower |
| self-check | peak RSS, 3 runs | 2,083 MB | 1,440, 1,563, 1,455 MB | -25 to -31% |
| self-check | wall, 3 runs | 16.6, 17.0, 17.5 s | 18.8, 18.9, 17.4 s | noisy, no gain |
| emitter | instructions, 2 runs | 175.5 G | 166.9, 167.3 G | -4.8% |
| emitter | CPU seconds, 2 runs | 62.6, 63.5 | 55.1, 55.5 | -12% |
| emitter | peak RSS, 2 runs | 4,104 MB | 3,359, 3,366 MB | -18% |
| emitter | wall, 2 runs | 52.4, 51.7 s | 49.6, 49.6 s | -5% |
| bintrees | instructions | | | +19.8% |
| listops | instructions | | | +26.1% |
| listsum | instructions | | | +20.5% |
| hashbench | instructions | | | +35.4% |
| exprsimp | instructions | | | +7.8% |
| typeclass | instructions | | | +4.0% |
| every benchmark, on at 64 MiB | instructions | | | within 0.1% (startup +0.3%) |

A small program that allocates collects about twice as often in the mode and
has little old data to skip, which is why a threshold (`MEDAKA_GC_GENERATIONAL=64`)
is the form a default would take. Output was byte-identical in every arm.

The forms that were replaced, mode off against `main`:

| Form | self-check | listops | sieve |
|---|---:|---:|---:|
| three barrier calls, out of line | +1.2% | | |
| their tests inlined, hole barrier by collection count | +0.5% | +4.0% | +22.1% |
| store barrier only, tag test in the IR, announcing call inlined | | +0.04% | +55.2% |
| the same, announcing call out of line (final) | +0.15% | +0.39% | +0.02% |

## Evidence and validation

- `raw/self-check-and-emitter.txt`, `raw/benchmarks-final.txt`: the counts
  above. The emitter rows of the first file with the labels `base`, `off1`,
  `off2`, `gen1`, `gen2` are from the first form and are superseded by the
  two-run rows quoted here.
- `test/gc_generational_test.mdk`: 3 of 3 pass; with every barrier a no-op
  (`MEDAKA_GC_GEN_NOBARRIER=1` in the environment of the whole run) 0 of 3.
- `raw/corpus-llvm-fixtures.txt`, `raw/corpus-heavy.txt`: 403 programs print
  the same plain and in the mode, over 13,803 runs of the check. Two differ,
  both in an allocation figure they print. 22 do not build as lone programs
  (internal primitives, or fixtures meant to be refused).
- The stack rule: bdwgc 8.2.8 with the tree's patches and the `GC_dirty` call
  of `GC_mark_and_push_stack` removed, linked through `GC_PREFIX`. Under the
  check with forced collections `tail_construction` and
  `closures_and_builders` abort on "marked cell ... holds ... the unmarked
  cell"; `heap_held_stores`, whose stores carry the barrier, runs clean.
- The typed IR goldens move by three lines each, all added: two declarations
  and the announcing call.
- Not run here: the full gate suite, which is CI's; any macOS build, where the
  mode is not offered.

## Limits and follow-up

- The mode is off unless the environment asks, and nothing in the tree asks.
  Whether the compiler, or every built binary, should turn it on at a heap
  threshold is not decided here.
- `medaka run` and `medaka test` take the ordinary collector: the VM stores
  without the barrier and turns the mode off when it loads bytecode.
- Not offered off ELF, nor against a system libgc.
- The check costs 32 bytes for each marked cell and a pass over the heap at
  each collection; it is a test tool.
- The runtime's C stores were read once for missing barriers by a reviewer
  whose coverage of the file is not certain; the check over the corpus and the
  compiler is the evidence that stands.
