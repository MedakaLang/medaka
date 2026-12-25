# `interface write` drives each profile in a process of its own, and writes each section's text once

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement: the stdlib's interface files are written in about two thirds of
the time, and are half the size
**Sources:** baseline: `8b49cef1c` (main after PR #5972), built in a tree of its own;
candidate: the commit this report is filed with, on that base.
**Related work:** [interface files kept across relinks](../2026-12-25-interface-files-kept.Rf8Tyw/REPORT.md),
which skips this stage when the sources did not change; `compiler/BOOTSTRAP.md` (the
paragraphs on when the write is due).

## Conclusion

After the link, a build has the new binary write the stdlib's interface files
(`medaka interface write --stdlib`). When the package is kept, that write is the whole
of the build's tail, and it was the longest stage of the commonest build on this box:
a census of 136 builds from the build notes has 50 on the record path with a median
emission of 7 s, against a write of 8 to 10 s.

Two changes to the writer:

1. **A section's text is written once.** A module's sections are compared to find the
   ones that are one section under two joins. The comparison rendered each
   interface, hashed it, and the file encoder rendered it again. Now each section is
   rendered once (`WrittenSection`), compared by that text, and the file is built from
   it (`encodeModuleFileOf`).
2. **Every profile but the last is driven by a copy of the writer** (`drivesOf`): a
   fork made before the writer's own drive, which hands back the sections it recorded,
   already written, in a file. The two drives of the default profiles then run side by
   side.

The second change has an effect that was not its aim. A second drive in the same
process started above the ids of the first, so two profiles that judge a module alike
still wrote two sections for it, different in their ids alone. Each drive now starts
from the same ids, and 180 of the 182 module files hold one section under both joins.

Measured, the two writers in turn on a box at load 13 to 14:

| | Before | After |
|---|---:|---:|
| instructions, both processes | 30.1 to 30.4 G | 26.5 G |
| wall, five runs each | 8.9 to 10.2 s (median 10.1) | 5.9 to 7.5 s (median 6.9) |
| `.mdki` files of the stdlib | 4.54 MB | 2.43 MB |
| `.mdke` files of the stdlib | 13.83 MB | 7.18 MB |

A reader is not faster for the smaller files: a `check` of a program that imports
twelve stdlib modules runs 452 M instructions with either set, since a reader decodes
only the section its join selects.

## Method and controls

- Both binaries are default builds (`make medaka`, one stage, units) of their trees;
  the baseline's tree is a worktree at `8b49cef1c`.
- `evidence/tail_ab.sh.txt` runs the two writers alternately, five times each, each
  over its own tree's stdlib, with `perf stat -e instructions:u` (which counts the
  forked copy too) and `/usr/bin/time`. The load at the start of each run is in the
  line. The box is shared and was busy; the alternation is the control.
- The scripts name a scratch directory of this box in their first lines; that path is
  machine-local.

## Results

`evidence/time.txt` holds every run. The instruction count is the steady measure: it
falls by 3.9 G of 30.4 G (12.8%). The single rendering alone, measured on this branch
before the copies were added, left 25.5 G; handing the sections from one process to
another puts about 1 G back (26.3 G with one process driving at a time, 26.5 G with
two).

With `MEDAKA_INTERFACE_JOBS=1` the copies run one at a time and the write takes 9.2 to
9.8 s: the wall-clock gain is the two drives overlapping.

## Evidence and validation

- **The files are the old writer's, section by section.** `evidence/sections.txt`:
  every section under the full join is byte for byte the old writer's section for that
  module (182 of 182 files), and every section under the other join is byte for byte
  the section the old writer writes when that profile is driven first
  (`--target wasmgc/browser-worker --target ""`; 180 of 180, two modules having none
  because they do not check under that profile). So each section is one a first drive
  of the old writer gives; what changed is that both profiles now have a first drive.
- **Served against checked from source.** `evidence/served-vs-fresh.txt`: the 83
  engine fixtures that import the stdlib print the same types under `check --types`
  with the files and with `MEDAKA_NO_INTERFACE=1`, under both targets.
- **A drive with an error.** `evidence/broken.txt`: with a type error put in
  `stdlib/hex.mdk`, the old and the new writer print the same 278 lines, exit 1 and
  leave a file for the same 91 modules. The copy whose drive has the error leaves
  nothing and the writer makes that drive itself.
- **One process at a time writes the same bytes.** A test in
  `compiler/tools/interface_cmd_test.mdk` writes three modules both ways and compares
  the six files; it also pins one section under both joins for a module the profiles
  judge alike, and two for a module that writes `<IO>`.
- `medaka interface verify --stdlib` reads all 93 modules as fresh. The test files
  `compiler/tools/interface_cmd_test.mdk` (31), `compiler/types/module_interface_sexp_test.mdk` (30)
  and `compiler/driver/interface_files_test.mdk` (12) pass.

## Limits and follow-up

- A drive the writer makes itself after another (a copy that failed, or whose drive had
  an error) starts above the other's ids, as every second drive did before. Its files
  are valid and hold two sections where they could hold one.
- The last profile stays in the writer because the default's last is the narrow one,
  under which `benchmark.mdk` and its importers do not check: a copy's drive with an
  error is thrown away, so it would be thrown away on every write of the stdlib.
- The prelude's own files are still written by two drives in one process (4% of a
  profile's samples).
- What is left of the write is one drive of the stdlib (the two drives are 46% of a
  profile's samples, the rendering 11%), the rendering of the writer's own sections,
  start-up and the prelude. The write is still
  made after every build whose compiler sources changed, whether or not the change
  reaches the front end.
