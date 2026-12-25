# An import for a body, and a copy a body gains, move the edited unit and its readers alone

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** baseline: `f3009adbd` (main after PR #5961, readers join the part);
candidate: the commit this report is filed with. Both arms replay the same commits of
main through the unit emitter.
**Related work:** [readers join the part](../2026-12-24-readers-in-part.LtnTU3/REPORT.md),
[constants by use](../2026-12-24-values-by-use.6q8C95/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` (§2.2, §2.6, the record path).

## Conclusion

Replaying 26 recent commits of main through the unit emitter showed which edits still
emit the whole program, by the reason line PR #5961 added. Three causes covered the worst
of them, and each is removed here:

1. **An import written for a body was in what importers are keyed on.** A module that
   gained `import m.{f}` for the body of a signed function handed every unit that sees it
   another interface digest. `importsRead` now writes, of the members an import gives one
   by one, only those a declaration importers read writes, and drops an import left with
   none unless its qualifier is written. Which modules a unit sees is keyed where it was:
   by the interface digest of each of them.
2. **A unit saw the others in the order of their closure sizes**, so an import added to
   one module moved it past others in what every unit that sees it is lowered from, and
   their keys with it. The order is now the prelude, the others by id, then the unit
   itself. All 466 units of the compiler and the entry come out byte for byte the same
   under either order.
3. **A copy a pass made was told with the rest.** The emitter facts of a `$static$…`,
   `$specialize$…` or `$worker$…` copy sat in the interface digest, so a small exposed
   body that gained or lost one re-lowered every unit that sees its module. A copy is
   now told by its name, under a read several units may answer (`c:`).

With these, the record path also takes an edited module that imports other modules than
it did, when every unit it keeps still sees the modules it saw.

## Results

Instructions (`instructions:u`, G) and units lowered for the emission of each commit over
stores that hold its parent's emission. Before: the emitter of main at `f3009adbd`. After:
this change.

| Commit of main | What it edits | Before | After |
|---|---|---|---|
| `1e7cec5a9` | a small function of `support.stage_count` (241 units see it) gains a copy; `types.tc_diag` gains an import | 225.5 G, 241 units | 115.6 G, 8 units |
| `20491405b` | bodies in `types.tc_diag_text` (165 units see it) and four more modules | 176.9 G, 165 units | 42.8 G, 7 units |
| `4df37247c` | `tools.run_policy` gains an import and bodies; `support.char` | 83.1 G, 39 units | 34.5 G, 3 units |
| `0cb3d7bcb` | `tools.emit_units` gains an import | 52.1 G, 2 units | 33.0 G, 1 unit |
| `ef982bcb6` | an import gains a member written `T(..)` | 83.6 G, 39 units | 87.4 G, 39 units |
| `d605e8ae5` | a private data type changes | 102.1 G, 53 units | 99.9 G, 51 units |

`1e7cec5a9` still emits the whole program, because the entry module read the body that
moved; it lowers 8 units instead of 241. The last two rows are the cases this change does
not reach.

At the level of `make medaka`, in this tree at load 17: a new
`import support.ordmap.{omEmpty, omSize}` used in the body of a signed function of
`types.tc_diag_text` builds in 29.3 s on the record path
(`units: types.tc_diag_text changed since the last emission, and no other unit is lowered
again`). Before, the same edit re-lowered the 165 units that see the module.

The standing rounds (`evidence/rounds-candidate-*`) are within noise of PR #5961's
figures and a little above them: e3 24.36 G (23.68), e4 23.40 (22.84), e8 38.28 (37.53),
n2 55.19 (54.40), v1 15.28 (14.00), small edits 5.4 to 11.3. An emission with nothing
changed costs 4.15 G where it cost 3.86; where the 0.3 G goes was not measured.

## Method and controls

`evidence/replay.sh.txt`: for each commit, the parent's `compiler/` and `stdlib/` are
emitted in units, then the commit's over the same unit store and module store, under
`perf stat -e instructions:u`, three unit jobs, a memory limit on every run. With
`FRESH=1` the commit's sources are then emitted into empty stores by the same binary, and
the two manifests and the entry's IR are compared; where a key differs, the two units' IR
and interface files are compared by bytes. The scripts under `evidence/` name a scratch
directory of the box they ran on; they are a record of the commands and no input to a
reproduction.

- `evidence/replay-baseline.txt`: the 26 commits with main's emitter, and the reason each
  gave. 8 took the record path (11 to 33 G); 11 "changed in more than function bodies and
  signatures"; 1 "hands every unit that sees it something else"; 1 changed the entry;
  5 had no record, because a module was added or removed.
- `evidence/replay-candidate.txt`: six of them with this change, in one sequence over one
  store, each compared with an emission from nothing.
- `evidence/restprobe.txt`, `evidence/rest_probe.sh.txt`: a probe build wrote each part
  of a module's interface digest at a commit and at its parent. For `support.stage_count`
  and `tools.run_policy` only the emitter facts differed, by `$static$` copies.
- `evidence/order.txt`, `evidence/ord_emit.sh.txt`: the compiler emitted into empty
  stores under the old order and the new one: 466 of 466 units and the entry the same by
  bytes.
- `evidence/copy_case.sh.txt`: the small program of the copy test, run by hand with the
  binary before the change (the whole program is emitted) and after (the reader alone).

## Evidence and validation

- `MEDAKA_UNIT_READ_CHECK=1` over the whole compiler: every unit, lowered again against
  only what it read by name, comes out the same (466 units, `evidence/order.txt`). The
  first run of it failed: `namesRead` kept only names a module owns, so a unit that
  called another's copy had not recorded the read. Both sides now use one shape rule
  (`isCopyName`).
- An adversarial review by a second agent found one fault, fixed here with a test: on
  the record path an edited unit whose seen modules changed only through another edited
  module's import kept the record row of what it saw before, so a later emission kept it
  under a key an emission from nothing does not give. Nothing else it tried came out
  stale: instance scope, numeric literals over a wider closure, shadowing members, record
  fields, a changed load order, two modules with the same copy.
- `test/build_cmd_test.mdk`, the unit tests (22 of 22): an import added where the
  importer saw the module is lowered alone; where an importer did not see it, and where
  the load order changes, the whole program is emitted with the reason; the three-step
  case of the review; a copy an exposed body gains moves the reader of the body and not
  the bystander. Each compares keys and entry with an emission from nothing.
- `compiler/frontend/observed_decls_test.mdk` 9 of 9, `compiler/driver/module_store_test.mdk`
  15 of 15.
- The standing rounds: every case "same as from nothing" or "back at the base keys"
  (`e9` applies no edit, as in the earlier reports).

## Keys that differ from an emission from nothing, with the same IR

In the sequence of six, three commits end with one to six units kept under another key
than an emission from nothing gives. Each has the same IR by bytes. Five of six have the
same interface file; the sixth (`tools.fetch_cmd`) differs in the text of one exposed
body by the numbers in `$grant_arg_<n>`, the locals the typechecker's elaboration makes
(`types/tc_elab.mdk`, `freshGrantName`). The counter runs over the whole check, so a
module elaborated again after others were read from the module store numbers its locals
otherwise. A unit's reads hold those names too. This is so on main as well (286 of the
units its emitter stored hold such reads). Nothing stale comes of it; a reader of such a
body can be lowered again for a renumbering.

## Limits and follow-up

- A member written `T(..)` stays in what importers read: which constructors it brings is
  decided by the imported module. Keeping it only where the type or one of its
  constructors is written needs the constructors at the place the text is made.
- A private data type that no declaration importers read mentions is still read.
- An import that makes the loader reach a module earlier changes the order the modules
  load in. The record is of the modules in order, and the entry runs their initialisers
  in it, so that edit emits the whole program (65.7 s at load 16 for such an edit in
  `types.tc_diag_text`; the units themselves are found in the store).
- A module added or removed has no record. The emission now says which.
- The front end's module store keys a module through the keys of its imports, so a new
  import still checks the importers again.
- Numbering `$grant_arg_<n>` by the binding it is made in would make a unit's key and the
  bodies it exposes independent of what was checked before it.
