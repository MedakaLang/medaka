# The body of a constant is no part of what its importers are keyed on

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** baseline: the head of PR #5952 (rows by use) before its last merge of main;
candidate: the commit this report is filed with. Both arms lower the same scratch copy of
the compiler's source (460 units and the entry).
**Related work:** [rows by use](../2026-12-24-rows-by-use.R2Ddo3/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` §2.6.

## Conclusion

`observedDecls`, the text a module's importers are checked and lowered against, kept the
body of every definition that takes no parameter. One character changed in a string
constant of `compiler/support/util.mdk` that no other module names therefore changed the
interface digest of the hub, and **369 of 460 units were lowered again, 255.70 G
instructions**. A new exported constant cost the same. Merging main into the branch of
PR #5952 showed the case on its first day: main had gained one exported list of strings
in the hub, and the build lowered 373 units to compile none.

The checker reads one thing of such a definition beyond its type: whether it is a value,
and only for a name whose use takes a dictionary (`types/tc_groups.identIsValue` answers
for a name whose signature writes no context without reading its clauses). So the body
of a definition with no parameter and a signature that writes no context is now left
out, as a signed function's is, and its signature stands alone like a function's.

| After this edit to `compiler/support/util.mdk` | Before | After | Units lowered |
|---|---:|---:|---|
| the body of an exported string constant no other module names | 255.70 G | 47.92 G | 369 → 6 |
| the body of an exported string constant five modules name | 255.76 G | 48.38 G | 369 → 5 |
| a new exported constant with a signature | 255.83 G | 5.60 G | 369 → 1 |
| a constant's body becomes a call | 255.87 G | 48.34 G | 369 → 5 |

Each candidate emission left the same units under the same keys, and the same IR for
every unit and the entry, as an emission from empty stores.

`make medaka` at a load of 17, each a build that succeeded: 19.2 s after a new exported
constant in the hub and 22.4 s after an edit to its body, both from the record with one
unit lowered. Builds from the record took 13.6 to 15.3 s at a load of 11 the same day,
so these two are the load's, and no build of the baseline was timed for this report.
The same day's merge of main into the branch of PR #5952, which brought a new exported
constant in the hub, built in 65.1 s with 373 units lowered.

Two things this report does not claim. An edit to the body of a constant that a small
exported function of its module names (the first row) still takes the emission of the
whole program: a unit that copied that function read the constant's body, and a build in
which a kept unit read what moved is not taken from the record. Three such builds in a
row took 25.4, 28.8 and 26.7 s, 14 to 16 s of each in the builder's emission for five
units lowered, against under 2 s for an emission from the record. Lowering those readers
from the record as well is the next step. And in every build of a module the emitter
itself imports, the new binary then emits the stdlib package and writes the stdlib's
interface files again, 6 to 9 s side by side.

A pattern over the source text counts about 1,900 definitions of this shape in
`compiler/` and `stdlib/`, about 700 of them exported.

## Method and controls

As in the rows-by-use report: the unit emitter over a scratch copy of the sources with one
edit applied, stores restored from a snapshot taken after a warm emission of the unedited
copy, `perf stat -e instructions:u`, one run each, every probe under a memory limit. The
baseline round (`evidence/rounds-baseline.txt`) ran without the comparison against empty
stores; the candidate round (`evidence/rounds-candidate.txt`) ran with it.
`evidence/bu_round6.sh.txt` is the script; it names machine-local paths.

The `make medaka` times are one run each in the worktree, after the tree's builder had
been replaced by one built from the candidate, with edits that leave the compiler
working (a first attempt edited a constant the compiler reads, and those builds failed
at the stdlib package; their times are not used).

## Evidence and validation

- `compiler/frontend/observed_decls_test.mdk`: the body of such a definition is not in
  the text, whether or not it stays a value; the body of one whose signature writes a
  context is.
- `compiler/driver/module_store_test.mdk`: after an edit to a string constant's body the
  importer's stored module stays in use and the program's IR is that of an emission with
  no store; after an edit to the body of a constrained definition with no parameter the
  importer is checked again. The first of those was pinned the other way before.
- `test/build_cmd_test.mdk`: a new exported constant lowers its module alone; the
  record takes a new constant, an edit to its body, and a body that stops being a value,
  and each leaves what an emission of the whole leaves; a new definition with no
  parameter whose signature writes a context is not taken from the record.
- Probed by hand: a module whose polymorphic signature stands over a body that is not a
  value is refused by its own check (`the signature of ... is polymorphic ... but its
  body is not a value`), so no importer is checked against such a signature in a program
  that builds.

Not run: anything on macOS; the nightly unit gate (the change is in the text units are
keyed on, not in lowering).

## Limits and follow-up

- `writesContext` in `frontend/observed_decls.mdk` reads a signature as
  `types/tc_decls_types.sigConstraintsOf` does. The two are written twice because
  `frontend/` does not import `types/`; a checker that came to read a body under another
  condition would need the same change there. The module store keeps its second guard:
  a module's identity holds the interface its check produced.
- The unit emitter takes this text from the elaborated program, where a constrained
  definition with no parameter has a dictionary parameter and so was already left out
  as a signed function. No case was found in which an importer's unit differs for it
  (one attempt, a constrained tuple whose value test flips, gave the same unit either
  way), and none was proved impossible.
- `BUILDER_GENERATION` is 2.
