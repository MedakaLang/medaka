# META
source_lines=119
stages=DESUGAR,MARK
# SOURCE
-- Why a load failed, as a value; its text; and the diagnostic it stands for.

import frontend.ast.{Loc}
import frontend.parser.{
  ParseError,
  parseErrorLine,
  parseErrorCol,
  parseErrorMessage,
}
import support.diag_codes.{DiagCode(..)}
import driver.diagnostic_value.{DiagId(..), withCode}
import driver.parse_diag_adapter.{codedParseError}
import driver.package_graph.{ImportTarget(..), PackageError(..), faultManifests}
import list.{head}
import support.manifest.{controlsEscaped}
import support.util.{
  joinWith,
}

import driver.import_fault_text.{ImportNotes(..), importErrorText}
import driver.source_read.{sourceNotUtf8Message}
import driver.package_fault_text.{PackageNotes(..), packageErrorText}

-- Why a load failed.
--
-- `LoadMsg` is a failure that names no import: an unreadable file, an entry with no
-- module name.  `LoadNotUtf8 path` is a module whose bytes are not UTF-8 text.
--
-- `LoadParseFailed path src err` is a parse or lex error of the module at [path].  It
-- carries the text that was parsed, because an unsaved buffer may stand for the file:
-- the bytes on disk are then not the ones the error's place counts in.
--
-- `LoadUnknownModule written importer site` is an import of the entry's own package
-- that names no module, with the text of the importing file and the import's span.
-- [importer] is "" when the entry itself is what was not found.
--
-- `LoadPackages` carries every fault of the load's packages
-- (`driver/package_graph.mdk`); `LoadImport written importer target site` an
-- import that names a package but does not resolve in it, names a package the
-- importing one does not declare, or finds nothing from a module of a dependency.
-- Each also carries what its wording reads from the disk, read where the fault is
-- raised so that the message stays a pure function of the error.
public export data LoadError =
  | LoadMsg String
  | LoadNotUtf8 String
  | LoadUnknownModule String String (Option (String, Loc))
  | LoadParseFailed String String ParseError
  | LoadCycle String String (Option (String, Loc))
  | LoadTestImport String String (Option (String, Loc))
  | LoadNotImportable String String (Option (String, Loc))
  | LoadPackages (List PackageError) PackageNotes
  | LoadImport String String ImportTarget (Option (String, Loc)) ImportNotes

-- A load failure as text, for a caller that renders no span: a parse error says its
-- place itself.
export
loadErrorMessage : LoadError -> String
loadErrorMessage (LoadMsg m) = m
loadErrorMessage (LoadNotUtf8 path) = sourceNotUtf8Message path
loadErrorMessage (LoadUnknownModule written _ _) = "unknown module: \{written}"
loadErrorMessage (LoadCycle m _ _) = m
loadErrorMessage (LoadTestImport m _ _) = m
loadErrorMessage (LoadNotImportable m _ _) = m
loadErrorMessage (LoadParseFailed path _ e) =
  "\{path}:\{parseErrorLine e}:\{parseErrorCol e}: \{parseErrorMessage e}"
loadErrorMessage (LoadPackages errs notes) =
  joinWith "\n" (map (packageErrorText notes) errs)
loadErrorMessage (LoadImport written importer target _ notes) =
  controlsEscaped (importErrorText written importer target notes)

-- `loadErrorMessage` with the code the diagnostic of [err] carries.
export
codedLoadErrorMessage : LoadError -> String
codedLoadErrorMessage err = match (err, loadErrorSite "" err)
  (LoadParseFailed _ _ e, _) => codedParseError e (loadErrorMessage err)
  (_, Some (code, _, _, _, _)) => withCode (Coded code) (loadErrorMessage err)
  (_, None) => loadErrorMessage err

-- The diagnostic a load error that names an import stands for: its code, its message,
-- the file it belongs to (the importing module, else [target]), the source the loader
-- parsed for that file when it kept one, and the span of the import.  A package
-- fault belongs to the manifest at fault, with no span.  `None` for `LoadMsg` and
-- `LoadParseFailed`, which every surface renders on its own.  Every surface that
-- renders the other failures reads this, so they cannot drift apart.
export
loadErrorSite : String ->
  LoadError ->
  Option (DiagCode, String, String, Option String, Option Loc)
loadErrorSite target err = match err
  LoadUnknownModule _ path site =>
    atImport path site RModuleLoad (loadErrorMessage err)
  LoadCycle m path site => atImport path site RModuleLoad m
  LoadTestImport m path site => atImport path site RTestModuleImport m
  LoadNotImportable m path site => atImport path site RModuleLoad m
  LoadImport written path reached site notes =>
    atImport path site RModuleLoad (importErrorText written path reached notes)
  LoadPackages errs _ => Some (
    RPackageManifest,
    loadErrorMessage err,
    optionOr target (faultManifest errs),
    None,
    None,
  )
  LoadNotUtf8 path =>
    Some (RFileNotUtf8, loadErrorMessage err, path, None, None)
  LoadMsg _ | LoadParseFailed _ _ _ => None
  where
    -- An import of the module at [path]; one with no site belongs to [target].
    atImport path (Some (source, loc)) code message =
      Some (code, message, path, Some source, Some loc)
    atImport _ None code message = Some (code, message, target, None, None)

-- The manifest a list of package faults belongs to: the first fault's.  Its line is
-- in the message, and no span is given because the source of the manifest is not
-- the one the diagnostic would be rendered against.
faultManifest : List PackageError -> Option String
faultManifest errs = do
  err <- head errs
  head (faultManifests err)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "DiagId" true) (mem "withCode" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "codedParseError" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "PackageError" true) (mem "faultManifests" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "controlsEscaped" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "import_fault_text") ((mem "ImportNotes" true) (mem "importErrorText" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "sourceNotUtf8Message" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "PackageNotes" true) (mem "packageErrorText" false))))
(DData Public "LoadError" () ((variant "LoadMsg" (ConPos (TyCon "String"))) (variant "LoadNotUtf8" (ConPos (TyCon "String"))) (variant "LoadUnknownModule" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadParseFailed" (ConPos (TyCon "String") (TyCon "String") (TyCon "ParseError"))) (variant "LoadCycle" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadTestImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadNotImportable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadPackages" (ConPos (TyApp (TyCon "List") (TyCon "PackageError")) (TyCon "PackageNotes"))) (variant "LoadImport" (ConPos (TyCon "String") (TyCon "String") (TyCon "ImportTarget") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "ImportNotes")))) ())
(DTypeSig true "loadErrorMessage" (TyFun (TyCon "LoadError") (TyCon "String")))
(DFunDef false "loadErrorMessage" ((PCon "LoadMsg" (PVar "m"))) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadNotUtf8" (PVar "path"))) (EApp (EVar "sourceNotUtf8Message") (EVar "path")))
(DFunDef false "loadErrorMessage" ((PCon "LoadUnknownModule" (PVar "written") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module: ")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString ""))))
(DFunDef false "loadErrorMessage" ((PCon "LoadCycle" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadTestImport" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadNotImportable" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadParseFailed" (PVar "path") PWild (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorLine") (EVar "e")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorCol") (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))
(DFunDef false "loadErrorMessage" ((PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EApp (EVar "packageErrorText") (EVar "notes"))) (EVar "errs"))))
(DFunDef false "loadErrorMessage" ((PCon "LoadImport" (PVar "written") (PVar "importer") (PVar "target") PWild (PVar "notes"))) (EApp (EVar "controlsEscaped") (EApp (EApp (EApp (EApp (EVar "importErrorText") (EVar "written")) (EVar "importer")) (EVar "target")) (EVar "notes"))))
(DTypeSig true "codedLoadErrorMessage" (TyFun (TyCon "LoadError") (TyCon "String")))
(DFunDef false "codedLoadErrorMessage" ((PVar "err")) (EMatch (ETuple (EVar "err") (EApp (EApp (EVar "loadErrorSite") (ELit (LString ""))) (EVar "err"))) (arm (PTuple (PCon "LoadParseFailed" PWild PWild (PVar "e")) PWild) () (EApp (EApp (EVar "codedParseError") (EVar "e")) (EApp (EVar "loadErrorMessage") (EVar "err")))) (arm (PTuple PWild (PCon "Some" (PTuple (PVar "code") PWild PWild PWild PWild))) () (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EVar "code"))) (EApp (EVar "loadErrorMessage") (EVar "err")))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "loadErrorMessage") (EVar "err")))))
(DTypeSig true "loadErrorSite" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyApp (TyCon "Option") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "loadErrorSite" ((PVar "target") (PVar "err")) (ELetGroup ((lgb "atImport" (clause ((PVar "path") (PCon "Some" (PTuple (PVar "source") (PVar "loc"))) (PVar "code") (PVar "message")) (EApp (EVar "Some") (ETuple (EVar "code") (EVar "message") (EVar "path") (EApp (EVar "Some") (EVar "source")) (EApp (EVar "Some") (EVar "loc"))))) (clause (PWild (PCon "None") (PVar "code") (PVar "message")) (EApp (EVar "Some") (ETuple (EVar "code") (EVar "message") (EVar "target") (EVar "None") (EVar "None")))))) (EMatch (EVar "err") (arm (PCon "LoadUnknownModule" PWild (PVar "path") (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RModuleLoad")) (EApp (EVar "loadErrorMessage") (EVar "err")))) (arm (PCon "LoadCycle" (PVar "m") (PVar "path") (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RModuleLoad")) (EVar "m"))) (arm (PCon "LoadTestImport" (PVar "m") (PVar "path") (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RTestModuleImport")) (EVar "m"))) (arm (PCon "LoadNotImportable" (PVar "m") (PVar "path") (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RModuleLoad")) (EVar "m"))) (arm (PCon "LoadImport" (PVar "written") (PVar "path") (PVar "reached") (PVar "site") (PVar "notes")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RModuleLoad")) (EApp (EApp (EApp (EApp (EVar "importErrorText") (EVar "written")) (EVar "path")) (EVar "reached")) (EVar "notes")))) (arm (PCon "LoadPackages" (PVar "errs") PWild) () (EApp (EVar "Some") (ETuple (EVar "RPackageManifest") (EApp (EVar "loadErrorMessage") (EVar "err")) (EApp (EApp (EVar "optionOr") (EVar "target")) (EApp (EVar "faultManifest") (EVar "errs"))) (EVar "None") (EVar "None")))) (arm (PCon "LoadNotUtf8" (PVar "path")) () (EApp (EVar "Some") (ETuple (EVar "RFileNotUtf8") (EApp (EVar "loadErrorMessage") (EVar "err")) (EVar "path") (EVar "None") (EVar "None")))) (arm (POr (PCon "LoadMsg" PWild) (PCon "LoadParseFailed" PWild PWild PWild)) () (EVar "None")))))
(DTypeSig false "faultManifest" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "faultManifest" ((PVar "errs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EVar "errs"))) (ELam ((PVar "err")) (EApp (EVar "head") (EApp (EVar "faultManifests") (EVar "err"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "ParseError" false) (mem "parseErrorLine" false) (mem "parseErrorCol" false) (mem "parseErrorMessage" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "DiagId" true) (mem "withCode" false))))
(DUse false (UseGroup ("driver" "parse_diag_adapter") ((mem "codedParseError" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "ImportTarget" true) (mem "PackageError" true) (mem "faultManifests" false))))
(DUse false (UseGroup ("list") ((mem "head" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "controlsEscaped" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false))))
(DUse false (UseGroup ("driver" "import_fault_text") ((mem "ImportNotes" true) (mem "importErrorText" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "sourceNotUtf8Message" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "PackageNotes" true) (mem "packageErrorText" false))))
(DData Public "LoadError" () ((variant "LoadMsg" (ConPos (TyCon "String"))) (variant "LoadNotUtf8" (ConPos (TyCon "String"))) (variant "LoadUnknownModule" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadParseFailed" (ConPos (TyCon "String") (TyCon "String") (TyCon "ParseError"))) (variant "LoadCycle" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadTestImport" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadNotImportable" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))))) (variant "LoadPackages" (ConPos (TyApp (TyCon "List") (TyCon "PackageError")) (TyCon "PackageNotes"))) (variant "LoadImport" (ConPos (TyCon "String") (TyCon "String") (TyCon "ImportTarget") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Loc"))) (TyCon "ImportNotes")))) ())
(DTypeSig true "loadErrorMessage" (TyFun (TyCon "LoadError") (TyCon "String")))
(DFunDef false "loadErrorMessage" ((PCon "LoadMsg" (PVar "m"))) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadNotUtf8" (PVar "path"))) (EApp (EVar "sourceNotUtf8Message") (EVar "path")))
(DFunDef false "loadErrorMessage" ((PCon "LoadUnknownModule" (PVar "written") PWild PWild)) (EBinOp "++" (EBinOp "++" (ELit (LString "unknown module: ")) (EApp (EVar "$core.display") (EVar "written"))) (ELit (LString ""))))
(DFunDef false "loadErrorMessage" ((PCon "LoadCycle" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadTestImport" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadNotImportable" (PVar "m") PWild PWild)) (EVar "m"))
(DFunDef false "loadErrorMessage" ((PCon "LoadParseFailed" (PVar "path") PWild (PVar "e"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorLine") (EVar "e")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorCol") (EVar "e")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "parseErrorMessage") (EVar "e")))) (ELit (LString ""))))
(DFunDef false "loadErrorMessage" ((PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EApp (EApp (EVar "joinWith") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "packageErrorText") (EVar "notes"))) (EVar "errs"))))
(DFunDef false "loadErrorMessage" ((PCon "LoadImport" (PVar "written") (PVar "importer") (PVar "target") PWild (PVar "notes"))) (EApp (EVar "controlsEscaped") (EApp (EApp (EApp (EApp (EVar "importErrorText") (EVar "written")) (EVar "importer")) (EVar "target")) (EVar "notes"))))
(DTypeSig true "codedLoadErrorMessage" (TyFun (TyCon "LoadError") (TyCon "String")))
(DFunDef false "codedLoadErrorMessage" ((PVar "err")) (EMatch (ETuple (EVar "err") (EApp (EApp (EVar "loadErrorSite") (ELit (LString ""))) (EVar "err"))) (arm (PTuple (PCon "LoadParseFailed" PWild PWild (PVar "e")) PWild) () (EApp (EApp (EVar "codedParseError") (EVar "e")) (EApp (EVar "loadErrorMessage") (EVar "err")))) (arm (PTuple PWild (PCon "Some" (PTuple (PVar "code") PWild PWild PWild PWild))) () (EApp (EApp (EVar "withCode") (EApp (EVar "Coded") (EVar "code"))) (EApp (EVar "loadErrorMessage") (EVar "err")))) (arm (PTuple PWild (PCon "None")) () (EApp (EVar "loadErrorMessage") (EVar "err")))))
(DTypeSig true "loadErrorSite" (TyFun (TyCon "String") (TyFun (TyCon "LoadError") (TyApp (TyCon "Option") (TyTuple (TyCon "DiagCode") (TyCon "String") (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyCon "Option") (TyCon "Loc")))))))
(DFunDef false "loadErrorSite" ((PVar "target") (PVar "err")) (ELetGroup ((lgb "atImport" (clause ((PVar "path") (PCon "Some" (PTuple (PVar "source") (PVar "loc"))) (PVar "code") (PVar "message")) (EApp (EVar "Some") (ETuple (EVar "code") (EVar "message") (EVar "path") (EApp (EVar "Some") (EVar "source")) (EApp (EVar "Some") (EVar "loc"))))) (clause (PWild (PCon "None") (PVar "code") (PVar "message")) (EApp (EVar "Some") (ETuple (EVar "code") (EVar "message") (EVar "target") (EVar "None") (EVar "None")))))) (EMatch (EVar "err") (arm (PCon "LoadUnknownModule" PWild (PVar "path") (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RModuleLoad")) (EApp (EVar "loadErrorMessage") (EVar "err")))) (arm (PCon "LoadCycle" (PVar "m") (PVar "path") (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RModuleLoad")) (EVar "m"))) (arm (PCon "LoadTestImport" (PVar "m") (PVar "path") (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RTestModuleImport")) (EVar "m"))) (arm (PCon "LoadNotImportable" (PVar "m") (PVar "path") (PVar "site")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RModuleLoad")) (EVar "m"))) (arm (PCon "LoadImport" (PVar "written") (PVar "path") (PVar "reached") (PVar "site") (PVar "notes")) () (EApp (EApp (EApp (EApp (EVar "atImport") (EVar "path")) (EVar "site")) (EVar "RModuleLoad")) (EApp (EApp (EApp (EApp (EVar "importErrorText") (EVar "written")) (EVar "path")) (EVar "reached")) (EVar "notes")))) (arm (PCon "LoadPackages" (PVar "errs") PWild) () (EApp (EVar "Some") (ETuple (EVar "RPackageManifest") (EApp (EVar "loadErrorMessage") (EVar "err")) (EApp (EApp (EVar "optionOr") (EVar "target")) (EApp (EVar "faultManifest") (EVar "errs"))) (EVar "None") (EVar "None")))) (arm (PCon "LoadNotUtf8" (PVar "path")) () (EApp (EVar "Some") (ETuple (EVar "RFileNotUtf8") (EApp (EVar "loadErrorMessage") (EVar "err")) (EVar "path") (EVar "None") (EVar "None")))) (arm (POr (PCon "LoadMsg" PWild) (PCon "LoadParseFailed" PWild PWild PWild)) () (EVar "None")))))
(DTypeSig false "faultManifest" (TyFun (TyApp (TyCon "List") (TyCon "PackageError")) (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "faultManifest" ((PVar "errs")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "head") (EVar "errs"))) (ELam ((PVar "err")) (EApp (EVar "head") (EApp (EVar "faultManifests") (EVar "err"))))))
