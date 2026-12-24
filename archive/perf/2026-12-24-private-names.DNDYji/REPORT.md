# A unit hands on no function its module keeps to itself

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** `main` at `698257ee9` (before) against this change on it (after), each built
in a tree of its own on one box.
**Related work:** PR #5887 ([emission from the record](../2026-12-24-emit-from-record.yAQYjq/REPORT.md)),
PR #5876 (units and the store cutoff), `docs/design/SEPARATE-COMPILATION-DESIGN.md` §2.4.

## Conclusion

A unit handed on a row, an emitter fact and a symbol for every top-level binding of its
module, and `observedDecls` held every private signature. So adding a private function
changed the module's interface digest: every unit that sees the module was lowered
again, and the emission could not use the program record. A unit now hands on what
another unit can name: exported bindings, and private ones that a handed-on body, a
forward or an interface default mentions.

`make medaka` after adding a private function, from leaving the slot queue to `BUILT`,
two rounds, load 6 to 9:

| Edit | Before | After | Units lowered |
|---|---:|---:|---|
| on top of `compiler/types/tc_unify.mdk` (158 units see it) | 60.2, 55.5 s | 23.9, 16.7 s | 158 → 1 |
| the same, called from a function too big to be exposed | 52.4, 62.0 s | 15.3, 18.6 s | 158 → 1 |
| at the end of `compiler/tools/fmt.mdk` (8 units see it) | 34.3, 31.8 s | 15.0, 15.1 s | 8 → 1 |

The 23.9 s is the first build after a two-stage build, when the builder's module store
is empty. The emitter's part of a build fell from 17 to 47 s to 3 to 5 s.

Two effects that were not the aim: rows and facts in the store fall from 16.2 MB and
6.9 MB to 7.5 MB and 3.2 MB for the compiler's 453 units, and lowering all of them into
an empty store took 67 to 75 s with this change's builder against 87 to 91 s with
`main`'s (three lowering processes, six runs and three; `evidence/from-scratch.txt`,
`evidence/from-scratch-before.txt`).

No unit reads anything that is now left out: lowered with hiding and without it, every
one of the 453 units has the same IR but for the site tables it defines for the bodies
it hands on.

## Method and controls

- Box: 12 cores, shared; load average 6 to 9 during the edit pairs, 9 to 14 during the
  batteries. Every `make medaka` went through the box's build-slot wrapper with 2 codegen
  jobs under a 20 GB memory cap, its lines stamped (`evidence/tsrun.py.txt`).
- Edit pairs (`evidence/ppair.sh.txt`): the same script in the two trees, alternating
  (before, after, before; an after round had run first). Each edit starts from the
  unedited tree's state and carries a number no earlier build had, so no build is served
  from the build cache.
- Hiding on and off (`evidence/hidebat.sh.txt`): the builder emits the CLI graph into
  empty stores twice, by default and with `MEDAKA_UNIT_HIDE=0`, under which a unit hands
  on every binding. The units are compared in manifest order, with the lines that define
  a site table compared apart.
- From scratch (`evidence/scratchbat.sh.txt`): over a copy of the tree with stores of its
  own, emit after an edit (the record and the store decide what is lowered), then emit
  with `MEDAKA_UNIT_PART=0` into an empty unit store and an empty module store, which
  lowers every unit from a front end run over the whole program. The manifests must list
  the same keys and every file of every unit must hold the same bytes.

## Results

Where a build's time went, seconds (`evidence/edit-pairs.txt`; round 2):

| Step | Before, hub | After, hub | Before, leaf | After, leaf |
|---|---:|---:|---:|---:|
| to the emitter's start | 1.8 | 1.4 | 1.6 | 1.1 |
| the emitter | 39.7 | 4.0 | 16.9 | 3.2 |
| compile and link | 4.4 | 3.1 | 3.5 | 2.6 |
| the new binary emits the stdlib package | 6.0 | 5.5 | 6.8 | 5.9 |
| interface files, build cache | 3.6 | 2.7 | 3.0 | 2.3 |

Hiding on and off (`evidence/hide-on-and-off.txt`):

| | With hiding | Without |
|---|---:|---:|
| units whose IR differs beyond site-table definitions | 0 of 453 | |
| units that define fewer site tables | 349 | |
| site tables defined | 11,531 | 23,750 |
| rows in the store | 7.5 MB | 16.2 MB |
| facts in the store | 3.2 MB | 6.9 MB |
| emission into empty stores, one run each | 79 s | 83 s |

From scratch (`evidence/from-scratch.txt`): for each edit the emission lowered one unit
from the record, and the lowering of all 453 into empty stores gave the same keys and
the same bytes.

| Edit | Emitter | Units with a new key |
|---|---:|---:|
| a private function on top of `types/tc_unify.mdk` | 3.1 s | 1 |
| the same, called from a function too big to be exposed | 3.1 s | 1 |
| a private function on top of `support/util.mdk` (361 units see it) | 1.4 s | 1 |
| a private function with another signature, `tools/fmt.mdk` | 2.2 s | 1 |
| a new local binder early in `types/tc_unify.mdk` | 3.0 s | 1 |

The same comparison on `main` before this change, for a body edit and for the new local
binder: the same (`evidence/from-scratch-before.txt`). That is the check the report on
the program record did not have: it compared an emission from the record with a whole
emission over the same store, which lowers no importer again.

## Evidence and validation

- `test/build_cmd_test.mdk`: a new private function re-lowers its own unit alone, also
  when a body too big to be exposed calls it, and re-lowers the importer when a small
  body calls it (the store-reuse table, which fails under `MEDAKA_UNIT_HIDE=0`); the same
  three edits in the program-record table; a module's test sibling is handed the private
  function it calls, over a store that already holds the unit without it; an impl that
  omits a method runs the interface's default, which calls a private function of the
  interface's module, as the whole-program build does.
- `compiler/frontend/observed_decls_test.mdk`: what the text holds and leaves out of
  private names, and that a test sibling's holds them all.
- `compiler/driver/module_store_test.mdk`: under the cutoff a new private function leaves
  the importer's stored module in use, and the IR is that of an emit with no store.
- The twelve-edit battery of the program-record report, on this change: every case the
  same as a whole emission (`evidence/battery.txt`).
- The unit-built compiler prints the compiler's own IR byte for byte as the
  whole-program emitter does.
- Not checked by making it fail: the key's "whole" mark for a module with a test sibling
  and the interface-default root. Each would need a compiler built without it; without
  either, the unit that names the hidden function is refused by the emitter.
- Not run: macOS, which builds no units.

## Limits and follow-up

- A private function that a small exported function comes to call is handed on with that
  body, and the importers are lowered again.
- A new private type still changes the ids a module's interface holds.
- After a body edit or a private addition a build is now 15 to 19 s, of which the new
  binary's emit of the stdlib package and the interface files are 8 to 9 s. An edit
  outside the emitter's import closure skips the package and still writes the interface
  files, 7 s on its own.
- `medaka build` with units writes a program record it never reads.
