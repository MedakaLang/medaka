# META
source_lines=321
stages=DESUGAR,MARK
# SOURCE
-- check_plan: what a `check` of one program settles after its load: which modules are
-- handed on as their heads, served from files or from the check store, and what is kept
-- there once the front end has run.

import driver.diagnostics.{
  ChainSteps(..), CheckDump, Diag, FrontInput(..), FrontOutput(..),
  FrontPolicy(..), FrontProgram(..), StoredModules(..), checkFrontDrive,
  checkFrontDriveWith, diagIsError, errorsOfRows, frontEnd, frontProgramOf,
  noStoredModules, rawPassRows
}
import driver.stdlib_exports.{stdlibExportsReader}
import driver.interface_files.{
  PartLoad(..), PreludeInputs, headedAmong, headsBefore, partialPaths,
  servedFromHeads, servedHeadsUnlessProfile
}
import driver.loader.{loadedSourceDigest, loadedSourceOf}
import driver.module_store.{
  CheckPending(..), Found(..), ModuleStore, ObservedAsk(..), keepHeads,
  persistBodies, persistChecked, savedObserved, seedCheckStore
}
import frontend.ast.{Decl}
import frontend.resolve_trust.{TrustClasses}
import frontend.visibility.{useModuleIds}
import list.{last}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omKeys, omLookup, omSize
}
import support.util.{dedup, initList}
import types.publish.{TcDiag}
import types.serve_policy.{ServedLibraries}
import types.tc_types.{DriveInputs(..)}

-- The front end of a planned check, which keeps what it finds of each module before
-- the entry when it has a store.
export
planFront : PlannedCheck ->
  Bool ->
  List String ->
  PreludeInputs ->
  String ->
  <IO> FrontOutput CheckDump
planFront checked allowInternal roots prelude target =
  let plan = checked.pcPlan
  -- With a store the drive serves the modules the store holds as they are now
  -- and records the rest, and what it recorded is written once the raw-tree
  -- passes have given each module's rows.
  let drive = match plan.ckPending
    Some seeded =>
      checkFrontDriveWith
        (StoreSteps seeded.cpSeeded seeded.cpContent seeded.cpExpected)
        target
        roots
    None => checkFrontDrive target roots
  let front = frontEnd (stdlibExportsReader roots) drive FrontInput {
    fiInputs = checked.pcInputs,
    fiAllowInternal = allowInternal,
    fiTrusted = checked.pcTrusted,
    fiClasses = checked.pcClasses,
    fiRuntimeSrc = prelude.pnRuntimeSrc,
    fiCoreSrc = prelude.pnCoreSrc,
    fiPolicy = CheckServedLibraries plan.ckServed plan.ckStored,
    fiProgram = plan.ckProgram,
  }
  match plan.ckPending
    Some seeded =>
      let rows = checkedRows plan.ckLoaded front.foDiags
      persistChecked seeded rows
      plan.ckKeep seeded rows
    None => ()
  front

-- A planned check: its plan, and what its front end is run under.
public export data PlannedCheck = PlannedCheck {
  pcPlan : CheckPlan,
  pcInputs : DriveInputs,
  pcTrusted : List String,
  pcClasses : TrustClasses,
}

-- What a check's load settled on: the program as the front end takes it, each
-- served module handed on as its heads; the stdlib modules served from the
-- files beside their sources; what a store adds to them and what it seeded,
-- when the check has one; and what the check keeps in that store beside the
-- facts of the modules it checked, given their raw-tree rows.
public export data CheckPlan = CheckPlan {
  ckLoaded : List (String, String, List Decl),
  ckProgram : FrontProgram,
  ckServed : ServedLibraries,
  ckStored : StoredModules,
  ckPending : Option CheckPending,
  ckKeep : CheckPending -> (String -> List TcDiag -> Option Found) -> <IO> Unit,
}

-- The plan of a check with no store.  A check reads no body of a stdlib
-- module it serves, so the load took each one's heads, and is taken again,
-- whole, only when a module read so turns out to be checked
-- (`servedFromHeads`).
export
librariesPlan : DriveInputs ->
  ServedLibraries ->
  PartLoad ->
  ((String -> Bool) -> List (String, String, List Decl) -> <IO> List (String, String, List Decl)) ->
  List (String, String, List Decl) ->
  <IO> CheckPlan
librariesPlan inputs served parts again first =
  let asServed whole =
    optionOr whole (servedHeadsUnlessProfile inputs served whole)
  let asHeads = partialPaths parts
  let loaded = match servedFromHeads inputs served asHeads first
    Some heads => heads
    None if isEmpty asHeads => asServed first
    None => asServed (again (_ => False) first)
  CheckPlan {
    ckLoaded = loaded,
    ckProgram = frontProgramOf loaded [],
    ckServed = served,
    ckStored = noStoredModules,
    ckPending = None,
    ckKeep = _ _ => (),
  }

-- What `storePlan` is given beside the load: the store and its prelude
-- inputs, the drive's inputs, the stdlib modules served from the files beside
-- their sources and their identities, whether a module may name an internal
-- extern, and what the load noted (`PartLoad`, and the paths the store held no
-- heads for).
public export data StoreAsk = StoreAsk {
  saStore : ModuleStore,
  saPrelude : PreludeInputs,
  saInputs : DriveInputs,
  saLibraries : ServedLibraries,
  saNamed : OrdMap String,
  saTrusted : String -> Bool,
  saParts : PartLoad,
  saMissed : Ref (OrdMap Unit),
}

-- The plan of a check over a store.  The load took the heads the store holds
-- of each module, and a module is handed on as its heads when the drive will
-- serve it and resolve has read its bodies: its facts file was seeded under
-- the identities its imports have now, a file beside it says resolve read the
-- bodies under the answer this check gives on internal externs (`cpBodies`),
-- and each module it imports is handed on so too (`headedAmong`).  Any other
-- module read as its heads is loaded again, whole, before the step that needs
-- its bodies: one with no digest kept (`savedObserved`) before the seed, which
-- computes the digest from its tree, and one resolve or the drive will read
-- after it.  The stdlib's own modules are served from a store whole: the
-- checker claims their C symbols as it reads them.
export
storePlan : StoreAsk ->
  ((String -> Bool) -> List (String, String, List Decl) -> <IO> List (String, String, List Decl)) ->
  List (String, String, List Decl) ->
  <IO> CheckPlan
storePlan ask again first =
  let inputs = ask.saInputs
  let named = ask.saNamed
  let loadedIds = omFromNames (map ((mid, _, _) => mid) first) omEmpty
  let askOf (mid, path, decls) =
    map
      (src => ObservedAsk {
        oaModule = mid,
        oaSource = loadedSourceDigest path src,
        oaImports = dedup (useModuleIds decls),
        oaOwned = omHasKey mid inputs.diStdlibOwned,
        oaSibling = omHasKey "\{mid}_test" loadedIds,
        oaTrusted = ask.saTrusted mid,
      })
      (loadedSourceOf path)
  let inPart _ = omFromNames (partialPaths ask.saParts) omEmpty
  keepHeads
    ask.saStore
    (flatMap
      (m => match m
        (mid, path, _) if omHasKey path !ask.saMissed
          && not (omHasKey mid named)
          && not (omHasKey mid inputs.diStdlibOwned) => match (
          loadedSourceOf path,
          omLookup path !ask.saParts.plWhole,
        )
          (Some src, Some (_, decls)) => [(loadedSourceDigest path src, decls)]
          _ => []
        _ => [])
      (initList first))
  let stored = inPart ()
  let digests =
    filterMap
      (m => match m
        (mid, path, _) if omHasKey path stored
          && not (omHasKey mid named) => Some (
          path,
          mid,
          flatMap
            (asked =>
              if asked.oaOwned then
                None
              else
                savedObserved ask.saStore ask.saPrelude asked)
            (askOf m),
        )
        _ => None)
      first
  let saved =
    omFromPairs
      (filterMap ((_, mid, digest) => map (d => (mid, d)) digest) digests)
      omEmpty
  let undigested =
    omFromNames
      (filterMap
        ((path, _, digest) => if isNone digest then Some path else None)
        digests)
      omEmpty
  let second =
    if omSize undigested == 0 then
      first
    else
      again (path => not (omHasKey path undigested)) first
  let inPartIds loaded =
    let part = inPart ()
    filterMap
      ((mid, path, _) => if omHasKey path part then Some mid else None)
      loaded
  let program = frontProgramOf second (inPartIds second)
  let pending = match program
    FrontGraph loaded pairs =>
      Some
        (seedCheckStore
          ask.saStore
          ask.saPrelude
          inputs.diStdlibOwned
          named
          saved
          ask.saTrusted
          loaded
          pairs)
    _ => None
  let bodies = option omEmpty (seeded => seeded.cpBodies) pending
  let headed =
    headedAmong
      inputs
      (mid =>
        omHasKey mid named
          || omHasKey mid bodies && not (omHasKey mid inputs.diStdlibOwned))
      second
  let part = inPart ()
  let unserved =
    omFromNames
      (filterMap
          ((mid, path, _) =>
            if omHasKey path part && not (omHasKey mid headed) then
              Some path
            else
              None)
          (initList second)
        ++ (match last second
          Some (_, path, _) if omHasKey path part => [path]
          _ => []))
      omEmpty
  let third =
    if omSize unserved == 0 then
      second
    else
      again (path => not (omHasKey path unserved)) second
  let read = inPart ()
  let cut =
    filterMap
      ((mid, path, _) =>
        if omHasKey mid headed && not (omHasKey path read) then
          Some mid
        else
          None)
      (initList third)
  let loaded =
    headsBefore (mid => omHasKey mid headed) (path => omHasKey path read) third
  -- Asked here and not when the check ends: what is kept then would hold
  -- these trees until it did.
  let asks =
    filterMap
      (m => match m
        (mid, path, _) if not (omHasKey path read)
          && not (omHasKey mid named)
          && not (omHasKey mid inputs.diStdlibOwned) => askOf m
        _ => None)
      (initList third)
  CheckPlan {
    ckLoaded = loaded,
    ckProgram =
      if omSize unserved == 0 && isEmpty cut then
        program
      else
        frontProgramOf loaded (inPartIds loaded ++ cut),
    ckServed = ask.saLibraries,
    ckStored = StoredModules {
      smRows = option omEmpty (seeded => seeded.cpCarried) pending,
      smHeaded = filter (mid => not (omHasKey mid named)) (omKeys headed),
    },
    ckPending = pending,
    ckKeep = seeded rows => persistBodies seeded ask.saPrelude rows asks,
  }

-- What the report says of each module of [mods] by its id, from the front
-- end's buckets by file, given the error rows of the interface the check
-- recorded for it ([errs]).  None for a module the report holds an error of
-- that neither [errs] nor its raw-tree rows give: a store's file of the module
-- would not print that one again (`module_store.persistChecked`).
checkedRows : List (String, String, List Decl) ->
  List (String, List Diag) ->
  String ->
  List TcDiag ->
  Option Found
checkedRows mods buckets =
  let byFile = omFromPairs buckets omEmpty
  let files = omFromPairs (map ((mid, file, _) => (mid, file)) mods) omEmpty
  mid errs => do
    file <- omLookup mid files
    let diags = optionOr [] (omLookup file byFile)
    let carried = rawPassRows diags
    let said = filter diagIsError diags
    if said == errorsOfRows carried errs then
      Some Found { fdClean = isEmpty said, fdRows = carried }
    else
      None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "ChainSteps" true) (mem "CheckDump" false) (mem "Diag" false) (mem "FrontInput" true) (mem "FrontOutput" true) (mem "FrontPolicy" true) (mem "FrontProgram" true) (mem "StoredModules" true) (mem "checkFrontDrive" false) (mem "checkFrontDriveWith" false) (mem "diagIsError" false) (mem "errorsOfRows" false) (mem "frontEnd" false) (mem "frontProgramOf" false) (mem "noStoredModules" false) (mem "rawPassRows" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PartLoad" true) (mem "PreludeInputs" false) (mem "headedAmong" false) (mem "headsBefore" false) (mem "partialPaths" false) (mem "servedFromHeads" false) (mem "servedHeadsUnlessProfile" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("driver" "module_store") ((mem "CheckPending" true) (mem "Found" true) (mem "ModuleStore" false) (mem "ObservedAsk" true) (mem "keepHeads" false) (mem "persistBodies" false) (mem "persistChecked" false) (mem "savedObserved" false) (mem "seedCheckStore" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClasses" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "initList" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DTypeSig true "planFront" (TyFun (TyCon "PlannedCheck") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")))))))))
(DFunDef false "planFront" ((PVar "checked") (PVar "allowInternal") (PVar "roots") (PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PVar "plan") (EFieldAccess (EVar "checked") "pcPlan")) (DoLet false false (PVar "drive") (EMatch (EFieldAccess (EVar "plan") "ckPending") (arm (PCon "Some" (PVar "seeded")) () (EApp (EApp (EApp (EVar "checkFrontDriveWith") (EApp (EApp (EApp (EVar "StoreSteps") (EFieldAccess (EVar "seeded") "cpSeeded")) (EFieldAccess (EVar "seeded") "cpContent")) (EFieldAccess (EVar "seeded") "cpExpected"))) (EVar "target")) (EVar "roots"))) (arm (PCon "None") () (EApp (EApp (EVar "checkFrontDrive") (EVar "target")) (EVar "roots"))))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EVar "drive")) (ERecordCreate "FrontInput" ((fa "fiInputs" (EFieldAccess (EVar "checked") "pcInputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EFieldAccess (EVar "checked") "pcTrusted")) (fa "fiClasses" (EFieldAccess (EVar "checked") "pcClasses")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")) (fa "fiPolicy" (EApp (EApp (EVar "CheckServedLibraries") (EFieldAccess (EVar "plan") "ckServed")) (EFieldAccess (EVar "plan") "ckStored"))) (fa "fiProgram" (EFieldAccess (EVar "plan") "ckProgram")))))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "ckPending") (arm (PCon "Some" (PVar "seeded")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "checkedRows") (EFieldAccess (EVar "plan") "ckLoaded")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EApp (EApp (EVar "persistChecked") (EVar "seeded")) (EVar "rows"))) (DoExpr (EApp (EApp (EFieldAccess (EVar "plan") "ckKeep") (EVar "seeded")) (EVar "rows"))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EVar "front"))))
(DData Public "PlannedCheck" () ((variant "PlannedCheck" (ConNamed (field "pcPlan" (TyCon "CheckPlan")) (field "pcInputs" (TyCon "DriveInputs")) (field "pcTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "pcClasses" (TyCon "TrustClasses"))))) ())
(DData Public "CheckPlan" () ((variant "CheckPlan" (ConNamed (field "ckLoaded" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "ckProgram" (TyCon "FrontProgram")) (field "ckServed" (TyCon "ServedLibraries")) (field "ckStored" (TyCon "StoredModules")) (field "ckPending" (TyApp (TyCon "Option") (TyCon "CheckPending"))) (field "ckKeep" (TyFun (TyCon "CheckPending") (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))) (TyEffect ("IO") None (TyCon "Unit")))))))) ())
(DTypeSig true "librariesPlan" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyCon "PartLoad") (TyFun (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPlan"))))))))
(DFunDef false "librariesPlan" ((PVar "inputs") (PVar "served") (PVar "parts") (PVar "again") (PVar "first")) (EBlock (DoLet false true (PVar "asServed") (ELam ((PVar "whole")) (EApp (EApp (EVar "optionOr") (EVar "whole")) (EApp (EApp (EApp (EVar "servedHeadsUnlessProfile") (EVar "inputs")) (EVar "served")) (EVar "whole"))))) (DoLet false false (PVar "asHeads") (EApp (EVar "partialPaths") (EVar "parts"))) (DoLet false false (PVar "loaded") (EMatch (EApp (EApp (EApp (EApp (EVar "servedFromHeads") (EVar "inputs")) (EVar "served")) (EVar "asHeads")) (EVar "first")) (arm (PCon "Some" (PVar "heads")) () (EVar "heads")) (arm (PCon "None") ((GBool (EApp (EVar "isEmpty") (EVar "asHeads")))) (EApp (EVar "asServed") (EVar "first"))) (arm (PCon "None") () (EApp (EVar "asServed") (EApp (EApp (EVar "again") (ELam (PWild) (EVar "False"))) (EVar "first")))))) (DoExpr (ERecordCreate "CheckPlan" ((fa "ckLoaded" (EVar "loaded")) (fa "ckProgram" (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EListLit))) (fa "ckServed" (EVar "served")) (fa "ckStored" (EVar "noStoredModules")) (fa "ckPending" (EVar "None")) (fa "ckKeep" (ELam (PWild PWild) (ELit LUnit))))))))
(DData Public "StoreAsk" () ((variant "StoreAsk" (ConNamed (field "saStore" (TyCon "ModuleStore")) (field "saPrelude" (TyCon "PreludeInputs")) (field "saInputs" (TyCon "DriveInputs")) (field "saLibraries" (TyCon "ServedLibraries")) (field "saNamed" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "saTrusted" (TyFun (TyCon "String") (TyCon "Bool"))) (field "saParts" (TyCon "PartLoad")) (field "saMissed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig true "storePlan" (TyFun (TyCon "StoreAsk") (TyFun (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPlan"))))))
(DFunDef false "storePlan" ((PVar "ask") (PVar "again") (PVar "first")) (EBlock (DoLet false false (PVar "inputs") (EFieldAccess (EVar "ask") "saInputs")) (DoLet false false (PVar "named") (EFieldAccess (EVar "ask") "saNamed")) (DoLet false false (PVar "loadedIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "first"))) (EVar "omEmpty"))) (DoLet false true (PVar "askOf") (ELam ((PTuple (PVar "mid") (PVar "path") (PVar "decls"))) (EApp (EApp (EVar "map") (ELam ((PVar "src")) (ERecordCreate "ObservedAsk" ((fa "oaModule" (EVar "mid")) (fa "oaSource" (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (fa "oaImports" (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls")))) (fa "oaOwned" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (fa "oaSibling" (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test")))) (EVar "loadedIds"))) (fa "oaTrusted" (EApp (EFieldAccess (EVar "ask") "saTrusted") (EVar "mid"))))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (DoLet false true (PVar "inPart") (ELam (PWild) (EApp (EApp (EVar "omFromNames") (EApp (EVar "partialPaths") (EFieldAccess (EVar "ask") "saParts"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "keepHeads") (EFieldAccess (EVar "ask") "saStore")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "ask") "saMissed"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))))) (EMatch (ETuple (EApp (EVar "loadedSourceOf") (EVar "path")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "ask") "saParts") "plWhole")))) (arm (PTuple (PCon "Some" (PVar "src")) (PCon "Some" (PTuple PWild (PVar "decls")))) () (EListLit (ETuple (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src")) (EVar "decls")))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))) (EApp (EVar "initList") (EVar "first"))))) (DoLet false false (PVar "stored") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "digests") (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "stored")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))))) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "mid") (EApp (EApp (EVar "flatMap") (ELam ((PVar "asked")) (EIf (EFieldAccess (EVar "asked") "oaOwned") (EVar "None") (EApp (EApp (EApp (EVar "savedObserved") (EFieldAccess (EVar "ask") "saStore")) (EFieldAccess (EVar "ask") "saPrelude")) (EVar "asked"))))) (EApp (EVar "askOf") (EVar "m")))))) (arm PWild () (EVar "None"))))) (EVar "first"))) (DoLet false false (PVar "saved") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "filterMap") (ELam ((PTuple PWild (PVar "mid") (PVar "digest"))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EVar "mid") (EVar "d")))) (EVar "digest")))) (EVar "digests"))) (EVar "omEmpty"))) (DoLet false false (PVar "undigested") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "path") PWild (PVar "digest"))) (EIf (EApp (EVar "isNone") (EVar "digest")) (EApp (EVar "Some") (EVar "path")) (EVar "None")))) (EVar "digests"))) (EVar "omEmpty"))) (DoLet false false (PVar "second") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "undigested")) (ELit (LInt 0))) (EVar "first") (EApp (EApp (EVar "again") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "undigested"))))) (EVar "first")))) (DoLet false true (PVar "inPartIds") (ELam ((PVar "loaded")) (EBlock (DoLet false false (PVar "part") (EApp (EVar "inPart") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "loaded")))))) (DoLet false false (PVar "program") (EApp (EApp (EVar "frontProgramOf") (EVar "second")) (EApp (EVar "inPartIds") (EVar "second")))) (DoLet false false (PVar "pending") (EMatch (EVar "program") (arm (PCon "FrontGraph" (PVar "loaded") (PVar "pairs")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedCheckStore") (EFieldAccess (EVar "ask") "saStore")) (EFieldAccess (EVar "ask") "saPrelude")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EVar "named")) (EVar "saved")) (EFieldAccess (EVar "ask") "saTrusted")) (EVar "loaded")) (EVar "pairs")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (ELam ((PVar "seeded")) (EFieldAccess (EVar "seeded") "cpBodies"))) (EVar "pending"))) (DoLet false false (PVar "headed") (EApp (EApp (EApp (EVar "headedAmong") (EVar "inputs")) (ELam ((PVar "mid")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "bodies")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned"))))))) (EVar "second"))) (DoLet false false (PVar "part") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "unserved") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (EApp (EVar "Some") (EVar "path")) (EVar "None")))) (EApp (EVar "initList") (EVar "second"))) (EMatch (EApp (EVar "last") (EVar "second")) (arm (PCon "Some" (PTuple PWild (PVar "path") PWild)) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")))) (EListLit (EVar "path"))) (arm PWild () (EListLit))))) (EVar "omEmpty"))) (DoLet false false (PVar "third") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "unserved")) (ELit (LInt 0))) (EVar "second") (EApp (EApp (EVar "again") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "unserved"))))) (EVar "second")))) (DoLet false false (PVar "read") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "cut") (EApp (EApp (EVar "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EApp (EVar "initList") (EVar "third")))) (DoLet false false (PVar "loaded") (EApp (EApp (EApp (EVar "headsBefore") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (ELam ((PVar "path")) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EVar "third"))) (DoLet false false (PVar "asks") (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))))) (EApp (EVar "askOf") (EVar "m"))) (arm PWild () (EVar "None"))))) (EApp (EVar "initList") (EVar "third")))) (DoExpr (ERecordCreate "CheckPlan" ((fa "ckLoaded" (EVar "loaded")) (fa "ckProgram" (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EVar "unserved")) (ELit (LInt 0))) (EApp (EVar "isEmpty") (EVar "cut"))) (EVar "program") (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EBinOp "++" (EApp (EVar "inPartIds") (EVar "loaded")) (EVar "cut"))))) (fa "ckServed" (EFieldAccess (EVar "ask") "saLibraries")) (fa "ckStored" (ERecordCreate "StoredModules" ((fa "smRows" (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (ELam ((PVar "seeded")) (EFieldAccess (EVar "seeded") "cpCarried"))) (EVar "pending"))) (fa "smHeaded" (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named"))))) (EApp (EVar "omKeys") (EVar "headed"))))))) (fa "ckPending" (EVar "pending")) (fa "ckKeep" (ELam ((PVar "seeded") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "persistBodies") (EVar "seeded")) (EFieldAccess (EVar "ask") "saPrelude")) (EVar "rows")) (EVar "asks")))))))))
(DTypeSig false "checkedRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))))))
(DFunDef false "checkedRows" ((PVar "mods") (PVar "buckets")) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "omFromPairs") (EVar "buckets")) (EVar "omEmpty"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "file") PWild)) (ETuple (EVar "mid") (EVar "file")))) (EVar "mods"))) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "mid") (PVar "errs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files"))) (ELam ((PVar "file")) (ELet false (PVar "diags") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "file")) (EVar "byFile"))) (ELet false (PVar "carried") (EApp (EVar "rawPassRows") (EVar "diags")) (ELet false (PVar "said") (EApp (EApp (EVar "filter") (EVar "diagIsError")) (EVar "diags")) (EIf (EBinOp "==" (EVar "said") (EApp (EApp (EVar "errorsOfRows") (EVar "carried")) (EVar "errs"))) (EApp (EVar "Some") (ERecordCreate "Found" ((fa "fdClean" (EApp (EVar "isEmpty") (EVar "said"))) (fa "fdRows" (EVar "carried"))))) (EVar "None")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "ChainSteps" true) (mem "CheckDump" false) (mem "Diag" false) (mem "FrontInput" true) (mem "FrontOutput" true) (mem "FrontPolicy" true) (mem "FrontProgram" true) (mem "StoredModules" true) (mem "checkFrontDrive" false) (mem "checkFrontDriveWith" false) (mem "diagIsError" false) (mem "errorsOfRows" false) (mem "frontEnd" false) (mem "frontProgramOf" false) (mem "noStoredModules" false) (mem "rawPassRows" false))))
(DUse false (UseGroup ("driver" "stdlib_exports") ((mem "stdlibExportsReader" false))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PartLoad" true) (mem "PreludeInputs" false) (mem "headedAmong" false) (mem "headsBefore" false) (mem "partialPaths" false) (mem "servedFromHeads" false) (mem "servedHeadsUnlessProfile" false))))
(DUse false (UseGroup ("driver" "loader") ((mem "loadedSourceDigest" false) (mem "loadedSourceOf" false))))
(DUse false (UseGroup ("driver" "module_store") ((mem "CheckPending" true) (mem "Found" true) (mem "ModuleStore" false) (mem "ObservedAsk" true) (mem "keepHeads" false) (mem "persistBodies" false) (mem "persistChecked" false) (mem "savedObserved" false) (mem "seedCheckStore" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" false))))
(DUse false (UseGroup ("frontend" "resolve_trust") ((mem "TrustClasses" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "util") ((mem "dedup" false) (mem "initList" false))))
(DUse false (UseGroup ("types" "publish") ((mem "TcDiag" false))))
(DUse false (UseGroup ("types" "serve_policy") ((mem "ServedLibraries" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveInputs" true))))
(DTypeSig true "planFront" (TyFun (TyCon "PlannedCheck") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "FrontOutput") (TyCon "CheckDump")))))))))
(DFunDef false "planFront" ((PVar "checked") (PVar "allowInternal") (PVar "roots") (PVar "prelude") (PVar "target")) (EBlock (DoLet false false (PVar "plan") (EFieldAccess (EVar "checked") "pcPlan")) (DoLet false false (PVar "drive") (EMatch (EFieldAccess (EVar "plan") "ckPending") (arm (PCon "Some" (PVar "seeded")) () (EApp (EApp (EApp (EVar "checkFrontDriveWith") (EApp (EApp (EApp (EVar "StoreSteps") (EFieldAccess (EVar "seeded") "cpSeeded")) (EFieldAccess (EVar "seeded") "cpContent")) (EFieldAccess (EVar "seeded") "cpExpected"))) (EVar "target")) (EVar "roots"))) (arm (PCon "None") () (EApp (EApp (EVar "checkFrontDrive") (EVar "target")) (EVar "roots"))))) (DoLet false false (PVar "front") (EApp (EApp (EApp (EVar "frontEnd") (EApp (EVar "stdlibExportsReader") (EVar "roots"))) (EVar "drive")) (ERecordCreate "FrontInput" ((fa "fiInputs" (EFieldAccess (EVar "checked") "pcInputs")) (fa "fiAllowInternal" (EVar "allowInternal")) (fa "fiTrusted" (EFieldAccess (EVar "checked") "pcTrusted")) (fa "fiClasses" (EFieldAccess (EVar "checked") "pcClasses")) (fa "fiRuntimeSrc" (EFieldAccess (EVar "prelude") "pnRuntimeSrc")) (fa "fiCoreSrc" (EFieldAccess (EVar "prelude") "pnCoreSrc")) (fa "fiPolicy" (EApp (EApp (EVar "CheckServedLibraries") (EFieldAccess (EVar "plan") "ckServed")) (EFieldAccess (EVar "plan") "ckStored"))) (fa "fiProgram" (EFieldAccess (EVar "plan") "ckProgram")))))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "ckPending") (arm (PCon "Some" (PVar "seeded")) () (EBlock (DoLet false false (PVar "rows") (EApp (EApp (EVar "checkedRows") (EFieldAccess (EVar "plan") "ckLoaded")) (EFieldAccess (EVar "front") "foDiags"))) (DoExpr (EApp (EApp (EVar "persistChecked") (EVar "seeded")) (EVar "rows"))) (DoExpr (EApp (EApp (EFieldAccess (EVar "plan") "ckKeep") (EVar "seeded")) (EVar "rows"))))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (EVar "front"))))
(DData Public "PlannedCheck" () ((variant "PlannedCheck" (ConNamed (field "pcPlan" (TyCon "CheckPlan")) (field "pcInputs" (TyCon "DriveInputs")) (field "pcTrusted" (TyApp (TyCon "List") (TyCon "String"))) (field "pcClasses" (TyCon "TrustClasses"))))) ())
(DData Public "CheckPlan" () ((variant "CheckPlan" (ConNamed (field "ckLoaded" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "ckProgram" (TyCon "FrontProgram")) (field "ckServed" (TyCon "ServedLibraries")) (field "ckStored" (TyCon "StoredModules")) (field "ckPending" (TyApp (TyCon "Option") (TyCon "CheckPending"))) (field "ckKeep" (TyFun (TyCon "CheckPending") (TyFun (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))) (TyEffect ("IO") None (TyCon "Unit")))))))) ())
(DTypeSig true "librariesPlan" (TyFun (TyCon "DriveInputs") (TyFun (TyCon "ServedLibraries") (TyFun (TyCon "PartLoad") (TyFun (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPlan"))))))))
(DFunDef false "librariesPlan" ((PVar "inputs") (PVar "served") (PVar "parts") (PVar "again") (PVar "first")) (EBlock (DoLet false true (PVar "asServed") (ELam ((PVar "whole")) (EApp (EApp (EVar "optionOr") (EVar "whole")) (EApp (EApp (EApp (EVar "servedHeadsUnlessProfile") (EVar "inputs")) (EVar "served")) (EVar "whole"))))) (DoLet false false (PVar "asHeads") (EApp (EVar "partialPaths") (EVar "parts"))) (DoLet false false (PVar "loaded") (EMatch (EApp (EApp (EApp (EApp (EVar "servedFromHeads") (EVar "inputs")) (EVar "served")) (EVar "asHeads")) (EVar "first")) (arm (PCon "Some" (PVar "heads")) () (EVar "heads")) (arm (PCon "None") ((GBool (EApp (EMethodRef "isEmpty") (EVar "asHeads")))) (EApp (EVar "asServed") (EVar "first"))) (arm (PCon "None") () (EApp (EVar "asServed") (EApp (EApp (EVar "again") (ELam (PWild) (EVar "False"))) (EVar "first")))))) (DoExpr (ERecordCreate "CheckPlan" ((fa "ckLoaded" (EVar "loaded")) (fa "ckProgram" (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EListLit))) (fa "ckServed" (EVar "served")) (fa "ckStored" (EVar "noStoredModules")) (fa "ckPending" (EVar "None")) (fa "ckKeep" (ELam (PWild PWild) (ELit LUnit))))))))
(DData Public "StoreAsk" () ((variant "StoreAsk" (ConNamed (field "saStore" (TyCon "ModuleStore")) (field "saPrelude" (TyCon "PreludeInputs")) (field "saInputs" (TyCon "DriveInputs")) (field "saLibraries" (TyCon "ServedLibraries")) (field "saNamed" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "saTrusted" (TyFun (TyCon "String") (TyCon "Bool"))) (field "saParts" (TyCon "PartLoad")) (field "saMissed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))) ())
(DTypeSig true "storePlan" (TyFun (TyCon "StoreAsk") (TyFun (TyFun (TyFun (TyCon "String") (TyCon "Bool")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO") None (TyCon "CheckPlan"))))))
(DFunDef false "storePlan" ((PVar "ask") (PVar "again") (PVar "first")) (EBlock (DoLet false false (PVar "inputs") (EFieldAccess (EVar "ask") "saInputs")) (DoLet false false (PVar "named") (EFieldAccess (EVar "ask") "saNamed")) (DoLet false false (PVar "loadedIds") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") PWild PWild)) (EVar "mid"))) (EVar "first"))) (EVar "omEmpty"))) (DoLet false true (PVar "askOf") (ELam ((PTuple (PVar "mid") (PVar "path") (PVar "decls"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "src")) (ERecordCreate "ObservedAsk" ((fa "oaModule" (EVar "mid")) (fa "oaSource" (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src"))) (fa "oaImports" (EApp (EVar "dedup") (EApp (EVar "useModuleIds") (EVar "decls")))) (fa "oaOwned" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned"))) (fa "oaSibling" (EApp (EApp (EVar "omHasKey") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString "_test")))) (EVar "loadedIds"))) (fa "oaTrusted" (EApp (EFieldAccess (EVar "ask") "saTrusted") (EVar "mid"))))))) (EApp (EVar "loadedSourceOf") (EVar "path"))))) (DoLet false true (PVar "inPart") (ELam (PWild) (EApp (EApp (EVar "omFromNames") (EApp (EVar "partialPaths") (EFieldAccess (EVar "ask") "saParts"))) (EVar "omEmpty")))) (DoExpr (EApp (EApp (EVar "keepHeads") (EFieldAccess (EVar "ask") "saStore")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EUnOp "!" (EFieldAccess (EVar "ask") "saMissed"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))))) (EMatch (ETuple (EApp (EVar "loadedSourceOf") (EVar "path")) (EApp (EApp (EVar "omLookup") (EVar "path")) (EUnOp "!" (EFieldAccess (EFieldAccess (EVar "ask") "saParts") "plWhole")))) (arm (PTuple (PCon "Some" (PVar "src")) (PCon "Some" (PTuple PWild (PVar "decls")))) () (EListLit (ETuple (EApp (EApp (EVar "loadedSourceDigest") (EVar "path")) (EVar "src")) (EVar "decls")))) (arm PWild () (EListLit)))) (arm PWild () (EListLit))))) (EApp (EVar "initList") (EVar "first"))))) (DoLet false false (PVar "stored") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "digests") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "stored")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))))) (EApp (EVar "Some") (ETuple (EVar "path") (EVar "mid") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "asked")) (EIf (EFieldAccess (EVar "asked") "oaOwned") (EVar "None") (EApp (EApp (EApp (EVar "savedObserved") (EFieldAccess (EVar "ask") "saStore")) (EFieldAccess (EVar "ask") "saPrelude")) (EVar "asked"))))) (EApp (EVar "askOf") (EVar "m")))))) (arm PWild () (EVar "None"))))) (EVar "first"))) (DoLet false false (PVar "saved") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple PWild (PVar "mid") (PVar "digest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EVar "mid") (EVar "d")))) (EVar "digest")))) (EVar "digests"))) (EVar "omEmpty"))) (DoLet false false (PVar "undigested") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "path") PWild (PVar "digest"))) (EIf (EApp (EVar "isNone") (EVar "digest")) (EApp (EVar "Some") (EVar "path")) (EVar "None")))) (EVar "digests"))) (EVar "omEmpty"))) (DoLet false false (PVar "second") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "undigested")) (ELit (LInt 0))) (EVar "first") (EApp (EApp (EVar "again") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "undigested"))))) (EVar "first")))) (DoLet false true (PVar "inPartIds") (ELam ((PVar "loaded")) (EBlock (DoLet false false (PVar "part") (EApp (EVar "inPart") (ELit LUnit))) (DoExpr (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EVar "loaded")))))) (DoLet false false (PVar "program") (EApp (EApp (EVar "frontProgramOf") (EVar "second")) (EApp (EVar "inPartIds") (EVar "second")))) (DoLet false false (PVar "pending") (EMatch (EVar "program") (arm (PCon "FrontGraph" (PVar "loaded") (PVar "pairs")) () (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "seedCheckStore") (EFieldAccess (EVar "ask") "saStore")) (EFieldAccess (EVar "ask") "saPrelude")) (EFieldAccess (EVar "inputs") "diStdlibOwned")) (EVar "named")) (EVar "saved")) (EFieldAccess (EVar "ask") "saTrusted")) (EVar "loaded")) (EVar "pairs")))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "bodies") (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (ELam ((PVar "seeded")) (EFieldAccess (EVar "seeded") "cpBodies"))) (EVar "pending"))) (DoLet false false (PVar "headed") (EApp (EApp (EApp (EVar "headedAmong") (EVar "inputs")) (ELam ((PVar "mid")) (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")) (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "bodies")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned"))))))) (EVar "second"))) (DoLet false false (PVar "part") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "unserved") (EApp (EApp (EVar "omFromNames") (EBinOp "++" (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (EApp (EVar "Some") (EVar "path")) (EVar "None")))) (EApp (EVar "initList") (EVar "second"))) (EMatch (EApp (EVar "last") (EVar "second")) (arm (PCon "Some" (PTuple PWild (PVar "path") PWild)) ((GBool (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "part")))) (EListLit (EVar "path"))) (arm PWild () (EListLit))))) (EVar "omEmpty"))) (DoLet false false (PVar "third") (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "unserved")) (ELit (LInt 0))) (EVar "second") (EApp (EApp (EVar "again") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "unserved"))))) (EVar "second")))) (DoLet false false (PVar "read") (EApp (EVar "inPart") (ELit LUnit))) (DoLet false false (PVar "cut") (EApp (EApp (EMethodRef "filterMap") (ELam ((PTuple (PVar "mid") (PVar "path") PWild)) (EIf (EBinOp "&&" (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EApp (EVar "Some") (EVar "mid")) (EVar "None")))) (EApp (EVar "initList") (EVar "third")))) (DoLet false false (PVar "loaded") (EApp (EApp (EApp (EVar "headsBefore") (ELam ((PVar "mid")) (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "headed")))) (ELam ((PVar "path")) (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read")))) (EVar "third"))) (DoLet false false (PVar "asks") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EMatch (EVar "m") (arm (PTuple (PVar "mid") (PVar "path") PWild) ((GBool (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "path")) (EVar "read"))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named")))) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EFieldAccess (EVar "inputs") "diStdlibOwned")))))) (EApp (EVar "askOf") (EVar "m"))) (arm PWild () (EVar "None"))))) (EApp (EVar "initList") (EVar "third")))) (DoExpr (ERecordCreate "CheckPlan" ((fa "ckLoaded" (EVar "loaded")) (fa "ckProgram" (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "omSize") (EVar "unserved")) (ELit (LInt 0))) (EApp (EMethodRef "isEmpty") (EVar "cut"))) (EVar "program") (EApp (EApp (EVar "frontProgramOf") (EVar "loaded")) (EBinOp "++" (EApp (EVar "inPartIds") (EVar "loaded")) (EVar "cut"))))) (fa "ckServed" (EFieldAccess (EVar "ask") "saLibraries")) (fa "ckStored" (ERecordCreate "StoredModules" ((fa "smRows" (EApp (EApp (EApp (EVar "option") (EVar "omEmpty")) (ELam ((PVar "seeded")) (EFieldAccess (EVar "seeded") "cpCarried"))) (EVar "pending"))) (fa "smHeaded" (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "named"))))) (EApp (EVar "omKeys") (EVar "headed"))))))) (fa "ckPending" (EVar "pending")) (fa "ckKeep" (ELam ((PVar "seeded") (PVar "rows")) (EApp (EApp (EApp (EApp (EVar "persistBodies") (EVar "seeded")) (EFieldAccess (EVar "ask") "saPrelude")) (EVar "rows")) (EVar "asks")))))))))
(DTypeSig false "checkedRows" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "TcDiag")) (TyApp (TyCon "Option") (TyCon "Found")))))))
(DFunDef false "checkedRows" ((PVar "mods") (PVar "buckets")) (EBlock (DoLet false false (PVar "byFile") (EApp (EApp (EVar "omFromPairs") (EVar "buckets")) (EVar "omEmpty"))) (DoLet false false (PVar "files") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "file") PWild)) (ETuple (EVar "mid") (EVar "file")))) (EVar "mods"))) (EVar "omEmpty"))) (DoExpr (ELam ((PVar "mid") (PVar "errs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "files"))) (ELam ((PVar "file")) (ELet false (PVar "diags") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EVar "file")) (EVar "byFile"))) (ELet false (PVar "carried") (EApp (EVar "rawPassRows") (EVar "diags")) (ELet false (PVar "said") (EApp (EApp (EMethodRef "filter") (EVar "diagIsError")) (EVar "diags")) (EIf (EBinOp "==" (EVar "said") (EApp (EApp (EVar "errorsOfRows") (EVar "carried")) (EVar "errs"))) (EApp (EVar "Some") (ERecordCreate "Found" ((fa "fdClean" (EApp (EMethodRef "isEmpty") (EVar "said"))) (fa "fdRows" (EVar "carried"))))) (EVar "None")))))))))))
