# META
source_lines=37
stages=DESUGAR,MARK
# SOURCE
-- What `<cc> --version` answers, asked once per process and compiler: a build
-- reads it to probe for the compiler, to decide on ThinLTO and to key three
-- object caches, and each clang start costs about 20 ms of CPU.

import list.{filterMap, head, lookup}
import string.{lines, stripPrefix, trimAscii}

versions : Ref (List (String, Result String (Int, String, String)))
versions = Ref []

-- The exit code, stdout and stderr of `<cc> --version`, or the spawn error.
export
ccVersion : String -> <IO> Result String (Int, String, String)
ccVersion cc = match lookup cc !versions
  Some answer => answer
  None =>
    let answer = runCommand cc ["--version"]
    versions := (cc, answer) :: !versions
    answer

-- The version text of a compiler that answered with exit code 0.
export
ccVersionText : String -> <IO> Result String String
ccVersionText cc = match ccVersion cc
  Ok (0, out, _) => Ok out
  Ok (code, _, err) => Err "\{cc} --version exited \{display code}: \{err}"
  Err e => Err e

-- The directory a clang's `--version` text says it is installed in.  Clang
-- looks there for the programs it runs, whatever else it also searches.
export
installedDir : String -> Option String
installedDir text =
  head
    (filterMap
      (line => map trimAscii (stripPrefix "InstalledDir:" line))
      (lines text))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "head" false) (mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trimAscii" false))))
(DTypeSig false "versions" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "versions" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "ccVersion" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))
(DFunDef false "ccVersion" ((PVar "cc")) (EMatch (EApp (EApp (EVar "lookup") (EVar "cc")) (EUnOp "!" (EVar "versions"))) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "--version"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "versions")) (EBinOp "::" (ETuple (EVar "cc") (EVar "answer")) (EUnOp "!" (EVar "versions"))))) (DoExpr (EVar "answer"))))))
(DTypeSig true "ccVersionText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ccVersionText" ((PVar "cc")) (EMatch (EApp (EVar "ccVersion") (EVar "cc")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " --version exited "))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig true "installedDir" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "installedDir" ((PVar "text")) (EApp (EVar "head") (EApp (EApp (EVar "filterMap") (ELam ((PVar "line")) (EApp (EApp (EVar "map") (EVar "trimAscii")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "InstalledDir:"))) (EVar "line"))))) (EApp (EVar "lines") (EVar "text")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "filterMap" false) (mem "head" false) (mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trimAscii" false))))
(DTypeSig false "versions" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "versions" () (EApp (EVar "Ref") (EListLit)))
(DTypeSig true "ccVersion" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String"))))))
(DFunDef false "ccVersion" ((PVar "cc")) (EMatch (EApp (EApp (EVar "lookup") (EVar "cc")) (EUnOp "!" (EVar "versions"))) (arm (PCon "Some" (PVar "answer")) () (EVar "answer")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "answer") (EApp (EApp (EVar "runCommand") (EVar "cc")) (EListLit (ELit (LString "--version"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "versions")) (EBinOp "::" (ETuple (EVar "cc") (EVar "answer")) (EUnOp "!" (EVar "versions"))))) (DoExpr (EVar "answer"))))))
(DTypeSig true "ccVersionText" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "ccVersionText" ((PVar "cc")) (EMatch (EApp (EVar "ccVersion") (EVar "cc")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Ok" (PTuple (PVar "code") PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "cc"))) (ELit (LString " --version exited "))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "code")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString ""))))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig true "installedDir" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "installedDir" ((PVar "text")) (EApp (EVar "head") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "line")) (EApp (EApp (EMethodRef "map") (EVar "trimAscii")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "InstalledDir:"))) (EVar "line"))))) (EApp (EVar "lines") (EVar "text")))))
