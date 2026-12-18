# What OCaml and GHC optimise that Medaka does not; dictionary specialisation made transitive

**Status:** CLOSED RECORD.
**Date:** 2026-12-15
**Outcome:** one improvement (dictionary specialisation passes a known
dictionary on and follows it into the callees: `typeclass` −48.7% instructions),
one candidate blocked (allocation combining), and a refreshed gap table against
OCaml and GHC.
**Sources:** baseline `9ba2b87d92` (worktree build); the change is the commit
after `22516674ba` on the local branch `perf/tracking-20261214`.
**Related work:** epic #5058, #5071 (a function called with a constant
dictionary is not specialised), #5038 (multi-clause functions as one decision),
#2729 (IR volume), the
[2026-11-10 baseline](../2026-11-10-ocaml-haskell-baseline.1uUYEL/REPORT.md) and
[2026-11-11 pass ceilings](../2026-11-11-core-pass-ceilings.huvSpf/REPORT.md).

## Conclusion

1. **Dictionary specialisation, extended.** The specialiser copied a function
   for a closed dictionary only when the function was self-recursive *and*
   dispatched a method through the dictionary itself. `typeclass`'s `run` only
   passes its `Vec a` on to `step` and `norm`, so nothing was specialised. Now:
   - passing the given on as another function's one dictionary counts as a use,
     and inside the copy that occurrence names the selected instance;
   - the copies' own call sites are then selected too, in creation order, and
     there a non-recursive callee qualifies, because its dictionary is now a
     constant. A site in the program's own code still needs a recursive callee;
     the existing budgets (16 workers, 768 added nodes) bound the whole run.

   `typeclass` goes from 2,006.8 M to 1,029.5 M instructions (−48.7%), against
   905.1 M for the same program specialised by hand
   ([typeclass_by_hand.mdk.txt](typeclass_by_hand.mdk.txt)). It is now 0.71×
   OCaml's instructions (was 1.38×) and 4.0× GHC's (was 7.9×); GHC also unboxes
   `V2`. The thirteen other programs move by at most 0.01% with the same output.
   The compiler itself does not move (`check` of `types/tc_infer.mdk` −0.02%,
   of `frontend/lexer.mdk` +0.004%): calls through an interface slot are 1.1% of
   its 340 M calls on the first.
2. **Allocation combining, blocked.** OCaml's backend merges allocations in one
   basic block into one heap bump (`Comballoc`). On `check
   compiler/frontend/lexer.mdk`, 12.0% of allocation calls directly follow
   another allocation in the same block with no call between
   ([adjacent-allocations.txt](adjacent-allocations.txt)). Combining them in
   Medaka makes the second cell an interior pointer of one collector object, and
   the VM validates a heap cell with `GC_base(p) == p` (`runtime/vm/value.c`
   `measure`), so a combined cell handed to the VM would read as not a cell. It
   needs a VM-side change first; not attempted.
3. **The rest of the table below** is ranked for the two workloads that matter:
   the compiler's own runs (box throughput) and generated programs.

## Optimisations OCaml and GHC make, and where Medaka stands

| Optimisation | OCaml | GHC | Medaka | Evidence here |
|---|---|---|---|---|
| Inline small functions | Closure, flambda | simplifier | `core_opt_inline` (one-clause callees only); clang inlines the rest | a multi-clause callee is never inlined in Core, so the rewrites below never see its result: `sameTyConHead` keeps two allocations per side ([option_through_clauses.mdk.txt](option_through_clauses.mdk.txt)) |
| Case of known constructor, case of case | flambda2 match-in-match | simplifier | `core_opt_simplify` R5, R7, R8 | R7 refuses when two results select the same arm (no join points): `Some` from two clauses stays allocated |
| Join points | static catch/exit | join points | none | what R7 needs for repeated arms |
| Specialisation at known dictionaries | flambda (functors) | SPECIALISE, auto-specialisation | **extended here** | `typeclass` −48.7% |
| Worker/wrapper unboxing, constructed-product returns | flambda2 unboxing | demand analysis, CPR | none | `typeclass` is still 4.0× GHC (two `V2` cells per step); tuple returns about 3.7% of a check's cells (2026-11-11) |
| Floats unboxed across calls | Cmm unboxing | worker/wrapper | partial (#5070) | `mandel` 2.95× OCaml |
| Constants built once | structured constants | static closures | `core_opt_static` | `bintrees` 0.77× OCaml |
| Common subexpressions | CSEgen (pure primitives) | CSE | primitives only, by clang | `bintrees` 3.5× GHC; out of the epic's scope |
| List fusion | none | RULES | none | `listops` 22× GHC; out of scope |
| Allocation combining | Comballoc | heap check per block | none | 12.0% of allocation calls; blocked (conclusion 2) |
| Inline allocation fast path | yes | yes | out of line | rejected in #5061 (build CPU +26.6%) |
| Tuple scrutinee without the tuple | `for_multiple_match` | desugaring | Core keeps it, clang deletes it | runtime nil (`sameTyConHead`'s disassembly has no tuple); IR volume only (#2729) |
| Lambda lifting, tail calls, devirtualising a sole impl | yes | yes | `core_opt_lift`, `musttail`/TRMC, `core_opt_devirt` | — |

For the compiler's own runs the ranking is short. Half of a `check`'s
instructions are the collector's and the allocator's, and most cells are data
the compiler keeps (2026-11-11). The candidates that remove cells it does not
keep are join points plus multi-clause inlining (the `Option`/`Result` a small
helper returns and its caller matches at once) and worker/wrapper returns.
Neither has a measured ceiling yet; the 12.0% adjacent-allocation figure is a
ceiling on allocator *calls*, not on collector work.

## Method and controls

- **Suite.** The 2026-11-10 programs rerun with its `bench.py` against this
  tree's `./medaka` (OCaml 5.3.0, GHC 9.6.6), from a scratch copy so the
  archived `results.json` is untouched; tables in
  [suite-2026-12-15.md](suite-2026-12-15.md). `wordfreq_hash` no longer builds
  (`hash_map` renamed `findWithDefault`) and is left out.
- **Change, two arms.** [suiteab.sh](suiteab.sh) builds each program with the
  baseline worktree's `./medaka` and this one's, and counts instructions under
  callgrind with `GC_MARKERS=1` (exact run to run). Compiler arms: `check` of a
  file, each binary in its own tree, `GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=4GiB`.
- **Adjacent allocations.** [allocsites.py](allocsites.py) reads a callgrind
  profile taken with `--dump-instr=yes` and the binary's disassembly, and counts
  allocation calls whose previous call in straight-line code (no jump, no jump
  target between) is also an allocation.
- **Specialiser decisions** come from `MEDAKA_SPECIALIZE_REPORT=1`.

## Results

| Workload | Base | Change | Δ |
|---|---:|---:|---:|
| `typeclass` (instructions) | 2,006,750,755 | 1,029,501,329 | −48.7% |
| same, specialised by hand | | 905,053,541 | |
| other 13 programs | | | within ±0.01% |
| `check types/tc_infer.mdk` | 12,371,705,925 | 12,369,538,563 | −0.02% |
| `check frontend/lexer.mdk` | 1,834,472,563 | 1,834,544,308 | +0.004% |

Workers in the compiler's own binary: both pinned String `map.get`/`map.has`
workers stay. Budget order now gives `map.difference` (Int, String) and
`set.difference` (String) workers and drops `set.insert` (String).

## Limits

- One benchmark carries the gain. What it shows is the mechanism: interface-
  generic code that passes its dictionary along, called at a known instance.
- Worker scanning shares the existing first-come budget, so a program with many
  sites can still run out before a hot one.
- The full suite was not run locally; targeted gates were (see the commit).
