# META
source_lines=105
stages=DESUGAR,MARK
# SOURCE
-- Module globals: the registry of top-level values, and the lines that define a
-- global.

import backend.llvm_emit_state.{
  Emit, lamsRef, toldBinding, unitMode, hiddenBind
}
import backend.llvm_emit_text.{
  setScopeOfBind, registerL, setSymOrigin, sharedLinkage
}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  LlvmSymbol(..), Prototype(..), declareSymbol, defineSymbol
}
import backend.trmc_analysis.{bindName}
import ir.core_ir.{CBind(..)}
import support.ordmap.{OrdMap, omInsert, omEmpty}

-- the top-level value/`Ref` globals registry ref: `name -> (initialised?, LTy)`.
-- `emitVar` consults it (via lookupVarG) to lower a value-binding reference to a
-- `load i64, ptr @mdk_g_<name>`; a module's initialiser computes each rhs and
-- flips its flag.
export
globalsRegRef : Emit -> Ref (OrdMap (Bool, LTy))
globalsRegRef e = e.globalsReg

-- mark a global initialised, recording the static type its rhs computed to.
export
markGlobalInit : Emit -> String -> LTy -> Unit
markGlobalInit e name ty =
  let gr = globalsRegRef e
  gr := omInsert name (True, ty) !gr

-- emit a module-scope line (a private string-literal global) into the side buffer
-- the lifted-lambda defines also use — LLVM module-item order is irrelevant, so a
-- `@.str.N = … constant …` appended after @main is sound (same discipline as the
-- lifted `define`s).
-- #2726: `lams` is reversed on the way out, so consing the marker AFTER the line
-- puts it BEFORE the line in the emitted text.
export
emitGlobal : Emit -> String -> Unit
emitGlobal e line =
  lamsRef e := line :: "; mdk-module \{!e.curModule}" :: (lamsRef e).value

-- the initial globals registry: every value binding's name registered
-- UNinitialised (`False`) with a placeholder LTy.  Its module's initialiser flips
-- each to `(True, <its rhs LTy>)` as it emits the rhs (`emitTopGlobals`).
export
initGlobalsReg : List CBind -> OrdMap (Bool, LTy)
initGlobalsReg [] = omEmpty
initGlobalsReg (b :: rest) =
  omInsert (bindName b) (False, LTInt) (initGlobalsReg rest)

-- a fully-initialised globals registry: every value binding registered `True` with
-- a placeholder LTy.  The D4 gaps probe uses this so a function body referencing a
-- top-level value binding resolves to a global load (no spurious gap) — the probe
-- discards the emitted text, so the placeholder LTy is immaterial.
export
initGlobalsRegReady : List CBind -> OrdMap (Bool, LTy)
initGlobalsRegReady [] = omEmpty
initGlobalsRegReady (b :: rest) =
  omInsert (bindName b) (True, LTInt) (initGlobalsRegReady rest)

-- emit a zero-initialised module global `@mdk_g_<name> = global i64 0` for each
-- value binding (into the side buffer, like string-literal globals — LLVM module
-- item order is irrelevant).  Its module's initialiser stores the binding's
-- computed word here; references anywhere load it back.
export
emitGlobalDecls : Emit -> List CBind -> Unit
emitGlobalDecls _ [] = ()
emitGlobalDecls e ((CBind name _ site _) :: rest) =
  setScopeOfBind e name
  setSymOrigin e name site
  -- A prelude value's storage is defined, and initialised, by `mdk.init.core` in
  -- prelude.o, so the program half only declares it (issue #118).
  let external = hiddenBind e name
  registerGlobal e external (LN.llvmName (LN.LUserGlobal name)) "i64"
  if toldBinding e.input name then
    e.exported :=
      omInsert (LN.llvmName (LN.LUserGlobal name)) (DataProto "i64") !e.exported
  else if unitMode e.input then
    e.keptSymbols :=
      omInsert
        (LN.llvmName (LN.LUserGlobal name))
        (DataProto "i64")
        !e.keptSymbols
  let linkage = sharedLinkage e "global"
  let line =
    if external then
      "@" ++ LN.llvmName (LN.LUserGlobal name) ++ " = external global i64"
    else
      "@\{LN.llvmName (LN.LUserGlobal name)} = \{linkage} i64 0"
  emitGlobal e line
  emitGlobalDecls e rest

-- Register the value global `@<sym>` of LLVM type [ty]: declared when the other
-- half defines it ([external]), defined otherwise.
export
registerGlobal : Emit -> Bool -> String -> String -> Unit
registerGlobal e external sym ty =
  let origin = !e.symOrigin
  if external then
    registerL e (declareSymbol (Generated sym) (DataProto ty) origin)
  else
    registerL e (defineSymbol (Generated sym) (DataProto ty) origin)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false) (mem "lamsRef" false) (mem "toldBinding" false) (mem "unitMode" false) (mem "hiddenBind" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "setScopeOfBind" false) (mem "registerL" false) (mem "setSymOrigin" false) (mem "sharedLinkage" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmSymbol" true) (mem "Prototype" true) (mem "declareSymbol" false) (mem "defineSymbol" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omEmpty" false))))
(DTypeSig true "globalsRegRef" (TyFun (TyCon "Emit") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy"))))))
(DFunDef false "globalsRegRef" ((PVar "e")) (EFieldAccess (EVar "e") "globalsReg"))
(DTypeSig true "markGlobalInit" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "LTy") (TyCon "Unit")))))
(DFunDef false "markGlobalInit" ((PVar "e") (PVar "name") (PVar "ty")) (EBlock (DoLet false false (PVar "gr") (EApp (EVar "globalsRegRef") (EVar "e"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gr")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "True") (EVar "ty"))) (EUnOp "!" (EVar "gr")))))))
(DTypeSig true "emitGlobal" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitGlobal" ((PVar "e") (PVar "line")) (EApp (EApp (EVar "$setRef") (EApp (EVar "lamsRef") (EVar "e"))) (EBinOp "::" (EVar "line") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-module ")) (EApp (EVar "$core.display") (EUnOp "!" (EFieldAccess (EVar "e") "curModule")))) (ELit (LString ""))) (EFieldAccess (EApp (EVar "lamsRef") (EVar "e")) "value")))))
(DTypeSig true "initGlobalsReg" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy")))))
(DFunDef false "initGlobalsReg" ((PList)) (EVar "omEmpty"))
(DFunDef false "initGlobalsReg" ((PCons (PVar "b") (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (ETuple (EVar "False") (EVar "LTInt"))) (EApp (EVar "initGlobalsReg") (EVar "rest"))))
(DTypeSig true "initGlobalsRegReady" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy")))))
(DFunDef false "initGlobalsRegReady" ((PList)) (EVar "omEmpty"))
(DFunDef false "initGlobalsRegReady" ((PCons (PVar "b") (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (ETuple (EVar "True") (EVar "LTInt"))) (EApp (EVar "initGlobalsRegReady") (EVar "rest"))))
(DTypeSig true "emitGlobalDecls" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "emitGlobalDecls" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitGlobalDecls" ((PVar "e") (PCons (PCon "CBind" (PVar "name") PWild (PVar "site") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setScopeOfBind") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoLet false false (PVar "external") (EApp (EApp (EVar "hiddenBind") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "external")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name")))) (ELit (LString "i64")))) (DoExpr (EIf (EApp (EApp (EVar "toldBinding") (EFieldAccess (EVar "e") "input")) (EVar "name")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "exported")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name")))) (EApp (EVar "DataProto") (ELit (LString "i64")))) (EUnOp "!" (EFieldAccess (EVar "e") "exported")))) (EIf (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "keptSymbols")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name")))) (EApp (EVar "DataProto") (ELit (LString "i64")))) (EUnOp "!" (EFieldAccess (EVar "e") "keptSymbols")))) (ELit LUnit)))) (DoLet false false (PVar "linkage") (EApp (EApp (EVar "sharedLinkage") (EVar "e")) (ELit (LString "global")))) (DoLet false false (PVar "line") (EIf (EVar "external") (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name")))) (ELit (LString " = external global i64"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name"))))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " i64 0"))))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EVar "line"))) (DoExpr (EApp (EApp (EVar "emitGlobalDecls") (EVar "e")) (EVar "rest")))))
(DTypeSig true "registerGlobal" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "registerGlobal" ((PVar "e") (PVar "external") (PVar "sym") (PVar "ty")) (EBlock (DoLet false false (PVar "origin") (EUnOp "!" (EFieldAccess (EVar "e") "symOrigin"))) (DoExpr (EIf (EVar "external") (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Generated") (EVar "sym"))) (EApp (EVar "DataProto") (EVar "ty"))) (EVar "origin"))) (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "Generated") (EVar "sym"))) (EApp (EVar "DataProto") (EVar "ty"))) (EVar "origin")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false) (mem "lamsRef" false) (mem "toldBinding" false) (mem "unitMode" false) (mem "hiddenBind" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "setScopeOfBind" false) (mem "registerL" false) (mem "setSymOrigin" false) (mem "sharedLinkage" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmSymbol" true) (mem "Prototype" true) (mem "declareSymbol" false) (mem "defineSymbol" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "bindName" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omEmpty" false))))
(DTypeSig true "globalsRegRef" (TyFun (TyCon "Emit") (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy"))))))
(DFunDef false "globalsRegRef" ((PVar "e")) (EFieldAccess (EVar "e") "globalsReg"))
(DTypeSig true "markGlobalInit" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "LTy") (TyCon "Unit")))))
(DFunDef false "markGlobalInit" ((PVar "e") (PVar "name") (PVar "ty")) (EBlock (DoLet false false (PVar "gr") (EApp (EVar "globalsRegRef") (EVar "e"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "gr")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "True") (EVar "ty"))) (EUnOp "!" (EVar "gr")))))))
(DTypeSig true "emitGlobal" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "emitGlobal" ((PVar "e") (PVar "line")) (EApp (EApp (EVar "$setRef") (EApp (EVar "lamsRef") (EVar "e"))) (EBinOp "::" (EVar "line") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "; mdk-module ")) (EApp (EVar "$core.display") (EUnOp "!" (EFieldAccess (EVar "e") "curModule")))) (ELit (LString ""))) (EFieldAccess (EApp (EVar "lamsRef") (EVar "e")) "value")))))
(DTypeSig true "initGlobalsReg" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy")))))
(DFunDef false "initGlobalsReg" ((PList)) (EVar "omEmpty"))
(DFunDef false "initGlobalsReg" ((PCons (PVar "b") (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (ETuple (EVar "False") (EVar "LTInt"))) (EApp (EVar "initGlobalsReg") (EVar "rest"))))
(DTypeSig true "initGlobalsRegReady" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "Bool") (TyCon "LTy")))))
(DFunDef false "initGlobalsRegReady" ((PList)) (EVar "omEmpty"))
(DFunDef false "initGlobalsRegReady" ((PCons (PVar "b") (PVar "rest"))) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "bindName") (EVar "b"))) (ETuple (EVar "True") (EVar "LTInt"))) (EApp (EVar "initGlobalsRegReady") (EVar "rest"))))
(DTypeSig true "emitGlobalDecls" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyCon "Unit"))))
(DFunDef false "emitGlobalDecls" (PWild (PList)) (ELit LUnit))
(DFunDef false "emitGlobalDecls" ((PVar "e") (PCons (PCon "CBind" (PVar "name") PWild (PVar "site") PWild) (PVar "rest"))) (EBlock (DoExpr (EApp (EApp (EVar "setScopeOfBind") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EVar "setSymOrigin") (EVar "e")) (EVar "name")) (EVar "site"))) (DoLet false false (PVar "external") (EApp (EApp (EVar "hiddenBind") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "external")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name")))) (ELit (LString "i64")))) (DoExpr (EIf (EApp (EApp (EVar "toldBinding") (EFieldAccess (EVar "e") "input")) (EVar "name")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "exported")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name")))) (EApp (EVar "DataProto") (ELit (LString "i64")))) (EUnOp "!" (EFieldAccess (EVar "e") "exported")))) (EIf (EApp (EVar "unitMode") (EFieldAccess (EVar "e") "input")) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "keptSymbols")) (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name")))) (EApp (EVar "DataProto") (ELit (LString "i64")))) (EUnOp "!" (EFieldAccess (EVar "e") "keptSymbols")))) (ELit LUnit)))) (DoLet false false (PVar "linkage") (EApp (EApp (EVar "sharedLinkage") (EVar "e")) (ELit (LString "global")))) (DoLet false false (PVar "line") (EIf (EVar "external") (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name")))) (ELit (LString " = external global i64"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "name"))))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "linkage"))) (ELit (LString " i64 0"))))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EVar "line"))) (DoExpr (EApp (EApp (EVar "emitGlobalDecls") (EVar "e")) (EVar "rest")))))
(DTypeSig true "registerGlobal" (TyFun (TyCon "Emit") (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "registerGlobal" ((PVar "e") (PVar "external") (PVar "sym") (PVar "ty")) (EBlock (DoLet false false (PVar "origin") (EUnOp "!" (EFieldAccess (EVar "e") "symOrigin"))) (DoExpr (EIf (EVar "external") (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "declareSymbol") (EApp (EVar "Generated") (EVar "sym"))) (EApp (EVar "DataProto") (EVar "ty"))) (EVar "origin"))) (EApp (EApp (EVar "registerL") (EVar "e")) (EApp (EApp (EApp (EVar "defineSymbol") (EApp (EVar "Generated") (EVar "sym"))) (EApp (EVar "DataProto") (EVar "ty"))) (EVar "origin")))))))
