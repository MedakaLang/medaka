# The units that read what moved are lowered with the edited one, from the record

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** baseline: `41383b5fb` (main after PR #5954, constants by use); candidate: the
commit this report is filed with, on a main that also holds `0cb3d7bcb` (the prelude's
interface digest holds no id). Both arms lower the same scratch copy of the compiler's
source (460 units and the entry).
**Related work:** [constants by use](../2026-12-24-values-by-use.6q8C95/REPORT.md),
[rows by use](../2026-12-24-rows-by-use.R2Ddo3/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` (the record path).

## Conclusion

The record path lowers an edited module from a check of what it imports, without the
front end over the whole program. It gave up whenever a unit it kept had read a name the
edited unit now tells otherwise, and the whole program was then checked and emitted: the
body of a small function that four other units inline cost 52.4 G instructions for five
units lowered, 44.5 G of it the front end over 460 modules.

The attempt now names those readers, and a second attempt lowers them with the edited
module, from the sources the record holds for them. That edit now costs 23.7 G. A reader that
in turn tells something else brings its own readers into a third attempt; past three
attempts, or sixteen units, the whole program is emitted as before. Every case below
leaves the unit files and the entry an emission from empty stores leaves.

What still takes the whole path is an edit to something the **entry** read by name. The
entry is `compiler/driver/medaka_cli.mdk`, and the record holds 3,952 names it read, 962
of them bodies, from 79 modules, so a constant or a small function it names ends the part
(`v2`, `v4` below).

## Results

Instructions in user mode, in G (10^9), one run each. "Lowered" counts the units the
candidate lowered, where the round counted them.

| Edit in the scratch copy | Lowered | Before | After |
|---|---:|---:|---:|
| e3: the body of a small function four other units inline (`maxI`) | 5 | 52.43 | 23.68 |
| e7: that function grows past the inlining limit | 5 | 52.22 | 23.72 |
| e8: that function comes to call a private one | 5 | 118.84 | 37.53 |
| e4: the body of an instance method one other unit inlines (`frontend/parse_engine`) | 2 | 60.68 | 22.84 |
| n2: that function's signature gains a constraint | 6 | 105.59 | 54.40 |
| v1: the body of an exported constant other units read | 6 | 47.90 | 14.00 |
| c1b: a second edit over the first one's stores, which the readers see | | 106.51 | 35.49 |
| c4: back at the first sources over the same stores | | 48.76 | 22.54 |
| s1b: e3, then the first sources again | | 45.68 | 17.59 |
| v2: the body of a constant the entry names | 5 | 48.37 | 48.28 |
| v4: that body stops being a value | 5 | 48.37 | 48.28 |
| n8: a new exported function of a name many modules bind | 149 | 190.28 | 190.59 |
| i4, i5: an exported function with no signature changes its type | 114, 116 | 148.54, 158.60 (the emitter of PR #5952) | 147.15, 157.25 |
| e1, e2, e5, e6, n1, n4, n9, c1a, c2a, c3a, i1 to i3: no kept unit read what moved | 1 | 5.08 to 10.92 | the same |
| nothing changed | 0 | 3.86 | 3.86 |

`make medaka` in the worktree after two successive edits to the body of `maxI`, with a
builder of the candidate: 20.9 s and 20.3 s (load 12), where the same kind of edit took
25.4 to 28.8 s by the whole path at a comparable load. Of those 20 s the builder's
emission is under 8; the link is 2 to 3, and the rest is the step after the link, sized
below.

## Method and controls

As in the two reports this follows: the unit emitter over a scratch copy of the sources
with one edit applied, stores restored from a snapshot taken after a warm emission of the
unedited copy, `perf stat -e instructions:u` (which follows the forked attempts), one run
each, every probe under a memory limit. The baseline rounds ran without the comparison
against empty stores; the candidate rounds ran with it: after each edit the same binary
emits the same sources into empty stores, and the two manifests, every unit's IR by name
and bytes, and the entry's IR are compared. `evidence/` holds the rounds' output
(`rounds-baseline-*`, `rounds-candidate-*` for the merged code, whose figures the table
gives, and `rounds-before-merge-*`) and the scripts; they name machine-local paths. The
case `e9` of one round applies no edit (its pattern does not match the scratch copy) and
is a second "nothing changed".

The box was shared (load 10 to 28). Instruction counts do not move with that; the
`make medaka` times do, and are one run each with the load beside them.

## Evidence and validation

- `test/build_cmd_test.mdk`: the record's edits that a kept unit read are now taken from
  the record with the reader lowered, and each leaves what an emission of the whole
  leaves; a body edit two units away lowers one reader; a signature edit whose reader
  then tells its own readers otherwise brings them in over a second and third attempt,
  compared with an emission into an empty store; an emission of the whole names its
  reason for a body the entry read and for a new type. 16 of 16 `unit` tests pass.
- `compiler/frontend/observed_decls_test.mdk` 8/8, `compiler/driver/module_store_test.mdk`
  13/13, `compiler/backend/core_validate_test.mdk` 84/84.
- `test/selfcompile_unit_build.sh` (nightly, run by no pull request): PASS on the
  candidate before the merge of main; a compiler linked from 465 freshly lowered units
  prints the compiler's IR as the emitter does, and no unit's object reads another's.
- Every case of the rounds: "same as from nothing", and "back at the base keys" for the
  chains that return to the first sources. The rounds ran twice: on the candidate before
  the merge of main, and on the merged code before the lines of the next section were
  added, which print to stderr and choose nothing.

Found on the way and fixed on main meanwhile (`0cb3d7bcb`): the declarations a unit's
interface digest is taken over held the ordinals of the run's evidence ids, which count
through every module of the program, so the prelude's digest under one key differed by
program. The long chain test here starts its comparison arm from an empty store, which
is what shows that; this branch had its own fix for it and took main's.

Not run: anything on macOS.

## What an emission says of itself

Three things were added for the next investigation, since a census of other sessions'
builds on this box (37 in two hours) showed a median of 202 units lowered to compile 3 to
34, with nothing in the output to say why:

- An emission of the whole program over a store that holds a record of it says why the
  record was not enough: `units: the whole program is emitted: the entry driver.medaka_cli
  read what support.util tells otherwise`, or the module that changed in more than
  bodies and signatures, or how many modules changed, or how many units read what moved.
- It also says how many units have another key than at the last emission, and which
  modules have another source or hand on another interface digest.
- The build script appends each emission's `units:` and `module store:` lines, its seconds
  and its tree to `$MEDAKA_SCRATCH/medaka-build-notes`.

`0cb3d7bcb` is likely to be much of that census: it removes a cause of every key moving
at once, and it lives in the emitter, so it reaches a tree's builds when the builder is
replaced. This change raises `BUILDER_GENERATION` to 3, which does that.

## Sized and not taken

The step after the link, on a calm record-path build of 13.6 s: head 1.3 s, emission
1.9 s, link 1.7 s, the stdlib package 5.8 s, the tail of the interface files 1.7 s.

- **The stdlib package** is emitted again by the new binary after every build in the
  emitter's closure (21.3 G, about 5.4 s alone). Its text is a function of the emitter's
  behaviour, so there is no key under which it could be kept across an edit there.
- **The stdlib interface files** (`medaka interface write --stdlib`, 30.2 G, 7 to 8 s of
  CPU beside the package step): about 5 s checking the stdlib under two profiles and 3 s
  rendering 20 MB of s-expressions. Without the files a small `check` costs 0.34 to 1.0 G
  where it costs 0.10 to 0.20 G with them, so they pay for themselves once thirty to a
  hundred invocations follow a build. A stale file is loud, so writing them later means
  deleting them first, and a gate run in between would be slower without saying so.
- A larger initial heap for those two steps does not change their wall time.

## Limits and follow-up

- An edit to something the entry read takes the whole path. A thin entry module, with
  the CLI's verbs in an ordinary unit that can join a part, is the candidate.
- A wider attempt that fails is work thrown away: at most two attempts before the one
  that succeeds or the whole program.
- A new private constrained function in a hub with the record path off costs 112 to
  119 G with one unit lowered: the front end's module store checks the importers again.
  Its cutoff is by interface, not by name.
- `BUILDER_GENERATION` is 3.
