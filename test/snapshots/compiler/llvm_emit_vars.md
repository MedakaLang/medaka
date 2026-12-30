# META
source_lines=102
stages=DESUGAR,MARK
# SOURCE
-- A local variable as a word: boxing a raw register on the way, and loading what a
-- closure captured.

import backend.core_validate.{isUnprovidedOn}
import backend.emit_target.{Backend(..)}
import backend.llvm_emit_boxes.{
  boxFloat, boxU64, loadBoxSlot, tagU32, tagI32, boxSlot, floatBox
}
import backend.llvm_emit_calls.{symRef}
import backend.llvm_emit_externs.{unprovidedExtern}
import backend.llvm_emit_globals.{globalsRegRef}
import backend.llvm_emit_state.{gapE, Emit}
import backend.llvm_emit_static_types.{binderLTy}
import backend.llvm_emit_text.{freshReg, emit, runtimeName}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_symbol_names as LN
import frontend.ast.{BinderId}
import support.ordmap.{OrdMap, omLookup}

-- a Mut-aware variable lookup used at the emit site (emitVar): a local (let/param)
-- operand shadows everything, so the env is checked FIRST; otherwise the name may
-- be a top-level value/`Ref` global → emit a `load i64, ptr @mdk_g_<x>`
-- (referenceable from any `define`).  When gap-recording is on, a genuinely
-- unbound variable records a gap and returns a placeholder instead of aborting (the
-- dict/internal callers keep the pure `lookupVar` panic).
export
lookupVarG : Emit -> OrdMap (String, LTy) -> String -> (String, LTy)
lookupVarG e env x = match omLookup x env
  Some (reg, LTFloatU) => (boxFloat e reg, LTFloat)
  Some (reg, LTFloatS) =>
    let w = floatBox e reg (loadBoxSlot e reg)
    emit e "  store i64 \{w}, ptr \{boxSlot reg}"
    (w, LTFloat)
  Some (reg, LTU64U) => (boxU64 e reg, LTU64)
  Some (reg, LTU32U) => (tagU32 e reg, LTInt)
  Some (reg, LTI32U) => (tagI32 e reg, LTInt)
  Some vt => vt
  None => match omLookup x (globalsRegRef e).value
    Some (True, ty) =>
      let r = freshReg e
      let g = symRef e (LN.llvmName (LN.LUserGlobal x))
      emit e "  \{r} = load i64, ptr @\{g}"
      (r, ty)
    Some (False, _) =>
      let r = freshReg e
      let g = symRef e (LN.llvmName (LN.LUserGlobal x))
      emit e "  \{r} = load i64, ptr @\{g}"
      (r, LTInt)
    None =>
      if isUnprovidedOn LlvmBackend (runtimeName e x) then
        unprovidedExtern e (runtimeName e x)
      else
        gapE
          e
          ("unbound variable '" ++ x ++ "' (not a local, ctor, or known fn)")

-- The word bound to binder [bid], read at the binder's stamp where the word's
-- own type is only `LTNum` (the result of a call to a polymorphic function).
-- Every stamp is a word type, so the representation does not change.
export
stampWord : Emit -> BinderId -> (String, LTy) -> (String, LTy)
stampWord e bid (v, LTNum) = (v, binderLTy e bid)
stampWord _ _ vt = vt

-- a captured FLOAT is stored BOXED in the closure cell (capWords/lookupVarG boxes
-- an unboxed LTFloatU on escape), so bind it LTFloat inside the lifted body —
-- matching emitLit's boxed-float convention, so arith (the Win-12 one-float-operand
-- path), print, and list ops all unbox it correctly.  A captured U64 or I64 cell
-- keeps LTU64 or LTI64 for the same reason.  Every OTHER capture stays LTInt
-- (the uniform-i64 default), so non-float captures are unaffected → zero
-- regression surface.
-- Fixes the closure-float-capture arith soundness bug (`map (x => x * scale)`
-- with a captured float named scale, `(z => z + k)` etc.; a capture left at
-- LTInt would do INTEGER arith on boxed-float pointers → garbage).
export
capTypeOf : OrdMap (String, LTy) -> String -> LTy
capTypeOf env c = match omLookup c env
  Some (_, LTFloat) => LTFloat
  Some (_, LTFloatU) => LTFloat
  Some (_, LTFloatS) => LTFloat
  Some (_, LTU64) => LTU64
  Some (_, LTU64U) => LTU64
  Some (_, LTI64) => LTI64
  _ => LTInt

-- the live operand words for a captured-name list (looked up in the emit env).
-- Routed through lookupVarG (Mut) so an LTFloatU let-bound float is BOXED to an
-- i64 word before being stored into a closure capture slot (escape coercion) —
-- the closure ABI is uniform i64, and loadCaptures reads captures back as words.
export
capWords : Emit -> OrdMap (String, LTy) -> List String -> List String
capWords e env names = go names
  where
    go [] = []
    go (c :: rest) =
      let (op, _) = lookupVarG e env c
      op :: go rest

-- Whether [name] is a top-level value: one a module initialiser stores.
export
isGlobalValue : Emit -> String -> Bool
isGlobalValue e name = isSome (omLookup name !(globalsRegRef e))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "core_validate") ((mem "isUnprovidedOn" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "boxFloat" false) (mem "boxU64" false) (mem "loadBoxSlot" false) (mem "tagU32" false) (mem "tagI32" false) (mem "boxSlot" false) (mem "floatBox" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_externs") ((mem "unprovidedExtern" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "globalsRegRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "binderLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshReg" false) (mem "emit" false) (mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DTypeSig true "lookupVarG" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "lookupVarG" ((PVar "e") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatU"))) () (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "reg")) (EVar "LTFloat"))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatS"))) () (EBlock (DoLet false false (PVar "w") (EApp (EApp (EApp (EVar "floatBox") (EVar "e")) (EVar "reg")) (EApp (EApp (EVar "loadBoxSlot") (EVar "e")) (EVar "reg")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EVar "boxSlot") (EVar "reg")))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "w") (EVar "LTFloat"))))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTU64U"))) () (ETuple (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "reg")) (EVar "LTU64"))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTU32U"))) () (ETuple (EApp (EApp (EVar "tagU32") (EVar "e")) (EVar "reg")) (EVar "LTInt"))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTI32U"))) () (ETuple (EApp (EApp (EVar "tagI32") (EVar "e")) (EVar "reg")) (EVar "LTInt"))) (arm (PCon "Some" (PVar "vt")) () (EVar "vt")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EApp (EVar "globalsRegRef") (EVar "e")) "value")) (arm (PCon "Some" (PTuple (PCon "True") (PVar "ty"))) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "g") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "x"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr @"))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "ty"))))) (arm (PCon "Some" (PTuple (PCon "False") PWild)) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "g") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "x"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr @"))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTInt"))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "isUnprovidedOn") (EVar "LlvmBackend")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "x"))) (EApp (EApp (EVar "unprovidedExtern") (EVar "e")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "x"))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable '")) (EVar "x")) (ELit (LString "' (not a local, ctor, or known fn)"))))))))))
(DTypeSig true "stampWord" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyFun (TyTuple (TyCon "String") (TyCon "LTy")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "stampWord" ((PVar "e") (PVar "bid") (PTuple (PVar "v") (PCon "LTNum"))) (ETuple (EVar "v") (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid"))))
(DFunDef false "stampWord" (PWild PWild (PVar "vt")) (EVar "vt"))
(DTypeSig true "capTypeOf" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "LTy"))))
(DFunDef false "capTypeOf" ((PVar "env") (PVar "c")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloat"))) () (EVar "LTFloat")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatU"))) () (EVar "LTFloat")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatS"))) () (EVar "LTFloat")) (arm (PCon "Some" (PTuple PWild (PCon "LTU64"))) () (EVar "LTU64")) (arm (PCon "Some" (PTuple PWild (PCon "LTU64U"))) () (EVar "LTU64")) (arm (PCon "Some" (PTuple PWild (PCon "LTI64"))) () (EVar "LTI64")) (arm PWild () (EVar "LTInt"))))
(DTypeSig true "capWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "capWords" ((PVar "e") (PVar "env") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "op") PWild) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "c"))) (DoExpr (EBinOp "::" (EVar "op") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig true "isGlobalValue" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isGlobalValue" ((PVar "e") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EApp (EVar "globalsRegRef") (EVar "e"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "core_validate") ((mem "isUnprovidedOn" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "boxFloat" false) (mem "boxU64" false) (mem "loadBoxSlot" false) (mem "tagU32" false) (mem "tagI32" false) (mem "boxSlot" false) (mem "floatBox" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_externs") ((mem "unprovidedExtern" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "globalsRegRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapE" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "binderLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "freshReg" false) (mem "emit" false) (mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("frontend" "ast") ((mem "BinderId" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omLookup" false))))
(DTypeSig true "lookupVarG" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "lookupVarG" ((PVar "e") (PVar "env") (PVar "x")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatU"))) () (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "reg")) (EVar "LTFloat"))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatS"))) () (EBlock (DoLet false false (PVar "w") (EApp (EApp (EApp (EVar "floatBox") (EVar "e")) (EVar "reg")) (EApp (EApp (EVar "loadBoxSlot") (EVar "e")) (EVar "reg")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EApp (EVar "boxSlot") (EVar "reg")))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "w") (EVar "LTFloat"))))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTU64U"))) () (ETuple (EApp (EApp (EVar "boxU64") (EVar "e")) (EVar "reg")) (EVar "LTU64"))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTU32U"))) () (ETuple (EApp (EApp (EVar "tagU32") (EVar "e")) (EVar "reg")) (EVar "LTInt"))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTI32U"))) () (ETuple (EApp (EApp (EVar "tagI32") (EVar "e")) (EVar "reg")) (EVar "LTInt"))) (arm (PCon "Some" (PVar "vt")) () (EVar "vt")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EFieldAccess (EApp (EVar "globalsRegRef") (EVar "e")) "value")) (arm (PCon "Some" (PTuple (PCon "True") (PVar "ty"))) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "g") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "x"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr @"))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "ty"))))) (arm (PCon "Some" (PTuple (PCon "False") PWild)) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "g") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserGlobal") (EVar "x"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr @"))) (EApp (EVar "$core.display") (EVar "g"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTInt"))))) (arm (PCon "None") () (EIf (EApp (EApp (EVar "isUnprovidedOn") (EVar "LlvmBackend")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "x"))) (EApp (EApp (EVar "unprovidedExtern") (EVar "e")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "x"))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable '")) (EVar "x")) (ELit (LString "' (not a local, ctor, or known fn)"))))))))))
(DTypeSig true "stampWord" (TyFun (TyCon "Emit") (TyFun (TyCon "BinderId") (TyFun (TyTuple (TyCon "String") (TyCon "LTy")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "stampWord" ((PVar "e") (PVar "bid") (PTuple (PVar "v") (PCon "LTNum"))) (ETuple (EVar "v") (EApp (EApp (EVar "binderLTy") (EVar "e")) (EVar "bid"))))
(DFunDef false "stampWord" (PWild PWild (PVar "vt")) (EVar "vt"))
(DTypeSig true "capTypeOf" (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyCon "LTy"))))
(DFunDef false "capTypeOf" ((PVar "env") (PVar "c")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "c")) (EVar "env")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloat"))) () (EVar "LTFloat")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatU"))) () (EVar "LTFloat")) (arm (PCon "Some" (PTuple PWild (PCon "LTFloatS"))) () (EVar "LTFloat")) (arm (PCon "Some" (PTuple PWild (PCon "LTU64"))) () (EVar "LTU64")) (arm (PCon "Some" (PTuple PWild (PCon "LTU64U"))) () (EVar "LTU64")) (arm (PCon "Some" (PTuple PWild (PCon "LTI64"))) () (EVar "LTI64")) (arm PWild () (EVar "LTInt"))))
(DTypeSig true "capWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "capWords" ((PVar "e") (PVar "env") (PVar "names")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "op") PWild) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "c"))) (DoExpr (EBinOp "::" (EVar "op") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "names"))))
(DTypeSig true "isGlobalValue" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isGlobalValue" ((PVar "e") (PVar "name")) (EApp (EVar "isSome") (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EApp (EVar "globalsRegRef") (EVar "e"))))))
