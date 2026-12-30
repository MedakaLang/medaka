# META
source_lines=103
stages=DESUGAR,MARK
# SOURCE
-- A constructor applied to words, partially applied, or used as a function value.

import backend.llvm_emit_apply.{emitApplyAny}
import backend.llvm_emit_calls.{wordProto}
import backend.llvm_emit_cells.{emitCtorAlloc}
import backend.llvm_emit_closures.{
  loadPapCaptures,
  emitClosureAlloc,
  emitConstClosure,
  argNames,
  etaParamDecls,
}
import backend.llvm_emit_ctors.{ctorArity}
import list.{drop, take}
import backend.llvm_emit_state.{Emit}
import backend.llvm_emit_text.{
  generatedName,
  liftDefine,
  emit,
  DefineSite(..),
  defineHeader,
}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_symbol_names as LN
import backend.trmc_analysis.{lengthS}

-- #35: an APPLIED constructor, dispatched on saturation.  This is the arity check
-- that the emitVar-side comment below has always ASSUMED but which emitApp did not
-- actually perform: the ctor arm must not call `emitCtorAlloc` unconditionally, or an
-- UNDER-applied ctor (`Bin OAdd` for arity-3 `Bin`) allocates a `Bin` cell holding 1
-- of its 3 fields.  Saturating that later applies args to a DATA cell as if it were a
-- closure (@mdk_apply reads the ctor TAG out of the header as if it were an arity), so
-- the value carries the right tag but junk fields — a SILENT wrong-value miscompile:
-- `check` accepted, `run` was correct, `build` produced garbage (E-NONEXHAUSTIVE-MATCH).
--   • SATURATED (the overwhelmingly common case) ⇒ `emitCtorAlloc`, byte-identical to
--     before, so no gate/fixpoint churn.
--   • UNDER-applied ⇒ a ctor PAP (emitCtorPap): a real closure cell over the supplied
--     args whose forwarder allocates the cell once the rest arrive.
--   • OVER-applied ⇒ unreachable for a well-typed program (typecheck rejects applying
--     a data value), but route the surplus through the runtime @mdk_apply rather than
--     silently storing past the cell's end.
export
emitCtorApp : Emit -> String -> List String -> Int -> (String, LTy)
emitCtorApp e name argOps arity
  | lengthS argOps < arity = emitCtorPap e name argOps arity
  | lengthS argOps > arity =
    let (cw, _) = emitCtorAlloc e name (take arity argOps)
    (emitApplyAny e cw (drop arity argOps), LTInt)
  | otherwise = emitCtorAlloc e name argOps

-- the residual PAP closure for an UNDER-applied constructor.  Exactly the E22
-- method-PAP shape (emitMethodPap) with the dict captures dropped: the closure cell
-- captures the k supplied arg words, its recorded arity is the RESIDUAL (arity − k)
-- so a later over-application of the PAP still splits correctly, and the lifted
-- forwarder reloads the captures and allocates the cell from (supplied ++ fresh).
-- Equivalently: emitCtorEtaClosure (the captureless k==0 eta-wrapper below)
-- generalised to k > 0 supplied args.
emitCtorPap : Emit -> String -> List String -> Int -> (String, LTy)
emitCtorPap e name argOps arity =
  let remaining = arity - lengthS argOps
  let lamName = generatedName e LN.GenCtorPap name
  emitCtorPapDefine e lamName name arity (lengthS argOps)
  emitClosureAlloc e lamName remaining argOps

-- emit the under-applied-ctor PAP forwarder.  Closure cell layout: field 0 =
-- code_ptr, fields 1..S = the S supplied arg words.  The forwarder takes `remaining`
-- fresh `%argK` params, reloads the supplied words from fields 1..S, and allocates
-- the ctor cell from (supplied ++ fresh).  Side-buffer swap discipline is
-- emitCtorEtaDefine's, verbatim.
emitCtorPapDefine : Emit -> String -> String -> Int -> Int -> Unit
emitCtorPapDefine e lamName name arity supplied = liftDefine e (_ =>
  let remaining = arity - supplied
  defineHeader e LiftedDefine lamName (wordProto (etaParamDecls remaining))
  emit e "entry:"
  let suppliedOps = loadPapCaptures e supplied 0
  let (w, _) = emitCtorAlloc e name (suppliedOps ++ argNames remaining)
  emit e ("  ret i64 " ++ w))

-- a CONSTRUCTOR with arity>0 referenced as a FIRST-CLASS value (`map PVar vars`):
-- emitApp only builds the cell when the ctor is SATURATED (via emitCtorAlloc — see
-- emitCtorApp above, which now ENFORCES that), so a bare ctor name reaches emitVar.
-- Eta-wrap it into a captureless static closure whose lifted forwarder allocates the
-- ctor cell from its `%argK` words — mirrors emitEtaClosure (known-fn eta) but the
-- body is emitCtorAlloc, not a call.
-- (Arity-0 ctors stay the immediate `emitCtorAlloc e name []` in emitVar — already a
-- complete value, not a function.)
export
emitCtorEtaClosure : Emit -> String -> (String, LTy)
emitCtorEtaClosure e name =
  let arity = ctorArity e name
  let lamName = generatedName e LN.GenCtorEta name
  emitCtorEtaDefine e lamName name arity
  emitConstClosure e lamName arity

-- emit the captureless ctor-eta forwarder `@mdk_etacN(i64 %clos, %arg…) { <alloc
-- cell from %arg0..%argN-1>; ret }` into the side buffer (same swap discipline as
-- emitEtaDefine).
emitCtorEtaDefine : Emit -> String -> String -> Int -> Unit
emitCtorEtaDefine e lamName name arity = liftDefine e (_ =>
  defineHeader e LiftedDefine lamName (wordProto (etaParamDecls arity))
  emit e "entry:"
  let (w, _) = emitCtorAlloc e name (argNames arity)
  emit e ("  ret i64 " ++ w))
# DESUGAR
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitApplyAny" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "emitCtorAlloc" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "loadPapCaptures" false) (mem "emitClosureAlloc" false) (mem "emitConstClosure" false) (mem "argNames" false) (mem "etaParamDecls" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "ctorArity" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DTypeSig true "emitCtorApp" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitCtorApp" ((PVar "e") (PVar "name") (PVar "argOps") (PVar "arity")) (EIf (EBinOp "<" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "arity")) (EApp (EApp (EApp (EApp (EVar "emitCtorPap") (EVar "e")) (EVar "name")) (EVar "argOps")) (EVar "arity")) (EIf (EBinOp ">" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "arity")) (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EApp (EApp (EVar "take") (EVar "arity")) (EVar "argOps")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "emitApplyAny") (EVar "e")) (EVar "cw")) (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "argOps"))) (EVar "LTInt")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EVar "argOps")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "emitCtorPap" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitCtorPap" ((PVar "e") (PVar "name") (PVar "argOps") (PVar "arity")) (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "arity") (EApp (EVar "lengthS") (EVar "argOps")))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenCtorPap")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorPapDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EVar "arity")) (EApp (EVar "lengthS") (EVar "argOps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EVar "remaining")) (EVar "argOps")))))
(DTypeSig false "emitCtorPapDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitCtorPapDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity") (PVar "supplied")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "arity") (EVar "supplied"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "remaining"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "suppliedOps") (EApp (EApp (EApp (EVar "loadPapCaptures") (EVar "e")) (EVar "supplied")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EBinOp "++" (EVar "suppliedOps") (EApp (EVar "argNames") (EVar "remaining"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "w"))))))))
(DTypeSig true "emitCtorEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitCtorEtaClosure" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "name"))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenCtorEta")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitCtorEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "emitCtorEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitCtorEtaDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EApp (EVar "argNames") (EVar "arity")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "w"))))))))
# MARK
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitApplyAny" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "emitCtorAlloc" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "loadPapCaptures" false) (mem "emitClosureAlloc" false) (mem "emitConstClosure" false) (mem "argNames" false) (mem "etaParamDecls" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "ctorArity" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DTypeSig true "emitCtorApp" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitCtorApp" ((PVar "e") (PVar "name") (PVar "argOps") (PVar "arity")) (EIf (EBinOp "<" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "arity")) (EApp (EApp (EApp (EApp (EVar "emitCtorPap") (EVar "e")) (EVar "name")) (EVar "argOps")) (EVar "arity")) (EIf (EBinOp ">" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "arity")) (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EApp (EApp (EVar "take") (EVar "arity")) (EVar "argOps")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "emitApplyAny") (EVar "e")) (EVar "cw")) (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "argOps"))) (EVar "LTInt")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EVar "argOps")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "emitCtorPap" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitCtorPap" ((PVar "e") (PVar "name") (PVar "argOps") (PVar "arity")) (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "arity") (EApp (EVar "lengthS") (EVar "argOps")))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenCtorPap")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorPapDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EVar "arity")) (EApp (EVar "lengthS") (EVar "argOps")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EVar "remaining")) (EVar "argOps")))))
(DTypeSig false "emitCtorPapDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitCtorPapDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity") (PVar "supplied")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "arity") (EVar "supplied"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "remaining"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "suppliedOps") (EApp (EApp (EApp (EVar "loadPapCaptures") (EVar "e")) (EVar "supplied")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EBinOp "++" (EVar "suppliedOps") (EApp (EVar "argNames") (EVar "remaining"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "w"))))))))
(DTypeSig true "emitCtorEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitCtorEtaClosure" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "name"))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenCtorEta")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitCtorEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "emitCtorEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitCtorEtaDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EApp (EVar "argNames") (EVar "arity")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "w"))))))))
