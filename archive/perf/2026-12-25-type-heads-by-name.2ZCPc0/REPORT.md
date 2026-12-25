# A type a module gains lowers that module alone

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** baseline `47445669f` (main); candidate that commit plus this change
**Related work:** PR #5972 (constructors of a type told by name), which this extends

## Conclusion

A new `data` type in a compiler module made `make medaka` emit the whole program:
48.3 s for one the module keeps to itself and 45.7 s for an exported one. With this
change each lowers the edited unit alone, in 15.0 s and 11.5 s. The binary is the one
an emission of the whole program into an empty store gives.

The claim covers a type with no parameter and no `deriving` clause. A type with a
parameter, or one that derives an impl, still emits the whole program.

## What was wrong

A unit's interface digest held the head of every type its module declares (name, kind
of declaration, visibility) and the id the program gives the type. Every unit that
sees the module has that digest in its key. A module that gained a type therefore
handed every one of them something else, and a part plans its ids from the recorded
type names, so it gave up on a name the record did not hold.

Which edits move a module's surface was measured over main's last 150 non-merge
commits (`evidence/surface-of-150-commits.txt`, the probe beside it): 456 changes of
a module, 34 of which moved the surface, in 29 of 133 commits. About 18 of the 34 are
the head of a type with no parameter and no `deriving` clause that came or went, 11
of them types the module keeps to itself. The rest: 4 import lines, 3 externs and 2
type synonyms a module keeps to itself, and exported types with a parameter or a
`deriving` clause whose fields changed.

Other sessions' emissions on this box over twelve hours (238 of them, 3,438 s): 66
emitted the whole program and took 2,353 s. The reason this change is about, "changed
in more than function bodies, signatures and constructors", was the largest, 27
emissions and 845 s.

## The change

- `frontend.observed_decls`: a type whose constructors stand alone and that derives
  nothing has no head in the rest (`TypedPart.tpHeadless`). Its typed part already
  holds the whole declaration.
- `tools.emit_units`: such a type's digest holds the id the program gives it, and the
  interface digest leaves that id out (`identityRowsBut`). An exported one answers
  under `d:` of its own name, for the units whose source writes that name.
- A part plans its ids over the recorded names and the names its changed modules
  declare, and stands only while every recorded name keeps its id. The record then
  holds the new names.

## Method and controls

One tree per arm, each built once in two stages so that its builder is its own
emitter, then three edits of `compiler/frontend/exhaust.mdk` in a row, each followed
by `make medaka` through the box's build slots: a string in a function body, a type
appended that the module keeps to itself, a type appended and exported with its
constructors (`evidence/heads_run.sh.txt`). One run each; the box's load was 7 to 8
for the baseline arm and 13 to 15 for the candidate arm, so the candidate's times are
the less favourable ones. Seconds are the whole command's.

## Results

| Edit | Metric | Before | After |
|---|---|---:|---:|
| a type the module keeps to itself | `make medaka`, s | 48.3 | 15.0 |
| | emission, s | 39 | 2 |
| | units whose key moved | 198 of 470 | 1 |
| a type exported with its constructors | `make medaka`, s | 45.7 | 11.5 |
| | emission, s | 36 | 2 |
| | units whose key moved | 198 of 470 | 1 |
| a string in a function body (control) | `make medaka`, s | 13.6 | 27.3 |

The control's two figures are the first builds after each tree's two-stage build and
differ by the load and by what each had to link; both lowered one unit.

## Evidence and validation

- `evidence/old-*.log.txt`, `evidence/new2-*.log.txt`: the stamped logs of the six
  builds; `evidence/notes-lines.txt`: what each emission said.
- The same binary: after the two type edits, and again after a type was added that
  another unit's function builds, its constructors were put in another order and it
  was exported, the tree's `medaka` was compared with one emitted whole into an empty
  unit store by the same builder (`evidence/heads_same.sh.txt`, `same-*.log.txt`).
  Identical both times.
- `test/build_cmd_test.mdk`: a type added and kept to the module, the same type
  exported, and the type gone again each lower one unit; the visibility of a type a
  copied body builds lowers the unit that holds the body; a type added under a name
  an importer writes lowers the importer when it is exported and not when it is kept
  to the module. Each row is compared with an emission of the whole. With the
  exported type no longer told under its name, the row for it fails.
- `compiler/frontend/observed_decls_test.mdk`: what the rest holds after each such
  edit, as parsed and after desugaring.

## Limits and follow-up

- A type with a parameter is read whole, since the kind of a parameter that declares
  none comes from the constructors. A type with a `deriving` clause keeps its head in
  the surface a part is tried against.
- An extern or a type synonym a module keeps to itself still moves its surface (5 of
  the 34).
- A new name that moves the id of a recorded one emits the whole program. An id is
  the name's hash over 65,535 slots, and a name that hashes to a taken slot takes the
  next free one unless it sorts before the holder, which then moves. With about 2,000
  type names that is a few new names in a hundred that meet a taken slot, and about
  half of those move its holder. None did in these runs.
- The emitter that does this is a tree's builder, so a tree has it once its builder
  is next replaced.
