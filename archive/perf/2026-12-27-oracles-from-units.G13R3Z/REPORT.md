# An oracle is built from the units the tree's build stored

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement
**Sources:** base `5a16e4b38`; candidate the pull request this report is filed with
**Related work:** [a test's probe emitted by the builder](../2026-12-26-test-probe-builder-default.o7njSb/REPORT.md); [where a one-module build's time goes](../2026-12-27-one-module-build-floor.nhzmyx/REPORT.md)

## Conclusion

An oracle (`test/build_oracles.sh`, `compiler/entries/*.mdk`) is a stage of the
compiler behind a `main`. A gate reads it, so it is built again after every edit:
`test/typecheck_compiler_source.sh` needs one, the self-processing gate three, and a
`--for` build makes the multicall oracle, which holds all of them. Each was built
whole: 80% of the time in the emitter over the whole program and 18% in `clang -O0`
over one module of all of it.

The tree's build has already lowered the same modules into the unit store, and a
test's probe has been linked from them since
[the probe change](../2026-12-26-test-probe-builder-default.o7njSb/REPORT.md). An
oracle now is too. One thing stood in the way: `medaka build` bakes a program's
profile unless `--no-confine` is given, and the request was in every unit's key,
though only the entry's unit holds a profile. It is now in the key of the program's
record alone, so a program built to hold itself links the units the build left.

| build, after the first | whole | from units |
|---|---|---|
| `check_all_main` | 28.5 s, 27.7 CPU-s | 9.8 s, 8.6 CPU-s |
| the same, one compiler module edited and `make medaka` run | 27.9 s, 27.7 CPU-s | 9.3 s, 9.0 CPU-s |
| `diagnostics_project_main`, the same edit | 28.8 s, 28.7 CPU-s | 9.3 s, 9.3 CPU-s |
| `oracle_multicall` | 123.5 s, 121.6 CPU-s | 14.3 s, 14.1 CPU-s |
| `--for` over seven gate patterns (26 names: the multicall and one profiler) | 122.4 s, 141.4 CPU-s | 21.2 s, 33.6 CPU-s |

The oracle is the same program: it prints the same, names its trap sites the same,
holds the same profile, and runs at the same speed (15.3 G against 15.5 G
instructions over one input).

## Method and controls

One built worktree of the candidate, its builder made by a two-stage build of the
same sources, so the builder keys units as the candidate does. The whole path is the
same script under `ORACLE_FROM_UNITS=0`, which is what CI and a tree with no builder
take. Each row is `FORCE=1 JOBS=1 sh test/build_oracles.sh --build-one <name>` (or
`--for <patterns>` with `FORCE=1`) under `/usr/bin/time`; CPU is user plus system.
The box is shared: load average 8 to 16 during the runs. The script is
[`ob_measure.sh.txt`](ob_measure.sh.txt).

Where the time of a whole build goes was read from `perf record` by process:
`medaka_emitter` 80%, `clang` 18%, `ld.lld` 1%. From units: `medaka_emitter` 72% of a
quarter of the time, `ld.lld` 9%.

The first oracle a builder emits compiles every unit at `-O0` once, since an
oracle's objects are others than the build's `-O2` bitcode: 48 s and 79 CPU-s for
`check_all_main`, 56 s and 101 CPU-s for the multicall, which also lowers the
modules the compiler's own binary does not hold. The store is the box's, so a tree
with the same builder and the same modules pays none of it.

## Results

| | whole | from units |
|---|---|---|
| `check_all_main`, two runs, wall | 28.5, 30.6 s | 10.7, 9.8 s |
| the same, CPU | 27.7, 30.1 s | 8.4, 8.6 s |
| `oracle_multicall`, wall | 123.5 s | 14.3 s (56.3 s the first time) |
| `--for`, seven patterns, wall | 122.4 s | 21.2, 20.5 s |
| after an edit of `types/tc_unify.mdk`: `check_all_main` | 27.9 s | 9.3, 7.7 s |
| after the edit: `diagnostics_project_main` | 28.8 s | 9.3 s |
| after the edit: `oracle_multicall` | not run | 12.2 s |
| `eval_modules_main`, `eval_typed_modules_main` | not run | 10.2 s, 8.0 s |

What is left of the `--for` row is the one symbol profiler among its names, which is
built whole (it is linked without LTO over a runtime object of its own).

The binary is larger, since nothing unreached is dropped across units:
`check_all_main` 9.2 MB to 14.6 MB, the multicall 21.6 MB to 25.0 MB.

| the oracle run over `compiler/driver/loader.mdk` | whole | from units |
|---|---|---|
| instructions, two runs | 15.26, 15.31 G | 15.51, 15.58 G |
| CPU | 4.16, 4.52 s | 4.39, 4.28 s |
| `test/typecheck_compiler_source.sh`, user CPU, one run | 130.5 s | 134.0 s |

## Evidence and validation

- `check_all_main` built both ways printed the same 4,988 lines for
  `compiler/driver/loader.mdk`, and both name a site `compiler/frontend/resolve.mdk`
  from the tree's root.
- Both hold `mdk_program_profile` and `mdk_program_confine_hook`: the oracle built
  from units is built to hold itself, as it is in CI.
- With every oracle built from units: `test/typecheck_compiler_source.sh` PASS,
  `test/diff_compiler_selfproc.sh` 58 ok, and `diff_compiler_eval` (16 oracles),
  `diff_compiler_eval_json`, `diff_compiler_eval_scaling`, `diff_compiler_check`,
  `diff_compiler_check_json`, `diff_compiler_check_cli_modules`,
  `diff_compiler_check_policy`, `diff_compiler_check_ir_floor`,
  `diff_compiler_check_wrapper_callers` and `diff_compiler_parse_error_loc` pass.
- `test/build_cmd_test.mdk` gained two tests. One builds a program held and then with
  no profile and requires that the second compiles no unit and stores none; with the
  request put back into the unit key it fails ("the build with no profile compiles
  none"). The other has a builder that fails and requires the tree's own emitter to
  build the program.

## Limits and follow-up

- CI gains nothing: it keeps no builder and builds every oracle whole, once a run,
  as before. So does a tree that edits the code generator or the runtime, until its
  two-stage build leaves it a builder.
- A tree's builder is of `main` and holds this change once `main`'s code generator
  next moves (about once an hour). Until then a tree's builder keys units by the
  profile request, and the first oracle it builds lowers every unit once under that
  key; the oracle is the same.
- How many oracle builds the box runs a day is not recorded, so the saving a day is
  not measured. Every push of a compiler change is asked to build at least one.
- The unit store held 115 GB in 1.59 million files when this was measured, 91.6 GB of
  it not read for more than a day, and the disk was at 90%. An oracle's objects add
  0.1 to 0.3 GB a builder. The sweep's age is a separate question.
