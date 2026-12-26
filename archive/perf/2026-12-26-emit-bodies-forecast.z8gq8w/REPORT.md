# An emission of the whole program holds the bodies of the modules it lowers

**Status:** CLOSED RECORD.
**Date:** 2026-12-26
**Outcome:** improvement
**Sources:** baseline `3fc47f207` (main); candidate the pull request this report is filed with, merged with that commit
**Related work:** [`docs/design/IMPORT-COST-DESIGN.md`](../../../docs/design/IMPORT-COST-DESIGN.md) §10; [`docs/design/SEPARATE-COMPILATION-DESIGN.md`](../../../docs/design/SEPARATE-COMPILATION-DESIGN.md)

## Conclusion

When the emitter cannot emit a part of the program from its record it emits the whole
program, and it then read every module whole: parse, desugar, resolve, the decode of the
checked tree, the dictionary pass. With one module added under `tools/fmt` it lowers ten
units of 491 and reads the bodies of the other 481 for nothing.

It is now told which modules it will lower, by the record of the last emission, and is
handed the others with their bodies replaced. That emission goes from 58.8 G to 47.0 G
instructions (-20%), from 18.4 to 18.9 CPU-seconds to 14.5 to 15.7, and leaves the same bytes: the entry's IR,
the manifest and all 56 new files of the unit store.

Two parts make up the 11.8 G. A module's surface digest was computed from its parsed
bodies in every such emission and is now read from the last record: 7.1 G, with or
without the forecast. Trees seeded without bodies and no dictionary pass for them: 4.7 G.

The bodies are still parsed, desugared, resolved and decoded. The profile below says
what removing that is worth.

## Method and controls

- The workload is the compiler's own program, 491 modules, entry
  `compiler/driver/medaka_cli.mdk`, at `61a1fd280` with one module added that
  `tools/fmt` imports. The stores are private and start empty.
  [e2_all.sh.txt](e2_all.sh.txt): the program without the added module is emitted into
  the stores (run A); the module is added; over a hard-linked copy of the stores the
  program is emitted with `MEDAKA_UNIT_HEADS=0` (run B, every body) and over another
  copy with the forecast (run C). One lowering process, `perf stat -e
  instructions:u,task-clock` over the emitter process. [e2.sh.txt](e2.sh.txt) is one
  emission. [e2_main.sh.txt](e2_main.sh.txt) is run A and run B twice by a compiler
  built from the baseline commit, over stores of its own.
- B and C are compared file by file: every file C added to the unit store against the
  file of the same name B added (unit IR, rows, facts, interface, reads, the program's
  record and the copies of it), the entry's IR on standard output, and the manifest.
- The box is shared and had a load of 14 to 20 during the runs. Instruction counts
  repeated to 0.1 G; CPU-seconds moved by 3.
- The scripts name machine-local scratch paths.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| whole emission, one module added, baseline compiler | G instructions (two runs) | 58.9, 58.8 | | |
| the same, candidate, `MEDAKA_UNIT_HEADS=0` | G instructions (two runs) | | 51.7, 51.7 | -12% |
| the same, candidate, forecast | G instructions (two runs) | | 47.0, 47.0 | -20% |
| CPU-seconds, baseline / heads off / forecast | s | 18.9, 18.4 | 17.7, 16.7 / 15.7, 14.5 | |
| modules handed on without bodies | count | 0 | 481 of 491 | |
| files of the unit store that differ between B and C | count | | 0 of 56 | |

Where the forecast run spends its samples (`perf record --call-graph dwarf`, inclusive,
taken before the surface digest came from the record, so of 53.6 G):

| part | share |
|---|---:|
| seeding the module store (`seedStore`), of which the decode of tree sections 12.2 | 16.7% |
| `emitFrom`, of which lowering the ten units 9.5 and finding held keys 3.4 | 12.4% |
| elaboration (`elaborateModulesKeyed`) | 9.1% |
| the loader, of which reading saved syntax 3.7 and path canonicalisation under a file bound 3.1 | 8.2% |
| surface digests (`observedParts`), now read from the record | 5.9% |
| resolve | 5.8% |
| desugar | 3.4% |
| raw-tree diagnostics of served modules | 3.3% |
| the collector | about 20% |

## Evidence and validation

- `test/build_cmd_test.mdk`: a seven-module program emitted with the forecast and with
  `MEDAKA_UNIT_HEADS=0` leaves the same exit status, diagnostics, entry IR, manifest and
  unit files; the same with the forecast made wrong by a store that lost files, under one
  lowering process and under three; the same across two trees, with and without a root to
  name trap sites from. Without the rule that a module declaring an interface keeps its
  bodies the first of these fails (exit 3): the fixture's interface has a default with a
  constraint of its own.
- An adversarial pass of about forty small programs ([pair.sh.txt](pair.sh.txt) is its
  harness) varied what a lowered module reads of one handed on without bodies (derived
  impls, records, newtypes, superinterfaces, defaults that call private functions,
  dictionary-taking functions, file bounds, stdlib collections), the change between the
  two emissions (module added, removed, renamed, load order moved), and what the store
  had lost or held corrupted. Exit status, entry IR, manifest and store files were the
  same in every case. It found one difference: after a wrong forecast the front end's
  warnings were printed twice. The second process is now told they were said
  (`MEDAKA_EMIT_WARNED`), and the tests compare diagnostics.
- Not covered: `medaka test` probes, which take no forecast (`standsIn`); a build with
  `MEDAKA_EMIT_CONFINE=1`; a linked binary was not run, the comparison is of what the
  emitter leaves.

## Limits and follow-up

- One case was measured. An edit that sends more than three quarters of the modules to
  be lowered takes no forecast, and costs what it did less the surface digests.
- A build's emitter is the builder's compiler (`AGENTS.md` [B-ONE-STAGE]), so a tree gets
  this once its builder is a compiler that has it.
- A wrong forecast costs the emission up to the first missed unit, then a whole emission.
  It happened in no case but a damaged store.
- Next, by the profile: seed a module before it is desugared, so its bodies are not
  desugared or resolved (about a fifth of what is left); store a tree's heads beside the
  tree, so its bodies are not decoded (about an eighth).
