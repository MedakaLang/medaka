# `medaka test` probes built from units, with their objects kept

**Status:** CLOSED RECORD.
**Date:** 2026-12-26 (UTC)
**Outcome:** improvement on the opt-in unit path; two rejected attempts recorded
**Sources:** base `7c24beb94` (main); candidate = this report's commit on `perf/test-units`
**Related work:** `docs/design/SEPARATE-COMPILATION-DESIGN.md` §5

## Conclusion

A second `medaka test` of one compiler test file, with `MEDAKA_BUILD_UNITS=1`
and a unit store, now costs 30% to 48% fewer instructions than the
whole-program probe `medaka test` builds by default (table 1). Before this
change the same command failed: a probe's entry is a scratch copy of the test
file under another module id, so the unit emitter hid the subject's private
names from it.

The first such run, into empty stores, costs 2.1x to 2.3x the whole-program
probe. Units for `medaka test` therefore stay opt-in. Two findings say why a
default would not pay yet:

- A directory run is dominated by what the tests do, not by building them
  (table 3). Units do not shorten that.
- Half of a warm unit run is front-end work that the stores do not remove:
  the parent's own check of the test file and the emitter decoding stored
  text (table 4).

## Method and controls

`archive/perf/2026-12-26-test-probe-units.odQ6jL/measure.sh.txt` runs one test
file under three arms and prints user instructions and CPU seconds, children
included (`perf stat -e instructions:u,task-clock`):

- `whole`: `medaka test FILE`, the default: one LLVM module, `-O0`, no LTO.
- `units-1`: `MEDAKA_BUILD_UNITS=1 MEDAKA_UNIT_STORE=… MEDAKA_MODULE_STORE=…
  MEDAKA_STORE_CUTOFF=1`, all stores empty.
- `units-2`: the same command again.

`MEDAKA_NO_CHECK_STORE=1` in every arm; the figures are the same without it,
since the check `medaka test` runs first does not read the check store (36.3 G
and 51.4 G again). One binary, built from the candidate by `make medaka`. clang 21.1,
Debian 13 x86_64, 12 cores, shared box at load 5 to 7; instruction counts are
the figure to compare, wall and CPU seconds moved by up to 15% between repeats.
Each arm ran once per file; `units-2` was repeated twice more for
`resolve_test` and gave 36.3 G each time.

## Results

Table 1. One test file (instructions, G = 10^9; CPU seconds).

| File | whole | units, first run | units, second run | second vs whole |
|---|---:|---:|---:|---:|
| `compiler/frontend/resolve_test.mdk` (117 units) | 51.4 G / 14.9 s | 118.4 G / 33.2 s | 36.3 G / 10.5 s | -29% |
| `compiler/frontend/observed_decls_test.mdk` (57 units) | 23.0 G / 6.9 s | 47.8 G / 14.2 s | 12.0 G / 3.5 s | -48% |
| `compiler/driver/interface_files_test.mdk` (248 units) | 119.2 G / 36.2 s | 259.5 G / 73.4 s | 80.1 G / 22.4 s | -33% |

Table 2. What the kept objects are worth: a warm unit run of `resolve_test`
with and without them (`MEDAKA_NO_OBJ_CACHE=1`), two runs each.

| Arm | Instructions | CPU seconds | Compile and link |
|---|---:|---:|---|
| objects not kept | 73.1 G, 73.1 G | 18.0, 20.3 | clang given 117 IR files: 9.4 s, 10.9 s |
| objects kept | 36.3 G, 36.3 G | 10.1, 10.3 | 1 compiled, 116 reused: 0.05 s; link 0.6 s, 0.8 s |

Without the objects a warm unit run costs more than the whole-program probe
(73.1 G against 51.4 G): clang compiles every unit again, one after another.

Units are shared between programs. In one store, after `resolve_test`:
`observed_decls_test` compiled 6 units and reused 51.

Table 3. A directory: `medaka test compiler/frontend` (26 files), measured on
the first commit of this branch, where the objects lived in the user cache.

| Arm | Instructions | CPU seconds | Wall |
|---|---:|---:|---:|
| whole, `-O0` | 606 G | 129 to 140 | 72 to 78 s |
| units warm, `-O0` | 569 G | 122 | 65 s |
| units warm, `-O1` | 444 G | 124 | 65 s |
| units warm, `-O2` | 446 G | 113 | 58 s |
| units cold, `-O0` | 814 G | 188 | not taken |
| units cold, `-O1` | 995 G | 292 | not taken |
| units cold, `-O2` | 955 G | 272 | not taken |

By process, whole arm: the probes' own run 344.5 G (57%), emitter 129 G,
parent `medaka` 64 G, clang 57 G. Two files hold most of the run:
`ast_codec_test` (282.6 G in all) and `parse_recovery_test` (163 G).

Table 4. Where a warm unit run of `resolve_test` goes, by process (37 G).

| Process | Instructions | What it is |
|---|---:|---|
| emitter | 16.0 G | decoding stored text, GC, maps; one unit lowered |
| parent `medaka` | 13.3 G | the check `medaka test` runs before building, no store |
| probe | 1.6 G | the 115 tests |
| clang | 1.4 G | one unit |
| ld | 0.95 G | 117 objects |

## Rejected attempts

- **Units for a directory run.** Warm, they save 6% of instructions at `-O0`
  and 27% at `-O1`/`-O2`; cold, they cost 34% to 64% more. Test-only units are
  compiled again every run, because a probe's entry is a fresh scratch copy.
  Not worth a default.
- **Whole-program probes at `-O1` or `-O2`** (`MEDAKA_TEST_CLANG_OPT`), to
  shorten the probes' run: slower end to end. `ast_codec_test` 56 s at `-O0`,
  86 s at `-O1`, 111 s at `-O2`; `parse_recovery_test` 24 s, 23 s, 27 s. The
  compile of one large module costs more than the run saves.

## Evidence and validation

- `compiler/driver/unit_objects_test.mdk` (4 tests): a stored unit is compiled
  once; other flags or a unit of another size get another object; a failing
  compiler leaves the units as they are and nothing behind.
- `test/build_cmd_test.mdk`, "unit build: a `medaka test` probe reads its
  subject whole, and its units' objects are kept": fails on the base with
  `unbound variable 'm6b656570__inner'`, passes on the candidate, and the
  second run compiles one unit. The 29 unit-build tests of that file pass.
- `test/arch_boundaries_test.mdk` 136 passed, `test/arch_ratchet.sh` no rise,
  `test/diff_compiler_selfproc.sh` 58 ok, snapshot check 3/3.
- The per-process figures came from `perf record -e instructions:u` and
  `perf report --sort comm`; those recordings are machine-local and not kept.

## Limits and follow-up

- Linux only was measured. The object directory's key holds the compiler's
  path, version text and flags; a compiler replaced in place under the same
  version text would be served old objects.
- An object records its store's path as its module name, so objects are kept
  per store (`<store>/objects`) and are not shared between stores.
- Not done, in the order the tables suggest: serving the parent's check from
  the check store on a test run (13.3 G of 36.3 G); a cheaper decode of stored
  modules in the emitter (16.0 G); a stable name for a probe's entry so its
  unit is kept too; what `ast_codec_test` and `parse_recovery_test` spend
  their run on.
