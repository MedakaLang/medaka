# META
source_lines=26
stages=DESUGAR,MARK
# SOURCE
-- Where this medaka is installed, from its environment or its own executable's directory.

import support.util.{envOr}
import support.path.{dirOf, joinPath, canonicalOrSelf}

-- The running executable's directory.  `make medaka` puts `./medaka`, `./medaka_emitter` and
-- `stdlib/` side by side, and an installed copy keeps that layout, so this directory stands for
-- MEDAKA_ROOT, and holds the emitter, when the environment does not name them.
export
exeDir : Unit -> <IO> String
exeDir () = dirOf (executablePath ())

export
defaultMedakaEmitter : Unit -> <IO> String
defaultMedakaEmitter () = joinPath (exeDir ()) "medaka_emitter"

-- The medaka install's root: `MEDAKA_ROOT`, or when that is unset or empty the
-- running binary's own directory.
export
installedRoot : Unit -> <IO> String
installedRoot () = envOr "MEDAKA_ROOT" (exeDir ())

-- The canonical stdlib directory of the medaka install.
export
installedStdlib : Unit -> <IO> String
installedStdlib () = joinPath (canonicalOrSelf (installedRoot ())) "stdlib"
# DESUGAR
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DTypeSig true "exeDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "exeDir" ((PLit LUnit)) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "defaultMedakaEmitter" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaEmitter" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "exeDir") (ELit LUnit))) (ELit (LString "medaka_emitter"))))
(DTypeSig true "installedRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedRoot" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "exeDir") (ELit LUnit))))
(DTypeSig true "installedStdlib" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedStdlib" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "installedRoot") (ELit LUnit)))) (ELit (LString "stdlib"))))
# MARK
(DUse false (UseGroup ("support" "util") ((mem "envOr" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "joinPath" false) (mem "canonicalOrSelf" false))))
(DTypeSig true "exeDir" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "exeDir" ((PLit LUnit)) (EApp (EVar "dirOf") (EApp (EVar "executablePath") (ELit LUnit))))
(DTypeSig true "defaultMedakaEmitter" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "defaultMedakaEmitter" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "exeDir") (ELit LUnit))) (ELit (LString "medaka_emitter"))))
(DTypeSig true "installedRoot" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedRoot" ((PLit LUnit)) (EApp (EApp (EVar "envOr") (ELit (LString "MEDAKA_ROOT"))) (EApp (EVar "exeDir") (ELit LUnit))))
(DTypeSig true "installedStdlib" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "installedStdlib" ((PLit LUnit)) (EApp (EApp (EVar "joinPath") (EApp (EVar "canonicalOrSelf") (EApp (EVar "installedRoot") (ELit LUnit)))) (ELit (LString "stdlib"))))
