# The builder emits a compiler test's probe, by default, in a tree built from units

**Status:** CLOSED RECORD.
**Date:** 2026-12-26 (UTC)
**Outcome:** adopted. A second run of one test file of a module in the middle of the compiler: -22% to -48% instructions (-24% to -50% CPU-s). A test whose program is a few small modules: +6% to +8%. A directory run: -5% (`compiler/frontend`), +10% (`compiler/support`).
**Sources:** branch `perf/emit-heads-early` on `e17e4b54b`, merged with main at `830db55c3`; one-stage `./medaka`, builder of generation 7
**Related work:** `archive/perf/2026-12-26-test-probe-builder.dPI0cj/REPORT.md` (the prototype, by a wrapper),
`archive/perf/2026-12-26-test-probe-units.odQ6jL/REPORT.md`

## Question

The prototype showed that a probe emitted by the tree's builder links the
units `make medaka` stored, and named what stood in the way of doing it by
default: a module with its test sibling in the program was another unit under
another key, each run left scratch units and a record in the shared store,
and the probe's sites were named by other paths than the build's. With those
three removed, what does a test cost?

## What changed

- A module has one unit whether or not its test sibling is in the program
  (`compiler/tools/emit_units.mdk`). What the unit hides it writes beside
  itself (`<key>.kept`), and the sibling's unit is lowered against that too,
  under a key that holds its digest.
- The scratch modules of a probe get no key and no file in either store
  (`unitStoreOfEnv`, `module_store.withoutFilesUnder`).
- `medaka test` has the builder emit the probe of a test of a compiler-project
  file, under the environment the build wrote to `.medaka/builder/probe.env`
  (`driver.build_cmd.builderProbe`); the whole build by the tree's own emitter
  is the fallback and the `MEDAKA_TEST_BUILDER=0` arm.

`docs/design/SEPARATE-COMPILATION-DESIGN.md` §2.4 and §7.3 state the rules.

## Method

`perf stat -x, -e instructions:u,task-clock ./medaka test <file>`, children
included. Arms: default (builder), then `MEDAKA_TEST_BUILDER=0`. The builder
arm was run twice and the second run is the figure: the first compiles the
`-O0` object of every unit whose text the store had not yet compiled, once per
unit version. Shared box at load 9 to 12, so the instruction counts are the
figures to trust; a full run of `test/build_cmd_test.mdk` ran beside the
single-file sample.

## Results

Single files (`single-files.tsv`, instructions in G / CPU-s):

| File | builder, first | builder, again | whole (`MEDAKA_TEST_BUILDER=0`) | again vs whole |
|---|---:|---:|---:|---:|
| `compiler/frontend/resolve_test.mdk` | 66.7 / 22.4 | 32.7 / 11.9 | 47.5 / 17.5 | -31% |
| `compiler/types/tc_unify_test.mdk` | 53.6 / 20.9 | 49.9 / 18.6 | 63.9 / 24.6 | -22% |
| `compiler/types/tc_infer_test.mdk` | 83.3 / 31.1 | 68.7 / 24.2 | 99.6 / 36.4 | -31% |
| `compiler/ir/core_ir_lower_test.mdk` | 32.9 / 11.8 | 24.4 / 8.4 | 47.2 / 16.8 | -48% |
| `compiler/backend/llvm_emit_test.mdk` | 36.6 / 13.5 | 25.1 / 9.6 | 47.8 / 18.0 | -47% |
| `compiler/support/util_test.mdk` | 5.5 / 1.7 | 5.5 / 1.6 | 5.1 / 1.8 | +8% |
| `compiler/support/ordmap_test.mdk` | 3.8 / 1.3 | 3.8 / 1.3 | 3.6 / 1.2 | +6% |

Directories, second run against whole:

| Directory | builder | whole | |
|---|---:|---:|---:|
| `compiler/frontend` (27 files) | 570.6 G / 123.2 s | 602.0 G / 143.4 s | -5% |
| `compiler/support` (15 files, 14 probes) | 69.3 G | 62.9 G | +10% |

The very first run for a builder (every `-O0` object of the closure compiled)
was 107.4 G for `resolve_test`, 2.3 times the whole build; it is paid once
per unit version on the box, since the objects are in the shared store.

## Reading

- The gain is what the whole build spent lowering and compiling modules the
  build already holds. It is largest where the test's own run is short
  (`core_ir_lower_test`, `llvm_emit_test`) and smaller for a file with
  properties (`tc_unify_test`, `tc_infer_test`), whose parent process
  elaborates the program in-process up to three times; that part is untouched
  here.
- A directory run gains little: its group probes already compile shared
  imports once for up to 16 files, and 57% of `compiler/frontend`'s cost is
  the tests' own run.
- A probe of a few small modules loses about 0.4 G: an emission whose units
  are all held still runs the front end over every module and reads each
  held unit's rows, and the link takes ten objects where it took one. One
  lowering process instead of two (`MEDAKA_UNIT_JOBS=1` for a probe) took a
  quarter of the loss back (71.1 G to 69.3 G for the directory).

## Limits

- Single samples on a shared box. The sign and rough size of each row held
  over the three earlier rounds of the same files on this branch.
- Only tests of the compiler project take the path: a unit's key holds the
  paths its sites are written with.
- CI builds no units, so CI's test steps are unchanged.

## Not done

- An emission whose units are all held could skip the front end for held
  modules (stubs before desugar, a forecast for a probe's program). The split
  of `tc_unify_test`'s builder run put the emitter at about 4 CPU-s of 15.
- The parent's own elaborations for a file with properties, about 8 CPU-s of
  that run.
- A size rule that keeps small probes on the whole build: the build step is
  not told the program's size, and the loss is 0.1 CPU-s a probe.
