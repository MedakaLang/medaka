# META
source_lines=33
stages=DESUGAR,MARK
# SOURCE
-- Whether emitted IR and the runtime header of a tree are both of the native runtime ABI
-- this compiler links.

import string.{lines, startsWith, words}
import support.path.{joinPath}
import backend.runtime_layout.{abiVersion}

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

export
nativeAbiError : String
nativeAbiError =
  "error: emitter output or runtime header does not match native runtime ABI \{intToString abiVersion}; rebuild with `make medaka` and check MEDAKA_ROOT"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "startsWith" false) (mem "words" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DTypeSig false "nativeAbiDefine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nativeAbiDefine" ((PVar "line")) (EMatch (EApp (EVar "words") (EVar "line")) (arm (PCons (PLit (LString "#define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild)) () (EVar "True")) (arm (PCons (PLit (LString "#")) (PCons (PLit (LString "define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "nativeHeaderMatchesAbi" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "nativeHeaderMatchesAbi" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_abi.h")))) (arm (PCon "Ok" (PVar "header")) () (EMatch (EApp (EApp (EVar "filter") (EVar "nativeAbiDefine")) (EApp (EVar "lines") (EVar "header"))) (arm (PList (PVar "definition")) () (EBinOp "==" (EVar "definition") (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_ABI_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString ""))))) (arm PWild () (EVar "False")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "nativeIrMatchesAbi" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "nativeIrMatchesAbi" ((PVar "root") (PVar "ir")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "\n")))) (EVar "ir")) (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))))
(DTypeSig true "nativeAbiError" (TyCon "String"))
(DFunDef false "nativeAbiError" () (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter output or runtime header does not match native runtime ABI ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "; rebuild with `make medaka` and check MEDAKA_ROOT"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "startsWith" false) (mem "words" false))))
(DUse false (UseGroup ("support" "path") ((mem "joinPath" false))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "abiVersion" false))))
(DTypeSig false "nativeAbiDefine" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "nativeAbiDefine" ((PVar "line")) (EMatch (EApp (EVar "words") (EVar "line")) (arm (PCons (PLit (LString "#define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild)) () (EVar "True")) (arm (PCons (PLit (LString "#")) (PCons (PLit (LString "define")) (PCons (PLit (LString "MDK_ABI_VERSION")) PWild))) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig true "nativeHeaderMatchesAbi" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "nativeHeaderMatchesAbi" ((PVar "root")) (EMatch (EApp (EVar "readFile") (EApp (EApp (EVar "joinPath") (EVar "root")) (ELit (LString "runtime/medaka_abi.h")))) (arm (PCon "Ok" (PVar "header")) () (EMatch (EApp (EApp (EMethodRef "filter") (EVar "nativeAbiDefine")) (EApp (EVar "lines") (EVar "header"))) (arm (PList (PVar "definition")) () (EBinOp "==" (EVar "definition") (EBinOp "++" (EBinOp "++" (ELit (LString "#define MDK_ABI_VERSION ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString ""))))) (arm PWild () (EVar "False")))) (arm (PCon "Err" PWild) () (EVar "False"))))
(DTypeSig true "nativeIrMatchesAbi" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "nativeIrMatchesAbi" ((PVar "root") (PVar "ir")) (EBinOp "&&" (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-abi-version ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "\n")))) (EVar "ir")) (EApp (EVar "nativeHeaderMatchesAbi") (EVar "root"))))
(DTypeSig true "nativeAbiError" (TyCon "String"))
(DFunDef false "nativeAbiError" () (EBinOp "++" (EBinOp "++" (ELit (LString "error: emitter output or runtime header does not match native runtime ABI ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "abiVersion")))) (ELit (LString "; rebuild with `make medaka` and check MEDAKA_ROOT"))))
