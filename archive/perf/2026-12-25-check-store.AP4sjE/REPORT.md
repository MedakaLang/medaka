# `check` serves the modules an earlier check found clean

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** improvement
**Sources:** baseline `dc6d99970` (main); candidate that commit plus this change
**Related work:** PR #5876 (the emitter's module store and its cutoff keys, which this reuses)

## Conclusion

`medaka check <file>` typechecked every module of the program every time. It now keeps
the facts of each module it found clean in a store on disk and serves a module from
there while the module's text and what it reads of its imports are unchanged.

A check of the whole compiler (`compiler/driver/medaka_cli.mdk`, 473 modules) with
nothing changed goes from 16.2 s to 5.3–6.5 s, and its peak memory from 2.21 GB to
1.42 GB. After a body edit in a module nearly everything imports it takes 5.6 s where
it took 14.2 s. The output and the diagnostics are byte for byte those of a check with
no store, in every case measured and over 1,668 files of the repository.

The price is the first check over an empty store, which writes 433 module versions:
21.5 s where the plain check takes 16.2 s. Every build of the compiler from other
sources pays it once for the compiler's own modules, because a key holds the build
fingerprint of the compiler that wrote it. A user's project pays it once.

## Why this was worth doing

Two days of agent transcripts on this box hold 1,466 `medaka check` commands with a
literal file, 318 of them of `compiler/driver/medaka_cli.mdk`, and 1,184 more with a
variable one. The edit hook runs one more after every edit of a `.mdk` file. A check
served only the stdlib from files (69 modules, 0.26 CPU-s where checking them takes
2.14); every project module was checked again each time.

## What it does

- A module's key is its own text, the declarations it can read of each module it
  imports (`frontend.observed_decls`: signatures, types, interfaces, instances, and the
  body of a definition with no signature), the prelude, and the compiler's build
  fingerprint. This is the emitter's cutoff key (`interface_files.observedFileKeys`).
- A module found by its key is served only when each of its imports has, in this
  check, the identity it had when the entry was written (`serve_policy.lookupStep`).
  The identity is a digest of the interface the import's check gave, so an import
  whose text is unchanged and whose inferred types moved is told apart
  (`module_store_test.mdk`: "a module is checked again when an import's interface
  moved under the same text").
- The entry module is always checked. A module with an error is never written, nor is
  a module with an error anywhere below it: it was checked under that error, and its
  file would stand where the file of its clean check does.
- A module's warnings from the passes over raw trees are kept in its file and printed
  again by the check that serves it, at the path the module has in that program.
- The store is `check/` under the cache directory the run cache uses, bounded at
  16,384 module versions (the oldest half is removed past that), fail-open, off under
  `make` and `test/run_gates.sh`, and not read by a check that is being measured
  (`MEDAKA_PERF`, `MEDAKA_STAGE_COUNTS`) unless `MEDAKA_CHECK_STORE` names it.
  `docs/ops/TOOLING-REFERENCE.md` § "The check store" is the reference.

It does not serve `check --json`, a check under a target profile (the target gate
reads each module's calls, which no file holds), or a program whose modules are all
the standard library's.

## Method and controls

Candidate binary built by `make medaka` (one stage, units) from the candidate; every
figure below is that one binary with and without the store, so the baseline column is
`MEDAKA_NO_CHECK_STORE=1`, which takes the path main takes. One run each, on a shared
box at a load average of 14.6–16.4; wall, user CPU and peak resident set from
`/usr/bin/time`. The script is [evidence/scenarios.sh.txt](evidence/scenarios.sh.txt)
(its paths are this machine's) and its output [evidence/scenarios.txt](evidence/scenarios.txt).

## Results

| Check | Metric | No store | Store | Change |
|---|---|---:|---:|---:|
| whole compiler, nothing changed | wall s | 16.20 | 6.54 (5.28–5.74 in three later runs) | −60% to −67% |
| | user CPU s | 19.38 | 6.20 | −68% |
| | peak resident set GB | 2.21 | 1.42 | −36% |
| whole compiler, empty store | wall s | 16.20 | 21.54 | +33% |
| | user CPU s | 19.38 | 22.85 | +18% |
| `compiler/tools/emit_units.mdk` (258 modules) | wall s | 9.05 | 3.37 | −63% |
| after a body edit of `support/util.mdk` `joinNl` | wall s | 14.16 | 5.62 | −60% |
| with a type error in `frontend/exhaust.mdk` | wall s | 16.09 | 13.98 | −13% |
| after the error is taken back | wall s | — | 5.74 | |

A type error low in the graph leaves little to serve: the importers of the module are
checked again under it, which is what a check with no store does (the typechecker
reads a failed import's state), and nothing is written.

## Evidence and validation

[evidence/controls.txt](evidence/controls.txt) holds the three controls:

- A sweep of every `.mdk` file `sweep.py` selects at stride 1 (7,619 targets), each
  checked with no store, over one store all of them share while it fills, and over it
  filled: exit code, output and error output agree for every one, and the store ends
  with 1,832 module versions. An earlier state of the change differed on two of a
  1,668-file sweep, both now tests.
- A stored module's facts do not turn on the program that stored them: 30 entries of
  the compiler, `pds/` and `agent-service/`, each checked over a store of its own
  ([evidence/facts-fixed.py.txt](evidence/facts-fixed.py.txt)), leave 334 modules in
  two stores or more. With type-variable and binder ids renamed by first appearance
  ([evidence/facts-norm.py.txt](evidence/facts-norm.py.txt)) 331 are the same file in
  every store; the other three differ at one token where a binder's number in one
  program equals a number the renaming had seen in another role.
- Three mutations of the change, each of which reds a test of
  `compiler/driver/module_store_test.mdk` (29 tests).
- The emitter's module store reads the same key and identity code. Its drive
  typechecks the same number of modules after a hub edit with main's emitter and with
  the candidate's.

An adversarial review of the serving rule (a second agent, over 200 cases on the
candidate's first state) found one way to make the store accept a program a check with
no store rejects, and it was not in the store. The typechecker let a record that a
module has no import path to own a field of that module's unsigned `r.f` when no
reachable record declared the field (the fail-open of #1597's reach filter). A module's
check then turned on which modules were checked before it, which no key of the module
can hold. The filter now drops an unreached owner always
(`tc_infer_records.fieldOwnerReachFilter`); no module of the compiler took the old
fallback, and one of the 8,000 other `.mdk` files of the repository did, with the same
output either way. The review's other cases held: three-level chains of edits to
signatures, types, interfaces, instances and effects, unimported modules with the same
names, warnings and their paths, test siblings, cycles, damaged store files, and
concurrent checks over one empty store.

A second review, asked to audit every table of the typechecker that outlives a module
(its table is in the pull request), found the same fault one step further on. An owner
is a spelling, and the filter asked whether the module reaches a type of that
spelling, not whether it reaches the declaration with the field: a module that
reached `m.R` (no field `f`) was lent the `f` of an unreached `x.R`, through two
lookups of a record by its spelling alone. A field's owners are now the keys under
which a declaration in reach declares the field (`fieldOwnerDeclares`), and both
lookups by spelling are gone from the path.

A third review took what the second had not examined and found two more reads of the
whole program. The initialisation check (`tc_init.initInputsAt`) took every method
name and interface row of the program, so a module with a local impl that called an
imported function was rejected for a value that "evaluates itself" only when a module
it does not import declared a method of that function's name; and every module
reported a recursive alias any module exports, at no location when it had no import
that reaches it. Both now read the module's reach. That review also ran the
stored-facts comparison below over 24 programs it generated around shared modules of
unsigned definitions, and none differed.

What the three reviews leave standing is a property the store rests on and the
typechecker does not state as a law: a module's check is a function of its text and
its import closure. The name tables still admit a declaration by load order
(`declEnvVisibleAt`) before a ladder of the module's imports decides among them, and
a spelling with one such declaration skips the ladder (`tc_scope.methodScopeAt`).
Each review tried to turn that into a difference and none did. A build, `make`, the
gates and CI do not read this store, so what a hole there could cost is a `check`
that passes on a program a build then rejects.

A second fault was found by reading what a drive is handed besides the modules: the
checker treats a module the stdlib owns otherwise (extern stamps, the wording of an
impl's diagnostics), and a key held nothing of it. A stored module's path and what its
importers read of it now say which it is.

Two things had to change for a check to be served at all, and neither was a fault of
the emitter's store:

- A check desugars with binders stamped under no module, so its trees hold ordinals
  that count what the process gave out before. Keys read off them moved for every
  module after one that gained a binder (87 of 473 observed texts differed between two
  graphs). A check's keys are read off the trees with their ids erased
  (`observedUnminted`). The emitter stamps under the module, and `observedDecls`
  already writes such an id without its ordinal.
- A check's module interface holds the scheme of every binding of the module, the
  private ones among them, for the report of a module checked as an entry. They were
  part of the text a module's identity is a digest of, so a new private function
  changed the identity and every importer was checked again. They are out of that
  text; an importer reads none of them from there.

## Limits and follow-up

- A served check still loads, parses, desugars and resolves every module. A profile of
  the 5.5 s check: loading and parsing about 15% of samples, resolve 13%, the typecheck
  drive 13% (binder stamping 7.5%), the store's seeding 8%, desugar 7.5%, the raw-tree
  passes 6%, and the collector's marker threads a quarter. Handing a served module on
  as its declaration heads, as the stdlib's are, is the next step.
- The first check after a compiler build checks the compiler's own modules again and
  pays the fill. A key that held only the sources the checker is built from would keep
  the store across builds that touch none of them.
- Filling costs 5.3 s on the compiler: writing the files about 9% of the check's wall,
  freezing the interfaces 4.5%, the observed texts 2%.
- The wall figures are single runs under load; the CPU figures are the steadier ones.
