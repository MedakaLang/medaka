# META
source_lines=321
stages=DESUGAR,MARK
# SOURCE
-- Building the state of an emission from its input and plan.

import backend.emit_plan.{EmitPlan, MethodTables, indexImplEntries}
import backend.emit_support.{bindNameMap}
import backend.extern_requirements.{
  ExternRequirements, RequirementBinding(..), requirementFacts
}
import backend.impl_groups.{ImplClauseGroup}
import backend.llvm_emit_globals.{initGlobalsReg}
import backend.llvm_emit_impls.{
  installImplIndex, installImplMethodSet, foreignImplKey, resolveImplGroup,
  numberGroups
}
import backend.llvm_emit_input.{EmitInput, foreignFacts}
import backend.llvm_emit_raw_plan.{
  collectFloatClosureFns, collectRawWorkers, collectFloatWorkers
}
import backend.llvm_emit_shapes.{isFnBind, fnBinds, valBinds}
import backend.llvm_emit_sigs.{installKnownFnMap, installSigMap}
import backend.llvm_emit_state.{
  GapMode, TrmcCtx(..), GDispCtx(..), ClauseReturn(..), Emit(..), emitHalfWhole,
  emitHalfPrelude, emitHalfProgram, packageMode, unitMode, withForeignRaw
}
import backend.llvm_emit_static_types.{
  binderRowsOf, programSigs, globalStampTys
}
import backend.llvm_emit_text.{scopeProgram, moduleOrigin}
import backend.llvm_emit_types.{LTy}
import backend.llvm_emit_unit_facts.{ForeignFn(..), UnitFacts, pickedRows}
import backend.llvm_symbols.{ModuleScope(..), emptyRegistry}
import backend.llvm_text_coverage.{CallModifier(..), emptyCoverage}
import backend.package_identity.{IdentityPlan, IdentityDefect}
import backend.trmc_analysis.{TrmcVerdicts}
import backend.trmc_analysis.{bindName, DispGroup}
import ir.constructor_facts.{ConstructorFacts}
import ir.core_ir.{
  CBind, CProgram(..), DeclFacts, MethodResultFact, noDeclFacts, CImplEntry,
  entryKey, entryMethod
}
import ir.call_modes.{ArityEnv(..), programArities}
import map as BM
import support.ordmap.{
  OrdMap, omDelete, omLookup, omFromNames, omFromPairs, omMapValues, omEmpty,
  omKeys
}
import support.util.{anyList}

-- [foreign] without the functions and values [groups] bind: a unit's own
-- copy of a worker another unit also made is the one it reads.
withoutOwn : List CBind -> UnitFacts -> UnitFacts
withoutOwn groups foreign = { foreign |
  ufFunctions =
    fold (acc b => omDelete (bindName b) acc) foreign.ufFunctions groups,
  ufValues = fold (acc b => omDelete (bindName b) acc) foreign.ufValues groups,
}

foreignFloatClosures : UnitFacts -> List String
foreignFloatClosures foreign =
  filterMap floatClosureName (BM.entries foreign.ufFunctions)

floatClosureName : (String, ForeignFn) -> Option String
floatClosureName (name, fn) = if fn.ffFloatClosure then Some name else None

withForeignArities : UnitFacts -> ArityEnv -> ArityEnv
withForeignArities foreign (ArityEnv binds ctors entries least) =
  ArityEnv
    (BM.union
      (omMapValues ((fn : ForeignFn) => fn.ffArity) foreign.ufFunctions)
      binds)
    ctors
    entries
    least

-- The gensym-id base for the PROGRAM half.  `freshId` names every LIFTED define —
-- `@mdk_lam_<scope>_N`, `@mdk_eta_*_<scope>_N`, `@mdk_pap_*` — and in the two
-- halves those have external linkage, so if the halves drew from the same range they
-- would collide on a symbol name (loudly, at link).  The halves are emitted by two
-- INDEPENDENT emitter runs, so give them disjoint ranges: the prelude half counts
-- up from 0, the program half from this base.  #2726 made the counter PER SCOPE,
-- which does not weaken the argument and does not strengthen it either: the two
-- halves can emit the same scope (the program half re-walks the prelude's own
-- bodies, `emitAsDeclares`), so the disjoint id ranges — not the scope word — stay
-- the thing that separates the names.  Every scope therefore starts at
-- `counter0`.  `preludeIdSpaceGuard` turns the
-- "0 .. base is enough for the prelude" assumption into a build-time check rather
-- than a hope — emitting core.mdk whole draws ~500 ids, four orders of magnitude
-- below the base — and it must check EVERY scope's counter, since any one of them
-- crossing the base is a collision.
programHalfIdBase : Int
programHalfIdBase = 1000000

export
preludeIdSpaceGuard : Emit -> Unit
preludeIdSpaceGuard e =
  if e.input.emitHalf == emitHalfPrelude then
    preludeIdSpaceGuardGo e (omKeys !e.counters)

preludeIdSpaceGuardGo : Emit -> List String -> Unit
preludeIdSpaceGuardGo _ [] = ()
preludeIdSpaceGuardGo e (k :: rest) =
  let n = optionOr e.counter0 (omLookup k !e.counters)
  if n >= programHalfIdBase then
    panic
      "prelude-object emit exhausted its gensym id space (scope '\{k}': \{intToString n} >= \{intToString programHalfIdBase}) — raise programHalfIdBase in llvm_emit_setup.mdk"
  else
    preludeIdSpaceGuardGo e rest

-- Shared per-program `EmitStateConfig` construction (F2-emit-stats-cleanup):
-- `emitProgramMode` and `emitProgramWithStats` built byte-identical configs
-- apart from `gapMode` — `emitProgramMode` threads its caller's mode through,
-- `emitProgramWithStats` always runs Strict. Extracted to ONE function so a
-- future edit to one caller's config can't silently diverge from the
-- other's with no gate to catch it.
export
programEmitConfig : GapMode ->
  EmitInput ->
  EmitPlan ->
  List CBind ->
  EmitStateConfig
programEmitConfig gapMode input plan groups = EmitStateConfig {
  counter0 = if input.emitHalf == emitHalfProgram then programHalfIdBase else 0,
  globalsReg0 = initGlobalsReg (valBinds groups),
  gapMode = gapMode,
  trmc = plan.trmc,
  methodResults = plan.methodResults,
  constructorFacts = plan.constructorFacts,
  identity = plan.identity,
  externRequirements = plan.externRequirements,
  dispGroups = Some plan.dispGroups,
  implGroups = plan.implGroups,
  methodTables = plan.methodTables,
}

-- Per-emission derived-state config (RUN-EMIT-002): the fields the six-row
-- divergence census found differing between emitProgramMode and
-- emitProgramGaps. Each is a value the caller supplies here — never a shared
-- default silently overwritten afterward (packet S-emit-input-record §5).
public export data EmitStateConfig = EmitStateConfig {
  counter0 : Int,
  globalsReg0 : OrdMap (Bool, LTy),
  gapMode : GapMode,
  trmc : TrmcVerdicts,
  methodResults : OrdMap (OrdMap MethodResultFact),
  constructorFacts : ConstructorFacts,
  identity : Result (List IdentityDefect) IdentityPlan,
  externRequirements : ExternRequirements,
  dispGroups : Option (List DispGroup),
  implGroups : List ImplClauseGroup,
  methodTables : MethodTables,
}

-- Row #5/#6 (RUN-EMIT-002: one disposition, not two): when the caller routes the
-- plan's dispatch-graph TMC groups (emitProgramMode), install them with their
-- tables; otherwise (`None`) leave `gDispGroups` empty, matching
-- emitProgramGaps' plain per-bind census.
installDispatchState : Emit -> Option (List DispGroup) -> List CBind -> Unit
installDispatchState e (Some groups) fnBindsList =
  installDispatchGroups e groups fnBindsList
installDispatchState e None _ = e.gDispGroups := []

-- (b′) dispatch-graph TMC: install the plan's groups (detected once, by
-- `emit_plan.buildEmitPlan`) before any fn emit, so emitFn can route group
-- members/roots, beside the tables the group emit reads.
installDispatchGroups : Emit -> List DispGroup -> List CBind -> Unit
installDispatchGroups e groups fnBindsList =
  e.gDispBinds := fnBindsList
  -- O(log P) member lookup for emitGDispMembers over the program's function
  -- binds; bindNameMap's leftmost-wins insert order gives first-match
  -- semantics (emit_support.mdk).
  e.gDispBindMap := bindNameMap fnBindsList
  e.gDispGroups := groups

-- ONE construction path (RUN-EMIT-002) for the per-emission derived state: the
-- `Emit` record literal, the nine `install*` calls, and the post-install
-- dispatch/float-state block — shared by emitProgramMode, emitProgramGaps,
-- and emitProgramWithStats (the last routes its config through the shared
-- `programEmitConfig`, not a separate literal, per F2-emit-stats-cleanup).
export
buildEmitState : EmitStateConfig ->
  EmitInput ->
  List CBind ->
  List (String, Int) ->
  List (String, String) ->
  List CImplEntry ->
  DeclFacts ->
  Emit
buildEmitState cfg input groups ctorArs ctorTypes implEntries facts =
  let rows = binderRowsOf facts.factBinders
  let foreign = withoutOwn groups (foreignFacts input)
  -- Bytecode entry checks the storage bounds of native literals just as it
  -- checks collector-owned cells. Record the literals of a program hosting it.
  -- A unit cannot tell whether its program does: another unit may name the
  -- entry points, and a stored unit serves programs of both kinds. So every
  -- unit records its own.
  let recordsCells =
    unitMode input
      || anyList
        (row => match row.selectedBinding
          RuntimeRequirement ("vmLoadInput" | "vmOpenSession" | "vmLoadObject" | "vmExecuteReported") =>
            True
          _ => False)
        cfg.externRequirements.rows
  let e = Emit {
    input = input,
    implNames = Ref omEmpty,
    defaultNames = Ref omEmpty,
    counter0 = cfg.counter0,
    trmc = cfg.trmc,
    methodResults = cfg.methodResults,
    constructorFacts = cfg.constructorFacts,
    typeRosters = Ref omEmpty,
    curModule = Ref scopeProgram,
    bindLinkage = Ref "",
    counters = Ref omEmpty,
    buf = Ref [],
    fnNames = Ref (map bindName (fnBinds groups) ++ omKeys foreign.ufFunctions),
    binderRows = rows,
    symbolOrigins = facts.factSymbolOrigins,
    externFacts = requirementFacts cfg.externRequirements,
    nativePrototypes = cfg.externRequirements.nativePrototypes,
    superCounts = omFromPairs facts.factSupers omEmpty,
    globalTys =
      BM.union
        (pickedRows ((_, stamp) => stamp) foreign.ufValues)
        (globalStampTys rows (filter (b => not (isFnBind b)) groups)),
    lams = Ref [],
    entryAllocas = Ref [],
    implEntries = Ref implEntries,
    implGroups = Ref [],
    arities =
      withForeignArities
        foreign
        (programArities
          (CProgram groups ctorArs ctorTypes implEntries [] noDeclFacts)),
    globalsReg =
      Ref
        (BM.union
          (omMapValues ((ty, _) => (True, ty)) foreign.ufValues)
          cfg.globalsReg0),
    gapMode = cfg.gapMode,
    gapLog = Ref [],
    curGapBind = Ref "?",
    defineCounter = Ref 0,
    closureRetTy = Ref [],
    directFn = Ref [],
    trmcCtx = Ref TrmcOff,
    gDispCtx = Ref GDispOff,
    clauseReturn = Ref JoinValue,
    nativeCallModifier = Ref OrdinaryCall,
    gDispGroups = Ref [],
    gDispBinds = Ref [],
    gDispBindMap = Ref omEmpty,
    curImplTag = Ref "",
    curSelfFnParams = Ref [],
    knownFnMap = Ref None,
    sigMap = Ref None,
    implsByMethod = Ref None,
    implMethodSet = Ref None,
    identity = cfg.identity,
    methodTables = cfg.methodTables,
    implGroupAt = Ref omEmpty,
    slotCache = Ref omEmpty,
    defaultReceiver = Ref None,
    superCountGlobals = Ref omEmpty,
    sharedCallHelpers = Ref omEmpty,
    vectorArities = Ref [],
    dictConstCache = Ref omEmpty,
    staticCells = if recordsCells then Some (Ref []) else None,
    strLitCache = Ref omEmpty,
    closConstCache = Ref omEmpty,
    floatClosureFns = Ref [],
    rawWorkers = Ref omEmpty,
    packageCallbacks = None,
    packageSites = if packageMode input then Some (Ref BM.empty) else None,
    siteTraps = Ref [],
    siteRefs = Ref omEmpty,
    loadsObjects = Ref False,
    symbols =
      Ref
        (emptyRegistry (if input.emitHalf == emitHalfWhole
          && not (unitMode input) then
          WholeModule
        else
          ModuleHalf)),
    coverage = Ref emptyCoverage,
    excusedCalls = Ref [],
    symbolDefects = Ref [],
    symOrigin = Ref moduleOrigin,
    hiddenDefines = Ref None,
    internalDefines = Ref omEmpty,
    exported = Ref omEmpty,
    keptSymbols = Ref omEmpty,
    declaredForeign = Ref [],
    rostersAsked = Ref [],
    foreignImpls =
      omFromNames
        (map
          (ent => foreignImplKey (entryMethod ent) (entryKey ent))
          foreign.ufImpls)
        omEmpty,
    orScope = Ref None,
  }
  installKnownFnMap
    e
    (map bindName (fnBinds groups))
    (omMapValues (_ => ()) foreign.ufFunctions)
  installSigMap
    e
    (programSigs e (fnBinds groups))
    (omMapValues ((fn : ForeignFn) => fn.ffSig) foreign.ufFunctions)
  installImplIndex e implEntries
  installImplMethodSet e implEntries
  let ordinalEntries = indexImplEntries implEntries 0 omEmpty
  e.implGroups := map (resolveImplGroup e ordinalEntries) cfg.implGroups
  e.implGroupAt := omFromPairs (numberGroups 0 !e.implGroups) omEmpty
  installDispatchState e cfg.dispGroups (fnBinds groups)
  e.floatClosureFns :=
    collectFloatClosureFns e (fnBinds groups) ++ foreignFloatClosures foreign
  e.rawWorkers := withForeignRaw e (collectRawWorkers e (fnBinds groups))
  collectFloatWorkers e (fnBinds groups)
  e
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "MethodTables" false) (mem "indexImplEntries" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindNameMap" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "ExternRequirements" false) (mem "RequirementBinding" true) (mem "requirementFacts" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "initGlobalsReg" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "installImplIndex" false) (mem "installImplMethodSet" false) (mem "foreignImplKey" false) (mem "resolveImplGroup" false) (mem "numberGroups" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false) (mem "foreignFacts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_raw_plan") ((mem "collectFloatClosureFns" false) (mem "collectRawWorkers" false) (mem "collectFloatWorkers" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "isFnBind" false) (mem "fnBinds" false) (mem "valBinds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "installKnownFnMap" false) (mem "installSigMap" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" false) (mem "TrmcCtx" true) (mem "GDispCtx" true) (mem "ClauseReturn" true) (mem "Emit" true) (mem "emitHalfWhole" false) (mem "emitHalfPrelude" false) (mem "emitHalfProgram" false) (mem "packageMode" false) (mem "unitMode" false) (mem "withForeignRaw" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "binderRowsOf" false) (mem "programSigs" false) (mem "globalStampTys" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "scopeProgram" false) (mem "moduleOrigin" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "ForeignFn" true) (mem "UnitFacts" false) (mem "pickedRows" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "ModuleScope" true) (mem "emptyRegistry" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true) (mem "emptyCoverage" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "IdentityDefect" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "TrmcVerdicts" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false) (mem "DispGroup" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" false) (mem "CProgram" true) (mem "DeclFacts" false) (mem "MethodResultFact" false) (mem "noDeclFacts" false) (mem "CImplEntry" false) (mem "entryKey" false) (mem "entryMethod" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "ArityEnv" true) (mem "programArities" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omMapValues" false) (mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false))))
(DTypeSig false "withoutOwn" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "UnitFacts") (TyCon "UnitFacts"))))
(DFunDef false "withoutOwn" ((PVar "groups") (PVar "foreign")) (ERecordUpdate (EVar "foreign") ((fa "ufFunctions" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EVar "omDelete") (EApp (EVar "bindName") (EVar "b"))) (EVar "acc")))) (EFieldAccess (EVar "foreign") "ufFunctions")) (EVar "groups"))) (fa "ufValues" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EVar "omDelete") (EApp (EVar "bindName") (EVar "b"))) (EVar "acc")))) (EFieldAccess (EVar "foreign") "ufValues")) (EVar "groups"))))))
(DTypeSig false "foreignFloatClosures" (TyFun (TyCon "UnitFacts") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "foreignFloatClosures" ((PVar "foreign")) (EApp (EApp (EVar "filterMap") (EVar "floatClosureName")) (EApp (EVar "BM.entries") (EFieldAccess (EVar "foreign") "ufFunctions"))))
(DTypeSig false "floatClosureName" (TyFun (TyTuple (TyCon "String") (TyCon "ForeignFn")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "floatClosureName" ((PTuple (PVar "name") (PVar "fn"))) (EIf (EFieldAccess (EVar "fn") "ffFloatClosure") (EApp (EVar "Some") (EVar "name")) (EVar "None")))
(DTypeSig false "withForeignArities" (TyFun (TyCon "UnitFacts") (TyFun (TyCon "ArityEnv") (TyCon "ArityEnv"))))
(DFunDef false "withForeignArities" ((PVar "foreign") (PCon "ArityEnv" (PVar "binds") (PVar "ctors") (PVar "entries") (PVar "least"))) (EApp (EApp (EApp (EApp (EVar "ArityEnv") (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "omMapValues") (ELam ((PVar "fn")) (ELet false PWild (EAnnot (EVar "fn") (TyCon "ForeignFn")) (EFieldAccess (EVar "fn") "ffArity")))) (EFieldAccess (EVar "foreign") "ufFunctions"))) (EVar "binds"))) (EVar "ctors")) (EVar "entries")) (EVar "least")))
(DTypeSig false "programHalfIdBase" (TyCon "Int"))
(DFunDef false "programHalfIdBase" () (ELit (LInt 1000000)))
(DTypeSig true "preludeIdSpaceGuard" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "preludeIdSpaceGuard" ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude")) (EApp (EApp (EVar "preludeIdSpaceGuardGo") (EVar "e")) (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "e") "counters")))) (ELit LUnit)))
(DTypeSig false "preludeIdSpaceGuardGo" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "preludeIdSpaceGuardGo" (PWild (PList)) (ELit LUnit))
(DFunDef false "preludeIdSpaceGuardGo" ((PVar "e") (PCons (PVar "k") (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "e") "counter0")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "e") "counters"))))) (DoExpr (EIf (EBinOp ">=" (EVar "n") (EVar "programHalfIdBase")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "prelude-object emit exhausted its gensym id space (scope '")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " >= "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "programHalfIdBase")))) (ELit (LString ") — raise programHalfIdBase in llvm_emit_setup.mdk")))) (EApp (EApp (EVar "preludeIdSpaceGuardGo") (EVar "e")) (EVar "rest"))))))
(DTypeSig true "programEmitConfig" (TyFun (TyCon "GapMode") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "EmitStateConfig"))))))
(DFunDef false "programEmitConfig" ((PVar "gapMode") (PVar "input") (PVar "plan") (PVar "groups")) (ERecordCreate "EmitStateConfig" ((fa "counter0" (EIf (EBinOp "==" (EFieldAccess (EVar "input") "emitHalf") (EVar "emitHalfProgram")) (EVar "programHalfIdBase") (ELit (LInt 0)))) (fa "globalsReg0" (EApp (EVar "initGlobalsReg") (EApp (EVar "valBinds") (EVar "groups")))) (fa "gapMode" (EVar "gapMode")) (fa "trmc" (EFieldAccess (EVar "plan") "trmc")) (fa "methodResults" (EFieldAccess (EVar "plan") "methodResults")) (fa "constructorFacts" (EFieldAccess (EVar "plan") "constructorFacts")) (fa "identity" (EFieldAccess (EVar "plan") "identity")) (fa "externRequirements" (EFieldAccess (EVar "plan") "externRequirements")) (fa "dispGroups" (EApp (EVar "Some") (EFieldAccess (EVar "plan") "dispGroups"))) (fa "implGroups" (EFieldAccess (EVar "plan") "implGroups")) (fa "methodTables" (EFieldAccess (EVar "plan") "methodTables")))))
(DData Public "EmitStateConfig" () ((variant "EmitStateConfig" (ConNamed (field "counter0" (TyCon "Int")) (field "globalsReg0" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy")))) (field "gapMode" (TyCon "GapMode")) (field "trmc" (TyCon "TrmcVerdicts")) (field "methodResults" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "MethodResultFact")))) (field "constructorFacts" (TyCon "ConstructorFacts")) (field "identity" (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "IdentityPlan"))) (field "externRequirements" (TyCon "ExternRequirements")) (field "dispGroups" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispGroup")))) (field "implGroups" (TyApp (TyCon "List") (TyCon "ImplClauseGroup"))) (field "methodTables" (TyCon "MethodTables"))))) ())
(DTypeSig false "installDispatchState" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispGroup"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "installDispatchState" ((PVar "e") (PCon "Some" (PVar "groups")) (PVar "fnBindsList")) (EApp (EApp (EApp (EVar "installDispatchGroups") (EVar "e")) (EVar "groups")) (EVar "fnBindsList")))
(DFunDef false "installDispatchState" ((PVar "e") (PCon "None") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispGroups")) (EListLit)))
(DTypeSig false "installDispatchGroups" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "DispGroup")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "installDispatchGroups" ((PVar "e") (PVar "groups") (PVar "fnBindsList")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispBinds")) (EVar "fnBindsList"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispBindMap")) (EApp (EVar "bindNameMap") (EVar "fnBindsList")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispGroups")) (EVar "groups")))))
(DTypeSig true "buildEmitState" (TyFun (TyCon "EmitStateConfig") (TyFun (TyCon "EmitInput") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "DeclFacts") (TyCon "Emit")))))))))
(DFunDef false "buildEmitState" ((PVar "cfg") (PVar "input") (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") (PVar "facts")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "binderRowsOf") (EFieldAccess (EVar "facts") "factBinders"))) (DoLet false false (PVar "foreign") (EApp (EApp (EVar "withoutOwn") (EVar "groups")) (EApp (EVar "foreignFacts") (EVar "input")))) (DoLet false false (PVar "recordsCells") (EBinOp "||" (EApp (EVar "unitMode") (EVar "input")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (POr (PLit (LString "vmLoadInput")) (PLit (LString "vmOpenSession")) (PLit (LString "vmLoadObject")) (PLit (LString "vmExecuteReported")))) () (EVar "True")) (arm PWild () (EVar "False"))))) (EFieldAccess (EFieldAccess (EVar "cfg") "externRequirements") "rows")))) (DoLet false false (PVar "e") (ERecordCreate "Emit" ((fa "input" (EVar "input")) (fa "implNames" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "defaultNames" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "counter0" (EFieldAccess (EVar "cfg") "counter0")) (fa "trmc" (EFieldAccess (EVar "cfg") "trmc")) (fa "methodResults" (EFieldAccess (EVar "cfg") "methodResults")) (fa "constructorFacts" (EFieldAccess (EVar "cfg") "constructorFacts")) (fa "typeRosters" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "curModule" (EApp (EVar "Ref") (EVar "scopeProgram"))) (fa "bindLinkage" (EApp (EVar "Ref") (ELit (LString "")))) (fa "counters" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "buf" (EApp (EVar "Ref") (EListLit))) (fa "fnNames" (EApp (EVar "Ref") (EBinOp "++" (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EVar "fnBinds") (EVar "groups"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "foreign") "ufFunctions"))))) (fa "binderRows" (EVar "rows")) (fa "symbolOrigins" (EFieldAccess (EVar "facts") "factSymbolOrigins")) (fa "externFacts" (EApp (EVar "requirementFacts") (EFieldAccess (EVar "cfg") "externRequirements"))) (fa "nativePrototypes" (EFieldAccess (EFieldAccess (EVar "cfg") "externRequirements") "nativePrototypes")) (fa "superCounts" (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "facts") "factSupers")) (EVar "omEmpty"))) (fa "globalTys" (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "pickedRows") (ELam ((PTuple PWild (PVar "stamp"))) (EVar "stamp"))) (EFieldAccess (EVar "foreign") "ufValues"))) (EApp (EApp (EVar "globalStampTys") (EVar "rows")) (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isFnBind") (EVar "b"))))) (EVar "groups"))))) (fa "lams" (EApp (EVar "Ref") (EListLit))) (fa "entryAllocas" (EApp (EVar "Ref") (EListLit))) (fa "implEntries" (EApp (EVar "Ref") (EVar "implEntries"))) (fa "implGroups" (EApp (EVar "Ref") (EListLit))) (fa "arities" (EApp (EApp (EVar "withForeignArities") (EVar "foreign")) (EApp (EVar "programArities") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EListLit)) (EVar "noDeclFacts"))))) (fa "globalsReg" (EApp (EVar "Ref") (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "omMapValues") (ELam ((PTuple (PVar "ty") PWild)) (ETuple (EVar "True") (EVar "ty")))) (EFieldAccess (EVar "foreign") "ufValues"))) (EFieldAccess (EVar "cfg") "globalsReg0")))) (fa "gapMode" (EFieldAccess (EVar "cfg") "gapMode")) (fa "gapLog" (EApp (EVar "Ref") (EListLit))) (fa "curGapBind" (EApp (EVar "Ref") (ELit (LString "?")))) (fa "defineCounter" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "closureRetTy" (EApp (EVar "Ref") (EListLit))) (fa "directFn" (EApp (EVar "Ref") (EListLit))) (fa "trmcCtx" (EApp (EVar "Ref") (EVar "TrmcOff"))) (fa "gDispCtx" (EApp (EVar "Ref") (EVar "GDispOff"))) (fa "clauseReturn" (EApp (EVar "Ref") (EVar "JoinValue"))) (fa "nativeCallModifier" (EApp (EVar "Ref") (EVar "OrdinaryCall"))) (fa "gDispGroups" (EApp (EVar "Ref") (EListLit))) (fa "gDispBinds" (EApp (EVar "Ref") (EListLit))) (fa "gDispBindMap" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "curImplTag" (EApp (EVar "Ref") (ELit (LString "")))) (fa "curSelfFnParams" (EApp (EVar "Ref") (EListLit))) (fa "knownFnMap" (EApp (EVar "Ref") (EVar "None"))) (fa "sigMap" (EApp (EVar "Ref") (EVar "None"))) (fa "implsByMethod" (EApp (EVar "Ref") (EVar "None"))) (fa "implMethodSet" (EApp (EVar "Ref") (EVar "None"))) (fa "identity" (EFieldAccess (EVar "cfg") "identity")) (fa "methodTables" (EFieldAccess (EVar "cfg") "methodTables")) (fa "implGroupAt" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "slotCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "defaultReceiver" (EApp (EVar "Ref") (EVar "None"))) (fa "superCountGlobals" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "sharedCallHelpers" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "vectorArities" (EApp (EVar "Ref") (EListLit))) (fa "dictConstCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "staticCells" (EIf (EVar "recordsCells") (EApp (EVar "Some") (EApp (EVar "Ref") (EListLit))) (EVar "None"))) (fa "strLitCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "closConstCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "floatClosureFns" (EApp (EVar "Ref") (EListLit))) (fa "rawWorkers" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "packageCallbacks" (EVar "None")) (fa "packageSites" (EIf (EApp (EVar "packageMode") (EVar "input")) (EApp (EVar "Some") (EApp (EVar "Ref") (EVar "BM.empty"))) (EVar "None"))) (fa "siteTraps" (EApp (EVar "Ref") (EListLit))) (fa "siteRefs" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "loadsObjects" (EApp (EVar "Ref") (EVar "False"))) (fa "symbols" (EApp (EVar "Ref") (EApp (EVar "emptyRegistry") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "input") "emitHalf") (EVar "emitHalfWhole")) (EApp (EVar "not") (EApp (EVar "unitMode") (EVar "input")))) (EVar "WholeModule") (EVar "ModuleHalf"))))) (fa "coverage" (EApp (EVar "Ref") (EVar "emptyCoverage"))) (fa "excusedCalls" (EApp (EVar "Ref") (EListLit))) (fa "symbolDefects" (EApp (EVar "Ref") (EListLit))) (fa "symOrigin" (EApp (EVar "Ref") (EVar "moduleOrigin"))) (fa "hiddenDefines" (EApp (EVar "Ref") (EVar "None"))) (fa "internalDefines" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "exported" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "keptSymbols" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "declaredForeign" (EApp (EVar "Ref") (EListLit))) (fa "rostersAsked" (EApp (EVar "Ref") (EListLit))) (fa "foreignImpls" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PVar "ent")) (EApp (EApp (EVar "foreignImplKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent"))))) (EFieldAccess (EVar "foreign") "ufImpls"))) (EVar "omEmpty"))) (fa "orScope" (EApp (EVar "Ref") (EVar "None")))))) (DoExpr (EApp (EApp (EApp (EVar "installKnownFnMap") (EVar "e")) (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EVar "fnBinds") (EVar "groups")))) (EApp (EApp (EVar "omMapValues") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "foreign") "ufFunctions")))) (DoExpr (EApp (EApp (EApp (EVar "installSigMap") (EVar "e")) (EApp (EApp (EVar "programSigs") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))) (EApp (EApp (EVar "omMapValues") (ELam ((PVar "fn")) (ELet false PWild (EAnnot (EVar "fn") (TyCon "ForeignFn")) (EFieldAccess (EVar "fn") "ffSig")))) (EFieldAccess (EVar "foreign") "ufFunctions")))) (DoExpr (EApp (EApp (EVar "installImplIndex") (EVar "e")) (EVar "implEntries"))) (DoExpr (EApp (EApp (EVar "installImplMethodSet") (EVar "e")) (EVar "implEntries"))) (DoLet false false (PVar "ordinalEntries") (EApp (EApp (EApp (EVar "indexImplEntries") (EVar "implEntries")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implGroups")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "resolveImplGroup") (EVar "e")) (EVar "ordinalEntries"))) (EFieldAccess (EVar "cfg") "implGroups")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implGroupAt")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "numberGroups") (ELit (LInt 0))) (EUnOp "!" (EFieldAccess (EVar "e") "implGroups")))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EApp (EVar "installDispatchState") (EVar "e")) (EFieldAccess (EVar "cfg") "dispGroups")) (EApp (EVar "fnBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "floatClosureFns")) (EBinOp "++" (EApp (EApp (EVar "collectFloatClosureFns") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups"))) (EApp (EVar "foreignFloatClosures") (EVar "foreign"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EVar "withForeignRaw") (EVar "e")) (EApp (EApp (EVar "collectRawWorkers") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))))) (DoExpr (EApp (EApp (EVar "collectFloatWorkers") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))) (DoExpr (EVar "e"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "MethodTables" false) (mem "indexImplEntries" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindNameMap" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "ExternRequirements" false) (mem "RequirementBinding" true) (mem "requirementFacts" false))))
(DUse false (UseGroup ("backend" "impl_groups") ((mem "ImplClauseGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "initGlobalsReg" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "installImplIndex" false) (mem "installImplMethodSet" false) (mem "foreignImplKey" false) (mem "resolveImplGroup" false) (mem "numberGroups" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "EmitInput" false) (mem "foreignFacts" false))))
(DUse false (UseGroup ("backend" "llvm_emit_raw_plan") ((mem "collectFloatClosureFns" false) (mem "collectRawWorkers" false) (mem "collectFloatWorkers" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "isFnBind" false) (mem "fnBinds" false) (mem "valBinds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "installKnownFnMap" false) (mem "installSigMap" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "GapMode" false) (mem "TrmcCtx" true) (mem "GDispCtx" true) (mem "ClauseReturn" true) (mem "Emit" true) (mem "emitHalfWhole" false) (mem "emitHalfPrelude" false) (mem "emitHalfProgram" false) (mem "packageMode" false) (mem "unitMode" false) (mem "withForeignRaw" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "binderRowsOf" false) (mem "programSigs" false) (mem "globalStampTys" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "scopeProgram" false) (mem "moduleOrigin" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "ForeignFn" true) (mem "UnitFacts" false) (mem "pickedRows" false))))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "ModuleScope" true) (mem "emptyRegistry" false))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true) (mem "emptyCoverage" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "IdentityDefect" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "TrmcVerdicts" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false) (mem "DispGroup" false))))
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" false) (mem "CProgram" true) (mem "DeclFacts" false) (mem "MethodResultFact" false) (mem "noDeclFacts" false) (mem "CImplEntry" false) (mem "entryKey" false) (mem "entryMethod" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "ArityEnv" true) (mem "programArities" false))))
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omDelete" false) (mem "omLookup" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omMapValues" false) (mem "omEmpty" false) (mem "omKeys" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false))))
(DTypeSig false "withoutOwn" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "UnitFacts") (TyCon "UnitFacts"))))
(DFunDef false "withoutOwn" ((PVar "groups") (PVar "foreign")) (ERecordUpdate (EVar "foreign") ((fa "ufFunctions" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EVar "omDelete") (EApp (EVar "bindName") (EVar "b"))) (EVar "acc")))) (EFieldAccess (EVar "foreign") "ufFunctions")) (EVar "groups"))) (fa "ufValues" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "b")) (EApp (EApp (EVar "omDelete") (EApp (EVar "bindName") (EVar "b"))) (EVar "acc")))) (EFieldAccess (EVar "foreign") "ufValues")) (EVar "groups"))))))
(DTypeSig false "foreignFloatClosures" (TyFun (TyCon "UnitFacts") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "foreignFloatClosures" ((PVar "foreign")) (EApp (EApp (EMethodRef "filterMap") (EVar "floatClosureName")) (EApp (EVar "BM.entries") (EFieldAccess (EVar "foreign") "ufFunctions"))))
(DTypeSig false "floatClosureName" (TyFun (TyTuple (TyCon "String") (TyCon "ForeignFn")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "floatClosureName" ((PTuple (PVar "name") (PVar "fn"))) (EIf (EFieldAccess (EVar "fn") "ffFloatClosure") (EApp (EVar "Some") (EVar "name")) (EVar "None")))
(DTypeSig false "withForeignArities" (TyFun (TyCon "UnitFacts") (TyFun (TyCon "ArityEnv") (TyCon "ArityEnv"))))
(DFunDef false "withForeignArities" ((PVar "foreign") (PCon "ArityEnv" (PVar "binds") (PVar "ctors") (PVar "entries") (PVar "least"))) (EApp (EApp (EApp (EApp (EVar "ArityEnv") (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "omMapValues") (ELam ((PVar "fn")) (ELet false PWild (EAnnot (EVar "fn") (TyCon "ForeignFn")) (EFieldAccess (EVar "fn") "ffArity")))) (EFieldAccess (EVar "foreign") "ufFunctions"))) (EVar "binds"))) (EVar "ctors")) (EVar "entries")) (EVar "least")))
(DTypeSig false "programHalfIdBase" (TyCon "Int"))
(DFunDef false "programHalfIdBase" () (ELit (LInt 1000000)))
(DTypeSig true "preludeIdSpaceGuard" (TyFun (TyCon "Emit") (TyCon "Unit")))
(DFunDef false "preludeIdSpaceGuard" ((PVar "e")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude")) (EApp (EApp (EVar "preludeIdSpaceGuardGo") (EVar "e")) (EApp (EVar "omKeys") (EUnOp "!" (EFieldAccess (EVar "e") "counters")))) (ELit LUnit)))
(DTypeSig false "preludeIdSpaceGuardGo" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))
(DFunDef false "preludeIdSpaceGuardGo" (PWild (PList)) (ELit LUnit))
(DFunDef false "preludeIdSpaceGuardGo" ((PVar "e") (PCons (PVar "k") (PVar "rest"))) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EVar "optionOr") (EFieldAccess (EVar "e") "counter0")) (EApp (EApp (EVar "omLookup") (EVar "k")) (EUnOp "!" (EFieldAccess (EVar "e") "counters"))))) (DoExpr (EIf (EBinOp ">=" (EVar "n") (EVar "programHalfIdBase")) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "prelude-object emit exhausted its gensym id space (scope '")) (EApp (EVar "$core.display") (EVar "k"))) (ELit (LString "': "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " >= "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "programHalfIdBase")))) (ELit (LString ") — raise programHalfIdBase in llvm_emit_setup.mdk")))) (EApp (EApp (EVar "preludeIdSpaceGuardGo") (EVar "e")) (EVar "rest"))))))
(DTypeSig true "programEmitConfig" (TyFun (TyCon "GapMode") (TyFun (TyCon "EmitInput") (TyFun (TyCon "EmitPlan") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "EmitStateConfig"))))))
(DFunDef false "programEmitConfig" ((PVar "gapMode") (PVar "input") (PVar "plan") (PVar "groups")) (ERecordCreate "EmitStateConfig" ((fa "counter0" (EIf (EBinOp "==" (EFieldAccess (EVar "input") "emitHalf") (EVar "emitHalfProgram")) (EVar "programHalfIdBase") (ELit (LInt 0)))) (fa "globalsReg0" (EApp (EVar "initGlobalsReg") (EApp (EVar "valBinds") (EVar "groups")))) (fa "gapMode" (EVar "gapMode")) (fa "trmc" (EFieldAccess (EVar "plan") "trmc")) (fa "methodResults" (EFieldAccess (EVar "plan") "methodResults")) (fa "constructorFacts" (EFieldAccess (EVar "plan") "constructorFacts")) (fa "identity" (EFieldAccess (EVar "plan") "identity")) (fa "externRequirements" (EFieldAccess (EVar "plan") "externRequirements")) (fa "dispGroups" (EApp (EVar "Some") (EFieldAccess (EVar "plan") "dispGroups"))) (fa "implGroups" (EFieldAccess (EVar "plan") "implGroups")) (fa "methodTables" (EFieldAccess (EVar "plan") "methodTables")))))
(DData Public "EmitStateConfig" () ((variant "EmitStateConfig" (ConNamed (field "counter0" (TyCon "Int")) (field "globalsReg0" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy")))) (field "gapMode" (TyCon "GapMode")) (field "trmc" (TyCon "TrmcVerdicts")) (field "methodResults" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "MethodResultFact")))) (field "constructorFacts" (TyCon "ConstructorFacts")) (field "identity" (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyCon "IdentityDefect"))) (TyCon "IdentityPlan"))) (field "externRequirements" (TyCon "ExternRequirements")) (field "dispGroups" (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispGroup")))) (field "implGroups" (TyApp (TyCon "List") (TyCon "ImplClauseGroup"))) (field "methodTables" (TyCon "MethodTables"))))) ())
(DTypeSig false "installDispatchState" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "DispGroup"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "installDispatchState" ((PVar "e") (PCon "Some" (PVar "groups")) (PVar "fnBindsList")) (EApp (EApp (EApp (EVar "installDispatchGroups") (EVar "e")) (EVar "groups")) (EVar "fnBindsList")))
(DFunDef false "installDispatchState" ((PVar "e") (PCon "None") PWild) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispGroups")) (EListLit)))
(DTypeSig false "installDispatchGroups" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "DispGroup")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit")))))
(DFunDef false "installDispatchGroups" ((PVar "e") (PVar "groups") (PVar "fnBindsList")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispBinds")) (EVar "fnBindsList"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispBindMap")) (EApp (EVar "bindNameMap") (EVar "fnBindsList")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispGroups")) (EVar "groups")))))
(DTypeSig true "buildEmitState" (TyFun (TyCon "EmitStateConfig") (TyFun (TyCon "EmitInput") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyCon "DeclFacts") (TyCon "Emit")))))))))
(DFunDef false "buildEmitState" ((PVar "cfg") (PVar "input") (PVar "groups") (PVar "ctorArs") (PVar "ctorTypes") (PVar "implEntries") (PVar "facts")) (EBlock (DoLet false false (PVar "rows") (EApp (EVar "binderRowsOf") (EFieldAccess (EVar "facts") "factBinders"))) (DoLet false false (PVar "foreign") (EApp (EApp (EVar "withoutOwn") (EVar "groups")) (EApp (EVar "foreignFacts") (EVar "input")))) (DoLet false false (PVar "recordsCells") (EBinOp "||" (EApp (EVar "unitMode") (EVar "input")) (EApp (EApp (EVar "anyList") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "selectedBinding") (arm (PCon "RuntimeRequirement" (POr (PLit (LString "vmLoadInput")) (PLit (LString "vmOpenSession")) (PLit (LString "vmLoadObject")) (PLit (LString "vmExecuteReported")))) () (EVar "True")) (arm PWild () (EVar "False"))))) (EFieldAccess (EFieldAccess (EVar "cfg") "externRequirements") "rows")))) (DoLet false false (PVar "e") (ERecordCreate "Emit" ((fa "input" (EVar "input")) (fa "implNames" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "defaultNames" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "counter0" (EFieldAccess (EVar "cfg") "counter0")) (fa "trmc" (EFieldAccess (EVar "cfg") "trmc")) (fa "methodResults" (EFieldAccess (EVar "cfg") "methodResults")) (fa "constructorFacts" (EFieldAccess (EVar "cfg") "constructorFacts")) (fa "typeRosters" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "curModule" (EApp (EVar "Ref") (EVar "scopeProgram"))) (fa "bindLinkage" (EApp (EVar "Ref") (ELit (LString "")))) (fa "counters" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "buf" (EApp (EVar "Ref") (EListLit))) (fa "fnNames" (EApp (EVar "Ref") (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EVar "fnBinds") (EVar "groups"))) (EApp (EVar "omKeys") (EFieldAccess (EVar "foreign") "ufFunctions"))))) (fa "binderRows" (EVar "rows")) (fa "symbolOrigins" (EFieldAccess (EVar "facts") "factSymbolOrigins")) (fa "externFacts" (EApp (EVar "requirementFacts") (EFieldAccess (EVar "cfg") "externRequirements"))) (fa "nativePrototypes" (EFieldAccess (EFieldAccess (EVar "cfg") "externRequirements") "nativePrototypes")) (fa "superCounts" (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "facts") "factSupers")) (EVar "omEmpty"))) (fa "globalTys" (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "pickedRows") (ELam ((PTuple PWild (PVar "stamp"))) (EVar "stamp"))) (EFieldAccess (EVar "foreign") "ufValues"))) (EApp (EApp (EVar "globalStampTys") (EVar "rows")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isFnBind") (EVar "b"))))) (EVar "groups"))))) (fa "lams" (EApp (EVar "Ref") (EListLit))) (fa "entryAllocas" (EApp (EVar "Ref") (EListLit))) (fa "implEntries" (EApp (EVar "Ref") (EVar "implEntries"))) (fa "implGroups" (EApp (EVar "Ref") (EListLit))) (fa "arities" (EApp (EApp (EVar "withForeignArities") (EVar "foreign")) (EApp (EVar "programArities") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "implEntries")) (EListLit)) (EVar "noDeclFacts"))))) (fa "globalsReg" (EApp (EVar "Ref") (EApp (EApp (EVar "BM.union") (EApp (EApp (EVar "omMapValues") (ELam ((PTuple (PVar "ty") PWild)) (ETuple (EVar "True") (EVar "ty")))) (EFieldAccess (EVar "foreign") "ufValues"))) (EFieldAccess (EVar "cfg") "globalsReg0")))) (fa "gapMode" (EFieldAccess (EVar "cfg") "gapMode")) (fa "gapLog" (EApp (EVar "Ref") (EListLit))) (fa "curGapBind" (EApp (EVar "Ref") (ELit (LString "?")))) (fa "defineCounter" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "closureRetTy" (EApp (EVar "Ref") (EListLit))) (fa "directFn" (EApp (EVar "Ref") (EListLit))) (fa "trmcCtx" (EApp (EVar "Ref") (EVar "TrmcOff"))) (fa "gDispCtx" (EApp (EVar "Ref") (EVar "GDispOff"))) (fa "clauseReturn" (EApp (EVar "Ref") (EVar "JoinValue"))) (fa "nativeCallModifier" (EApp (EVar "Ref") (EVar "OrdinaryCall"))) (fa "gDispGroups" (EApp (EVar "Ref") (EListLit))) (fa "gDispBinds" (EApp (EVar "Ref") (EListLit))) (fa "gDispBindMap" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "curImplTag" (EApp (EVar "Ref") (ELit (LString "")))) (fa "curSelfFnParams" (EApp (EVar "Ref") (EListLit))) (fa "knownFnMap" (EApp (EVar "Ref") (EVar "None"))) (fa "sigMap" (EApp (EVar "Ref") (EVar "None"))) (fa "implsByMethod" (EApp (EVar "Ref") (EVar "None"))) (fa "implMethodSet" (EApp (EVar "Ref") (EVar "None"))) (fa "identity" (EFieldAccess (EVar "cfg") "identity")) (fa "methodTables" (EFieldAccess (EVar "cfg") "methodTables")) (fa "implGroupAt" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "slotCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "defaultReceiver" (EApp (EVar "Ref") (EVar "None"))) (fa "superCountGlobals" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "sharedCallHelpers" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "vectorArities" (EApp (EVar "Ref") (EListLit))) (fa "dictConstCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "staticCells" (EIf (EVar "recordsCells") (EApp (EVar "Some") (EApp (EVar "Ref") (EListLit))) (EVar "None"))) (fa "strLitCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "closConstCache" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "floatClosureFns" (EApp (EVar "Ref") (EListLit))) (fa "rawWorkers" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "packageCallbacks" (EVar "None")) (fa "packageSites" (EIf (EApp (EVar "packageMode") (EVar "input")) (EApp (EVar "Some") (EApp (EVar "Ref") (EVar "BM.empty"))) (EVar "None"))) (fa "siteTraps" (EApp (EVar "Ref") (EListLit))) (fa "siteRefs" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "loadsObjects" (EApp (EVar "Ref") (EVar "False"))) (fa "symbols" (EApp (EVar "Ref") (EApp (EVar "emptyRegistry") (EIf (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "input") "emitHalf") (EVar "emitHalfWhole")) (EApp (EVar "not") (EApp (EVar "unitMode") (EVar "input")))) (EVar "WholeModule") (EVar "ModuleHalf"))))) (fa "coverage" (EApp (EVar "Ref") (EVar "emptyCoverage"))) (fa "excusedCalls" (EApp (EVar "Ref") (EListLit))) (fa "symbolDefects" (EApp (EVar "Ref") (EListLit))) (fa "symOrigin" (EApp (EVar "Ref") (EVar "moduleOrigin"))) (fa "hiddenDefines" (EApp (EVar "Ref") (EVar "None"))) (fa "internalDefines" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "exported" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "keptSymbols" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "declaredForeign" (EApp (EVar "Ref") (EListLit))) (fa "rostersAsked" (EApp (EVar "Ref") (EListLit))) (fa "foreignImpls" (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PVar "ent")) (EApp (EApp (EVar "foreignImplKey") (EApp (EVar "entryMethod") (EVar "ent"))) (EApp (EVar "entryKey") (EVar "ent"))))) (EFieldAccess (EVar "foreign") "ufImpls"))) (EVar "omEmpty"))) (fa "orScope" (EApp (EVar "Ref") (EVar "None")))))) (DoExpr (EApp (EApp (EApp (EVar "installKnownFnMap") (EVar "e")) (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EVar "fnBinds") (EVar "groups")))) (EApp (EApp (EVar "omMapValues") (ELam (PWild) (ELit LUnit))) (EFieldAccess (EVar "foreign") "ufFunctions")))) (DoExpr (EApp (EApp (EApp (EVar "installSigMap") (EVar "e")) (EApp (EApp (EVar "programSigs") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))) (EApp (EApp (EVar "omMapValues") (ELam ((PVar "fn")) (ELet false PWild (EAnnot (EVar "fn") (TyCon "ForeignFn")) (EFieldAccess (EVar "fn") "ffSig")))) (EFieldAccess (EVar "foreign") "ufFunctions")))) (DoExpr (EApp (EApp (EVar "installImplIndex") (EVar "e")) (EVar "implEntries"))) (DoExpr (EApp (EApp (EVar "installImplMethodSet") (EVar "e")) (EVar "implEntries"))) (DoLet false false (PVar "ordinalEntries") (EApp (EApp (EApp (EVar "indexImplEntries") (EVar "implEntries")) (ELit (LInt 0))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implGroups")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "resolveImplGroup") (EVar "e")) (EVar "ordinalEntries"))) (EFieldAccess (EVar "cfg") "implGroups")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "implGroupAt")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "numberGroups") (ELit (LInt 0))) (EUnOp "!" (EFieldAccess (EVar "e") "implGroups")))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EApp (EVar "installDispatchState") (EVar "e")) (EFieldAccess (EVar "cfg") "dispGroups")) (EApp (EVar "fnBinds") (EVar "groups")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "floatClosureFns")) (EBinOp "++" (EApp (EApp (EVar "collectFloatClosureFns") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups"))) (EApp (EVar "foreignFloatClosures") (EVar "foreign"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "rawWorkers")) (EApp (EApp (EVar "withForeignRaw") (EVar "e")) (EApp (EApp (EVar "collectRawWorkers") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))))) (DoExpr (EApp (EApp (EVar "collectFloatWorkers") (EVar "e")) (EApp (EVar "fnBinds") (EVar "groups")))) (DoExpr (EVar "e"))))
