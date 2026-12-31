# eval/ — the tree-walking interpreter and its 64-bit integer halves

**Status:** CURRENT — re-derived from source when `eval.mdk` was split into its parts, 2026-12-30. When it drifts, re-derive; do not patch.

## What this directory is
The tree evaluator runs `medaka run --engine eval`, the interactive REPL and
the reference programs for the Core IR equivalence checks. Plain `medaka run`
executes bytecode in [the VM](../../runtime/vm/README.md). By A1 it sits beside `ir/` above `types/`: it reads the desugared, elaborated program and
runs it. The interpreter is itself a Medaka program, so its `Int` is 63 bits wide.

## Parts
In dependency order: a module imports only modules above it.

| Module | Owns | Entry points |
|---|---|---|
| `u64_halves.mdk` | `U64` and `I64` arithmetic as two 32-bit `Int` halves, so no intermediate exceeds 2^62; total and bit-for-bit equal to the native operations | `add`, `mul`, `compareU64` |
| `value.mdk` | What an expression evaluates to, and the environment and frames a closure carries; one recursive type | `Value`, `EvalEnv`, `EnvFrame`, `force` |
| `constructors.mdk` | The value each constructor builds, the type that owns it, the order of its named fields | `collectCtors`, `ctorToTypeRef` |
| `render.mdk` | A value as text | `ppValue`, `renderValue` |
| `marshal.mdk` | Between a host value and a `Value`, and the curried forms that make a host function a primitive | `prim1` … `prim5`, `resultToValue` |
| `abort.mdk` | Ending a program early: the position and file an error names, its text or JSON, `panic` and `exit`. The only importer of `driver/` here | `runtimePanic`, `currentEvalLoc`, `currentEvalFile` |
| `env.mdk` | Reading a name, a lexical address or a method through the frames; adding frames and cells | `lookupEnv`, `lookupMethod`, `pushFrame`, `indexedFrame` |
| `compare.mdk` | Structural equality and ordering | `valueEq`, `valueCompare` |
| `patterns.mdk` | Matching a value against a pattern | `matchPat` |
| `records.mdk` | Building, reading and updating named fields | `recordCreateValue`, `evalField`, `evalRecordUpdate`, `evalVariantUpdate` |
| `operators.mdk` | Operators and ranges on operands already evaluated | `evalArithAt`, `evalUnopAt`, `evalRange` |
| `clauses.mdk` | A function's clauses as closures, one for each candidate of an or-pattern | `SitedClause`, `clauseClosure` |
| `dispatch.mdk` | Choosing among the impls a method name holds: by an argument's tag, a route's key or an interface | `filterByTag`, `narrowMethod`, `narrowToIface` |
| `dict_params.mdk` | How many dictionaries an impl's method takes before its own arguments | `installDispatchTables`, `lookupMethodReqCountOpt` |
| `dicts.mdk` | The dictionary a route denotes and the method it selects | `dictOfRoute`, `methodAtNarrow` |
| `expr.mdk` | The evaluator proper: application and evaluation, one cycle | `eval`, `apply`, `applyMethodDicts` |
| `impls.mdk` | The entries impls and inherited defaults install, and the positions a method may dispatch at | `declImplEntries`, `coalesceImpls` |
| `top_groups.mdk` | A module's top-level functions and values: grouped, installed, initialised in order | `installGroups`, `initScope` |
| `module_frames.mdk` | The cells a module's imports bind, its export surface, and the prelude's names under both | `importFrameOf`, `moduleExports`, `moduleGlobalFrames` |
| `output.mdk` | The captured standard output, and standard error | `appendOutput`, `readOutput` |
| `splitmix.mdk` | The SplitMix64 step the random and the hash externs share | `u64Mix`, `u64Finalize` |
| `performed_log.mdk` | The log `MEDAKA_PERFORMED_LOG` names, and the marks of the evaluator's own calls in it | `markPerformed` |
| `random_externs.mdk` | The random externs and their two streams, the oracle's and the program's | `rngU64Ref`, `runRngRef`, `seedRunRng` |
| `hash_externs.mdk`, `number_externs.mdk`, `text_externs.mdk`, `array_externs.mdk` | Externs that touch only values | the `p*` functions |
| `host_externs.mdk` | Clock, arguments, environment, terminal, standard input, entropy | the `p*` functions, `progArgsRef` |
| `file_place.mdk` | Where a path lies among directories held open, read from the disk step by step | `judge`, `spelt` |
| `canonical_path.mdk` | A path's canonical form, and whether a grant's elements admit it; in step with `mdk_confine` in the runtime | `canonPath`, `formAdmits` |
| `confine.mdk` | The bounds in force, and the forms that hold an extern to its call's grant and to them | `granted1` … `granted3`, `scopedFileBound`, `confineFileBounds` |
| `file_streams.mdk`, `file_externs.mdk` | The externs over an open file, and those over a path | the `p*` functions |
| `externs.mdk` | The tables a driver installs: the oracle's, a running program's, and what `medaka test` and the REPL allow of it | `externBindings`, `ioExternBindings`, `testCapableExterns` |
| `eval.mdk` | The drivers: a program's environment, its initialisers, then `main`, the output or the root environment | `evalModulesWith`, `evalModulesOutputRunFacts`, `evalModulesRootEnvFacts` |

Three things are kept whole. `expr.mdk`'s functions call one another, and a primitive reaches
them by the callback `marshal.mdk`'s forms give it, not by a global hook. The rules of a file
check are in `file_place.mdk`, `canonical_path.mdk` and `confine.mdk`, and an extern that names
a path is listed in `externs.mdk` under a `granted*` form. `ir/core_ir_eval.mdk` evaluates Core
IR with the same values, dispatch and frames, and imports them from here.

## Laws that bind it
- **A1** — `eval` may depend on `frontend`, `types` and a shared data module. Today `abort.mdk` imports three modules of `driver/`, to report an error as `medaka check --json` does (the `eval -> driver` edges), and `ir/` and `backend/` import `eval`.
- **A2** — a stage's output is a value; the interpreter's result is a rendered `Value`, not a mutated global.
- **A3** — module-level `Ref`s hold a program's tables (constructors, dictionary counts, extern names) and its streams, output and depth; `test/arch_goldens/cells.golden` counts them by module.
- **A7** — `evalModulesWith` here and `cevalModules` in `ir/core_ir_eval.mdk` are parallel drivers; a fix lands in both.

## Boundaries and checks
- `test/arch_boundaries_test.mdk` and `test/arch_goldens/layering.golden`: the layering edge count, which includes the `eval` edges.
- `test/arch_goldens/cells.golden`: module-level cells per module.
- `test/diff_compiler_eval_test.mdk`: the engine's rows, including the `eval_modules_fixtures` regressions for loader-only dispatch bugs.
- `test/diff_compiler_selfproc.sh`: LEG A re-runs the compiler's own modules through the interpreter; `test/selfproc_goldens/legA/eval.<module>.golden` moves with a top-level change to that module.

## Where the design lives
- `compiler/RUNTIME-DESIGN.md`, `compiler/EMITTER-GAPS.md`.
- `docs/design/INTEGER-TYPES-DESIGN.md` section 6.2 for the halves.
- `ARCHITECTURE.md` section 3: the destination is a consumer of `CheckedProgram` that stays the pure oracle (#1122).

## Traps
- `[T-EVAL-LOCKSTEP]` — fix `evalModulesWith` and `ir/core_ir_eval.mdk`'s `cevalModules` together; cross-module tables key per module, never by bare name.
- `[T-DISPATCH-LOADER]` — a dispatch bug that shows only via the loader is usually the eval driver.
- `[T-PRELUDE-DICT]` — untyped eval is first-impl-wins; `pure` needs types.
- `[T-LEGA-GOLDEN]` — a top-level binding change here moves that module's golden under `legA/`.
