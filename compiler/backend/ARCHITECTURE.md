# backend/ — Core IR to LLVM, WAT and bytecode

**Status:** CURRENT — re-derived from source at the P5.15 documentation cut. When it drifts, re-derive; do not patch.

## What this directory is
The last stage (`ARCHITECTURE.md` section 1), layer `backend` in A1: above `ir/`. It consumes
Core IR and the per-emission Plan and produces LLVM IR for `clang`, WAT for
WasmGC, or a bytecode object for the VM. Name mangling (`private_mangle`) moved to `types/` (P0-D6), so backend consumes
Core IR and the Plan rather than reaching for a mangling module of its own.

## Parts
| Module | Owns | Entry points |
|---|---|---|
| `core_validate.mdk` | Checks a lowered program must pass before an emitter writes any of it: records, calls, extern coverage, impl symbols, dict tags | `validateForEmission`, `validateImplSymbolInjectivity`, `validateDictTags`, `validateBinderStamps` |
| `emit_target.mdk` | Backend identity shared by validation, plans and the runtime catalog | `Backend`, `backendName`, `profileColumn` |
| `emit_plan.mdk` | The per-emission plan: facts about the lowered program both backends read and neither recomputes | `buildEmitPlan`, `prepareReachedWasmPlan` |
| `package_identity.mdk` | Package and program type/file identity allocation, validation and site packing | `planPackageIdentity`, `planProgramIdentity`, `validateIdentityPlan`, `packSite` |
| `package_identity_sexp.mdk` | Versioned, integrity-checked package ABI metadata | `encodePackageIdentity`, `decodePackageIdentity` |
| `package_plan.mdk` | Whole-Core native package export inventory; references existing method groups and ordered initializers | `planPackage`, `validatePackagePlan` |
| `impl_groups.mdk` | Ordered partition of Core implementation clauses by method and key, with indices into the original program list | `groupImplEntries`, `validateImplGroups` |
| `emit_support.mdk` | Backend-neutral helpers shared by both emitters, the canonical definition | shared emit helpers |
| `extern_catalog.mdk` | The runtime extern catalog as data: one row per `stdlib/runtime.mdk` extern, naming how each backend lowers it | catalog rows |
| `native_call_plan.mdk` | Validated argument/result conversions for admitted native leaf externs, shared by LLVM and VM; symbols, arities and prototypes come from existing catalogs | `nativeCalls`, `nativeCall`, `buildNativeCalls` |
| `bc_extern_table.mdk` | Typed C adapters rendered from the shared native-call plan, including VM boundary guards | `renderExternTable` |
| `trmc_analysis.mdk` | Backend-agnostic tail-recursion-modulo-cons eligibility analysis | `trmcEligible` |
| `llvm_emit.mdk` | The driver of the LLVM emission: Core IR to textual LLVM IR, whole or as one half; its parts are the `llvm_emit_*` modules below | `emitProgram` |
| `llvm_preamble.mdk` | The runtime declarations heading every LLVM module, as a table of `RuntimeDecl` rows: `declareLine` renders a row's text and `declareRuntime` registers its prototype, so a call is checked against the prototype the text declares; order load-bearing | `RuntimeDecl`, `declareLine`, `declareRuntime` |
| `llvm_symbols.mdk` | Leaf. The per-emission registry of LLVM symbols: each function and global, its prototype, the binding whose emission wrote it; judges a definition, declaration, call or address use against it | `SymbolRegistry`, `declareSymbol`, `defineSymbol`, `declareOnce`, `checkCall`, `checkRef`, `unresolved`, `defectCode` |
| `wasm_symbols.mdk` | Leaf. The same over Wasm functions, types, globals, data segments and `elem declare` entries | `SymbolRegistry`, `declareSymbol`, `defineSymbol`, `checkCall`, `checkRef`, `checkDeclared`, `checkTypeUse`, `unresolved`, `defectCode` |
| `../support/symbol_origin.mdk` | Where a symbol was written or used (`SymbolOrigin`), shared by both registries and the driver's diagnostic | `SymbolOrigin`, `bindingOf`, `placeOf` |
| `wasm_emit.mdk` | WasmGC emitter, peer of `llvm_emit.mdk` over the same Core IR: strict, record and census emission of a planned program, and the order of a module's sections. Its own modules are the `wasm_emit_*` rows below | `emitProgram`, `emitProgramRecord`, `emitProgramGaps`, `makeWasmEmitInput` |
| `wasm_emit_expr.mdk` | Expressions, matches and lambdas: one recursive value/tail traversal selects raw or boxed physical instructions. Its lowerings call one another, so they are one module | `emitRefExpr`, `emitRefTail`, `emitValueW`, `emitClausesW` |
| `wasm_emit_functions.mdk` | Whole functions: a top-level binding or an instance's method, its parameters, locals and loop | `emitRefFnBind`, `emitImplFns` |
| `wasm_emit_main_value.mdk` | What a program's `main` prints | `printFor`, `refPrintFor` |
| `wasm_emit_pattern.mdk` | Testing a value against a pattern and binding its variables | `patTestBind`, `bindPatRef` |
| `wasm_emit_switch.mdk` | The branch on a constructor that a decision tree's switch becomes | `conSwitchOpen`, `ctorTestW` |
| `wasm_emit_or_arms.mdk` | Arm bodies that an or-pattern's alternatives share | `withOrBodies`, `orArms` |
| `wasm_emit_tmc.mdk` | The locals, globals and cell links of a destination-passing loop | `wTrmcCtorSet`, `wTrmcLinkParent`, `wDispGlobalLines` |
| `wasm_emit_dicts.mdk` | Dictionaries: a route's witnesses, slot functions and slot calls | `routeWitnesses`, `callSlotW` |
| `wasm_emit_externs.mdk` | The lowering family of an extern, and a user's foreign functions | `externFamilyW`, `jsffiWrapperW` |
| `wasm_emit_extern_call.mdk` | An extern lowered in line, as a row of operands and instructions | `ExternCallW`, `OperandW`, `inlineW`, `runtimeW` |
| `wasm_emit_extern_scalars.mdk` | Rows of the externs over one word | `scalarExternW` |
| `wasm_emit_extern_strings.mdk` | Rows of the string externs | `stringExternW` |
| `wasm_emit_extern_arrays.mdk` | Rows of the array and byte-block externs | `arrayExternW`, `byteBlockExternW` |
| `wasm_emit_extern_host.mdk` | Rows of the externs a module asks its host for, and of those that stop it | `hostExternW`, `messageTrapW` |
| `wasm_emit_literals.mdk` | Literals, and the data segments of strings | `emitLitRef`, `emitDataSegs` |
| `wasm_emit_constants.mdk` | Closures, dictionaries and static data built when the module is instantiated | `hoistConstW`, `constantLinesW` |
| `wasm_emit_prim.mdk` | Instructions of the primitive operators over raw operands, and the seams to boxed values | `binOpReprW`, `wasmBinOp64`, `unboxedW` |
| `wasm_emit_lifted.mdk` | Functions lifted out of a body, and the closures over them | `defineClosureW`, `liftCodeW`, `closNewW` |
| `wasm_emit_locals.mdk` | The locals a function declares: its binders and its scratch locals | `clauseLocals`, `scratchLocal`, `scratchLocalDecls` |
| `wasm_emit_ctors.mdk` | Constructors on Wasm: arity, ordinal, owner and struct name | `conHeadInfo`, `ctorStructName`, `ctorsOfType` |
| `wasm_emit_types.mdk` | The module's type section | `emitTypeSection` |
| `wasm_emit_traps.mdk` | Coded runtime errors: the text, the place it names and the trap | `wasmTrap`, `trapOperands`, `emitDivZeroGuard` |
| `wasm_emit_calls.mdk` | Direct, closure and tail calls, and self calls that are jumps | `callFnW`, `applyW`, `rtCallW`, `endValueW` |
| `wasm_emit_params.mdk` | The parameters of an emitted function and a closure's calling convention | `WParam`, `synthWParams`, `codeFuncLines` |
| `wasm_emit_gaps.mdk` | What the emitter does at a node it cannot lower: stop, or log the reason in record mode | `gapLP`, `missLP`, `noteGapAtW` |
| `wasm_emit_prog.mdk` | The program being emitted: its lookup tables, and the context of the function being written | `Prog`, `FnCtx`, `makeProg`, `progInFn` |
| `wasm_emit_impl_entries.mdk` | Impl entries as the emitter reads them: parts, groups and dispatch buckets | `ImplG`, `groupImplsBySiteW`, `implEntrySymW` |
| `wasm_emit_registry.mdk` | Declares, defines and uses physical identities in the emission's registry | `registerW`, `defineFnW`, `symbolDefectsW` |
| `wasm_emit_state.mdk` | Leaf of the family. The state of one emission, made fresh for it | `WasmEmit`, `freshWasmEmit`, `physicalPlanW` |
| `wasm_emit_lines.mdk` | Leaf of the family. Lines of WAT and the names written in them | `indent`, `userFnW`, `syntheticLocalName` |
| `wasm_demand.mdk` | The making of a program's plan, and the check that a plan still fits its program | `planWasmDemand`, `validateWasmDemand` |
| `wasm_demand_plan.mdk` | The plan of a Wasm module: the modes, representations, types, helper blocks and imports it has | `WasmDemandPlan`, `hasWasmHelper` |
| `wasm_helper_demand.mdk` | The helper blocks a program needs: those its bodies and its source demand need, and those those blocks need in turn | `HelperAcc`, `programHelpers`, `closeHelpers` |
| `wasm_helper_manifest.mdk` | The helper blocks: their order in a module, and what each defines, calls, depends on and names | `HelperManifest`, `helperManifest`, `helperOrder` |
| `wasm_source_demand.mdk` | What a program's source names of the runtime, found in one walk of every body | `WasmDemand`, `wasmDemandOf` |
| `wasm_program_modes.mdk` | Which representations a program uses at all: strings, closures, heap data | `programUsesStr`, `bindUsesClosures`, `programUsesAdt` |
| `wasm_host_imports.mdk` | The functions a module imports: the signature of each host function, and the name and wire types of each `js` binding | `JsImport`, `PlannedImport`, `plannedEnv` |
| `wasm_static_types.mdk` | The static type of a binder, a call and an expression, read from the stamps Core carries, and the instruction a binary operator's types select | `WasmTypeContext`, `cexprStamp`, `selectWasmBin` |
| `wasm_scope.mdk` | The names in scope at a point of a body, and what each denotes there | `Env`, `EnvRef`, `envBind` |
| `wasm_core_shapes.mdk` | Questions about Core shapes the planner and the emitter both ask | `appHead`, `isPlainParam`, `exprHasFallthrough` |
| `wasm_let_groups.mdk` | The closures a group of local functions becomes on Wasm: the order they are built in, what each holds, and which are constants of the module | `planLgCycles` |
| `wasm_repr.mdk` | WasmGC physical value representations and typed local-slot accessors; no traversal or explicit imports | `WasmRepr`, `WasmValue`, `LocalSlot` |
| `wasm_preamble.mdk` | The fixed lines heading every WAT module, as helper blocks; the registry is seeded from the `HelperManifest` rows in `wasm_helper_manifest.mdk` (`helperManifest`), which state per block the functions it defines, external calls and counted named type/global Uses, so a helper call is judged without reading helper text | `declarePlannedHelpers`, `checkPlannedHelperUses`, `plannedHelperBlock` |
| `wasm_preamble_text.mdk` | Leaf. What a helper's text is written with: a call of another helper, and constant text | `WatCall`, `textWords`, `asciiTrapBytesW` |
| `wasm_preamble_closures.mdk` | The closure cell types, and applying a closure to any number of operands | `closTypeLines`, `closApplyLines` |
| `wasm_preamble_traps.mdk` | Writing a coded error and its place, and the checks of a size or an offset | `siteRuntimeLines`, `argCheckRuntimeLines` |
| `wasm_preamble_ints.mdk` | The two forms of an `Int`, its checked arithmetic, and the `U64`/`I64` kernels | `ioRuntimeLines`, `intRuntimeLines` |
| `wasm_preamble_values.mdk` | Operators over operands whose type is not known until run time | `valueEqRuntimeLines`, `valueAddRuntimeLines`, `appendRuntimeLines` |
| `wasm_preamble_strings.mdk` | The string type and the string externs' operations | `strTypeLines`, `strLeafRuntimeLines`, `strSearchRuntimeLines` |
| `wasm_preamble_chars.mdk` | UTF-8, character classes and codes | `utf8LossyRuntimeLines`, `strCodecRuntimeLines` |
| `wasm_preamble_floats.mdk` | Float conversions, remainder and text | `floatRuntimeLines`, `floatRemRuntimeLines` |
| `wasm_preamble_random.mdk` | The random generator and the hashes | `rngRuntimeLines`, `hashRuntimeLines` |
| `wasm_preamble_bytes.mdk` | Byte blocks and SHA-256 | `byteBlockRuntimeLines` |
| `wasm_preamble_host.mdk` | The module's side of the host's files, environment, arguments and standard input | `ioPushPathLines`, `ioResultLines`, `ioReadFileLines` |
| `wasm_preamble_js.mdk` | The wrapper of a user's `js` binding | `jsffiWrapperLines`, `jsCrossableHead` |
| `wasm_reach.mdk` | The shared reachability as the Wasm modules route's own Core pass, `wasm-reach` | `wasmReachPass`, `buildEmitPlanReached` |
| `bc_emit.mdk` | Checked Core to bytecode for a module, a closed program or a program linked against package exports | `emitObject`, `emitProgramObject`, `emitProgramObjectLinked` |
| `wasm_file_grants.mdk` | Wasm file-capability prerequisites on the elaborated AST, shared with the in-browser compiler | `moduleGrantDiags` |

### The LLVM emitter's modules

Each imports only rows above its own. `llvm_emit.mdk` drives them all but the last two,
which call it.

| Module | Owns |
|---|---|
| `llvm_emit_types.mdk` | What a register of the function being emitted can hold (`LTy`), the kinds a raw worker passes and returns (`RawKind`, `RawWorker`), a function's signature, and the local environment that maps a source name to its register. |
| `llvm_emit_ops.mdk` | The operator tables: which operators are arithmetic, equality or comparison, and the LLVM mnemonic of each on integers and on doubles. |
| `llvm_emit_unit_facts.mdk` | What one unit tells the others about its definitions (`UnitFacts`), how the facts of several units merge or are cut down to the names one unit reads, and their stored form. |
| `llvm_emit_input.mdk` | What a caller hands the LLVM emitter besides the lowered program: the declaration-derived tables, the settings, and the unit being emitted when the program is emitted a module at a time. |
| `llvm_emit_state.mdk` | The state of one LLVM emission (`Emit`) and the contexts it carries while a body is emitted, the questions its settings answer, and what an unsupported construct does: panic in `Strict` mode, log a gap in `Record` mode. |
| `llvm_emit_text.mdk` | Writing the module's text: fresh names and the scope they are counted in, lines and `define` headers with their linkage, each registered with the symbol registry. |
| `llvm_emit_calls.mdk` | Direct and indirect `call` lines, checked against the callee's registered prototype and recorded for the text audit, and the bridge from the closure convention to a function of another module. |
| `llvm_emit_globals.mdk` | Module globals: the registry of top-level values, and the lines that define a global. |
| `llvm_emit_boxes.mdk` | The words a scalar is held in: tagged integers, boxed doubles and boxed 64-bit cells, their raw forms, and the box a raw double keeps beside its register. |
| `llvm_emit_sigs.mdk` | The program's functions as a call site reads them: known names, arities, signatures and raw workers. |
| `llvm_emit_ctors.mdk` | Constructors as the emitter reads them: owner type, ordinal, arity and cell tag, and how the constructors of one type are told apart (`DiscRep`). |
| `llvm_emit_literals.mdk` | Constants that cost no allocation at run time: string and 64-bit cells, constant data cells, C strings, and the escaping their bytes need. |
| `llvm_emit_cells.mdk` | Heap cells of constructors, records and tuples: allocating one, reading and storing its fields, the cell-less `Option` words, and reading the discriminant a switch tests. |
| `llvm_emit_arrays.mdk` | Array cells and list chains built from words already computed, and the indexed load and store of a cell. |
| `llvm_emit_sites.mdk` | Trap sites: the packed source position a trap reports, the table of files it indexes, and the calls that abort at one. |
| `llvm_emit_externs.mdk` | How an extern's name is answered: its lowering family in the runtime catalog, its arity, and its signature when a program declared it. |
| `llvm_emit_shapes.mdk` | Questions about Core shapes that need no emission state. |
| `llvm_emit_params.mdk` | The parameters of a define: their LLVM declarations, their names, and the environment that binds a clause's patterns to them. |
| `llvm_emit_raw_exprs.mdk` | Which expressions can be computed raw, as an unboxed `double`, `i64` or `i32`, and which uses of a local need its word. |
| `llvm_emit_static_types.mdk` | The static type of a binder, a function and an expression, read from the stamps Core carries. |
| `llvm_emit_vars.mdk` | A local variable as a word: boxing a raw register on the way, and loading what a closure captured. |
| `llvm_emit_impls.mdk` | The impl entries of the program: grouping by method, narrowing to the entry a site means, and the symbol each one is emitted under. |
| `llvm_emit_arith.mdk` | Arithmetic and comparison on operands already computed: overflow and zero checks, fixed-width wrapping, value comparison, and folding of double constants. |
| `llvm_emit_ffi.mdk` | A call of a C function a program declared: marshalling each argument to its C type and the result back. |
| `llvm_emit_patterns.mdk` | Patterns against a word: binding an irrefutable one, and testing a refutable one with a branch to the next alternative. |
| `llvm_emit_or_arms.mdk` | The join block an arm shared by several leaves of a decision tree is emitted in once: which leaves share it, and the phis that carry their bindings. |
| `llvm_emit_closures.mdk` | Closure cells: allocating one, the constant cell of a closure that captures nothing, its vector entry, and the define that wraps a function as a value. |
| `llvm_emit_apply.mdk` | Applying a callee to words when the arities may differ: exact, partial and over application, and the runtime helper that decides when neither side is known. |
| `llvm_emit_slots.mdk` | Method slots: the table an instance's dictionary points at, the closure and the wrapper each slot holds, and loading one from a dictionary. |
| `llvm_emit_dicts.mdk` | Dictionary words: the dictionary of a route, a cell built from others, and the path from a dictionary to a super's. |
| `llvm_emit_arg_dispatch.mdk` | Choosing a method's impl by the runtime tag of an argument, for a site whose receiver the typechecker left open. |
| `llvm_emit_methods.mdk` | A method occurrence: the call its route selects, and the closure of a method or a constrained function used as a value. |
| `llvm_emit_ctor_values.mdk` | A constructor applied to words, partially applied, or used as a function value. |
| `llvm_emit_vm_transfer.mdk` | Handing a call over to the bytecode VM and taking its result back. |
| `llvm_emit_dest.mdk` | The pieces of a destination-passing loop that both its header and its leaves name: parameter slots, block labels, and the spine of a grouped tail call. |
| `llvm_emit_expr.mdk` | The expression emitter. One Core node is lowered at a time, and nearly every construct holds subexpressions, so these functions call each other in one cycle: a construct belongs here when it must emit a subexpression, and what it does with the operands' words belongs in the module that owns them. |
| `llvm_emit_raw_plan.mdk` | Which functions get a raw worker, a define that takes and returns unboxed numbers: the fixpoint over the program's bodies that settles each parameter and result. |
| `llvm_emit_trmc.mdk` | Tail recursion modulo constructors: the defines that loop over a destination slot, for one function and for a group that shares a loop. |
| `llvm_emit_impl_groups.mdk` | The define of each impl group: one function for the clauses of a method at one instance. |
| `llvm_emit_fns.mdk` | Top-level function definitions, with their clauses and their raw workers. |
| `llvm_emit_vm_image.mdk` | What a native image registers with the bytecode VM: its static cells, its file ids, and a bridge for each function bytecode may call. |
| `llvm_emit_exports.mdk` | The export and instance tables of a native library package. |
| `llvm_emit_main.mdk` | The program's `main`, the module initialisers it runs, the ABI globals the runtime reads, and printing the value of a `main` that is one. |
| `llvm_emit_setup.mdk` | Building the state of an emission from its input and plan. |
| `llvm_emit_units.mdk` | Emitting one module of a program as a unit of its own, and the facts it hands to the units that use it. |
| `llvm_emit_gaps.mdk` | The gap census: which constructs of a program the LLVM emitter does not support. |

## Laws that bind it
- **A1** — backend is the top compiler layer below `driver/`; it imports `ir/`, `frontend/`, `support/` and small fact modules from `types/`, never the reverse.
- **A4** — a fact both emitters need is a field of Core IR or the Plan, checked by `core_validate.mdk`, then transcribed. The two emitters still share named twin functions, pinned in `test/arch_goldens/twins.golden`.
- **A9** — validators run before either emitter writes text, on every build.
- **A8** — a new target concern is a new module, as the preamble and reach modules were.

`impl_groups.mdk` is a pure Core consumer leaf. It imports `ir/core_ir` and
`support/ordmap`/`support/util` only (plus the prelude); it does not import an
emitter, driver, tools, type inference or `emit_plan`.

## Physical identity

The Core gateway (`core_validate.mdk`) judges names that exist before lowering. Names minted by physical lowering (`mdk.gen.*`, `mdk.impl.*`, `mdk.force.*`, `$codety`, helper functions) exist only inside one emitter, so each emitter keeps a registry (`llvm_symbols.mdk`, `wasm_symbols.mdk`) and checks each definition, declaration, call and reference as it writes it. A registry is a leaf: it imports `support/` only, and neither imports an emitter, `ir/`, `types/` or the other registry (closure goldens `test/arch_goldens/closure.backend.llvm_symbols.golden`, `closure.backend.wasm_symbols.golden`).

- **Timing.** A type, global, runtime helper or data segment is declared before it is used, so a use of an undeclared one is a defect at the use. A function may be called before it is defined, so such a call waits and is judged when the definition arrives; what still waits when the module is complete is `unresolved`.
- **Mode policy.** A duplicate definition or contradictory prototype is fatal in every mode. Strict production output also requires every reference closed. Record mode (`emitProgramRecord`) permits an unresolved reference only where a named unsupported gap accounts for it (`excuseSymbol`). The gap census (`emitProgramGaps`) checks its audited fragments and writes no module. Unchecked inputs do not bypass physical call coverage or declaration and shape checks.
- **Diagnostics.** A defect is returned to the driver, never panicked: `defectCode` gives the `E-PHYS-*` family (`E-PHYS-DUPLICATE`, `E-PHYS-SHAPE`, `E-PHYS-UNDEFINED`, plus the Wasm-only `E-PHYS-UNDECLARED-TYPE` and `E-PHYS-UNDECLARED-FUNCREF`), `defectOrigin` locates it, and `driver/symbol_diags.mdk` renders it. Codes are listed in `compiler/DIAGNOSTIC-CODES-DESIGN.md`.
- **Physical output audit.** `llvm_text_coverage.mdk` and `wasm_text_coverage.mdk` tokenize finalized target text, ignore strings and comments, and compare materialized declarations and named dependencies with each target registry. Every materialized named call needs its exact checked receipt; receipts bind the exact rendered text to the typed call descriptor. Wasm helpers carry independent counted type/global Uses in `HelperManifest`; JS wrappers carry per-conversion Uses, with tokenized drift tests in `wasm_preamble_test.mdk`. Complete strict and record output share each finalizer. Census mode checks only its exact audited fragments and retains its separate helper-function domain judge; it is not a full materialized-module closure claim. Registry seeds alone do not prove a helper or declaration reached output. The guarantee is named-call coverage plus registry agreement with typed descriptors and explicit named-use metadata, not independent Wasm operand-stack reconstruction; `wasm-tools` validation and execution remain corroborating judges. LLVM/Wasm spelling-only call pins and the old strict-only substring closure scan were retired after their bypass victims transferred to structural mutation tests.
- **Before physical lowering.** Source definition origins govern grouping in `ir/core_ir_lower.mdk`; source module components use an injective encoding in `types/private_mangle.mdk`.

## Ratchets

`compiler/backend/emit_plan_test.mdk` (native, `inlang-backend-emit-plan-test`) reads emitter and entry source. Its retirement judge parses complete historical function families, prints normalized source, erases identifier tokens and rejects matching family fingerprints. Seven retained fixtures cover R-ROSTER/R-ORD/R-GROUP for LLVM and Wasm plus R-VALUSE for Wasm; mutation controls exercise original and alpha-renamed restorations, while target-specific physical adapters remain passing neighbors. This is a bounded floor for those historical shapes, not a semantic-equivalence checker: arbitrary control-flow, literal, constructor, or clause-order rewrites can evade the fingerprint. The other listed ratchets remain spelling checks. Named-call coverage is enforced by the physical output audit above.
- `declareOfDefine` or `emitDeclaresFor` in either emitter or `llvm_preamble.mdk`;
- `leadingDictPats`, `wLeadingDictPats`, `isDictParamName` or a `startsWith "$dict"` counter in an emitter, `trmc_analysis.mdk` or `emit_plan.mdk`;
- an entry that imports an emitter without being in the pinned roster, or that builds no plan with `buildEmitPlan*`.

## Fact ledger

Each fact has one producer; a carrier moves it; a validator or fixture fails when it is wrong.

Phase 5's B1–B5 evidence is bounded by these producer/carrier/consumer checks. The listed
fixtures are judges; historical P5 reports are evidence of their execution on their recorded
heads, not a claim that this documentation slice reran them. The final integrated checks
and phase disposition are tracked by #4604.

| Rule | Producer / carrier | Consumers | Validator | Independent fixture / deletion |
|---|---|---|---|---|
| B1 Plan | `buildEmitPlan*` in `emit_plan.mdk`; `EmitPlan` carries target, extern requirements, global init, constructor facts and impl groups | LLVM and Wasm renderers; ten `entries/*_main.mdk` routes | `validateForEmission` in `core_validate.mdk` | `emit_plan_test.mdk` route roster and plan construction; P5.5, P5.10–12 evidence records |
| B2 checked capabilities and extern demand | checked request publishes `CapabilityManifest`; `externRequirements` derives reachable extern requirements into `EmitPlan` | policy/manifest consumers and both backend demand paths; playground compiler | `validateForEmission` validates requirements and physical demand; `validateWasmDemand` checks Wasm imports against Core | `core_validate_test.mdk` paired extern/projection and import/signature mutations; P5.15 `F-product-observe` compares the same validated invocation's import projection to actual shipping artifacts |
| B3 shared facts / twin retirement | `planGlobals` in `global_plan.mdk` and other fact producers listed below; immutable fields in `EmitPlan` | both backend emitters | `core_validate` plan validators | global order and corruption cases in `emit_plan_test.mdk` / `core_validate_test.mdk`; seven identifier-insensitive historical-family fingerprints and original/renamed restoration controls in `emit_plan_test.mdk`; P5.10–12 recorded twin retirement. This is a bounded historical-shape floor with rewrite blind spots. Physical instructions/layouts remain target-owned; zero twins is not a target |
| B4 route validation | `validateForEmission` in `core_validate.mdk` | all public strict, record, unchecked, census/gap, stats and playground routes; ten emitter entry routes | signature-derived public renderer roster in `core_validate_test.mdk`, entry roster in `emit_plan_test.mdk` | `core_validate_test.mdk` renderer corruption matrix and valid neighbors; P5.15 product route execution is Node shipping-artifact evidence only |
| B5 physical identity / materialized output | per-emission LLVM/Wasm symbol registries; typed Core and plan facts | physical emitters and final text audits | registries plus `llvm_text_coverage` / `wasm_text_coverage` and gateway validators | registry/gateway mutation tests and `test/wasm/assemble_check_main.sh`; deleted text-derived declarations, private dict counters, duplicate group/value-use builders, and recursive `scan*ValueUses` (see P5.8–12 reports). No independent Wasm operand-stack reconstruction claim |

| Fact | Producer | Carrier | Validator | Fixture | Deleted duplicate |
|---|---|---|---|---|---|
| LLVM symbol identity and prototype | `compiler/backend/llvm_symbols.mdk` | `symbols : Ref SymbolRegistry` in the emission state, `Emit` of `compiler/backend/llvm_emit_state.mdk` | `checkCall`, `checkRef`, `unresolved` | `compiler/backend/llvm_symbols_test.mdk`, `test/diff_compiler_llvm_symbol_collision.sh` | `declareOfDefine`, `emitDeclaresFor`; ratchet "no emitter derives declares from emitted text" |
| Wasm symbol identity | `compiler/backend/wasm_symbols.mdk` | `symbols : Ref SymbolRegistry` in the emission state of `compiler/backend/wasm_emit_state.mdk` | `checkCall`, `checkRef`, `checkDeclared`, `checkTypeUse`, `unresolved` | `compiler/backend/wasm_symbols_test.mdk`, `test/wasm/diff_wasm_typed.sh` | `requireHelperW`'s `unplanned-wasm-helper` judge; named calls require checked receipts in finalized output |
| Symbol origin (binding and position) | `compiler/support/symbol_origin.mdk` | `SymbolOrigin` inside each `SymbolDefect` | `defectOrigin` located by `compiler/driver/symbol_diags.mdk` | `compiler/support/symbol_origin_test.mdk` | the per-emitter origin helpers (`bindingOf`, `placeOf` had three identical bodies) |
| Leading dictionary count | `leadingDictParams` in `compiler/ir/core_ir.mdk` | clause patterns | every consumer reads the one function | `compiler/ir/core_ir_lower_test.mdk` ("leadingDictParams counts only the leading dict witnesses") | `leadingDictPats`, `wLeadingDictPats`, `isDictParamName`; ratchet "no emitter counts leading dictionary parameters from their spelling" |
| Runtime constructor facts and declared constructor facts | `runtimeCtorFact` / `runtimeRoster` in `compiler/frontend/runtime_constructors.mdk`; `planConstructors` in `compiler/ir/constructor_facts.mdk` | `constructorFacts` in `EmitPlan` | `validateConstructorFacts` from `core_validate.mdk` before backend output | `runtime_constructors_test.mdk`, `constructor_facts_test.mdk`, `core_validate_test.mdk` | LLVM and Wasm semantic constructor maps and ordinal derivation |
| Implementation-clause grouping | `groupImplEntries` in `compiler/backend/impl_groups.mdk` | `implGroups` in `EmitPlan` | `validateImplGroups` from `core_validate.mdk` before backend output | `impl_groups_test.mdk`, `core_validate_test.mdk`, emitter route tests | LLVM and Wasm duplicate key/group builders; physical group records and method dispatch buckets remain target-owned |
| Dictionary method tables | `planMethodTables` in `compiler/backend/emit_plan.mdk` | `methodTables` in `EmitPlan` (`EmitPlan.methodTables`) | `validateMethodTables` from `core_validate.mdk`, native only; off for `WasmBackend` (the wasm plan is reach-filtered, and an empty fill traps per arity) | `test/llvm_fixtures_modules/typearg_inherited_default_dispatch`, `test/llvm_fixtures_modules/slot_method_level_dict`, `test/llvm_fixtures_modules/slot_eta_short_leading_dict`, `emit_plan_test.mdk`, `core_validate_test.mdk` | the LLVM dispatcher family (per-method if-chain) and the Wasm dispatch-chain family |
| Dispatch and definition arities | `definedArityOf` in `compiler/ir/call_modes.mdk`, over `programArities` (the program's bindings and entries, then a linked library's rows) | `e.arities` of the LLVM emission state | `checkCall` shape check | `compiler/backend/llvm_symbols_test.mdk`, `test/diff_compiler_call_arity_test.mdk` | the LLVM dispatch-graph arity table |
| Linked library rows (arity, dictionaries, imported instances) | `linkedRowsOfPackage` in `compiler/backend/package_interface.mdk`, from the package plan's binding, method and instance rows, through `linkedRowsOf` (`compiler/ir/core_ir.mdk`), which builds the rows' lookup tables once | `factLinked` of `DeclFacts` (`compiler/ir/core_ir.mdk`) | `core_validate.mdk` (call, dictionary-count and dispatch-evidence checks); `bc_emit.emitProgramObjectLinked` reserves the natives and imported dictionaries | `compiler/backend/bc_emit_test.mdk` (the linked-library tests), `compiler/backend/package_interface_test.mdk`, `compiler/ir/core_ir_lower_test.mdk` | the per-call row folds in `programArities` and `walkProgram` |
| Linked library unfoldings (each trivial definition's unfolding) | `unfoldingRows` in `compiler/ir/core_opt_unfold.mdk`, over the package's own lowering before any reach step (`buildPackageWith` in `compiler/tools/package_build.mdk`) | `unfoldings` of `PackageInterface`, then `linkedUnfoldings` of `LinkedRows` | the interface digest; `unfoldingTable` holds a row only for a target the program does not define | `compiler/tools/package_build_test.mdk`, `compiler/backend/package_interface_test.mdk`, `compiler/backend/bc_emit_test.mdk` (the unfolding tests), `compiler/ir/core_opt_unfold_test.mdk` | none |
| Int-helper membership | `plan.censusIntHelpers` / `intHelpers` in `compiler/backend/wasm_demand.mdk` | the Wasm demand plan | `UndefinedReference` from the helper rows of `compiler/backend/wasm_preamble.mdk` | `compiler/backend/wasm_demand_test.mdk` | `noteIntRt` and its `unplanned-wasm-helper: Int` panic |
| Wasm function-wrapper value demand | `fnValueUses` in `compiler/backend/wasm_fn_values.mdk`, using selected fallthrough symbols from `wasm_demand.mdk` | `fnValues : OrdMap Unit` in `WasmDemandPlan` | `validateWasmDemand` independently replans the exact supplied Core program and rejects missing/extra keys before emission | `compiler/backend/wasm_fn_values_test.mdk`, `compiler/backend/wasm_demand_test.mdk`, `compiler/backend/core_validate_test.mdk`, `test/wasm/assemble_check_main.sh` | `wasm_emit.mdk`'s recursive `scan*ValueUses` family; ratchet in `emit_plan_test.mdk` |
| Wasm helper manifest | `helperManifest` in `compiler/backend/wasm_helper_manifest.mdk` | `HelperManifest` rows | block text agrees with its row | `compiler/backend/wasm_preamble_test.mdk` ("each helper block's text defines and calls what its manifest row states") | none |
| LLVM preamble table | `compiler/backend/llvm_preamble.mdk` | `RuntimeDecl` rows | `declareRuntime` registers each row | `compiler/backend/llvm_preamble_test.mdk` | the fixed preamble text lines |
| Emit routes | the roster in `compiler/backend/emit_plan_test.mdk` | `compiler/entries/*.mdk` | "the emit-route entries are exactly the pinned roster and each builds its plan" | same test | none |

## Boundaries and checks
- `test/arch_boundaries_test.mdk` and `test/arch_ratchet.sh`: layering, cells, hooks, closures; may-only-fall pins.
- `test/arch_goldens/twins.golden` (llvm/wasm twin functions), `dupbodies.golden` (identical-body names), `layering.golden`, `cells.golden`.
- `test/stage_counts_test.mdk`: per-stage work counts.
- Fixpoint and parity gates for emitters are in `test/gates.toml`; measure emitter changes with the `benchmark-emitter` skill.

## Where the design lives
- `EMITTER-TARGET-ARCHITECTURE.md` (destination), `EMITTER-ARCHITECTURE.md` (current), `EMITTER-ARCH-BUG-FIT.md`.
- `EMITTER-GAPS.md` for known gaps; `RUNTIME-DESIGN.md` and `FFI-ABI.md` for the C runtime.
- `docs/design/TARGETS-DESIGN.md` for the extern catalog and profiles.

## Traps
- `[T-EMITTER-BENCH]` — measuring an emitter change needs a double forced rebuild and a seed refresh.
- `[B-NO-BORROW-ISOLATED]` — never copy an emitter from another tree.
- `[T-GUARDS]` — match guards lower natively; see `EMITTER-GAPS.md`.
- `[D-EMITTER-CLI]` — emitter probes live in the `debug-pipeline` skill.
