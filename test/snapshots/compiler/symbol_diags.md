# META
source_lines=60
stages=DESUGAR,MARK
# SOURCE
-- compiler/driver/symbol_diags.mdk — an emitter's physical-symbol defects as diagnostics,
-- each at the binding whose emission found it.

import driver.diag_text.{ppDiagCliLines, noSrcLines}
import driver.diagnostic_value.{Severity(..), Diag(..), mkDiag}
import support.diag_codes.{DiagCode(..)}
import frontend.ast.{Decl(..), Loc(..)}
import backend.wasm_symbols.{
  SymbolDefect, defectCode, defectMessage, defectOrigin
}
import backend.llvm_symbols as LlvmSymbols
import support.symbol_origin.{SymbolOrigin, originPosition}

-- The Wasm emitter's physical-symbol defects (backend/wasm_symbols.mdk) as
-- diagnostics, each at the binding whose emission found it.  The code leads the
-- message because the text renderers print none.  [file] names the program for
-- an origin parsed without a file name.
export
renderSymbolDefects : String -> List SymbolDefect -> List String
renderSymbolDefects file ds =
  map
    (d =>
      let (at, diag) = symbolDefectDiag file d
      ppDiagCliLines noSrcLines at diag)
    ds

-- the file a defect is reported in, and its diagnostic
symbolDefectDiag : String -> SymbolDefect -> (String, Diag)
symbolDefectDiag file d =
  physicalDiag file (defectOrigin d) (defectCode d) (defectMessage d)

-- [code] and [message] at [origin], in [file] when the origin names no file:
-- the file reported in, and the diagnostic
physicalDiag : String -> SymbolOrigin -> DiagCode -> String -> (String, Diag)
physicalDiag file origin code message =
  let (f, line, col) = originPosition origin
  let at = if f == "" then file else f
  let loc =
    if line > 0 && at /= "" then Some (Loc at line col line col) else None
  (at, mkDiag SevError code "[\{code}] \{message}" loc)

export
symbolDefectDiags : String -> List SymbolDefect -> List (String, Diag)
symbolDefectDiags file ds = map (symbolDefectDiag file) ds

export
llvmSymbolDefectDiags : String ->
  List LlvmSymbols.SymbolDefect ->
  List (String, Diag)
llvmSymbolDefectDiags file ds = map (llvmSymbolDefectDiag file) ds

llvmSymbolDefectDiag : String -> LlvmSymbols.SymbolDefect -> (String, Diag)
llvmSymbolDefectDiag file d =
  physicalDiag
    file
    (LlvmSymbols.defectOrigin d)
    (LlvmSymbols.defectCode d)
    (LlvmSymbols.defectMessage d)

-- The emit driver's whole diagnostic face (ARCH §E), over the per-file buckets
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "noSrcLines" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "defectCode" false) (mem "defectMessage" false) (mem "defectOrigin" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" false) (mem "originPosition" false))))
(DTypeSig true "renderSymbolDefects" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderSymbolDefects" ((PVar "file") (PVar "ds")) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EBlock (DoLet false false (PTuple (PVar "at") (PVar "diag")) (EApp (EApp (EVar "symbolDefectDiag") (EVar "file")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "noSrcLines")) (EVar "at")) (EVar "diag")))))) (EVar "ds")))
(DTypeSig false "symbolDefectDiag" (TyFun (TyCon "String") (TyFun (TyCon "SymbolDefect") (TyTuple (TyCon "String") (TyCon "Diag")))))
(DFunDef false "symbolDefectDiag" ((PVar "file") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "physicalDiag") (EVar "file")) (EApp (EVar "defectOrigin") (EVar "d"))) (EApp (EVar "defectCode") (EVar "d"))) (EApp (EVar "defectMessage") (EVar "d"))))
(DTypeSig false "physicalDiag" (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Diag")))))))
(DFunDef false "physicalDiag" ((PVar "file") (PVar "origin") (PVar "code") (PVar "message")) (EBlock (DoLet false false (PTuple (PVar "f") (PVar "line") (PVar "col")) (EApp (EVar "originPosition") (EVar "origin"))) (DoLet false false (PVar "at") (EIf (EBinOp "==" (EVar "f") (ELit (LString ""))) (EVar "file") (EVar "f"))) (DoLet false false (PVar "loc") (EIf (EBinOp "&&" (EBinOp ">" (EVar "line") (ELit (LInt 0))) (EBinOp "/=" (EVar "at") (ELit (LString "")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "at")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col"))) (EVar "None"))) (DoExpr (ETuple (EVar "at") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "] "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "loc"))))))
(DTypeSig true "symbolDefectDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "symbolDefectDiags" ((PVar "file") (PVar "ds")) (EApp (EApp (EVar "map") (EApp (EVar "symbolDefectDiag") (EVar "file"))) (EVar "ds")))
(DTypeSig true "llvmSymbolDefectDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LlvmSymbols.SymbolDefect")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "llvmSymbolDefectDiags" ((PVar "file") (PVar "ds")) (EApp (EApp (EVar "map") (EApp (EVar "llvmSymbolDefectDiag") (EVar "file"))) (EVar "ds")))
(DTypeSig false "llvmSymbolDefectDiag" (TyFun (TyCon "String") (TyFun (TyCon "LlvmSymbols.SymbolDefect") (TyTuple (TyCon "String") (TyCon "Diag")))))
(DFunDef false "llvmSymbolDefectDiag" ((PVar "file") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "physicalDiag") (EVar "file")) (EApp (EVar "LlvmSymbols.defectOrigin") (EVar "d"))) (EApp (EVar "LlvmSymbols.defectCode") (EVar "d"))) (EApp (EVar "LlvmSymbols.defectMessage") (EVar "d"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diag_text") ((mem "ppDiagCliLines" false) (mem "noSrcLines" false))))
(DUse false (UseGroup ("driver" "diagnostic_value") ((mem "Severity" true) (mem "Diag" true) (mem "mkDiag" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Decl" true) (mem "Loc" true))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "SymbolDefect" false) (mem "defectCode" false) (mem "defectMessage" false) (mem "defectOrigin" false))))
(DUse false (UseAlias ("backend" "llvm_symbols") "LlvmSymbols"))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" false) (mem "originPosition" false))))
(DTypeSig true "renderSymbolDefects" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "renderSymbolDefects" ((PVar "file") (PVar "ds")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EBlock (DoLet false false (PTuple (PVar "at") (PVar "diag")) (EApp (EApp (EVar "symbolDefectDiag") (EVar "file")) (EVar "d"))) (DoExpr (EApp (EApp (EApp (EVar "ppDiagCliLines") (EVar "noSrcLines")) (EVar "at")) (EVar "diag")))))) (EVar "ds")))
(DTypeSig false "symbolDefectDiag" (TyFun (TyCon "String") (TyFun (TyCon "SymbolDefect") (TyTuple (TyCon "String") (TyCon "Diag")))))
(DFunDef false "symbolDefectDiag" ((PVar "file") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "physicalDiag") (EVar "file")) (EApp (EVar "defectOrigin") (EVar "d"))) (EApp (EVar "defectCode") (EVar "d"))) (EApp (EVar "defectMessage") (EVar "d"))))
(DTypeSig false "physicalDiag" (TyFun (TyCon "String") (TyFun (TyCon "SymbolOrigin") (TyFun (TyCon "DiagCode") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "Diag")))))))
(DFunDef false "physicalDiag" ((PVar "file") (PVar "origin") (PVar "code") (PVar "message")) (EBlock (DoLet false false (PTuple (PVar "f") (PVar "line") (PVar "col")) (EApp (EVar "originPosition") (EVar "origin"))) (DoLet false false (PVar "at") (EIf (EBinOp "==" (EVar "f") (ELit (LString ""))) (EVar "file") (EVar "f"))) (DoLet false false (PVar "loc") (EIf (EBinOp "&&" (EBinOp ">" (EVar "line") (ELit (LInt 0))) (EBinOp "/=" (EVar "at") (ELit (LString "")))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "at")) (EVar "line")) (EVar "col")) (EVar "line")) (EVar "col"))) (EVar "None"))) (DoExpr (ETuple (EVar "at") (EApp (EApp (EApp (EApp (EVar "mkDiag") (EVar "SevError")) (EVar "code")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString "] "))) (EApp (EVar "$core.display") (EVar "message"))) (ELit (LString "")))) (EVar "loc"))))))
(DTypeSig true "symbolDefectDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "SymbolDefect")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "symbolDefectDiags" ((PVar "file") (PVar "ds")) (EApp (EApp (EMethodRef "map") (EApp (EVar "symbolDefectDiag") (EVar "file"))) (EVar "ds")))
(DTypeSig true "llvmSymbolDefectDiags" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "LlvmSymbols.SymbolDefect")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Diag"))))))
(DFunDef false "llvmSymbolDefectDiags" ((PVar "file") (PVar "ds")) (EApp (EApp (EMethodRef "map") (EApp (EVar "llvmSymbolDefectDiag") (EVar "file"))) (EVar "ds")))
(DTypeSig false "llvmSymbolDefectDiag" (TyFun (TyCon "String") (TyFun (TyCon "LlvmSymbols.SymbolDefect") (TyTuple (TyCon "String") (TyCon "Diag")))))
(DFunDef false "llvmSymbolDefectDiag" ((PVar "file") (PVar "d")) (EApp (EApp (EApp (EApp (EVar "physicalDiag") (EVar "file")) (EApp (EVar "LlvmSymbols.defectOrigin") (EVar "d"))) (EApp (EVar "LlvmSymbols.defectCode") (EVar "d"))) (EApp (EVar "LlvmSymbols.defectMessage") (EVar "d"))))
