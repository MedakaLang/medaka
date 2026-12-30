# META
source_lines=426
stages=DESUGAR,MARK
# SOURCE
-- Core IR -> textual LLVM IR, the native backend: the driver of one emission.  It
-- builds the emission's state, has each part of the module written in turn
-- (preamble, foreign declares, globals, initialisers, the program entry, functions,
-- impl methods, export and VM tables), and finishes the text once every symbol it
-- names is accounted for.  How a part is written belongs to the `llvm_emit_*`
-- module that writes it; compiler/backend/ARCHITECTURE.md lists them.
--
-- What holds in all of them:
--   * Every lowering agrees with the Core evaluator (`ir/core_ir_eval.mdk`): the
--     built program's stdout is compared with the evaluator's byte for byte.
--   * A value is one uniform i64 word (compiler/backend/llvm_emit_cells.mdk
--     describes each kind), so no `define` or `call` changes shape with a type.  The
--     static type (`LTy`, read off the binder stamps Core carries) picks the
--     instruction and the print routine.  Only a raw worker (`RawWorker`) and a
--     foreign call pass anything else.
--   * An unsupported Core node stops the emission, or is logged by the gap census
--     (`GapMode`); it is never lowered to something else.

import backend.core_validate.{
  ExternFinding, findingBinding, renderExternFinding, renderExternRefusal,
  validateForEmission, coreDefectMessage, externFindingsOf
}
import backend.emit_plan.{EmitPlan}
import backend.emit_target.{Backend(..)}
import backend.global_plan.{initialisedModules}
import backend.llvm_emit_exports.{emitExportTable}
import backend.llvm_emit_ffi.{emitFfiDeclares}
import backend.llvm_emit_fns.{emitFns}
import backend.llvm_emit_globals.{emitGlobalDecls}
import backend.llvm_emit_impl_groups.{emitImpls}
export import backend.llvm_emit_input.{
  EmitInput, makeEmitInput, withNoInlineFns, withProgramProfile, withSelfChecks
}
import backend.llvm_emit_main.{
  packageInitialisers, emitPackageInits, emitProgramMain, emitPreamble,
  emitModuleInits, mainBody
}
import backend.llvm_emit_setup.{
  preludeIdSpaceGuard, programEmitConfig, buildEmitState
}
import backend.llvm_emit_shapes.{fnBinds, valBinds}
import backend.llvm_emit_sites.{siteTableLines, siteTrapDeclares, siteFileTable}
import backend.llvm_emit_state.{
  GapMode(..), noteGapAt, PackageCallbacks(..), Emit, emitHalfWhole,
  libraryHalf, VmRegistration(..)
}
import backend.llvm_emit_text.{moduleOrigin, symbolDefectsL, declareForeign}
import backend.llvm_emit_vm_image.{emitVmBridges, emitImageRegistration}
import backend.llvm_preamble.{
  callsBack, declareLine, declareRuntime, sideEffectDecl
}
import backend.llvm_symbols.{
  SymbolDefect, SymbolRegistry, prototypeText, registeredPrototype,
  retuneRegistry, unwrapRegistry
}
import backend.llvm_text_coverage.{
  CoveragePolicy(..), anchorCalls, fastDefines, finishCheckedText,
  finishUncheckedText, retuneCoverage, unwrappedDefines
}
import backend.llvm_vm_bridge.{VmBridge, planVmBridges, packageVmBridges}
import backend.package_plan.{
  PackageBinding, PackagePlan(..), planPackage, exportRowsFor, instanceRowsFor
}
import backend.runtime_layout.{abiVersion}
import ir.core_ir.{CBind, CProgram(..), CImplEntry}
import support.ordmap.{
  OrdMap, omLookup, omFromNames, omFromPairs, omSize, omEmpty, omKeys
}
import support.util.{reverseL, joinNl, listLen, startsWith, isEmptyL, joinWith}

-- The number of rows of each table the emitter builds (#542).  Every one is filled
-- by `buildEmitState` and none changes while the program is emitted.  The counts
-- are returned, not printed: `emitProgram` and its callers perform no IO, and the
-- one caller that does prints them under MEDAKA_STATS (`support/timer.mdk`).
optOmSize : Option (OrdMap a) -> Int
optOmSize (Some m) = omSize m
optOmSize None = 0

tableStats : Emit -> List (String, Int)
tableStats e = [
  ("implEntries", listLen !e.implEntries),
  ("globalsReg", omSize !e.globalsReg),
  ("ctorType", omSize e.constructorFacts.owners),
  ("externArity", omSize e.externFacts),
  ("knownFnMap", optOmSize !e.knownFnMap),
  ("sigMap", optOmSize !e.sigMap),
]

-- Emit the whole module into [e] and finish its text.
export
runStrictEmission : Emit ->
  EmitInput ->
  EmitPlan ->
  List CBind ->
  List CImplEntry ->
  Result (List SymbolDefect) String
runStrictEmission = runStrictEmissionBridges [] (_ => ())

runStrictEmissionBridges : List VmBridge ->
  (Emit -> Unit) ->
  Emit ->
  EmitInput ->
  EmitPlan ->
  List CBind ->
  List CImplEntry ->
  Result (List SymbolDefect) String
runStrictEmissionBridges bridges extra e input plan groups implEntries =
  emitPreamble e
  -- #2074: the user-declared externs' `declare`s.  No user extern ⇒ no lines.
  emitFfiDeclares e
  emitGlobalDecls e (valBinds groups)
  -- The initialisers precede `@mdk_program_main` and the function defines, so
  -- the registry holds every global's type when a body reads it.  The PRELUDE
  -- half is a library with no entry point (issue #118).  `main`'s body is
  -- resolved first, so a program with no `main` reports that (#1334).
  let mainRhs = if libraryHalf input then None else Some (mainBody e groups)
  emitModuleInits e (initialisedModules plan.globalInit) groups
  match mainRhs
    Some rhs => emitProgramMain e plan groups rhs
    None => ()
  emitFns e (fnBinds groups)
  emitImpls e implEntries
  emitVmBridges e bridges
  extra e
  emitImageRegistration e
  preludeIdSpaceGuard e
  declareForeign e
  -- every call has met its symbol, or the module is refused before it is text
  let siteFiles = siteFileTable e
  match symbolDefectsL e True
    [] =>
      let internal = omKeys !e.internalDefines
      let fast = fastDefines !e.symbols internal !e.coverage
      let tuned = retuneRegistry fast !e.symbols
      let tunedCalls = retuneCoverage (omFromNames fast omEmpty) !e.coverage
      let unwrapped = unwrappedDefines tuned tunedCalls
      let final = unwrapRegistry unwrapped tuned
      let headers = retunedHeaders !e.symbols final (fast ++ unwrapped)
      let lines = reverseL !e.buf ++ reverseL !e.lams
      let (coverage, anchors) =
        anchorCalls callsBack final internal lines tunedCalls
      let finish =
        if e.input.selfChecks then finishCheckedText else finishUncheckedText
      finish
        (RecordedGaps !e.excusedCalls)
        (if anchors then declareSideEffect final else final)
        coverage
        (joinNl
          (["; mdk-abi-version \{intToString abiVersion}"]
            ++ siteTrapDeclares e
            ++ (if anchors then [declareLine sideEffectDecl] else [])
            ++ map (retuneHeader headers) lines
            ++ siteFiles
            ++ siteTableLines e))
    defects => Err defects

declareSideEffect : SymbolRegistry -> SymbolRegistry
declareSideEffect reg =
  resultOr reg (declareRuntime moduleOrigin [sideEffectDecl] reg)

-- The `define` line of each function in [names] as [written] has it, mapped to the
-- line [final] has. A define is internal or it is not; both are listed.
retunedHeaders : SymbolRegistry ->
  SymbolRegistry ->
  List String ->
  OrdMap String
retunedHeaders written final names = omFromPairs (flatMap header names) omEmpty
  where
    header name = match (
      registeredPrototype written name,
      registeredPrototype final name,
    )
      (Some old, Some new) =>
        map
          (head => (
            "\{head} \{prototypeText name old} {",
            "\{head} \{prototypeText name new} {",
          ))
          ["define internal", "define"]
      _ => []

-- A header line [headers] names, rewritten; any other line as it is. The final
-- audit compares every header with the registry, so a header this misses is a
-- defect rather than a silent mismatch.
retuneHeader : OrdMap String -> String -> String
retuneHeader headers line =
  if startsWith "define " line then
    optionOr line (omLookup line headers)
  else
    line

-- `emitProgram`, with the row counts of the emitter's tables (`tableStats`).
export
emitProgramWithStats : EmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) (String, List (String, Int))
emitProgramWithStats input plan (cp@(CProgram groups ctorArs ctorTypes implEntries _ facts)) =
  let _ = unprovidedExterns Strict input plan cp
  let cfg = programEmitConfig Strict input plan groups
  let e = buildEmitState cfg input groups ctorArs ctorTypes implEntries facts
  let stats = tableStats e
  map
    (text => (text, stats))
    (runStrictEmission e input plan groups implEntries)

-- Emit a whole CProgram as a textual LLVM module: the runtime declares, then one
-- LLVM function per top-level `name p… = …` binding, then a single
-- `@main` that computes the top-level nullary value bindings (in source order),
-- then `main`'s body, then a type-directed print.
export
emitProgram : EmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) String
emitProgram input plan cp = map fst (emitProgramMode Strict input plan cp)

export
emitProgramWithVmBridges : List String ->
  EmitInput ->
  EmitPlan ->
  CProgram ->
  Result String String
emitProgramWithVmBridges names =
  emitVmProgram
    (if isEmptyL names then NoRegistration else RegisterCells)
    names
    (_ => ())

-- Native packages and embedding objects register their immutable cells before
-- entry. Whole native programs keep their ordinary dead-stripping behavior.
export
emitProgramForVmInterop : EmitInput ->
  EmitPlan ->
  CProgram ->
  Result String String
emitProgramForVmInterop = emitVmProgram RegisterCells [] (_ => ())

exportBridges : List PackageBinding -> CProgram -> List VmBridge
exportBridges rows =
  packageVmBridges (map (row => (row : PackageBinding).coreName) rows)

-- The native half of a split program: whole-program interop emission plus the
-- export table of the functions and values the modules `libs` own, and an initialiser that
-- runs those modules' `mdk.init.<module>` (never `main`).
export
emitProgramForVmExports : List String ->
  EmitInput ->
  EmitPlan ->
  CProgram ->
  Result String String
emitProgramForVmExports libs input plan cp = do
  (rows, instances) <- if isEmpty libs then
    Ok ([], [])
  else match planPackage plan cp
    Ok package => Ok (exportRowsFor libs package, instanceRowsFor libs package)
    Err defects => Err (joinWith "; " defects)
  let bridges = exportBridges rows cp
  emitVmProgramPlanned
    RegisterExports
    bridges
    (e => emitExportTable e libs rows instances plan bridges)
    input
    plan
    cp

-- What `emitPackage` wrote: the module text, the package plan restricted to the
-- rows of its export table, and for each library module the symbol of its
-- C-callable initialiser (`None`: the module has no values).
public export data PackageEmission = PackageEmission {
  text : String,
  plan : PackagePlan,
  initialisers : List (String, Option String),
}

-- The library package of the modules `libs`, in initialisation order: no program
-- `main` and no `@mdk_program_main`, the export table of every binding and
-- instance the module defines a symbol for, and one initialiser per module with
-- values (`packageInitSymbol` names the one at position k of `libs`).
export
emitPackage : List String ->
  EmitInput ->
  EmitPlan ->
  CProgram ->
  Result String PackageEmission
emitPackage libs input plan cp = do
  package <- if isEmpty libs then
    Ok (PackagePlan [] [] [] [])
  else
    mapErr (joinWith "; ") (planPackage plan cp)
  let rows = exportRowsFor libs package
  let instances = instanceRowsFor libs package
  let inits = packageInitialisers libs plan
  let bridges = exportBridges rows cp
  text <- emitVmProgramPlanned
    RegisterExports
    bridges
    (e =>
      emitExportTable e libs rows instances plan bridges
      emitPackageInits e inits)
    { input | noMain = True }
    plan
    cp
  Ok
    (PackageEmission
      text
      PackagePlan {
        bindings = rows,
        methods = package.methods,
        initializers = package.initializers,
        instances = instances,
      }
      inits)

emitVmProgram : VmRegistration ->
  List String ->
  (Emit -> Unit) ->
  EmitInput ->
  EmitPlan ->
  CProgram ->
  Result String String
emitVmProgram registration names extra input plan cp = do
  bridges <- planVmBridges names cp
  emitVmProgramPlanned registration bridges extra input plan cp

emitVmProgramPlanned : VmRegistration ->
  List VmBridge ->
  (Emit -> Unit) ->
  EmitInput ->
  EmitPlan ->
  CProgram ->
  Result String String
emitVmProgramPlanned registration bridges extra input plan (cp@(CProgram groups ctorArs ctorTypes implEntries _ facts)) =
  if input.emitHalf /= emitHalfWhole then
    Err "native VM bridges require whole-program emission"
  else do
    let found = unprovidedExterns Strict input plan cp
    let cfg = programEmitConfig Strict input plan groups
    let base =
      buildEmitState cfg input groups ctorArs ctorTypes implEntries facts
    let callbacks = match (registration, bridges)
      (RegisterExports, _ :: _) =>
        let arities =
          omFromPairs
            (map (b => ((b : VmBridge).name, b.arity)) bridges)
            omEmpty
        Some (PackageCallbacks arities (Ref omEmpty) (Ref []))
      _ => None
    let e = match registration
      NoRegistration => base
      RegisterCells | RegisterExports =>
        { base | staticCells = Some (Ref []), packageCallbacks = callbacks }
    let _ = noteUnprovidedExterns e found
    mapErr
      debug
      (runStrictEmissionBridges bridges extra e input plan groups implEntries)

-- Record-mode emission is self-contained: callers receive both the rendered LLVM and
-- the gap events, so no state can leak across emissions in one process.
export
emitProgramRecord : EmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) (String, List String)
emitProgramRecord input plan cp = emitProgramMode Record input plan cp

emitProgramMode : GapMode ->
  EmitInput ->
  EmitPlan ->
  CProgram ->
  Result (List SymbolDefect) (String, List String)
emitProgramMode gapMode input plan (cp@(CProgram groups ctorArs ctorTypes implEntries _ facts)) =
  -- Each half's run checks the whole program it received, so a refused extern
  -- is refused by the half that reaches it, before that half emits anything.
  let found = unprovidedExterns gapMode input plan cp
  -- issue #118: the two halves are emitted by INDEPENDENT emitter runs, so they
  -- get disjoint gensym ranges or their lifted defines collide — see
  -- programHalfIdBase.  Mode 0 keeps starting at 0, so its IR is unchanged.
  let cfg = programEmitConfig gapMode input plan groups
  let e = buildEmitState cfg input groups ctorArs ctorTypes implEntries facts
  noteUnprovidedExterns e found
  map
    (text => (text, reverseL !e.gapLog))
    (runStrictEmission e input plan groups implEntries)

-- Policy is applied only after the shared validation gateway has classified
-- fatal defects separately from recordable target gaps.
export
unprovidedExterns : GapMode ->
  EmitInput ->
  EmitPlan ->
  CProgram ->
  List ExternFinding
unprovidedExterns mode input plan cp =
  let findings =
    if input.selfChecks then
      validatedExterns input plan cp
    else
      externFindingsOf LlvmBackend cp
  match mode
    Record => findings
    Strict => match findings
      [] => []
      found => panic (renderExternRefusal found)

validatedExterns : EmitInput -> EmitPlan -> CProgram -> List ExternFinding
validatedExterns input plan cp =
  let validation =
    validateForEmission
      LlvmBackend
      input.runtimeExterns
      input.manifestRequirement
      plan
      cp
  match validation.defects
    bad :: _ => panic (coreDefectMessage bad)
    [] => validation.externFindings

-- Record mode's one gap event per refused extern.  The emitter's own
-- fallthrough for such a name then records nothing (`unprovidedExtern`).
export
noteUnprovidedExterns : Emit -> List ExternFinding -> Unit
noteUnprovidedExterns _ [] = ()
noteUnprovidedExterns e (f :: rest) =
  noteGapAt e (findingBinding f) (renderExternFinding f)
  noteUnprovidedExterns e rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "core_validate") ((mem "ExternFinding" false) (mem "findingBinding" false) (mem "renderExternFinding" false) (mem "renderExternRefusal" false) (mem "validateForEmission" false) (mem "coreDefectMessage" false) (mem "externFindingsOf" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false))))
(DUse false (UseGroup ("backend" "llvm_emit_exports") ((mem "emitExportTable" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ffi") ((mem "emitFfiDeclares" false))))
(DUse false (UseGroup ("backend" "llvm_emit_fns") ((mem "emitFns" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobalDecls" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impl_groups") ((mem "emitImpls" false))))
(DUse true (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false) (mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false))))
(DUse false (UseGroup ("backend" "llvm_emit_main") ((mem "packageInitialisers" false) (mem "emitPackageInits" false) (mem "emitProgramMain" false) (mem "emitPreamble" false) (mem "emitModuleInits" false) (mem "mainBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_setup") ((mem "preludeIdSpaceGuard" false) (mem "programEmitConfig" false) (mem "buildEmitState" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "fnBinds" false) (mem "valBinds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteTableLines" false) (mem "siteTrapDeclares" false) (mem "siteFileTable" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" true) (mem "noteGapAt" false) (mem "PackageCallbacks" true) (mem "Emit" false) (mem "emitHalfWhole" false) (mem "libraryHalf" false) (mem "VmRegistration" true))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "moduleOrigin" false) (mem "symbolDefectsL" false) (mem "declareForeign" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vm_image") ((mem "emitVmBridges" false) (mem "emitImageRegistration" false))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "callsBack" false) (mem "declareLine" false) (mem "declareRuntime" false) (mem "sideEffectDecl" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "prototypeText" false) (mem "registeredPrototype" false) (mem "retuneRegistry" false) (mem "unwrapRegistry" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CoveragePolicy" true) (mem "anchorCalls" false) (mem "fastDefines" false) (mem "finishCheckedText" false) (mem "finishUncheckedText" false) (mem "retuneCoverage" false) (mem "unwrappedDefines" false))))
(DUse false (UseGroup ("backend" "llvm_vm_bridge") ((mem "VmBridge" false) (mem "planVmBridges" false) (mem "packageVmBridges" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackagePlan" true) (mem "planPackage" false) (mem "exportRowsFor" false) (mem "instanceRowsFor" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" false) (mem "CProgram" true) (mem "CImplEntry" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omSize" false) (mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinNl" false) (mem "listLen" false) (mem "startsWith" false) (mem "isEmptyL" false) (mem "joinWith" false))))
(DTypeSig false "optOmSize" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyVar "a"))) (TyCon "Int")))
(DFunDef false "optOmSize" ((PCon "Some" (PVar "m"))) (EApp (EVar "omSize") (EVar "m")))
(DFunDef false "optOmSize" ((PCon "None")) (ELit (LInt 0)))
(DTypeSig false "tableStats" (TyFun (TyCon "Emit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "tableStats" ((PVar "e")) (EListLit (ETuple (ELit (LString "implEntries")) (EApp (EVar "listLen") (EUnOp "!" (EFieldAccess (EVar "e") "implEntries")))) (ETuple (ELit (LString "globalsReg")) (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "e") "globalsReg")))) (ETuple (ELit (LString "ctorType")) (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EVar "e") "constructorFacts") "owners"))) (ETuple (ELit (LString "externArity")) (EApp (EVar "omSize") (EFieldAccess (EVar "e") "externFacts"))) (ETuple (ELit (LString "knownFnMap")) (EApp (EVar "optOmSize") (EUnOp "!" (EFieldAccess (EVar "e") "knownFnMap")))) (ETuple (ELit (LString "sigMap")) (EApp (EVar "optOmSize") (EUnOp "!" (EFieldAccess (EVar "e") "sigMap"))))))
(DTypeSig true "runStrictEmission" (TyFun (TyCon "Emit") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))))
(DFunDef false "runStrictEmission" () (EApp (EApp (EVar "runStrictEmissionBridges") (EListLit)) (ELam (PWild) (ELit LUnit))))
(DTypeSig false "runStrictEmissionBridges" (TyFun (TyApp (TyCon "List") (TyCon "VmBridge")) (TyFun (TyFun (TyCon "Emit") (TyCon "Unit")) (TyFun (TyCon "Emit") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))))))
(DFunDef false "runStrictEmissionBridges" ((PVar "bridges") (PVar "extra") (PVar "e") (PVar "input") (PVar "plan") (PVar "groups") (PVar "implEntries")) (EBlock (DoExpr (EApp (EVar "emitPreamble") (EVar "e"))) (DoExpr (EApp (EVar "emitFfiDeclares") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitGlobalDecls") (EVar "e")) (EApp (EVar "valBinds") (EVar "groups")))) (DoLet false false (PVar "mainRhs") (EIf (EApp (EVar "libraryHalf") (EVar "input")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "mainBody") (EVar "e")) (EVar "groups"))))) (DoExpr (EApp (EApp (EApp (EVar "emitModuleInits") (EVar "e")) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit"))) (EVar "groups"))) (DoExpr (EMatch (EVar "mainRhs") (arm (PCon "Some" (PVar "rhs")) () (EApp (EApp (EApp (EApp (EVar "emitProgramMain") (EVar "e")) (EVar "plan")) (EVar "groups")) (EVar "rhs"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "emitFns") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "emitImpls") (EVar "e")) (EVar "implEntries"))) (DoExpr (EApp (EApp (EVar "emitVmBridges") (EVar "e")) (EVar "bridges"))) (DoExpr (EApp (EVar "extra") (EVar "e"))) (DoExpr (EApp (EVar "emitImageRegistration") (EVar "e"))) (DoExpr (EApp (EVar "preludeIdSpaceGuard") (EVar "e"))) (DoExpr (EApp (EVar "declareForeign") (EVar "e"))) (DoLet false false (PVar "siteFiles") (EApp (EVar "siteFileTable") (EVar "e"))) (DoExpr (EMatch (EApp (EApp (EVar "symbolDefectsL") (EVar "e")) (EVar "True")) (arm (PList) () (EBlock (DoLet false false (PVar "internal") (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "e") "internalDefines")))) (DoLet false false (PVar "fast") (EApp (EApp (EApp (EVar "fastDefines") (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (EVar "internal")) (EUnOp "!" (EFieldAccess (EVar "e") "coverage")))) (DoLet false false (PVar "tuned") (EApp (EApp (EVar "retuneRegistry") (EVar "fast")) (EUnOp "!" (EFieldAccess (EVar "e") "symbols")))) (DoLet false false (PVar "tunedCalls") (EApp (EApp (EVar "retuneCoverage") (EApp (EApp (EVar "omFromNames") (EVar "fast")) (EVar "omEmpty"))) (EUnOp "!" (EFieldAccess (EVar "e") "coverage")))) (DoLet false false (PVar "unwrapped") (EApp (EApp (EVar "unwrappedDefines") (EVar "tuned")) (EVar "tunedCalls"))) (DoLet false false (PVar "final") (EApp (EApp (EVar "unwrapRegistry") (EVar "unwrapped")) (EVar "tuned"))) (DoLet false false (PVar "headers") (EApp (EApp (EApp (EVar "retunedHeaders") (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (EVar "final")) (EBinOp "++" (EVar "fast") (EVar "unwrapped")))) (DoLet false false (PVar "lines") (EBinOp "++" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "buf"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "lams"))))) (DoLet false false (PTuple (PVar "coverage") (PVar "anchors")) (EApp (EApp (EApp (EApp (EApp (EVar "anchorCalls") (EVar "callsBack")) (EVar "final")) (EVar "internal")) (EVar "lines")) (EVar "tunedCalls"))) (DoLet false false (PVar "finish") (EIf (EFieldAccess (EFieldAccess (EVar "e") "input") "selfChecks") (EVar "finishCheckedText") (EVar "finishUncheckedText"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "finish") (EApp (EVar "RecordedGaps") (EUnOp "!" (EFieldAccess (EVar "e") "excusedCalls")))) (EIf (EVar "anchors") (EApp (EVar "declareSideEffect") (EVar "final")) (EVar "final"))) (EVar "coverage")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "")))) (EApp (EVar "siteTrapDeclares") (EVar "e"))) (EIf (EVar "anchors") (EListLit (EApp (EVar "declareLine") (EVar "sideEffectDecl"))) (EListLit))) (EApp (EApp (EVar "map") (EApp (EVar "retuneHeader") (EVar "headers"))) (EVar "lines"))) (EVar "siteFiles")) (EApp (EVar "siteTableLines") (EVar "e")))))))) (arm (PVar "defects") () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig false "declareSideEffect" (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry")))
(DFunDef false "declareSideEffect" ((PVar "reg")) (EApp (EApp (EVar "resultOr") (EVar "reg")) (EApp (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EListLit (EVar "sideEffectDecl"))) (EVar "reg"))))
(DTypeSig false "retunedHeaders" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "retunedHeaders" ((PVar "written") (PVar "final") (PVar "names")) (ELetGroup ((lgb "header" (clause ((PVar "name")) (EMatch (ETuple (EApp (EApp (EVar "registeredPrototype") (EVar "written")) (EVar "name")) (EApp (EApp (EVar "registeredPrototype") (EVar "final")) (EVar "name"))) (arm (PTuple (PCon "Some" (PVar "old")) (PCon "Some" (PVar "new"))) () (EApp (EApp (EVar "map") (ELam ((PVar "head")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "old")))) (ELit (LString " {"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "new")))) (ELit (LString " {")))))) (EListLit (ELit (LString "define internal")) (ELit (LString "define"))))) (arm PWild () (EListLit)))))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "flatMap") (EVar "header")) (EVar "names"))) (EVar "omEmpty"))))
(DTypeSig false "retuneHeader" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "retuneHeader" ((PVar "headers") (PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "define "))) (EVar "line")) (EApp (EApp (EVar "optionOr") (EVar "line")) (EApp (EApp (EVar "omLookup") (EVar "line")) (EVar "headers"))) (EVar "line")))
(DTypeSig true "emitProgramWithStats" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))))))
(DFunDef false "emitProgramWithStats" ((PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoLet false false (PVar "cfg") (EApp (EApp (EApp (EApp (EVar "programEmitConfig") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts"))) (DoLet false false (PVar "stats") (EApp (EVar "tableStats") (EVar "e"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EVar "text") (EVar "stats")))) (EApp (EApp (EApp (EApp (EApp (EVar "runStrictEmission") (EVar "e")) (EVar "input")) (EVar "plan")) (EVar "groups")) (EVar "implEntries"))))))
(DTypeSig true "emitProgram" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))
(DFunDef false "emitProgram" ((PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "emitProgramMode") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "cp"))))
(DTypeSig true "emitProgramWithVmBridges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "emitProgramWithVmBridges" ((PVar "names")) (EApp (EApp (EApp (EVar "emitVmProgram") (EIf (EApp (EVar "isEmptyL") (EVar "names")) (EVar "NoRegistration") (EVar "RegisterCells"))) (EVar "names")) (ELam (PWild) (ELit LUnit))))
(DTypeSig true "emitProgramForVmInterop" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitProgramForVmInterop" () (EApp (EApp (EApp (EVar "emitVmProgram") (EVar "RegisterCells")) (EListLit)) (ELam (PWild) (ELit LUnit))))
(DTypeSig false "exportBridges" (TyFun (TyApp (TyCon "List") (TyCon "PackageBinding")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "VmBridge")))))
(DFunDef false "exportBridges" ((PVar "rows")) (EApp (EVar "packageVmBridges") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EFieldAccess (EAnnot (EVar "row") (TyCon "PackageBinding")) "coreName"))) (EVar "rows"))))
(DTypeSig true "emitProgramForVmExports" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "emitProgramForVmExports" ((PVar "libs") (PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "libs")) (EApp (EVar "Ok") (ETuple (EListLit) (EListLit))) (EMatch (EApp (EApp (EVar "planPackage") (EVar "plan")) (EVar "cp")) (arm (PCon "Ok" (PVar "package")) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "exportRowsFor") (EVar "libs")) (EVar "package")) (EApp (EApp (EVar "instanceRowsFor") (EVar "libs")) (EVar "package"))))) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EVar "defects"))))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rows") (PVar "instances")) () (ELet false (PVar "bridges") (EApp (EApp (EVar "exportBridges") (EVar "rows")) (EVar "cp")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitVmProgramPlanned") (EVar "RegisterExports")) (EVar "bridges")) (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitExportTable") (EVar "e")) (EVar "libs")) (EVar "rows")) (EVar "instances")) (EVar "plan")) (EVar "bridges")))) (EVar "input")) (EVar "plan")) (EVar "cp"))))))))
(DData Public "PackageEmission" () ((variant "PackageEmission" (ConNamed (field "text" (TyCon "String")) (field "plan" (TyCon "PackagePlan")) (field "initialisers" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))) ())
(DTypeSig true "emitPackage" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageEmission")))))))
(DFunDef false "emitPackage" ((PVar "libs") (PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EVar "isEmpty") (EVar "libs")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "PackagePlan") (EListLit)) (EListLit)) (EListLit)) (EListLit))) (EApp (EApp (EVar "mapErr") (EApp (EVar "joinWith") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EVar "plan")) (EVar "cp"))))) (ELam ((PVar "package")) (ELet false (PVar "rows") (EApp (EApp (EVar "exportRowsFor") (EVar "libs")) (EVar "package")) (ELet false (PVar "instances") (EApp (EApp (EVar "instanceRowsFor") (EVar "libs")) (EVar "package")) (ELet false (PVar "inits") (EApp (EApp (EVar "packageInitialisers") (EVar "libs")) (EVar "plan")) (ELet false (PVar "bridges") (EApp (EApp (EVar "exportBridges") (EVar "rows")) (EVar "cp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitVmProgramPlanned") (EVar "RegisterExports")) (EVar "bridges")) (ELam ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitExportTable") (EVar "e")) (EVar "libs")) (EVar "rows")) (EVar "instances")) (EVar "plan")) (EVar "bridges"))) (DoExpr (EApp (EApp (EVar "emitPackageInits") (EVar "e")) (EVar "inits")))))) (ERecordUpdate (EVar "input") ((fa "noMain" (EVar "True"))))) (EVar "plan")) (EVar "cp"))) (ELam ((PVar "text")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PackageEmission") (EVar "text")) (ERecordCreate "PackagePlan" ((fa "bindings" (EVar "rows")) (fa "methods" (EFieldAccess (EVar "package") "methods")) (fa "initializers" (EFieldAccess (EVar "package") "initializers")) (fa "instances" (EVar "instances"))))) (EVar "inits"))))))))))))
(DTypeSig false "emitVmProgram" (TyFun (TyCon "VmRegistration") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Emit") (TyCon "Unit")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "emitVmProgram" ((PVar "registration") (PVar "names") (PVar "extra") (PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planVmBridges") (EVar "names")) (EVar "cp"))) (ELam ((PVar "bridges")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitVmProgramPlanned") (EVar "registration")) (EVar "bridges")) (EVar "extra")) (EVar "input")) (EVar "plan")) (EVar "cp")))))
(DTypeSig false "emitVmProgramPlanned" (TyFun (TyCon "VmRegistration") (TyFun (TyApp (TyCon "List") (TyCon "VmBridge")) (TyFun (TyFun (TyCon "Emit") (TyCon "Unit")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "emitVmProgramPlanned" ((PVar "registration") (PVar "bridges") (PVar "extra") (PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EIf (EBinOp "/=" (EFieldAccess (EVar "input") "emitHalf") (EVar "emitHalfWhole")) (EApp (EVar "Err") (ELit (LString "native VM bridges require whole-program emission"))) (ELet false (PVar "found") (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "cp")) (ELet false (PVar "cfg") (EApp (EApp (EApp (EApp (EVar "programEmitConfig") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "groups")) (ELet false (PVar "base") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts")) (ELet false (PVar "callbacks") (EMatch (ETuple (EVar "registration") (EVar "bridges")) (arm (PTuple (PCon "RegisterExports") (PCons PWild PWild)) () (EBlock (DoLet false false (PVar "arities") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EFieldAccess (EAnnot (EVar "b") (TyCon "VmBridge")) "name") (EFieldAccess (EVar "b") "arity")))) (EVar "bridges"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "PackageCallbacks") (EVar "arities")) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EListLit))))))) (arm PWild () (EVar "None"))) (ELet false (PVar "e") (EMatch (EVar "registration") (arm (PCon "NoRegistration") () (EVar "base")) (arm (POr (PCon "RegisterCells") (PCon "RegisterExports")) () (ERecordUpdate (EVar "base") ((fa "staticCells" (EApp (EVar "Some") (EApp (EVar "Ref") (EListLit)))) (fa "packageCallbacks" (EVar "callbacks")))))) (ELet false PWild (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "found")) (EApp (EApp (EVar "mapErr") (EVar "debug")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runStrictEmissionBridges") (EVar "bridges")) (EVar "extra")) (EVar "e")) (EVar "input")) (EVar "plan")) (EVar "groups")) (EVar "implEntries")))))))))))
(DTypeSig true "emitProgramRecord" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitProgramRecord" ((PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EApp (EApp (EVar "emitProgramMode") (EVar "Record")) (EVar "input")) (EVar "plan")) (EVar "cp")))
(DTypeSig false "emitProgramMode" (TyFun (TyCon "GapMode") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitProgramMode" ((PVar "gapMode") (PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "gapMode")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoLet false false (PVar "cfg") (EApp (EApp (EApp (EApp (EVar "programEmitConfig") (EVar "gapMode")) (EVar "input")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts"))) (DoExpr (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "found"))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "text")) (ETuple (EVar "text") (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "gapLog")))))) (EApp (EApp (EApp (EApp (EApp (EVar "runStrictEmission") (EVar "e")) (EVar "input")) (EVar "plan")) (EVar "groups")) (EVar "implEntries"))))))
(DTypeSig true "unprovidedExterns" (TyFun (TyCon "GapMode") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "ExternFinding")))))))
(DFunDef false "unprovidedExterns" ((PVar "mode") (PVar "input") (PVar "plan") (PVar "cp")) (EBlock (DoLet false false (PVar "findings") (EIf (EFieldAccess (EVar "input") "selfChecks") (EApp (EApp (EApp (EVar "validatedExterns") (EVar "input")) (EVar "plan")) (EVar "cp")) (EApp (EApp (EVar "externFindingsOf") (EVar "LlvmBackend")) (EVar "cp")))) (DoExpr (EMatch (EVar "mode") (arm (PCon "Record") () (EVar "findings")) (arm (PCon "Strict") () (EMatch (EVar "findings") (arm (PList) () (EListLit)) (arm (PVar "found") () (EApp (EVar "panic") (EApp (EVar "renderExternRefusal") (EVar "found"))))))))))
(DTypeSig false "validatedExterns" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "ExternFinding"))))))
(DFunDef false "validatedExterns" ((PVar "input") (PVar "plan") (PVar "cp")) (EBlock (DoLet false false (PVar "validation") (EApp (EApp (EApp (EApp (EApp (EVar "validateForEmission") (EVar "LlvmBackend")) (EFieldAccess (EVar "input") "runtimeExterns")) (EFieldAccess (EVar "input") "manifestRequirement")) (EVar "plan")) (EVar "cp"))) (DoExpr (EMatch (EFieldAccess (EVar "validation") "defects") (arm (PCons (PVar "bad") PWild) () (EApp (EVar "panic") (EApp (EVar "coreDefectMessage") (EVar "bad")))) (arm (PList) () (EFieldAccess (EVar "validation") "externFindings"))))))
(DTypeSig true "noteUnprovidedExterns" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ExternFinding")) (TyCon "Unit"))))
(DFunDef false "noteUnprovidedExterns" (PWild (PList)) (ELit LUnit))
(DFunDef false "noteUnprovidedExterns" ((PVar "e") (PCons (PVar "f") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteGapAt") (EVar "e")) (EApp (EVar "findingBinding") (EVar "f"))) (EApp (EVar "renderExternFinding") (EVar "f")))) (DoExpr (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "rest")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "core_validate") ((mem "ExternFinding" false) (mem "findingBinding" false) (mem "renderExternFinding" false) (mem "renderExternRefusal" false) (mem "validateForEmission" false) (mem "coreDefectMessage" false) (mem "externFindingsOf" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "global_plan") ((mem "initialisedModules" false))))
(DUse false (UseGroup ("backend" "llvm_emit_exports") ((mem "emitExportTable" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ffi") ((mem "emitFfiDeclares" false))))
(DUse false (UseGroup ("backend" "llvm_emit_fns") ((mem "emitFns" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobalDecls" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impl_groups") ((mem "emitImpls" false))))
(DUse true (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false) (mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false))))
(DUse false (UseGroup ("backend" "llvm_emit_main") ((mem "packageInitialisers" false) (mem "emitPackageInits" false) (mem "emitProgramMain" false) (mem "emitPreamble" false) (mem "emitModuleInits" false) (mem "mainBody" false))))
(DUse false (UseGroup ("backend" "llvm_emit_setup") ((mem "preludeIdSpaceGuard" false) (mem "programEmitConfig" false) (mem "buildEmitState" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "fnBinds" false) (mem "valBinds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "siteTableLines" false) (mem "siteTrapDeclares" false) (mem "siteFileTable" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" true) (mem "noteGapAt" false) (mem "PackageCallbacks" true) (mem "Emit" false) (mem "emitHalfWhole" false) (mem "libraryHalf" false) (mem "VmRegistration" true))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "moduleOrigin" false) (mem "symbolDefectsL" false) (mem "declareForeign" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vm_image") ((mem "emitVmBridges" false) (mem "emitImageRegistration" false))))
(DUse false (UseGroup ("backend" "llvm_preamble") ((mem "callsBack" false) (mem "declareLine" false) (mem "declareRuntime" false) (mem "sideEffectDecl" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "SymbolDefect" false) (mem "SymbolRegistry" false) (mem "prototypeText" false) (mem "registeredPrototype" false) (mem "retuneRegistry" false) (mem "unwrapRegistry" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CoveragePolicy" true) (mem "anchorCalls" false) (mem "fastDefines" false) (mem "finishCheckedText" false) (mem "finishUncheckedText" false) (mem "retuneCoverage" false) (mem "unwrappedDefines" false))))
(DUse false (UseGroup ("backend" "llvm_vm_bridge") ((mem "VmBridge" false) (mem "planVmBridges" false) (mem "packageVmBridges" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackagePlan" true) (mem "planPackage" false) (mem "exportRowsFor" false) (mem "instanceRowsFor" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" false) (mem "CProgram" true) (mem "CImplEntry" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omSize" false) (mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "joinNl" false) (mem "listLen" false) (mem "startsWith" false) (mem "isEmptyL" false) (mem "joinWith" false))))
(DTypeSig false "optOmSize" (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyVar "a"))) (TyCon "Int")))
(DFunDef false "optOmSize" ((PCon "Some" (PVar "m"))) (EApp (EVar "omSize") (EVar "m")))
(DFunDef false "optOmSize" ((PCon "None")) (ELit (LInt 0)))
(DTypeSig false "tableStats" (TyFun (TyCon "Emit") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "tableStats" ((PVar "e")) (EListLit (ETuple (ELit (LString "implEntries")) (EApp (EVar "listLen") (EUnOp "!" (EFieldAccess (EVar "e") "implEntries")))) (ETuple (ELit (LString "globalsReg")) (EApp (EVar "omSize") (EUnOp "!" (EFieldAccess (EVar "e") "globalsReg")))) (ETuple (ELit (LString "ctorType")) (EApp (EVar "omSize") (EFieldAccess (EFieldAccess (EVar "e") "constructorFacts") "owners"))) (ETuple (ELit (LString "externArity")) (EApp (EVar "omSize") (EFieldAccess (EVar "e") "externFacts"))) (ETuple (ELit (LString "knownFnMap")) (EApp (EVar "optOmSize") (EUnOp "!" (EFieldAccess (EVar "e") "knownFnMap")))) (ETuple (ELit (LString "sigMap")) (EApp (EVar "optOmSize") (EUnOp "!" (EFieldAccess (EVar "e") "sigMap"))))))
(DTypeSig true "runStrictEmission" (TyFun (TyCon "Emit") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))))
(DFunDef false "runStrictEmission" () (EApp (EApp (EVar "runStrictEmissionBridges") (EListLit)) (ELam (PWild) (ELit LUnit))))
(DTypeSig false "runStrictEmissionBridges" (TyFun (TyApp (TyCon "List") (TyCon "VmBridge")) (TyFun (TyFun (TyCon "Emit") (TyCon "Unit")) (TyFun (TyCon "Emit") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))))))
(DFunDef false "runStrictEmissionBridges" ((PVar "bridges") (PVar "extra") (PVar "e") (PVar "input") (PVar "plan") (PVar "groups") (PVar "implEntries")) (EBlock (DoExpr (EApp (EVar "emitPreamble") (EVar "e"))) (DoExpr (EApp (EVar "emitFfiDeclares") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitGlobalDecls") (EVar "e")) (EApp (EVar "valBinds") (EVar "groups")))) (DoLet false false (PVar "mainRhs") (EIf (EApp (EVar "libraryHalf") (EVar "input")) (EVar "None") (EApp (EVar "Some") (EApp (EApp (EVar "mainBody") (EVar "e")) (EVar "groups"))))) (DoExpr (EApp (EApp (EApp (EVar "emitModuleInits") (EVar "e")) (EApp (EVar "initialisedModules") (EFieldAccess (EVar "plan") "globalInit"))) (EVar "groups"))) (DoExpr (EMatch (EVar "mainRhs") (arm (PCon "Some" (PVar "rhs")) () (EApp (EApp (EApp (EApp (EVar "emitProgramMain") (EVar "e")) (EVar "plan")) (EVar "groups")) (EVar "rhs"))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "emitFns") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "emitImpls") (EVar "e")) (EVar "implEntries"))) (DoExpr (EApp (EApp (EVar "emitVmBridges") (EVar "e")) (EVar "bridges"))) (DoExpr (EApp (EVar "extra") (EVar "e"))) (DoExpr (EApp (EVar "emitImageRegistration") (EVar "e"))) (DoExpr (EApp (EVar "preludeIdSpaceGuard") (EVar "e"))) (DoExpr (EApp (EVar "declareForeign") (EVar "e"))) (DoLet false false (PVar "siteFiles") (EApp (EVar "siteFileTable") (EVar "e"))) (DoExpr (EMatch (EApp (EApp (EVar "symbolDefectsL") (EVar "e")) (EVar "True")) (arm (PList) () (EBlock (DoLet false false (PVar "internal") (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "e") "internalDefines")))) (DoLet false false (PVar "fast") (EApp (EApp (EApp (EVar "fastDefines") (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (EVar "internal")) (EUnOp "!" (EFieldAccess (EVar "e") "coverage")))) (DoLet false false (PVar "tuned") (EApp (EApp (EVar "retuneRegistry") (EVar "fast")) (EUnOp "!" (EFieldAccess (EVar "e") "symbols")))) (DoLet false false (PVar "tunedCalls") (EApp (EApp (EVar "retuneCoverage") (EApp (EApp (EVar "omFromNames") (EVar "fast")) (EVar "omEmpty"))) (EUnOp "!" (EFieldAccess (EVar "e") "coverage")))) (DoLet false false (PVar "unwrapped") (EApp (EApp (EVar "unwrappedDefines") (EVar "tuned")) (EVar "tunedCalls"))) (DoLet false false (PVar "final") (EApp (EApp (EVar "unwrapRegistry") (EVar "unwrapped")) (EVar "tuned"))) (DoLet false false (PVar "headers") (EApp (EApp (EApp (EVar "retunedHeaders") (EUnOp "!" (EFieldAccess (EVar "e") "symbols"))) (EVar "final")) (EBinOp "++" (EVar "fast") (EVar "unwrapped")))) (DoLet false false (PVar "lines") (EBinOp "++" (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "buf"))) (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "lams"))))) (DoLet false false (PTuple (PVar "coverage") (PVar "anchors")) (EApp (EApp (EApp (EApp (EApp (EVar "anchorCalls") (EVar "callsBack")) (EVar "final")) (EVar "internal")) (EVar "lines")) (EVar "tunedCalls"))) (DoLet false false (PVar "finish") (EIf (EFieldAccess (EFieldAccess (EVar "e") "input") "selfChecks") (EVar "finishCheckedText") (EVar "finishUncheckedText"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "finish") (EApp (EVar "RecordedGaps") (EUnOp "!" (EFieldAccess (EVar "e") "excusedCalls")))) (EIf (EVar "anchors") (EApp (EVar "declareSideEffect") (EVar "final")) (EVar "final"))) (EVar "coverage")) (EApp (EVar "joinNl") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "")))) (EApp (EVar "siteTrapDeclares") (EVar "e"))) (EIf (EVar "anchors") (EListLit (EApp (EVar "declareLine") (EVar "sideEffectDecl"))) (EListLit))) (EApp (EApp (EMethodRef "map") (EApp (EVar "retuneHeader") (EVar "headers"))) (EVar "lines"))) (EVar "siteFiles")) (EApp (EVar "siteTableLines") (EVar "e")))))))) (arm (PVar "defects") () (EApp (EVar "Err") (EVar "defects")))))))
(DTypeSig false "declareSideEffect" (TyFun (TyCon "SymbolRegistry") (TyCon "SymbolRegistry")))
(DFunDef false "declareSideEffect" ((PVar "reg")) (EApp (EApp (EVar "resultOr") (EVar "reg")) (EApp (EApp (EApp (EVar "declareRuntime") (EVar "moduleOrigin")) (EListLit (EVar "sideEffectDecl"))) (EVar "reg"))))
(DTypeSig false "retunedHeaders" (TyFun (TyCon "SymbolRegistry") (TyFun (TyCon "SymbolRegistry") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "String"))))))
(DFunDef false "retunedHeaders" ((PVar "written") (PVar "final") (PVar "names")) (ELetGroup ((lgb "header" (clause ((PVar "name")) (EMatch (ETuple (EApp (EApp (EVar "registeredPrototype") (EVar "written")) (EVar "name")) (EApp (EApp (EVar "registeredPrototype") (EVar "final")) (EVar "name"))) (arm (PTuple (PCon "Some" (PVar "old")) (PCon "Some" (PVar "new"))) () (EApp (EApp (EMethodRef "map") (ELam ((PVar "head")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "old")))) (ELit (LString " {"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "prototypeText") (EVar "name")) (EVar "new")))) (ELit (LString " {")))))) (EListLit (ELit (LString "define internal")) (ELit (LString "define"))))) (arm PWild () (EListLit)))))) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EDictApp "flatMap") (EVar "header")) (EVar "names"))) (EVar "omEmpty"))))
(DTypeSig false "retuneHeader" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "retuneHeader" ((PVar "headers") (PVar "line")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "define "))) (EVar "line")) (EApp (EApp (EVar "optionOr") (EVar "line")) (EApp (EApp (EVar "omLookup") (EVar "line")) (EVar "headers"))) (EVar "line")))
(DTypeSig true "emitProgramWithStats" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))))))
(DFunDef false "emitProgramWithStats" ((PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoLet false false (PVar "cfg") (EApp (EApp (EApp (EApp (EVar "programEmitConfig") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts"))) (DoLet false false (PVar "stats") (EApp (EVar "tableStats") (EVar "e"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EVar "text") (EVar "stats")))) (EApp (EApp (EApp (EApp (EApp (EVar "runStrictEmission") (EVar "e")) (EVar "input")) (EVar "plan")) (EVar "groups")) (EVar "implEntries"))))))
(DTypeSig true "emitProgram" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyCon "String"))))))
(DFunDef false "emitProgram" ((PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EApp (EApp (EApp (EVar "emitProgramMode") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "cp"))))
(DTypeSig true "emitProgramWithVmBridges" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "emitProgramWithVmBridges" ((PVar "names")) (EApp (EApp (EApp (EVar "emitVmProgram") (EIf (EApp (EVar "isEmptyL") (EVar "names")) (EVar "NoRegistration") (EVar "RegisterCells"))) (EVar "names")) (ELam (PWild) (ELit LUnit))))
(DTypeSig true "emitProgramForVmInterop" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitProgramForVmInterop" () (EApp (EApp (EApp (EVar "emitVmProgram") (EVar "RegisterCells")) (EListLit)) (ELam (PWild) (ELit LUnit))))
(DTypeSig false "exportBridges" (TyFun (TyApp (TyCon "List") (TyCon "PackageBinding")) (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "VmBridge")))))
(DFunDef false "exportBridges" ((PVar "rows")) (EApp (EVar "packageVmBridges") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EFieldAccess (EAnnot (EVar "row") (TyCon "PackageBinding")) "coreName"))) (EVar "rows"))))
(DTypeSig true "emitProgramForVmExports" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "emitProgramForVmExports" ((PVar "libs") (PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "libs")) (EApp (EVar "Ok") (ETuple (EListLit) (EListLit))) (EMatch (EApp (EApp (EVar "planPackage") (EVar "plan")) (EVar "cp")) (arm (PCon "Ok" (PVar "package")) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EVar "exportRowsFor") (EVar "libs")) (EVar "package")) (EApp (EApp (EVar "instanceRowsFor") (EVar "libs")) (EVar "package"))))) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (EApp (EApp (EVar "joinWith") (ELit (LString "; "))) (EVar "defects"))))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "rows") (PVar "instances")) () (ELet false (PVar "bridges") (EApp (EApp (EVar "exportBridges") (EVar "rows")) (EVar "cp")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitVmProgramPlanned") (EVar "RegisterExports")) (EVar "bridges")) (ELam ((PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitExportTable") (EVar "e")) (EVar "libs")) (EVar "rows")) (EVar "instances")) (EVar "plan")) (EVar "bridges")))) (EVar "input")) (EVar "plan")) (EVar "cp"))))))))
(DData Public "PackageEmission" () ((variant "PackageEmission" (ConNamed (field "text" (TyCon "String")) (field "plan" (TyCon "PackagePlan")) (field "initialisers" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))))) ())
(DTypeSig true "emitPackage" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "PackageEmission")))))))
(DFunDef false "emitPackage" ((PVar "libs") (PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EMethodRef "isEmpty") (EVar "libs")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "PackagePlan") (EListLit)) (EListLit)) (EListLit)) (EListLit))) (EApp (EApp (EVar "mapErr") (EApp (EVar "joinWith") (ELit (LString "; ")))) (EApp (EApp (EVar "planPackage") (EVar "plan")) (EVar "cp"))))) (ELam ((PVar "package")) (ELet false (PVar "rows") (EApp (EApp (EVar "exportRowsFor") (EVar "libs")) (EVar "package")) (ELet false (PVar "instances") (EApp (EApp (EVar "instanceRowsFor") (EVar "libs")) (EVar "package")) (ELet false (PVar "inits") (EApp (EApp (EVar "packageInitialisers") (EVar "libs")) (EVar "plan")) (ELet false (PVar "bridges") (EApp (EApp (EVar "exportBridges") (EVar "rows")) (EVar "cp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitVmProgramPlanned") (EVar "RegisterExports")) (EVar "bridges")) (ELam ((PVar "e")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitExportTable") (EVar "e")) (EVar "libs")) (EVar "rows")) (EVar "instances")) (EVar "plan")) (EVar "bridges"))) (DoExpr (EApp (EApp (EVar "emitPackageInits") (EVar "e")) (EVar "inits")))))) (ERecordUpdate (EVar "input") ((fa "noMain" (EVar "True"))))) (EVar "plan")) (EVar "cp"))) (ELam ((PVar "text")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "PackageEmission") (EVar "text")) (ERecordCreate "PackagePlan" ((fa "bindings" (EVar "rows")) (fa "methods" (EFieldAccess (EVar "package") "methods")) (fa "initializers" (EFieldAccess (EVar "package") "initializers")) (fa "instances" (EVar "instances"))))) (EVar "inits"))))))))))))
(DTypeSig false "emitVmProgram" (TyFun (TyCon "VmRegistration") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyFun (TyCon "Emit") (TyCon "Unit")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "emitVmProgram" ((PVar "registration") (PVar "names") (PVar "extra") (PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "planVmBridges") (EVar "names")) (EVar "cp"))) (ELam ((PVar "bridges")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitVmProgramPlanned") (EVar "registration")) (EVar "bridges")) (EVar "extra")) (EVar "input")) (EVar "plan")) (EVar "cp")))))
(DTypeSig false "emitVmProgramPlanned" (TyFun (TyCon "VmRegistration") (TyFun (TyApp (TyCon "List") (TyCon "VmBridge")) (TyFun (TyFun (TyCon "Emit") (TyCon "Unit")) (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))))))
(DFunDef false "emitVmProgramPlanned" ((PVar "registration") (PVar "bridges") (PVar "extra") (PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EIf (EBinOp "/=" (EFieldAccess (EVar "input") "emitHalf") (EVar "emitHalfWhole")) (EApp (EVar "Err") (ELit (LString "native VM bridges require whole-program emission"))) (ELet false (PVar "found") (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "cp")) (ELet false (PVar "cfg") (EApp (EApp (EApp (EApp (EVar "programEmitConfig") (EVar "Strict")) (EVar "input")) (EVar "plan")) (EVar "groups")) (ELet false (PVar "base") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts")) (ELet false (PVar "callbacks") (EMatch (ETuple (EVar "registration") (EVar "bridges")) (arm (PTuple (PCon "RegisterExports") (PCons PWild PWild)) () (EBlock (DoLet false false (PVar "arities") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EFieldAccess (EAnnot (EVar "b") (TyCon "VmBridge")) "name") (EFieldAccess (EVar "b") "arity")))) (EVar "bridges"))) (EVar "omEmpty"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EApp (EVar "PackageCallbacks") (EVar "arities")) (EApp (EVar "Ref") (EVar "omEmpty"))) (EApp (EVar "Ref") (EListLit))))))) (arm PWild () (EVar "None"))) (ELet false (PVar "e") (EMatch (EVar "registration") (arm (PCon "NoRegistration") () (EVar "base")) (arm (POr (PCon "RegisterCells") (PCon "RegisterExports")) () (ERecordUpdate (EVar "base") ((fa "staticCells" (EApp (EVar "Some") (EApp (EVar "Ref") (EListLit)))) (fa "packageCallbacks" (EVar "callbacks")))))) (ELet false PWild (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "found")) (EApp (EApp (EVar "mapErr") (EMethodRef "debug")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "runStrictEmissionBridges") (EVar "bridges")) (EVar "extra")) (EVar "e")) (EVar "input")) (EVar "plan")) (EVar "groups")) (EVar "implEntries")))))))))))
(DTypeSig true "emitProgramRecord" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitProgramRecord" ((PVar "input") (PVar "plan") (PVar "cp")) (EApp (EApp (EApp (EApp (EVar "emitProgramMode") (EVar "Record")) (EVar "input")) (EVar "plan")) (EVar "cp")))
(DTypeSig false "emitProgramMode" (TyFun (TyCon "GapMode") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "SymbolDefect"))) (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitProgramMode" ((PVar "gapMode") (PVar "input") (PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") PWild (PVar "facts")))) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "unprovidedExterns") (EVar "gapMode")) (EVar "input")) (EVar "plan")) (EVar "cp"))) (DoLet false false (PVar "cfg") (EApp (EApp (EApp (EApp (EVar "programEmitConfig") (EVar "gapMode")) (EVar "input")) (EVar "plan")) (EVar "groups"))) (DoLet false false (PVar "e") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "buildEmitState") (EVar "cfg")) (EVar "input")) (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EVar "facts"))) (DoExpr (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "found"))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "text")) (ETuple (EVar "text") (EApp (EVar "reverseL") (EUnOp "!" (EFieldAccess (EVar "e") "gapLog")))))) (EApp (EApp (EApp (EApp (EApp (EVar "runStrictEmission") (EVar "e")) (EVar "input")) (EVar "plan")) (EVar "groups")) (EVar "implEntries"))))))
(DTypeSig true "unprovidedExterns" (TyFun (TyCon "GapMode") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "ExternFinding")))))))
(DFunDef false "unprovidedExterns" ((PVar "mode") (PVar "input") (PVar "plan") (PVar "cp")) (EBlock (DoLet false false (PVar "findings") (EIf (EFieldAccess (EVar "input") "selfChecks") (EApp (EApp (EApp (EVar "validatedExterns") (EVar "input")) (EVar "plan")) (EVar "cp")) (EApp (EApp (EVar "externFindingsOf") (EVar "LlvmBackend")) (EVar "cp")))) (DoExpr (EMatch (EVar "mode") (arm (PCon "Record") () (EVar "findings")) (arm (PCon "Strict") () (EMatch (EVar "findings") (arm (PList) () (EListLit)) (arm (PVar "found") () (EApp (EVar "panic") (EApp (EVar "renderExternRefusal") (EVar "found"))))))))))
(DTypeSig false "validatedExterns" (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyApp (TyCon "List") (TyCon "ExternFinding"))))))
(DFunDef false "validatedExterns" ((PVar "input") (PVar "plan") (PVar "cp")) (EBlock (DoLet false false (PVar "validation") (EApp (EApp (EApp (EApp (EApp (EVar "validateForEmission") (EVar "LlvmBackend")) (EFieldAccess (EVar "input") "runtimeExterns")) (EFieldAccess (EVar "input") "manifestRequirement")) (EVar "plan")) (EVar "cp"))) (DoExpr (EMatch (EFieldAccess (EVar "validation") "defects") (arm (PCons (PVar "bad") PWild) () (EApp (EVar "panic") (EApp (EVar "coreDefectMessage") (EVar "bad")))) (arm (PList) () (EFieldAccess (EVar "validation") "externFindings"))))))
(DTypeSig true "noteUnprovidedExterns" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "ExternFinding")) (TyCon "Unit"))))
(DFunDef false "noteUnprovidedExterns" (PWild (PList)) (ELit LUnit))
(DFunDef false "noteUnprovidedExterns" ((PVar "e") (PCons (PVar "f") (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "noteGapAt") (EVar "e")) (EApp (EVar "findingBinding") (EVar "f"))) (EApp (EVar "renderExternFinding") (EVar "f")))) (DoExpr (EApp (EApp (EVar "noteUnprovidedExterns") (EVar "e")) (EVar "rest")))))
