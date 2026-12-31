# META
source_lines=146
stages=DESUGAR,MARK
# SOURCE
-- Unit emission: each module of a program lowered on its own, against what the
-- modules it imports hand on, as GHC compiles a module against the interfaces of its
-- imports.  A unit sees its import closure and nothing else: its declarations are its
-- module's whole and, of each module of the closure, only the declarations that have no
-- body; a reference to another module's function, value or instance resolves against
-- that module's rows (`ir.core_ir.LinkedRows`).  So what a unit emits is a function of
-- its own module, of what its closure handed on (`UnitOut`) and of the ids the program
-- gives the closure's types and files (`UnitRun.runIdentity`).
--
-- That is what a unit store keys a unit by (`weakKey`, `strongKey`): under
-- `MEDAKA_UNIT_STORE` a unit whose key the store holds is not lowered again.  Its IR is
-- the stored file, and what it hands on is read back only when a unit that sees it has
-- to be lowered.  The key holds a digest of what each unit of the closure hands on, not
-- of its source.  What a unit tells of one name (a body it exposes, a function's row, a
-- signature) is in the key of the units whose lowering read that name and of no other,
-- so an edit that changes nothing a unit read leaves that unit stored
-- (docs/design/SEPARATE-COMPILATION-DESIGN.md, 2.5 and 2.6).
--
-- This module emits a whole program (`emitUnits`).  One unit is lowered by
-- `tools.unit_emit` and keyed by `tools.unit_keys`; a program of which a few modules
-- changed since the record of its last emission is emitted by `tools.part_emit`.
--
-- Modules arrive dependency-first, so everything a unit reads exists when the unit is
-- lowered.

import backend.extern_catalog.{RuntimeExternDomain}
import backend.package_identity.{planNamedIdentity}
import frontend.ast.{Decl(..)}
import frontend.observed_decls.{broughtNames}
import ir.core_pass.{LintWhen(..), PassConfig}
import list.{reverse}
import support.ordmap.{
  omEmpty,
  omFromPairs,
}
import support.util.{joinNl}
import types.capability_manifest.{ManifestRequirement(..)}
import types.dispatch_keys.{buildCtorToType}
import types.program_facts.{ProgramFacts}
import frontend.decl_heads.{hasHeadBody}

import tools.emit_again.{againWithBodies}
import tools.program_record.{saveRecord}
import tools.unit_emit.{lowerOne}
import tools.unit_keys.{weakKey, heldKey, storedUnit, withStored, readFor}
import tools.unit_run.{
  importClosures, bodyLimitOfEnv, configOf, privyTo, subjectsOf, UnitRun(..),
  startState, sortedByClosure, UnitState(..), refuse, visibleTo, isRoundTrip
}
import tools.unit_store.{UnitStore(..)}
import tools.unit_workers.{unitJobs, fillStore}

-- Emit the program [units] a unit at a time: the entry's unit, the last, on
-- stdout, and every other as a file that `<dir>/manifest` lists, a path a
-- line, in the order given.  Without a [store] the files are `<dir>/u<n>.ll`.
-- [requirement] is the entry's manifest requirement, [profile] the profile the
-- program holds itself to, when it holds itself, [srcName] its source path,
-- [files] the path the trap sites of each module carry and [parsed] each
-- module as the loader parsed it.
export
emitUnits : String ->
  Option UnitStore ->
  ManifestRequirement ->
  Option String ->
  PassConfig ->
  RuntimeExternDomain ->
  ProgramFacts ->
  String ->
  List (String, String) ->
  List (String, List Decl) ->
  List (String, List Decl) ->
  <IO, FFI "c"> Unit
emitUnits dir store requirement profile config domain facts srcName files parsed units =
  let entry = match reverse units
    (mid, _) :: _ => mid
    [] => ""
  let typeNames = map snd (buildCtorToType (flatMap snd units))
  let keyConfig = configOf config
  let bodyLimit = bodyLimitOfEnv ()
  match planNamedIdentity typeNames (map snd files)
    None => refuse "units: the program has more types or files than ids"
    Some identity =>
      let closures = importClosures entry units
      let privy = privyTo facts.pfSibling closures (map fst units)
      let run = UnitRun {
        runDir = dir,
        runRequirement = requirement,
        runProfile = profile,
        -- The pass lint does not read linked rows, so it would refuse every
        -- reference to another unit.
        runConfig = { config | wholeProgram = False, lint = LintNever },
        runDomain = domain,
        runSource = srcName,
        runUnits = units,
        runEntry = entry,
        runIdentity = identity,
        runClosures = closures,
        runSorted = sortedByClosure closures units,
        runStore = store,
        runKeyConfig = keyConfig,
        runFiles = omFromPairs files omEmpty,
        runBodyLimit = bodyLimit,
        runTypeNames = typeNames,
        runFileList = files,
        runParsed = parsed,
        runPrivy = privy,
        runSubjects = subjectsOf privy,
        runBrought = broughtNames units,
        runBroughtParsed = broughtNames parsed,
      }
      let start = startState facts
      let jobs = unitJobs ()
      let filled =
        if jobs > 1 && isSome store && not (isRoundTrip ()) then
          fillStore run jobs (filter ((mid, _) => mid /= entry) units) start
        else
          start
      emitFrom run 0 units filled

emitFrom : UnitRun -> Int -> List (String, List Decl) -> UnitState -> <IO> Unit
emitFrom run _ [] state =
  let listed = joinNl (reverse state.stFiles) ++ "\n"
  match writeFile "\{run.runDir}/manifest" listed
    Err reason => refuse "units: no manifest written: \{debug reason}"
    Ok _ => saveRecord run state
emitFrom run n ((mid, decls) :: rest) state =
  let weak = weakKey run state mid decls
  let key = heldKey run state mid weak
  match (storedUnit run key, key)
    (Some (file, handed), Some k) =>
      let found = withStored mid k handed state
      emitFrom run (n + 1) rest { found | stFiles = file :: found.stFiles }
    _ if any hasHeadBody decls => againWithBodies mid
    _ =>
      let visible = visibleTo run mid
      match readFor run mid visible state
        Err why => refuse "unit \{mid}: \{why}"
        Ok ready =>
          lowerOne
            run
            (Some n)
            (mid, decls)
            visible
            weak
            (emitFrom run (n + 1) rest)
            ready
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "planNamedIdentity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "broughtNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "LintWhen" true) (mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "againWithBodies" false))))
(DUse false (UseGroup ("tools" "program_record") ((mem "saveRecord" false))))
(DUse false (UseGroup ("tools" "unit_emit") ((mem "lowerOne" false))))
(DUse false (UseGroup ("tools" "unit_keys") ((mem "weakKey" false) (mem "heldKey" false) (mem "storedUnit" false) (mem "withStored" false) (mem "readFor" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "bodyLimitOfEnv" false) (mem "configOf" false) (mem "privyTo" false) (mem "subjectsOf" false) (mem "UnitRun" true) (mem "startState" false) (mem "sortedByClosure" false) (mem "UnitState" true) (mem "refuse" false) (mem "visibleTo" false) (mem "isRoundTrip" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true))))
(DUse false (UseGroup ("tools" "unit_workers") ((mem "unitJobs" false) (mem "fillStore" false))))
(DTypeSig true "emitUnits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "UnitStore")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))))
(DFunDef false "emitUnits" ((PVar "dir") (PVar "store") (PVar "requirement") (PVar "profile") (PVar "config") (PVar "domain") (PVar "facts") (PVar "srcName") (PVar "files") (PVar "parsed") (PVar "units")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons (PTuple (PVar "mid") PWild) PWild) () (EVar "mid")) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "typeNames") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "units"))))) (DoLet false false (PVar "keyConfig") (EApp (EVar "configOf") (EVar "config"))) (DoLet false false (PVar "bodyLimit") (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EApp (EApp (EVar "map") (EVar "snd")) (EVar "files"))) (arm (PCon "None") () (EApp (EVar "refuse") (ELit (LString "units: the program has more types or files than ids")))) (arm (PCon "Some" (PVar "identity")) () (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (EVar "entry")) (EVar "units"))) (DoLet false false (PVar "privy") (EApp (EApp (EApp (EVar "privyTo") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "closures")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "units")))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "requirement")) (fa "runProfile" (EVar "profile")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "units")) (fa "runEntry" (EVar "entry")) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortedByClosure") (EVar "closures")) (EVar "units"))) (fa "runStore" (EVar "store")) (fa "runKeyConfig" (EVar "keyConfig")) (fa "runFiles" (EApp (EApp (EVar "omFromPairs") (EVar "files")) (EVar "omEmpty"))) (fa "runBodyLimit" (EVar "bodyLimit")) (fa "runTypeNames" (EVar "typeNames")) (fa "runFileList" (EVar "files")) (fa "runParsed" (EVar "parsed")) (fa "runPrivy" (EVar "privy")) (fa "runSubjects" (EApp (EVar "subjectsOf") (EVar "privy"))) (fa "runBrought" (EApp (EVar "broughtNames") (EVar "units"))) (fa "runBroughtParsed" (EApp (EVar "broughtNames") (EVar "parsed")))))) (DoLet false false (PVar "start") (EApp (EVar "startState") (EVar "facts"))) (DoLet false false (PVar "jobs") (EApp (EVar "unitJobs") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "jobs") (ELit (LInt 1))) (EApp (EVar "isSome") (EVar "store"))) (EApp (EVar "not") (EApp (EVar "isRoundTrip") (ELit LUnit)))) (EApp (EApp (EApp (EApp (EVar "fillStore") (EVar "run")) (EVar "jobs")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EVar "entry")))) (EVar "units"))) (EVar "start")) (EVar "start"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (ELit (LInt 0))) (EVar "units")) (EVar "filled")))))))))
(DTypeSig false "emitFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "emitFrom" ((PVar "run") PWild (PList) (PVar "state")) (EBlock (DoLet false false (PVar "listed") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EVar "reverse") (EFieldAccess (EVar "state") "stFiles"))) (ELit (LString "\n")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/manifest")))) (EVar "listed")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "saveRecord") (EVar "run")) (EVar "state")))))))
(DFunDef false "emitFrom" ((PVar "run") (PVar "n") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state")) (EBlock (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key")) (arm (PTuple (PCon "Some" (PTuple (PVar "file") (PVar "handed"))) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (ERecordUpdate (EVar "found") ((fa "stFiles" (EBinOp "::" (EVar "file") (EFieldAccess (EVar "found") "stFiles"))))))))) (arm PWild ((GBool (EApp (EApp (EVar "any") (EVar "hasHeadBody")) (EVar "decls")))) (EApp (EVar "againWithBodies") (EVar "mid"))) (arm PWild () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EApp (EVar "Some") (EVar "n"))) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EVar "ready")))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "RuntimeExternDomain" false))))
(DUse false (UseGroup ("backend" "package_identity") ((mem "planNamedIdentity" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true))))
(DUse false (UseGroup ("frontend" "observed_decls") ((mem "broughtNames" false))))
(DUse false (UseGroup ("ir" "core_pass") ((mem "LintWhen" true) (mem "PassConfig" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromPairs" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false))))
(DUse false (UseGroup ("types" "capability_manifest") ((mem "ManifestRequirement" true))))
(DUse false (UseGroup ("types" "dispatch_keys") ((mem "buildCtorToType" false))))
(DUse false (UseGroup ("types" "program_facts") ((mem "ProgramFacts" false))))
(DUse false (UseGroup ("frontend" "decl_heads") ((mem "hasHeadBody" false))))
(DUse false (UseGroup ("tools" "emit_again") ((mem "againWithBodies" false))))
(DUse false (UseGroup ("tools" "program_record") ((mem "saveRecord" false))))
(DUse false (UseGroup ("tools" "unit_emit") ((mem "lowerOne" false))))
(DUse false (UseGroup ("tools" "unit_keys") ((mem "weakKey" false) (mem "heldKey" false) (mem "storedUnit" false) (mem "withStored" false) (mem "readFor" false))))
(DUse false (UseGroup ("tools" "unit_run") ((mem "importClosures" false) (mem "bodyLimitOfEnv" false) (mem "configOf" false) (mem "privyTo" false) (mem "subjectsOf" false) (mem "UnitRun" true) (mem "startState" false) (mem "sortedByClosure" false) (mem "UnitState" true) (mem "refuse" false) (mem "visibleTo" false) (mem "isRoundTrip" false))))
(DUse false (UseGroup ("tools" "unit_store") ((mem "UnitStore" true))))
(DUse false (UseGroup ("tools" "unit_workers") ((mem "unitJobs" false) (mem "fillStore" false))))
(DTypeSig true "emitUnits" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "UnitStore")) (TyFun (TyCon "ManifestRequirement") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "PassConfig") (TyFun (TyCon "RuntimeExternDomain") (TyFun (TyCon "ProgramFacts") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyEffect ("IO" (atom "FFI" "c")) None (TyCon "Unit"))))))))))))))
(DFunDef false "emitUnits" ((PVar "dir") (PVar "store") (PVar "requirement") (PVar "profile") (PVar "config") (PVar "domain") (PVar "facts") (PVar "srcName") (PVar "files") (PVar "parsed") (PVar "units")) (EBlock (DoLet false false (PVar "entry") (EMatch (EApp (EVar "reverse") (EVar "units")) (arm (PCons (PTuple (PVar "mid") PWild) PWild) () (EVar "mid")) (arm (PList) () (ELit (LString ""))))) (DoLet false false (PVar "typeNames") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "buildCtorToType") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "units"))))) (DoLet false false (PVar "keyConfig") (EApp (EVar "configOf") (EVar "config"))) (DoLet false false (PVar "bodyLimit") (EApp (EVar "bodyLimitOfEnv") (ELit LUnit))) (DoExpr (EMatch (EApp (EApp (EVar "planNamedIdentity") (EVar "typeNames")) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EVar "files"))) (arm (PCon "None") () (EApp (EVar "refuse") (ELit (LString "units: the program has more types or files than ids")))) (arm (PCon "Some" (PVar "identity")) () (EBlock (DoLet false false (PVar "closures") (EApp (EApp (EVar "importClosures") (EVar "entry")) (EVar "units"))) (DoLet false false (PVar "privy") (EApp (EApp (EApp (EVar "privyTo") (EFieldAccess (EVar "facts") "pfSibling")) (EVar "closures")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "units")))) (DoLet false false (PVar "run") (ERecordCreate "UnitRun" ((fa "runDir" (EVar "dir")) (fa "runRequirement" (EVar "requirement")) (fa "runProfile" (EVar "profile")) (fa "runConfig" (ERecordUpdate (EVar "config") ((fa "wholeProgram" (EVar "False")) (fa "lint" (EVar "LintNever"))))) (fa "runDomain" (EVar "domain")) (fa "runSource" (EVar "srcName")) (fa "runUnits" (EVar "units")) (fa "runEntry" (EVar "entry")) (fa "runIdentity" (EVar "identity")) (fa "runClosures" (EVar "closures")) (fa "runSorted" (EApp (EApp (EVar "sortedByClosure") (EVar "closures")) (EVar "units"))) (fa "runStore" (EVar "store")) (fa "runKeyConfig" (EVar "keyConfig")) (fa "runFiles" (EApp (EApp (EVar "omFromPairs") (EVar "files")) (EVar "omEmpty"))) (fa "runBodyLimit" (EVar "bodyLimit")) (fa "runTypeNames" (EVar "typeNames")) (fa "runFileList" (EVar "files")) (fa "runParsed" (EVar "parsed")) (fa "runPrivy" (EVar "privy")) (fa "runSubjects" (EApp (EVar "subjectsOf") (EVar "privy"))) (fa "runBrought" (EApp (EVar "broughtNames") (EVar "units"))) (fa "runBroughtParsed" (EApp (EVar "broughtNames") (EVar "parsed")))))) (DoLet false false (PVar "start") (EApp (EVar "startState") (EVar "facts"))) (DoLet false false (PVar "jobs") (EApp (EVar "unitJobs") (ELit LUnit))) (DoLet false false (PVar "filled") (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EVar "jobs") (ELit (LInt 1))) (EApp (EVar "isSome") (EVar "store"))) (EApp (EVar "not") (EApp (EVar "isRoundTrip") (ELit LUnit)))) (EApp (EApp (EApp (EApp (EVar "fillStore") (EVar "run")) (EVar "jobs")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "mid") PWild)) (EBinOp "/=" (EVar "mid") (EVar "entry")))) (EVar "units"))) (EVar "start")) (EVar "start"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (ELit (LInt 0))) (EVar "units")) (EVar "filled")))))))))
(DTypeSig false "emitFrom" (TyFun (TyCon "UnitRun") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Decl")))) (TyFun (TyCon "UnitState") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "emitFrom" ((PVar "run") PWild (PList) (PVar "state")) (EBlock (DoLet false false (PVar "listed") (EBinOp "++" (EApp (EVar "joinNl") (EApp (EVar "reverse") (EFieldAccess (EVar "state") "stFiles"))) (ELit (LString "\n")))) (DoExpr (EMatch (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EFieldAccess (EVar "run") "runDir"))) (ELit (LString "/manifest")))) (EVar "listed")) (arm (PCon "Err" (PVar "reason")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "units: no manifest written: ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "reason")))) (ELit (LString ""))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "saveRecord") (EVar "run")) (EVar "state")))))))
(DFunDef false "emitFrom" ((PVar "run") (PVar "n") (PCons (PTuple (PVar "mid") (PVar "decls")) (PVar "rest")) (PVar "state")) (EBlock (DoLet false false (PVar "weak") (EApp (EApp (EApp (EApp (EVar "weakKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "decls"))) (DoLet false false (PVar "key") (EApp (EApp (EApp (EApp (EVar "heldKey") (EVar "run")) (EVar "state")) (EVar "mid")) (EVar "weak"))) (DoExpr (EMatch (ETuple (EApp (EApp (EVar "storedUnit") (EVar "run")) (EVar "key")) (EVar "key")) (arm (PTuple (PCon "Some" (PTuple (PVar "file") (PVar "handed"))) (PCon "Some" (PVar "k"))) () (EBlock (DoLet false false (PVar "found") (EApp (EApp (EApp (EApp (EVar "withStored") (EVar "mid")) (EVar "k")) (EVar "handed")) (EVar "state"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (ERecordUpdate (EVar "found") ((fa "stFiles" (EBinOp "::" (EVar "file") (EFieldAccess (EVar "found") "stFiles"))))))))) (arm PWild ((GBool (EApp (EApp (EDictApp "any") (EVar "hasHeadBody")) (EVar "decls")))) (EApp (EVar "againWithBodies") (EVar "mid"))) (arm PWild () (EBlock (DoLet false false (PVar "visible") (EApp (EApp (EVar "visibleTo") (EVar "run")) (EVar "mid"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "readFor") (EVar "run")) (EVar "mid")) (EVar "visible")) (EVar "state")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unit ")) (EApp (EVar "$core.display") (EVar "mid"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "ready")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "lowerOne") (EVar "run")) (EApp (EVar "Some") (EVar "n"))) (ETuple (EVar "mid") (EVar "decls"))) (EVar "visible")) (EVar "weak")) (EApp (EApp (EApp (EVar "emitFrom") (EVar "run")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EVar "ready")))))))))))
