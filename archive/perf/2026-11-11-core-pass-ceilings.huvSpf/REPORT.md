# What a `check` allocates, and the ceiling of each candidate Core pass

**Status:** CLOSED RECORD.
**Date:** 2026-11-11 (measured 2026-11-10 local)
**Outcome:** inconclusive as a change (nothing was changed in the tree); a census of allocated
cells by kind, a measured ceiling per candidate optimisation, and one two-arm prototype
**Sources:** `5e929da97558ab7e42bdcfd7d7a304a71582fd79`, `./medaka` built there with `make medaka`;
the prototype arm is that commit plus [prototype.patch](prototype.patch). The callgrind profile is
the 2026-11-10 baseline's, taken at `db4b756c0a7eaed02a003cb16dfdf27a948858f3`.
**Related work:** epic #5058, #5069 (static constant constructors), sprint core-static-data #5140,
the baseline [../2026-11-10-ocaml-haskell-baseline.1uUYEL/REPORT.md](../2026-11-10-ocaml-haskell-baseline.1uUYEL/REPORT.md)

## Conclusion

On `medaka check compiler/frontend/lexer.mdk` the compiler allocates 22.06 M cells (670 MB
requested). No Core IR pass has a large ceiling on that workload: most cells are data the program
needs. Ranked by what was measured:

| Candidate | Ceiling on the check | Kind of evidence |
|---|---|---|
| Static constant constructors (#5069) | −2.26% cells, −2.31% instructions | two-arm prototype |
| Parser-monad closures (arity through `ParserE`) | 6.5% of cells | count by lambda |
| Tuple results returned unboxed | about 3.7% of cells | estimate (see Limits) |
| `Some` built by a callee and matched by its caller | below 8.3% of cells (all `Some` cells) | count by kind; removable share not measured |
| Tuple-scrutinee decisions (`match (a, b)`, #5038, #2729 shape 1) | at most 1.3% of cells | profile, one site dominates |
| Dictionary specialisation reach (#5071, #4921) | 0.86 M interface-slot calls of about 99 M calls | profile |
| Floats across calls (#5070) | 0.04% of cells | count by kind |

The same prototype removes 24.5% of `bintrees`' instructions and 4.6% of `exprsimp`'s. Static
constant constructors was therefore cut as the next optimiser sprint (#5140). The order posted after
sprint core-known-constructor (multi-column decisions first) was ranked by static site count (157
sites) and does not survive the dynamic count.

A planner should read this as a ceiling table for the compiler's own workload. The benchmark gaps
against GHC that specialisation and float unboxing would close are real, but they do not show up in
a `check`.

## Method and controls

**Cells by kind.** [histarm.py](histarm.py) builds the compiler against a private copy of
`runtime/` in which `mdk_alloc` and `mdk_alloc_atomic` record the header word and requested size of
the previous cell each time they are called (by then the emitted code has stamped the header), and
write the table at exit to `$MDK_ALLOC_HIST`. Closure cells are also counted by code pointer, written
to `$MDK_ALLOC_HIST.clo` as offsets from the load base. The tree is a symlink farm, as
`scripts/perf_alloc/arms.py` builds; nothing in the checkout is written.

```sh
python3 histarm.py "$PWD" /abs/empty/scratch compiler/driver/medaka_cli.mdk   # about 5 minutes
MEDAKA_ROOT="$PWD" GC_MARKERS=1 MDK_ALLOC_HIST=/abs/scratch/check.hist \
  /abs/empty/scratch/medaka_cli check compiler/frontend/lexer.mdk
python3 histread.py /abs/scratch/check.hist /abs/empty/scratch/medaka_cli.ll  # kinds, user headers named
python3 cloread.py /abs/scratch/check.hist.clo /abs/empty/scratch/medaka_cli 22058398
```

Run the instrumented binary with `MEDAKA_ROOT` set to the checkout, not to the farm. Headers are
classified by `runtime/medaka_abi.h`: `MDK_TUPLE_TAG`, `MDK_REF_TAG`, the reserved builtin ids
(cons, `Some`, `Ok`), a small arity word for a closure, `-1` for a partial application; any other
tagged header is a user constructor or record, named by the functions that store it most often in
the kept IR. A first word that fits none of these (a runtime buffer, a dictionary's hashed head) is
one bucket.

**Static counts.** [constsites.py](constsites.py) counts `mdk_alloc` sites in a kept IR whose every
stored word is a constant. [tuplesites.py](tuplesites.py) classifies the sites of one header by what
the function does with the cell. [irfn.py](irfn.py) prints one function's IR or its allocation-site
count.

**Profile-derived figures.** [k1dyn.py](k1dyn.py) and [cgcalls.py](cgcalls.py) read a callgrind
profile of the same command (`GC_MARKERS=1 valgrind --tool=callgrind ./medaka check
compiler/frontend/lexer.mdk`). The profile used is machine-local (see Evidence);
[k1_sites.tsv](k1_sites.tsv) is the tuple-scrutinee site table from the core-known-constructor
census (#5076).

**Prototype.** [prototype.patch](prototype.patch): in the LLVM emitter, a saturated constructor
application whose operand words are all constants becomes a private constant global through the
existing `emitConstDictCell`. An emitter was built from the patched tree with
`./medaka build compiler/entries/llvm_emit_modules_main.mdk -o <emitter>` and selected with
`MEDAKA_EMITTER=<emitter>`; the compiler measured in the prototype arm was emitted by it (again
through `histarm.py`, so both arms carry the histogram hook). Instructions are from
`valgrind --tool=callgrind`, one run per arm (the counts are deterministic to 0.01% on this box per
the baseline report). The benchmark programs are the baseline's `bintrees` and `exprsimp`.

## Results

Cells allocated by `check compiler/frontend/lexer.mdk` ([results/cells_base.txt](results/cells_base.txt)):

| Kind | Share of cells | Share of bytes |
|---|---:|---:|
| User constructors and records | 39.4% | 43.2% |
| of which the `map` node (`Bin`) | 14.5% | 23.0% |
| Cons | 22.9% | 18.1% |
| Closures | 14.1% | 17.3% |
| `Some` | 8.3% | 4.4% |
| 2-tuples | 5.7% | 4.5% |
| Strings | 3.1% | 3.7% |
| Other pointer-free cells | 2.3% | 4.5% |
| `Ref` | 1.2% | 0.6% |
| 3-tuples | 0.8% | 0.8% |
| Arrays | 0.6% | 1.4% |
| Partial applications | 0.4% | 0.5% |
| Boxed floats | 0.04% | 0.03% |

Closures by the lambda they wrap, 3,112,338 in all ([results/closures_by_lambda.txt](results/closures_by_lambda.txt)):
the `ParserE` impl's `deferThen` 19.2% and `deferPure` 6.1%, lambdas in `frontend.parse_engine` 12.4%
and `frontend.parser` 8.6%: 46% of closures, 6.5% of all cells, come from the monadic parser. The
rest is spread: `frontend.ast` 6.1%, `types.tc_unify` 3.7%, `types.tc_solve` 3.2%, then a long tail.
Named partial applications are 11.4% of closures.

Tuple allocation sites ([results/tuple_sites.txt](results/tuple_sites.txt)): 4,606 sites; by
estimated dynamic weight, 57% are returned from the function, 38% are stored into another cell, 5%
are passed to a call.

Tuple-scrutinee decisions ([results/alloc_callers_and_k1.txt](results/alloc_callers_and_k1.txt)):
functions that hold such a site and were not inlined make 1,774 of 19,089,285 allocation calls. The
one hot site is `frontend.ast.tyConIdsConflict`, inlined into `sameTyConHead`, which makes 243,086
(1.3%), an upper bound since that function also receives two `Option` results.

Calls ([results/call_families.txt](results/call_families.txt)): 862,844 calls through an interface
slot and 120,586 through `__mdk_apply`, of about 99 M calls. The largest slot targets are `Ord` on
`RegKey` (284,398) and on `TabKey` (257,395), and `Thenable List`'s `andThen` (227,321).

The prototype (base, then prototype; output identical in every case):

| Workload | Metric | Base | Prototype | Change |
|---|---|---:|---:|---:|
| `check compiler/frontend/lexer.mdk` | cells | 22,058,398 | 21,559,130 | −2.26% |
| same | bytes requested | 670,283,707 | 660,858,437 | −1.41% |
| same (both arms carry the histogram hook) | instructions | 6,436,306,561 | 6,287,857,248 | −2.31% |
| same | `Some` share of cells | 8.28% | 7.32% | |
| `bintrees` | instructions | 1,840,617,673 | 1,389,881,320 | −24.5% |
| `exprsimp` | instructions | 1,634,534,117 | 1,559,719,092 | −4.6% |
| CLI's LLVM | all-constant allocation sites, of all `mdk_alloc` sites | 4,129 of 36,186 | 693 of 32,751 | |

The 693 sites left are cons cells built by the `::` operator, which the patch does not touch. Most of
the 4,129 sit in run-once initialisers (`backend.extern_catalog` 758, `tools.mcp` 158,
`backend.bc_isa` 139), so the static count overstates the runtime effect; the cell count is the
measure.

## Evidence and validation

Checked in beside this report: the three histograms (`check_lexer.base.hist`, its `.clo`, and
`check_lexer.proto.hist`; rows are key, size, count, where key is `2 * header + atomic`), every
script, each script's output under [results/](results/), the probe program
([probe.mdk.txt](probe.mdk.txt), stored with a `.txt` suffix so the commit hook does not lint it as
compiler source), and the patch.

Correctness of the prototype arm: `check` output byte-identical to base, and both benchmarks print
the same integer. No gate was run on it; it is a measurement arm, not a proposed change.

Machine-local and not durable: the callgrind profile
(`/var/tmp/medaka-scratch/claude-0/-root-medaka/4fa52b33-8a47-4534-8da6-3ac85e63b2c7/scratchpad/check_lexer.callgrind.out`),
the instrumented binaries and their kept IR, and the sprint directory
`/var/tmp/medaka-sprints/core-static-data/`. All are regenerated by the commands above.

## Limits and follow-up

- One workload. `check` of the lexer closure is parse- and typecheck-heavy; an emit or a full
  self-check weights the kinds differently. The parser-closure share in particular falls as the
  typechecker's share rises.
- The profile-derived figures are from `db4b756c0`, about a day older than the histogram's commit.
- The tuple split is an estimate: a function's profiled allocation calls are divided evenly over its
  allocation sites, and "returned" includes tuples that a caller keeps rather than takes apart.
- A ceiling is not a saving. Only the static-constructor row was measured as a change. The closure
  and tuple rows count cells of that kind, not cells a specific pass was shown to remove.
- The share of `Some` cells a pass could remove (a callee's result matched at once by its caller)
  was not measured; it needs a per-site count.
- The histogram hook costs instructions in both arms, so the −2.31% is relative to an inflated base;
  the cell counts are exact.
- The prototype is LLVM-only and marks fewer shapes than a Core pass would (no `::`, no records).
  Sprint #5140 carries the real change and re-measures at its head.
- Not surveyed: what `map` to `hash_map` (#5067) or the allocation path (#5061) would do to these
  shares; the `map` node alone is 14.5% of cells.
