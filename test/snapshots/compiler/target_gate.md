# META
source_lines=149
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/target_gate.mdk — the selected profile's refusal of a program
-- a check drive accepted, for every verb and tool that checks one: `check`
-- (text and `--json`), `medaka test`, the language server and `medaka mcp`,
-- and of the entry `manifest` and `check-policy` read a row from.
--
-- The rules are `tools/target_check.mdk`'s.  This module reads their inputs off
-- the drive that typechecked the program and folds a refusal into each shape a
-- caller reports in.

import driver.diagnostics.{
  FileDiags(..), CheckDrive(..), Diag, diagIsError, pushDiags
}
import driver.diag_text.{readFileSafe}
import driver.diag_report.{relDiagPath}
import driver.check_json.{CheckJson(..)}
import driver.interface_files.{PreludeInputs(..)}
import driver.main_autoprint.{entryDeclaresMain, shouldAutoPrintMain}
import frontend.desugar_cache.{desugaredPrelude}
import support.path.{dirOf}
import support.util.{joinNl, lookupAssoc}
import tools.check_policy.{TargetInputs(..), effectModules, namedOutputs}
import tools.target_check.{
  foldTargetDiags, ppTargetDiag, targetDiagFile, targetRefusal
}
import types.target_profile.{selectedProfile}
import types.tc_types.{DriveOutputs(..)}
import list.{last}

-- The selected profile's refusals of a typechecked program: the prelude
-- sources, the entry's file, each module's file as the report names it, and the
-- drive.  `[]` under no profile.
export type TargetJudge = PreludeInputs -> String -> List (String, String) -> CheckDrive -> <IO> List Diag

-- `check`'s verdict.  An entry with no `main` is refused.
export
checkTargetRefusal : TargetJudge
checkTargetRefusal prelude target paths drive = match !selectedProfile
  None => []
  Some profile =>
    targetRefusal profile target paths (targetInputs prelude drive)

-- The verdict on the entry [fn] of [target] whose row `manifest` prints and
-- `check-policy` judges, as `check` prints it, or `None`.  The profile judges
-- the program a run starts, so only `main` is judged: a target `check`
-- refuses has no row to grant.
export
entryRowRefusal : String ->
  String ->
  List (String, String) ->
  TargetInputs ->
  <IO> Option String
entryRowRefusal fn target paths inputs = match !selectedProfile
  Some profile if fn
    == "main" => match targetRefusal profile target paths inputs
    [] => None
    ds => Some (joinNl (map (ppTargetDiag target (readFileSafe target)) ds))
  _ => None

-- The verdict of a tool that is handed any file of a project.  A library or a
-- test file declares no `main`, so it is no program the profile could refuse.
export
entryTargetRefusal : TargetJudge
entryTargetRefusal prelude target paths drive =
  if entryDeclaresMain drive.cdMods then
    checkTargetRefusal prelude target paths drive
  else
    []

-- The target verdict's inputs, off a check drive: `shouldAutoPrintMain` reads
-- the drive's outputs for its `main` type.  The preludes are the memoized trees
-- the drive read.
targetInputs : PreludeInputs -> CheckDrive -> TargetInputs
targetInputs prelude drive =
  let core = desugaredPrelude prelude.pnCoreSrc
  let named = effectModules drive.cdMods
  let printed =
    if shouldAutoPrintMain drive.cdOutputs.doEntryOutcome core drive.cdMods then
      lookupAssoc "println" drive.cdCoreSchemes
    else
      None
  TargetInputs {
    tiSchemes = drive.cdEntrySchemes ++ drive.cdCoreSchemes,
    tiEntryDecls = match last drive.cdMods
      Some (_, decls) => decls
      None => [],
    tiAutoPrintCall = printed,
    tiCore = core,
    tiModules = drive.cdMods,
    tiRuntime = desugaredPrelude prelude.pnRuntimeSrc,
    tiOutputs = namedOutputs named drive.cdMods drive.cdOutputs,
    tiEffectModules = named,
    tiStdlibOwned = drive.cdStdlibOwned,
    tiModuleSchemes = drive.cdModuleSchemes,
  }

-- [buckets], the diagnostics by file of a check of [target], with
-- `entryTargetRefusal`'s verdict on [drive] in the file it is located in.  A
-- check that found an error is its own verdict, and no target is judged.
export
withTargetRefusal : PreludeInputs ->
  String ->
  Option CheckDrive ->
  List (String, List Diag) ->
  <IO> List (String, List Diag)
withTargetRefusal prelude target (Some drive) buckets
  | not (any (b => any diagIsError (snd b)) buckets) =
    fold
      (acc d => pushDiags (targetDiagFile target d) [d] acc)
      buckets
      (entryTargetRefusal prelude target drive.cdPaths drive)
withTargetRefusal _ _ _ buckets = buckets

-- [judge]'s refusal folded into the entry's file of a JSON report that holds no
-- error, or `None` when it admits the program.  A check that found no error
-- always has a drive; a missing one is a bug here.
export
checkTargetJson : TargetJudge ->
  PreludeInputs ->
  String ->
  CheckJson ->
  Option CheckDrive ->
  <IO> Option CheckJson
checkTargetJson judge prelude target cj drive = do
  _ <- !selectedProfile
  match drive
    None => panic "a clean check under a target profile left no drive to judge"
    Some dr =>
      let paths =
        map
          ((mid, path) => (mid, reportKey prelude.pnStdlibDir cj path))
          dr.cdPaths
      match (judge prelude target paths dr, cj)
        ([], _) => None
        (ds, CjParts entry files) =>
          Some
            (CjParts
              entry
              (foldTargetDiags entry (readFileSafe entry) ds files))
        _ => None

-- A module's file as the report spells it: verbatim when the report has a row
-- for it, else relative to the root a multi-module report strips.
reportKey : String -> CheckJson -> String -> String
reportKey stdlibDir (CjParts _ files) path =
  if any (file => file.path == path) files then
    path
  else
    relDiagPath (dirOf stdlibDir) path
reportKey _ _ path = path
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "CheckDrive" true) (mem "Diag" false) (mem "diagIsError" false) (mem "pushDiags" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "relDiagPath" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckJson" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "entryDeclaresMain" false) (mem "shouldAutoPrintMain" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "TargetInputs" true) (mem "effectModules" false) (mem "namedOutputs" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "foldTargetDiags" false) (mem "ppTargetDiag" false) (mem "targetDiagFile" false) (mem "targetRefusal" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DTypeAlias true "TargetJudge" () (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CheckDrive") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DTypeSig true "checkTargetRefusal" (TyCon "TargetJudge"))
(DFunDef false "checkTargetRefusal" ((PVar "prelude") (PVar "target") (PVar "paths") (PVar "drive")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "profile")) () (EApp (EApp (EApp (EApp (EVar "targetRefusal") (EVar "profile")) (EVar "target")) (EVar "paths")) (EApp (EApp (EVar "targetInputs") (EVar "prelude")) (EVar "drive"))))))
(DTypeSig true "entryRowRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "entryRowRefusal" ((PVar "fn") (PVar "target") (PVar "paths") (PVar "inputs")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "profile")) ((GBool (EBinOp "==" (EVar "fn") (ELit (LString "main"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "targetRefusal") (EVar "profile")) (EVar "target")) (EVar "paths")) (EVar "inputs")) (arm (PList) () (EVar "None")) (arm (PVar "ds") () (EApp (EVar "Some") (EApp (EVar "joinNl") (EApp (EApp (EVar "map") (EApp (EApp (EVar "ppTargetDiag") (EVar "target")) (EApp (EVar "readFileSafe") (EVar "target")))) (EVar "ds"))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "entryTargetRefusal" (TyCon "TargetJudge"))
(DFunDef false "entryTargetRefusal" ((PVar "prelude") (PVar "target") (PVar "paths") (PVar "drive")) (EIf (EApp (EVar "entryDeclaresMain") (EFieldAccess (EVar "drive") "cdMods")) (EApp (EApp (EApp (EApp (EVar "checkTargetRefusal") (EVar "prelude")) (EVar "target")) (EVar "paths")) (EVar "drive")) (EListLit)))
(DTypeSig false "targetInputs" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "CheckDrive") (TyCon "TargetInputs"))))
(DFunDef false "targetInputs" ((PVar "prelude") (PVar "drive")) (EBlock (DoLet false false (PVar "core") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc"))) (DoLet false false (PVar "named") (EApp (EVar "effectModules") (EFieldAccess (EVar "drive") "cdMods"))) (DoLet false false (PVar "printed") (EIf (EApp (EApp (EApp (EVar "shouldAutoPrintMain") (EFieldAccess (EFieldAccess (EVar "drive") "cdOutputs") "doEntryOutcome")) (EVar "core")) (EFieldAccess (EVar "drive") "cdMods")) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "println"))) (EFieldAccess (EVar "drive") "cdCoreSchemes")) (EVar "None"))) (DoExpr (ERecordCreate "TargetInputs" ((fa "tiSchemes" (EBinOp "++" (EFieldAccess (EVar "drive") "cdEntrySchemes") (EFieldAccess (EVar "drive") "cdCoreSchemes"))) (fa "tiEntryDecls" (EMatch (EApp (EVar "last") (EFieldAccess (EVar "drive") "cdMods")) (arm (PCon "Some" (PTuple PWild (PVar "decls"))) () (EVar "decls")) (arm (PCon "None") () (EListLit)))) (fa "tiAutoPrintCall" (EVar "printed")) (fa "tiCore" (EVar "core")) (fa "tiModules" (EFieldAccess (EVar "drive") "cdMods")) (fa "tiRuntime" (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnRuntimeSrc"))) (fa "tiOutputs" (EApp (EApp (EApp (EVar "namedOutputs") (EVar "named")) (EFieldAccess (EVar "drive") "cdMods")) (EFieldAccess (EVar "drive") "cdOutputs"))) (fa "tiEffectModules" (EVar "named")) (fa "tiStdlibOwned" (EFieldAccess (EVar "drive") "cdStdlibOwned")) (fa "tiModuleSchemes" (EFieldAccess (EVar "drive") "cdModuleSchemes")))))))
(DTypeSig true "withTargetRefusal" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "CheckDrive")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "withTargetRefusal" ((PVar "prelude") (PVar "target") (PCon "Some" (PVar "drive")) (PVar "buckets")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "any") (ELam ((PVar "b")) (EApp (EApp (EVar "any") (EVar "diagIsError")) (EApp (EVar "snd") (EVar "b"))))) (EVar "buckets"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "d")) (EApp (EApp (EApp (EVar "pushDiags") (EApp (EApp (EVar "targetDiagFile") (EVar "target")) (EVar "d"))) (EListLit (EVar "d"))) (EVar "acc")))) (EVar "buckets")) (EApp (EApp (EApp (EApp (EVar "entryTargetRefusal") (EVar "prelude")) (EVar "target")) (EFieldAccess (EVar "drive") "cdPaths")) (EVar "drive"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "withTargetRefusal" (PWild PWild PWild (PVar "buckets")) (EVar "buckets"))
(DTypeSig true "checkTargetJson" (TyFun (TyCon "TargetJudge") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "CheckJson") (TyFun (TyApp (TyCon "Option") (TyCon "CheckDrive")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "CheckJson")))))))))
(DFunDef false "checkTargetJson" ((PVar "judge") (PVar "prelude") (PVar "target") (PVar "cj") (PVar "drive")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam (PWild) (EMatch (EVar "drive") (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "a clean check under a target profile left no drive to judge")))) (arm (PCon "Some" (PVar "dr")) () (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ETuple (EVar "mid") (EApp (EApp (EApp (EVar "reportKey") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "cj")) (EVar "path"))))) (EFieldAccess (EVar "dr") "cdPaths"))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EApp (EVar "judge") (EVar "prelude")) (EVar "target")) (EVar "paths")) (EVar "dr")) (EVar "cj")) (arm (PTuple (PList) PWild) () (EVar "None")) (arm (PTuple (PVar "ds") (PCon "CjParts" (PVar "entry") (PVar "files"))) () (EApp (EVar "Some") (EApp (EApp (EVar "CjParts") (EVar "entry")) (EApp (EApp (EApp (EApp (EVar "foldTargetDiags") (EVar "entry")) (EApp (EVar "readFileSafe") (EVar "entry"))) (EVar "ds")) (EVar "files"))))) (arm PWild () (EVar "None"))))))))))
(DTypeSig false "reportKey" (TyFun (TyCon "String") (TyFun (TyCon "CheckJson") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "reportKey" ((PVar "stdlibDir") (PCon "CjParts" PWild (PVar "files")) (PVar "path")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "file")) (EBinOp "==" (EFieldAccess (EVar "file") "path") (EVar "path")))) (EVar "files")) (EVar "path") (EApp (EApp (EVar "relDiagPath") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EVar "path"))))
(DFunDef false "reportKey" (PWild PWild (PVar "path")) (EVar "path"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "FileDiags" true) (mem "CheckDrive" true) (mem "Diag" false) (mem "diagIsError" false) (mem "pushDiags" false))))
(DUse false (UseGroup ("driver" "diag_text") ((mem "readFileSafe" false))))
(DUse false (UseGroup ("driver" "diag_report") ((mem "relDiagPath" false))))
(DUse false (UseGroup ("driver" "check_json") ((mem "CheckJson" true))))
(DUse false (UseGroup ("driver" "interface_files") ((mem "PreludeInputs" true))))
(DUse false (UseGroup ("driver" "main_autoprint") ((mem "entryDeclaresMain" false) (mem "shouldAutoPrintMain" false))))
(DUse false (UseGroup ("frontend" "desugar_cache") ((mem "desugaredPrelude" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinNl" false) (mem "lookupAssoc" false))))
(DUse false (UseGroup ("tools" "check_policy") ((mem "TargetInputs" true) (mem "effectModules" false) (mem "namedOutputs" false))))
(DUse false (UseGroup ("tools" "target_check") ((mem "foldTargetDiags" false) (mem "ppTargetDiag" false) (mem "targetDiagFile" false) (mem "targetRefusal" false))))
(DUse false (UseGroup ("types" "target_profile") ((mem "selectedProfile" false))))
(DUse false (UseGroup ("types" "tc_types") ((mem "DriveOutputs" true))))
(DUse false (UseGroup ("list") ((mem "last" false))))
(DTypeAlias true "TargetJudge" () (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "CheckDrive") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Diag"))))))))
(DTypeSig true "checkTargetRefusal" (TyCon "TargetJudge"))
(DFunDef false "checkTargetRefusal" ((PVar "prelude") (PVar "target") (PVar "paths") (PVar "drive")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "profile")) () (EApp (EApp (EApp (EApp (EVar "targetRefusal") (EVar "profile")) (EVar "target")) (EVar "paths")) (EApp (EApp (EVar "targetInputs") (EVar "prelude")) (EVar "drive"))))))
(DTypeSig true "entryRowRefusal" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyFun (TyCon "TargetInputs") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))))
(DFunDef false "entryRowRefusal" ((PVar "fn") (PVar "target") (PVar "paths") (PVar "inputs")) (EMatch (EUnOp "!" (EVar "selectedProfile")) (arm (PCon "Some" (PVar "profile")) ((GBool (EBinOp "==" (EVar "fn") (ELit (LString "main"))))) (EMatch (EApp (EApp (EApp (EApp (EVar "targetRefusal") (EVar "profile")) (EVar "target")) (EVar "paths")) (EVar "inputs")) (arm (PList) () (EVar "None")) (arm (PVar "ds") () (EApp (EVar "Some") (EApp (EVar "joinNl") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "ppTargetDiag") (EVar "target")) (EApp (EVar "readFileSafe") (EVar "target")))) (EVar "ds"))))))) (arm PWild () (EVar "None"))))
(DTypeSig true "entryTargetRefusal" (TyCon "TargetJudge"))
(DFunDef false "entryTargetRefusal" ((PVar "prelude") (PVar "target") (PVar "paths") (PVar "drive")) (EIf (EApp (EVar "entryDeclaresMain") (EFieldAccess (EVar "drive") "cdMods")) (EApp (EApp (EApp (EApp (EVar "checkTargetRefusal") (EVar "prelude")) (EVar "target")) (EVar "paths")) (EVar "drive")) (EListLit)))
(DTypeSig false "targetInputs" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "CheckDrive") (TyCon "TargetInputs"))))
(DFunDef false "targetInputs" ((PVar "prelude") (PVar "drive")) (EBlock (DoLet false false (PVar "core") (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnCoreSrc"))) (DoLet false false (PVar "named") (EApp (EVar "effectModules") (EFieldAccess (EVar "drive") "cdMods"))) (DoLet false false (PVar "printed") (EIf (EApp (EApp (EApp (EVar "shouldAutoPrintMain") (EFieldAccess (EFieldAccess (EVar "drive") "cdOutputs") "doEntryOutcome")) (EVar "core")) (EFieldAccess (EVar "drive") "cdMods")) (EApp (EApp (EVar "lookupAssoc") (ELit (LString "println"))) (EFieldAccess (EVar "drive") "cdCoreSchemes")) (EVar "None"))) (DoExpr (ERecordCreate "TargetInputs" ((fa "tiSchemes" (EBinOp "++" (EFieldAccess (EVar "drive") "cdEntrySchemes") (EFieldAccess (EVar "drive") "cdCoreSchemes"))) (fa "tiEntryDecls" (EMatch (EApp (EVar "last") (EFieldAccess (EVar "drive") "cdMods")) (arm (PCon "Some" (PTuple PWild (PVar "decls"))) () (EVar "decls")) (arm (PCon "None") () (EListLit)))) (fa "tiAutoPrintCall" (EVar "printed")) (fa "tiCore" (EVar "core")) (fa "tiModules" (EFieldAccess (EVar "drive") "cdMods")) (fa "tiRuntime" (EApp (EVar "desugaredPrelude") (EFieldAccess (EVar "prelude") "pnRuntimeSrc"))) (fa "tiOutputs" (EApp (EApp (EApp (EVar "namedOutputs") (EVar "named")) (EFieldAccess (EVar "drive") "cdMods")) (EFieldAccess (EVar "drive") "cdOutputs"))) (fa "tiEffectModules" (EVar "named")) (fa "tiStdlibOwned" (EFieldAccess (EVar "drive") "cdStdlibOwned")) (fa "tiModuleSchemes" (EFieldAccess (EVar "drive") "cdModuleSchemes")))))))
(DTypeSig true "withTargetRefusal" (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "CheckDrive")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag")))) (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "Diag"))))))))))
(DFunDef false "withTargetRefusal" ((PVar "prelude") (PVar "target") (PCon "Some" (PVar "drive")) (PVar "buckets")) (EIf (EApp (EVar "not") (EApp (EApp (EDictApp "any") (ELam ((PVar "b")) (EApp (EApp (EDictApp "any") (EVar "diagIsError")) (EApp (EVar "snd") (EVar "b"))))) (EVar "buckets"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "d")) (EApp (EApp (EApp (EVar "pushDiags") (EApp (EApp (EVar "targetDiagFile") (EVar "target")) (EVar "d"))) (EListLit (EVar "d"))) (EVar "acc")))) (EVar "buckets")) (EApp (EApp (EApp (EApp (EVar "entryTargetRefusal") (EVar "prelude")) (EVar "target")) (EFieldAccess (EVar "drive") "cdPaths")) (EVar "drive"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "withTargetRefusal" (PWild PWild PWild (PVar "buckets")) (EVar "buckets"))
(DTypeSig true "checkTargetJson" (TyFun (TyCon "TargetJudge") (TyFun (TyCon "PreludeInputs") (TyFun (TyCon "String") (TyFun (TyCon "CheckJson") (TyFun (TyApp (TyCon "Option") (TyCon "CheckDrive")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "CheckJson")))))))))
(DFunDef false "checkTargetJson" ((PVar "judge") (PVar "prelude") (PVar "target") (PVar "cj") (PVar "drive")) (EApp (EApp (EVar "$core.andThen") (EUnOp "!" (EVar "selectedProfile"))) (ELam (PWild) (EMatch (EVar "drive") (arm (PCon "None") () (EApp (EVar "panic") (ELit (LString "a clean check under a target profile left no drive to judge")))) (arm (PCon "Some" (PVar "dr")) () (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "mid") (PVar "path"))) (ETuple (EVar "mid") (EApp (EApp (EApp (EVar "reportKey") (EFieldAccess (EVar "prelude") "pnStdlibDir")) (EVar "cj")) (EVar "path"))))) (EFieldAccess (EVar "dr") "cdPaths"))) (DoExpr (EMatch (ETuple (EApp (EApp (EApp (EApp (EVar "judge") (EVar "prelude")) (EVar "target")) (EVar "paths")) (EVar "dr")) (EVar "cj")) (arm (PTuple (PList) PWild) () (EVar "None")) (arm (PTuple (PVar "ds") (PCon "CjParts" (PVar "entry") (PVar "files"))) () (EApp (EVar "Some") (EApp (EApp (EVar "CjParts") (EVar "entry")) (EApp (EApp (EApp (EApp (EVar "foldTargetDiags") (EVar "entry")) (EApp (EVar "readFileSafe") (EVar "entry"))) (EVar "ds")) (EVar "files"))))) (arm PWild () (EVar "None"))))))))))
(DTypeSig false "reportKey" (TyFun (TyCon "String") (TyFun (TyCon "CheckJson") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "reportKey" ((PVar "stdlibDir") (PCon "CjParts" PWild (PVar "files")) (PVar "path")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "file")) (EBinOp "==" (EFieldAccess (EVar "file") "path") (EVar "path")))) (EVar "files")) (EVar "path") (EApp (EApp (EVar "relDiagPath") (EApp (EVar "dirOf") (EVar "stdlibDir"))) (EVar "path"))))
(DFunDef false "reportKey" (PWild PWild (PVar "path")) (EVar "path"))
