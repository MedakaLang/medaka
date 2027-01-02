# META
source_lines=48
stages=DESUGAR,MARK
# SOURCE
-- Whether emitted IR and the runtime header of a tree are both of the native runtime ABI
-- this compiler links.

import string.{lines, startsWith, words}
import support.path.{joinPath}
import backend.runtime_layout.{abiVersion}
import driver.install_root.{libraryFiles, rootFault, rootNamed}

nativeAbiDefine : String -> Bool
nativeAbiDefine line = match words line
  "#define" :: "MDK_ABI_VERSION" :: _ => True
  "#" :: "define" :: "MDK_ABI_VERSION" :: _ => True
  _ => False

export
nativeHeaderMatchesAbi : String -> <IO> Bool
nativeHeaderMatchesAbi root =
  match readFile (joinPath root "runtime/medaka_abi.h")
    Ok header => match filter nativeAbiDefine (lines header)
      [definition] =>
        definition == "#define MDK_ABI_VERSION \{intToString abiVersion}"
      _ => False
    Err _ => False

export
nativeIrMatchesAbi : String -> String -> <IO> Bool
nativeIrMatchesAbi root ir =
  startsWith "; mdk-abi-version \{intToString abiVersion}\n" ir
    && nativeHeaderMatchesAbi root

-- Why [user], which links native code, cannot run from the install's root [root].
export
nativeRootFault : String -> String -> <IO> Option String
nativeRootFault user root =
  let files = [
    "medaka_rt.c", "medaka_abi.h", "medaka_runtime.h", "medaka_process.c",
    "medaka_process.h", "medaka_stdio.c", "medaka_stdio.h"
  ]
  match rootFault user root (libraryFiles ++ map ("runtime/" ++ _) files)
    None if not (nativeHeaderMatchesAbi root) =>
      Some
        "the runtime/medaka_abi.h of \{rootNamed root} does not match native runtime ABI \{intToString abiVersion}, which this medaka emits; \{user} needs the `runtime/` of this medaka's own tree"
    fault => fault

export
nativeAbiError : String
nativeAbiError =
  "error: emitter output or runtime header does not match native runtime ABI \{intToString abiVersion}; rebuild with `make medaka` and check MEDAKA_ROOT"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "startsWith" false) (mem "words" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "libraryFiles" false) (mem "rootFault" false) (mem "rootNamed" false))))
(DTypeSig false "nativeAbiDefine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nativeAbiDefine" ((PVar "line")) (EMatch (EApp (EVar "words") (EVar "line")) (arm (PCons (PLit (LString "#define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild)) () (EVar "True")) (arm (PCons (PLit (LString "#")) (PCons (PLit (LString "define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "nativeHeaderMatchesAbi" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "nativeHeaderMatchesAbi" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_abi.h")))) (arm (PCon "Ok" (PVar "header")) () (EMatch (EApp (EApp (EVar "filter") (EVar "nativeAbiDefine")) (EApp (EVar "lines") (EVar "header"))) (arm (PList (PVar "definition")) () (EBinOp "==" (EVar "definition") (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_ABI_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString ""))))) (arm PWild () (EVar "False")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "nativeIrMatchesAbi" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "nativeIrMatchesAbi" ((PVar "root") (PVar "ir")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "\n")))) (EVar "ir")) (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))))
(DTypeSig true "nativeRootFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nativeRootFault" ((PVar "user") (PVar "root")) (EBlock (DoLet false false (PVar "files") (EListLit (ELit (LString "medaka_rt.c")) (ELit (LString "medaka_abi.h")) (ELit (LString "medaka_runtime.h")) (ELit (LString "medaka_process.c")) (ELit (LString "medaka_process.h")) (ELit (LString "medaka_stdio.c")) (ELit (LString "medaka_stdio.h")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "rootFault") (EVar "user")) (EVar "root")) (EBinOp "++" (EVar "libraryFiles") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "runtime/")) (EVar "$sec$s")))) (EVar "files")))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the runtime/medaka_abi.h of ")) (EApp (EVar "$core.display") (EApp (EVar "rootNamed") (EVar "root")))) (ELit (LString " does not match native runtime ABI "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString ", which this medaka emits; "))) (EApp (EVar "$core.display") (EVar "user"))) (ELit (LString " needs the `runtime/` of this medaka's own tree"))))) (arm (PVar "fault") () (EVar "fault"))))))
(DTypeSig true "nativeAbiError" (TyCon "String"))
(DFunDef false "nativeAbiError" () (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter output or runtime header does not match native runtime ABI ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "; rebuild with `make medaka` and check MEDAKA_ROOT"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "startsWith" false) (mem "words" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DUse false (UseGroup ("driver" "install_root") ((mem "libraryFiles" false) (mem "rootFault" false) (mem "rootNamed" false))))
(DTypeSig false "nativeAbiDefine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nativeAbiDefine" ((PVar "line")) (EMatch (EApp (EVar "words") (EVar "line")) (arm (PCons (PLit (LString "#define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild)) () (EVar "True")) (arm (PCons (PLit (LString "#")) (PCons (PLit (LString "define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "nativeHeaderMatchesAbi" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "nativeHeaderMatchesAbi" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_abi.h")))) (arm (PCon "Ok" (PVar "header")) () (EMatch (EApp (EApp (EMethodRef "filter") (EVar "nativeAbiDefine")) (EApp (EVar "lines") (EVar "header"))) (arm (PList (PVar "definition")) () (EBinOp "==" (EVar "definition") (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_ABI_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString ""))))) (arm PWild () (EVar "False")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "nativeIrMatchesAbi" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "nativeIrMatchesAbi" ((PVar "root") (PVar "ir")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "\n")))) (EVar "ir")) (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))))
(DTypeSig true "nativeRootFault" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nativeRootFault" ((PVar "user") (PVar "root")) (EBlock (DoLet false false (PVar "files") (EListLit (ELit (LString "medaka_rt.c")) (ELit (LString "medaka_abi.h")) (ELit (LString "medaka_runtime.h")) (ELit (LString "medaka_process.c")) (ELit (LString "medaka_process.h")) (ELit (LString "medaka_stdio.c")) (ELit (LString "medaka_stdio.h")))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "rootFault") (EVar "user")) (EVar "root")) (EBinOp "++" (EVar "libraryFiles") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "runtime/")) (EVar "$sec$s")))) (EVar "files")))) (arm (PCon "None") ((GBool (EApp (EVar "not") (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the runtime/medaka_abi.h of ")) (EApp (EVar "$core.display") (EApp (EVar "rootNamed") (EVar "root")))) (ELit (LString " does not match native runtime ABI "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString ", which this medaka emits; "))) (EApp (EVar "$core.display") (EVar "user"))) (ELit (LString " needs the `runtime/` of this medaka's own tree"))))) (arm (PVar "fault") () (EVar "fault"))))))
(DTypeSig true "nativeAbiError" (TyCon "String"))
(DFunDef false "nativeAbiError" () (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter output or runtime header does not match native runtime ABI ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "; rebuild with `make medaka` and check MEDAKA_ROOT"))))
