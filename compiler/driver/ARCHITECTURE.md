# driver/ — the `medaka` CLI, the module loader, diagnostics and `build`

**Status:** CURRENT — re-derived from source at `ffd3bdb65897da35db70d06dbb5df3df35d884d7` on 2026-10-15. When it drifts, re-derive; do not patch.

## What this directory is
The top of the stack (A1: `driver`, `tools` and `entries` sit above every layer and nothing below imports
them). It turns argv and a root file into a dependency-ordered module list, runs the pipeline of
`ARCHITECTURE.md` section 1, and prints the result. Verb logic that is larger than dispatch lives in
`tools/`; this directory keeps the dispatcher, the loader, the diagnostic pipeline and the native build.

## Parts
| Module | Owns | Entry points |
|---|---|---|
| `cli_diagnostics.mdk` | Loads the prelude for a verb and reports its freshness, ends a verb with a message or an exit code, flushes the notices those exits owe, and collects located project diagnostics | `loadCheckPrelude`, `takeShippedPrelude`, `dieMsg`, `locatedProjectDiags` |
| `cli_args.mdk` | The flag floor every verb shares: argv read by the verb's `ArgSpec`, or the rejection printed and the process ended | `requireArgs` |
| `staleness_guard.mdk` | Whether this binary was built from the compiler and library sources it would serve, and what it says when it was not | `buildSources`, `checkSourceStaleness` |
| `medaka_cli.mdk` | The native `medaka` dispatcher: one arm per verb, each calling the verb's module in `tools/` (`<name>_verb.mdk` or `<name>_cmd.mdk`), and the start of the three verbs that serve until end of input (`repl`, `lsp`, `mcp`); installs the stage-count dump | `main` |
| `loader.mdk` | The module walk: an entry's imports followed to the files they read, topological order, cycle detection, and one function per kind of load | `loadProgram`, `loadProgramFilesE`, `loadProgramFilesLocatedCachedSourcesJudgedE` |
| `entry_file.mdk` | The entry of a load: the entries that are no file, their text, and the file an entry path names under the roots | `entryFileOf`, `stdinEntry`, `textEntry` |
| `source_read.mdk` | The text of a source file, read for a load, a verb's target, or a file a verb writes back | `readSourceE`, `readTargetE` |
| `search_roots.mdk` | The project a file belongs to, and the roots its imports resolve against | `findProjectRoot`, `targetSearchRoots`, `deriveProject` |
| `project_manifest.mdk` | What the `medaka.toml` at a project's root says to a verb: its dependencies as pairs, and its `allow-internal`, `site-root` and `[lint] internal` keys | `readDeps`, `manifestAllowsInternal` |
| `module_path.mdk` | How a module id and a file's path spell each other below a root | `moduleIdOfPath`, `fileOfModuleId` |
| `module_mint.mdk` | The `ModuleId` minted for a file, from its realpath and the scope of the load | `mintImported`, `mintEntry`, `canonicalPathId` |
| `import_edges.mdk` | The imports of one module as the walk follows them, and their rewrite to the keys of the modules they read | `ImportEdge`, `importEdges`, `rewriteDecls` |
| `import_spelling.mdk` | The file an import reads, and the import that reaches a file, for a caller outside a load | `moduleFileOf`, `importSpellingOf` |
| `parse_memo.mdk` | The memo of parsed sources a session keeps, narrowed to the latest graph | `parseCachedWith`, `retainParsed` |
| `load_records.mdk` | `LoadedDecls`, the module a load hands on, and the one cell of what the latest loads recorded: each file's text, each module's file, home and name | `LoadedDecls`, `loadedSourceOf`, `settleLoad` |
| `load_error.mdk` | Why a load failed, as a value, its text and the diagnostic it stands for | `LoadError`, `loadErrorMessage`, `loadErrorSite` |
| `load_graph.mdk` | The package graph of a load judged from its entry | `judgeGraphOfTyped`, `packageFaultsOf` |
| `import_faults.mdk` | The faults the walk raises at an import, and what their words read from the disk | `missingImport`, `testImportViolation` |
| `import_fault_text.mdk` | The words of those faults, a pure function of the fault and its notes | `importErrorText` |
| `missing_module.mdk` | What to say of an import that names no module: the module it likely means, and the modules there are | `missingModuleHelp` |
| `package_faults.mdk` | What the words of a load's package faults read from the disk | `packageNotes` |
| `package_fault_text.mdk` | The words of a package fault, a pure function of the fault and its notes | `packageErrorText` |
| `package_names.mdk` | A package's directory and name, and why a name is no key a manifest may declare it under | `packageNameIn`, `whyNotKey` |
| `override_notes.mdk` | The requirements the root manifest replaced, as the notes every surface prints | `overrideNotesOf` |
| `module_trust.mdk` | Which modules may name an internal extern, and which the stdlib owns, by file and never by name | `projectTrust`, `heldTrust`, `stdlibOwnership` |
| `test_siblings.mdk` | Which module a `*_test.mdk` file tests | `siblingSubjectId`, `siblingPairsOf` |
| `package_graph.mdk` | The packages of one load: the one interpreter of `[dependencies]`, over the lines `support.manifest` reads (a path or a `git+<url>#<commit>` source, whose directory is its cache entry), which root each dependency name means, what each package may import, the requirements the root manifest replaced, every manifest fault as data (no message text), the walk from a directory up to its project's `medaka.toml` (through `..` when the directory is relative), and the one writer of a `[dependencies]` line, beside the interpreter whose section rule it follows | `packageGraphOf`, `contextOf`, `resolveImport`, `gitCacheEntry`, `packageCacheRoot`, `findManifestDir`, `setDependencyLine` |
| `link_libraries.mdk` | The foreign libraries one native link carries: every package of the build's graph contributes the names of its `[foreign-libraries]` lines, the root manifest alone gives search directories, and a dependency's unsearched directory draws a note; a value that cannot name a directory is a fault naming its manifest | `linkPlanOf` |
| `region_placement.mdk` | A program's region placement, the file `<entry>.regions.toml` that `medaka regions` writes: its layout, what a build hands its emitter as `MEDAKA_REGION_FUNCTIONS` from it, a flag or the environment, and the names in it that are no function of the program | `readPlacement`, `renderPlacement`, `regionFunctionsFor`, `unknownSites` |
| `diagnostics.mdk` | The accumulating error pipeline: every stage runs without exit-on-first-error and returns a structured `Diag` list with optional spans, plus hints and fixes. `frontEnd` runs a loaded program's raw-tree passes and its one typecheck drive, which the verb supplies (`check`: `checkFrontDrive`; `run`, `check-policy` and `build`'s emitter child: their elaboration; the LSP and `check --json`: `checkReportOf`), and returns the diagnostics in rendered order with the drive's report. Its `FrontPolicy` says how a graph is resolved and what a rejection drives: `NeverDriveRejected` (`check`, `run`, `check-policy`), `DriveUnblocked` (the LSP and the `--json` faces: per-module resolve through the pass caches, and a check drive of the modules a rejection does not block), `DriveUnblockedOf` (`medaka test`'s graph arm: the same verdict and drives over a graph its caller already resolved, with no pass cache), `ResolvedByGate` (the emitter child: it drives the value its gate, or its own one resolve, produced, and resolves nothing again; an ungated child refuses a program that resolve rejected) | `mkDiag`, `diagOfResError`, `frontEnd` |
| `diagnostic_value.mdk` | The `Diag` every stage reports: severity, code or lint rule, message, span, help, fix and the other places of the mistake; and `FileDiags`, the diagnostics of one file with its path and text | `Diag`, `FileDiags`, `mkDiag`, `diagIsError`, `anyErrorIn` |
| `stage_diags.mdk` | Each front-end stage's own finding as a `Diag`: a resolve error, a type error or warning, a derive or guard finding, a replaced requirement | `diagOfResError`, `diagOfTypeError`, `diagOfTypeWarning` |
| `stdlib_exports.mdk` | Which stdlib modules export a name a program left unbound, for the "did you forget to import" hint | `hintResErrors`, `stdlibExportsReader`, `noStdlibExports` |
| `pass_cache.mdk` | The per-module resolve verdicts and raw-tree diagnostics one keyed analysis leaves for the next | `servedPass`, `clearProjectPassEntries` |
| `diag_text.mdk` | A diagnostic as the command line prints it: header, source line with caret, help | `ppDiagCliSrc`, `ppDiagCliLines`, `ppDiagBuckets` |
| `diag_json.mdk` | Diagnostics as JSON, up to the `{"files":[…]}` envelope | `cjDiagnostic`, `cjFileEntry`, `cjAllToJson` |
| `diag_report.mdk` | What a project's report shows of its files' diagnostics: their sources, the warnings a reader can act on, the paths they are reported by | `projectWarnings`, `renderFileErrors`, `emitGateDiags` |
| `run_envelope.mdk` | The notices a run under `--json` stages, and the one writer of its envelope | `flushRunEnvelope`, `pendingStaleNotice` |
| `main_shape.mdk` | Whether a program's `main` is one a verb can run | `mainShapeWarnings`, `mainEntryError` |
| `symbol_diags.mdk` | An emitter's physical-symbol defects as diagnostics | `renderSymbolDefects` |
| `check_json.mdk` | `check` as a JSON report, from a file or a text, for `check --json` and the MCP server | `checkJsonFileParts`, `checkJsonText` |
| `emit_child.mdk` | What the process that starts an emitter tells it (the files a scratch build stands for, that its warnings are printed) and the exit code that answers it | `siblingPairsAt`, `standInRows`, `emitDiagExitCode` |
| `parse_failures.mdk` | The syntax errors of a source that does not parse, one for each declaration at fault, counted past those it lists; and what of the source did parse, with its lines | `parseFailureDiags`, `salvage` |
| `check_plan.mdk` | What a `check` of one program settles after its load: the modules handed on as their heads, those served from files or from the check store, and what the store keeps once the front end has run | `librariesPlan`, `storePlan`, `planFront` |
| `errors_beside.mdk` | Which name and type errors of the declarations that parse are reported in a file where another does not: only those that repairing the syntax cannot take away. Every verb that refuses such a file goes through it; the check itself is its parameter, over a text with the broken lines made empty | `errorsBeside` |
| `judge_text.mdk` | That check for a verb with no session or store of its own | `judgeText` |
| `source_stamp.mdk` | The source fingerprint the staleness guard compares with the binary's, reused from `<root>/.medaka/source-stamp` while no source file's path, size or modification time has changed | `sourceFingerprint` |
| `build_cmd.mdk` | `medaka build`: judges the output path, then runs a native build's steps in order (libraries judged, emitter child, link), and the native entry a test engine's probe is built through | `runBuild`, `runBuildNativeRoots` |
| `build_request.mdk` | What a build is asked for: its target, the files and programs it touches, its switches | `BuildPaths`, `BuildOptions`, `probeBuildOptions` |
| `build_report.mdk` | What a build says it did: one human line, and beside it, as data, everything else it learned | `BuildReport`, `ppBuildReport` |
| `install_root.mdk` | Where this medaka is installed, from its environment or its own executable's directory | `installedRoot`, `installedStdlib` |
| `prelude_sources.mdk` | The installed `runtime.mdk` and `core.mdk`, read and checked for a verb that needs them | `readPreludeSources` |
| `scratch_dir.mdk` | A build's private scratch directory: where it is made, how it is removed, the sweep of the ones a killed build left | `makeTempDir`, `cleanupTempDir`, `sweepStaleTempDirs` |
| `scratch_project.mdk` | The scratch project a native test probe is compiled in: its manifest and the shim package it reaches the stdlib through | `scratchProbeManifest` |
| `builder_probe.mdk` | The builder of a development tree, and whether it emits a program of that tree | `builderProbe`, `builderOf` |
| `link_inputs.mdk` | The packages and foreign libraries of a build, judged before its emitter runs | `linkInputsOf`, `linkedLibraries` |
| `emitter_call.mdk` | Runs the emitter child: the environment it is handed, and what its two streams hold | `runEmitterFor` |
| `native_abi.mdk` | Whether emitted IR and a tree's runtime header are of the native runtime ABI this compiler links | `nativeIrMatchesAbi` |
| `clang_flags.mdk` | The C compiler of a native build and the flags its version and the platform call for | `buildCc`, `detectLto`, `resolveProfile` |
| `find_libgc.mdk` | Boehm GC for a link: its compile flags and its libraries, static where it can be | `detectGC` |
| `runtime_object.mdk` | The C runtime as an object: the cache every native link reads, and `--emit-rt-obj` | `cachedRtObj`, `emitRtObj` |
| `prelude_object.mdk` | The prelude as an object of its own: `--emit-prelude-obj`, and the variable that has a build link one | `preludeObjOf`, `emitPreludeObj` |
| `build_stamp.mdk` | The provenance a binary carries under `--stamp-build`, as an object to link | `provenanceObject` |
| `clang_link.mdk` | Links a native program: its IR and units, the C runtime, Boehm GC and the libraries | `clangLink` |
| `wasm_build.mdk` | `medaka build --target wasm`: the emitter's WAT assembled, validated and stripped, and the loaders an edge build writes beside it | `runBuildWasm`, `runBuildWasmRoots` |
| `build_output.mdk` | Puts what a build made at the path it was asked for: the refusals of a path a build must not take, and files placed whole | `outputPathFault`, `finishedAt`, `writeOutput` |
| `kept_ir.mdk` | The IR a build keeps beside its output | `effectiveKeepIr`, `keepIrOutcome` |
| `interface_files.mdk` | Which interface files a process reads for its stdlib modules, their verdicts and stale lines, and the caches they seed; where a module's own file lies, the key of its import closure now and its verdict against the file's header; the seed of the module cache from those files for `check` and a `run` whose drive serves the stdlib | `loadPreludeInterface`, `loadPreludeElab`, `preludeDeclsVerdict`, `staleLine`, `moduleFileKeys`, `moduleFileVerdicts`, `loadsStdlibModule` |
| `build_vm_runtime.mdk` | Native VM link inputs, archive fallback and atomic cache publication, keyed by compiler, flags and every VM source/header | `linkVmRuntime` |
| `vm_probe.mdk` | Internal typed scalar value probes: elaborate located source graphs with checked entry manifests and scalar result proofs, then compile, execute or write an Int object for runtime profiling | `compileVmInt`, `compileVmScalar`, `runVmSource`, `runVmModules`, `writeVmIntObject` |
| `main_autoprint.mdk` | Wraps the elaborated trees of a bare non-Unit value `main` in the prelude's own elaborated `println` under an unspellable name, applied with the drive's auto-print evidence; the `Async` main driver wrap; the async-main shape check | `executedTrees`, `executedFromReport`, `mainIsWrapped`, `shouldAutoPrintMain` |

## The served path
A stdlib module that `check`, `check --json` and MCP serve from a fresh `.mdki` is not re-read from source. `interface_files.mdk` seeds its name into `ServedLibraries` (the record lives in `types/serve_policy.mdk`), and `diagnostics.mdk` (`servedOrRawDiags`) takes its exports from resolve and replays its raw-tree diagnostics from the file's carried block rather than recomputing them. With no profile selected, `servedHeads`, reached through `servedHeadsUnlessProfile`, hands each served module on to desugar as its declaration heads (`frontend.decl_heads`); the entry module stays whole. A selected profile and `run --engine vm` get no heads, because a target gate reads bodies. The guard `serve_policy.refuseHeads` turns a headed module that the drive would check into an internal error, so heads are never checked as source.

## Laws that bind it
- **A1** — nothing below `driver/` imports it. The `eval -> driver` edges (`eval/abort.mdk` importing `diagnostics` and two more) are counted violations.
- **A5** — `diagnostics.mdk` is the accumulator: errors are data and nothing exits early.
- **A6** — `medaka_cli.mdk` is where the hooks record is to be installed once; `support/hooks.mdk` does not yet carry a record.
- **A7** — one load per process is the target (#4141); `loader.mdk` bumps `support.stage_count` so a repeated load shows as a count.

## Boundaries and checks
- `test/arch_boundaries_test.mdk` and `test/arch_goldens/layering.golden`: layering.
- `test/stage_counts_test.mdk` with `test/arch_goldens/stage_counts.golden`: how many times each stage ran per verb.
- `test/diff_compiler_cli_reject_floor_test.mdk`: flag rejection across the dispatcher.
- `compiler/driver/clang_flags_test.mdk` and `diagnostics_test.mdk`: module-local tests.

## Where the design lives
- `docs/ops/CLI-CONFORMANCE.md` for verb conventions; `compiler/BOOTSTRAP.md` for building.
- `TYPECHECK-CONTRACTS.md` section 5 and #4141 for the destination session (module graph, interface cache); #2732.
- `archive/design/COMPOSITE-MAIN-AUTOPRINT-DESIGN.md` for the auto-print wrap.

## Traps
- `[T-ERRORS-ACCUM]` — errors accumulate in `diagnostics.mdk`; no early exits.
- `[T-MAIN-ZERO-ARG]` — `main = …` is a value; `main () = …` is an error on `run` and `build`.
- `[D-BUILD-PIPE]` — `medaka build`'s exit code does not survive a pipe.
- `[B-STALENESS]` — every run compares the baked source fingerprint with disk.
