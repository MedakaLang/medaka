# META
source_lines=278
stages=DESUGAR,MARK
# SOURCE
-- One run of an emission: what every unit of it is emitted against (`UnitRun`), where
-- it stands (`UnitState`), and which modules each unit sees.

import map as BM
import backend.extern_catalog.{RuntimeExternDomain}
import backend.package_identity.{PackageIdentity}
import frontend.ast.{Decl(..), SiblingPair}
import frontend.visibility.{useModuleIds}
import ir.core_opt_inline.{inlineBudget}
import ir.core_pass.{PassConfig}
import list.{sortOn}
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
import support.stage_count.{stageExit}
import support.util.{joinNl}
import types.capability_manifest.{ManifestRequirement(..)}
import types.program_facts.{ProgramFacts}
import types.runtime_types.{addBinderRows}
import types.target_profile.{targetProfileEnv}
import driver.confine_profile.{confineEmitEnv}

import tools.unit_out.{UnitOut(..), Kept(..)}
import tools.unit_store.{UnitStore(..)}

-- Each module of [units] with the modules it sees: itself and every module it
-- imports, directly or not, and `core`.  The [entry] module sees them all: its
-- `main` runs every unit's initialiser.
export
importClosures : String -> List (String, List Decl) -> OrdMap (OrdMap Unit)
importClosures entry units =
  let every = omFromNames (map fst units) omEmpty
  fold
    (acc (mid, decls) =>
      let seen =
        if mid == entry then
          every
        else
          fold
            (set dep => match omLookup dep acc
              Some more => omFromNames (omKeys more) set
              None => set)
            (omFromNames [mid, "core"] omEmpty)
            (useModuleIds decls)
      omInsert mid seen acc)
    omEmpty
    units

-- The most nodes an exposed body has: the inliner's budget
-- (`ir.core_opt_inline.inlineBudget`).  A body a unit does not expose can change
-- without the units that see it being lowered again, so one too large for the
-- inliner is kept back.
-- `MEDAKA_UNIT_BODY_LIMIT` names another, and no limit when it is not a number.
exposedBodyLimit : Int
exposedBodyLimit = inlineBudget

export
bodyLimitOfEnv : Unit -> <IO> Option Int
bodyLimitOfEnv () = match getEnv "MEDAKA_UNIT_BODY_LIMIT"
  Some text => stringToInt text
  None => Some exposedBodyLimit

-- What a run's configuration says to a key.  A unit is keyed by what its IR
-- depends on, and the record of a program by that and by whether the entry is
-- baked with the program's profile: the entry's unit alone holds a profile,
-- and the store keeps no entry.  So a program built to hold itself reads the
-- units a program built without a profile left, and its record is another.
public export data KeyConfig = KeyConfig { kcUnit : String, kcProgram : String }

-- The configuration of a run whose units are keyed by [unit] and whose entry
-- is emitted under the profile request [confine].
keyConfigOf : String -> String -> KeyConfig
keyConfigOf unit confine =
  KeyConfig { kcUnit = unit, kcProgram = joinNl [unit, confine] }

-- [keyConfig] for a run of the same units that bakes no profile.
export
unconfined : KeyConfig -> KeyConfig
unconfined keyConfig = keyConfigOf keyConfig.kcUnit ""

export
configOf : PassConfig -> <IO> KeyConfig
configOf config =
  keyConfigOf (configText config) (optionOr "" (getEnv confineEmitEnv))

-- What of a run's configuration a unit's IR depends on, as text.  The entry's
-- path is not in it: the emitter names it in its own errors alone, and a key
-- with a path in it would be one tree's.
configText : PassConfig -> <IO> String
configText config = joinNl [
  debug config.interpreted,
  debug config.jitted,
  join "," config.noInline,
  join "," (config.dumpAfter ++ ["region sites"] ++ config.regionFunctions),
  optionOr "" (getEnv "MEDAKA_UNIT_BODIES"),
  optionOr "" (getEnv "MEDAKA_UNIT_BODY_LIMIT"),
  optionOr "" (getEnv "MEDAKA_UNIT_SITES"),
  optionOr "" (getEnv "MEDAKA_UNIT_HIDE"),
  optionOr "" (getEnv targetProfileEnv),
  optionOr "" (getEnv "MEDAKA_EMISSION_DESTINATION"),
  optionOr "" (getEnv "MEDAKA_MANIFEST_MATRIX_DIR"),
  optionOr "" (getEnv "MEDAKA_MANIFEST_VICTIM"),
]

-- The modules each of the units [mids] is lowered against the kept part of,
-- for those that have any: the subject of each test sibling of [pairs] the
-- unit is, or sees among [closures], when it sees the subject too.  `core`
-- hides nothing.
export
privyTo : List SiblingPair ->
  OrdMap (OrdMap Unit) ->
  List String ->
  OrdMap (List String)
privyTo pairs closures mids =
  fold
    (acc mid =>
      let seen = optionOr omEmpty (omLookup mid closures)
      let subjects =
        filterMap
          ((pair : SiblingPair) =>
            if pair.spSubject /= "core"
              && pair.spSubject /= mid
              && omHasKey pair.spSubject seen
              && (pair.spSibling == mid || omHasKey pair.spSibling seen) then
              Some pair.spSubject
            else
              None)
          pairs
      if isEmpty subjects then
        acc
      else
        omInsert mid (omKeys (omFromNames subjects omEmpty)) acc)
    omEmpty
    mids

export
subjectsOf : OrdMap (List String) -> OrdMap Unit
subjectsOf privy = omFromNames (flatMap snd (BM.entries privy)) omEmpty

-- What every unit of one emission is emitted against.
public export data UnitRun = UnitRun {
  runDir : String,
  runRequirement : ManifestRequirement,
  -- the profile the entry's unit is baked with (`driver.confine_profile`)
  runProfile : Option String,
  runConfig : PassConfig,
  runDomain : RuntimeExternDomain,
  runSource : String,
  runUnits : List (String, List Decl),
  runEntry : String,
  runIdentity : PackageIdentity,
  runClosures : OrdMap (OrdMap Unit),
  -- The units by the size of their closure and then by id, which puts a module
  -- after everything it imports.
  runSorted : List (String, List Decl),
  runStore : Option UnitStore,
  runKeyConfig : KeyConfig,
  runFiles : OrdMap String,
  runBodyLimit : Option Int,
  -- What `runIdentity` was planned over: the program's type names, and each
  -- module's file.
  runTypeNames : List String,
  runFileList : List (String, String),
  -- Each module as the loader parsed it, for the record's surface digests.
  runParsed : List (String, List Decl),
  -- The modules each unit is lowered against the kept part of (`privyTo`).
  runPrivy : OrdMap (List String),
  -- The modules some unit is.
  runSubjects : OrdMap Unit,
  -- What a `T(..)` member of an import brings (`broughtNames`), by the
  -- names the units' declarations hold and by those the loader parsed.
  runBrought : OrdMap (List String),
  runBroughtParsed : OrdMap (List String),
}

-- Where a run stands: what each unit lowered or read back hands on, the key of
-- each unit the store holds, served or lowered here, the interface digest of
-- each of them, the program's facts with the binder rows of the units read
-- back, and the IR file of each unit but the entry's, last first.
public export data UnitState = UnitState {
  stOuts : OrdMap UnitOut,
  -- what each unit of `UnitRun.runSubjects` lowered or read back keeps
  stKept : OrdMap Kept,
  stStored : OrdMap String,
  stIfaces : OrdMap String,
  -- the unit and the digest of each body a unit of `stBodyUnits` exposes, by
  -- the name a reader asks by
  stBodies : OrdMap (String, String),
  -- the units that answer each shared read (`isShared`), with their digests
  stShared : OrdMap (OrdMap String),
  stBodyUnits : OrdMap Unit,
  stFacts : ProgramFacts,
  stFiles : List String,
  -- the entry's IR, once lowered, and the bodies its lowering asked for
  stEntry : String,
  stEntryReads : List String,
}

export
refuse : String -> <IO> Unit
refuse message =
  ePutStrLn message
  stageExit 2

-- The modules the unit [mid] sees: the prelude, the others by id, then itself.
-- The order is a function of which modules they are and of nothing else, so
-- an import added to one of them, which a unit that already saw the module it
-- names is not keyed on, leaves what the unit is lowered from as it was.  The
-- entry takes the load order, which is the order the initialisers run in.
export
visibleTo : UnitRun -> String -> List (String, List Decl)
visibleTo run mid =
  let seen = optionOr omEmpty (omLookup mid run.runClosures)
  if mid == run.runEntry then
    filter ((other, _) => omHasKey other seen) run.runUnits
  else
    let others =
      filter
        ((other, _) => other /= mid && other /= "core" && omHasKey other seen)
        run.runSorted
    filter ((other, _) => other == "core" && mid /= "core") run.runSorted
      ++ sortOn fst others
      ++ filter ((other, _) => other == mid) run.runSorted

-- Where a run stands before its first unit, over the program's [facts].
export
startState : ProgramFacts -> UnitState
startState facts = UnitState {
  stOuts = omEmpty,
  stKept = omEmpty,
  stStored = omEmpty,
  stIfaces = omEmpty,
  stBodies = omEmpty,
  stShared = omEmpty,
  stBodyUnits = omEmpty,
  stFacts = facts,
  stFiles = [],
  stEntry = "",
  stEntryReads = [],
}

-- [units] in the order of `UnitRun.runSorted`.
export
sortedByClosure : OrdMap (OrdMap Unit) ->
  List (String, List Decl) ->
  List (String, List Decl)
sortedByClosure closures units =
  sortOn
    ((mid, _) => (omSize (optionOr omEmpty (omLookup mid closures)), mid))
    units

-- [state] with the unit [mid] handing on [out], whose binders the program's
-- facts did not hold.
export
withOut : String -> UnitOut -> UnitState -> UnitState
withOut mid out state =
  let facts = state.stFacts
  { state |
    stOuts = omInsert mid out state.stOuts,
    stFacts = { facts |
      pfBinders = map (addBinderRows out.outRows.urBinders) facts.pfBinders,
    },
  }

-- Whether every lowered unit goes through its stored form
-- (`MEDAKA_UNIT_ROUNDTRIP=1`), so that a run with no store hands on what a
-- later run would read back.
export
isRoundTrip : Unit -> <IO> Bool
isRoundTrip () = getEnv "MEDAKA_UNIT_ROUNDTRIP" == Some "1"
# DESUGAR
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "SiblingPair" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "inlineBudget" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "addBinderRows" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "Kept" true))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true))))
(DTypeSig true "importClosures" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "importClosures" ((PVar "entry") (PVar "units")) (EBlock (DoLet false false (PVar "every") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "units"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EIf (EBinOp "==" (EVar "mid") (EVar "entry")) (EVar "every") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "set") (PVar "dep")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "acc")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "more"))) (EVar "set"))) (arm (PCon "None") () (EVar "set"))))) (EApp (EApp (EVar "omFromNames") (EListLit (EVar "mid") (ELit (LString "core")))) (EVar "omEmpty"))) (EApp (EVar "useModuleIds") (EVar "decls"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "seen")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units")))))
(DTypeSig false "exposedBodyLimit" (TyCon "Int"))
(DFunDef false "exposedBodyLimit" () (EVar "inlineBudget"))
(DTypeSig true "bodyLimitOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "bodyLimitOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "stringToInt") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "exposedBodyLimit")))))
(DData Public "KeyConfig" () ((variant "KeyConfig" (ConNamed (field "kcUnit" (TyCon "String")) (field "kcProgram" (TyCon "String"))))) ())
(DTypeSig false "keyConfigOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "KeyConfig"))))
(DFunDef false "keyConfigOf" ((PVar "unit") (PVar "confine")) (ERecordCreate "KeyConfig" ((fa "kcUnit" (EVar "unit")) (fa "kcProgram" (EApp (EVar "joinNl") (EListLit (EVar "unit") (EVar "confine")))))))
(DTypeSig true "unconfined" (TyFun (TyCon "KeyConfig") (TyCon "KeyConfig")))
(DFunDef false "unconfined" ((PVar "keyConfig")) (EApp (EApp (EVar "keyConfigOf") (EFieldAccess (EVar "keyConfig") "kcUnit")) (ELit (LString ""))))
(DTypeSig true "configOf" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "KeyConfig"))))
(DFunDef false "configOf" ((PVar "config")) (EApp (EApp (EVar "keyConfigOf") (EApp (EVar "configText") (EVar "config"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "confineEmitEnv")))))
(DTypeSig false "configText" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "configText" ((PVar "config")) (EApp (EVar "joinNl") (EListLit (EApp (EVar "debug") (EFieldAccess (EVar "config") "interpreted")) (EApp (EVar "debug") (EFieldAccess (EVar "config") "jitted")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EFieldAccess (EVar "config") "noInline")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "config") "dumpAfter") (EListLit (ELit (LString "region sites")))) (EFieldAccess (EVar "config") "regionFunctions"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_HIDE")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "targetProfileEnv"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMISSION_DESTINATION")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_MATRIX_DIR")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_VICTIM")))))))
(DTypeSig true "privyTo" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "privyTo" ((PVar "pairs") (PVar "closures") (PVar "mids")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (DoLet false false (PVar "subjects") (EApp (EApp (EVar "filterMap") (ELam ((PVar "pair")) (ELet false PWild (EAnnot (EVar "pair") (TyCon "SiblingPair")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "pair") "spSubject") (ELit (LString "core"))) (EBinOp "/=" (EFieldAccess (EVar "pair") "spSubject") (EVar "mid"))) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "pair") "spSubject")) (EVar "seen"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "pair") "spSibling") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "pair") "spSibling")) (EVar "seen")))) (EApp (EVar "Some") (EFieldAccess (EVar "pair") "spSubject")) (EVar "None"))))) (EVar "pairs"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "subjects")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EVar "subjects")) (EVar "omEmpty")))) (EVar "acc"))))))) (EVar "omEmpty")) (EVar "mids")))
(DTypeSig true "subjectsOf" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "subjectsOf" ((PVar "privy")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EApp (EVar "BM.entries") (EVar "privy")))) (EVar "omEmpty")))
(DData Public "UnitRun" () ((variant "UnitRun" (ConNamed (field "runDir" (TyCon "String")) (field "runRequirement" (TyCon "ManifestRequirement")) (field "runProfile" (TyApp (TyCon "Option") (TyCon "String"))) (field "runConfig" (TyCon "PassConfig")) (field "runDomain" (TyCon "RuntimeExternDomain")) (field "runSource" (TyCon "String")) (field "runUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runEntry" (TyCon "String")) (field "runIdentity" (TyCon "PackageIdentity")) (field "runClosures" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "runSorted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runStore" (TyApp (TyCon "Option") (TyCon "UnitStore"))) (field "runKeyConfig" (TyCon "KeyConfig")) (field "runFiles" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "runBodyLimit" (TyApp (TyCon "Option") (TyCon "Int"))) (field "runTypeNames" (TyApp (TyCon "List") (TyCon "String"))) (field "runFileList" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "runParsed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runPrivy" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "runSubjects" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "runBrought" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "runBroughtParsed" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "UnitState" () ((variant "UnitState" (ConNamed (field "stOuts" (TyApp (TyCon "OrdMap") (TyCon "UnitOut"))) (field "stKept" (TyApp (TyCon "OrdMap") (TyCon "Kept"))) (field "stStored" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stIfaces" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stBodies" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String")))) (field "stShared" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "stBodyUnits" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "stFacts" (TyCon "ProgramFacts")) (field "stFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "stEntry" (TyCon "String")) (field "stEntryReads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "refuse" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "message")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "message"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 2))))))
(DTypeSig true "visibleTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "visibleTo" ((PVar "run") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen")))) (EFieldAccess (EVar "run") "runUnits")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "other") (EVar "mid")) (EBinOp "/=" (EVar "other") (ELit (LString "core")))) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen"))))) (EFieldAccess (EVar "run") "runSorted"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "other") (ELit (LString "core"))) (EBinOp "/=" (EVar "mid") (ELit (LString "core")))))) (EFieldAccess (EVar "run") "runSorted")) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "others"))) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "==" (EVar "other") (EVar "mid")))) (EFieldAccess (EVar "run") "runSorted")))))))))
(DTypeSig true "startState" (TyFun (TyCon "ProgramFacts") (TyCon "UnitState")))
(DFunDef false "startState" ((PVar "facts")) (ERecordCreate "UnitState" ((fa "stOuts" (EVar "omEmpty")) (fa "stKept" (EVar "omEmpty")) (fa "stStored" (EVar "omEmpty")) (fa "stIfaces" (EVar "omEmpty")) (fa "stBodies" (EVar "omEmpty")) (fa "stShared" (EVar "omEmpty")) (fa "stBodyUnits" (EVar "omEmpty")) (fa "stFacts" (EVar "facts")) (fa "stFiles" (EListLit)) (fa "stEntry" (ELit (LString ""))) (fa "stEntryReads" (EListLit)))))
(DTypeSig true "sortedByClosure" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "sortedByClosure" ((PVar "closures") (PVar "units")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EApp (EVar "omSize") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (EVar "mid")))) (EVar "units")))
(DTypeSig true "withOut" (TyFun (TyCon "String") (TyFun (TyCon "UnitOut") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withOut" ((PVar "mid") (PVar "out") (PVar "state")) (EBlock (DoLet false false (PVar "facts") (EFieldAccess (EVar "state") "stFacts")) (DoExpr (ERecordUpdate (EVar "state") ((fa "stOuts" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "out")) (EFieldAccess (EVar "state") "stOuts"))) (fa "stFacts" (ERecordUpdate (EVar "facts") ((fa "pfBinders" (EApp (EApp (EVar "map") (EApp (EVar "addBinderRows") (EFieldAccess (EFieldAccess (EVar "out") "outRows") "urBinders"))) (EFieldAccess (EVar "facts") "pfBinders")))))))))))
(DTypeSig true "isRoundTrip" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRoundTrip" ((PLit LUnit)) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_ROUNDTRIP"))) (EApp (EVar "Some") (ELit (LString "1")))))
# MARK
(DUse false (UseAlias ("map") "BM"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "PackageIdentity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "SiblingPair" false))))
(DUse false (UseGroup ("frontend" "visibility") ((mem "useModuleIds" false))))
(DUse false (UseGroup ("ir" "core_opt_inline") ((mem "inlineBudget" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "sortOn" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omInsert" false) (mem "omKeys" false) (mem "omLookup" false) (mem "omSize" false))))
(DUse false (UseGroup ("support" "stage_count") ((mem "stageExit" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "addBinderRows" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "targetProfileEnv" false))))
(DUse false (UseGroup ("driver" "confine_profile") ((mem "confineEmitEnv" false))))
(DUse false (UseGroup ("tools" "unit_out") ((mem "UnitOut" true) (mem "Kept" true))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true))))
(DTypeSig true "importClosures" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))))))
(DFunDef false "importClosures" ((PVar "entry") (PVar "units")) (EBlock (DoLet false false (PVar "every") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "units"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "mid") (PVar "decls"))) (EBlock (DoLet false false (PVar "seen") (EIf (EBinOp "==" (EVar "mid") (EVar "entry")) (EVar "every") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "set") (PVar "dep")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "dep")) (EVar "acc")) (arm (PCon "Some" (PVar "more")) () (EApp (EApp (EVar "omFromNames") (EApp (EVar "omKeys") (EVar "more"))) (EVar "set"))) (arm (PCon "None") () (EVar "set"))))) (EApp (EApp (EVar "omFromNames") (EListLit (EVar "mid") (ELit (LString "core")))) (EVar "omEmpty"))) (EApp (EVar "useModuleIds") (EVar "decls"))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "seen")) (EVar "acc")))))) (EVar "omEmpty")) (EVar "units")))))
(DTypeSig false "exposedBodyLimit" (TyCon "Int"))
(DFunDef false "exposedBodyLimit" () (EVar "inlineBudget"))
(DTypeSig true "bodyLimitOfEnv" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "bodyLimitOfEnv" ((PLit LUnit)) (EMatch (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT"))) (arm (PCon "Some" (PVar "text")) () (EApp (EVar "stringToInt") (EVar "text"))) (arm (PCon "None") () (EApp (EVar "Some") (EVar "exposedBodyLimit")))))
(DData Public "KeyConfig" () ((variant "KeyConfig" (ConNamed (field "kcUnit" (TyCon "String")) (field "kcProgram" (TyCon "String"))))) ())
(DTypeSig false "keyConfigOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "KeyConfig"))))
(DFunDef false "keyConfigOf" ((PVar "unit") (PVar "confine")) (ERecordCreate "KeyConfig" ((fa "kcUnit" (EVar "unit")) (fa "kcProgram" (EApp (EVar "joinNl") (EListLit (EVar "unit") (EVar "confine")))))))
(DTypeSig true "unconfined" (TyFun (TyCon "KeyConfig") (TyCon "KeyConfig")))
(DFunDef false "unconfined" ((PVar "keyConfig")) (EApp (EApp (EVar "keyConfigOf") (EFieldAccess (EVar "keyConfig") "kcUnit")) (ELit (LString ""))))
(DTypeSig true "configOf" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "KeyConfig"))))
(DFunDef false "configOf" ((PVar "config")) (EApp (EApp (EVar "keyConfigOf") (EApp (EVar "configText") (EVar "config"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "confineEmitEnv")))))
(DTypeSig false "configText" (TyFun (TyCon "PassConfig") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "configText" ((PVar "config")) (EApp (EVar "joinNl") (EListLit (EApp (EMethodRef "debug") (EFieldAccess (EVar "config") "interpreted")) (EApp (EMethodRef "debug") (EFieldAccess (EVar "config") "jitted")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EFieldAccess (EVar "config") "noInline")) (EApp (EApp (EVar "join") (ELit (LString ","))) (EBinOp "++" (EBinOp "++" (EFieldAccess (EVar "config") "dumpAfter") (EListLit (ELit (LString "region sites")))) (EFieldAccess (EVar "config") "regionFunctions"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODIES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_BODY_LIMIT")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_SITES")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_HIDE")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (EVar "targetProfileEnv"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_EMISSION_DESTINATION")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_MATRIX_DIR")))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "getEnv") (ELit (LString "MEDAKA_MANIFEST_VICTIM")))))))
(DTypeSig true "privyTo" (TyFun (TyApp (TyCon "List") (TyCon "SiblingPair")) (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "privyTo" ((PVar "pairs") (PVar "closures") (PVar "mids")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (DoLet false false (PVar "subjects") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "pair")) (ELet false PWild (EAnnot (EVar "pair") (TyCon "SiblingPair")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EFieldAccess (EVar "pair") "spSubject") (ELit (LString "core"))) (EBinOp "/=" (EFieldAccess (EVar "pair") "spSubject") (EVar "mid"))) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "pair") "spSubject")) (EVar "seen"))) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "pair") "spSibling") (EVar "mid")) (EApp (EApp (EVar "omHasKey") (EFieldAccess (EVar "pair") "spSibling")) (EVar "seen")))) (EApp (EVar "Some") (EFieldAccess (EVar "pair") "spSubject")) (EVar "None"))))) (EVar "pairs"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "subjects")) (EVar "acc") (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EApp (EVar "omKeys") (EApp (EApp (EVar "omFromNames") (EVar "subjects")) (EVar "omEmpty")))) (EVar "acc"))))))) (EVar "omEmpty")) (EVar "mids")))
(DTypeSig true "subjectsOf" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "subjectsOf" ((PVar "privy")) (EApp (EApp (EVar "omFromNames") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EApp (EVar "BM.entries") (EVar "privy")))) (EVar "omEmpty")))
(DData Public "UnitRun" () ((variant "UnitRun" (ConNamed (field "runDir" (TyCon "String")) (field "runRequirement" (TyCon "ManifestRequirement")) (field "runProfile" (TyApp (TyCon "Option") (TyCon "String"))) (field "runConfig" (TyCon "PassConfig")) (field "runDomain" (TyCon "RuntimeExternDomain")) (field "runSource" (TyCon "String")) (field "runUnits" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runEntry" (TyCon "String")) (field "runIdentity" (TyCon "PackageIdentity")) (field "runClosures" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit")))) (field "runSorted" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runStore" (TyApp (TyCon "Option") (TyCon "UnitStore"))) (field "runKeyConfig" (TyCon "KeyConfig")) (field "runFiles" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "runBodyLimit" (TyApp (TyCon "Option") (TyCon "Int"))) (field "runTypeNames" (TyApp (TyCon "List") (TyCon "String"))) (field "runFileList" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))) (field "runParsed" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl"))))) (field "runPrivy" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "runSubjects" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "runBrought" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String")))) (field "runBroughtParsed" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "String"))))))) ())
(DData Public "UnitState" () ((variant "UnitState" (ConNamed (field "stOuts" (TyApp (TyCon "OrdMap") (TyCon "UnitOut"))) (field "stKept" (TyApp (TyCon "OrdMap") (TyCon "Kept"))) (field "stStored" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stIfaces" (TyApp (TyCon "OrdMap") (TyCon "String"))) (field "stBodies" (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "String")))) (field "stShared" (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "String")))) (field "stBodyUnits" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "stFacts" (TyCon "ProgramFacts")) (field "stFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "stEntry" (TyCon "String")) (field "stEntryReads" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig true "refuse" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "refuse" ((PVar "message")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "message"))) (DoExpr (EApp (EVar "stageExit") (ELit (LInt 2))))))
(DTypeSig true "visibleTo" (TyFun (TyCon "UnitRun") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "visibleTo" ((PVar "run") (PVar "mid")) (EBlock (DoLet false false (PVar "seen") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EFieldAccess (EVar "run") "runClosures")))) (DoExpr (EIf (EBinOp "==" (EVar "mid") (EFieldAccess (EVar "run") "runEntry")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen")))) (EFieldAccess (EVar "run") "runUnits")) (EBlock (DoLet false false (PVar "others") (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "other") (EVar "mid")) (EBinOp "/=" (EVar "other") (ELit (LString "core")))) (EApp (EApp (EVar "omHasKey") (EVar "other")) (EVar "seen"))))) (EFieldAccess (EVar "run") "runSorted"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "&&" (EBinOp "==" (EVar "other") (ELit (LString "core"))) (EBinOp "/=" (EVar "mid") (ELit (LString "core")))))) (EFieldAccess (EVar "run") "runSorted")) (EApp (EApp (EVar "sortOn") (EVar "fst")) (EVar "others"))) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "other") PWild)) (EBinOp "==" (EVar "other") (EVar "mid")))) (EFieldAccess (EVar "run") "runSorted")))))))))
(DTypeSig true "startState" (TyFun (TyCon "ProgramFacts") (TyCon "UnitState")))
(DFunDef false "startState" ((PVar "facts")) (ERecordCreate "UnitState" ((fa "stOuts" (EVar "omEmpty")) (fa "stKept" (EVar "omEmpty")) (fa "stStored" (EVar "omEmpty")) (fa "stIfaces" (EVar "omEmpty")) (fa "stBodies" (EVar "omEmpty")) (fa "stShared" (EVar "omEmpty")) (fa "stBodyUnits" (EVar "omEmpty")) (fa "stFacts" (EVar "facts")) (fa "stFiles" (EListLit)) (fa "stEntry" (ELit (LString ""))) (fa "stEntryReads" (EListLit)))))
(DTypeSig true "sortedByClosure" (TyFun (TyApp (TyCon "OrdMap") (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))))))
(DFunDef false "sortedByClosure" ((PVar "closures") (PVar "units")) (EApp (EApp (EVar "sortOn") (ELam ((PTuple (PVar "mid") PWild)) (ETuple (EApp (EVar "omSize") (EApp (EApp (EVar "optionOr") (EVar "omEmpty")) (EApp (EApp (EVar "omLookup") (EVar "mid")) (EVar "closures")))) (EVar "mid")))) (EVar "units")))
(DTypeSig true "withOut" (TyFun (TyCon "String") (TyFun (TyCon "UnitOut") (TyFun (TyCon "UnitState") (TyCon "UnitState")))))
(DFunDef false "withOut" ((PVar "mid") (PVar "out") (PVar "state")) (EBlock (DoLet false false (PVar "facts") (EFieldAccess (EVar "state") "stFacts")) (DoExpr (ERecordUpdate (EVar "state") ((fa "stOuts" (EApp (EApp (EApp (EVar "omInsert") (EVar "mid")) (EVar "out")) (EFieldAccess (EVar "state") "stOuts"))) (fa "stFacts" (ERecordUpdate (EVar "facts") ((fa "pfBinders" (EApp (EApp (EMethodRef "map") (EApp (EVar "addBinderRows") (EFieldAccess (EFieldAccess (EVar "out") "outRows") "urBinders"))) (EFieldAccess (EVar "facts") "pfBinders")))))))))))
(DTypeSig true "isRoundTrip" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRoundTrip" ((PLit LUnit)) (EBinOp "==" (EApp (EVar "getEnv") (ELit (LString "MEDAKA_UNIT_ROUNDTRIP"))) (EApp (EVar "Some") (ELit (LString "1")))))
