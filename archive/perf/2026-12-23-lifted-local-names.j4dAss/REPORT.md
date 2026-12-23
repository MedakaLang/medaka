# Lifted locals numbered within their declaration

**Status:** CLOSED RECORD.
**Date:** 2026-12-23
**Outcome:** improvement
**Sources:** baseline `ff2d1f6ab50d` (the emitter built there); candidate `e0fe6b0f9` on
`6b77f68d4`, the change this report is filed with.
**Related work:** PR #5876 (opt-in units),
[the report on separate compilation](../2026-12-23-separate-compilation.H9iKWP/REPORT.md),
which left this open.

## Conclusion

In a unit build (`MEDAKA_BUILD_UNITS=1`), adding a local binding to one function of a
module lowered every unit that sees the module again: 158 of the compiler's 453 units for
a new local in `compiler/types/tc_unify.mdk`. A candidate local was named
`<x>$<module>$<k>$lb` with one count for the module, so a new local renamed every later
one, and the bodies a unit hands on name such locals.

The name is now `<x>$<module>$<declaration>$<k>$lb` with a count per declaration. The same
edit lowers one unit and the run costs what a run with no edit costs: 13.5 s against
29.8 s at the emitter, and a build through `make` of 27 s against a leaf edit's 25 s.

A first attempt at the other end, withholding the rows of functions no handed-on body
names, had changed nothing by itself, and is not needed after this.

## Method and controls

- Emitter level (`evidence/localpair.sh.txt`): the units of
  `compiler/driver/medaka_cli.mdk` emitted into empty private stores (unit store and
  module store, `MEDAKA_STORE_CUTOFF=1`, 4 lowering processes, one GC marker thread), then
  emitted again after each edit to `compiler/types/tc_unify.mdk`. The edit is reverted
  between runs. A unit is counted as re-keyed when its line of the manifest differs from
  the first run's. Both emitters compile the candidate's sources; "before" is the emitter
  binary built at the baseline.
- Make level (`evidence/useries6.sh.txt`): `make medaka` with `MEDAKA_BUILD_UNITS=1
  MEDAKA_STORE_CUTOFF=1`, the unedited tree first to fill the stores, then one build per
  edit. Times are the build script's own "emit + link" figure; the wall of the command
  also holds the wait for a build slot.
- One run each, on a shared box at load 11 to 18. User CPU is given beside wall.

## Results

Emitter level, 453 units (`evidence/emitter-level-pair.txt`):

| Run | Before: wall, user CPU | Units re-keyed | After: wall, user CPU | Units re-keyed |
|---|---:|---:|---:|---:|
| empty stores | 72.9 s, 129.2 s | - | 72.6 s, 126.5 s | - |
| no edit | 12.9 s, 11.1 s | 0 | 13.6 s, 10.4 s | 0 |
| a new local binder in one function | 29.8 s, 58.6 s | 158 | 13.5 s, 10.5 s | 1 |
| a new local function there | 13.9 s, 11.9 s | 158 | 15.2 s, 11.6 s | 1 |
| a new recursive local function there | 13.0 s, 11.3 s | 158 | 15.0 s, 12.2 s | 1 |

The last two "before" rows are fast for a reason that is no credit to the old scheme:
each edit shifts the later names by one, as the first did, so the 158 units they ask for
are the ones the first edit stored. Their re-keyed count is the figure to read.

Make level, candidate only (`evidence/make-level.txt`):

| Build | Emit + link | Units lowered | Link |
|---|---:|---:|---:|
| unedited tree, empty stores | 176 s | 453 | 76 s |
| a new local binder in a function of `tc_unify.mdk` | 25 s | 1 | 6 s |
| a string edit in `compiler/tools/mcp.mdk` (a leaf) | 24 s | 1 | 6 s |

No make-level build of the same edit was taken before the change. The nearest earlier
figure is an edit to a small exposed body of the same module, which also lowered 158
units: 54.6 s.

## Evidence and validation

- `test/build_cmd_test.mdk`, "a stored unit is reused exactly when what it reads is
  unchanged", gains an edit that adds a local function ahead of a small function with a
  local of its own. With the baseline's compiler and emitter the row fails ("units lowered
  again: expected 1 but got 2"); with the candidate it passes.
- `compiler/types/tc_mark_test.mdk` pins the names two declarations give their locals.
- The scripts name machine-local paths and are kept as text.

## Limits and follow-up

- An edit to a body small enough to be handed on still lowers every unit that sees the
  module. That is a property of the unit key, which holds the whole interface of every
  unit seen, and not of naming.
- Of the 25 s of a one-unit build, about 13 s is the emitter run with nothing to lower
  (the "no edit" row): the front end over 453 modules. That is now the largest part.
- Two declarations the marker names alike (two impls of one interface at heads that are
  not named constructors, two tests of one name) share one count per method.
