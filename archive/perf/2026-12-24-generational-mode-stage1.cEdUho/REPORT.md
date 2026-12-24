# Generational mode as an opt-in: what the barrier costs with the mode off, what the mode gives

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement, opt-in. With the mode off the write barrier costs
0.5% of instructions on the compiler's `check` of itself and between nothing
and 0.8% on the benchmark programs. With the mode on
(`MEDAKA_GC_GENERATIONAL=1`) that `check` runs 7.6% fewer instructions in 26
to 30% less memory. Small allocating programs run 8 to 23% more instructions
with the mode on from the first call, and are unchanged when it turns on at
64 MiB of heap.
**Sources:** base `main` `504dfb06e` (the first rounds: `f98f33bf2`); candidate
the branch `gc/generational-mode` at the commit that files this report.
**Related work:** the screen that parked the mode,
[collector alternatives](../2026-12-24-gc-options-generational-refcount-sizing.yWJRRb/REPORT.md);
design, `compiler/RUNTIME-DESIGN.md` section 9.1.

## Conclusion

The earlier screen measured the mode on a prototype and parked it: CPU and
memory fell, wall-clock did not, and nothing checked the barrier. This change
makes the mode something that can be left in the tree. It adds a check of the
barrier that runs at every collection, a nightly gate with a fault it must
find, and a barrier small enough that a program which never turns the mode on
pays little for it.

Seven things were tried on the way to that cost. Each was measured, and the
ones that were dropped are the record this report exists for.

1. **Barrier entry points behind a call cost 1.7% of `check`** with
   collections off. Their tests now stand in the block of the runtime that is
   inlined into generated code.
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
   `main` proves away. Kept out of line, the loop is `main`'s again.
4. **A tag test written in the IR is cheaper and was still dropped.** With the
   stored word's tag tested in generated code before the call, a store of a
   tagged word folds away before the link and `check` costs +0.15% (first
   base, default collector). But it is a branch on a stored word in the IR of
   functions whose source has none, and `pds/test/constant_time_signing.sh`
   counts those in the signing closure. The barrier is one call, tested
   inside the runtime's inlined function: +0.5% on `check`, the benchmarks
   the same in both forms.
5. **Marking the barrier's declaration `inaccessiblememonly` changed nothing**
   (63.07 G both ways) and is not kept.
6. **libgc with page tables for 8 GiB of heap was dropped.** It gives the mode
   a further 0.8% on `check` (57.85 against 58.30 G) and took 6% off the
   list-sum benchmark with the mode off, which was not looked into. It also
   costs every program about 1.2 MB of resident memory from its first
   collection, which `test/net_fixtures/net_handle_churn.mdk` reports as 292
   pages of growth.
7. **The mode's code is compiled only against the vendored libgc's headers.**
   In every binary it added 7.2 KB to a 27.7 KB program
   (`test/diff_compiler_emitted_code_floor.sh`). Against any other libgc the
   mode cannot run, so there its two entry points are null constants and the
   compiler drops the mode from the runtime: +0.4 KB.

Wall-clock under the mode is no better on `check`, on a loaded box.

## Method and controls

Box: the shared 12-core development box, load average 15 to 25 from other
sessions during the final rounds, so CPU seconds and wall-clock are noisy and
instruction counts are the measure. Both compilers built with `make medaka`
(units, ThinLTO).

- **Self-check:** `medaka check compiler/driver/medaka_cli.mdk` over the base
  tree's sources, `perf stat -e instructions:u,task-clock`, peak RSS from
  `/usr/bin/time`, capped at 12 GiB, the arms interleaved (`m_abgc.sh.txt`).
  The first rounds add a pair with collections off (a 12 GiB initial heap, one
  marker; `m_ab.sh.txt`), which isolates the barrier's instructions.
- **Emitter:** the binary as emitter over the compiler's CLI graph
  (`m_emit.sh.txt`), mode off against mode on, same binary.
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

Mode off, final tree against `main` `504dfb06e`.

| Workload | Metric | `main` | Candidate | Change |
|---|---|---:|---:|---:|
| self-check, default collector | instructions, 2 runs each | 62.76, 62.75 G | 63.06, 63.07 G | +0.5% |
| self-check, default collector | peak RSS | 2,091 MB | 2,091 MB | none |
| hashbench | instructions | 118.4 M | 119.4 M | +0.77% |
| listops | instructions | 549.2 M | 551.3 M | +0.38% |
| listsum | instructions | 1,167.7 M | 1,169.3 M | +0.14% |
| typeclass | instructions | 885.6 M | 886.0 M | +0.05% |
| startup | instructions | 735.4 k | 735.6 k | +0.03% |
| bintrees, exprsimp | instructions | | | +0.02% |
| closures, collatz, fib, mandel, nqueens, sieve | instructions | | | 0.00% |
| fib binary, shared libgc | bytes | 27,736 | 28,112 | +376 |
| bintrees binary, shared libgc | bytes | 31,360 | 31,720 | +360 |

Mode on, final tree against itself with the mode off.

| Workload | Metric | Off | On | Change |
|---|---|---:|---:|---:|
| self-check | instructions, 2 runs | 63.06, 63.07 G | 58.31, 58.29 G | -7.6% |
| self-check | CPU seconds, 2 runs | 19.2, 20.8 | 17.2, 16.0 | noisy, lower |
| self-check | peak RSS, 2 runs | 2,091 MB | 1,538, 1,457 MB | -26 to -30% |
| self-check | wall, 2 runs | 15.9, 16.9 s | 16.6, 14.8 s | noisy, no claim |
| bintrees | instructions | | | +21.8% |
| listsum | instructions | | | +21.8% |
| hashbench | instructions | | | +23.1% |
| listops | instructions | | | +19.8% |
| exprsimp | instructions | | | +14.1% |
| typeclass | instructions | | | +8.4% |
| nqueens | instructions | | | +1.3% |
| every benchmark, on at 64 MiB | instructions | | | within 0.2% |

A small program that allocates collects about twice as often in the mode and
has little old data to skip, which is why a threshold (`MEDAKA_GC_GENERATIONAL=64`)
is the form a default would take. Output was byte-identical in every arm.

The emitter was measured on an earlier form of the branch only (item 4's IR
test, item 6's page tables), two runs each, same binary: instructions 175.5 G
off against 166.9 and 167.3 G on (-4.8%), CPU 63 against 55 s, peak RSS 4,104
against 3,360 MB, wall 52 against 49.6 s. It was not run again on the final
tree; the box was too loaded for a 50 s wall-clock to mean anything.

The forms that were replaced, mode off against the first base `f98f33bf2`:

| Form | self-check, collections off | listops | sieve |
|---|---:|---:|---:|
| three barrier calls, out of line | +1.7% | | |
| their tests inlined, hole barrier by collection count | +0.95% | +4.0% | +22.1% |
| store barrier only, tag test in the IR, announcing call inlined | +0.46% | +0.04% | +55.2% |
| the same, announcing call out of line | | +0.39% | +0.02% |
| store barrier as one call (final) | | +0.38% | +0.00% |

## Evidence and validation

- `raw/self-check-final.txt`, `raw/benchmarks-final.txt`: the counts of the
  two tables above. `raw/self-check-and-emitter-first-forms.txt`: the earlier
  rounds, on earlier forms.
- `test/gc_generational_test.mdk`: 3 of 3 pass; with every barrier a no-op
  (`MEDAKA_GC_GEN_NOBARRIER=1` in the environment of the whole run) 0 of 3.
- `raw/corpus-llvm-fixtures.txt`, `raw/corpus-heavy.txt`: 403 programs print
  the same plain and in the mode, over 13,803 runs of the check. Two differ,
  both in an allocation figure they print. 22 do not build as lone programs
  (internal primitives, or fixtures meant to be refused). Run on the form of
  item 4, whose barrier set is the final one.
- The stack rule: bdwgc 8.2.8 with the tree's patches and the `GC_dirty` call
  of `GC_mark_and_push_stack` removed, linked through `GC_PREFIX`. Under the
  check with forced collections `tail_construction` and
  `closures_and_builders` abort on "marked cell ... holds ... the unmarked
  cell"; `heap_held_stores`, whose stores carry the barrier, runs clean.
- The first CI run was red on three gates, each a finding above:
  `diff_compiler_emitted_code_floor` (item 7), `pds_test_constant_time_signing`
  (item 4), `diff_net` (item 6). All three pass on the final tree.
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
- Item 4's other form is open to whoever weighs 0.35% of `check` above an
  unchanged manifest in the constant-time gate.
