# A check of dependents loads them together, so a shared module is checked once

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement.
**Sources:** baseline `17456d27f` (`main` after PR #5869, a check of dependents bounded in time) and the commit before it, `d307c1eac`; candidate `3b211d384` with this change's `compiler/tools/change_check.mdk`, `agent_symbols.mdk` and `compiler/driver/loader.mdk`.
**Related work:** [the first `medaka_find` of a process](../2026-12-23-symbol-index-first-call.46r27H/REPORT.md), [the index after an edit](../2026-12-23-symbol-index-per-file-reuse.N18Nq5/REPORT.md).

## Conclusion

`medaka_check` with `dependents` on a file that half of a project imports took 231
seconds and 274 CPU-seconds and still left 97 of 210 dependents unchecked; reaching
all of them took 870 seconds. It now takes 32 seconds and 50 CPU-seconds and reaches
all 210. A rename of a name of that file is checked before and after over the same
210 dependents in 42 seconds; before, it checked one program's load and named 140
files it had not loaded.

The cause was the unit of work. A dependent is checked through an entry that loads
it, a program or a test, and a check of an entry checks every module of its load. The
file measured has 94 such entries, each a load of 300 to 470 modules that are mostly
the same modules, so the shared ones were checked 94 times. The entries are now
imported by one file that exists only in the load's reader, and that file is checked:
one load, each module once.

The errors found are the same. With a signature of the file changed so that 15 files
stop type-checking, the one load reports 103 errors, and `medaka check --json` of
each of the 94 entries, taken together, reports the same 103, place for place and
message for message.

## Method and controls

The tree is the compiler's own source at `09da40775` without `seed/`, 725 files, the
workspace of the usefulness evaluation's tasks. One `medaka mcp` process per row,
driven by [`timed.py`](timed.py), which sends one call and reads the process's CPU
time and peak memory when it ends. So each row includes building the symbol index,
about 12 CPU-seconds. The box was shared (load average 6 to 13 during the candidate's
rows, 10 to 30 during the baseline's), so CPU time is the figure to compare. The heap
was not pinned. The candidate's check of `ir/core_walk.mdk` was measured three times
(35.5, 32.7 and 32.5 seconds); its other rows once.

The comparison of errors is [`truth.py`](truth.py): `medaka check --json` of each entry
the call names in `entries`, four at a time, the errors keyed by file, line, column
and message.

## Results

| Call | Wall before | CPU-s before | Reached before | Wall after | CPU-s after | Reached after |
|---|---:|---:|---|---:|---:|---|
| `medaka_check`, `ir/core_walk.mdk`, `dependents` (`d307c1eac`) | 231 s | 274 | 113 of 210 | 32.5 s | 50 | 210 of 210 |
| the same with `limit: 100000` (`d307c1eac`) | 870 s | not taken | 210 of 210 | 32.5 s | 50 | 210 of 210 |
| the same (`17456d27f`, 60 s of checks) | 80 s | not taken | 113 of 210 | 32.5 s | 50 | 210 of 210 |
| `medaka_check`, 15 files of one task, `dependents` (`17456d27f`, `seconds: 500`) | 224 s | 271 | part, 20 checks | 30.8 s | 49 | 208 of 208 |
| `medaka_rename` of `foldExpr`, dry run (`17456d27f`) | 69 s | 40 | 1 program's load; 140 dependents not loaded | 41.5 s | 65 | 523 files, before and after |
| `medaka_check` again in the same server, nothing changed | | | | 0.2 s | | 210 of 210 |

Peak memory is 3.2 GB for the check and 4.0 GB for the rename, against 2.0 GB for a
check of the largest single program. A whole-program check of `driver/medaka_cli.mdk`
on this tree is 13 seconds and 17 CPU-seconds, and `medaka check` of one file that
imports all 274 tests of the tree is 22 and 30.

## What limits it

- An entry is left out of the one load, and checked alone as before, when a file of
  its load imports another file beside it than below the project root, when its path
  spells no module, when a file it reads does not parse, and under a target profile.
  None of the 94 entries here is such a one. A project made of such entries is no
  faster than before.
- A program whose `main` gives a value other than `Unit` is checked alone as well as
  in the load, because only a check of the program judges whether that value can be
  shown. Which programs these are is read from the load's own types. A first version
  looked for `main =` at the start of a line and took 25 tests that hold a program in
  a triple-quoted text for programs, which cost 25 checks of 8 to 13 seconds.
- The loader refused an entry that is no file on disk. It now accepts one that the
  load's reader serves, which is the one change outside `compiler/tools/`.

## Not done

- The one load is still a whole check. A store of checked modules, so that a second
  load re-checks only what changed, would bring the repeat after an edit under the 30
  seconds measured here.
