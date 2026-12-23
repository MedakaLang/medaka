# The Core lint: once by default, and one walk

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement. A default `medaka build` emit of the compiler's CLI graph
runs 9% fewer instructions, because the Core lint now checks one program in place of
one per pass. Where the lint still runs after every pass (`MEDAKA_CORE_LINT=1`: the
gates, `make test`, the two-stage build), it costs 55-60% fewer instructions and
allocates 70% fewer bytes.
**Sources:** base `d3b30b36d` (`main`); candidate is branch `perf/core-lint`.
**Related work:** the cost was found while measuring
[workers for functions that return a wrapped function](../2026-12-23-wrapped-function-workers.oCgFLL/REPORT.md).
[Emitter heap and Core fold](../2026-12-15-emitter-heap-and-core-fold.2Ggvbd/REPORT.md)
made an earlier cut to the same lint and left its default alone.

## Conclusion

Two changes.

1. **When the lint runs.** `PassConfig.lint` was a `Bool`; it is now
   `LintWhen = LintNever | LintLast | LintEveryPass`. With `MEDAKA_CORE_LINT` unset,
   the two emit entries behind `medaka build` check only the program the last pass
   leaves (`LintLast`). `1` checks the input and the program after every pass, as
   the default did before; `0` checks nothing. A fault under the default still stops
   the build as an internal error. It names no pass, and its text says to set
   `MEDAKA_CORE_LINT=1`.
2. **What a run costs.** `compiler/ir/core_lint.mdk` walked every body twice, once
   for scope and once for the spine and decision rules, built a list of faults with
   `flatMap` and `++` at every node, and rebuilt an ordered map of every
   program-level name per run. It is now one walk that adds faults to an
   accumulator, so a clean program allocates nothing for them, over a hashed set of
   the program-level names. `core_walk.bindPats` adds a variable or wildcard pattern
   to a scope without building a list of its names, which every scoped walk of the
   optimizer shares.

The every-pass check still runs wherever the passes themselves are under test:
`test/run_gates.sh` and `make test` set `MEDAKA_CORE_LINT=1`, and
`test/build_native_medaka.sh` now sets it for the tree's own emitter in a two-stage
build, which is the build CI takes.

## Method and controls

Workload: the emitter over a graph of the base tree,
`MEDAKA_EMITTER_MODE=1 <medaka> stdlib/runtime.mdk stdlib/core.mdk <entry> compiler stdlib`,
with `MEDAKA_MODULE_STORE` unset. Both binaries emit the base tree's source, and every
run of one entry printed the same LLVM IR (md5 `70dff584…` for the parser entry,
`52141504…` for the CLI graph), so the arms differ only in the compiler doing the
work.

- Parser entry (`compiler/entries/parse_main.mdk`), no collections:
  `GC_MARKERS=1 GC_INITIAL_HEAP_SIZE=12884901888`, `perf stat -e instructions:u`,
  peak RSS as bytes allocated. Two runs per arm agreed to 0.001 G.
- CLI graph (`compiler/driver/medaka_cli.mdk`), collector on, `GC_MARKERS=1`. Two
  runs per arm.
- Each binary was built by its own tree's two-stage build
  (`MEDAKA_TWO_STAGE=1 make medaka` for the base; the candidate's `compiler/ir` edit
  takes two stages by itself).
- Every probe ran under `systemd-run --scope -p MemoryMax=13G`.

Wall time was not used: the box is shared.

## Results

Parser entry, no collections (instructions, bytes allocated):

| `MEDAKA_CORE_LINT` | base | candidate |
|---|---:|---:|
| `0` | 10.258 G, 2,349 MB | 10.085 G, 2,298 MB |
| `1` | 11.200 G, 2,501 MB | 10.505 G, 2,345 MB |
| unset | as `1` | 10.104 G, 2,300 MB |

The every-pass lint costs 0.942 G and 152 MB on the base, 0.420 G and 47 MB on the
candidate: 55% fewer instructions, 69% fewer bytes. The default's one check costs
0.019 G. With the lint off the candidate still runs 1.7% fewer instructions, which is
`bindPats` in the other passes.

CLI graph, collector on (instructions, two runs):

| `MEDAKA_CORE_LINT` | base | candidate |
|---|---:|---:|
| `0` | 144.574 G, 144.583 G | 145.117 G, 145.325 G |
| `1` | 160.421 G, 160.015 G | 151.592 G, 151.175 G |
| unset | as `1` | 145.280 G, 145.642 G |

A default emit goes from 160.2 G to 145.5 G, 9.2% fewer instructions. The every-pass
lint costs 15.6 G on the base (9.8% of the emit) and 6.2 G on the candidate (4.1%),
60% less.

With the lint off the candidate runs 0.4-0.5% more instructions than the base on this
graph. A flat profile of the two `0` runs (`perf record -e instructions:u -c 20000000`,
about 7,000 samples each) puts the collector's symbols at 23.0% of the base and 24.0%
of the candidate: program work fell by about 0.7 G and collector work rose by about
1.6 G. The candidate allocates less, so this is where the collector's cycles happened
to fall, and it is the noise floor of the collector-on rows.

Callgrind of the candidate on the parser entry under `1`: `lintProgram` is 422 M
inclusive over 26 runs, 16 M a run. The largest parts are the walk's own instructions,
the ordered-map lookup of a local name (66 M), the hashed lookup of a program-level
name (63 M), and building the hashed set (48 M).

## Evidence and validation

- The previous lint and the new one were run side by side on fourteen modules of the
  standard library and the compiler, each lowered without a prelude so that it reads
  names bound nowhere (`stdlib/list.mdk` alone has 74 faults). Every module gave the
  same faults in the same order from both. The scratch test that did this is not in
  the tree.
- `compiler/ir/core_lint_test.mdk` gained a table with one fixture per `CExpr`
  constructor that holds sub-expressions, reading a name in every position: read as a
  bound name the fixture is clean, read as an unbound one the fault count must equal
  the number of positions. A walk that skips a child is a fault short.
- `compiler/ir/core_pass_test.mdk` pins the three settings, the report text, and the
  gap named below.
- The two-stage build of the candidate lints its own source after every pass with the
  new walk and finds nothing.

## Dead ends and limits

- **The gap in the default.** A fault that one pass leaves and a later pass removes
  is not seen by `LintLast`. `core_pass_test` pins this
  ("a run that lints the last program misses a finding a later pass removes"). The
  gates, `make test` and CI's build check every pass.
- Under two nested `CStatic` markers the previous lint reported a node that is not
  constant data once per marker and prefixed an unbound read once per marker; the new
  one reports each once. A nested marker is itself a fault, so no program that passes
the lint holds one.
- A hashed lookup of a program-level name costs about what the ordered-map lookup of
  a local name does (300 against 120 instructions a call on the parser entry), because
  hashing reads the whole name. Interned names would cut both; nothing here does that.
- Not tried: linting only the bindings a pass changed. It would need a cheap way to
  tell which bindings a pass rebuilt.
