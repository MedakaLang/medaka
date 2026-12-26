# `medaka test` asks the check store before it elaborates a test file's graph

**Status:** CLOSED RECORD.
**Date:** 2026-12-26 (UTC)
**Outcome:** improvement for direct `medaka test <file>` runs; four rejected attempts recorded
**Sources:** base `46b149f30` (main); candidate = this report's commit on `perf/test-gate-store`
**Related work:** `archive/perf/2026-12-26-test-probe-units.odQ6jL/REPORT.md`

## Conclusion

A `medaka test` run of a compiler test file elaborated the file's whole graph
in its own process only to learn whether it type-checks: when every test runs
in a compiled probe, no phase reads the trees. The run now asks `medaka check`
of the file, as a child that reads the check store, and elaborates nothing
itself when that check is clean. A second run of one file costs 12% to 20%
fewer instructions; a first run into an empty store costs the same as before.

The scope is a run started directly. `make` and `test/run_gates.sh` set
`MEDAKA_NO_CHECK_STORE=1`, so `make test`, the gates and CI are as they were.

## Method and controls

`perf stat -e instructions:u,task-clock`, children included, of
`./medaka test <file>` with one binary built from the candidate by
`make medaka`. Arms: `MEDAKA_NO_CHECK_STORE=1` (the run elaborates the graph
itself, as the base does), then three runs with `MEDAKA_CHECK_STORE` naming an
empty directory. One test of `interface_files_test` counts the checks a child
makes and reads the same variable, so that file reports one failure under a
named store, with the change and without it; with the default store it passes,
at 102.3 G and 101.8 G. Shared box at load 5 to 7; each arm ran once, the
store arms three times in a row.

## Results

Instructions (G = 10^9) and CPU seconds.

| File | no store | first run | second | third | third vs no store |
|---|---:|---:|---:|---:|---:|
| `compiler/frontend/resolve_test.mdk` | 57.5 G / 18.1 s | 56.8 G / 17.7 s | 47.5 G / 14.6 s | 46.1 G / 13.4 s | -20% |
| `compiler/driver/interface_files_test.mdk` | 119.6 G / 38.3 s | 120.2 G / 40.3 s | 102.0 G / 33.4 s | 101.7 G / 30.9 s | -15% |
| `compiler/frontend/observed_decls_test.mdk` | 23.1 G / 6.8 s | 20.3 G / 6.3 s | 20.4 G / 6.0 s | 20.4 G / 5.9 s | -12% |

`observed_decls_test` ran after `resolve_test` over the same store, so its
first run already found most of its graph.

Where a default run of `resolve_test` spends its 14.9 s of wall, from the
`MEDAKA_PERF` rows of the base: load 0.5 s, the run's own check 2.9 s, the
emitter 8.2 s, clang 2.1 s, the probe about 1 s.

## Rejected attempts

- **The bytecode VM as the engine** (`--engines vm`): `resolve_test` 53.9 G
  against 51.4 G compiled, `observed_decls_test` 19.4 G against 23.0 G, and
  `interface_files_test` fails there, since it starts subprocesses.
- **Stored modules for the emitter of a whole-program probe**
  (`MEDAKA_MODULE_STORE` with `MEDAKA_STORE_CUTOFF=1`): `resolve_test` 65.0 G
  on the first run and 48.4 G on the second against 51.4 G;
  `interface_files_test` 130.7 G and 110.2 G against 119.2 G. A probe lowers
  and compiles the whole program each run whatever its front end is served.
- **Probes that reuse the units `make medaka` stored.** With the same emitter
  and both stores shared, a probe of `resolve_test` still lowered all 117 of
  its units after the compiler's 481 were stored. Three parts of a unit's key
  differ: the emitter (the build's is the kept builder, a probe's is the
  tree's own compiler, whose identity changes with every edit); the target
  profile, which `medaka build` names and the build script does not; and the
  trap-site paths, relative to the project's `site-root` in the build and
  absolute for a probe, whose entry is a scratch file outside any project.
  Not taken further: a probe emitted by the builder would no longer run the
  tree's own front end and code generator over the compiler's modules, which
  local test runs do today.
- **Small programs.** Nothing to take: `check` of a one-line program is
  0.09 G, `run` 0.24 G, `build` 1.33 G (clang 0.36 s of 0.54 s).

## Evidence and validation

- `test/diff_compiler_test_typecheck_test.mdk`, "a compiled run of a clean
  test file is judged by `medaka check` over the check store, and a refusal is
  still the test verb's own": fails against a binary without the change (the
  run prints its own `[perf] test-gate` row), passes with it, also with
  `MEDAKA_NO_CHECK_STORE=1` around the test.
- The 19 tests of that file and the 44 of
  `test/diff_compiler_test_native_test.mdk` pass with the default store live.
- A wrong verdict in the store cannot make an ill-typed test run: a probe is
  built from a program its emitter checks without the store.

## Limits and follow-up

- A file with a property, a run on an interpreting engine and a run under a
  target profile elaborate as before: those read the trees or the store keeps
  nothing for them.
- The parent still loads, desugars and resolves the graph. Loading only the
  target when no phase reads the trees is the next step of this kind.
- An edit to the checker, the front end or the loader starts the store again
  (`docs/ops/TOOLING-REFERENCE.md`, "The check store").
