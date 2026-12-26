# What an import costs its importer

**Status:** CLOSED RECORD.
**Date:** 2026-12-25
**Outcome:** measurement, and the first step of the design (below). It is the evidence for
[`docs/design/IMPORT-COST-DESIGN.md`](../../../docs/design/IMPORT-COST-DESIGN.md).
**Sources:** `f647f53f02` (`main`), built with `make medaka` (units). The first step is
measured at `622ace2b6` against the same commit with the change.
**Related work:** MedakaLang/medaka#4792 (the loader serves every stdlib module from its
interface file), MedakaLang/medaka#2563 (identity-key every cross-module namespace),
MedakaLang/medaka#5253 (EPIC: a name is resolved once).

## Conclusion

An import still brings in the whole module, in three stages.

1. The loader decodes the saved syntax tree and the whole fact section of every library
   module a program imports, and of what those import. A script that imports four
   stdlib modules and uses none takes 355 M instructions to check, against 89 M with no
   import; its own module is 10 M of that.
2. Resolve and the typechecker each build, in every importer, one entry for each export
   of a module imported under an alias, a derived qualifier or a wildcard. The cost is
   linear in importers × exports: 53,000 instructions for each pair under an alias,
   70,000 under a wildcard, 3,300 under a member list.
3. Every module builds its tables of the prelude again: 2.5 M instructions a module
   around the inference of a module that has one four-line function.

On the compiler's own check the tables of (2) and (3) are about 7 G of the 44.8 G spent
outside the collector (16%). That is an upper bound on what removing them can save
there, not a result.

## Method and controls

All runs: `check`, `MEDAKA_NO_CHECK_STORE=1`, `GC_MARKERS=1`; `run` also with
`MEDAKA_NO_RUN_CACHE=1`. Instructions are `perf stat -e instructions:u` of the whole
process. The box is shared (load 10 to 16 during these runs), so wall times are medians
of nine fresh processes and instruction counts carry the comparisons.

- **Generated programs.** [`gen.py`](gen.py) `DIR K N FORM` writes a module `big` of `K`
  exported functions and `K/10` exported types with an impl each, `N` modules that each
  import `big` in the given form and call one function of it, and a `main` importing
  all `N`. [`run.sh.txt`](run.sh.txt) generates and measures one row. The `bare` form writes
  `import big` and a use of `Big.f1`, which binds the derived qualifier.
- **Script.** `test/stage_count_fixtures/startup4.mdk` and the same file without its
  four imports.
- **Attribution.** Callgrind, with the collector's instructions left out:
  `valgrind --tool=callgrind --toggle-collect=GC_collect_or_expand --collect-atstart=yes`.
  Without those flags a collection is billed to the function that was allocating when
  it began, and with a dozen collections in a run that puts gigabytes of instructions
  on arbitrary functions: `rejectCyclicAliases` read 2.45 G with the collector in and
  0.57 G with it out. `--toggle-collect` alone turns counting off at the start, so
  `--collect-atstart=yes` has to follow it. [`incl.py`](incl.py) reads inclusive costs
  from `callgrind_annotate --inclusive=yes`, and [`callees.py`](callees.py) the direct
  callees of a function from the raw file; both undo the hex in generated symbol names.
  The script's two profiles count the same instructions with the collector in and out
  (517.7 M and 112.1 M), so no collection falls inside them. SHA-256 takes a software
  path under valgrind (170 M instructions in the four-import run against about 7 M
  natively), which is why those totals are above the 355 M and 89 M of `perf stat`; the
  figures below are of functions that do no hashing.

## Results

**Generated programs, `check`:**

| K exports | N importers | form | instructions | peak RSS |
|---:|---:|---|---:|---:|
| 100, 2,000 or 8,000 | 0 | | 0.09 G | 36 MB |
| 100 | 200 | `import big.{f1}` | 1.00 G | 198 MB |
| 2,000 | 200 | `import big.{f1}` | 2.15 G | 170 MB |
| 8,000 | 200 | `import big.{f1}` | 6.21 G | 546 MB |
| 100 | 200 | `import big as B` | 1.70 G | 157 MB |
| 2,000 | 200 | `import big as B` | 20.07 G | 522 MB |
| 8,000 | 50 | `import big as B` | 24.85 G | 766 MB |
| 8,000 | 200 | `import big as B` | 84.94 G | 1,580 MB |
| 8,000 | 200 | `import big`, `Big.f1` | 85.07 G | 1,554 MB |
| 8,000 | 200 | `import big.*` | 114.71 G | 3,172 MB |

**Per importer of a 2,000-export module under an alias** (20 importers, 2.91 G outside
the collector):

| function | instructions for each importer |
|---|---:|
| `moduleSeedFor` (`types/typecheck.mdk`) | 30.2 M |
| `aliasConstraintEntries` (`types/tc_scope.mdk`) | 14.7 M |
| `foldImports` (`frontend/resolve.mdk`) | 9.5 M |
| `spaceRow` (`frontend/name_scope.mdk`) | 8.8 M |
| `importNamesIn` (`frontend/resolve.mdk`) | 4.1 M |
| `importedCtorDeclsStep` (`frontend/resolve.mdk`) | 3.6 M |
| `extendVars` (`types/tc_env.mdk`) | 2.6 M |

**Two hundred four-line modules** (0.93 G outside the collector, 4.6 M a module):
`checkBodyImpl` 2.65 M a module, of which the binding groups 0.13 M,
`ifaceMethodSchemeRows` 0.83 M, `extendVars` 0.60 M, `annotateImportedMethodRows`
0.28 M, `beginModuleMarking` 0.23 M.

**Script:**

| | no import | `fs`, `regex`, `json`, `map` |
|---|---:|---:|
| `check`, instructions | 88.8 M | 355.1 M |
| `check`, wall | 52.5 ms | 155.5 ms |
| `run`, instructions | 236.9 M | 627.3 M |
| `run`, wall | 93.2 ms | 260.3 ms |
| `check` of `import map as M` and three calls | | 180.2 M, 85.8 ms |

The four imports load sixteen library modules: 1.43 MB of saved syntax and 0.73 MB of
interfaces. Of the four-import check: `decodeDecls` 115.7 M (expressions 79.1 M),
decoding the fact sections about 50 M, `stampGraphDecls` 19.3 M (3.0 M with no import),
`graphPreamble` 34.1 M (13.8 M), resolve 17.1 M (0), the script's own module 9.6 M.

**The compiler's own check** (`check compiler/driver/medaka_cli.mdk`, 435 modules):
54.07 G, of which the collector 9.25 G. Of the other 44.82 G:

| | share | a module |
|---|---:|---:|
| `checkBodyImpl` | 58.7% | 60.5 M |
| its binding groups (`processSCCs`) | 33.0% | 34.0 M |
| `checkCallObligationsU` | 4.9% | 5.0 M |
| parsing | 12.3% | 12.7 M |
| resolve | 8.3% | 8.5 M |
| `moduleSeedFor` | 1.76% | 1.82 M |
| `beginModuleMarking` | 1.27% | 1.31 M |
| `rejectCyclicAliases` | 1.26% | 1.30 M |
| `aliasConstraintEntries` | 1.19% | 1.23 M |
| `annotateImportedMethodRows` | 1.13% | 1.17 M |
| `ifaceMethodSchemeRows` | 1.00% | 1.03 M |
| `registerAllData`, `registerAllDataScoped` | 1.59% | 1.64 M |
| `omFromNames` called from `checkBodyImpl` | 0.93% | 0.96 M |
| `extendVars` | 0.87% | 0.89 M |
| `aliasQualifiedMethodEntries` | 0.62% | 0.64 M |
| `spaceRow` | 1.28% | 1.32 M |
| `foldImports` | 0.58% | 0.60 M |
| `indexOwners` | 0.54% | 0.55 M |
| `importedCtorDeclsStep` | 0.48% | 0.49 M |

**The first step** (`aliasConstraintEntries` indexes the obligation list once for a
program that has an alias, where `graphAliasEntry` filtered the whole list for each
export). Instructions of `check`, the two builds alternating, by the same builder:

| workload | before | after | change |
|---|---:|---:|---:|
| 20 importers of a 2,000-export module under an alias | 3.156 G (three runs, 3.1552 to 3.1556) | 2.825 G (five runs, 2.8243 to 2.8249) | -10.5% |
| the compiler's own check | 53.277 G, 53.274 G | 53.015 G, 53.015 G | -0.49% |

The compiler's own check gains half of the function's 1.19%: the index is built again
by each module that has an alias, from a list that grows with the graph.

**An experiment for the loader step, not for merge**
([`bodies-skipped.patch.txt`](bodies-skipped.patch.txt)): the reader of a library
module's saved syntax skips the body of each function definition and impl method and
puts a name no scope binds in its place. Same commit, caches off:

| | bodies read | bodies skipped |
|---|---:|---:|
| `check` of the four-import script | 361.4 M, 109 ms | 316.3 M, 95 ms |
| `run` of it (VM) | 637.0 M, 211 ms | 535.6 M, 155 ms |
| `check`, `run` of a script calling `map` and `string` | 368.8 M, 647.4 M | 323.4 M, 546.0 M; same output |
| `run --engine eval` of that script | prints its output | `unbound variable` at the placeholder |

So `check` and the VM's `run` read no library body, and the evaluator does. `decodeDecls`
falls from 115.7 M to 73.7 M, of which 33.9 M is now the scan that finds where each
skipped body ends, which an offset in the file removes, and 14.8 M the bodies the patch
does not skip (tests, properties, defaults, `let` groups).

**`run` on the VM**, collector excluded, digest included at its software cost (so the
totals are 290 M and 833 M where `perf stat` gives 237 M and 637 M):

| | no import | four imports |
|---|---:|---:|
| `vmLinkVerdict` (`decodeInterfaceWithDigest` of the package) | 70.5 M | 70.7 M |
| `takeShippedPrelude` (`loadPreludeElab` 52.6 M) | 67.7 M | 67.7 M |
| `renderSExp` | 24.6 M | 24.6 M |
| `savedSyntax` (`decodeDecls` 118.7 M) | 0 | 232.1 M |
| `seedCheckedLibraries` | 0 | 102.9 M |
| `desugarIn` | 0 | 43.8 M |
| `mangleUnitsEvFor` | 5.3 M | 44.3 M |
| `stampGraphDecls` | 3.1 M | 34.4 M |
| `lowerUserOnly` | 28.1 M | 76.1 M |

**Who reads a library body**, by reading the drivers at `622ace2b6` (a survey, not a
measurement): `check` hands a served module on as `declHeads` of its decoded tree and
no pass reads its bodies; `run` on the VM uses no heads, and its target gate
(`builtinRefusals`, `compiler/tools/target_check.mdk`) reads the references of every
module's bodies, so the experiment's equal output does not show that skipping bodies is
safe for `run`; `run --engine eval`, `test` and `build` elaborate or lower library
bodies and count their binders to admit saved trees.

## Evidence and validation

The generator and the three readers are beside this report. The raw callgrind files are
machine-local scratch and are not kept. Each generated program checked with exit 0.
The first step returns the rows it returned: a test of two rows under one key and a
row under another passes on both builds (`compiler/types/tc_module_test.mdk`).

## Limits and follow-up

- The 16% is the cost of the functions named, not a measured saving: some of that work
  is needed in another form.
- The collector's share of each function is not attributed. The tables these functions
  build are live for the module's check, so their share of marking is probably above
  their share of instructions; the peak memory column is the only evidence here.
- CPU seconds for the three largest generated rows were taken while kernel probes were
  attached to the binary and are left out.
- The design and its order of work are in `docs/design/IMPORT-COST-DESIGN.md`.
