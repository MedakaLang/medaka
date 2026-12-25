# The constructors of a type move the units that name one, and a part says its warnings

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement for an edit to a type's constructors that the entry does not
read; no change, or a little worse, where the entry reads what moved
**Sources:** baseline: `4dba53a74` (main after PR #5968); candidate: the commit this
report is filed with. Both arms replay the same six commits of main through the unit
emitter.
**Related work:** [imports and copies by use](../2026-12-25-imports-and-copies-by-use.eZFPyn/REPORT.md),
[readers join the part](../2026-12-24-readers-in-part.LtnTU3/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` (§2.6 kind 8, §7).

## Conclusion

Until this change a module's `data` and `newtype` declarations were in its interface
digest whole. A field added to a record no other module can name handed every unit that
sees the module another digest, and the emission was of the whole program.

Now the constructors of a type with no parameter are told by name, in two kinds
(`toldDecls`): under `k:` for the units whose programs hold a constructor of the type,
which is exact, since a program names a constructor by its module; and, for a
`public export` type alone, under `d:` for the units whose source writes a constructor
or a field. A `T(..)` member of an import is read by what a declaration writes, an
impl's method with parameters is written once without its patterns, and each thing told
by name carries the imports its own declaration reads.

Measured on the compiler: a field added to a private record of `ir.core_opt_inline`
costs 15.5 G instructions where it cost 104.6 G, and a constructor added to a private
type of `ir.core_ir` builds in 18.8 s where it took 40.7 s.

Three of the six replayed commits still emit the whole program, for one reason: the
entry `driver.medaka_cli` read what moved (a body it copied, the fields of
`BuildOptions`), and a part cannot print the entry. Those lower fewer units than before
(7 for 24, 1 for 39) and one of them pays 17 G more in the emitter for the attempt that
gave up. A new type still moves the interface digest.

The change also closes a gap the record path had from its start: an attempt's standard
error went to `/dev/null`, so a warning an edit brought was not printed until the next
emission of the whole program. With constructors on the record path that would have
hidden the non-exhaustive match warnings a new constructor brings. An attempt that
emits now hands back what it said.

## Method and controls

`evidence/replay.sh.txt`: for each commit, the unit emitter runs over the parent's
sources and then over the commit's, with the same unit store and module store, and
prints the reason line and the units lowered. Instructions are `perf stat -e
instructions:u` over the second emission, front end included, three lowering processes.
With `FRESH=1` the commit's sources are emitted once more into empty stores, and the
unit keys and the entry's IR compared. Baseline binary: `./medaka` of a worktree at
`4dba53a74`; candidate: this tree's.

Wall times are one `make medaka` each through the build slot runner on the shared box
(load 5 to 6), the same edit in a worktree at `4dba53a74` and in this tree, each after a
build of the unedited tree.

## Results

| Commit of main | What it edits | Before | After |
|---|---|---|---|
| `d605e8ae5` | a field added to a record `ir.core_opt_inline` keeps to itself | 104.6 G, 53 units, whole | 15.5 G, 2 units, from the record |
| `ef982bcb6` | an import gains a member written `T(..)`; bodies | 87.8 G, 39 units, whole | 79.4 G, 1 unit, whole: the entry copied a body that changed |
| `ad04a3b07` | a field added to the exported `BuildOptions` | 73.4 G, 24 units, whole | 90.2 G, 7 units, whole: the entry builds a `BuildOptions` |
| `63133dba1` | a new exported type with derived impls | 188.3 G, 196 units | 190.9 G, 196 units |
| `20491405b` | bodies in five modules of `types/` | 30.5 G, from the record | 31.7 G, from the record |
| `1e7cec5a9` | a small function gains a copy; an import | 116.7 G, 8 units, whole | 116.4 G, 8 units, whole |

| Edit | Metric | Before | After |
|---|---|---:|---:|
| `data BinderPass = … \| SparePass` in `ir.core_ir` | `make medaka`, wall | 40.7 s | 18.8 s |
| the same | units lowered | 116 | 5 |

## Evidence and validation

- `evidence/replay-baseline.txt`, `evidence/replay-candidate.txt`: the replays. Four of
  the six candidate emissions have the keys and the entry of an emission from nothing.
  The other two differ in three and five keys, all of units the emission did not lower,
  with the same IR; `evidence/keys-differ.txt` shows each difference is a `$grant_arg_<n>`
  number in a read file or in the digest of one body that holds one. That numbering is
  program-wide and older than this change.
- `evidence/read-check.txt`: `MEDAKA_UNIT_READ_CHECK=1` over the compiler, 469 units.
  Each unit is lowered a second time seeing, of the other modules' types that stand
  alone, only those it read under `k:`, and must print the same IR, rows and facts. A
  first version of the check that dropped every foreign type failed as it should
  ("missing constructor owner").
- `test/build_cmd_test.mdk`: "unit emit: a constructor that moves lowers the units that
  name one of its type" and "unit emit: a field that moves lowers the units that write
  it or hold its record" emit a small program after each of fourteen edits over a store
  with the record and over one that emits the whole, and compare the keys, every unit
  file, the entry, the exit status and the diagnostics. Two of the edits bring a
  warning, one in the changed module and one in a reader.
- `compiler/frontend/observed_decls_test.mdk`: what stands alone and what each part
  holds of the imports.
- An adversarial review by a second agent over small programs
  (`evidence/attack-emit.sh.txt`, `evidence/attack-compare.sh.txt`) found no edit whose
  emission from the record differs from one from nothing. It pointed at one lowering
  route that reads a type's constructors by the type, a dispatch chain for a method
  with no route. A checked program has no such site; the emitter now reports the
  constructors that chain reads, and the unit reads them.
- Found while reading the code: the kind of a type's parameter is worked out from its
  constructors (`types.tc_env.kindsFixpoint`), so a type with a parameter stays whole.

## Limits and follow-up

- The entry reads what moved in three of six commits, and each then costs 79 to 116 G.
  The entry is an ordinary module with 3,889 lines of its own; an emission that could
  lower it from the record, or an entry that holds nothing, is the next thing to size.
- A new or removed type, a type with a parameter, and an interface or an instance still
  move the interface digest.
- A unit that writes a field's name after a `.` reads every `public export` record it
  sees with a field of that name. The compiler's records mostly prefix their fields,
  which keeps such names apart; how many do not was not counted.
- `$grant_arg_<n>` is numbered across the program, so a unit lowered in another emission
  can hand on a body digest that an emission from nothing would not. It costs cache
  hits, not correctness: the IR is the same.
- The warnings of a module a part does not check are printed by an emission of the
  whole alone, as before.
- Wall times are single runs on a loaded box; the instruction counts are the measure.
