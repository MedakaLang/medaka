# META
source_lines=63
stages=DESUGAR,MARK
# SOURCE
-- Where this medaka is installed, from its environment or its own executable's directory.

import list.{unique}
import support.util.{envOr, joinWith}
import support.path.{dirOf, joinPath, canonicalOrSelf}

-- The running executable's directory.  `make medaka` puts `./medaka`, `./medaka_emitter` and
-- `stdlib/` side by side, and an installed copy keeps that layout, so this directory stands for
-- MEDAKA_ROOT when the environment does not name one.
exeDir : Unit -> <IO> String
exeDir () = dirOf (executablePath ())

-- The emitter a build starts, as a program and its first arguments: what
-- `MEDAKA_EMITTER` names, else `medaka_emitter` beside the running executable, else
-- [medaka], which is the emitter when `MEDAKA_EMITTER_MODE=1` starts it.  [medaka] is a
-- `medaka`: a test or a probe that links these modules is not one, and would start
-- itself again.
export
emitterCommand : String -> <IO> (String, List String)
emitterCommand medaka = match envOr "MEDAKA_EMITTER" ""
  "" =>
    let beside = joinPath (exeDir ()) "medaka_emitter"
    if fileExists beside then
      (beside, [])
    else
      ("env", ["MEDAKA_EMITTER_MODE=1", medaka])
  named => (named, [])

-- The medaka install's root: `MEDAKA_ROOT`, or when that is unset or empty the
-- running binary's own directory.
export
installedRoot : Unit -> <IO> String
installedRoot () = envOr "MEDAKA_ROOT" (exeDir ())

-- What the prelude is read from, under an install's root.
export
libraryFiles : List String
libraryFiles = ["stdlib/runtime.mdk", "stdlib/core.mdk"]

-- Why [user] cannot run from the install's root [root]: the first of [files], paths
-- under it, that is not there.
export
rootFault : String -> String -> List String -> <IO> Option String
rootFault user root files =
  let dirs = unique (map (file => "`\{dirOf file}/`") files)
  map
    (missing =>
      "\{rootNamed root} has no \{missing}; \{user} needs a root that holds \{joinWith " and " dirs}")
    (find (file => not (fileExists (joinPath root file))) files)

-- [root] as a message names it, with what chose it.
export
rootNamed : String -> <IO> String
rootNamed root =
  if envOr "MEDAKA_ROOT" "" == root then
    "MEDAKA_ROOT=\{root}"
  else
    "this medaka's directory, \{root},"

-- The canonical stdlib directory of the medaka install.
export
installedStdlib : Unit -> <IO> String
installedStdlib () = joinPath (canonicalOrSelf (installedRoot ())) "stdlib"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinWith" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DTypeSig false "exeDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "exeDir" ((PLit LUnit)) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "emitterCommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitterCommand" ((PVar "medaka")) (EMatch (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (ELit (LString ""))) (arm (PLit (LString "")) () (EBlock (DoLet false false (PVar "beside") (EApp (EApp (EVar "joinPath") (EApp (EVar "exeDir") (ELit LUnit))) (ELit (LString "medaka_emitter")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "beside")) (ETuple (EVar "beside") (EListLit)) (ETuple (ELit (LString "env")) (EListLit (ELit (LString "MEDAKA_EMITTER_MODE=1")) (EVar "medaka"))))))) (arm (PVar "named") () (ETuple (EVar "named") (EListLit)))))
(DTypeSig true "installedRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedRoot" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "exeDir") (ELit LUnit))))
(DTypeSig true "libraryFiles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "libraryFiles" () (EListLit (ELit (LString "stdlib/runtime.mdk")) (ELit (LString "stdlib/core.mdk"))))
(DTypeSig true "rootFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "rootFault" ((PVar "user") (PVar "root") (PVar "files")) (EBlock (DoLet false false (PVar "dirs") (EApp (EVar "unique") (EApp (EApp (EVar "map") (ELam ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "dirOf") (EVar "file")))) (ELit (LString "/`"))))) (EVar "files")))) (DoExpr (EApp (EApp (EVar "map") (ELam ((PVar "missing")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootNamed") (EVar "root")))) (ELit (LString " has no "))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "user"))) (ELit (LString " needs a root that holds "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EVar "dirs")))) (ELit (LString ""))))) (EApp (EApp (EVar "find") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "file")))))) (EVar "files"))))))
(DTypeSig true "rootNamed" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "rootNamed" ((PVar "root")) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (ELit (LString ""))) (EVar "root")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "this medaka's directory, ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ",")))))
(DTypeSig true "installedStdlib" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedStdlib" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "installedRoot") (ELit LUnit)))) (ELit (LString "stdlib"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "unique" false))))
(DUse false (UseGroup ("support" "util") ((mem "envOr" false) (mem "joinWith" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DTypeSig false "exeDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "exeDir" ((PLit LUnit)) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "emitterCommand" (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitterCommand" ((PVar "medaka")) (EMatch (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_EMITTER"))) (ELit (LString ""))) (arm (PLit (LString "")) () (EBlock (DoLet false false (PVar "beside") (EApp (EApp (EVar "joinPath") (EApp (EVar "exeDir") (ELit LUnit))) (ELit (LString "medaka_emitter")))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "beside")) (ETuple (EVar "beside") (EListLit)) (ETuple (ELit (LString "env")) (EListLit (ELit (LString "MEDAKA_EMITTER_MODE=1")) (EVar "medaka"))))))) (arm (PVar "named") () (ETuple (EVar "named") (EListLit)))))
(DTypeSig true "installedRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedRoot" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "exeDir") (ELit LUnit))))
(DTypeSig true "libraryFiles" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "libraryFiles" () (EListLit (ELit (LString "stdlib/runtime.mdk")) (ELit (LString "stdlib/core.mdk"))))
(DTypeSig true "rootFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "rootFault" ((PVar "user") (PVar "root") (PVar "files")) (EBlock (DoLet false false (PVar "dirs") (EApp (EVar "unique") (EApp (EApp (EMethodRef "map") (ELam ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EApp (EVar "dirOf") (EVar "file")))) (ELit (LString "/`"))))) (EVar "files")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam ((PVar "missing")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootNamed") (EVar "root")))) (ELit (LString " has no "))) (EApp (EVar "$core.display") (EVar "missing"))) (ELit (LString "; "))) (EApp (EVar "$core.display") (EVar "user"))) (ELit (LString " needs a root that holds "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "joinWith") (ELit (LString " and "))) (EVar "dirs")))) (ELit (LString ""))))) (EApp (EApp (EDictApp "find") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EVar "fileExists") (EApp (EApp (EVar "joinPath") (EVar "root")) (EVar "file")))))) (EVar "files"))))))
(DTypeSig true "rootNamed" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "rootNamed" ((PVar "root")) (EIf (EBinOp "==" (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (ELit (LString ""))) (EVar "root")) (EBinOp "++" (EBinOp "++" (ELit (LString "MEDAKA_ROOT=")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "this medaka's directory, ")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString ",")))))
(DTypeSig true "installedStdlib" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedStdlib" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "installedRoot") (ELit LUnit)))) (ELit (LString "stdlib"))))
