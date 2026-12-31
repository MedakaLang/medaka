# META
source_lines=31
stages=DESUGAR,MARK
# SOURCE
-- The requirements of a load's packages that its root manifest replaced, as the
-- notes every surface prints.

import support.path.{dirOf}
import driver.package_graph.{DepLine(..), PackageGraph, rootOverrides}

import driver.package_fault_text.{sourceText, lineRef}
import driver.package_names.{packageNameIn}

-- A requirement of a package that the root manifest replaced, worded for every
-- surface that prints it: the manifest that holds the requirement and its
-- line, which a diagnostic is attributed to, and the whole note.
public export data OverrideNote = OverrideNote {
  onFile : String,
  onLine : Int,
  onText : String,
}

-- The notes of the requirements the root manifest of [graph] replaced.  The
-- package's name is read from its manifest, as the wording of a fault reads it.
export
overrideNotesOf : PackageGraph -> <IO> List OverrideNote
overrideNotesOf graph = map overrideNote (rootOverrides graph)

overrideNote : (DepLine, DepLine) -> <IO> OverrideNote
overrideNote (replaced, chosen) = OverrideNote {
  onFile = replaced.dlManifest,
  onLine = replaced.dlLine,
  onText =
    "\{lineRef replaced}: note: dependency `\{replaced.dlName}` of `\{packageNameIn (dirOf replaced.dlManifest)}` (`\{sourceText replaced}`) is replaced by the root manifest's `\{chosen.dlName} = \"\{chosen.dlPath}\"` (\{lineRef chosen}).",
}
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "PackageGraph" false) (mem "rootOverrides" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "sourceText" false) (mem "lineRef" false))))
(DUse false (UseGroup ("driver" "package_names") ((mem "packageNameIn" false))))
(DData Public "OverrideNote" () ((variant "OverrideNote" (ConNamed (field "onFile" (TyCon "String")) (field "onLine" (TyCon "Int")) (field "onText" (TyCon "String"))))) ())
(DTypeSig true "overrideNotesOf" (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "OverrideNote")))))
(DFunDef false "overrideNotesOf" ((PVar "graph")) (EApp (EApp (EVar "map") (EVar "overrideNote")) (EApp (EVar "rootOverrides") (EVar "graph"))))
(DTypeSig false "overrideNote" (TyFun (TyTuple (TyCon "DepLine") (TyCon "DepLine")) (TyEffect ("IO") None (TyCon "OverrideNote"))))
(DFunDef false "overrideNote" ((PTuple (PVar "replaced") (PVar "chosen"))) (ERecordCreate "OverrideNote" ((fa "onFile" (EFieldAccess (EVar "replaced") "dlManifest")) (fa "onLine" (EFieldAccess (EVar "replaced") "dlLine")) (fa "onText" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "replaced")))) (ELit (LString ": note: dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "replaced") "dlName"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EVar "replaced") "dlManifest"))))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EApp (EVar "sourceText") (EVar "replaced")))) (ELit (LString "`) is replaced by the root manifest's `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "chosen") "dlName"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "chosen") "dlPath"))) (ELit (LString "\"` ("))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "chosen")))) (ELit (LString ").")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "PackageGraph" false) (mem "rootOverrides" false))))
(DUse false (UseGroup ("driver" "package_fault_text") ((mem "sourceText" false) (mem "lineRef" false))))
(DUse false (UseGroup ("driver" "package_names") ((mem "packageNameIn" false))))
(DData Public "OverrideNote" () ((variant "OverrideNote" (ConNamed (field "onFile" (TyCon "String")) (field "onLine" (TyCon "Int")) (field "onText" (TyCon "String"))))) ())
(DTypeSig true "overrideNotesOf" (TyFun (TyCon "PackageGraph") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "OverrideNote")))))
(DFunDef false "overrideNotesOf" ((PVar "graph")) (EApp (EApp (EMethodRef "map") (EVar "overrideNote")) (EApp (EVar "rootOverrides") (EVar "graph"))))
(DTypeSig false "overrideNote" (TyFun (TyTuple (TyCon "DepLine") (TyCon "DepLine")) (TyEffect ("IO") None (TyCon "OverrideNote"))))
(DFunDef false "overrideNote" ((PTuple (PVar "replaced") (PVar "chosen"))) (ERecordCreate "OverrideNote" ((fa "onFile" (EFieldAccess (EVar "replaced") "dlManifest")) (fa "onLine" (EFieldAccess (EVar "replaced") "dlLine")) (fa "onText" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "replaced")))) (ELit (LString ": note: dependency `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "replaced") "dlName"))) (ELit (LString "` of `"))) (EApp (EVar "$core.display") (EApp (EVar "packageNameIn") (EApp (EVar "dirOf") (EFieldAccess (EVar "replaced") "dlManifest"))))) (ELit (LString "` (`"))) (EApp (EVar "$core.display") (EApp (EVar "sourceText") (EVar "replaced")))) (ELit (LString "`) is replaced by the root manifest's `"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "chosen") "dlName"))) (ELit (LString " = \""))) (EApp (EVar "$core.display") (EFieldAccess (EVar "chosen") "dlPath"))) (ELit (LString "\"` ("))) (EApp (EVar "$core.display") (EApp (EVar "lineRef") (EVar "chosen")))) (ELit (LString ").")))))))
