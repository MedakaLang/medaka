# Small-program builds: reach before lowering, one clang start, one probe a file

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** base `f2ad060fa`; candidate is the three commits on top of it that this report lands with
**Related work:** #4171 (toolchain probes per build), #4172 (prelude lowered per probe), #4161 (one probe build per pinned test), #3965 and #3971 (oracles built in gate rows)

## Conclusion

A one-line `medaka build` costs 28% less CPU, the same build with the
differential gates' flags (no LTO, `-O1`) 36% less, and `medaka test --native` on a
small file 34% less. The test files of `compiler/types` cost 20% less
CPU, with 40 emitter runs in place of 62.

- **Reach.** The lowering of a whole program starts from what its roots reach.
  The IR of `main = println "hi"` goes from 637 KB and 428 functions to 17 KB and
  7. This is the largest part of the saving for a small program.
- **Probes.** The one merged probe of a test file failed to build whenever the
  file had a pinned-error test beside ordinary ones, or was a `*_test.mdk` that
  reads its sibling's private names. Each time the runner fell back to one build
  an arm, without saying so.
- **Toolchain.** A warm build no longer starts clang to ask where `ld.lld` is, nor
  a shell to probe its scratch root and touch files.

## Where the time went

CI run 51587651802 (merge group, 2026-12-24, `35c064525`) took 6,467 job-seconds:
`gates_1` to `gates_8` 3,684, inlang 1,687, wasm 322, compiler-soundness 214, build
192, oracles 128, seed-health 100. The largest inlang step is `inlang-types`, 310 s.

Share of CPU by process, base:

| Case | medaka | emitter | clang | ThinLTO workers | ld.lld |
|---|---:|---:|---:|---:|---:|
| one-line `medaka build` | 10% | 25% | 28% | 27-31% | 5% |
| `medaka test --native`, small file | 24% | 38% | 27% | | 5% |
| `diff_compiler_dict_semantics_test.mdk` | 37% | 34% | 23% | | |

## Method and controls

Linux x86_64, 12 cores, clang 21.1.8. CPU time is user plus system over the whole
process tree. Both arms are whole-program, two-stage builds; a unit-linked
`./medaka` is 10-15% slower and must not stand in one arm only:

```sh
MEDAKA_TWO_STAGE=1 MEDAKA_BUILD_UNITS=0 make medaka && ln -f medaka medaka_emitter
perf stat -r 10 -e task-clock ./medaka build hi.mdk -o hi
MEDAKA_NO_LTO=1 MEDAKA_CLANG_OPT=-O1 perf stat -r 10 -e task-clock ./medaka build hi.mdk -o hi
perf stat -r 10 -e task-clock ./medaka test --native small.mdk
time ./medaka test --native test/diff_compiler_dict_semantics_test.mdk
MEDAKA_CORE_LINT=1 GC_INITIAL_HEAP_SIZE=1073741824 MEDAKA_TEST_JOBS=4 ./medaka test compiler/types
```

`hi.mdk` is `main = println "hi"`; `small.mdk` has one function, one doctest and one
`test`. The arms alternated, base first, two rounds, each the mean of ten runs. The
box was shared, with a load of 7 to 12.

## Results

| Workload | Metric and unit | Before | After | Change |
|---|---|---:|---:|---:|
| `medaka build hi.mdk` | CPU ms, two rounds | 603, 550 | 411, 422 | -28% |
| same, no LTO, `-O1` | CPU ms, two rounds | 355, 362 | 233, 229 | -36% |
| `medaka test --native small.mdk` | CPU ms, two rounds | 651, 804 | 481, 485 | -34% |
| `diff_compiler_dict_semantics_test.mdk` | CPU s, two rounds | 368, 408 | 314, 318 | -19% |
| `medaka test compiler/types`, 4 jobs | CPU s, one round | 1,220 | 971 | -20% |
| same | wall s | 402 | 315 | -22% |
| same | emitter runs (failed) | 62 (11) | 40 (0) | |
| emitter on `compiler/entries/check_main.mdk` | G instructions | 53.81 | 50.62 | -5.9% |
| same | functions in the IR | 15,227 | 14,300 | -6.1% |

## Evidence and validation

All 759 programs of `test/dict_fixtures`, `test/llvm_fixtures` and
`test/llvm_fixtures_typed` were built by both arms: the outcome, the program's
output and the diagnostic were the same for each (530 built, 229 refused).

The IR is not byte-identical. It has fewer functions; 49 of the surviving ones,
taken from an earlier form of the change with a second reach pass, were compared
and differed in three ways: `fastcc` in place of `tailcc`, where only a dead
caller had prevented it; no call to a module initialiser whose values nothing reads
(only total, effect-free values are left out); and no unused vector-call helper. The
optimisation levels and link modes are unchanged, and nothing is cached.

Rejected:

- A second reach after the optimising passes. It removed 9 of 75 functions from one
  fixture and changed neither the one-line build nor `check_main` measurably, and
  it dropped functions that two IR gates look for.
- The first reach built a graph of the whole program and cost large programs 7 G
  instructions; the worklist reads only the bodies it reaches.
- A cache of `clang --version` (22 ms a build) across processes. Its value depends on
  wrapper scripts, shared libraries, configuration files and the environment, so
  no key can name all of it.
- Transparent huge pages, `--thinlto-cache-dir`, and other GC heap sizes: no gain.

## Limits and follow-up

The prelude halves, unit builds and packages have no closed set of roots and keep
every function. The macOS linker path was not timed.

`gates_5` still builds one oracle, `profile_eval_main` (28 s), which needs a
profiling binary of its own; building it in the oracles job would cost the same.
Many gate builds use the production link although they compare only output; moving
some to the differential link is a policy choice this change does not make.
