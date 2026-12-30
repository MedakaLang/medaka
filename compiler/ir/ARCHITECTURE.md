# ir/ — Core IR: types, lowering, serialization, DCE and the Core IR interpreter

**Status:** CURRENT — re-derived from source at e6ed1546a6ab399d084f40fb118c294fc36dfdef on 2026-10-15. When it drifts, re-derive; do not patch.

## What this directory is
The seam between front and back (`ARCHITECTURE.md` section 1), layer `ir` in A1: above `types/`,
below `backend/`. It consumes the elaborated AST (desugared, typed, dict-routed) and produces
the backend-neutral Core IR that both emitters and the equivalence oracle read. Also holds the
AST S-expression dump (`sexp.mdk`), kept here with the Core IR dumpers.

## Parts
| Module | Owns | Entry points |
|---|---|---|
| `core_ir.mdk` | The Core IR itself: a serializable, backend-neutral representation that lives above any ISA; its `DeclFacts` carry the rows of a library the program links instead of lowering, with their lookup tables and the library's trivial unfoldings | `CProgram`, `CExpr`, `LinkedRows`, `linkedRowsOf`, `withLinkedRows`, `Unfolding` |
| `core_specialize.mdk` | Bounded specialization of small recursive functions for closed dictionaries; preserves generic ABI and library bodies | `specializeDictionaries`, `specializeWith` |
| `core_ir_lower.mdk` | Elaborated AST to Core IR lowering; reads the typechecker's dispatch cells out into immutable nodes | `lowerProgramWithFacts`, `lowerProgramEmitWith`, `lowerProgramEmitLinked` |
| `lower_passes.mdk` | The Core passes a lowering runs after it has built the program, by the consumer it lowers for, and the facts they read | `PassCtx`, `interpPasses`, `emitPasses` |
| `call_modes.mdk` | How each application calls its head: the arity a head is defined at, the eta pass, the call mode and the tail flag | `definedArityOf`, `programArities`, `stampCallModes`, `markTailSites` |
| `match_tree.mdk` | The compilation of a match's arms into a decision tree | `compileArmsC`, `decisionOver` |
| `let_checks.mdk` | Which refutable `let`s keep the decision that tests them | `patCanMiss`, `refoldProgram` |
| `record_fields.mdk` | Record nodes in declared field order | `rewriteProgramRecPats` |
| `binder_stamps.mdk` | An id and a row for every Core binder | `stampBinders` |
| `trap_sites.mdk` | The source site of a `panic` or an index out of bounds, passed as an argument | `siteTrapCalls` |
| `instance_symbols.mdk` | The unique symbol tag of each impl entry | `stampImplSymbolsWith` |
| `method_facts.mdk` | Facts read off declarations: method arities and results, dictionary slot counts, constructor field types, foreign extern shapes | `methodResultFacts`, `ctorFieldTypeNames` |
| `let_group.mdk` | A `where` group as nested groups of functions or of values; a value read before it is bound goes through a reference cell. The reference cycles of a group's functions | `nestLetGroup`, `byCycle` |
| `occurrence_work.mdk` | Whether evaluating a method or constrained-function occurrence runs a body, which a pass asks before it moves or repeats one | `occurrenceWork`, `occurrenceRuns`, `isAtomicArg` |
| `core_opt_name_lambdas.mdk` | A function that a block's `let` binds, which reaches Core as nested lambdas, as the one-member local function group a `where` gives | `nameLocalLambdas` |
| `core_opt_static.mdk` | Which local values may be evaluated once for the run instead of once a call: functions, which a pass may move out, and constant data, which it marks where it stands | `isFunctionBind`, `isStaticData`, `markStaticData` |
| `core_ir_sexp.mdk` | Structural S-expression dump of the Core IR, the frozen serialization contract | `cprogramToSexp` |
| `core_ir_sexp_parse.mdk` | Round-trip deserializer for that format back into a `CProgram` | `parseCProgram` |
| `core_ir_eval.mdk` | Core IR interpreter that reuses the AST evaluator's runtime, diffed against it as the equivalence oracle | `cevalModules` |
| `dce.mdk` | Conservative dead-code elimination over declarations, before lowering; every impl body stays a root | `dceFilter` |
| `dispatch_reach.mdk` | Dispatch-rooted Core reachability of a closed program, for native, Wasm and VM; retains complete the instances reachable dictionary routes construct | `reachProgram` |
| `sexp.mdk` | Structural S-expression dump of the surface AST | `programToSexp` |

## Laws that bind it
- **A1** — ir sits above `types/`; today only `core_ir_eval.mdk` imports `eval.eval`, the one `ir -> eval` edge in `test/arch_goldens/layering.golden`, and it may only fall. The lowering's closure is pinned free of `eval` (`closure.ir.core_ir_lower.golden`): what it shares with the interpreter lives in `types/dispatch_keys.mdk` and `types/expr_loc.mdk`.
- **A4** — a fact two backends need (arity, field ordinal, dispatch target) is stamped here once and carried on the IR, then checked by `backend/core_validate.mdk`.
- **A2** — lowering reads cells out of the AST into values; Core IR itself holds no mutable cell.
- **A9** — the closure of `core_ir.mdk` is a committed golden.

## Boundaries and checks
- `test/arch_goldens/closure.ir.core_ir.golden` pins the import closure of `core_ir.mdk`.
- `test/arch_goldens/layering.golden` pins the layering-violation count; `cells.golden` and `twins.golden` pin neighbouring counts.
- `test/arch_boundaries_test.mdk` computes them; `test/arch_ratchet.sh` fails a rise unless a commit trailer names it.
- `test/stage_counts_test.mdk` pins per-stage work counts.
- `test/diff_compiler_core_ir_typed_modules.sh` diffs Core IR evaluation against the AST evaluator over the typed-modules corpus.

## Where the design lives
- `archive/design/STAGE2-DESIGN.md` for the IR's origin and its Axis discipline (history).
- `EMITTER-TARGET-ARCHITECTURE.md`, `EMITTER-ARCHITECTURE.md` and `EMITTER-GAPS.md` for what lowering must provide.
- `ARCHITECTURE-PLAYBOOK.md` for the Plan record and the fact ledger.

## Traps
- `[T-EVAL-LOCKSTEP]` — `evalModulesWith` and `cevalModules` are parallel drivers; fix both.
- `[T-LEGA-GOLDEN]` — `ir.sexp` is a LEG A module; a top-level change moves its selfproc golden.
- `[T-GLOBAL-TABLE]` — a new IR constructor means auditing every `_ =>` arm.
- `[D-CORE-IR-TYPED]` — the Core IR dump probes live in the `debug-pipeline` skill.
