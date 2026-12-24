# What the link compiles again after an edit to the runtime or to one unit

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** base `b0ee8c49b` (`main` after PR #5896); candidate is the commit that adds this report
**Related work:** earlier reports [link import policy](../2026-12-23-link-import-policy.wsJy5Z/REPORT.md),
[units by default](../2026-12-24-units-by-default.sjsdVF/REPORT.md)

## Conclusion

Three things made `make medaka` compile far more than an edit changed. All three are in the
link, and each is fixed here.

1. **An edit under `runtime/` took two stages.** The builder was kept under one digest of
   `compiler/backend`, `compiler/ir` and `runtime/`, so a changed C file sent the build
   through stage A (62 s) and lowered every unit again in stage B. The IR printed for a
   program is no function of `runtime/`. The builder is now also kept under the digest of the
   two compiler directories alone, and a build whose runtime differs takes one stage. The
   `./medaka` it gives is the bytes `MEDAKA_TWO_STAGE=1` gives for the same tree, as long
   as the edit does not change what an emitter prints. It can: an emitter prints a float
   literal with the runtime's `floatToString`. The build checks that on the stdlib package,
   which the new binary emits anyway, and starts again with two stages when the package
   differs from the one an emitter on the earlier runtime made.
2. **Every unit's object was keyed on the whole of `runtime/medaka_rt.c`.** lld keys a
   module's cached object on the content of each module it imports from. Every unit imports
   the seven `always_inline` runtime functions, and 277 of 453 also imported the constant
   `mdk_runtime_abi_4`, all from the one module that file was. Any change to the file, a
   shifted line included (the bitcode holds a source position for each inline `asm`),
   compiled all 453 units again. The seven functions and the constant now stand first in the
   file, and the build compiles it as two modules: `-DMDK_HOT_ONLY` and
   `-DMDK_HOT_ELSEWHERE`.
3. **A unit's object was keyed on other units.** lld's import limit
   (`-import-instr-limit=0`) is a limit on functions. It imports a variable's definition
   whatever the limit, and neither `-import-constants-with-refs=false` nor
   `-propagate-attrs=false` changes that. 287 of 453 units imported from another unit, 746
   times in all: 726 top-level cells (`@mdk.global.*`, mutable, so the importer gains
   nothing) and 383 trap site tables (`@mdk.sites.*`, read on the way to an abort). The
   unit of `frontend/ast.mdk` was imported by 52 units and that of `list.mdk` by 80. A
   definition another may replace at link time is not imported, so a unit now defines its
   cells and site tables `weak`.

Whole-command times on this box, 2 codegen jobs under `nice`, load 5 to 15:

| Edit | Before | After |
|---|---:|---:|
| a function added to `runtime/medaka_rt.c` | 179.6 s | 21.4 s |
| a private function added to `compiler/frontend/ast.mdk` | link 29 s (probe) | 15.3 s, link 2 s |
| the body of `identityName` in `compiler/frontend/ast.mdk` (exposed) | 118.0 s, link 28 s | 102.7 s, link 3 s |

The compiler linked from units executes 0.1% more instructions on `check` with `weak` cells.
A whole-program build (CI, a release, `medaka build` of a user program) prints the IR it
printed: the linkage changes in unit mode only, and the runtime is one module unless both
macros are given.

## Method and controls

All builds are `make medaka` through `/var/tmp/medaka-build-slots/run.sh` with
`MEDAKA_CODEGEN_JOBS=2 nice -n 5`, timed from the build's first line to its last (the wait
for a slot is not in the figure). The box is shared; the load during each build is in the
table below.

**What the linker compiles again** was read from the linker, not inferred from time. A
temporary hook copied the unit link's inputs aside; the copy was then relinked by hand
against the same cache:

- `-Wl,--thinlto-index-only -Wl,--thinlto-emit-imports-files` writes, for each object, the
  list of modules its cache entry is keyed on. `llvm-dis <object>.thinlto.bc` names the
  imported symbols by GUID, and the GUIDs were matched against the summaries of the
  defining modules.
- "Entries written" is the count of files that appeared in lld's cache directory during a
  link. The directory is shared by every build on the box, so the count is an upper bound.

**One unit changed** was simulated in the copy by adding one global to a unit's IR and
compiling it with the build's own command.

**`weak`** was first tried without the emitter: every unit's IR was disassembled, compiled
again unchanged (`rb`) and with the cells and tables made `weak` by `sed` (`wk`), and both
sets linked. `perf stat -e instructions:u` over `check` of two files, two alternating
rounds, compares the two compilers.

## Results

Link of the copied inputs, `--thinlto-jobs=2` unless stated:

| Relink after | Wall, s | Cache entries written |
|---|---:|---:|
| nothing | 6.8 | 2 |
| one line added to the runtime, runtime split, constant not moved | 59.8 | 291 |
| the same, constant moved into the hot module | 3.5 | 2 |
| one ordinary unit changed | 3.2 | 2 |
| the unit of `list.mdk` changed (80 importers) | 25.4 | 81 |
| the unit of `frontend/ast.mdk` changed (52 importers) | 29.0 | 271 |

Imports the linker reports, of 453 units:

| | Units importing from another unit | Edges | From the rest of the runtime |
|---|---:|---:|---:|
| before | 287 | 746 | 277 |
| runtime split and constant moved | 287 | 746 | 0 |
| cells and site tables `weak` | 0 | 0 | 0 |
| `-import-constants-with-refs=false`, `-propagate-attrs=false`, or both | 287 | 746 | 0 |

`check`, user-mode instructions (G), cells external against `weak`:

| File | `rb` | `wk` | Change |
|---|---:|---:|---:|
| `compiler/types/tc_infer.mdk` | 14.516, 14.519 | 14.533, 14.529 | +0.1% |
| `compiler/backend/llvm_emit.mdk` | 15.147, 15.148 | 15.163, 15.163 | +0.1% |

The `weak` binary has 77 site tables in `.rodata` where the other folded them all away
(+4.6 kB), 4 more cells in `.bss`, and 2.7 kB less `.text`. Its `.got` is the same 104
bytes: a `weak` cell is still addressed directly.

Whole builds:

| Build | Wall, s | Load | Lowered, compiled | Link, s |
|---|---:|---|---|---:|
| base, comment appended to `runtime/medaka_rt.c` (two stages, 4 jobs) | 179.6 | 11 | 452, 0 | 44 |
| one stage only (`builder_fits`): comment, function, function | 103.0, 97.7, 94.8 | 11-14 | 0, 0 | 81-89 |
| runtime split, function added below the hot block | 21.4 | 12 | 0, 0 | 6 |
| the same with the package kept | 23.8, 21.2 | 9, 21 | 0, 0 | 8, 5 |
| `identityName` body, cells external | 118.0 | 8 | 352, 1 | 28 |
| `identityName` body, cells `weak` | 102.7 | 12 | 352, 1 | 3 |
| private function added to `frontend/ast.mdk`, cells `weak` | 15.3 | 5 | 1, 1 | 2 |

"The package kept" was a fourth change, tried and taken out: keying the kept stdlib
package on its sources less `runtime/`, so that a runtime edit does not emit it again. It
saved 6 CPU-seconds and no wall time (the stdlib's interface files are written after the
link either way, 10 s, beside the package emit when there is one), and it removed the one
place where the build sees an emitter on the new runtime and one on the old print the same
program. The package is emitted after a runtime edit, and compared.

That comparison is the check on taking one stage after a runtime edit. Four edits, each
one `make medaka` on a tree whose builder ran on the unedited runtime:

| Runtime edit | Package the new binary emits | Build |
|---|---|---|
| a function added | the same object | one stage, 21 to 31 s |
| the exponent of a float printed in three digits | the same IR | one stage, 26 s |
| `3.14` printed as `3.140` | other IR, the same object | one stage, 67 s (the package compiled, 42 s) |
| `3.14` printed as `3.141` | another object | started again with two stages, 342 s in all |

After the last one the kept builder was a binary on the runtime that prints `3.141`. With
the runtime put back and a private function added to `frontend/ast.mdk`, the one-stage
build again saw the package differ and started again (166 s). The check costs nothing
when the package is the same. It reads the stdlib package alone: a runtime edit that
changes the IR printed for the compiler's sources and for no stdlib module passes it.
CI, a release and `MEDAKA_TWO_STAGE=1` take two stages whatever was edited.

## Evidence and validation

- One stage against two: `cmp` of `./medaka` from a one-stage build and from
  `MEDAKA_TWO_STAGE=1` on the same tree, runtime edited since the builder was built: the
  same 25,401,392 bytes with `builder_fits` alone, and the same 25,426,160 bytes with
  everything here.
- `clang -O2 -flto=thin -DMDK_LTO_IMPORT_HOT -DMDK_HOT_ONLY -c runtime/medaka_rt.c` gives
  the same 5,820 bytes before and after a function is added below the block and a
  declaration is added to `runtime/medaka_runtime.h`.
- The file compiles without warnings under `-Wall -Wextra -Wno-unused-parameter` in all
  four modes; the two halves define 8 and 972 symbols, the whole file 980.
- `test/selfcompile_unit_build.sh`: PASS, and it now fails when any unit's object reads
  another module (`MEDAKA_UNIT_IMPORTS`, a second link that stops at the index, about a
  second).
- Scratch paths (machine-local, not durable): the copied link inputs and the probe scripts
  were under `/var/tmp/medaka-scratch/claude-0/s/008116583886/scratchpad/bt/c0/`.

## Limits and follow-up

- The `identityName` edit still lowers 352 units, 80 of its 103 seconds. A unit's key holds
  the interface digest of every unit it sees, so a changed exposed body lowers every unit
  downstream whether it uses the function or not. A key by the names a unit uses is the
  next step, and the larger one.
- After any link the new binary writes the stdlib's interface files (about 10 s) and, when
  a compiler source changed, emits the stdlib package (6 s). On a leaf edit that is now
  half the build.
- macOS keeps lld's default import policy, so the runtime is one module there and nothing
  here was measured on it. A `weak` definition is ordinary Mach-O, and unit builds do not
  run in CI on either platform except in the nightly gate on Linux.
- The entry unit's imports are not in the gate's list.
