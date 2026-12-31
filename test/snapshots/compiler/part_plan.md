# META
source_lines=272
stages=DESUGAR,MARK
# SOURCE
-- Whether a run can emit a program from its record and the few units whose source
-- changed (`PartPlan`), and why not when it cannot.
--
-- A run of the modules a record names (`tools.program_record`), of which a few have
-- another source, need not see the program to know what it would emit.  When each of
-- those few still declares what it did but for the signatures and the constructors that
-- stand alone (its surface, `surfaceDigest`), the run lowers them against the record
-- (`tools.part_emit`), each from a front end run over that module's import closure alone.

import driver.load_records.{LoadedDecls(..), idAndDecls}
import frontend.observed_decls.{broughtNames}
import ir.core_pass.{PassConfig}
import list.{range, zip}
import support.ordmap.{
  OrdMap,
  omEmpty,
  omFromNames,
  omHasKey,
  omInsert,
  omLookup,
}
import support.util.{joinNl}
import types.interface_frame.{sha256Hex}

import tools.emit_again.{headsEnv}
import tools.program_record.{
  UnitRecord(..), ProgramRecord(..), recordFiles, lastPath, recordAt,
  baseRecord, surfaceDigest, importsDigest, seesDigest, someOf
}
import tools.unit_bodies.{declaresInterface}
import tools.unit_run.{importClosures, KeyConfig(..), configOf, isRoundTrip}
import tools.unit_store.{UnitStore(..), unitStoreOfEnv, fileLines, storedFiles}

-- What a run can emit from the record of an earlier emission of its modules:
-- the store, the record, the entry's recorded IR, the configuration the record
-- is filed under and the units whose source is not the recorded one.
public export data PartPlan = PartPlan {
  ppStore : UnitStore,
  ppRecord : ProgramRecord,
  ppEntryText : String,
  ppKeyConfig : KeyConfig,
  ppSource : String,
  ppChanged : List String,
  -- When a changed module imports other modules than recorded, each changed
  -- module with its `importsDigest` and `seesDigest` now: one that imports
  -- what it did may see other modules through one that does not.
  ppLinks : List (String, String, String),
  -- The modules each module of the program sees (`importClosures`), worked
  -- out when a unit tells something otherwise and its readers are looked for.
  ppSees : Unit -> OrdMap (OrdMap Unit),
}

-- Whether no unit of the program of [plan] changed since its record.
export
nothingChanged : PartPlan -> Bool
nothingChanged plan = isEmpty plan.ppChanged

-- The most changed units a part may hold.  Each one's front end runs over its
-- import closure, and past a few the closures together are most of the program.
partLimit : Int
partLimit = 6

-- The modules of [mods] an attempt on [plan] need not hold the bodies of: it
-- lowers the changed units alone, so every other module but one that declares
-- an interface (`declaresInterface`).  None under `MEDAKA_UNIT_HEADS=0`.
export
partWithout : PartPlan -> List LoadedDecls -> <IO> OrdMap Unit
partWithout plan mods =
  if getEnv headsEnv == Some "0" then
    omEmpty
  else
    let lowered = omFromNames plan.ppChanged omEmpty
    omFromNames
      (filterMap
        (m =>
          if omHasKey m.modId lowered || any declaresInterface m.decls then
            None
          else
            Some m.modId)
        mods)
      omEmpty

-- Say that the program is emitted whole though a record of it is in the
-- store, and [why].
export
wholeSaid : String -> <IO> Unit
wholeSaid why = ePutStrLn "units: the whole program is emitted: \{why}"

-- The plan for the modules [mods] the loader handed over, entry last, under
-- [config] and the prelude texts [prelude], for the entry path [srcName] and
-- the trap-site [files] an emission of them is given: none unless the store
-- holds a record of these modules whose entry and prelude are the ones loaded,
-- the entry's IR beside it and every recorded unit whose source did not
-- change.  `MEDAKA_UNIT_PART=0` turns the shortcut off.
export
partPlanOf : PassConfig ->
  Option (String, String) ->
  String ->
  List (String, String) ->
  List LoadedDecls ->
  <IO> Option PartPlan
partPlanOf config prelude srcName files mods =
  if getEnv "MEDAKA_EMIT_UNITS" /= Some "1"
    || getEnv "MEDAKA_UNIT_PART" == Some "0"
    || isRoundTrip () then
    None
  else do
    store <- unitStoreOfEnv prelude mods
    planIn store (configOf config) srcName files mods

-- `partPlanOf` over the store [store], for the configuration text [keyConfig].
planIn : UnitStore ->
  KeyConfig ->
  String ->
  List (String, String) ->
  List LoadedDecls ->
  <IO> Option PartPlan
planIn store keyConfig srcName files mods =
  let mids = "core" :: map (m => m.modId) mods
  let found =
    match recordAt (recordFiles store keyConfig srcName files mids) files
      Some own => Some own
      None => baseRecord store keyConfig files mids
  match found
    Some (record, entryText) =>
      planAgainst store keyConfig srcName mods mids record entryText
    None =>
      match readFile (lastPath store keyConfig srcName)
        Ok text => wholeSaid (otherModules (fileLines text) mids)
        Err _ => ()
      None

-- How the modules [now] differ from [last], those of the last emission of the
-- same entry, when no record is of them.
otherModules : List String -> List String -> String
otherModules last now =
  let before = omFromNames last omEmpty
  let after = omFromNames now omEmpty
  let new = filter (mid => not (omHasKey mid before)) now
  let gone = filter (mid => not (omHasKey mid after)) last
  if isEmpty new && isEmpty gone then
    if last == now then
      "the record of the last emission cannot be read, or is of other files"
    else
      "its modules are not in the order of the last emission"
  else
    "its modules are not those of the last emission; new: \{someOf new}; gone: \{someOf gone}"

planAgainst : UnitStore ->
  KeyConfig ->
  String ->
  List LoadedDecls ->
  List String ->
  ProgramRecord ->
  String ->
  <IO> Option PartPlan
planAgainst store keyConfig srcName mods mids record entryText =
  let recorded = map (u => (u : UnitRecord).recMid) record.prUnits
  let changed =
    filterMap
      ((u : UnitRecord) =>
        if omLookup u.recMid store.storeSources == Some u.recSource then
          None
        else
          Some u.recMid)
      record.prUnits
  let kept =
    filter ((u : UnitRecord) => not (any (== u.recMid) changed)) record.prUnits
  let among = omFromNames mids omEmpty
  let brought = broughtNames (map idAndDecls mods)
  let sameSurface =
    (u : UnitRecord) =>
      not (any (== u.recMid) changed)
        || any
          (m =>
            m.modId == u.recMid
              && surfaceDigest brought among m.modId m.decls == u.recSurface)
          mods
  let written = fold (acc m => omInsert m.modId m.decls acc) omEmpty mods
  let relinked =
    filter
      ((u : UnitRecord) =>
        any (== u.recMid) changed
          && map importsDigest (omLookup u.recMid written) /= Some u.recImports)
      record.prUnits
  -- A module that imports another module than it did is seen by units that
  -- may now see that module too, and each such unit's key holds the modules
  -- it sees.
  let closures =
    if isEmpty relinked then
      omEmpty
    else
      importClosures record.prEntry (map idAndDecls mods)
  let seeingMore =
    if isEmpty relinked then
      []
    else
      filterMap
        ((u : UnitRecord) =>
          if any (== u.recMid) changed
            || seesDigest closures u.recMid == u.recSees then
            None
          else
            Some u.recMid)
        record.prUnits
  let unmet =
    if recorded ++ [record.prEntry] /= mids then
      Some "its modules are not those of the last emission"
    else if omLookup record.prEntry store.storeSources
      /= Some record.prEntrySource then
      Some "the entry \{record.prEntry} changed"
    else if any (== "core") changed then
      Some "the prelude changed"
    else if length changed > partLimit then
      Some
        "\{debug (length changed)} modules changed, and a part starts from at most \{debug partLimit}"
    else if not (all sameSurface record.prUnits) then
      Some
        "\{someOf (map (u => (u : UnitRecord).recMid) (filter (u => not (sameSurface u)) record.prUnits))} changed in more than function bodies, signatures and constructors"
    else if not (isEmpty seeingMore) then
      Some
        "\{someOf (map (u => (u : UnitRecord).recMid) relinked)} imports other modules, and \{someOf seeingMore} see other modules for it"
    else if sha256Hex entryText /= record.prEntryIr
      || not
        (all
          ((u : UnitRecord) =>
            let (ll, _, _, _) = storedFiles store u.recKey
            fileExists ll)
          kept) then
      Some "the store no longer holds every unit of the last emission"
    else
      None
  match unmet
    Some why =>
      wholeSaid why
      None
    None => Some PartPlan {
      ppStore = store,
      ppRecord = record,
      ppEntryText = entryText,
      ppKeyConfig = keyConfig,
      ppSource = srcName,
      ppChanged = changed,
      ppLinks =
        if isEmpty relinked then
          []
        else
          filterMap
            ((u : UnitRecord) =>
              if any (== u.recMid) changed then
                Some (
                  u.recMid,
                  importsDigest (optionOr [] (omLookup u.recMid written)),
                  seesDigest closures u.recMid,
                )
              else
                None)
            record.prUnits,
      ppSees = _ => importClosures record.prEntry (map idAndDecls mods),
    }

-- The text of an entry whose import closure is that of the units of [plan]
-- that changed, and which does nothing: the program `emitPart` is handed is
-- loaded from it.
export
partEntryText : PartPlan -> String
partEntryText plan =
  joinNl
      (map
        ((n, mid) => "import \{mid} as Part\{debug n}")
        (zip (range 0 (length plan.ppChanged)) plan.ppChanged))
    ++ "\n\nmain = ()\n"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "broughtNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "headsEnv" false))))
(DUse false (UseGroup ("tools" "program_record") ((mem "UnitRecord" true) (mem "ProgramRecord" true) (mem "recordFiles" false) (mem "lastPath" false) (mem "recordAt" false) (mem "baseRecord" false) (mem "surfaceDigest" false) (mem "importsDigest" false) (mem "seesDigest" false) (mem "someOf" false))))
(DUse false (UseGroup ("tools" "unit_bodies") ((mem "declaresInterface" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "KeyConfig" true) (mem "configOf" false) (mem "isRoundTrip" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true) (mem "unitStoreOfEnv" false) (mem "fileLines" false) (mem "storedFiles" false))))
(DData Public "PartPlan" () ((variant "PartPlan" (ConNamed (field "ppStore" (TyCon "UnitStore")) (field "ppRecord" (TyCon "ProgramRecord")) (field "ppEntryText" (TyCon "String")) (field "ppKeyConfig" (TyCon "KeyConfig")) (field "ppSource" (TyCon "String")) (field "ppChanged" (TyApp (TyCon "List") (TyCon "String"))) (field "ppLinks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))) (field "ppSees" (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))) ())
(DTypeSig true "nothingChanged" (TyFun (TyCon "PartPlan") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "plan")) (EApp (EVar "isEmpty") (EFieldAccess (EVar "plan") "ppChanged")))
(DTypeSig false "partLimit" (TyCon "Int"))
(DFunDef false "partLimit" () (ELit (LInt 6)))
(DTypeSig true "partWithout" (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "partWithout" ((PVar "plan") (PVar "mods")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (EVar "headsEnv")) (EApp (EVar "Some") (ELit (LString "0")))) (EVar "omEmpty") (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "plan") "ppChanged")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "filterMap") (ELam ((PVar "m")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "lowered")) (EApp (EApp (EVar "any") (EVar "declaresInterface")) (EFieldAccess (EVar "m") "decls"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "m") "modId"))))) (EVar "mods"))) (EVar "omEmpty"))))))
(DTypeSig true "wholeSaid" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "wholeSaid" ((PVar "why")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "units: the whole program is emitted: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))
(DTypeSig true "partPlanOf" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))
(DFunDef false "partPlanOf" ((PVar "config") (PVar "prelude") (PVar "srcName") (PVar "files") (PVar "mods")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_PART"))) (EApp (EVar "Some") (ELit (LString "0"))))) (EApp (EVar "isRoundTrip") (ELit LUnit))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods"))) (ELam ((PVar "store")) (EApp (EApp (EApp (EApp (EApp (EVar "planIn") (EVar "store")) (EApp (EVar "configOf") (EVar "config"))) (EVar "srcName")) (EVar "files")) (EVar "mods"))))))
(DTypeSig false "planIn" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))
(DFunDef false "planIn" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "files") (PVar "mods")) (EBlock (DoLet false false (PVar "mids") (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "modId"))) (EVar "mods")))) (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "recordAt") (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "files")) (EVar "mids"))) (EVar "files")) (arm (PCon "Some" (PVar "own")) () (EApp (EVar "Some") (EVar "own"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "baseRecord") (EVar "store")) (EVar "keyConfig")) (EVar "files")) (EVar "mids"))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "record") (PVar "entryText"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "planAgainst") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "mods")) (EVar "mids")) (EVar "record")) (EVar "entryText"))) (arm (PCon "None") () (EBlock (DoExpr (EMatch (EApp (EVar "readFile") (EApp (EApp (EApp (EVar "lastPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "wholeSaid") (EApp (EApp (EVar "otherModules") (EApp (EVar "fileLines") (EVar "text"))) (EVar "mids")))) (arm (PCon "Err" PWild) () (ELit LUnit)))) (DoExpr (EVar "None"))))))))
(DTypeSig false "otherModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "otherModules" ((PVar "last") (PVar "now")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "omFromNames") (EVar "last")) (EVar "omEmpty"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromNames") (EVar "now")) (EVar "omEmpty"))) (DoLet false false (PVar "new") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "before"))))) (EVar "now"))) (DoLet false false (PVar "gone") (EApp (EApp (EVar "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "after"))))) (EVar "last"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "new")) (EApp (EVar "isEmpty") (EVar "gone"))) (EIf (EBinOp "==" (EVar "last") (EVar "now")) (ELit (LString "the record of the last emission cannot be read, or is of other files")) (ELit (LString "its modules are not in the order of the last emission"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "its modules are not those of the last emission; new: ")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "new")))) (ELit (LString "; gone: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "gone")))) (ELit (LString "")))))))
(DTypeSig false "planAgainst" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))))
(DFunDef false "planAgainst" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "mods") (PVar "mids") (PVar "record") (PVar "entryText")) (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "changed") (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recSource"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromNames") (EVar "mids")) (EVar "omEmpty"))) (DoLet false false (PVar "brought") (EApp (EVar "broughtNames") (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods")))) (DoLet false false (PVar "sameSurface") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed"))) (EApp (EApp (EVar "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "modId") (EFieldAccess (EVar "u") "recMid")) (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "surfaceDigest") (EVar "brought")) (EVar "among")) (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "decls")) (EFieldAccess (EVar "u") "recSurface"))))) (EVar "mods")))))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "decls")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods"))) (DoLet false false (PVar "relinked") (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "&&" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EBinOp "/=" (EApp (EApp (EVar "map") (EVar "importsDigest")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "written"))) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recImports"))))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "closures") (EIf (EApp (EVar "isEmpty") (EVar "relinked")) (EVar "omEmpty") (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "record") "prEntry")) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods"))))) (DoLet false false (PVar "seeingMore") (EIf (EApp (EVar "isEmpty") (EVar "relinked")) (EListLit) (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EBinOp "||" (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EBinOp "==" (EApp (EApp (EVar "seesDigest") (EVar "closures")) (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recSees"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))) (EFieldAccess (EVar "record") "prUnits")))) (DoLet false false (PVar "unmet") (EIf (EBinOp "/=" (EBinOp "++" (EVar "recorded") (EListLit (EFieldAccess (EVar "record") "prEntry"))) (EVar "mids")) (EApp (EVar "Some") (ELit (LString "its modules are not those of the last emission"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "record") "prEntry")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "record") "prEntrySource"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the entry ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "record") "prEntry"))) (ELit (LString " changed")))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "core"))))) (EVar "changed")) (EApp (EVar "Some") (ELit (LString "the prelude changed"))) (EIf (EBinOp ">" (EApp (EVar "length") (EVar "changed")) (EVar "partLimit")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "length") (EVar "changed"))))) (ELit (LString " modules changed, and a part starts from at most "))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "partLimit")))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EVar "all") (EVar "sameSurface")) (EFieldAccess (EVar "record") "prUnits"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EApp (EApp (EVar "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "sameSurface") (EVar "u"))))) (EFieldAccess (EVar "record") "prUnits")))))) (ELit (LString " changed in more than function bodies, signatures and constructors")))) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "seeingMore"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EApp (EVar "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EVar "relinked"))))) (ELit (LString " imports other modules, and "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "seeingMore")))) (ELit (LString " see other modules for it")))) (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "sha256Hex") (EVar "entryText")) (EFieldAccess (EVar "record") "prEntryIr")) (EApp (EVar "not") (EApp (EApp (EVar "all") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (DoExpr (EApp (EVar "fileExists") (EVar "ll"))))))) (EVar "kept")))) (EApp (EVar "Some") (ELit (LString "the store no longer holds every unit of the last emission"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "unmet") (arm (PCon "Some" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "wholeSaid") (EVar "why"))) (DoExpr (EVar "None")))) (arm (PCon "None") () (EApp (EVar "Some") (ERecordCreate "PartPlan" ((fa "ppStore" (EVar "store")) (fa "ppRecord" (EVar "record")) (fa "ppEntryText" (EVar "entryText")) (fa "ppKeyConfig" (EVar "keyConfig")) (fa "ppSource" (EVar "srcName")) (fa "ppChanged" (EVar "changed")) (fa "ppLinks" (EIf (EApp (EVar "isEmpty") (EVar "relinked")) (EListLit) (EApp (EApp (EVar "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "u") "recMid") (EApp (EVar "importsDigest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "written")))) (EApp (EApp (EVar "seesDigest") (EVar "closures")) (EFieldAccess (EVar "u") "recMid")))) (EVar "None"))))) (EFieldAccess (EVar "record") "prUnits")))) (fa "ppSees" (ELam (PWild) (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "record") "prEntry")) (EApp (EApp (EVar "map") (EVar "idAndDecls")) (EVar "mods")))))))))))))
(DTypeSig true "partEntryText" (TyFun (TyCon "PartPlan") (TyCon "String")))
(DFunDef false "partEntryText" ((PVar "plan")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "n") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " as Part"))) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "n")))) (ELit (LString ""))))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EVar "length") (EFieldAccess (EVar "plan") "ppChanged")))) (EFieldAccess (EVar "plan") "ppChanged")))) (ELit (LString "\n\nmain = ()\n"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "load_records") ((mem "LoadedDecls" true) (mem "idAndDecls" false))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "broughtNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "range" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "interface_frame") ((mem "sha256Hex" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "headsEnv" false))))
(DUse false (UseGroup ("tools" "program_record") ((mem "UnitRecord" true) (mem "ProgramRecord" true) (mem "recordFiles" false) (mem "lastPath" false) (mem "recordAt" false) (mem "baseRecord" false) (mem "surfaceDigest" false) (mem "importsDigest" false) (mem "seesDigest" false) (mem "someOf" false))))
(DUse false (UseGroup ("tools" "unit_bodies") ((mem "declaresInterface" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "KeyConfig" true) (mem "configOf" false) (mem "isRoundTrip" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true) (mem "unitStoreOfEnv" false) (mem "fileLines" false) (mem "storedFiles" false))))
(DData Public "PartPlan" () ((variant "PartPlan" (ConNamed (field "ppStore" (TyCon "UnitStore")) (field "ppRecord" (TyCon "ProgramRecord")) (field "ppEntryText" (TyCon "String")) (field "ppKeyConfig" (TyCon "KeyConfig")) (field "ppSource" (TyCon "String")) (field "ppChanged" (TyApp (TyCon "List") (TyCon "String"))) (field "ppLinks" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String")))) (field "ppSees" (TyFun (TyCon "Unit") (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))))))) ())
(DTypeSig true "nothingChanged" (TyFun (TyCon "PartPlan") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "plan")) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "plan") "ppChanged")))
(DTypeSig false "partLimit" (TyCon "Int"))
(DFunDef false "partLimit" () (ELit (LInt 6)))
(DTypeSig true "partWithout" (TyFun (TyCon "PartPlan") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "partWithout" ((PVar "plan") (PVar "mods")) (EIf (EBinOp "==" (EApp (EVar "getEnv") (EVar "headsEnv")) (EApp (EVar "Some") (ELit (LString "0")))) (EVar "omEmpty") (EBlock (DoLet false false (PVar "lowered") (EApp (EApp (EVar "omFromNames") (EFieldAccess (EVar "plan") "ppChanged")) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "m")) (EIf (EBinOp "||" (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "m") "modId")) (EVar "lowered")) (EApp (EApp (EDictApp "any") (EVar "declaresInterface")) (EFieldAccess (EVar "m") "decls"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "m") "modId"))))) (EVar "mods"))) (EVar "omEmpty"))))))
(DTypeSig true "wholeSaid" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "wholeSaid" ((PVar "why")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "units: the whole program is emitted: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))
(DTypeSig true "partPlanOf" (TyFun (TyCon "PassConfig") (TyFun (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))
(DFunDef false "partPlanOf" ((PVar "config") (PVar "prelude") (PVar "srcName") (PVar "files") (PVar "mods")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMIT_UNITS"))) (EApp (EVar "Some") (ELit (LString "1")))) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_PART"))) (EApp (EVar "Some") (ELit (LString "0"))))) (EApp (EVar "isRoundTrip") (ELit LUnit))) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unitStoreOfEnv") (EVar "prelude")) (EVar "mods"))) (ELam ((PVar "store")) (EApp (EApp (EApp (EApp (EApp (EVar "planIn") (EVar "store")) (EApp (EVar "configOf") (EVar "config"))) (EVar "srcName")) (EVar "files")) (EVar "mods"))))))
(DTypeSig false "planIn" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))
(DFunDef false "planIn" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "files") (PVar "mods")) (EBlock (DoLet false false (PVar "mids") (EBinOp "::" (ELit (LString "core")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EFieldAccess (EVar "m") "modId"))) (EVar "mods")))) (DoLet false false (PVar "found") (EMatch (EApp (EApp (EVar "recordAt") (EApp (EApp (EApp (EApp (EApp (EVar "recordFiles") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "files")) (EVar "mids"))) (EVar "files")) (arm (PCon "Some" (PVar "own")) () (EApp (EVar "Some") (EVar "own"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "baseRecord") (EVar "store")) (EVar "keyConfig")) (EVar "files")) (EVar "mids"))))) (DoExpr (EMatch (EVar "found") (arm (PCon "Some" (PTuple (PVar "record") (PVar "entryText"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "planAgainst") (EVar "store")) (EVar "keyConfig")) (EVar "srcName")) (EVar "mods")) (EVar "mids")) (EVar "record")) (EVar "entryText"))) (arm (PCon "None") () (EBlock (DoExpr (EMatch (EApp (EVar "readFile") (EApp (EApp (EApp (EVar "lastPath") (EVar "store")) (EVar "keyConfig")) (EVar "srcName"))) (arm (PCon "Ok" (PVar "text")) () (EApp (EVar "wholeSaid") (EApp (EApp (EVar "otherModules") (EApp (EVar "fileLines") (EVar "text"))) (EVar "mids")))) (arm (PCon "Err" PWild) () (ELit LUnit)))) (DoExpr (EVar "None"))))))))
(DTypeSig false "otherModules" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "otherModules" ((PVar "last") (PVar "now")) (EBlock (DoLet false false (PVar "before") (EApp (EApp (EVar "omFromNames") (EVar "last")) (EVar "omEmpty"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "omFromNames") (EVar "now")) (EVar "omEmpty"))) (DoLet false false (PVar "new") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "before"))))) (EVar "now"))) (DoLet false false (PVar "gone") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "mid")) (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "mid")) (EVar "after"))))) (EVar "last"))) (DoExpr (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "new")) (EApp (EMethodRef "isEmpty") (EVar "gone"))) (EIf (EBinOp "==" (EVar "last") (EVar "now")) (ELit (LString "the record of the last emission cannot be read, or is of other files")) (ELit (LString "its modules are not in the order of the last emission"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "its modules are not those of the last emission; new: ")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "new")))) (ELit (LString "; gone: "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "gone")))) (ELit (LString "")))))))
(DTypeSig false "planAgainst" (TyFun (TyCon "UnitStore") (TyFun (TyCon "KeyConfig") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LoadedDecls")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "ProgramRecord") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "PartPlan")))))))))))
(DFunDef false "planAgainst" ((PVar "store") (PVar "keyConfig") (PVar "srcName") (PVar "mods") (PVar "mids") (PVar "record") (PVar "entryText")) (EBlock (DoLet false false (PVar "recorded") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "changed") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EBinOp "==" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recSource"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "among") (EApp (EApp (EVar "omFromNames") (EVar "mids")) (EVar "omEmpty"))) (DoLet false false (PVar "brought") (EApp (EVar "broughtNames") (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods")))) (DoLet false false (PVar "sameSurface") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "||" (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed"))) (EApp (EApp (EDictApp "any") (ELam ((PVar "m")) (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "m") "modId") (EFieldAccess (EVar "u") "recMid")) (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "surfaceDigest") (EVar "brought")) (EVar "among")) (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "decls")) (EFieldAccess (EVar "u") "recSurface"))))) (EVar "mods")))))) (DoLet false false (PVar "written") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EApp (EVar "omInsert") (EFieldAccess (EVar "m") "modId")) (EFieldAccess (EVar "m") "decls")) (EVar "acc")))) (EVar "omEmpty")) (EVar "mods"))) (DoLet false false (PVar "relinked") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBinOp "&&" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EBinOp "/=" (EApp (EApp (EMethodRef "map") (EVar "importsDigest")) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "written"))) (EApp (EVar "Some") (EFieldAccess (EVar "u") "recImports"))))))) (EFieldAccess (EVar "record") "prUnits"))) (DoLet false false (PVar "closures") (EIf (EApp (EMethodRef "isEmpty") (EVar "relinked")) (EVar "omEmpty") (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "record") "prEntry")) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods"))))) (DoLet false false (PVar "seeingMore") (EIf (EApp (EMethodRef "isEmpty") (EVar "relinked")) (EListLit) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EBinOp "||" (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EBinOp "==" (EApp (EApp (EVar "seesDigest") (EVar "closures")) (EFieldAccess (EVar "u") "recMid")) (EFieldAccess (EVar "u") "recSees"))) (EVar "None") (EApp (EVar "Some") (EFieldAccess (EVar "u") "recMid")))))) (EFieldAccess (EVar "record") "prUnits")))) (DoLet false false (PVar "unmet") (EIf (EBinOp "/=" (EBinOp "++" (EVar "recorded") (EListLit (EFieldAccess (EVar "record") "prEntry"))) (EVar "mids")) (EApp (EVar "Some") (ELit (LString "its modules are not those of the last emission"))) (EIf (EBinOp "/=" (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "record") "prEntry")) (EFieldAccess (EVar "store") "storeSources")) (EApp (EVar "Some") (EFieldAccess (EVar "record") "prEntrySource"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "the entry ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "record") "prEntry"))) (ELit (LString " changed")))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "core"))))) (EVar "changed")) (EApp (EVar "Some") (ELit (LString "the prelude changed"))) (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "changed")) (EVar "partLimit")) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "length") (EVar "changed"))))) (ELit (LString " modules changed, and a part starts from at most "))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "partLimit")))) (ELit (LString "")))) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "all") (EVar "sameSurface")) (EFieldAccess (EVar "record") "prUnits"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "u")) (EApp (EVar "not") (EApp (EVar "sameSurface") (EVar "u"))))) (EFieldAccess (EVar "record") "prUnits")))))) (ELit (LString " changed in more than function bodies, signatures and constructors")))) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "seeingMore"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EApp (EApp (EMethodRef "map") (ELam ((PVar "u")) (EFieldAccess (EAnnot (EVar "u") (TyCon "UnitRecord")) "recMid"))) (EVar "relinked"))))) (ELit (LString " imports other modules, and "))) (EApp (EVar "$core.display") (EApp (EVar "someOf") (EVar "seeingMore")))) (ELit (LString " see other modules for it")))) (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "sha256Hex") (EVar "entryText")) (EFieldAccess (EVar "record") "prEntryIr")) (EApp (EVar "not") (EApp (EApp (EDictApp "all") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EBlock (DoLet false false (PTuple (PVar "ll") PWild PWild PWild) (EApp (EApp (EVar "storedFiles") (EVar "store")) (EFieldAccess (EVar "u") "recKey"))) (DoExpr (EApp (EVar "fileExists") (EVar "ll"))))))) (EVar "kept")))) (EApp (EVar "Some") (ELit (LString "the store no longer holds every unit of the last emission"))) (EVar "None"))))))))) (DoExpr (EMatch (EVar "unmet") (arm (PCon "Some" (PVar "why")) () (EBlock (DoExpr (EApp (EVar "wholeSaid") (EVar "why"))) (DoExpr (EVar "None")))) (arm (PCon "None") () (EApp (EVar "Some") (ERecordCreate "PartPlan" ((fa "ppStore" (EVar "store")) (fa "ppRecord" (EVar "record")) (fa "ppEntryText" (EVar "entryText")) (fa "ppKeyConfig" (EVar "keyConfig")) (fa "ppSource" (EVar "srcName")) (fa "ppChanged" (EVar "changed")) (fa "ppLinks" (EIf (EApp (EMethodRef "isEmpty") (EVar "relinked")) (EListLit) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "u")) (ELet false PWild (EAnnot (EVar "u") (TyCon "UnitRecord")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "u") "recMid")))) (EVar "changed")) (EApp (EVar "Some") (ETuple (EFieldAccess (EVar "u") "recMid") (EApp (EVar "importsDigest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "omLookup") (EFieldAccess (EVar "u") "recMid")) (EVar "written")))) (EApp (EApp (EVar "seesDigest") (EVar "closures")) (EFieldAccess (EVar "u") "recMid")))) (EVar "None"))))) (EFieldAccess (EVar "record") "prUnits")))) (fa "ppSees" (ELam (PWild) (EApp (EApp (EVar "importClosures") (EFieldAccess (EVar "record") "prEntry")) (EApp (EApp (EMethodRef "map") (EVar "idAndDecls")) (EVar "mods")))))))))))))
(DTypeSig true "partEntryText" (TyFun (TyCon "PartPlan") (TyCon "String")))
(DFunDef false "partEntryText" ((PVar "plan")) (EBinOp "++" (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "n") (PVar "mid"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString " as Part"))) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "n")))) (ELit (LString ""))))) (EApp (EApp (EVar "zip") (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EMethodRef "length") (EFieldAccess (EVar "plan") "ppChanged")))) (EFieldAccess (EVar "plan") "ppChanged")))) (ELit (LString "\n\nmain = ()\n"))))
