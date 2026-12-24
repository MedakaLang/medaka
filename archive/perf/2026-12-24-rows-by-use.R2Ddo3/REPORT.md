# A unit's key holds what its lowering read of each function, and the record takes signature and import edits

**Status:** CLOSED RECORD.
**Date:** 2026-12-24
**Outcome:** improvement
**Sources:** baseline `dfc389c63` (the merge of PR #5925, unit keys by use); candidate: the
commit this report is filed with. Both arms lower the same scratch copy of the compiler's
source (460 units and the entry).
**Related work:** [unit keys by use](../2026-12-24-unit-keys-by-use.hCzoRh/REPORT.md),
[emission from the record](../2026-12-24-emit-from-record.yAQYjq/REPORT.md),
`docs/design/SEPARATE-COMPILATION-DESIGN.md` §2.6 and §7.

## Conclusion

After PR #5925 a unit's key held the bodies its lowering read, and the interface digest
of every unit it sees covered the rest whole: every binding row, every emitter fact,
every signature. A new exported function in `compiler/support/util.mdk` therefore
lowered 369 of the compiler's 460 units, and 368 of them came out byte for byte as they
were, IR, rows, facts and interface digest.

Three changes, measured together on the compiler's own source:

1. **What a unit tells of one function is read by name.** Its binding row, unfolding and
   emitter facts, the prototype of its symbol, and its signature when the signature
   stands alone, each have a digest of their own, and a reader's key holds the ones its
   lowering read.
2. **The program record takes an edit to a signature that stands alone.** The emission
   from the record lowered the changed modules alone only when their surface was
   unchanged. The surface it compares is now the rest of it, and the reads kept beside
   each unit decide whether any other unit, or the entry, read a name that moved.
3. **An import lists, to another module, the functions a declaration it reads writes.**
   Adding a function to an import list for the body of a signed function changed the
   importing module's surface, so the commonest follow-up edit there is went to the
   whole program.

Results at the emitter, in instructions:

- A new exported function in the hub: **5.61 G against 246.76 G**, one unit lowered where
  369 were.
- Two functions changing places in the hub: **5.40 G against 247.04 G**.
- A leaf that then lists the new function in its import and calls it: **10.91 G**; before
  change 3, with changes 1 and 2 in, 103.47 G.
- A module that 118 modules import doing the same from a new exported function: **8.50 G**.
- A small exported function that comes to call a private one: 118.18 G against 267.30 G,
  five units lowered where 369 were.

`make medaka`, at a load of 11 to 12: 14.9 s after the new export, 13.6 s after the
leaf's edit, 15.3 s after the widely imported module's. The export edit took 38.9 s on
this tree with change 1 alone, and 47.9 s and 61.3 s in the emission-from-record report
on an earlier tree; no `make medaka` of the baseline commit was timed for this report.

The cost: an emission from empty stores runs **4.3% more** instructions (305.12 G against
292.55 G), and an emission of the whole program that lowers a few units about 3.5 G more
(52.62 G against 48.97 G), for the digests, the reads and the names collected from each
unit's programs. The reads kept beside the 460 units are 322,681 lines (9.0 MB), of which
the body reads the baseline kept are 102,018.

Every edit measured was also emitted from empty stores, and the two left the same units
under the same keys, the same IR for every unit and for the entry: 46 comparisons over
five rounds. Lowering every unit a second time against only what it read by name
(`MEDAKA_UNIT_READ_CHECK=1`) gave the same IR, rows and facts for all 460.

## Method and controls

The workload is the unit emitter over a scratch copy of `compiler/` and `stdlib/`, with
one edit applied to the copy, as in the two reports linked above:

```sh
MEDAKA_EMITTER_MODE=1 MEDAKA_EMIT_UNITS=1 MEDAKA_UNIT_JOBS=1 MEDAKA_STORE_CUTOFF=1 \
MEDAKA_CORE_LINT=0 MEDAKA_EMIT_AUDIT=0 MEDAKA_UNIT_COMPILER=ab-compare \
MEDAKA_UNIT_STORE=<store> MEDAKA_MODULE_STORE=<store> MEDAKA_UNIT_DIR=<dir> \
perf stat -e instructions:u,task-clock ./medaka stdlib/runtime.mdk stdlib/core.mdk \
  compiler/driver/medaka_cli.mdk compiler stdlib
```

Before each measured run the stores are restored from a snapshot taken after a warm
emission of the unedited copy (`evidence/bu_run.sh.txt`, mode `stat`); a chained case
(mode `cont`) runs over the stores the case before it left. Instructions are the metric.
The box was shared, at a load of 8 to 24 through the day, and each figure is one run;
a case run again in a later round with the same binary came within 0.05 G (the new
export with change 1 alone: 99.28 and 99.27 G). Every probe ran under a memory limit
(`systemd-run --scope -p MemoryMax=14G`).

The baseline figures are `evidence/rounds-baseline.txt`, taken on the baseline compiler
the same day with the same commands and the same copy of the source. The candidate
figures are from the final binary: `evidence/rounds-final.txt` (the twelve edits of the
keys-by-use report) and `evidence/rounds-imports.txt`. `evidence/rounds-record.txt` is
the binary with changes 1 and 2, `evidence/rounds-by-name-1.txt` and `-2.txt` the binary
with change 1 alone.

The comparison with an emission from nothing (`evidence/bu_case.sh.txt`) runs the edited
copy over the snapshot stores with one process and over empty stores with three, and
compares the manifests by key, every listed unit's IR by bytes, and the entry's IR.

`make medaka` was timed in the worktree this report was written in, each edit over the
build before it, after the tree's builder had been replaced by one built from the
candidate (see the last section); the time is the build's own, without the wait for a
build slot. One run each.

## Results

The twelve edits of the keys-by-use report, on the same copy of the source:

| After this edit to the compiler's source | Instructions, before | After | Units lowered, before | After |
|---|---:|---:|---:|---:|
| none | 3.86 G | 3.86 G | 0 | 0 |
| a comment in `support/util.mdk` | 5.35 G | 5.39 G | 1 | 1 |
| one token in `editRow`, private to `support/util.mdk` | 5.41 G | 5.59 G | 1 | 1 |
| a body in a leaf, `tools/fmt.mdk` | 8.69 G | 8.77 G | 1 | 1 |
| a body of `list.singleton` | 4.87 G | 5.06 G | 1 | 1 |
| a new exported function in `support/util.mdk` | 246.76 G | 5.61 G | 369 | 1 |
| `maxI` and `minI` change places | 247.04 G | 5.40 G | 369 | 1 |
| `maxI` comes to call a new private function | 267.30 G | 118.18 G | 369 | 5 |
| `editDistance` becomes one line, small enough to expose | 267.51 G | 117.11 G | 369 | 3 |
| the body of `maxI`, read by five units | 48.97 G | 52.62 G | 5 | 5 |
| the body of `deferMap` of an instance in `frontend/parse_engine.mdk` | 59.09 G | 60.84 G | 2 | 2 |
| `maxI` grows past the size a body is exposed at | 49.26 G | 52.58 G | 5 | 5 |
| `list.reverse` with its parameter renamed | 140.57 G | 148.50 G | 169 | 169 |
| the `maxI` edit, then the base again over the same stores | 44.72 G | 46.29 G | 0 going back | 0 |
| everything, from empty stores, one process | 292.55 G | 305.12 G | 460 | 460 |

Edits with no baseline figure, each the same as an emission from nothing. The first
five are from the binary with changes 1 and 2, the rest from the final one:

| Edit | Instructions | Units lowered | Path |
|---|---:|---:|---|
| a new exported function in `stdlib/list.mdk` | 5.07 G | 1 | record |
| the signature of `maxI` gains a constraint (five units call it) | 106.89 G | 6 | whole |
| a new exported function named `acc`, a name many modules bind | 189.73 G | 149 | whole |
| a new exported value in the hub | 255.92 G | 369 | whole |
| after a new export taken by the record, the `maxI` body edit | 105.27 G | 6 | whole |
| a leaf lists the new function in its import and calls it from a private function | 10.91 G | 1 | record |
| `ir/core_ir.mdk` (118 importers) lists it and calls it from a new exported function with a signature | 8.50 G | 1 | record |
| that module calls it from an exported function with no signature | 148.54 G | 114 | whole |
| the hub function's signature changes, read through that function | 158.60 G | 116 | whole |
| the base sources again, over the same stores | 45.13 G | 0 | whole |
| nothing changed, `MEDAKA_UNIT_PART=0` | 44.76 G | 0 | whole |

With change 1 alone (`evidence/rounds-by-name-1.txt`) the new export in the hub lowered
one unit and cost 99.28 G, where an emission of the whole program with nothing changed
is 44.76 G: the module store serves a module by what it observes of its imports, a new
export is in that, and so the front end checked the hub's importers again to hand the
emitter trees whose units it then found stored. That is what change 2 removes.

| `make medaka` after | Time |
|---|---:|
| a new exported function in `support/util.mdk` | 14.9 s |
| `tools/fmt.mdk` lists it in its import and calls it | 13.6 s |
| `ir/core_ir.mdk` lists it and calls it from a new exported function | 15.3 s |
| a new export and the leaf's edit in one build (two modules changed) | 22.1 s |

The first of those builds also checked `tools/fmt.mdk`, whose source differed from the
one the build's record held, so it is an upper figure for the export alone.

## Evidence and validation

- `evidence/rounds-*.txt` and the `bu_*.sh.txt` scripts that made them. The scripts name
  machine-local scratch paths; they are a record of what ran, not reproduction inputs.
- `test/build_cmd_test.mdk`: "a stored unit is reused exactly when what it reads is
  unchanged" has a row for each kind of read; "a unit lowers the same against what it
  read by name alone" runs the read check; "a unit follows a signature it reads through
  an unsigned function" changes a signature two modules from its reader, with nothing
  told by name changing; "an emission from the record leaves what an emission of the
  whole leaves" has the signature and import rows, and pins which path each takes.
- `compiler/frontend/observed_decls_test.mdk`: which signatures stand alone, and what an
  import says to another module.
- The mutation check for the third of those tests: a compiler whose interface digest
  leaves out the answers for the names its kept bodies mention passes every other test
  and fails that one, printing an address where the program prints a list
  (`[69829381519344]`). Two earlier forms of the test passed under the same broken
  compiler: a change from `String` to `List Int` moves the emitter's fact for the
  function between them (it tells a string from another pointer), and a middle function
  small enough to expose hands its body on, which the reader then reads.
- `test/selfcompile_unit_build.sh`, the nightly gate, now runs the compiler's own units
  under the read check; run once here, it passed (460 units lowered twice, the unit-built
  compiler printing the compiler's IR as the emitter does).
- Probed and found as assumed: two wildcard imports that come to share a name are no
  error without a use of the name.

Not run: anything on macOS; the merge tier's other gates, which CI runs.

## Limits and follow-up

- **The builder.** A one-stage `make medaka` emits with the tree's kept builder, not with
  the compiler it builds, and since PR #5948 little replaces a builder. A tree would have
  kept the old keys indefinitely. `BUILDER_GENERATION` in `test/build_native_medaka.sh`
  is new with this change and is 1: a tree's next build replaces its builder once, from
  the build cache or with one two-stage build whose first stage the old builder does,
  and the new builder's stores start empty. That build was 60.1 s here with one module
  edited (stage A 6 s), and 57.5 s with none.
- A new exported function is read under its name by every module whose source writes the
  name for anything at all, so a new function named like a common local (`acc`) lowers
  the units that bind one: 149 here. GHC recompiles on the same grounds per module that
  uses the name; resolving which uses are free would make the reads exact.
- An emission of the whole program is 45 G with nothing to lower, and after edits the
  record took it checks the importers the record spared (105 G against 52 G for the
  `maxI` body edit). The module store's identity still covers a module's declarations
  whole; the same reads by name in the front end's store are the step after.
- Values, types, constructors, interfaces, instances and functions with no signature
  stay in the interface digest whole.
- The 4.3% on an emission from nothing is not broken down. The candidates are the three
  walks of each unit's program that collect names and the size of the reads.
