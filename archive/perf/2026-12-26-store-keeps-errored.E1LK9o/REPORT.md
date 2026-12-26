# A module with errors is kept in the check store

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** baseline `2b612daaa80de250c4799c688ac2e06b166a5d7c` (main); candidate the pull request this report is filed with, on that commit
**Related work:** [edited modules are checked first](../2026-12-26-check-edited-first.dU9SSK/REPORT.md), which made an edit cost what a warm check costs and left the error case out; [an error leaves importers served](../2026-12-26-check-store-served-under-error.Qa3vUG/REPORT.md), whose identity rule this one reuses

## Conclusion

A check store kept no module that had an error. While an error stood in a module, every
check typechecked that module again and read whole every module that imports it, however
far up: 11 to 19 G instructions a check of the compiler's driver, against 6.0 G with
nothing wrong. That is the state a program is in for most of an edit session.

A module with type errors of its own is now kept with them, when no module it imports
has an error and the errors the report holds for it are the ones its own check recorded.
The checks after it serve the module as they serve a clean one and print its errors from
its file. Its importers are still never kept: they are checked again each time, over the
served interface.

With an error standing in `frontend/ast` a check goes from 18.72 G to 6.00 G (-68%), in
`types/repr` from 14.68 G to 6.01 G (-59%), in the parser from 11.11 G to 6.01 G (-46%).
The first check after the error is typed goes from 19.09 G to 6.68 G for `frontend/ast`:
its importers are now served, where they were read whole. Nothing got slower.

## Method and controls

- [errs.sh.txt](errs.sh.txt): a copy of the compiler's sources checked from its driver's
  entry into an empty store, then, in four modules in turn, a private function with a
  type error appended. `perf stat -e instructions:u,task-clock` counts both processes of
  a check. Each arm has a store and a copy of its own, made from the same sources; what
  each of the 24 checks prints is kept and compared between the arms, and is the same.
- The oracle for correctness is the same binary with `MEDAKA_NO_CHECK_STORE=1`: a check
  over a store must print what that prints and exit as it exits.
  [massdir.sh.txt](massdir.sh.txt) imports each `.mdk` file under `test/`, `stdlib/` and
  `examples/` from a one-line entry and checks it with no store, then twice over a new
  store. [massdir-user.sh.txt](massdir-user.sh.txt) exports every top-level name of the
  file, binds each in a second module, and checks three times over the store, the third
  after a comment is added to the second module, so that module is checked over a served
  one.

## Results

G instructions (CPU seconds), both processes:

| Workload | Before | After | Change |
|---|---:|---:|---:|
| store empty | 60.57 (20.5) | 60.61 (22.9) | 0 |
| warm | 6.04 (2.01) | 6.02 (2.18) | 0 |
| error in a private body of `frontend/ast` | 19.09 (6.81) | 6.68 (2.49) | -65.0% |
| checked again, the error standing | 18.72 (6.97) | 6.00 (2.07) | -67.9% |
| the error changed for another | 19.09 (6.61) | 6.68 (2.39) | -65.0% |
| a comment in `tools/fmt` under the error | 18.65 (6.71) | 6.89 (3.00) | -63.1% |
| checked again | 18.93 (7.18) | 7.05 (3.56) | -62.8% |
| error in a private body of `frontend/parser` | 12.41 (4.68) | 7.78 (2.77) | -37.3% |
| checked again, the error standing | 11.11 (4.63) | 6.01 (2.19) | -45.9% |
| a comment in `tools/fmt` under the error | 11.22 (4.17) | 7.06 (3.59) | -37.1% |
| error in a private body of `types/repr` | 15.29 (5.43) | 6.62 (2.41) | -56.7% |
| checked again, the error standing | 14.68 (5.78) | 6.01 (2.27) | -59.1% |
| a comment in `tools/fmt` under the error | 14.80 (5.63) | 7.05 (2.94) | -52.4% |
| checked again | 14.67 (5.33) | 6.01 (2.09) | -59.0% |
| error in a private body of `tools/fmt` | 6.91 (2.71) | 6.90 (3.14) | 0 |
| checked again, the error standing | 7.12 (3.01) | 6.02 (2.11) | -15.4% |
| the error removed | 6.04 (2.22) | 6.02 (2.33) | 0 |

`tools/fmt` imports `frontend/ast` and the parser and not `types/repr`. Edited under an
error in one of the first two it is above a module with an error, is not kept, and is
checked again each time (7.05 G); under an error in `types/repr` it is kept (6.01 G).

The mass runs, on the final build:

| Run | Files compared | With errors | A module with errors served | Differences |
|---|---:|---:|---:|---:|
| each file imported by an entry | 7,230 | 2,018 | 847 | 0 |
| each file's names bound by a second module | 3,993 | 1,140 | 585 | 0 |

In the second run 2,843 files with no error had the second module checked over the
served first one, the shape of the false reject below.

Of the 134 files of `test/typecheck_error_fixtures` with errors, 127 are kept with them and two
stop before any type is checked. The
other five (`do_not_thenable`, `effect_constructor_variable_arity`, `sig_too_general`,
`value_restriction_method_escapes`, `value_restriction_sig_row_escapes`) are modules whose
check leaves a type undetermined: the typechecker records no interface for such a module,
with or without an error, so a store has nothing to keep (`serve_policy.serveChecked`).

## What the work found

**A false reject on main.** An earlier state of the mass run gave two differences, both
in a module whose interface method signature names a private type with an `Authority` or
`Effect` parameter. The cause was not this change: a check over the store rejected a
clean program of that shape, on main since the store went in. The rows of a served
module's interface are built by the first module checked after it, whose kind table
holds no private head of another module. Fixed on its own (PR #6076) before this change.

**An error said twice.** The same build, once it has the kinds, finds what is wrong in an
ill-kinded signature of the served module and records it under the module doing the
build: the error printed a second time, under another file's name at the first file's
line. No fixture has the shape; a hand-written probe found it. What that build records is
now taken back out when an earlier module of the drive said it (`tc_diag.leavingEarlierErrors`),
with every cell an error record writes put back.

**A label that read the whole program.** An attack review by a second model compared a
check over the store with a check with no store at about 6,000 steps of hand-written
and generated edit sequences: exports of every kind used by an importer, bad interface
signatures, a hub of 14 leaves, each error fixture beside an unrelated module with
errors and above a dependency that gains and loses one, other entries and flags over
one store, and stored files truncated or edited. It found no program accepted or
rejected differently, and one difference in text: `no impl of Sh for B` against
`no impl of bb.Sh for B`. An interface's name was given its module when any module of
the program declared another of that spelling, so an error's text changed with a
module the erring one does not import, and a stored error went stale. The label now
reads the interfaces of the modules the one being checked reaches
(`tc_diag.ifaceLabelHere`), as the label of a type already reads that module's own
scope. The review's scripts and both mass runs were run again on the build with that
change: no difference.

## Limits

- A module above one with an error is checked again on every check. In the table that is
  the 7.05 G of an edited `tools/fmt` under an error in `frontend/ast`, 1 G over a warm
  check.
- A module with a syntax error or an unresolved name stops the check before any type is
  checked, and nothing is kept for it.
- The drive-wide flag that says an error was seen (`typeErrorsArmed`) is set when a module
  with errors is served, as when it is checked. It gates recovery work in later modules
  and, by the invariants written at its three readers, changes nothing they report.
