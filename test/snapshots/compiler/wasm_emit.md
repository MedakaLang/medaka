# META
source_lines=504
stages=DESUGAR,MARK
# SOURCE
-- The WasmGC emitter: Core IR to one WAT module, the peer of `llvm_emit.mdk`
-- (`archive/design/WASMGC-DESIGN.md`).
--
-- A program is in one of two representations, chosen by its plan and never mixed.  In
-- a scalar program every value is an i64.  In any other every value is a `(ref eq)`:
-- an `Int` that fits, a `Bool`, a `Char`, a `Unit` and a constructor without fields
-- are `i31` immediates, and the rest are structs and arrays.  A function's body is a
-- flat list of instructions that leaves its result on the stack.

import backend.package_identity.{IdentityPlan(..)}
import backend.wasm_repr.{valueLines, valueRepr}
import backend.wasm_demand.{censusWasmDemand}
import backend.wasm_demand_plan.{hasWasmHelper}
import backend.wasm_core_shapes.{isValBind}
import backend.wasm_scope.{envEmpty}
import backend.wasm_static_types.{ctorFloatFieldIndex}
import backend.wasm_closures as WC
import backend.global_plan.{ModuleInit(..), initialisedModules}
import ir.core_walk.{bindName}
import backend.extern_requirements.{requirementFacts}
import backend.emit_target.{Backend(..)}
import ir.core_ir.{CBind(..), CClause(..), CExpr(..), CProgram(..)}
import types.runtime_types.{RuntimeType(..)}
import backend.extern_catalog.{RuntimeExternDomain}
import backend.core_validate.{
  coreDefectMessage, findingBinding, renderExternFinding, renderExternRefusal,
  validateForEmission
}
import support.ordmap.{OrdMap}
import support.util.{dedup, filterList, isEmptyL, joinNl, joinWith, reverseL}
import backend.emit_plan.{
  EmitPlan(..), planEntryMainIsFloat, planEntryMainIsUnit
}
import backend.emit_support.{bindNameMap, bindingOrigin, moduleInitBinds}
import backend.wasm_symbols.{SymbolDefect, WasmShape(..), elemNames}
import backend.wasm_text_coverage.{
  CoveragePolicy(..), checkCheckedFragment, finishCheckedText
}
import backend.wasm_preamble.{
  plannedHelperLines, plannedImportLines, preambleHeadLines
}
import backend.wasm_preamble_random.{rngStateGlobalLines}
import types.capability_manifest.{ManifestRequirement}
import backend.wasm_emit_lines.{indent, moduleInitW, symNameW, userGlobalW}
import backend.wasm_emit_impl_entries.{ImplG(..)}
import backend.wasm_emit_state.{
  WGapMode(..), WasmEmit(..), freshWasmEmit, gapEventsOfW, physicalPlanW,
  seedPhysicalW
}
import backend.wasm_emit_prog.{
  Prog(..), collectValNames, makeProg, progEmit, progFnCtx, progImplGroups,
  progInFn, progUseClos, progWithCensus, progWithFnCtx, progWithOrigin,
  rawProgramW, userFnBinds
}
import backend.wasm_emit_gaps.{gapLP, gapOr, missLP, noteGapAtW}
import backend.wasm_emit_registry.{
  declareClosuresW, defineFnW, globalW, seedSymbolsW, symbolDefectsW
}
import backend.wasm_emit_calls.{CallEndW(..), callFnAtW, callFnW}
import backend.wasm_emit_constants.{wConstClosGlobalLines}
import backend.wasm_emit_types.{emitTypeSection}
import backend.wasm_emit_locals.{
  collectBindLocals, collectExprLocals, localDeclRef, numericDeclsW,
  rawScratchW, scratchLocalDecls
}
import backend.wasm_emit_literals.{
  emitDataSegs, strBytesW, stringGlobalLines, stringInitLines
}
import backend.wasm_emit_traps.{identityW, trapMsgRuntimeOf, trapOriginW}
import backend.wasm_emit_tmc.{wDispGlobalLines, wDispGlobalNames}
import backend.wasm_emit_extern_scalars.{rngSeededW, rngStateW}
import backend.wasm_emit_expr.{emitRefExpr, emitValueW}
import backend.wasm_emit_main_value.{
  WTy(..), cafBodies, mainBodyIsUnit, mainPrintStamp, mainStamp, printFor,
  rawPrintKindW, refPrintFor, stampPrintKind
}
import backend.wasm_emit_functions.{emitImplFns, emitImplGroup, emitRefFnBind}

-- Declaration-derived facts are indexed once for each emission.

data WasmEmitInputData =
  WasmEmitInputData (OrdMap (List Int)) RuntimeExternDomain ManifestRequirement

export type WasmEmitInput = WasmEmitInputData

export
makeWasmEmitInput : ManifestRequirement ->
  RuntimeExternDomain ->
  List (String, List String) ->
  WasmEmitInput
makeWasmEmitInput requirement domain ctorFieldTypes =
  WasmEmitInputData (ctorFloatFieldIndex ctorFieldTypes) domain requirement

export
inputRuntimeExternsW : WasmEmitInput -> RuntimeExternDomain
inputRuntimeExternsW (WasmEmitInputData _ names _) = names

export
inputCtorFloatFieldsW : WasmEmitInput -> OrdMap (List Int)
inputCtorFloatFieldsW (WasmEmitInputData fields _ _) = fields

inputManifestRequirementW : WasmEmitInput -> ManifestRequirement
inputManifestRequirementW (WasmEmitInputData _ _ requirement) = requirement

-- The module text, or the physical defects that keep it from being written.
export
emitProgram : WasmEmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) String
emitProgram input plan cp =
  emitProgramWith (freshWasmEmit WGapStrict) input plan cp

-- `emitProgram` without its check of the finished module, for a harness that emits a
-- program under the tables of another (`compiler/entries/wasm_emit_typed_main.mdk`): the
-- two disagree on purpose, and the text is never assembled.
export
emitProgramUnchecked : WasmEmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) String
emitProgramUnchecked input plan cp =
  emitProgramWith
    { freshWasmEmit WGapStrict | completionChecked = False }
    input
    plan
    cp

-- the module text with a note for each construct that has no lowering, where
-- `emitProgram` stops
export
emitProgramRecord : WasmEmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) (String, List String)
emitProgramRecord input plan cp =
  let emit = freshWasmEmit WGapRecord
  map (text => (text, gapEventsOfW emit)) (emitProgramWith emit input plan cp)

emitProgramWith : WasmEmit ->
  WasmEmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) String
emitProgramWith emit0 input plan cp = do
  let emit = withPlan plan emit0
  text <- emitCheckedProgram emit input plan cp
  finishCheckedText
    (RecordedGaps !emit.gapSymbols)
    !emit.symbols
    !emit.callCoverage
    text

emitCheckedProgram : WasmEmit ->
  WasmEmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) String
emitCheckedProgram emit input plan (cp@(CProgram groups _ _ _ _ _)) =
  refuseUnprovidedExternsW emit input plan cp
  seedPhysicalW emit (physicalPlanW plan)
  emitRefProgram (makeProg emit plan cp) plan groups

refuseUnprovidedExternsW : WasmEmit ->
  WasmEmitInput ->
  EmitPlan ->
  CProgram ->
  Unit
refuseUnprovidedExternsW emit input plan cp =
  let validation =
    validateForEmission
      WasmBackend
      (inputRuntimeExternsW input)
      (inputManifestRequirementW input)
      plan
      cp
  match validation.defects
    bad :: _ => panic (coreDefectMessage bad)
    [] => match validation.externFindings
      [] => ()
      findings => match emit.gapMode
        WGapStrict => panic (renderExternRefusal findings)
        WGapRecord =>
          each
            (f => noteGapAtW emit (findingBinding f) (renderExternFinding f))
            findings

-- [emit] with the facts of [plan] that every emission of it reads.
withPlan : EmitPlan -> WasmEmit -> WasmEmit
withPlan plan emit = { emit |
  externFacts = requirementFacts plan.externRequirements,
  physical = plan.wasmPhysical,
  identity = toOption plan.identity,
}

-- The constructs of a program that have no lowering, each under the binding it is in.
-- Every binding is emitted, whether `main` reaches it or not, and `main` need not be
-- there.
export
emitProgramGaps : WasmEmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) (List String)
emitProgramGaps input plan (cp@(CProgram groups _ _ _ _ _)) =
  let emit = freshWasmEmit WGapRecord
  let emit = { withPlan plan emit | closureChecked = False }
  refuseUnprovidedExternsW emit input plan cp
  seedPhysicalW emit (physicalPlanW plan)
  let emit = { emit | physical = Some (censusWasmDemand (physicalPlanW plan)) }
  let prog = makeProg emit plan cp
  seedSymbolsW prog (censusWasmDemand (physicalPlanW plan)) []
  let fragments = Ref []
  emitFnsGapsW prog fragments (userFnBinds groups)
  emitImplsGapsW prog fragments (progImplGroups prog)
  emitValsGapsW prog fragments (filterList isValBind groups)
  let lifted = flatMap (x => x) (reverseL !emit.liftedDefinitions)
  let text =
    joinNl
      (flatMap (x => x) (reverseL !fragments)
        ++ lifted
        ++ trapMsgRuntimeOf emit)
  match symbolDefectsW emit
    [] =>
      map
        (_ => gapEventsOfW emit)
        (checkCheckedFragment !emit.symbols !emit.callCoverage text)
    defects => Err defects

emitFnsGapsW : Prog -> Ref (List (List String)) -> List CBind -> Unit
emitFnsGapsW prog fragments xs0 = go xs0
  where
    go [] = ()
    go ((CBind name cs site bid) :: rest) =
      let lines =
        emitRefFnBind
          (progWithCensus ("fn " ++ name) prog)
          (CBind name cs site bid)
      fragments := lines :: !fragments
      go rest

emitImplsGapsW : Prog -> Ref (List (List String)) -> List ImplG -> Unit
emitImplsGapsW prog fragments xs0 = go xs0
  where
    go [] = ()
    go ((g@(ImplG method headTag _ _ _ _)) :: rest) =
      let lines =
        emitImplGroup (progWithCensus "impl \{method}@\{headTag}" prog) g
      fragments := lines :: !fragments
      go rest

emitValsGapsW : Prog -> Ref (List (List String)) -> List CBind -> Unit
emitValsGapsW prog fragments xs0 = go xs0
  where
    go [] = ()
    go (b :: rest) =
      let lines = emitRefValInit (progWithCensus ("val " ++ bindName b) prog) b
      fragments := lines :: !fragments
      go rest

oneGlobalI32 : String -> String
oneGlobalI32 n = "  (global $" ++ userGlobalW n ++ " (mut i64) (i64.const 0))"

emitRefProgram : Prog ->
  EmitPlan ->
  List CBind ->
  Result (List SymbolDefect) String
emitRefProgram prog plan groups =
  let header = preambleHeadLines
  let physical = physicalPlanW plan
  let imports = plannedImportLines physical.imports
  let valNames = collectValNames groups
  -- set before any function is emitted, which reads them
  let dispGroups = plan.dispGroups
  (progEmit prog).wDispGroups := dispGroups
  let rngGlobal =
    if (progEmit prog).useRng.value then rngStateGlobalLines else []
  let dispGlobals = flatMap wDispGlobalLines dispGroups
  let globals =
    rngGlobal
      ++ dispGlobals
      ++ map (if rawProgramW prog then oneGlobalI32 else oneGlobalRef) valNames
  seedSymbolsW
    prog
    { physical | helpers = filterList (/= "closApplyLines") physical.helpers }
    ((if isEmptyL rngGlobal then
        []
      else
        [symNameW rngStateW, symNameW rngSeededW])
      ++ flatMap wDispGlobalNames dispGroups
      ++ map userGlobalW valNames)
  let fns = flatMap (emitRefFnBind prog) (userFnBinds groups)
  let implFns = emitImplFns prog
  let initLines = emitRefInit prog plan groups
  let startLines = emitRefStart prog plan
  -- every body is written: the closure types and runtime are those they use
  let physical = { physical | closureUse = !(progEmit prog).closureUse }
  let reach = WC.closureReach physical.closureUse
  if hasWasmHelper physical "closApplyLines" then
    declareClosuresW (progEmit prog) physical reach
  let typeSection =
    if rawProgramW prog then
      [
        "  (rec", "    (type $boxint (sub final (struct (field i64))))",
        "    (type $float (sub final (struct (field f64))))", "  )"
      ]
    else
      emitTypeSection prog reach
  let lifted =
    if progUseClos prog then
      flatMap (x => x) (reverseL (progEmit prog).liftedDefinitions.value)
    else
      []
  let elemDecl =
    if progUseClos prog then [emitElemDeclare (progEmit prog)] else []
  let runtime =
    plannedHelperLines
      (target count =>
        callFnAtW (progEmit prog) trapOriginW CallValueW target count)
      (target count =>
        callFnAtW (progEmit prog) trapOriginW CallTailW target count)
      physical
      (map
        ((id, path) => (id, strBytesW path))
        (identityW (progEmit prog)).orderedFiles)
  let dataSegs = emitDataSegs (progEmit prog)
  -- read once every body is written, which is what makes them; so are the trap messages
  let constClosGlobals = wConstClosGlobalLines (progEmit prog)
  let trapMsgRt = trapMsgRuntimeOf (progEmit prog)
  match symbolDefectsW (progEmit prog)
    [] =>
      Ok
        (joinNl
          (header
            ++ typeSection
            ++ imports
            ++ elemDecl
            ++ globals
            ++ constClosGlobals
            ++ stringGlobalLines (progEmit prog)
            ++ fns
            ++ implFns
            ++ lifted
            ++ runtime
            ++ dataSegs
            ++ initLines
            ++ startLines
            ++ trapMsgRt
            ++ [")"]))
    defects => Err defects

-- the functions whose references the module takes: `ref.func` is only valid of a declared
-- one
emitElemDeclare : WasmEmit -> String
emitElemDeclare emit =
  let names = map ("$" ++ _) (elemNames !emit.symbols)
  "  (elem declare func " ++ joinWith " " names ++ ")"

oneGlobalRef : String -> String
oneGlobalRef n =
  "  (global $" ++ userGlobalW n ++ " (mut (ref null eq)) (ref.null eq))"

-- The program entry, shared by both init shapes.  `mdk_entry_split` marks a
-- module whose `start` does not run `main`: a host that finds `mdk_main` without
-- it holds a module whose `start` already runs `main`, and calling `mdk_main`
-- would run the program twice, so the hosts refuse such a module.
entryExports : List String
entryExports = [
  "  (export \"mdk_main\" (func $__main))",
  "  (func $__entry_split)",
  "  (export \"mdk_entry_split\" (func $__entry_split))",
]

-- Value initialisation is strict: each module with a value has one `$f.init.<module>`
-- function that stores its values in the module order's sequence, and `$__init`, the
-- module's `start`, calls them in `GlobalInitPlan.moduleOrder` order, prelude first.
-- `start` keeps them rather than `mdk_main` because a host re-enters `mdk_main` on one
-- instance (playground/compile.mjs), and the initialisers must run once.  A panic or an
-- `exit` in an initialiser is a throw out of the instantiating call.
emitRefInit : Prog -> EmitPlan -> List CBind -> List String
emitRefInit prog plan groups =
  let rows = initialisedModules plan.globalInit
  let bindMap = bindNameMap groups
  let mainProg = progWithOrigin "main" (progInFn prog)
  each
    (f => defineFnW (progWithOrigin "module" prog) f (FuncParams 0))
    ("__main"
      :: "__entry_split"
      :: "__init"
      :: map (row => moduleInitW row.module) rows)
  let moduleFns = flatMap (emitRefModuleInit prog bindMap) rows
  let mainLines = emitRefMain mainProg plan groups
  let mainBodies = match findMain prog groups
    Some body => [body]
    None => []
  let mainLocals =
    if rawProgramW prog then [] else flatMap collectExprLocals mainBodies
  let mainLocalDecls = map (l => "  " ++ localDeclRef l) (dedup mainLocals)
  let mainScratch = map ("  " ++ _) (scratchLocalDecls mainProg)
  -- `start` runs only the value initialisers; `main` is the exported
  -- `mdk_main`, which every host calls after instantiation.  A module
  -- instantiated without that call runs no `main`.  A suspending
  -- import (JSPI) cannot be reached from `start`, and a host may re-enter
  -- `mdk_main` on one instance (playground/compile.mjs keeps the compiler's
  -- top-level memo Refs alive across analyze calls that way).
  ["  (func $__main"]
    ++ numericDeclsW mainProg
    ++ rawScratchW mainProg
    ++ mainLocalDecls
    ++ mainScratch
    ++ mainLines
    ++ ["  )"]
    ++ entryExports
    ++ moduleFns

-- The module's `start`.  Its string literals are every one the bodies emitted so far
-- read, so it is written after all of them.
emitRefStart : Prog -> EmitPlan -> List String
emitRefStart prog plan =
  ["  (func $__init"]
    ++ stringInitLines (progEmit prog)
    ++ map
      (row =>
        "    "
          ++ callFnW
            (progWithOrigin "module" prog)
            CallValueW
            (moduleInitW row.module)
            0)
      (initialisedModules plan.globalInit)
    ++ ["  )", "  (start $__init)"]

emitRefModuleInit : Prog -> OrdMap CBind -> ModuleInit -> List String
emitRefModuleInit prog bindMap row =
  let initProg = progWithOrigin "value initialization" (progInFn prog)
  let binds = moduleInitBinds bindMap row.values
  let valInit = flatMap (emitRefValInit initProg) binds
  let valLocals =
    if rawProgramW prog then [] else flatMap collectBindLocals binds
  let localDecls = map (l => "  " ++ localDeclRef l) (dedup valLocals)
  let scratch = map ("  " ++ _) (scratchLocalDecls initProg)
  ["  (func $" ++ moduleInitW row.module]
    ++ numericDeclsW initProg
    ++ rawScratchW initProg
    ++ localDecls
    ++ scratch
    ++ valInit
    ++ ["  )"]

emitRefValInit : Prog -> CBind -> List String
emitRefValInit outer (CBind name [CClause [] body] bindLoc _) =
  -- Every value shares the one `$__init` body, so the local slots and types
  -- must stay the encloser's; `progForBinding` would restart them per value.
  let prog = progWithFnCtx outer { progFnCtx outer |
    binding = name,
    origin = bindingOrigin name bindLoc,
  }
  let instrs = emitRefExpr prog envEmpty 0 body
  indent instrs
    ++ ["    " ++ globalW prog "global.set" ("$" ++ userGlobalW name)]
emitRefValInit prog _ = gapLP prog "value binding must be a nullary clause"

-- `main`, and the print of its value where it has a printable one
emitRefMain : Prog -> EmitPlan -> List CBind -> List String
emitRefMain prog plan groups = match findMain prog groups
  Some body =>
    let value = emitValueW prog envEmpty 0 body
    let instrs = valueLines value
    if rawProgramW prog then
      indent instrs ++ printFor prog (rawPrintKindW (valueRepr value))
    else
      emitBoxedMainW prog plan groups body instrs
  None => missLP prog "no `main` binding"

emitBoxedMainW : Prog ->
  EmitPlan ->
  List CBind ->
  CExpr ->
  List String ->
  List String
emitBoxedMainW prog plan groups body instrs =
  -- A main stamped `Unit` is Unit whatever its body's shape, and one stamped
  -- with a printable scalar prints as that scalar: the structural read below is
  -- only for a main with no stamp of its own (an untyped lowering stamps every
  -- binder `RTValue`).  The typechecker's Float hint overrides a body whose
  -- result is a polymorphic return (`main = fold (acc x => acc + x) 0.0 [..]`).
  let k =
    if planEntryMainIsUnit plan
      || mainStamp prog == RTUnit
      || mainBodyIsUnit prog (cafBodies groups) body then
      WUnit
    else if planEntryMainIsFloat plan then
      WFloat
    else
      stampPrintKind (mainPrintStamp prog body)
  match k
    WUnit => indent instrs ++ ["    drop"]
    _ => indent instrs ++ refPrintFor prog k

findMain : Prog -> List CBind -> Option CExpr
findMain _ [] = None
findMain _ ((CBind "main" [CClause [] body] _ _) :: _) = Some body
findMain prog ((CBind "main" _ _ _) :: _) =
  gapOr prog "`main` must be a nullary value (main = ...)" None
findMain prog (_ :: rest) = findMain prog rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" true))))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "valueLines" false) (mem "valueRepr" false))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "censusWasmDemand" false))))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "hasWasmHelper" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "isValBind" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "envEmpty" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "ctorFloatFieldIndex" false))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("backend" "global_plan") ((mem "ModuleInit" true) (mem "initialisedModules" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "requirementFacts" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "coreDefectMessage" false) (mem "findingBinding" false) (mem "renderExternFinding" false) (mem "renderExternRefusal" false) (mem "validateForEmission" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "joinNl" false) (mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" true) (mem "planEntryMainIsFloat" false) (mem "planEntryMainIsUnit" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindNameMap" false) (mem "bindingOrigin" false) (mem "moduleInitBinds" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "WasmShape" true) (mem "elemNames" false))))
(DUse false (UseGroup ("backend" "wasm_text_coverage") ((mem "CoveragePolicy" true) (mem "checkCheckedFragment" false) (mem "finishCheckedText" false))))
(DUse false (UseGroup ("backend" "wasm_preamble") ((mem "plannedHelperLines" false) (mem "plannedImportLines" false) (mem "preambleHeadLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_random") ((mem "rngStateGlobalLines" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "moduleInitW" false) (mem "symNameW" false) (mem "userGlobalW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "ImplG" true))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WGapMode" true) (mem "WasmEmit" true) (mem "freshWasmEmit" false) (mem "gapEventsOfW" false) (mem "physicalPlanW" false) (mem "seedPhysicalW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "collectValNames" false) (mem "makeProg" false) (mem "progEmit" false) (mem "progFnCtx" false) (mem "progImplGroups" false) (mem "progInFn" false) (mem "progUseClos" false) (mem "progWithCensus" false) (mem "progWithFnCtx" false) (mem "progWithOrigin" false) (mem "rawProgramW" false) (mem "userFnBinds" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false) (mem "gapOr" false) (mem "missLP" false) (mem "noteGapAtW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "declareClosuresW" false) (mem "defineFnW" false) (mem "globalW" false) (mem "seedSymbolsW" false) (mem "symbolDefectsW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnAtW" false) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "wConstClosGlobalLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_types") ((mem "emitTypeSection" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "collectBindLocals" false) (mem "collectExprLocals" false) (mem "localDeclRef" false) (mem "numericDeclsW" false) (mem "rawScratchW" false) (mem "scratchLocalDecls" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "emitDataSegs" false) (mem "strBytesW" false) (mem "stringGlobalLines" false) (mem "stringInitLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "identityW" false) (mem "trapMsgRuntimeOf" false) (mem "trapOriginW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_tmc") ((mem "wDispGlobalLines" false) (mem "wDispGlobalNames" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_scalars") ((mem "rngSeededW" false) (mem "rngStateW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_expr") ((mem "emitRefExpr" false) (mem "emitValueW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_main_value") ((mem "WTy" true) (mem "cafBodies" false) (mem "mainBodyIsUnit" false) (mem "mainPrintStamp" false) (mem "mainStamp" false) (mem "printFor" false) (mem "rawPrintKindW" false) (mem "refPrintFor" false) (mem "stampPrintKind" false))))
(DUse false (UseGroup ("backend" "wasm_emit_functions") ((mem "emitImplFns" false) (mem "emitImplGroup" false) (mem "emitRefFnBind" false))))
(DData Private "WasmEmitInputData" () ((variant "WasmEmitInputData" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "RuntimeExternDomain") (TyCon "ManifestRequirement")))) ())
(DTypeAlias true "WasmEmitInput" () (TyCon "WasmEmitInputData"))
(DTypeSig true "makeWasmEmitInput" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "WasmEmitInput")))))
(DFunDef false "makeWasmEmitInput" ((PVar "requirement") (PVar "domain") (PVar "ctorFieldTypes")) (EApp (EApp (EApp (EVar "WasmEmitInputData") (EApp (EVar "ctorFloatFieldIndex") (EVar "ctorFieldTypes"))) (EVar "domain")) (EVar "requirement")))
(DTypeSig true "inputRuntimeExternsW" (TyFun (TyCon "WasmEmitInput") (TyCon "RuntimeExternDomain")))
(DFunDef false "inputRuntimeExternsW" ((PCon "WasmEmitInputData" PWild (PVar "names") PWild)) (EVar "names"))
(DTypeSig true "inputCtorFloatFieldsW" (TyFun (TyCon "WasmEmitInput") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "inputCtorFloatFieldsW" ((PCon "WasmEmitInputData" (PVar "fields") PWild PWild)) (EVar "fields"))
(DTypeSig false "inputManifestRequirementW" (TyFun (TyCon "WasmEmitInput") (TyCon "ManifestRequirement")))
(DFunDef false "inputManifestRequirementW" ((PCon "WasmEmitInputData" PWild PWild (PVar "requirement"))) (EVar "requirement"))
(DTypeSig true "emitProgram" (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))
(DFunDef false "emitProgram" ((PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EApp (EApp (EVar "emitProgramWith") (EApp (EVar "freshWasmEmit") (EVar "WGapStrict"))) (EVar "input")) (EVar "plan")) (EVar "cp")))
(DTypeSig true "emitProgramUnchecked" (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))
(DFunDef false "emitProgramUnchecked" ((PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EApp (EApp (EVar "emitProgramWith") (ERecordUpdate (EApp (EVar "freshWasmEmit") (EVar "WGapStrict")) ((fa "completionChecked" (EVar "False"))))) (EVar "input")) (EVar "plan")) (EVar "cp")))
(DTypeSig true "emitProgramRecord" (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitProgramRecord" ((PVar "input") (PVar "plan") (PVar "cp")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "freshWasmEmit") (EVar "WGapRecord"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EVar "text") (EApp (EVar "gapEventsOfW") (EVar "emit"))))) (EApp (EApp (EApp (EApp (EVar "emitProgramWith") (EVar "emit")) (EVar "input")) (EVar "plan")) (EVar "cp"))))))
(DTypeSig false "emitProgramWith" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String")))))))
(DFunDef false "emitProgramWith" ((PVar "emit0") (PVar "input") (PVar "plan") (PVar "cp")) (ELet false (PVar "emit") (EApp (EApp (EVar "withPlan") (EVar "plan")) (EVar "emit0")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitCheckedProgram") (EVar "emit")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (ELam ((PVar "text")) (EApp (EApp (EApp (EApp (EVar "finishCheckedText") (EApp (EVar "RecordedGaps") (EUnOp "!" (EFieldAccess (EVar "emit") "gapSymbols")))) (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EUnOp "!" (EFieldAccess (EVar "emit") "callCoverage"))) (EVar "text"))))))
(DTypeSig false "emitCheckedProgram" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String")))))))
(DFunDef false "emitCheckedProgram" ((PVar "emit") (PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseUnprovidedExternsW") (EVar "emit")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoExpr (EApp (EApp (EVar "seedPhysicalW") (EVar "emit")) (EApp (EVar "physicalPlanW") (EVar "plan")))) (DoExpr (EApp (EApp (EApp (EVar "emitRefProgram") (EApp (EApp (EApp (EVar "makeProg") (EVar "emit")) (EVar "plan")) (EVar "cp"))) (EVar "plan")) (EVar "groups")))))
(DTypeSig false "refuseUnprovidedExternsW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyCon "Unit"))))))
(DFunDef false "refuseUnprovidedExternsW" ((PVar "emit") (PVar "input") (PVar "plan") (PVar "cp")) (EBlock (DoLet false false (PVar "validation") (EApp (EApp (EApp (EApp (EApp (EVar "validateForEmission") (EVar "WasmBackend")) (EApp (EVar "inputRuntimeExternsW") (EVar "input"))) (EApp (EVar "inputManifestRequirementW") (EVar "input"))) (EVar "plan")) (EVar "cp"))) (DoExpr (EMatch (EFieldAccess (EVar "validation") "defects") (arm (PCons (PVar "bad") PWild) () (EApp (EVar "panic") (EApp (EVar "coreDefectMessage") (EVar "bad")))) (arm (PList) () (EMatch (EFieldAccess (EVar "validation") "externFindings") (arm (PList) () (ELit LUnit)) (arm (PVar "findings") () (EMatch (EFieldAccess (EVar "emit") "gapMode") (arm (PCon "WGapStrict") () (EApp (EVar "panic") (EApp (EVar "renderExternRefusal") (EVar "findings")))) (arm (PCon "WGapRecord") () (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "noteGapAtW") (EVar "emit")) (EApp (EVar "findingBinding") (EVar "f"))) (EApp (EVar "renderExternFinding") (EVar "f"))))) (EVar "findings")))))))))))
(DTypeSig false "withPlan" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "WasmEmit") (TyCon "WasmEmit"))))
(DFunDef false "withPlan" ((PVar "plan") (PVar "emit")) (ERecordUpdate (EVar "emit") ((fa "externFacts" (EApp (EVar "requirementFacts") (EFieldAccess (EVar "plan") "externRequirements"))) (fa "physical" (EFieldAccess (EVar "plan") "wasmPhysical")) (fa "identity" (EApp (EVar "toOption") (EFieldAccess (EVar "plan") "identity"))))))
(DTypeSig true "emitProgramGaps" (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitProgramGaps" ((PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "freshWasmEmit") (EVar "WGapRecord"))) (DoLet false false (PVar "emit") (ERecordUpdate (EApp (EApp (EVar "withPlan") (EVar "plan")) (EVar "emit")) ((fa "closureChecked" (EVar "False"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseUnprovidedExternsW") (EVar "emit")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoExpr (EApp (EApp (EVar "seedPhysicalW") (EVar "emit")) (EApp (EVar "physicalPlanW") (EVar "plan")))) (DoLet false false (PVar "emit") (ERecordUpdate (EVar "emit") ((fa "physical" (EApp (EVar "Some") (EApp (EVar "censusWasmDemand") (EApp (EVar "physicalPlanW") (EVar "plan")))))))) (DoLet false false (PVar "prog") (EApp (EApp (EApp (EVar "makeProg") (EVar "emit")) (EVar "plan")) (EVar "cp"))) (DoExpr (EApp (EApp (EApp (EVar "seedSymbolsW") (EVar "prog")) (EApp (EVar "censusWasmDemand") (EApp (EVar "physicalPlanW") (EVar "plan")))) (EListLit))) (DoLet false false (PVar "fragments") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "emitFnsGapsW") (EVar "prog")) (EVar "fragments")) (EApp (EVar "userFnBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EApp (EVar "emitImplsGapsW") (EVar "prog")) (EVar "fragments")) (EApp (EVar "progImplGroups") (EVar "prog")))) (DoExpr (EApp (EApp (EApp (EVar "emitValsGapsW") (EVar "prog")) (EVar "fragments")) (EApp (EApp (EVar "filterList") (EVar "isValBind")) (EVar "groups")))) (DoLet false false (PVar "lifted") (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EVar "x"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "liftedDefinitions"))))) (DoLet false false (PVar "text") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EVar "x"))) (EApp (EVar "reverseL") (EUnOp "!" (EVar "fragments")))) (EVar "lifted")) (EApp (EVar "trapMsgRuntimeOf") (EVar "emit"))))) (DoExpr (EMatch (EApp (EVar "symbolDefectsW") (EVar "emit")) (arm (PList) () (EApp (EApp (EVar "map") (ELam (PWild) (EApp (EVar "gapEventsOfW") (EVar "emit")))) (EApp (EApp (EApp (EVar "checkCheckedFragment") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EUnOp "!" (EFieldAccess (EVar "emit") "callCoverage"))) (EVar "text")))) (arm (PVar "defects") () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig false "emitFnsGapsW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "emitFnsGapsW" ((PVar "prog") (PVar "fragments") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "CBind" (PVar "name") (PVar "cs") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "emitRefFnBind") (EApp (EApp (EVar "progWithCensus") (EBinOp "++" (ELit (LString "fn ")) (EVar "name"))) (EVar "prog"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "cs")) (EVar "site")) (EVar "bid")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fragments")) (EBinOp "::" (EVar "lines") (EUnOp "!" (EVar "fragments"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "emitImplsGapsW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "ImplG")) (TyCon "Unit")))))
(DFunDef false "emitImplsGapsW" ((PVar "prog") (PVar "fragments") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PAs "g" (PCon "ImplG" (PVar "method") (PVar "headTag") PWild PWild PWild PWild)) (PVar "rest"))) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "emitImplGroup") (EApp (EApp (EVar "progWithCensus") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EVar "headTag"))) (ELit (LString "")))) (EVar "prog"))) (EVar "g"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fragments")) (EBinOp "::" (EVar "lines") (EUnOp "!" (EVar "fragments"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "emitValsGapsW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "emitValsGapsW" ((PVar "prog") (PVar "fragments") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "b") (PVar "rest"))) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "emitRefValInit") (EApp (EApp (EVar "progWithCensus") (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "bindName") (EVar "b")))) (EVar "prog"))) (EVar "b"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fragments")) (EBinOp "::" (EVar "lines") (EUnOp "!" (EVar "fragments"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "oneGlobalI32" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneGlobalI32" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global $")) (EApp (EVar "userGlobalW") (EVar "n"))) (ELit (LString " (mut i64) (i64.const 0))"))))
(DTypeSig false "emitRefProgram" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))
(DFunDef false "emitRefProgram" ((PVar "prog") (PVar "plan") (PVar "groups")) (EBlock (DoLet false false (PVar "header") (EVar "preambleHeadLines")) (DoLet false false (PVar "physical") (EApp (EVar "physicalPlanW") (EVar "plan"))) (DoLet false false (PVar "imports") (EApp (EVar "plannedImportLines") (EFieldAccess (EVar "physical") "imports"))) (DoLet false false (PVar "valNames") (EApp (EVar "collectValNames") (EVar "groups"))) (DoLet false false (PVar "dispGroups") (EFieldAccess (EVar "plan") "dispGroups")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "wDispGroups")) (EVar "dispGroups"))) (DoLet false false (PVar "rngGlobal") (EIf (EFieldAccess (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "useRng") "value") (EVar "rngStateGlobalLines") (EListLit))) (DoLet false false (PVar "dispGlobals") (EApp (EApp (EVar "flatMap") (EVar "wDispGlobalLines")) (EVar "dispGroups"))) (DoLet false false (PVar "globals") (EBinOp "++" (EBinOp "++" (EVar "rngGlobal") (EVar "dispGlobals")) (EApp (EApp (EVar "map") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EVar "oneGlobalI32") (EVar "oneGlobalRef"))) (EVar "valNames")))) (DoExpr (EApp (EApp (EApp (EVar "seedSymbolsW") (EVar "prog")) (ERecordUpdate (EVar "physical") ((fa "helpers" (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "closApplyLines"))))) (EFieldAccess (EVar "physical") "helpers")))))) (EBinOp "++" (EBinOp "++" (EIf (EApp (EVar "isEmptyL") (EVar "rngGlobal")) (EListLit) (EListLit (EApp (EVar "symNameW") (EVar "rngStateW")) (EApp (EVar "symNameW") (EVar "rngSeededW")))) (EApp (EApp (EVar "flatMap") (EVar "wDispGlobalNames")) (EVar "dispGroups"))) (EApp (EApp (EVar "map") (EVar "userGlobalW")) (EVar "valNames"))))) (DoLet false false (PVar "fns") (EApp (EApp (EVar "flatMap") (EApp (EVar "emitRefFnBind") (EVar "prog"))) (EApp (EVar "userFnBinds") (EVar "groups")))) (DoLet false false (PVar "implFns") (EApp (EVar "emitImplFns") (EVar "prog"))) (DoLet false false (PVar "initLines") (EApp (EApp (EApp (EVar "emitRefInit") (EVar "prog")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "startLines") (EApp (EApp (EVar "emitRefStart") (EVar "prog")) (EVar "plan"))) (DoLet false false (PVar "physical") (ERecordUpdate (EVar "physical") ((fa "closureUse" (EUnOp "!" (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "closureUse")))))) (DoLet false false (PVar "reach") (EApp (EVar "WC.closureReach") (EFieldAccess (EVar "physical") "closureUse"))) (DoExpr (EIf (EApp (EApp (EVar "hasWasmHelper") (EVar "physical")) (ELit (LString "closApplyLines"))) (EApp (EApp (EApp (EVar "declareClosuresW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "physical")) (EVar "reach")) (ELit LUnit))) (DoLet false false (PVar "typeSection") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EListLit (ELit (LString "  (rec")) (ELit (LString "    (type $boxint (sub final (struct (field i64))))")) (ELit (LString "    (type $float (sub final (struct (field f64))))")) (ELit (LString "  )"))) (EApp (EApp (EVar "emitTypeSection") (EVar "prog")) (EVar "reach")))) (DoLet false false (PVar "lifted") (EIf (EApp (EVar "progUseClos") (EVar "prog")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EVar "x"))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "liftedDefinitions") "value"))) (EListLit))) (DoLet false false (PVar "elemDecl") (EIf (EApp (EVar "progUseClos") (EVar "prog")) (EListLit (EApp (EVar "emitElemDeclare") (EApp (EVar "progEmit") (EVar "prog")))) (EListLit))) (DoLet false false (PVar "runtime") (EApp (EApp (EApp (EApp (EVar "plannedHelperLines") (ELam ((PVar "target") (PVar "count")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "trapOriginW")) (EVar "CallValueW")) (EVar "target")) (EVar "count")))) (ELam ((PVar "target") (PVar "count")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "trapOriginW")) (EVar "CallTailW")) (EVar "target")) (EVar "count")))) (EVar "physical")) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "id") (PVar "path"))) (ETuple (EVar "id") (EApp (EVar "strBytesW") (EVar "path"))))) (EFieldAccess (EApp (EVar "identityW") (EApp (EVar "progEmit") (EVar "prog"))) "orderedFiles")))) (DoLet false false (PVar "dataSegs") (EApp (EVar "emitDataSegs") (EApp (EVar "progEmit") (EVar "prog")))) (DoLet false false (PVar "constClosGlobals") (EApp (EVar "wConstClosGlobalLines") (EApp (EVar "progEmit") (EVar "prog")))) (DoLet false false (PVar "trapMsgRt") (EApp (EVar "trapMsgRuntimeOf") (EApp (EVar "progEmit") (EVar "prog")))) (DoExpr (EMatch (EApp (EVar "symbolDefectsW") (EApp (EVar "progEmit") (EVar "prog"))) (arm (PList) () (EApp (EVar "Ok") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "header") (EVar "typeSection")) (EVar "imports")) (EVar "elemDecl")) (EVar "globals")) (EVar "constClosGlobals")) (EApp (EVar "stringGlobalLines") (EApp (EVar "progEmit") (EVar "prog")))) (EVar "fns")) (EVar "implFns")) (EVar "lifted")) (EVar "runtime")) (EVar "dataSegs")) (EVar "initLines")) (EVar "startLines")) (EVar "trapMsgRt")) (EListLit (ELit (LString ")"))))))) (arm (PVar "defects") () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig false "emitElemDeclare" (TyFun (TyCon "WasmEmit") (TyCon "String")))
(DFunDef false "emitElemDeclare" ((PVar "emit")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "$")) (EVar "$sec$s")))) (EApp (EVar "elemNames") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "  (elem declare func ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "names"))) (ELit (LString ")"))))))
(DTypeSig false "oneGlobalRef" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneGlobalRef" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global $")) (EApp (EVar "userGlobalW") (EVar "n"))) (ELit (LString " (mut (ref null eq)) (ref.null eq))"))))
(DTypeSig false "entryExports" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "entryExports" () (EListLit (ELit (LString "  (export \"mdk_main\" (func $__main))")) (ELit (LString "  (func $__entry_split)")) (ELit (LString "  (export \"mdk_entry_split\" (func $__entry_split))"))))
(DTypeSig false "emitRefInit" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefInit" ((PVar "prog") (PVar "plan") (PVar "groups")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit"))) (DoLet false false (PVar "bindMap") (EApp (EVar "bindNameMap") (EVar "groups"))) (DoLet false false (PVar "mainProg") (EApp (EApp (EVar "progWithOrigin") (ELit (LString "main"))) (EApp (EVar "progInFn") (EVar "prog")))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "defineFnW") (EApp (EApp (EVar "progWithOrigin") (ELit (LString "module"))) (EVar "prog"))) (EVar "f")) (EApp (EVar "FuncParams") (ELit (LInt 0)))))) (EBinOp "::" (ELit (LString "__main")) (EBinOp "::" (ELit (LString "__entry_split")) (EBinOp "::" (ELit (LString "__init")) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EApp (EVar "moduleInitW") (EFieldAccess (EVar "row") "module")))) (EVar "rows"))))))) (DoLet false false (PVar "moduleFns") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "emitRefModuleInit") (EVar "prog")) (EVar "bindMap"))) (EVar "rows"))) (DoLet false false (PVar "mainLines") (EApp (EApp (EApp (EVar "emitRefMain") (EVar "mainProg")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "mainBodies") (EMatch (EApp (EApp (EVar "findMain") (EVar "prog")) (EVar "groups")) (arm (PCon "Some" (PVar "body")) () (EListLit (EVar "body"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "mainLocals") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EListLit) (EApp (EApp (EVar "flatMap") (EVar "collectExprLocals")) (EVar "mainBodies")))) (DoLet false false (PVar "mainLocalDecls") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "localDeclRef") (EVar "l"))))) (EApp (EVar "dedup") (EVar "mainLocals")))) (DoLet false false (PVar "mainScratch") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EVar "scratchLocalDecls") (EVar "mainProg")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $__main"))) (EApp (EVar "numericDeclsW") (EVar "mainProg"))) (EApp (EVar "rawScratchW") (EVar "mainProg"))) (EVar "mainLocalDecls")) (EVar "mainScratch")) (EVar "mainLines")) (EListLit (ELit (LString "  )")))) (EVar "entryExports")) (EVar "moduleFns")))))
(DTypeSig false "emitRefStart" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitRefStart" ((PVar "prog") (PVar "plan")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $__init"))) (EApp (EVar "stringInitLines") (EApp (EVar "progEmit") (EVar "prog")))) (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EApp (EVar "callFnW") (EApp (EApp (EVar "progWithOrigin") (ELit (LString "module"))) (EVar "prog"))) (EVar "CallValueW")) (EApp (EVar "moduleInitW") (EFieldAccess (EVar "row") "module"))) (ELit (LInt 0)))))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit")))) (EListLit (ELit (LString "  )")) (ELit (LString "  (start $__init)")))))
(DTypeSig false "emitRefModuleInit" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "ModuleInit") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefModuleInit" ((PVar "prog") (PVar "bindMap") (PVar "row")) (EBlock (DoLet false false (PVar "initProg") (EApp (EApp (EVar "progWithOrigin") (ELit (LString "value initialization"))) (EApp (EVar "progInFn") (EVar "prog")))) (DoLet false false (PVar "binds") (EApp (EApp (EVar "moduleInitBinds") (EVar "bindMap")) (EFieldAccess (EVar "row") "values"))) (DoLet false false (PVar "valInit") (EApp (EApp (EVar "flatMap") (EApp (EVar "emitRefValInit") (EVar "initProg"))) (EVar "binds"))) (DoLet false false (PVar "valLocals") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EListLit) (EApp (EApp (EVar "flatMap") (EVar "collectBindLocals")) (EVar "binds")))) (DoLet false false (PVar "localDecls") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "localDeclRef") (EVar "l"))))) (EApp (EVar "dedup") (EVar "valLocals")))) (DoLet false false (PVar "scratch") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EVar "scratchLocalDecls") (EVar "initProg")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "moduleInitW") (EFieldAccess (EVar "row") "module")))) (EApp (EVar "numericDeclsW") (EVar "initProg"))) (EApp (EVar "rawScratchW") (EVar "initProg"))) (EVar "localDecls")) (EVar "scratch")) (EVar "valInit")) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "emitRefValInit" (TyFun (TyCon "Prog") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitRefValInit" ((PVar "outer") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) (PVar "bindLoc") PWild)) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EVar "progWithFnCtx") (EVar "outer")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "outer")) ((fa "binding" (EVar "name")) (fa "origin" (EApp (EApp (EVar "bindingOrigin") (EVar "name")) (EVar "bindLoc"))))))) (DoLet false false (PVar "instrs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "envEmpty")) (ELit (LInt 0))) (EVar "body"))) (DoExpr (EBinOp "++" (EApp (EVar "indent") (EVar "instrs")) (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "userGlobalW") (EVar "name"))))))))))
(DFunDef false "emitRefValInit" ((PVar "prog") PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "value binding must be a nullary clause"))))
(DTypeSig false "emitRefMain" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefMain" ((PVar "prog") (PVar "plan") (PVar "groups")) (EMatch (EApp (EApp (EVar "findMain") (EVar "prog")) (EVar "groups")) (arm (PCon "Some" (PVar "body")) () (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EApp (EVar "emitValueW") (EVar "prog")) (EVar "envEmpty")) (ELit (LInt 0))) (EVar "body"))) (DoLet false false (PVar "instrs") (EApp (EVar "valueLines") (EVar "value"))) (DoExpr (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EBinOp "++" (EApp (EVar "indent") (EVar "instrs")) (EApp (EApp (EVar "printFor") (EVar "prog")) (EApp (EVar "rawPrintKindW") (EApp (EVar "valueRepr") (EVar "value"))))) (EApp (EApp (EApp (EApp (EApp (EVar "emitBoxedMainW") (EVar "prog")) (EVar "plan")) (EVar "groups")) (EVar "body")) (EVar "instrs")))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "no `main` binding"))))))
(DTypeSig false "emitBoxedMainW" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitBoxedMainW" ((PVar "prog") (PVar "plan") (PVar "groups") (PVar "body") (PVar "instrs")) (EBlock (DoLet false false (PVar "k") (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "planEntryMainIsUnit") (EVar "plan")) (EBinOp "==" (EApp (EVar "mainStamp") (EVar "prog")) (EVar "RTUnit"))) (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EApp (EVar "cafBodies") (EVar "groups"))) (EVar "body"))) (EVar "WUnit") (EIf (EApp (EVar "planEntryMainIsFloat") (EVar "plan")) (EVar "WFloat") (EApp (EVar "stampPrintKind") (EApp (EApp (EVar "mainPrintStamp") (EVar "prog")) (EVar "body")))))) (DoExpr (EMatch (EVar "k") (arm (PCon "WUnit") () (EBinOp "++" (EApp (EVar "indent") (EVar "instrs")) (EListLit (ELit (LString "    drop"))))) (arm PWild () (EBinOp "++" (EApp (EVar "indent") (EVar "instrs")) (EApp (EApp (EVar "refPrintFor") (EVar "prog")) (EVar "k"))))))))
(DTypeSig false "findMain" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "Option") (TyCon "CExpr")))))
(DFunDef false "findMain" (PWild (PList)) (EVar "None"))
(DFunDef false "findMain" (PWild (PCons (PCon "CBind" (PLit (LString "main")) (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild) PWild)) (EApp (EVar "Some") (EVar "body")))
(DFunDef false "findMain" ((PVar "prog") (PCons (PCon "CBind" (PLit (LString "main")) PWild PWild PWild) PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "`main` must be a nullary value (main = ...)"))) (EVar "None")))
(DFunDef false "findMain" ((PVar "prog") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findMain") (EVar "prog")) (EVar "rest")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" true))))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "valueLines" false) (mem "valueRepr" false))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "censusWasmDemand" false))))
(DUse false (UseGroup ("backend" "wasm_demand_plan") ((mem "hasWasmHelper" false))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "isValBind" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "envEmpty" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "ctorFloatFieldIndex" false))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("backend" "global_plan") ((mem "ModuleInit" true) (mem "initialisedModules" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "requirementFacts" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CProgram" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "coreDefectMessage" false) (mem "findingBinding" false) (mem "renderExternFinding" false) (mem "renderExternRefusal" false) (mem "validateForEmission" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "filterList" false) (mem "isEmptyL" false) (mem "joinNl" false) (mem "joinWith" false) (mem "reverseL" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" true) (mem "planEntryMainIsFloat" false) (mem "planEntryMainIsUnit" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindNameMap" false) (mem "bindingOrigin" false) (mem "moduleInitBinds" false))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "WasmShape" true) (mem "elemNames" false))))
(DUse false (UseGroup ("backend" "wasm_text_coverage") ((mem "CoveragePolicy" true) (mem "checkCheckedFragment" false) (mem "finishCheckedText" false))))
(DUse false (UseGroup ("backend" "wasm_preamble") ((mem "plannedHelperLines" false) (mem "plannedImportLines" false) (mem "preambleHeadLines" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_random") ((mem "rngStateGlobalLines" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "indent" false) (mem "moduleInitW" false) (mem "symNameW" false) (mem "userGlobalW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "ImplG" true))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WGapMode" true) (mem "WasmEmit" true) (mem "freshWasmEmit" false) (mem "gapEventsOfW" false) (mem "physicalPlanW" false) (mem "seedPhysicalW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "collectValNames" false) (mem "makeProg" false) (mem "progEmit" false) (mem "progFnCtx" false) (mem "progImplGroups" false) (mem "progInFn" false) (mem "progUseClos" false) (mem "progWithCensus" false) (mem "progWithFnCtx" false) (mem "progWithOrigin" false) (mem "rawProgramW" false) (mem "userFnBinds" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "gapLP" false) (mem "gapOr" false) (mem "missLP" false) (mem "noteGapAtW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "declareClosuresW" false) (mem "defineFnW" false) (mem "globalW" false) (mem "seedSymbolsW" false) (mem "symbolDefectsW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "callFnAtW" false) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "wConstClosGlobalLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_types") ((mem "emitTypeSection" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "collectBindLocals" false) (mem "collectExprLocals" false) (mem "localDeclRef" false) (mem "numericDeclsW" false) (mem "rawScratchW" false) (mem "scratchLocalDecls" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "emitDataSegs" false) (mem "strBytesW" false) (mem "stringGlobalLines" false) (mem "stringInitLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "identityW" false) (mem "trapMsgRuntimeOf" false) (mem "trapOriginW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_tmc") ((mem "wDispGlobalLines" false) (mem "wDispGlobalNames" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_scalars") ((mem "rngSeededW" false) (mem "rngStateW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_expr") ((mem "emitRefExpr" false) (mem "emitValueW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_main_value") ((mem "WTy" true) (mem "cafBodies" false) (mem "mainBodyIsUnit" false) (mem "mainPrintStamp" false) (mem "mainStamp" false) (mem "printFor" false) (mem "rawPrintKindW" false) (mem "refPrintFor" false) (mem "stampPrintKind" false))))
(DUse false (UseGroup ("backend" "wasm_emit_functions") ((mem "emitImplFns" false) (mem "emitImplGroup" false) (mem "emitRefFnBind" false))))
(DData Private "WasmEmitInputData" () ((variant "WasmEmitInputData" (ConPos (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "RuntimeExternDomain") (TyCon "ManifestRequirement")))) ())
(DTypeAlias true "WasmEmitInput" () (TyCon "WasmEmitInputData"))
(DTypeSig true "makeWasmEmitInput" (TyFun (TyCon "ManifestRequirement") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))) (TyCon "WasmEmitInput")))))
(DFunDef false "makeWasmEmitInput" ((PVar "requirement") (PVar "domain") (PVar "ctorFieldTypes")) (EApp (EApp (EApp (EVar "WasmEmitInputData") (EApp (EVar "ctorFloatFieldIndex") (EVar "ctorFieldTypes"))) (EVar "domain")) (EVar "requirement")))
(DTypeSig true "inputRuntimeExternsW" (TyFun (TyCon "WasmEmitInput") (TyCon "RuntimeExternDomain")))
(DFunDef false "inputRuntimeExternsW" ((PCon "WasmEmitInputData" PWild (PVar "names") PWild)) (EVar "names"))
(DTypeSig true "inputCtorFloatFieldsW" (TyFun (TyCon "WasmEmitInput") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "inputCtorFloatFieldsW" ((PCon "WasmEmitInputData" (PVar "fields") PWild PWild)) (EVar "fields"))
(DTypeSig false "inputManifestRequirementW" (TyFun (TyCon "WasmEmitInput") (TyCon "ManifestRequirement")))
(DFunDef false "inputManifestRequirementW" ((PCon "WasmEmitInputData" PWild PWild (PVar "requirement"))) (EVar "requirement"))
(DTypeSig true "emitProgram" (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))
(DFunDef false "emitProgram" ((PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EApp (EApp (EVar "emitProgramWith") (EApp (EVar "freshWasmEmit") (EVar "WGapStrict"))) (EVar "input")) (EVar "plan")) (EVar "cp")))
(DTypeSig true "emitProgramUnchecked" (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))
(DFunDef false "emitProgramUnchecked" ((PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EApp (EApp (EVar "emitProgramWith") (ERecordUpdate (EApp (EVar "freshWasmEmit") (EVar "WGapStrict")) ((fa "completionChecked" (EVar "False"))))) (EVar "input")) (EVar "plan")) (EVar "cp")))
(DTypeSig true "emitProgramRecord" (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitProgramRecord" ((PVar "input") (PVar "plan") (PVar "cp")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "freshWasmEmit") (EVar "WGapRecord"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EVar "text") (EApp (EVar "gapEventsOfW") (EVar "emit"))))) (EApp (EApp (EApp (EApp (EVar "emitProgramWith") (EVar "emit")) (EVar "input")) (EVar "plan")) (EVar "cp"))))))
(DTypeSig false "emitProgramWith" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String")))))))
(DFunDef false "emitProgramWith" ((PVar "emit0") (PVar "input") (PVar "plan") (PVar "cp")) (ELet false (PVar "emit") (EApp (EApp (EVar "withPlan") (EVar "plan")) (EVar "emit0")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitCheckedProgram") (EVar "emit")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (ELam ((PVar "text")) (EApp (EApp (EApp (EApp (EVar "finishCheckedText") (EApp (EVar "RecordedGaps") (EUnOp "!" (EFieldAccess (EVar "emit") "gapSymbols")))) (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EUnOp "!" (EFieldAccess (EVar "emit") "callCoverage"))) (EVar "text"))))))
(DTypeSig false "emitCheckedProgram" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String")))))))
(DFunDef false "emitCheckedProgram" ((PVar "emit") (PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild PWild))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseUnprovidedExternsW") (EVar "emit")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoExpr (EApp (EApp (EVar "seedPhysicalW") (EVar "emit")) (EApp (EVar "physicalPlanW") (EVar "plan")))) (DoExpr (EApp (EApp (EApp (EVar "emitRefProgram") (EApp (EApp (EApp (EVar "makeProg") (EVar "emit")) (EVar "plan")) (EVar "cp"))) (EVar "plan")) (EVar "groups")))))
(DTypeSig false "refuseUnprovidedExternsW" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyCon "Unit"))))))
(DFunDef false "refuseUnprovidedExternsW" ((PVar "emit") (PVar "input") (PVar "plan") (PVar "cp")) (EBlock (DoLet false false (PVar "validation") (EApp (EApp (EApp (EApp (EApp (EVar "validateForEmission") (EVar "WasmBackend")) (EApp (EVar "inputRuntimeExternsW") (EVar "input"))) (EApp (EVar "inputManifestRequirementW") (EVar "input"))) (EVar "plan")) (EVar "cp"))) (DoExpr (EMatch (EFieldAccess (EVar "validation") "defects") (arm (PCons (PVar "bad") PWild) () (EApp (EVar "panic") (EApp (EVar "coreDefectMessage") (EVar "bad")))) (arm (PList) () (EMatch (EFieldAccess (EVar "validation") "externFindings") (arm (PList) () (ELit LUnit)) (arm (PVar "findings") () (EMatch (EFieldAccess (EVar "emit") "gapMode") (arm (PCon "WGapStrict") () (EApp (EVar "panic") (EApp (EVar "renderExternRefusal") (EVar "findings")))) (arm (PCon "WGapRecord") () (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "noteGapAtW") (EVar "emit")) (EApp (EVar "findingBinding") (EVar "f"))) (EApp (EVar "renderExternFinding") (EVar "f"))))) (EVar "findings")))))))))))
(DTypeSig false "withPlan" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "WasmEmit") (TyCon "WasmEmit"))))
(DFunDef false "withPlan" ((PVar "plan") (PVar "emit")) (ERecordUpdate (EVar "emit") ((fa "externFacts" (EApp (EVar "requirementFacts") (EFieldAccess (EVar "plan") "externRequirements"))) (fa "physical" (EFieldAccess (EVar "plan") "wasmPhysical")) (fa "identity" (EApp (EVar "toOption") (EFieldAccess (EVar "plan") "identity"))))))
(DTypeSig true "emitProgramGaps" (TyFun (TyCon "WasmEmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitProgramGaps" ((PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") PWild PWild PWild PWild PWild))) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "freshWasmEmit") (EVar "WGapRecord"))) (DoLet false false (PVar "emit") (ERecordUpdate (EApp (EApp (EVar "withPlan") (EVar "plan")) (EVar "emit")) ((fa "closureChecked" (EVar "False"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "refuseUnprovidedExternsW") (EVar "emit")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoExpr (EApp (EApp (EVar "seedPhysicalW") (EVar "emit")) (EApp (EVar "physicalPlanW") (EVar "plan")))) (DoLet false false (PVar "emit") (ERecordUpdate (EVar "emit") ((fa "physical" (EApp (EVar "Some") (EApp (EVar "censusWasmDemand") (EApp (EVar "physicalPlanW") (EVar "plan")))))))) (DoLet false false (PVar "prog") (EApp (EApp (EApp (EVar "makeProg") (EVar "emit")) (EVar "plan")) (EVar "cp"))) (DoExpr (EApp (EApp (EApp (EVar "seedSymbolsW") (EVar "prog")) (EApp (EVar "censusWasmDemand") (EApp (EVar "physicalPlanW") (EVar "plan")))) (EListLit))) (DoLet false false (PVar "fragments") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "emitFnsGapsW") (EVar "prog")) (EVar "fragments")) (EApp (EVar "userFnBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EApp (EVar "emitImplsGapsW") (EVar "prog")) (EVar "fragments")) (EApp (EVar "progImplGroups") (EVar "prog")))) (DoExpr (EApp (EApp (EApp (EVar "emitValsGapsW") (EVar "prog")) (EVar "fragments")) (EApp (EApp (EVar "filterList") (EVar "isValBind")) (EVar "groups")))) (DoLet false false (PVar "lifted") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EVar "x"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "emit") "liftedDefinitions"))))) (DoLet false false (PVar "text") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EVar "x"))) (EApp (EVar "reverseL") (EUnOp "!" (EVar "fragments")))) (EVar "lifted")) (EApp (EVar "trapMsgRuntimeOf") (EVar "emit"))))) (DoExpr (EMatch (EApp (EVar "symbolDefectsW") (EVar "emit")) (arm (PList) () (EApp (EApp (EMethodRef "map") (ELam (PWild) (EApp (EVar "gapEventsOfW") (EVar "emit")))) (EApp (EApp (EApp (EVar "checkCheckedFragment") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))) (EUnOp "!" (EFieldAccess (EVar "emit") "callCoverage"))) (EVar "text")))) (arm (PVar "defects") () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig false "emitFnsGapsW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "emitFnsGapsW" ((PVar "prog") (PVar "fragments") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "CBind" (PVar "name") (PVar "cs") (PVar "site") (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "emitRefFnBind") (EApp (EApp (EVar "progWithCensus") (EBinOp "++" (ELit (LString "fn ")) (EVar "name"))) (EVar "prog"))) (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "name")) (EVar "cs")) (EVar "site")) (EVar "bid")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fragments")) (EBinOp "::" (EVar "lines") (EUnOp "!" (EVar "fragments"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "emitImplsGapsW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "ImplG")) (TyCon "Unit")))))
(DFunDef false "emitImplsGapsW" ((PVar "prog") (PVar "fragments") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PAs "g" (PCon "ImplG" (PVar "method") (PVar "headTag") PWild PWild PWild PWild)) (PVar "rest"))) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "emitImplGroup") (EApp (EApp (EVar "progWithCensus") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "impl ")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "@"))) (EApp (EVar "$core.display") (EVar "headTag"))) (ELit (LString "")))) (EVar "prog"))) (EVar "g"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fragments")) (EBinOp "::" (EVar "lines") (EUnOp "!" (EVar "fragments"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "emitValsGapsW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "emitValsGapsW" ((PVar "prog") (PVar "fragments") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "b") (PVar "rest"))) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "emitRefValInit") (EApp (EApp (EVar "progWithCensus") (EBinOp "++" (ELit (LString "val ")) (EApp (EVar "bindName") (EVar "b")))) (EVar "prog"))) (EVar "b"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "fragments")) (EBinOp "::" (EVar "lines") (EUnOp "!" (EVar "fragments"))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "oneGlobalI32" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneGlobalI32" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global $")) (EApp (EVar "userGlobalW") (EVar "n"))) (ELit (LString " (mut i64) (i64.const 0))"))))
(DTypeSig false "emitRefProgram" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))
(DFunDef false "emitRefProgram" ((PVar "prog") (PVar "plan") (PVar "groups")) (EBlock (DoLet false false (PVar "header") (EVar "preambleHeadLines")) (DoLet false false (PVar "physical") (EApp (EVar "physicalPlanW") (EVar "plan"))) (DoLet false false (PVar "imports") (EApp (EVar "plannedImportLines") (EFieldAccess (EVar "physical") "imports"))) (DoLet false false (PVar "valNames") (EApp (EVar "collectValNames") (EVar "groups"))) (DoLet false false (PVar "dispGroups") (EFieldAccess (EVar "plan") "dispGroups")) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "wDispGroups")) (EVar "dispGroups"))) (DoLet false false (PVar "rngGlobal") (EIf (EFieldAccess (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "useRng") "value") (EVar "rngStateGlobalLines") (EListLit))) (DoLet false false (PVar "dispGlobals") (EApp (EApp (EDictApp "flatMap") (EVar "wDispGlobalLines")) (EVar "dispGroups"))) (DoLet false false (PVar "globals") (EBinOp "++" (EBinOp "++" (EVar "rngGlobal") (EVar "dispGlobals")) (EApp (EApp (EMethodRef "map") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EVar "oneGlobalI32") (EVar "oneGlobalRef"))) (EVar "valNames")))) (DoExpr (EApp (EApp (EApp (EVar "seedSymbolsW") (EVar "prog")) (ERecordUpdate (EVar "physical") ((fa "helpers" (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString "closApplyLines"))))) (EFieldAccess (EVar "physical") "helpers")))))) (EBinOp "++" (EBinOp "++" (EIf (EApp (EVar "isEmptyL") (EVar "rngGlobal")) (EListLit) (EListLit (EApp (EVar "symNameW") (EVar "rngStateW")) (EApp (EVar "symNameW") (EVar "rngSeededW")))) (EApp (EApp (EDictApp "flatMap") (EVar "wDispGlobalNames")) (EVar "dispGroups"))) (EApp (EApp (EMethodRef "map") (EVar "userGlobalW")) (EVar "valNames"))))) (DoLet false false (PVar "fns") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "emitRefFnBind") (EVar "prog"))) (EApp (EVar "userFnBinds") (EVar "groups")))) (DoLet false false (PVar "implFns") (EApp (EVar "emitImplFns") (EVar "prog"))) (DoLet false false (PVar "initLines") (EApp (EApp (EApp (EVar "emitRefInit") (EVar "prog")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "startLines") (EApp (EApp (EVar "emitRefStart") (EVar "prog")) (EVar "plan"))) (DoLet false false (PVar "physical") (ERecordUpdate (EVar "physical") ((fa "closureUse" (EUnOp "!" (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "closureUse")))))) (DoLet false false (PVar "reach") (EApp (EVar "WC.closureReach") (EFieldAccess (EVar "physical") "closureUse"))) (DoExpr (EIf (EApp (EApp (EVar "hasWasmHelper") (EVar "physical")) (ELit (LString "closApplyLines"))) (EApp (EApp (EApp (EVar "declareClosuresW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "physical")) (EVar "reach")) (ELit LUnit))) (DoLet false false (PVar "typeSection") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EListLit (ELit (LString "  (rec")) (ELit (LString "    (type $boxint (sub final (struct (field i64))))")) (ELit (LString "    (type $float (sub final (struct (field f64))))")) (ELit (LString "  )"))) (EApp (EApp (EVar "emitTypeSection") (EVar "prog")) (EVar "reach")))) (DoLet false false (PVar "lifted") (EIf (EApp (EVar "progUseClos") (EVar "prog")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EVar "x"))) (EApp (EVar "reverseL") (EFieldAccess (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "liftedDefinitions") "value"))) (EListLit))) (DoLet false false (PVar "elemDecl") (EIf (EApp (EVar "progUseClos") (EVar "prog")) (EListLit (EApp (EVar "emitElemDeclare") (EApp (EVar "progEmit") (EVar "prog")))) (EListLit))) (DoLet false false (PVar "runtime") (EApp (EApp (EApp (EApp (EVar "plannedHelperLines") (ELam ((PVar "target") (PVar "count")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "trapOriginW")) (EVar "CallValueW")) (EVar "target")) (EDictApp "count")))) (ELam ((PVar "target") (PVar "count")) (EApp (EApp (EApp (EApp (EApp (EVar "callFnAtW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "trapOriginW")) (EVar "CallTailW")) (EVar "target")) (EDictApp "count")))) (EVar "physical")) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "id") (PVar "path"))) (ETuple (EVar "id") (EApp (EVar "strBytesW") (EVar "path"))))) (EFieldAccess (EApp (EVar "identityW") (EApp (EVar "progEmit") (EVar "prog"))) "orderedFiles")))) (DoLet false false (PVar "dataSegs") (EApp (EVar "emitDataSegs") (EApp (EVar "progEmit") (EVar "prog")))) (DoLet false false (PVar "constClosGlobals") (EApp (EVar "wConstClosGlobalLines") (EApp (EVar "progEmit") (EVar "prog")))) (DoLet false false (PVar "trapMsgRt") (EApp (EVar "trapMsgRuntimeOf") (EApp (EVar "progEmit") (EVar "prog")))) (DoExpr (EMatch (EApp (EVar "symbolDefectsW") (EApp (EVar "progEmit") (EVar "prog"))) (arm (PList) () (EApp (EVar "Ok") (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "header") (EVar "typeSection")) (EVar "imports")) (EVar "elemDecl")) (EVar "globals")) (EVar "constClosGlobals")) (EApp (EVar "stringGlobalLines") (EApp (EVar "progEmit") (EVar "prog")))) (EVar "fns")) (EVar "implFns")) (EVar "lifted")) (EVar "runtime")) (EVar "dataSegs")) (EVar "initLines")) (EVar "startLines")) (EVar "trapMsgRt")) (EListLit (ELit (LString ")"))))))) (arm (PVar "defects") () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig false "emitElemDeclare" (TyFun (TyCon "WasmEmit") (TyCon "String")))
(DFunDef false "emitElemDeclare" ((PVar "emit")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "$")) (EVar "$sec$s")))) (EApp (EVar "elemNames") (EUnOp "!" (EFieldAccess (EVar "emit") "symbols"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "  (elem declare func ")) (EApp (EApp (EVar "joinWith") (ELit (LString " "))) (EVar "names"))) (ELit (LString ")"))))))
(DTypeSig false "oneGlobalRef" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "oneGlobalRef" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "  (global $")) (EApp (EVar "userGlobalW") (EVar "n"))) (ELit (LString " (mut (ref null eq)) (ref.null eq))"))))
(DTypeSig false "entryExports" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "entryExports" () (EListLit (ELit (LString "  (export \"mdk_main\" (func $__main))")) (ELit (LString "  (func $__entry_split)")) (ELit (LString "  (export \"mdk_entry_split\" (func $__entry_split))"))))
(DTypeSig false "emitRefInit" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefInit" ((PVar "prog") (PVar "plan") (PVar "groups")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit"))) (DoLet false false (PVar "bindMap") (EApp (EVar "bindNameMap") (EVar "groups"))) (DoLet false false (PVar "mainProg") (EApp (EApp (EVar "progWithOrigin") (ELit (LString "main"))) (EApp (EVar "progInFn") (EVar "prog")))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "defineFnW") (EApp (EApp (EVar "progWithOrigin") (ELit (LString "module"))) (EVar "prog"))) (EVar "f")) (EApp (EVar "FuncParams") (ELit (LInt 0)))))) (EBinOp "::" (ELit (LString "__main")) (EBinOp "::" (ELit (LString "__entry_split")) (EBinOp "::" (ELit (LString "__init")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EApp (EVar "moduleInitW") (EFieldAccess (EVar "row") "module")))) (EVar "rows"))))))) (DoLet false false (PVar "moduleFns") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "emitRefModuleInit") (EVar "prog")) (EVar "bindMap"))) (EVar "rows"))) (DoLet false false (PVar "mainLines") (EApp (EApp (EApp (EVar "emitRefMain") (EVar "mainProg")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "mainBodies") (EMatch (EApp (EApp (EVar "findMain") (EVar "prog")) (EVar "groups")) (arm (PCon "Some" (PVar "body")) () (EListLit (EVar "body"))) (arm (PCon "None") () (EListLit)))) (DoLet false false (PVar "mainLocals") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EListLit) (EApp (EApp (EDictApp "flatMap") (EVar "collectExprLocals")) (EVar "mainBodies")))) (DoLet false false (PVar "mainLocalDecls") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "localDeclRef") (EVar "l"))))) (EApp (EVar "dedup") (EVar "mainLocals")))) (DoLet false false (PVar "mainScratch") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EVar "scratchLocalDecls") (EVar "mainProg")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $__main"))) (EApp (EVar "numericDeclsW") (EVar "mainProg"))) (EApp (EVar "rawScratchW") (EVar "mainProg"))) (EVar "mainLocalDecls")) (EVar "mainScratch")) (EVar "mainLines")) (EListLit (ELit (LString "  )")))) (EVar "entryExports")) (EVar "moduleFns")))))
(DTypeSig false "emitRefStart" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitRefStart" ((PVar "prog") (PVar "plan")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "  (func $__init"))) (EApp (EVar "stringInitLines") (EApp (EVar "progEmit") (EVar "prog")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EApp (EVar "callFnW") (EApp (EApp (EVar "progWithOrigin") (ELit (LString "module"))) (EVar "prog"))) (EVar "CallValueW")) (EApp (EVar "moduleInitW") (EFieldAccess (EVar "row") "module"))) (ELit (LInt 0)))))) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit")))) (EListLit (ELit (LString "  )")) (ELit (LString "  (start $__init)")))))
(DTypeSig false "emitRefModuleInit" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "OrdMap") (TyCon "CBind")) (TyFun (TyCon "ModuleInit") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefModuleInit" ((PVar "prog") (PVar "bindMap") (PVar "row")) (EBlock (DoLet false false (PVar "initProg") (EApp (EApp (EVar "progWithOrigin") (ELit (LString "value initialization"))) (EApp (EVar "progInFn") (EVar "prog")))) (DoLet false false (PVar "binds") (EApp (EApp (EVar "moduleInitBinds") (EVar "bindMap")) (EFieldAccess (EVar "row") "values"))) (DoLet false false (PVar "valInit") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "emitRefValInit") (EVar "initProg"))) (EVar "binds"))) (DoLet false false (PVar "valLocals") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EListLit) (EApp (EApp (EDictApp "flatMap") (EVar "collectBindLocals")) (EVar "binds")))) (DoLet false false (PVar "localDecls") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "localDeclRef") (EVar "l"))))) (EApp (EVar "dedup") (EVar "valLocals")))) (DoLet false false (PVar "scratch") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EApp (EVar "scratchLocalDecls") (EVar "initProg")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "  (func $")) (EApp (EVar "moduleInitW") (EFieldAccess (EVar "row") "module")))) (EApp (EVar "numericDeclsW") (EVar "initProg"))) (EApp (EVar "rawScratchW") (EVar "initProg"))) (EVar "localDecls")) (EVar "scratch")) (EVar "valInit")) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "emitRefValInit" (TyFun (TyCon "Prog") (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitRefValInit" ((PVar "outer") (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "body"))) (PVar "bindLoc") PWild)) (EBlock (DoLet false false (PVar "prog") (EApp (EApp (EVar "progWithFnCtx") (EVar "outer")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "outer")) ((fa "binding" (EVar "name")) (fa "origin" (EApp (EApp (EVar "bindingOrigin") (EVar "name")) (EVar "bindLoc"))))))) (DoLet false false (PVar "instrs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "envEmpty")) (ELit (LInt 0))) (EVar "body"))) (DoExpr (EBinOp "++" (EApp (EVar "indent") (EVar "instrs")) (EListLit (EBinOp "++" (ELit (LString "    ")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "userGlobalW") (EVar "name"))))))))))
(DFunDef false "emitRefValInit" ((PVar "prog") PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "value binding must be a nullary clause"))))
(DTypeSig false "emitRefMain" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefMain" ((PVar "prog") (PVar "plan") (PVar "groups")) (EMatch (EApp (EApp (EVar "findMain") (EVar "prog")) (EVar "groups")) (arm (PCon "Some" (PVar "body")) () (EBlock (DoLet false false (PVar "value") (EApp (EApp (EApp (EApp (EVar "emitValueW") (EVar "prog")) (EVar "envEmpty")) (ELit (LInt 0))) (EVar "body"))) (DoLet false false (PVar "instrs") (EApp (EVar "valueLines") (EVar "value"))) (DoExpr (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EBinOp "++" (EApp (EVar "indent") (EVar "instrs")) (EApp (EApp (EVar "printFor") (EVar "prog")) (EApp (EVar "rawPrintKindW") (EApp (EVar "valueRepr") (EVar "value"))))) (EApp (EApp (EApp (EApp (EApp (EVar "emitBoxedMainW") (EVar "prog")) (EVar "plan")) (EVar "groups")) (EVar "body")) (EVar "instrs")))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "no `main` binding"))))))
(DTypeSig false "emitBoxedMainW" (TyFun (TyCon "Prog") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitBoxedMainW" ((PVar "prog") (PVar "plan") (PVar "groups") (PVar "body") (PVar "instrs")) (EBlock (DoLet false false (PVar "k") (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "planEntryMainIsUnit") (EVar "plan")) (EBinOp "==" (EApp (EVar "mainStamp") (EVar "prog")) (EVar "RTUnit"))) (EApp (EApp (EApp (EVar "mainBodyIsUnit") (EVar "prog")) (EApp (EVar "cafBodies") (EVar "groups"))) (EVar "body"))) (EVar "WUnit") (EIf (EApp (EVar "planEntryMainIsFloat") (EVar "plan")) (EVar "WFloat") (EApp (EVar "stampPrintKind") (EApp (EApp (EVar "mainPrintStamp") (EVar "prog")) (EVar "body")))))) (DoExpr (EMatch (EVar "k") (arm (PCon "WUnit") () (EBinOp "++" (EApp (EVar "indent") (EVar "instrs")) (EListLit (ELit (LString "    drop"))))) (arm PWild () (EBinOp "++" (EApp (EVar "indent") (EVar "instrs")) (EApp (EApp (EVar "refPrintFor") (EVar "prog")) (EVar "k"))))))))
(DTypeSig false "findMain" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "Option") (TyCon "CExpr")))))
(DFunDef false "findMain" (PWild (PList)) (EVar "None"))
(DFunDef false "findMain" (PWild (PCons (PCon "CBind" (PLit (LString "main")) (PList (PCon "CClause" (PList) (PVar "body"))) PWild PWild) PWild)) (EApp (EVar "Some") (EVar "body")))
(DFunDef false "findMain" ((PVar "prog") (PCons (PCon "CBind" (PLit (LString "main")) PWild PWild PWild) PWild)) (EApp (EApp (EApp (EVar "gapOr") (EVar "prog")) (ELit (LString "`main` must be a nullary value (main = ...)"))) (EVar "None")))
(DFunDef false "findMain" ((PVar "prog") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "findMain") (EVar "prog")) (EVar "rest")))
