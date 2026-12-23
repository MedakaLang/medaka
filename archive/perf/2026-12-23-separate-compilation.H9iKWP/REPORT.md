# Separate compilation of the compiler: units, and a cutoff in the module store

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement, opt-in. A compiler build after a one-module edit takes 25 to 55 s
in place of 56 to 74 s. The compiler such a build produces does 5.0% more work on `check`.
**Sources:** branch `perf/units` at the commit that adds this report, on `main`
`d3b30b36d`. Both arms of every table are this tree.
**Related work:** design in
[`docs/design/SEPARATE-COMPILATION-DESIGN.md`](../../../docs/design/SEPARATE-COMPILATION-DESIGN.md).
Earlier build-speed work: [the module store](../2026-12-23-module-store.O1looO/REPORT.md).

## Conclusion

Two switches, both off by default:

- `MEDAKA_BUILD_UNITS=1`: one LLVM module a source module, lowered again only when what
  its imports hand on has changed, by four processes.
- `MEDAKA_STORE_CUTOFF=1`: the module store serves a module's typecheck result whenever
  what the module observes of its imports is unchanged, whatever their sources.

With both, `make medaka` after an edit to one module of the compiler:

| Edit | Default build | Units | Units and cutoff |
|---|---:|---:|---:|
| String in a leaf (`tools/mcp.mdk`) | 56.4 s / 61.4 | not rerun (24.2 s / 27.4 on the spike) | **25.3 s / 28.7** |
| Comment at the end of a hub (`support/util.mdk`, 355 dependents) | 73.8 s / 83.1 | 57.0 s / 54.4 | **29.1 s / 33.2** |
| String in a large function of `types/tc_unify.mdk` (157 dependents) | 61.7 s / 71.3 | 43.8 s / 49.2 | **34.3 s / 40.3** |
| Blank line on top of the hub | not run | not run | 46.4 s / 66.8 |
| String in a small, exposed function of `tc_unify.mdk` | not run | not run | 54.6 s / 98.1 |
| First unit build, empty unit store | - | - | 181.7 s / 358.5 |

Wall seconds / CPU seconds (user + sys), one run each, box load 7 to 17 (12 cores, shared).
Each wall includes about 8 s that is not emit or link: the build script's own checks and
the interface write after the link.

The cost: the compiler a unit build links did **57.18 G** instructions on `check` of the
CLI against **54.44 G** for the default build, **+5.0%**. Handing on every body
(`MEDAKA_UNIT_BODY_LIMIT=none`) gave the same 57.18 G, so the exposed-body limit is not
the cause. This is why neither switch is a default.

## Method and controls

- Builds: `make medaka` through the box's build-slot wrapper, under a 20 GB memory cap,
  one-stage (the kept builder emits), 4 lowering processes, link policy
  `thinlto-mod-auto-hot`. `evidence/make-series.sh.txt` is the script; each row is one edit
  to a clean tree, reverted after. The unit and module stores were warm from a build of
  the clean tree (row `0-base`). The build cache was cold for every edited state it was
  timed on. A first attempt at the "units without cutoff" arm reused the edits of the
  cutoff arm and was served whole from the build cache in 9 s; it was rerun with other
  text (`evidence/make-series-no-cutoff.sh.txt`).
- `check` cost: `perf stat -e instructions:u`, one GC marker thread, `check
  compiler/driver/medaka_cli.mdk` on a private copy of the stdlib
  (`evidence/check-instructions.sh.txt`). Whole 54.43, 54.43, 54.44 G; units 57.18 G four
  times (a first run on a fresh root gave 56.06 G).
- Emitter alone (no clang, no link): `evidence/emitter-series.sh.txt` runs the emitter over
  the CLI's 448 units with private stores.

The scripts under `evidence/` are kept as text. They name machine-local paths (the
worktree and a scratch directory), so they record what was run and do not run elsewhere
as they stand.

## Results

### Emitter alone, CLI graph, 4 lowering processes (wall / user seconds)

| Edit | Units | Units and cutoff | Units re-keyed |
|---|---:|---:|---:|
| Empty stores | 82.3 / 126.7 | 66.2 to 84.3 / 118.9 | all |
| No change | 14.8 / 11 | 10.6 to 15.3 / 9.2 | 0 |
| Comment at the end of `support/util.mdk` | 35.4 / 29.6 | 11.3 to 14.6 / 9.9 | 1 |
| Blank line on top of `support/util.mdk` | - | 11.3 to 11.7 / 10.1 | 1 |
| Blank line on top of `types/tc_unify.mdk` | - | 11.2 to 12.7 / 9.7 | 1 |
| String in a large function of `tc_unify.mdk` | 22.8 / 19.3 | 11.7 to 14.1 / 10.2 | 1 |
| New local in a function of `tc_unify.mdk` | - | 27.0 to 32.1 / 50.7 | 157 |
| String in a small, exposed function of `tc_unify.mdk` | - | 28.9 to 31.0 / 55.0 | 157 |

Ranges are the two or three runs taken on the afternoon, at box loads of 6 to 20; the
user seconds are the last run's. The slowest of each range is the first version of the
cutoff (the declaration digest alone), under the highest load.

### Lowering in several processes (check_main, 158 units, empty unit store)

| Processes | Wall |
|---:|---:|
| 1 | 24.4 s |
| 2 | 16.0 s |
| 3 | 15.4 s |
| 4 | 15.2 to 15.9 s |
| 6 | 15.6 s |

A first design that started processes for each wave of ready units was slower than one
process (25.6 s to 30-34 s, 17-19 s of it in the kernel). The one kept starts its
processes once.

## Evidence and validation

- Raw times: `evidence/make-series.times`, `evidence/make-series-no-cutoff.times`,
  `evidence/make-series-default-build.times`.
- Unit builds against whole builds: `test/build_cmd_test.mdk` (a trap inlined from another
  unit names the same line; a stored unit is reused exactly when what it reads is
  unchanged; a dictionary method still runs; generic arithmetic traps at the operator;
  several processes store what one stores). Each was shown to fail under a mutation of
  the compiler by the agent that wrote it.
- On the spike before integration: 462 of 495 fixture programs build and run the same in
  units as whole (the other 33 fail in a whole build too); 38 of 38 trap-site fixtures
  print the same site.
- The cutoff: `compiler/driver/module_store_test.mdk`. After each edit the emit over the
  store is byte-identical to an emit with no store.
- Identity is independent of the ids a process mints: the 160 modules of `check_main`,
  checked in a process of their own, get the identities a check of the whole CLI
  recorded for them (`evidence/identity-shift.sh.txt`).
- Stores, manifests and entry IR of a parallel run are byte-identical to a serial run's.
  A lowering process killed with `kill -9` makes the run exit 2 after 9.4 s and leaves no
  process.
- Not run for this report: a cold bootstrap from the seed, the self-compile fixpoint and
  the full gate suite. CI runs them.

## Limits and follow-up

- **The 5% on `check`.** Attributed and mostly recovered since: see
  [the follow-up report](../2026-12-23-unit-built-compiler-speed.3Qsc9x/REPORT.md), which
  also corrects the pair of figures above (they were taken over a root holding stored
  interface files). What this report knew: a profile by symbol shows the unit-built compiler running
  `map.keyGt` (0.5 G) and `Thenable List`'s `andThen` (0.45 G) as functions of their own
  where the whole build has neither, and the parser's worker/wrapper split missing
  (about 0.3 G). The cause is not established. Before the branch was rebased onto
  current `main` the same measurement gave +0.7%, so it is either an optimisation that
  arrived on `main` since and reads the whole program, or the unit rules of §2.2 of the
  design (a method reached through a given dictionary is taken to run). It has to be
  attributed and recovered before units can be the default.
- An edit that adds or removes a local function re-lowers every dependent (27 to 32 s at
  the emitter): lifted locals are numbered within their module and exposed bodies name
  them.
- The front end still loads, parses and resolves every module: about 11 CPU-seconds on a
  build with nothing to do.
- All figures are single runs on a shared box. The ordering of the arms is far outside
  the noise; the last digit of any one figure is not.
