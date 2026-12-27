# An emission of the whole program reads the heads of the modules the store holds

**Status:** CLOSED RECORD.
**Date:** 2026-12-27
**Outcome:** improvement
**Sources:** base `068a0c70e` (main); candidate the pull request this report is filed with, merged with that commit
**Related work:** [`docs/design/IMPORT-COST-DESIGN.md`](../../../docs/design/IMPORT-COST-DESIGN.md) §10.1; [`docs/design/SEPARATE-COMPILATION-DESIGN.md`](../../../docs/design/SEPARATE-COMPILATION-DESIGN.md) §7.3; the report before this one, [`2026-12-26-emit-bodies-forecast.z8gq8w`](../2026-12-26-emit-bodies-forecast.z8gq8w/REPORT.md)

## Conclusion

When the emitter cannot emit a part of the program from its record it emits the whole
program. Since the report before this one it is told which modules it lowers no unit
of, and drops their bodies after the typecheck served them; it still parsed, desugared
and resolved those bodies and decoded their checked trees whole.

It now replaces the bodies of such a module before it desugars anything and seeds the
module from its facts file alone. With one module added under `tools/fmt` the emission
goes from 46.8 G instructions to 27.8 G (-41%), from 14.7 to 8.4 CPU-seconds
and from 14.0 to 7.7 s of wall time, and leaves the same bytes: the entry's IR, the
manifest, all 77 new files of the unit store, and standard error. Of the 497 modules
the store holds the units of 487, and 484 of those are read as their heads.

A test's probe is emitted the same way, and its scratch program is now forecast from
the record the build handed the tree: 7% to 17% fewer instructions for a whole test
run against the same compiler with `MEDAKA_UNIT_HEADS=0`.

Two things had to hold for the bytes to be the same, and both are part of the change:

- A module's guard and clause warnings are computed from its raw tree, which a module
  read as its heads does not have. A stored module's files now carry those rows, and
  the diagnostics fold reads them for every module a drive served from a file.
- A module that binds a C symbol another module binds is checked when the other owns
  the symbol at another signature. Its heads leave nothing to check, so such a module
  is never read as its heads. The exemption that served it anyway was on `main` for
  `check`'s store, where it dropped the refusal; a non-author review of this change
  found it, and both routes are closed.

## Method and controls

- The workload is the compiler's own program, 497 modules, entry
  `compiler/driver/medaka_cli.mdk`, at the candidate commit, with one module added that
  `tools/fmt` imports. The stores are private and start empty.
  [hf_round2.sh.txt](hf_round2.sh.txt): the program without the added module is emitted
  into the stores; the module is added; over one copy of the stores the program is
  emitted with `MEDAKA_HEADS_FIRST=0` (arm A) and over another copy without it (arm B).
  One lowering process, `perf stat -e instructions:u,task-clock` over the emitter
  process. [hf.sh.txt](hf.sh.txt) is one emission. Both arms are the candidate compiler:
  arm A is what it does with the switch off, which is the forecast of the report before
  this one plus the carried rows.
- A and B are compared file by file: every file B added to the unit store against the
  file of the same name A added, the entry's IR on standard output, the manifest, and
  standard error without the `[stage]` lines.
- Test probes: [ab3.sh.txt](ab3.sh.txt), seven test files of the compiler, three runs
  each of three arms interleaved after two warming runs: `MEDAKA_UNIT_HEADS=0` (every
  module whole), `MEDAKA_HEADS_FIRST=0` (the forecast alone) and the default. The figure
  is the whole `medaka test` run with its children, the mean of three.
- The box is shared and had a load of 6 to 9 during the runs. Instruction counts repeat
  to 0.3 G; CPU-seconds and wall time move with the load.
- The scripts name machine-local scratch paths.

## Results

| Workload | Metric | Before | After | Change |
|---|---|---:|---:|---:|
| whole emission, one module added | G instructions | 46.8 | 27.8 | -41% |
| the same | CPU-seconds | 14.7 | 8.4 | |
| the same | wall s | 14.0 | 7.7 | |
| modules typechecked | count | 10 | 10 | |
| modules read as their heads | count | 0 | 484 of 497 | |
| files of the unit store that differ between A and B | count | | 0 of 77 | |
| lines of standard error that differ | count | | 0 | |

Test runs, G instructions (whole / forecast alone / heads):

| Test file | whole | forecast alone | heads | heads against whole |
|---|---:|---:|---:|---:|
| `backend/llvm_emit_test` | 28.29 | 27.43 | 23.65 | -16% |
| `frontend/resolve_test` | 35.48 | 34.45 | 31.05 | -12% |
| `ir/core_ir_lower_test` | 28.35 | 27.52 | 23.52 | -17% |
| `support/ordmap_test` | 3.74 | 3.69 | 3.36 | -10% |
| `support/util_test` | 10.44 | 10.39 | 9.73 | -7% |
| `types/tc_infer_test` | 41.42 | 40.35 | 35.36 | -15% |
| `types/tc_unify_test` | 29.39 | 28.76 | 25.96 | -12% |

Every run passed every test in every arm. [ab.tsv](ab.tsv) holds the runs: file, arm,
run, exit status, G instructions, CPU-seconds, seconds in the emitter, verdict.


Where the heads arm spends its samples (`perf record --call-graph dwarf`, inclusive,
taken before the files carried their rows; the emitter is 64.5% of all samples): lowering the ten units 16.6, the loader 12.2, the typecheck drive
11.9, resolve 7.6, seeding from the store 5.6, `heldKey` 4.6, the private mangle 4.0,
writing the store 2.1; the collector's marking is 15% of all samples.

## Evidence and validation

- `test/build_cmd_test.mdk`: "an emission that reads the heads of the modules the store
  holds leaves what one that reads every body leaves" (a small program with a guard
  warning in a module read as its heads; entry IR, manifest, unit files, diagnostics),
  "a module read as its heads that the module store does not serve starts the emission
  again" (the store loses a facts file), "a stored module that comes to share a C symbol
  is read whole, and its refusal is reported", and "a probe the builder emits is forecast
  from the record its tree was handed".
- `compiler/driver/module_store_test.mdk`: "two stored modules that bind one C symbol at
  two signatures are refused by a check together". On `main` that check exits 0 with the
  store and 1 without.
- `compiler/types/serve_policy_test.mdk`: a recording tree drive serves a tree-less
  interface for a module handed on as its heads, without its binder rows.
- A non-author review (two rounds, a separate worktree and private stores) compared the
  two arms and an emission over fresh stores for programs with impls, newtypes, aliases,
  re-exports, constrained constants and mutual recursion; for the four raw-tree warnings
  and the `match` warning; for type and resolve errors in the changed module; for body
  and signature edits; for stores damaged between emissions; and for a tree copied to
  another path. The first round found the C-symbol
  refusal above; the second, on the fix, found no difference, and also covered a removed
  module, a changed entry, seven changed modules, a test sibling over a handed record,
  two programs sharing the stores, fifteen kinds of store damage with the unit stores
  compared, and `medaka test` of three compiler test files with the switch on and off.
- `make check-self`, `test/typecheck_compiler_source.sh`, `test/arch_ratchet.sh`,
  `test/arch_boundaries_test.mdk`, the lint baseline, every `compiler/types/*_test.mdk`
  (94 files), `test/build_cmd_test.mdk`, and the store, diagnostics, interface-file and
  test-verb tests pass on the candidate.

## Limits and follow-up

- Only an emission under a module store with `MEDAKA_STORE_CUTOFF=1` reads heads: a
  build of units by `make medaka` outside CI, and the probes its tests build. CI builds
  whole and `medaka build` of a user's program sets no such store.
- The first whole emission by a new builder fills the module store and reads no heads.
- The source of a module read as its heads is still read and its saved syntax decoded
  whole (the loader is 12% of what is left), and the forecast is made after the load.
- A program in which two modules bind one C symbol reads those modules, and every
  module that imports one of them, whole.
