# META
source_lines=488
stages=DESUGAR,MARK
# SOURCE
-- Lowers and emits one unit against what the units it sees hand on, and says what of
-- it is handed on, what it keeps, and what it read.

import backend.bc_native_exports.{clausesRefs}
import backend.emit_plan.{EmitPlan, buildEmitPlanWithIdentity}
import backend.emit_target.{Backend(..)}
import backend.package_identity.{IdentityPlan, sitePackable}
import backend.package_interface.{linkedInstancesOf}
import backend.package_plan.{
  PackageBinding, PackageBindingKind(..), PackagePlan, planPackage
}
import driver.emit_diagnostics.{refuseLlvmSymbolDefects}
import frontend.ast.{Decl(..), Loc(..), bareDecl, noDeclLoc}
import frontend.marker.{declRefs}
import frontend.visibility.{directIn, nsValues}
import ir.core_ir.{
  CBind(..), CClause(..), CImplBody(..), CImplEntry(..), CProgram(..),
  bindersAsked, bodiesRead, bodyReads, entryKey, entryMethod, entryParts,
  LinkedBinding(..), LinkedUnfolding(..), notingReads, siteRef, siteRefOf,
  UnfoldTarget(..), unitRows
}
import ir.method_facts.{ctorFieldTypeNames}
import ir.core_ir_lower.{lowerUnit}
import ir.lower_passes.{noInlineFnNames}
import ir.core_opt_num_sites.{numTestClash}
import ir.core_locs.{mapBindLocs, mapEntryLocs, mapUnfoldingLocs}
import ir.core_opt_unfold.{tableHeadNames, unfoldingRows}
import ir.core_walk.{bindName, nodeCount}
import ir.unit_rows.{
  UnitRows(..),
  bodyBinderIds,
}
import backend.llvm_emit_unit_facts.{
  UnitFacts,
  mergedUnitFacts,
  unitImplHeads,
}
import backend.llvm_emit_units.{emitUnit}
import backend.llvm_emit_input.{
  makeEmitInput, withNoInlineFns, withProgramProfile, withSelfChecks, withUnit
}
import hash_map.{HashMap, new, get, insertInPlace}
import list.{reverse}
import string.{join}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omKeys,
  omLookup,
  omSize,
}
import support.util.{listLen}
import types.capability_manifest.{ManifestRequirement(..)}
import types.extern_source.{ExternSource}
import types.program_facts.{ProgramFacts}
import types.runtime_types.{binderRowIn}

import tools.program_names.{namesRead, typesNamed}
import tools.unit_out.{UnitOut(..), rowsOver, Kept(..)}
import tools.unit_run.{UnitRun(..), UnitState(..), refuse}

-- The declarations the unit of module [mid] is lowered from, when [units] are
-- the modules it sees.
unitDeclarations : String -> List (String, List Decl) -> List Decl
unitDeclarations mid units =
  flatMap
    ((other, decls) => if other == mid then decls else filter bodiless decls)
    units

-- Whether a declaration has no function or method body a unit would lower.
bodiless : Decl -> Bool
bodiless (DAttrib _ inner) = bodiless inner
bodiless (DData { ... }) = True
bodiless (DNewtype { ... }) = True
bodiless (DInterface { ... }) = True
bodiless (DExtern _) = True
bodiless (DTypeAlias { ... }) = True
bodiless (DEffect _ _ _ _ _ _) = True
-- lint-disable-next-line rule-walker-wildcard
bodiless _ = False

planBindings : PackagePlan -> List LinkedBinding
planBindings described =
  map
    ((b : PackageBinding) => LinkedBinding {
      lbName = b.coreName,
      lbOwner = b.owner,
      lbArity = match b.kind
        PackageFunction n => n
        PackageGlobal => 0,
      lbDicts = b.dicts,
    })
    described.bindings

-- The bodies the optimised unit [program] exposes: every function that takes a
-- parameter and that nothing marks `@noinline`, and every impl entry, of at
-- most `UnitRun.runBodyLimit` nodes.  `MEDAKA_UNIT_BODIES=0` exposes none.
exposed : UnitRun -> List Decl -> CProgram -> <IO> (List CBind, List CImplEntry)
exposed run declarations (CProgram binds _ _ impls _ _) =
  if getEnv "MEDAKA_UNIT_BODIES" == Some "0" then
    ([], [])
  else
    let kept =
      omFromNames
        (noInlineFnNames declarations ++ run.runConfig.noInline)
        omEmpty
    let within =
      nodes => match run.runBodyLimit
        None => True
        Some limit => nodes <= limit
    (
      filter
        (b => match b
          CBind name (clauses@((CClause (_ :: _) _) :: _)) _ _ =>
            not (omHasKey name kept)
              && within
                (fold (n (CClause _ body) => n + nodeCount body) 0 clauses)
          _ => False)
        binds,
      filter
        (entry => match entry
          CImplEntry _ _ _ (CImplTagged _ _ _ _ _ _ body) =>
            within (nodeCount body)
          CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ body) =>
            within (nodeCount body))
        impls,
    )

-- What a unit hands on with its locations made independent of its lines.
data Sited = Sited {
  sitedBinds : List CBind,
  sitedEntries : List CImplEntry,
  sitedUnfoldings : List LinkedUnfolding,
  -- each site table the unit defines, with the sites it holds in order
  sitedTables : List (String, List Loc),
}

-- [binds], [entries] and [unfoldings] as the unit of module [mid] hands them
-- on.  Each location a trap can report becomes a reference into a site table
-- of the unit (`ir.core_ir.siteRef`), one table for each function, and the
-- unit's IR defines the tables.  The text handed on then holds no line of the
-- module, so an edit that only moves lines changes the unit's own IR and no
-- key of a unit that sees it.  `MEDAKA_UNIT_SITES=0` leaves the locations.
sited : String ->
  List CBind ->
  List CImplEntry ->
  List LinkedUnfolding ->
  <IO> Sited
sited mid binds entries unfoldings =
  if getEnv "MEDAKA_UNIT_SITES" == Some "0" then
    Sited {
      sitedBinds = binds,
      sitedEntries = entries,
      sitedUnfoldings = unfoldings,
      sitedTables = [],
    }
  else
    let known = new ()
    let tables = Ref omEmpty
    let at = table => siteIn known tables "\{mid}\n\{table}"
    let sitedBinds =
      map ((b@(CBind name _ _ _)) => mapBindLocs (at name) b) binds
    let sitedEntries =
      map
        (entry =>
          mapEntryLocs (at "\{entryMethod entry}\n\{entryKey entry}") entry)
        entries
    let sitedUnfoldings =
      map
        (row => match row.luTarget
          TopLevel name => mapUnfoldingLocs (at name) row
          ImplEntry method word =>
            mapUnfoldingLocs (at "\{method}\n\{word}") row)
        unfoldings
    let held = !tables
    Sited {
      sitedBinds = sitedBinds,
      sitedEntries = sitedEntries,
      sitedUnfoldings = sitedUnfoldings,
      sitedTables =
        map
          (table => (table, reverse (optionOr [] (omLookup table held))))
          (omKeys held),
    }

-- The reference that stands for [loc] in the site table [table], which takes a
-- new entry when no location of the same file, line and column holds one: a
-- packed site holds no more than those.  A reference (of a body another unit
-- handed on) stays, and a location no trap can report, such as a pattern
-- binder's, which names no file, becomes `noDeclLoc`.
siteIn : HashMap String Int -> Ref (OrdMap (List Loc)) -> String -> Loc -> Loc
siteIn known tables table (loc@(Loc file line col _ _)) =
  if isSome (siteRefOf loc) then
    loc
  else if not (sitePackable loc) then
    noDeclLoc
  else
    let key = "\{table}\n\{file}\n\{intToString line} \{intToString col}"
    match get key known
      Some index => siteRef table index
      None =>
        let sites = optionOr [] (omLookup table !tables)
        let index = listLen sites
        insertInPlace key index known
        tables := omInsert table (loc :: sites) !tables
        siteRef table index

-- The bindings, of those [names], that the unit of module [mid] hands on
-- nothing of: no row, no body, no unfolding and no emitter fact, so no unit
-- that sees it can call them, and a change to one of them alone leaves its
-- interface digest as it was.  Another unit can name a binding the module
-- exports, and one that something it reads mentions: a body the unit exposes
-- ([binds], [entries]), a forward ([unfoldings]) or the default of an interface
-- the module declares, which the unit of an impl that omits the method lowers
-- itself.  Every other binding is hidden: a private function nothing exposed
-- calls, and a copy the optimiser made for one.  Nothing is hidden in the
-- entry's unit, which no unit sees; in `core`, whose private functions lowering
-- names itself (`ir.trap_sites.siteTrapCalls`); or under
-- `MEDAKA_UNIT_HIDE=0`.  A test sibling of the module names its private
-- functions: it is lowered against what the unit keeps of them (`Kept`).
hiddenOf : UnitRun ->
  String ->
  List Decl ->
  List String ->
  List CBind ->
  List CImplEntry ->
  List LinkedUnfolding ->
  <IO> OrdMap Unit
hiddenOf run mid decls names binds entries unfoldings =
  if mid == run.runEntry
    || mid == "core"
    || getEnv "MEDAKA_UNIT_HIDE" == Some "0" then
    omEmpty
  else
    let bodies =
      fold
        (acc (CBind name clauses _ _) =>
          omInsert name (clausesRefs clauses) acc)
        omEmpty
        binds
    let forwards =
      fold
        (acc (row : LinkedUnfolding) => match row.luTarget
          TopLevel name =>
            omInsert name (tableHeadNames (Some row.luUnfolding)) acc
          ImplEntry _ _ => acc)
        omEmpty
        unfoldings
    let read =
      directIn nsValues decls
        ++ flatMap declRefs (filter isInterface decls)
        ++ flatMap
          (entry =>
            let (pats, body) = entryParts entry
            clausesRefs [CClause pats body])
          entries
        ++ flatMap
          ((row : LinkedUnfolding) => match row.luTarget
            ImplEntry _ _ => tableHeadNames (Some row.luUnfolding)
            TopLevel _ => [])
          unfoldings
    let told = toldNames bodies forwards read
    omFromNames (filter (name => not (omHasKey name told)) names) omEmpty

-- Each of [names] and every name the exposed body ([bodies]) or the forward
-- ([forwards]) of a name so found mentions.
toldNames : OrdMap (List String) ->
  OrdMap (List String) ->
  List String ->
  OrdMap Unit
toldNames bodies forwards names = go names omEmpty
  where
    go [] seen = seen
    go (name :: rest) seen =
      if omHasKey name seen then
        go rest seen
      else
        go
          (optionOr [] (omLookup name bodies)
            ++ optionOr [] (omLookup name forwards)
            ++ rest)
          (omInsert name () seen)

isInterface : Decl -> Bool
isInterface decl = match bareDecl decl
  DInterface { ... } => True
  _ => False

-- Whether a unit that hides [hidden] hands the unfolding [row] on.
toldUnfolding : OrdMap Unit -> LinkedUnfolding -> Bool
toldUnfolding hidden row = match row.luTarget
  TopLevel name => not (omHasKey name hidden)
  ImplEntry _ _ => True

-- [facts] with the extern declarations of the modules of [visible] and of no
-- other unit of the run.  A unit names no extern of a module it does not see,
-- and its IR declares every foreign function its facts hold: with the facts of
-- the whole program, a unit's IR would be a function of modules its key does
-- not hold.
seenFacts : UnitRun -> List (String, List Decl) -> ProgramFacts -> ProgramFacts
seenFacts run visible facts =
  let seen = omFromNames (map fst visible) omEmpty
  let units = omFromNames (map fst run.runUnits) omEmpty
  { facts |
    pfExternSources =
      map
        (filter ((source : ExternSource) =>
          omHasKey source.sourceModule seen
            || not (omHasKey source.sourceModule units)))
        facts.pfExternSources,
  }

-- What lowering a unit made, and what it read by name to make it.
public export data Lowering = Lowering {
  lwText : String,
  lwTold : UnitFacts,
  lwRows : UnitRows,
  lwKept : Kept,
  -- the functions and the entry keys whose bodies it asked for
  lwFunctions : List String,
  lwEntries : List String,
  -- the Core names of other modules it could have read a row of (`namesRead`)
  lwNames : List String,
  -- the symbols of other units its text declares
  lwSymbols : List String,
  -- the local binders the renaming pass asked about
  lwBinders : List String,
  -- the constructors, records and fields its programs hold, and the
  -- constructors the emitter read by their type, each as a module declares it
  lwTypes : List String,
}

-- Lower and emit the unit [mid], which sees [visible], against what the units
-- [imported] hand on.  A unit that cannot be emitted answers how to refuse it.
-- lint-disable-next-line rule-threaded-invariant
export
lowering : UnitRun ->
  String ->
  List Decl ->
  List (String, List Decl) ->
  UnitState ->
  List UnitOut ->
  <IO> Result (Unit -> <IO> Unit) Lowering
lowering run mid decls visible state imported =
  let foreign = mergedUnitFacts (map ((out : UnitOut) => out.outFacts) imported)
  let declarations = unitDeclarations mid visible
  let linked = notingReads (unitRows mid (rowsOver imported))
  let (lowered, optimised, initial) =
    lowerUnit
      linked
      run.runConfig
      (seenFacts run visible state.stFacts)
      declarations
  let (CProgram binds ctorArities ctorTypes impls contexts declFacts) = lowered
  let program =
    CProgram
      binds
      ctorArities
      ctorTypes
      (impls ++ unitImplHeads foreign)
      contexts
      declFacts
  let isEntry = mid == run.runEntry
  let (everyExposed, exposedEntries) = exposed run declarations optimised
  let everyUnfolding =
    unfoldingRows
      (noInlineFnNames declarations ++ run.runConfig.noInline)
      lowered
  let hidden =
    hiddenOf
      run
      mid
      decls
      (map bindName binds ++ map bindName everyExposed)
      everyExposed
      exposedEntries
      everyUnfolding
  let exposedBinds =
    filter (bind => not (omHasKey (bindName bind) hidden)) everyExposed
  let handed =
    sited
      mid
      exposedBinds
      exposedEntries
      (filter (toldUnfolding hidden) everyUnfolding)
  let input =
    withUnit
      isEntry
      foreign
      handed.sitedTables
      hidden
      (withSelfChecks
        False
        (withNoInlineFns
          (noInlineFnNames declarations)
          (withProgramProfile
            (if isEntry then run.runProfile else None)
            (makeEmitInput
              (if isEntry then run.runRequirement else RawUnchecked)
              run.runDomain
              (ctorFieldTypeNames declarations)
              0
              []
              []
              run.runSource))))
  let plan =
    buildEmitPlanWithIdentity LlvmBackend run.runDomain run.runIdentity program
  let clash = numTestClash (map entryKey (impls ++ unitImplHeads foreign))
  match (clash, strangers run plan)
    (Some instance, _) => Err (_ =>
      refuse
        "unit \{mid}: the instance \{instance} has the dictionary header of `Num Int`, which units tell apart by it; build the program whole")
    (_, names@(_ :: _)) =>
      Err (_ => refuse "unit \{mid}: no program-wide id for \{join ", " names}")
    _ => match emitUnit input plan program
      Err defects => Err (_ => refuseLlvmSymbolDefects "" defects)
      Ok emitted =>
        let ownPlan =
          buildEmitPlanWithIdentity
            LlvmBackend
            run.runDomain
            run.runIdentity
            lowered
        match planPackage ownPlan lowered
          Err defects => Err (_ => refuse "unit \{mid}: \{join "; " defects}")
          Ok described =>
            -- Read here, after every pass and the emitter have run.
            let (functions, entries) = bodyReads linked
            let (readBinds, readEntries) = bodiesRead linked
            let binders = bindersAsked linked
            Ok Lowering {
              lwText = emitted.emText,
              lwTold = emitted.emTold,
              lwKept = Kept {
                keptRows =
                  filter
                    ((row : LinkedBinding) => omHasKey row.lbName hidden)
                    (planBindings described),
                keptFacts = emitted.emKept,
              },
              lwRows = UnitRows {
                urBindings =
                  filter
                    ((row : LinkedBinding) => not (omHasKey row.lbName hidden))
                    (planBindings described),
                urInstances =
                  linkedInstancesOf described.instances described.methods,
                urUnfoldings = handed.sitedUnfoldings,
                urBinds = handed.sitedBinds,
                urEntries = handed.sitedEntries,
                urBinders =
                  filterMap
                    (binderRowIn state.stFacts.pfBinders)
                    (bodyBinderIds exposedBinds exposedEntries),
              },
              lwFunctions = functions,
              lwEntries = entries,
              lwNames =
                namesRead
                  linked.linkedUnfoldings
                  [initial, optimised, lowered]
                  readBinds
                  readEntries
                  binders,
              lwSymbols = emitted.emDeclared,
              lwBinders = binders,
              lwTypes =
                typesNamed [initial, optimised, lowered] readBinds readEntries
                  ++ emitted.emRosters,
            }

-- The types and files [plan] numbers that the program-wide identity of [run]
-- does not: another unit would give such a name another id.
strangers : UnitRun -> EmitPlan -> List String
strangers run plan = match plan.identity
  Err _ => []
  Ok planned =>
    let found : IdentityPlan = planned
    let known = run.runIdentity
    if omSize found.types == omSize known.types
      && omSize found.files == omSize known.files then
      []
    else
      filter (name => not (omHasKey name known.types)) (omKeys found.types)
        ++ filter (name => not (omHasKey name known.files)) (omKeys found.files)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "clausesRefs" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackageBindingKind" true) (mem "PackagePlan" false) (mem "planPackage" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "bareDecl" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "bindersAsked" false) (mem "bodiesRead" false) (mem "bodyReads" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "LinkedBinding" true) (mem "LinkedUnfolding" true) (mem "notingReads" false) (mem "siteRef" false) (mem "siteRefOf" false) (mem "UnfoldTarget" true) (mem "unitRows" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerUnit" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "numTestClash" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindLocs" false) (mem "mapEntryLocs" false) (mem "mapUnfoldingLocs" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false) (mem "unfoldingRows" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "nodeCount" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "mergedUnitFacts" false) (mem "unitImplHeads" false))))
(DUse false (UseGroup ("backend" "llvm_emit_units") ((mem "emitUnit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false) (mem "withUnit" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternSource" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "binderRowIn" false))))
(DUse false (UseGroup ("tools" "program_names") ((mem "namesRead" false) (mem "typesNamed" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "rowsOver" false) (mem "Kept" true))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true) (mem "refuse" false))))
(DTypeSig false "unitDeclarations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "unitDeclarations" ((PVar "mid") (PVar "units")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "==" (EVar "other") (EVar "mid")) (EVar "decls") (EApp (EApp (EVar "filter") (EVar "bodiless")) (EVar "decls"))))) (EVar "units")))
(DTypeSig false "bodiless" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bodiless" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bodiless") (EVar "inner")))
(DFunDef false "bodiless" ((PRec "DData" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DNewtype" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DExtern" PWild)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "bodiless" (PWild) (EVar "False"))
(DTypeSig false "planBindings" (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "LinkedBinding"))))
(DFunDef false "planBindings" ((PVar "described")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EVar "described") "bindings")))
(DTypeSig false "exposed" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "exposed" ((PVar "run") (PVar "declarations") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "omEmpty"))) (DoLet false false (PVar "within") (ELam ((PVar "nodes")) (EMatch (EFieldAccess (EVar "run") "runBodyLimit") (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "limit")) () (EBinOp "<=" (EVar "nodes") (EVar "limit")))))) (DoExpr (ETuple (EApp (EApp (EVar "filter") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") (PAs "clauses" (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild)) PWild PWild) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "kept"))) (EApp (EVar "within") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses"))))) (arm PWild () (EVar "False"))))) (EVar "binds")) (EApp (EApp (EVar "filter") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body")))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body"))))))) (EVar "impls")))))))
(DData Private "Sited" () ((variant "Sited" (ConNamed (field "sitedBinds" (TyApp (TyCon "List") (TyCon "CBind"))) (field "sitedEntries" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "sitedUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "sitedTables" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc")))))))) ())
(DTypeSig false "sited" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyCon "Sited")))))))
(DFunDef false "sited" ((PVar "mid") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "binds")) (fa "sitedEntries" (EVar "entries")) (fa "sitedUnfoldings" (EVar "unfoldings")) (fa "sitedTables" (EListLit)))) (EBlock (DoLet false false (PVar "known") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "tables") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "at") (ELam ((PVar "table")) (EApp (EApp (EApp (EVar "siteIn") (EVar "known")) (EVar "tables")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "")))))) (DoLet false false (PVar "sitedBinds") (EApp (EApp (EVar "map") (ELam ((PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EVar "mapBindLocs") (EApp (EVar "at") (EVar "name"))) (EVar "b")))) (EVar "binds"))) (DoLet false false (PVar "sitedEntries") (EApp (EApp (EVar "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "mapEntryLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString ""))))) (EVar "entry")))) (EVar "entries"))) (DoLet false false (PVar "sitedUnfoldings") (EApp (EApp (EVar "map") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EVar "name"))) (EVar "row"))) (arm (PCon "ImplEntry" (PVar "method") (PVar "word")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))) (EVar "row")))))) (EVar "unfoldings"))) (DoLet false false (PVar "held") (EUnOp "!" (EVar "tables"))) (DoExpr (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "sitedBinds")) (fa "sitedEntries" (EVar "sitedEntries")) (fa "sitedUnfoldings" (EVar "sitedUnfoldings")) (fa "sitedTables" (EApp (EApp (EVar "map") (ELam ((PVar "table")) (ETuple (EVar "table") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EVar "held"))))))) (EApp (EVar "omKeys") (EVar "held"))))))))))
(DTypeSig false "siteIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))))
(DFunDef false "siteIn" ((PVar "known") (PVar "tables") (PVar "table") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EIf (EApp (EVar "isSome") (EApp (EVar "siteRefOf") (EVar "loc"))) (EVar "loc") (EIf (EApp (EVar "not") (EApp (EVar "sitePackable") (EVar "loc"))) (EVar "noDeclLoc") (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "known")) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "siteRef") (EVar "table")) (EVar "index"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EUnOp "!" (EVar "tables"))))) (DoLet false false (PVar "index") (EApp (EVar "listLen") (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EVar "index")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tables")) (EApp (EApp (EApp (EVar "omInsert") (EVar "table")) (EBinOp "::" (EVar "loc") (EVar "sites"))) (EUnOp "!" (EVar "tables"))))) (DoExpr (EApp (EApp (EVar "siteRef") (EVar "table")) (EVar "index")))))))))))
(DTypeSig false "hiddenOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))))
(DFunDef false "hiddenOf" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "names") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_HIDE"))) (EApp (EVar "Some") (ELit (LString "0"))))) (EVar "omEmpty") (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "clausesRefs") (EVar "clauses"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "forwards") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EVar "acc"))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "acc")))))) (EVar "omEmpty")) (EVar "unfoldings"))) (DoLet false false (PVar "read") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "decls")) (EApp (EApp (EVar "flatMap") (EVar "declRefs")) (EApp (EApp (EVar "filter") (EVar "isInterface")) (EVar "decls")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))))) (EVar "entries"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "ImplEntry" PWild PWild) () (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (arm (PCon "TopLevel" PWild) () (EListLit)))))) (EVar "unfoldings")))) (DoLet false false (PVar "told") (EApp (EApp (EApp (EVar "toldNames") (EVar "bodies")) (EVar "forwards")) (EVar "read"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "told"))))) (EVar "names"))) (EVar "omEmpty"))))))
(DTypeSig false "toldNames" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "toldNames" ((PVar "bodies") (PVar "forwards") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EVar "seen")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bodies"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "forwards")))) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))))))) (EApp (EApp (EVar "go") (EVar "names")) (EVar "omEmpty"))))
(DTypeSig false "isInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isInterface" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DInterface" () true) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "toldUnfolding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LinkedUnfolding") (TyCon "Bool"))))
(DFunDef false "toldUnfolding" ((PVar "hidden") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "hidden")))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True"))))
(DTypeSig false "seenFacts" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyCon "ProgramFacts")))))
(DFunDef false "seenFacts" ((PVar "run") (PVar "visible") (PVar "facts")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "visible"))) (EVar "omEmpty"))) (DoLet false false (PVar "units") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "run") "runUnits"))) (EVar "omEmpty"))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "pfExternSources" (EApp (EApp (EVar "map") (EApp (EVar "filter") (ELam ((PVar "source")) (ELet false PWild (EAnnot (EVar "source") (TyCon "ExternSource")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "source") "sourceModule")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "source") "sourceModule")) (EVar "units")))))))) (EFieldAccess (EVar "facts") "pfExternSources"))))))))
(DData Public "Lowering" () ((variant "Lowering" (ConNamed (field "lwText" (TyCon "String")) (field "lwTold" (TyCon "UnitFacts")) (field "lwRows" (TyCon "UnitRows")) (field "lwKept" (TyCon "Kept")) (field "lwFunctions" (TyApp (TyCon "List") (TyCon "String"))) (field "lwEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "lwNames" (TyApp (TyCon "List") (TyCon "String"))) (field "lwSymbols" (TyApp (TyCon "List") (TyCon "String"))) (field "lwBinders" (TyApp (TyCon "List") (TyCon "String"))) (field "lwTypes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "lowering" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit")))) (TyCon "Lowering"))))))))))
(DFunDef false "lowering" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "visible") (PVar "state") (PVar "imported")) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "mergedUnitFacts") (EApp (EApp (EVar "map") (ELam ((PVar "out")) (ELet false PWild (EAnnot (EVar "out") (TyCon "UnitOut")) (EFieldAccess (EVar "out") "outFacts")))) (EVar "imported")))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "unitDeclarations") (EVar "mid")) (EVar "visible"))) (DoLet false false (PVar "linked") (EApp (EVar "notingReads") (EApp (EApp (EVar "unitRows") (EVar "mid")) (EApp (EVar "rowsOver") (EVar "imported"))))) (DoLet false false (PTuple (PVar "lowered") (PVar "optimised") (PVar "initial")) (EApp (EApp (EApp (EApp (EVar "lowerUnit") (EVar "linked")) (EFieldAccess (EVar "run") "runConfig")) (EApp (EApp (EApp (EVar "seenFacts") (EVar "run")) (EVar "visible")) (EFieldAccess (EVar "state") "stFacts"))) (EVar "declarations"))) (DoLet false false (PCon "CProgram" (PVar "binds") (PVar "ctorArities") (PVar "ctorTypes") (PVar "impls") (PVar "contexts") (PVar "declFacts")) (EVar "lowered")) (DoLet false false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))) (EVar "contexts")) (EVar "declFacts"))) (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PTuple (PVar "everyExposed") (PVar "exposedEntries")) (EApp (EApp (EApp (EVar "exposed") (EVar "run")) (EVar "declarations")) (EVar "optimised"))) (DoLet false false (PVar "everyUnfolding") (EApp (EApp (EVar "unfoldingRows") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "lowered"))) (DoLet false false (PVar "hidden") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hiddenOf") (EVar "run")) (EVar "mid")) (EVar "decls")) (EBinOp "++" (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "everyExposed")))) (EVar "everyExposed")) (EVar "exposedEntries")) (EVar "everyUnfolding"))) (DoLet false false (PVar "exposedBinds") (EApp (EApp (EVar "filter") (ELam ((PVar "bind")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "bind"))) (EVar "hidden"))))) (EVar "everyExposed"))) (DoLet false false (PVar "handed") (EApp (EApp (EApp (EApp (EVar "sited") (EVar "mid")) (EVar "exposedBinds")) (EVar "exposedEntries")) (EApp (EApp (EVar "filter") (EApp (EVar "toldUnfolding") (EVar "hidden"))) (EVar "everyUnfolding")))) (DoLet false false (PVar "input") (EApp (EApp (EApp (EApp (EApp (EVar "withUnit") (EVar "isEntry")) (EVar "foreign")) (EFieldAccess (EVar "handed") "sitedTables")) (EVar "hidden")) (EApp (EApp (EVar "withSelfChecks") (EVar "False")) (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "declarations"))) (EApp (EApp (EVar "withProgramProfile") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runProfile") (EVar "None"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runRequirement") (EVar "RawUnchecked"))) (EFieldAccess (EVar "run") "runDomain")) (EApp (EVar "ctorFieldTypeNames") (EVar "declarations"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EFieldAccess (EVar "run") "runSource"))))))) (DoLet false false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "program"))) (DoLet false false (PVar "clash") (EApp (EVar "numTestClash") (EApp (EApp (EVar "map") (EVar "entryKey")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))))) (DoExpr (EMatch (ETuple (EVar "clash") (EApp (EApp (EVar "strangers") (EVar "run")) (EVar "plan"))) (arm (PTuple (PCon "Some" (PVar "instance")) PWild) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": the instance "))) (EApp (EVar "$core.display") (EVar "instance"))) (ELit (LString " has the dictionary header of `Num Int`, which units tell apart by it; build the program whole"))))))) (arm (PTuple PWild (PAs "names" (PCons PWild PWild))) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": no program-wide id for "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "emitUnit") (EVar "input")) (EVar "plan")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (ELam (PWild) (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects"))))) (arm (PCon "Ok" (PVar "emitted")) () (EBlock (DoLet false false (PVar "ownPlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "lowered"))) (DoExpr (EMatch (EApp (EApp (EVar "planPackage") (EVar "ownPlan")) (EVar "lowered")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EVar "defects")))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "described")) () (EBlock (DoLet false false (PTuple (PVar "functions") (PVar "entries")) (EApp (EVar "bodyReads") (EVar "linked"))) (DoLet false false (PTuple (PVar "readBinds") (PVar "readEntries")) (EApp (EVar "bodiesRead") (EVar "linked"))) (DoLet false false (PVar "binders") (EApp (EVar "bindersAsked") (EVar "linked"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "Lowering" ((fa "lwText" (EFieldAccess (EVar "emitted") "emText")) (fa "lwTold" (EFieldAccess (EVar "emitted") "emTold")) (fa "lwKept" (ERecordCreate "Kept" ((fa "keptRows" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "lbName")) (EVar "hidden"))))) (EApp (EVar "planBindings") (EVar "described")))) (fa "keptFacts" (EFieldAccess (EVar "emitted") "emKept"))))) (fa "lwRows" (ERecordCreate "UnitRows" ((fa "urBindings" (EApp (EApp (EVar "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "lbName")) (EVar "hidden")))))) (EApp (EVar "planBindings") (EVar "described")))) (fa "urInstances" (EApp (EApp (EVar "linkedInstancesOf") (EFieldAccess (EVar "described") "instances")) (EFieldAccess (EVar "described") "methods"))) (fa "urUnfoldings" (EFieldAccess (EVar "handed") "sitedUnfoldings")) (fa "urBinds" (EFieldAccess (EVar "handed") "sitedBinds")) (fa "urEntries" (EFieldAccess (EVar "handed") "sitedEntries")) (fa "urBinders" (EApp (EApp (EVar "filterMap") (EApp (EVar "binderRowIn") (EFieldAccess (EFieldAccess (EVar "state") "stFacts") "pfBinders"))) (EApp (EApp (EVar "bodyBinderIds") (EVar "exposedBinds")) (EVar "exposedEntries"))))))) (fa "lwFunctions" (EVar "functions")) (fa "lwEntries" (EVar "entries")) (fa "lwNames" (EApp (EApp (EApp (EApp (EApp (EVar "namesRead") (EFieldAccess (EVar "linked") "linkedUnfoldings")) (EListLit (EVar "initial") (EVar "optimised") (EVar "lowered"))) (EVar "readBinds")) (EVar "readEntries")) (EVar "binders"))) (fa "lwSymbols" (EFieldAccess (EVar "emitted") "emDeclared")) (fa "lwBinders" (EVar "binders")) (fa "lwTypes" (EBinOp "++" (EApp (EApp (EApp (EVar "typesNamed") (EListLit (EVar "initial") (EVar "optimised") (EVar "lowered"))) (EVar "readBinds")) (EVar "readEntries")) (EFieldAccess (EVar "emitted") "emRosters")))))))))))))))))))
(DTypeSig false "strangers" (TyFun (TyCon "UnitRun") (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "strangers" ((PVar "run") (PVar "plan")) (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "planned")) () (EBlock (DoLet false false (PVar "found") (EAnnot (EVar "planned") (TyCon "IdentityPlan"))) (DoLet false false (PVar "known") (EFieldAccess (EVar "run") "runIdentity")) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "types")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "types"))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "files")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "files")))) (EListLit) (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "types"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "types"))) (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "files"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "files"))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_native_exports") ((mem "clausesRefs" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" false) (mem "buildEmitPlanWithIdentity" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "IdentityPlan" false) (mem "sitePackable" false))))
(DUse false (UseGroup ("backend" "package_interface") ((mem "linkedInstancesOf" false))))
(DUse false (UseGroup ("backend" "package_plan") ((mem "PackageBinding" false) (mem "PackageBindingKind" true) (mem "PackagePlan" false) (mem "planPackage" false))))
(DUse false (UseGroup ("driver" "emit_diagnostics") ((mem "refuseLlvmSymbolDefects" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true) (mem "bareDecl" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "marker") ((mem "declRefs" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "directIn" false) (mem "nsValues" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true) (mem "CImplBody" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "bindersAsked" false) (mem "bodiesRead" false) (mem "bodyReads" false) (mem "entryKey" false) (mem "entryMethod" false) (mem "entryParts" false) (mem "LinkedBinding" true) (mem "LinkedUnfolding" true) (mem "notingReads" false) (mem "siteRef" false) (mem "siteRefOf" false) (mem "UnfoldTarget" true) (mem "unitRows" false))))
(DUse false (UseGroup ("ir" "method_facts") ((mem "ctorFieldTypeNames" false))))
(DUse false (UseGroup ("ir" "core_ir_lower") ((mem "lowerUnit" false))))
(DUse false (UseGroup ("ir" "lower_passes") ((mem "noInlineFnNames" false))))
(DUse false (UseGroup ("ir" "core_opt_num_sites") ((mem "numTestClash" false))))
(DUse false (UseGroup ("ir" "core_locs") ((mem "mapBindLocs" false) (mem "mapEntryLocs" false) (mem "mapUnfoldingLocs" false))))
(DUse false (UseGroup ("ir" "core_opt_unfold") ((mem "tableHeadNames" false) (mem "unfoldingRows" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "nodeCount" false))))
(DUse false (UseGroup ("ir" "unit_rows") ((mem "UnitRows" true) (mem "bodyBinderIds" false))))
(DUse false (UseGroup ("backend" "llvm_emit_unit_facts") ((mem "UnitFacts" false) (mem "mergedUnitFacts" false) (mem "unitImplHeads" false))))
(DUse false (UseGroup ("backend" "llvm_emit_units") ((mem "emitUnit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_input") ((mem "makeEmitInput" false) (mem "withNoInlineFns" false) (mem "withProgramProfile" false) (mem "withSelfChecks" false) (mem "withUnit" false))))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false) (mem "new" false) (mem "get" false) (mem "insertInPlace" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "extern_source") ((mem "ExternSource" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "binderRowIn" false))))
(DUse false (UseGroup ("tools" "program_names") ((mem "namesRead" false) (mem "typesNamed" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "rowsOver" false) (mem "Kept" true))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "UnitRun" true) (mem "UnitState" true) (mem "refuse" false))))
(DTypeSig false "unitDeclarations" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyCon "Decl")))))
(DFunDef false "unitDeclarations" ((PVar "mid") (PVar "units")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "other") (PVar "decls"))) (EIf (EBinOp "==" (EVar "other") (EVar "mid")) (EVar "decls") (EApp (EApp (EMethodRef "filter") (EVar "bodiless")) (EVar "decls"))))) (EVar "units")))
(DTypeSig false "bodiless" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "bodiless" ((PCon "DAttrib" PWild (PVar "inner"))) (EApp (EVar "bodiless") (EVar "inner")))
(DFunDef false "bodiless" ((PRec "DData" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DNewtype" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DInterface" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DExtern" PWild)) (EVar "True"))
(DFunDef false "bodiless" ((PRec "DTypeAlias" () true)) (EVar "True"))
(DFunDef false "bodiless" ((PCon "DEffect" PWild PWild PWild PWild PWild PWild)) (EVar "True"))
(DFunDef false "bodiless" (PWild) (EVar "False"))
(DTypeSig false "planBindings" (TyFun (TyCon "PackagePlan") (TyApp (TyCon "List") (TyCon "LinkedBinding"))))
(DFunDef false "planBindings" ((PVar "described")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ELet false PWild (EAnnot (EVar "b") (TyCon "PackageBinding")) (ERecordCreate "LinkedBinding" ((fa "lbName" (EFieldAccess (EVar "b") "coreName")) (fa "lbOwner" (EFieldAccess (EVar "b") "owner")) (fa "lbArity" (EMatch (EFieldAccess (EVar "b") "kind") (arm (PCon "PackageFunction" (PVar "n")) () (EVar "n")) (arm (PCon "PackageGlobal") () (ELit (LInt 0))))) (fa "lbDicts" (EFieldAccess (EVar "b") "dicts"))))))) (EFieldAccess (EVar "described") "bindings")))
(DTypeSig false "exposed" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyCon "CProgram") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CImplEntry"))))))))
(DFunDef false "exposed" ((PVar "run") (PVar "declarations") (PCon "CProgram" (PVar "binds") PWild PWild (PVar "impls") PWild PWild)) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ETuple (EListLit) (EListLit)) (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "omEmpty"))) (DoLet false false (PVar "within") (ELam ((PVar "nodes")) (EMatch (EFieldAccess (EVar "run") "runBodyLimit") (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "limit")) () (EBinOp "<=" (EVar "nodes") (EVar "limit")))))) (DoExpr (ETuple (EApp (EApp (EMethodRef "filter") (ELam ((PVar "b")) (EMatch (EVar "b") (arm (PCon "CBind" (PVar "name") (PAs "clauses" (PCons (PCon "CClause" (PCons PWild PWild) PWild) PWild)) PWild PWild) () (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "kept"))) (EApp (EVar "within") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PCon "CClause" PWild (PVar "body"))) (EBinOp "+" (EVar "n") (EApp (EVar "nodeCount") (EVar "body"))))) (ELit (LInt 0))) (EVar "clauses"))))) (arm PWild () (EVar "False"))))) (EVar "binds")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplTagged" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body")))) (arm (PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild (PVar "body"))) () (EApp (EVar "within") (EApp (EVar "nodeCount") (EVar "body"))))))) (EVar "impls")))))))
(DData Private "Sited" () ((variant "Sited" (ConNamed (field "sitedBinds" (TyApp (TyCon "List") (TyCon "CBind"))) (field "sitedEntries" (TyApp (TyCon "List") (TyCon "CImplEntry"))) (field "sitedUnfoldings" (TyApp (TyCon "List") (TyCon "LinkedUnfolding"))) (field "sitedTables" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Loc")))))))) ())
(DTypeSig false "sited" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyCon "Sited")))))))
(DFunDef false "sited" ((PVar "mid") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES"))) (EApp (EVar "Some") (ELit (LString "0")))) (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "binds")) (fa "sitedEntries" (EVar "entries")) (fa "sitedUnfoldings" (EVar "unfoldings")) (fa "sitedTables" (EListLit)))) (EBlock (DoLet false false (PVar "known") (EApp (EVar "new") (ELit LUnit))) (DoLet false false (PVar "tables") (EApp (EVar "Ref") (EVar "omEmpty"))) (DoLet false false (PVar "at") (ELam ((PVar "table")) (EApp (EApp (EApp (EVar "siteIn") (EVar "known")) (EVar "tables")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "")))))) (DoLet false false (PVar "sitedBinds") (EApp (EApp (EMethodRef "map") (ELam ((PAs "b" (PCon "CBind" (PVar "name") PWild PWild PWild))) (EApp (EApp (EVar "mapBindLocs") (EApp (EVar "at") (EVar "name"))) (EVar "b")))) (EVar "binds"))) (DoLet false false (PVar "sitedEntries") (EApp (EApp (EMethodRef "map") (ELam ((PVar "entry")) (EApp (EApp (EVar "mapEntryLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "entryMethod") (EVar "entry")))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "entryKey") (EVar "entry")))) (ELit (LString ""))))) (EVar "entry")))) (EVar "entries"))) (DoLet false false (PVar "sitedUnfoldings") (EApp (EApp (EMethodRef "map") (ELam ((PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EVar "name"))) (EVar "row"))) (arm (PCon "ImplEntry" (PVar "method") (PVar "word")) () (EApp (EApp (EVar "mapUnfoldingLocs") (EApp (EVar "at") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))) (EVar "row")))))) (EVar "unfoldings"))) (DoLet false false (PVar "held") (EUnOp "!" (EVar "tables"))) (DoExpr (ERecordCreate "Sited" ((fa "sitedBinds" (EVar "sitedBinds")) (fa "sitedEntries" (EVar "sitedEntries")) (fa "sitedUnfoldings" (EVar "sitedUnfoldings")) (fa "sitedTables" (EApp (EApp (EMethodRef "map") (ELam ((PVar "table")) (ETuple (EVar "table") (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EVar "held"))))))) (EApp (EVar "omKeys") (EVar "held"))))))))))
(DTypeSig false "siteIn" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "Loc")))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Loc"))))))
(DFunDef false "siteIn" ((PVar "known") (PVar "tables") (PVar "table") (PAs "loc" (PCon "Loc" (PVar "file") (PVar "line") (PVar "col") PWild PWild))) (EIf (EApp (EVar "isSome") (EApp (EVar "siteRefOf") (EVar "loc"))) (EVar "loc") (EIf (EApp (EVar "not") (EApp (EVar "sitePackable") (EVar "loc"))) (EVar "noDeclLoc") (EBlock (DoLet false false (PVar "key") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "table"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "\n"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "col")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EVar "key")) (EVar "known")) (arm (PCon "Some" (PVar "index")) () (EApp (EApp (EVar "siteRef") (EVar "table")) (EMethodRef "index"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "sites") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "table")) (EUnOp "!" (EVar "tables"))))) (DoLet false false (PVar "index") (EApp (EVar "listLen") (EVar "sites"))) (DoExpr (EApp (EApp (EApp (EVar "insertInPlace") (EVar "key")) (EMethodRef "index")) (EVar "known"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "tables")) (EApp (EApp (EApp (EVar "omInsert") (EVar "table")) (EBinOp "::" (EVar "loc") (EVar "sites"))) (EUnOp "!" (EVar "tables"))))) (DoExpr (EApp (EApp (EVar "siteRef") (EVar "table")) (EMethodRef "index")))))))))))
(DTypeSig false "hiddenOf" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyFun (TyApp (TyCon "List") (TyCon "LinkedUnfolding")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))))))
(DFunDef false "hiddenOf" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "names") (PVar "binds") (PVar "entries") (PVar "unfoldings")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EBinOp "==" (EVar "mid") (ELit (LString "core")))) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_HIDE"))) (EApp (EVar "Some") (ELit (LString "0"))))) (EVar "omEmpty") (EBlock (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "clausesRefs") (EVar "clauses"))) (EVar "acc")))) (EVar "omEmpty")) (EVar "binds"))) (DoLet false false (PVar "forwards") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (EVar "acc"))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "acc")))))) (EVar "omEmpty")) (EVar "unfoldings"))) (DoLet false false (PVar "read") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "directIn") (EVar "nsValues")) (EVar "decls")) (EApp (EApp (EDictApp "flatMap") (EVar "declRefs")) (EApp (EApp (EMethodRef "filter") (EVar "isInterface")) (EVar "decls")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "entry")) (EBlock (DoLet false false (PTuple (PVar "pats") (PVar "body")) (EApp (EVar "entryParts") (EVar "entry"))) (DoExpr (EApp (EVar "clausesRefs") (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))))))) (EVar "entries"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedUnfolding")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "ImplEntry" PWild PWild) () (EApp (EVar "tableHeadNames") (EApp (EVar "Some") (EFieldAccess (EVar "row") "luUnfolding")))) (arm (PCon "TopLevel" PWild) () (EListLit)))))) (EVar "unfoldings")))) (DoLet false false (PVar "told") (EApp (EApp (EApp (EVar "toldNames") (EVar "bodies")) (EVar "forwards")) (EVar "read"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "told"))))) (EVar "names"))) (EVar "omEmpty"))))))
(DTypeSig false "toldNames" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "toldNames" ((PVar "bodies") (PVar "forwards") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "seen")) (EVar "seen")) (clause ((PCons (PVar "name") (PVar "rest")) (PVar "seen")) (EIf (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "seen")) (EApp (EApp (EVar "go") (EVar "rest")) (EVar "seen")) (EApp (EApp (EVar "go") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "bodies"))) (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "forwards")))) (EVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ELit LUnit)) (EVar "seen"))))))) (EApp (EApp (EVar "go") (EVar "names")) (EVar "omEmpty"))))
(DTypeSig false "isInterface" (TyFun (TyCon "Decl") (TyCon "Bool")))
(DFunDef false "isInterface" ((PVar "decl")) (EMatch (EApp (EVar "bareDecl") (EVar "decl")) (arm (PRec "DInterface" () true) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "toldUnfolding" (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyFun (TyCon "LinkedUnfolding") (TyCon "Bool"))))
(DFunDef false "toldUnfolding" ((PVar "hidden") (PVar "row")) (EMatch (EFieldAccess (EVar "row") "luTarget") (arm (PCon "TopLevel" (PVar "name")) () (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EVar "hidden")))) (arm (PCon "ImplEntry" PWild PWild) () (EVar "True"))))
(DTypeSig false "seenFacts" (TyFun (TyCon "UnitRun") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "ProgramFacts") (TyCon "ProgramFacts")))))
(DFunDef false "seenFacts" ((PVar "run") (PVar "visible") (PVar "facts")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "visible"))) (EVar "omEmpty"))) (DoLet false false (PVar "units") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "run") "runUnits"))) (EVar "omEmpty"))) (DoExpr (ERecordUpdate (EVar "facts") ((fa "pfExternSources" (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "filter") (ELam ((PVar "source")) (ELet false PWild (EAnnot (EVar "source") (TyCon "ExternSource")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "source") "sourceModule")) (EVar "seen")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "source") "sourceModule")) (EVar "units")))))))) (EFieldAccess (EVar "facts") "pfExternSources"))))))))
(DData Public "Lowering" () ((variant "Lowering" (ConNamed (field "lwText" (TyCon "String")) (field "lwTold" (TyCon "UnitFacts")) (field "lwRows" (TyCon "UnitRows")) (field "lwKept" (TyCon "Kept")) (field "lwFunctions" (TyApp (TyCon "List") (TyCon "String"))) (field "lwEntries" (TyApp (TyCon "List") (TyCon "String"))) (field "lwNames" (TyApp (TyCon "List") (TyCon "String"))) (field "lwSymbols" (TyApp (TyCon "List") (TyCon "String"))) (field "lwBinders" (TyApp (TyCon "List") (TyCon "String"))) (field "lwTypes" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "lowering" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Decl")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyFun (TyApp (TyCon "List") (TyCon "UnitOut")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Unit")))) (TyCon "Lowering"))))))))))
(DFunDef false "lowering" ((PVar "run") (PVar "mid") (PVar "decls") (PVar "visible") (PVar "state") (PVar "imported")) (EBlock (DoLet false false (PVar "foreign") (EApp (EVar "mergedUnitFacts") (EApp (EApp (EMethodRef "map") (ELam ((PVar "out")) (ELet false PWild (EAnnot (EVar "out") (TyCon "UnitOut")) (EFieldAccess (EVar "out") "outFacts")))) (EVar "imported")))) (DoLet false false (PVar "declarations") (EApp (EApp (EVar "unitDeclarations") (EVar "mid")) (EVar "visible"))) (DoLet false false (PVar "linked") (EApp (EVar "notingReads") (EApp (EApp (EVar "unitRows") (EVar "mid")) (EApp (EVar "rowsOver") (EVar "imported"))))) (DoLet false false (PTuple (PVar "lowered") (PVar "optimised") (PVar "initial")) (EApp (EApp (EApp (EApp (EVar "lowerUnit") (EVar "linked")) (EFieldAccess (EVar "run") "runConfig")) (EApp (EApp (EApp (EVar "seenFacts") (EVar "run")) (EVar "visible")) (EFieldAccess (EVar "state") "stFacts"))) (EVar "declarations"))) (DoLet false false (PCon "CProgram" (PVar "binds") (PVar "ctorArities") (PVar "ctorTypes") (PVar "impls") (PVar "contexts") (PVar "declFacts")) (EVar "lowered")) (DoLet false false (PVar "program") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "binds")) (EVar "ctorArities")) (EVar "ctorTypes")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))) (EVar "contexts")) (EVar "declFacts"))) (DoLet false false (PVar "isEntry") (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry"))) (DoLet false false (PTuple (PVar "everyExposed") (PVar "exposedEntries")) (EApp (EApp (EApp (EVar "exposed") (EVar "run")) (EVar "declarations")) (EVar "optimised"))) (DoLet false false (PVar "everyUnfolding") (EApp (EApp (EVar "unfoldingRows") (EBinOp "++" (EApp (EVar "noInlineFnNames") (EVar "declarations")) (EFieldAccess (EFieldAccess (EVar "run") "runConfig") "noInline"))) (EVar "lowered"))) (DoLet false false (PVar "hidden") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "hiddenOf") (EVar "run")) (EVar "mid")) (EVar "decls")) (EBinOp "++" (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "binds")) (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "everyExposed")))) (EVar "everyExposed")) (EVar "exposedEntries")) (EVar "everyUnfolding"))) (DoLet false false (PVar "exposedBinds") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "bind")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EApp (EVar "bindName") (EVar "bind"))) (EVar "hidden"))))) (EVar "everyExposed"))) (DoLet false false (PVar "handed") (EApp (EApp (EApp (EApp (EVar "sited") (EVar "mid")) (EVar "exposedBinds")) (EVar "exposedEntries")) (EApp (EApp (EMethodRef "filter") (EApp (EVar "toldUnfolding") (EVar "hidden"))) (EVar "everyUnfolding")))) (DoLet false false (PVar "input") (EApp (EApp (EApp (EApp (EApp (EVar "withUnit") (EVar "isEntry")) (EVar "foreign")) (EFieldAccess (EVar "handed") "sitedTables")) (EVar "hidden")) (EApp (EApp (EVar "withSelfChecks") (EVar "False")) (EApp (EApp (EVar "withNoInlineFns") (EApp (EVar "noInlineFnNames") (EVar "declarations"))) (EApp (EApp (EVar "withProgramProfile") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runProfile") (EVar "None"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "makeEmitInput") (EIf (EVar "isEntry") (EFieldAccess (EVar "run") "runRequirement") (EVar "RawUnchecked"))) (EFieldAccess (EVar "run") "runDomain")) (EApp (EVar "ctorFieldTypeNames") (EVar "declarations"))) (ELit (LInt 0))) (EListLit)) (EListLit)) (EFieldAccess (EVar "run") "runSource"))))))) (DoLet false false (PVar "plan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "program"))) (DoLet false false (PVar "clash") (EApp (EVar "numTestClash") (EApp (EApp (EMethodRef "map") (EVar "entryKey")) (EBinOp "++" (EVar "impls") (EApp (EVar "unitImplHeads") (EVar "foreign")))))) (DoExpr (EMatch (ETuple (EVar "clash") (EApp (EApp (EVar "strangers") (EVar "run")) (EVar "plan"))) (arm (PTuple (PCon "Some" (PVar "instance")) PWild) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": the instance "))) (EApp (EVar "$core.display") (EVar "instance"))) (ELit (LString " has the dictionary header of `Num Int`, which units tell apart by it; build the program whole"))))))) (arm (PTuple PWild (PAs "names" (PCons PWild PWild))) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": no program-wide id for "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EVar "names")))) (ELit (LString ""))))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "emitUnit") (EVar "input")) (EVar "plan")) (EVar "program")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (ELam (PWild) (EApp (EApp (EVar "refuseLlvmSymbolDefects") (ELit (LString ""))) (EVar "defects"))))) (arm (PCon "Ok" (PVar "emitted")) () (EBlock (DoLet false false (PVar "ownPlan") (EApp (EApp (EApp (EApp (EVar "buildEmitPlanWithIdentity") (EVar "LlvmBackend")) (EFieldAccess (EVar "run") "runDomain")) (EFieldAccess (EVar "run") "runIdentity")) (EVar "lowered"))) (DoExpr (EMatch (EApp (EApp (EVar "planPackage") (EVar "ownPlan")) (EVar "lowered")) (arm (PCon "Err" (PVar "defects")) () (EApp (EVar "Err") (ELam (PWild) (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "; "))) (EVar "defects")))) (ELit (LString ""))))))) (arm (PCon "Ok" (PVar "described")) () (EBlock (DoLet false false (PTuple (PVar "functions") (PVar "entries")) (EApp (EVar "bodyReads") (EVar "linked"))) (DoLet false false (PTuple (PVar "readBinds") (PVar "readEntries")) (EApp (EVar "bodiesRead") (EVar "linked"))) (DoLet false false (PVar "binders") (EApp (EVar "bindersAsked") (EVar "linked"))) (DoExpr (EApp (EVar "Ok") (ERecordCreate "Lowering" ((fa "lwText" (EFieldAccess (EVar "emitted") "emText")) (fa "lwTold" (EFieldAccess (EVar "emitted") "emTold")) (fa "lwKept" (ERecordCreate "Kept" ((fa "keptRows" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "lbName")) (EVar "hidden"))))) (EApp (EVar "planBindings") (EVar "described")))) (fa "keptFacts" (EFieldAccess (EVar "emitted") "emKept"))))) (fa "lwRows" (ERecordCreate "UnitRows" ((fa "urBindings" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "row")) (ELet false PWild (EAnnot (EVar "row") (TyCon "LinkedBinding")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "row") "lbName")) (EVar "hidden")))))) (EApp (EVar "planBindings") (EVar "described")))) (fa "urInstances" (EApp (EApp (EVar "linkedInstancesOf") (EFieldAccess (EVar "described") "instances")) (EFieldAccess (EVar "described") "methods"))) (fa "urUnfoldings" (EFieldAccess (EVar "handed") "sitedUnfoldings")) (fa "urBinds" (EFieldAccess (EVar "handed") "sitedBinds")) (fa "urEntries" (EFieldAccess (EVar "handed") "sitedEntries")) (fa "urBinders" (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "binderRowIn") (EFieldAccess (EFieldAccess (EVar "state") "stFacts") "pfBinders"))) (EApp (EApp (EVar "bodyBinderIds") (EVar "exposedBinds")) (EVar "exposedEntries"))))))) (fa "lwFunctions" (EVar "functions")) (fa "lwEntries" (EVar "entries")) (fa "lwNames" (EApp (EApp (EApp (EApp (EApp (EVar "namesRead") (EFieldAccess (EVar "linked") "linkedUnfoldings")) (EListLit (EVar "initial") (EVar "optimised") (EVar "lowered"))) (EVar "readBinds")) (EVar "readEntries")) (EVar "binders"))) (fa "lwSymbols" (EFieldAccess (EVar "emitted") "emDeclared")) (fa "lwBinders" (EVar "binders")) (fa "lwTypes" (EBinOp "++" (EApp (EApp (EApp (EVar "typesNamed") (EListLit (EVar "initial") (EVar "optimised") (EVar "lowered"))) (EVar "readBinds")) (EVar "readEntries")) (EFieldAccess (EVar "emitted") "emRosters")))))))))))))))))))
(DTypeSig false "strangers" (TyFun (TyCon "UnitRun") (TyFun (TyCon "EmitPlan") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "strangers" ((PVar "run") (PVar "plan")) (EMatch (EFieldAccess (EVar "plan") "identity") (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "planned")) () (EBlock (DoLet false false (PVar "found") (EAnnot (EVar "planned") (TyCon "IdentityPlan"))) (DoLet false false (PVar "known") (EFieldAccess (EVar "run") "runIdentity")) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "types")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "types"))) (EBinOp "==" (EApp (EVar "omSize") (EFieldAccess (EVar "found") "files")) (EApp (EVar "omSize") (EFieldAccess (EVar "known") "files")))) (EListLit) (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "types"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "types"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "name")) (EFieldAccess (EVar "known") "files"))))) (EApp (EVar "omKeys") (EFieldAccess (EVar "found") "files"))))))))))
