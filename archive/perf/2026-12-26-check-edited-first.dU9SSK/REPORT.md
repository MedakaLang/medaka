# Edited modules are checked first

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** baseline `558af1b1418da38919bbb3ece5be8491416277be` (main); candidate the pull request this report is filed with, on that commit
**Related work:** [heads with nothing private](../2026-12-26-heads-nothing-private.IPHqLB/REPORT.md), whose limits name this; [an error leaves importers served](../2026-12-26-check-store-served-under-error.Qa3vUG/REPORT.md); `docs/design/IMPORT-COST-DESIGN.md` §7

## Conclusion

After a comment or a body is edited in one module, a check of the compiler's driver
typechecks two modules, the edited one and the entry, and still cost 11 to 19 G
instructions where a check with nothing edited costs 6.0 G. The rest went on reading
whole, and resolving the bodies of, every module that imports the edited one, however
far up: 166 modules for the parser, 374 for `frontend/ast`. They are served in the
end, but that is known only after the edited module is checked, and the load has to
choose between a module's heads and its source before any check runs.

A check now runs the edited modules' check first, in a second process, when enough
modules import them. That process is an ordinary check and keeps what it finds as any
check does; the check that started it then finds the edited modules in its store and
hands their importers on as heads when what they read of them stands. Nothing is
predicted and there is nothing to fall back from: when the edit changed what
importers read, they are found stale and read whole, as before.

An edit to `frontend/ast` goes from 18.70 G to 6.68 G (-64%), to `types/repr` from
14.86 G to 6.70 G (-55%), to the parser from 10.98 G to 7.84 G (-29%), and edits to
three modules at once from 19.54 G to 8.91 G (-54%). The second process costs what
the edited modules import plus their own check, which is paid twice when an edited
module has an error: +13% for an error in the parser, +2.5% in `frontend/ast`.

## Method and controls

- [heads.sh.txt](heads.sh.txt) and [multi.sh.txt](multi.sh.txt): a copy of the
  compiler's sources checked from its driver's entry into an empty store, then
  edited. `perf stat -e instructions:u,task-clock` counts both processes. Each arm
  has a store and a copy of its own, made from the same sources; what each check
  prints is kept and compared between the arms.
- Before any code: a module that only imports the edited one was written by hand and
  checked, which leaves the edited module's facts in the store, and the driver was
  checked after it. That gave the figures the change had to reach (measure.log).

## Results

G instructions (CPU seconds), both processes:

| Workload | Before | After | Change |
|---|---:|---:|---:|
| store empty | 60.54 (20.8) | 60.54 (20.4) | 0 |
| warm | 6.03 (1.84) | 6.04 (1.91) | 0 |
| comment in `frontend/parser` | 10.98 (3.47) | 7.84 (2.82) | -28.6% |
| comment in `frontend/ast` | 18.70 (5.58) | 6.68 (2.32) | -64.3% |
| comment in `types/repr` | 14.86 (5.73) | 6.70 (2.48) | -54.9% |
| comment in `tools/fmt` | 6.91 (2.93) | 6.92 (2.93) | 0 |
| comments in `ast`, `parser` and `fmt` at once | 19.54 (7.30) | 8.91 (3.02) | -54.4% |
| error in a private body of the parser | 10.95 (3.89) | 12.41 (4.29) | +13.3% |
| error in a private body of `frontend/ast` | 18.62 (6.68) | 19.09 (6.40) | +2.5% |
| an export added to `types/repr`, 271 importers checked | 40.03 (13.7) | 40.56 (13.3) | +1.3% |
| an export added to `tools/fmt`, 8 importers | 7.69 (3.14) | 7.69 (2.85) | 0 |

All 23 checks print the same text in both arms.

## When the second process runs

A first build ran it whenever four modules imported the edited ones. For `tools/fmt`,
which eight modules import and which imports 25, a comment gained nothing (6.91 to
6.93 G) and an added export lost 8.5% (7.69 to 8.34 G): the second process loads what
the edited modules import, and that outweighed the eight importers spared.

From the edit to `frontend/ast`, a module read whole and resolved costs 32 M
instructions ((18.70 - 6.68) G over 373 modules), and from the warm check a module
served as its heads costs 14 M (6.03 G over 441). So the second process runs when
twice the importers that would be read whole is at least the number of modules the
edited ones import plus 16, and the edited modules are no more than those importers
(an empty store has no importer read as heads, and starts none).

## Costs and limits

- An edited module with a type error is checked twice, since a module with an error
  is never stored: the second process finds the error and keeps nothing. The next
  step this points at is a store that keeps a module with its errors; today a module
  with an error is checked again by every check, 11 to 19 G each while the error
  stands.
- The second process's output is dropped; the check that started it reports the
  edited modules from the store, or checks them itself when nothing was kept.
- `check --json` and a check under a target profile read no store and start none.
- A test sibling is never checked first: no module may import one.

## Evidence and validation

- [measure.log](measure.log).
- `compiler/driver/module_store_test.mdk`: a hub under twelve importers; a body
  edit is checked first and the importers are not parsed; an added export and an
  error say what a check with no store says.
- An attack review by a second model compared, in 116 scenarios, a check over a store
  with the same check with no store and with the baseline's (the second process ran
  in 93): edits of every outcome (body, comment, signature, export removed, type,
  resolve and parse errors, warnings, a module deleted, renamed, emptied, in a
  cycle), two and three edited modules in a tower, test siblings, nested projects and
  every spelling of the entry's path, internal externs with and without the flag,
  one store carried through 25 edits, a store that cannot be written, no `env` on
  `PATH`, and pairs of checks at once on one store. No difference in what a check of
  a program prints or returns.
- It found one thing, outside any edit: the variable the first check sets for the
  second, left set in a shell, made `check` read the imports in place of the file and
  report `ok` for a program with a type error. The second check now says on standard
  error that the variable is set and what that means, prints no report and exits 2
  whatever it found; `module_store_test` holds that.
