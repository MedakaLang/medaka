# META
source_lines=381
stages=DESUGAR,MARK
# SOURCE
-- Applying a callee to words when the arities may differ: exact, partial and over
-- application, and the runtime helper that decides when neither side is known.

import backend.llvm_emit_calls.{
  wordProto, directCallWith, checkedDirectCall, rtLine, i64Ops, closureCall,
  nativeIndirectCall
}
import backend.llvm_emit_cells.{loadHeader, loadField}
import backend.llvm_emit_closures.{
  loadPapCaptures, emitClosureAlloc, etaParamDecls, argNames
}
import backend.llvm_emit_params.{tagToLTy}
import backend.llvm_emit_state.{isCurSelfFnParam, Emit, packageMode}
import backend.llvm_emit_text.{
  generatedName,
  withProgramScope,
  freshLocal,
  freshReg,
  liftDefine,
  emit,
  DefineSite(..),
  defineHeader,
  defineHeaderAs,
  emitEntryAlloca,
}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..)
}
import backend.llvm_text_coverage.{CallModifier(..)}
import backend.runtime_layout.{closureCodeSlot, closureCaptureStart}
import backend.trmc_analysis.{lengthS}
import ir.core_ir.{CExpr(..), CallMode(..)}
import ir.call_modes.{callModeFor}
import list.{drop, take}
import support.ordmap.{omInsert, omHasKey}
import support.util.{lookupAssoc}

-- the lifted symbol a saturated call through closure word `cw` may target
-- DIRECTLY: an `e.directFn` entry whose recorded arity is exactly `nargs`.  A
-- surplus or shortfall is deliberately NOT a hit — over- and under-application
-- must keep flowing through `emitIndirectMode`'s split/PAP paths unchanged.
export
directLamOf : Emit -> String -> Int -> Option String
directLamOf e cw nargs = do
  (lam, arity) <- lookupAssoc cw !e.directFn
  if arity == nargs then Some lam else None

-- An indirect call through closure word `cw` in the application's mode.  An exact,
-- partial or over application names a closure of known parameter count (a
-- let-group function); a dynamic one does not (a parameter, a closure pulled from a
-- container, a returned closure), so the runtime reads the arity from the cell:
-- exact ⇒ inline call; partial ⇒ PAP; over ⇒ saturate + reapply.  A callee of no
-- parameters is a value, so an over-application applies every argument to it.
export
emitIndirectMode : Emit ->
  String ->
  List String ->
  CExpr ->
  CallMode ->
  String ->
  (String, LTy)
emitIndirectMode e cw argOps hd CallExact site =
  (emitApplyAnyWith e OrdinaryCall site cw argOps, indirectRetTy e cw hd)
emitIndirectMode e cw argOps _ (CallPartial missing) _ =
  emitPapClosureIndirect e cw argOps (lengthS argOps + missing)
emitIndirectMode e cw argOps _ (CallOver _) site =
  (emitApplyAt e site cw argOps, LTInt)
emitIndirectMode e cw argOps hd CallDynamic site =
  (emitApplyAt e site cw argOps, indirectRetTy e cw hd)

-- Only the guarded native arm may use the individual-word tailcc entry.
emitNativeClosureCall : Emit -> CallModifier -> String -> List String -> String
emitNativeClosureCall e modifier cw argOps =
  let cp = loadField e cw (closureCodeSlot - 1)
  let fp = freshReg e
  emit e "  \{fp} = inttoptr i64 \{cp} to ptr"
  let r = freshReg e
  let call = closureCall e modifier fp (cw :: argOps)
  emit e "  \{r} = \{call}"
  r

-- the static result type of an indirect call: container when the head is a
-- self-returning function param of the current impl, else LTInt (unchanged).
indirectResultTy : Emit -> CExpr -> LTy
indirectResultTy e (CVar f _) =
  if isCurSelfFnParam e f then tagToLTy !e.curImplTag else LTInt
indirectResultTy _ _ = LTInt

-- the result type of an indirect call: a recorded float-returning closure (keyed by
-- the closure word `cw`) types its result LTFloat; otherwise the historical
-- indirectResultTy (self-fn-param container, else LTInt).
export
indirectRetTy : Emit -> String -> CExpr -> LTy
indirectRetTy e cw hd = match lookupAssoc cw !e.closureRetTy
  Some t => t
  None => indirectResultTy e hd

-- a direct call to a statically-resolved impl fn (RKey).  Nullary (argOps == [])
-- ⇒ `call @mdk_impl_<tag>_<method>()`, yielding the impl's value.  `resTy` is the
-- statically-inferred result type: LTInt for a scalar/element-returning method,
-- or the container (tagToLTy tag) for a returns-self method (map/ap/andThen) so
-- a downstream `++`/`::` types its operand correctly (native backend).
emitImplCall : Emit -> String -> List String -> LTy -> (String, LTy)
emitImplCall e fname argOps resTy =
  emitImplCallWith e OrdinaryCall fname argOps resTy

export
emitImplCallWith : Emit ->
  CallModifier ->
  String ->
  List String ->
  LTy ->
  (String, LTy)
emitImplCallWith e modifier fname argOps resTy =
  let call = directCallWith e modifier (Generated fname) "i64" (i64Ops argOps)
  let r = freshReg e
  emit e "  \{r} = \{call}"
  (r, resTy)

-- A direct call of define `sym` (already `mdk_`-prefixed) in [mode]: exact ⇒ the
-- plain call; partial ⇒ a residual closure capturing the supplied words, which
-- completes the call when the rest arrive; over ⇒ the call on the define's own
-- parameters, its result (a closure) applied to the rest.  A dynamic mode names no
-- parameter count, and the plain call passes every word.
export
emitCallMode : Emit -> String -> List String -> CallMode -> LTy -> (String, LTy)
emitCallMode e sym argOps (CallPartial missing) _ =
  emitPapClosure e sym argOps (lengthS argOps + missing)
emitCallMode e sym argOps (CallOver surplus) resTy =
  emitOverApp e sym argOps (lengthS argOps - surplus) resTy
emitCallMode e sym argOps _ resTy = emitImplCall e sym argOps resTy

-- A call of define `sym` whose parameter count [arity] is known only here: the impl a
-- dictionary slot or an RKey site selects, which no application stamp can name.  Its
-- mode is the one `core_ir_lower.callModeFor` gives every stamped application.
export
emitArityCall : Emit -> String -> List String -> Int -> LTy -> (String, LTy)
emitArityCall e sym argOps arity resTy =
  emitCallMode e sym argOps (callModeFor (Some arity) (lengthS argOps)) resTy

-- OVER-APPLICATION: a known fn of arity N applied to >N args (`makeAdder 10 5` —
-- makeAdder returns a closure that consumes the extra arg).  Saturate the direct
-- call with the FIRST N args, then apply the residual VALUE (a closure) to each
-- remaining arg through an indirect call (the same load-code_ptr / call-(closure,
-- arg) shape as emitIndirect).
emitOverApp : Emit -> String -> List String -> Int -> LTy -> (String, LTy)
emitOverApp e sym argOps arity resTy =
  let satArgs = take arity argOps
  let extra = drop arity argOps
  let (r0, _) = emitImplCallWith e NoTailCall sym satArgs resTy
  (emitApplyAny e r0 extra, LTInt)

-- ARITY-AWARE application of an OPAQUE closure word `cw` to `argOps` (count N): the
-- compile-time arity is unknown (a closure param, a container element, an over-app
-- residual), so the supplied count may not equal the closure's runtime arity.  Read
-- the arity from the cell header (field 0); if it equals N, inline the direct call
-- (the historical fast path); otherwise route through the runtime @mdk_apply, which
-- builds a PAP for a partial application, flattens a PAP, and splits an
-- over-application.  A PAP carries a -1 header so it never matches N (>=1) and always
-- takes the runtime path.  Uses an alloca result slot (like emitIf) so no phi
-- predecessor-label bookkeeping is needed.
export
emitApplyAny : Emit -> String -> List String -> String
emitApplyAny e cw args = emitApplyAt e "0" cw args

emitApplyAt : Emit -> String -> String -> List String -> String
emitApplyAt _ _ cw [] = cw
emitApplyAt e site cw args = emitApplyAnyWith e OrdinaryCall site cw args

export
emitApplyAnyWith : Emit ->
  CallModifier ->
  String ->
  String ->
  List String ->
  String
emitApplyAnyWith e modifier site cw argOps =
  let cmp = emitNativeEntryTest e cw (lengthS argOps)
  let m = intToString (freshLocal e)
  let fastL = "apfast" ++ m
  let slowL = "apslow" ++ m
  let endL = "apend" ++ m
  let slot = freshReg e
  emitEntryAlloca e ("  " ++ slot ++ " = alloca i64")
  emit e "  br i1 \{cmp}, label %\{fastL}, label %\{slowL}"
  emit e (fastL ++ ":")
  let rf = emitNativeClosureCall e modifier cw argOps
  emit e "  store i64 \{rf}, ptr \{slot}"
  emit e ("  br label %" ++ endL)
  emit e (slowL ++ ":")
  let rs = emitApplyRuntime e site cw argOps
  emit e "  store i64 \{rs}, ptr \{slot}"
  emit e ("  br label %" ++ endL)
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{slot}"
  r

-- `emitApplyAny` in the tail position of its define: each branch returns
-- its own result, so the exact-count call is followed by its `ret` with no join
-- block between them.
export
emitApplyAnyRet : Emit -> String -> String -> List String -> Unit
emitApplyAnyRet e site cw argOps =
  let cmp = emitNativeEntryTest e cw (lengthS argOps)
  let m = intToString (freshLocal e)
  let fastL = "apfast" ++ m
  let slowL = "apslow" ++ m
  emit e "  br i1 \{cmp}, label %\{fastL}, label %\{slowL}"
  emit e (fastL ++ ":")
  let rf = emitNativeClosureCall e MustTailCall cw argOps
  emit e ("  ret i64 " ++ rf)
  emit e (slowL ++ ":")
  let arity = lengthS argOps
  let sym = LN.llvmName (LN.LTailApply arity)
  if not (omHasKey sym !e.sharedCallHelpers) then
    e.sharedCallHelpers := omInsert sym () !e.sharedCallHelpers
    withProgramScope e (_ => emitTailApplyHelper e sym arity)
  let r = freshReg e
  let words = if packageMode e.input then site :: cw :: argOps else cw :: argOps
  let call =
    checkedDirectCall e MustTailCall TailCC (Generated sym) "i64" (i64Ops words)
  emit e "  \{r} = \{call}"
  emit e "  ret i64 \{r}"

-- The slow arm owns its argument slots until C returns a value or an adapter
-- and a heap argument vector. Each outgoing native call retires this frame.
emitTailApplyHelper : Emit -> String -> Int -> Unit
emitTailApplyHelper e sym arity = liftDefine e (_ =>
  let args = argNames arity
  let located = packageMode e.input
  let names = if located then "%site" :: "%clos" :: args else "%clos" :: args
  let params = map (name => LlvmParam "i64" name) names
  defineHeaderAs
    e
    "define internal"
    LiftedDefine
    sym
    (FuncProto TailCC "i64" params " noinline")
  emit e "entry:"
  let n = intToString arity
  emit e "  %argv = alloca i64, i64 \{n}"
  emit e "  %transfer = alloca { ptr, i64, ptr }"
  storeArgv e "%argv" args 0
  let operands =
    [("i64", "%clos"), ("i64", n), ("ptr", "%argv"), ("ptr", "%transfer")]
  if located then
    emit
      e
      (rtLine e "%value" "i64" "mdk_apply_at" (operands ++ [("i64", "%site")]))
  else
    emit e (rtLine e "%value" "i64" "mdk_apply_tail" operands)
  emit e "  %adapter = load ptr, ptr %transfer"
  emit e "  %ready = icmp ne ptr %adapter, null"
  emit e "  br i1 %ready, label %invoke, label %done"
  emit e "done:"
  emit e "  ret i64 %value"
  emit e "invoke:"
  emit
    e
    "  %cw.slot = getelementptr { ptr, i64, ptr }, ptr %transfer, i32 0, i32 1"
  emit e "  %cw = load i64, ptr %cw.slot"
  emit
    e
    "  %args.slot = getelementptr { ptr, i64, ptr }, ptr %transfer, i32 0, i32 2"
  emit e "  %args = load ptr, ptr %args.slot"
  let call = nativeIndirectCall e MustTailCall "%adapter" "i64" [
    ("i64", "%cw"),
    ("ptr", "%args"),
  ]
  emit e "  %result = \{call}"
  emit e "  ret i64 %result")

-- PAP headers never match an argument count, and a zero native entry selects
-- the vector ABI without interpreting the PAP's saved closure as code.
emitNativeEntryTest : Emit -> String -> Int -> String
emitNativeEntryTest e cw n =
  let hdr = loadHeader e cw
  let arityOk = freshReg e
  emit e "  \{arityOk} = icmp eq i64 \{hdr}, \{intToString n}"
  let cp = loadField e cw (closureCodeSlot - 1)
  let codeOk = freshReg e
  emit e "  \{codeOk} = icmp ne i64 \{cp}, 0"
  let cmp = freshReg e
  emit e "  \{cmp} = and i1 \{arityOk}, \{codeOk}"
  cmp

-- the runtime-generic path: materialize `argOps` into an [N x i64] alloca and call
-- @mdk_apply(cw, N, ptr).  Handles partial / over application + PAP flatten.
emitApplyRuntime : Emit -> String -> String -> List String -> String
emitApplyRuntime e site cw argOps =
  let n = lengthS argOps
  let arr = freshReg e
  emitEntryAlloca e "  \{arr} = alloca i64, i64 \{intToString n}"
  storeArgv e arr argOps 0
  let r = freshReg e
  let operands = [("i64", cw), ("i64", intToString n), ("ptr", arr)]
  if site == "0" then
    emit e (rtLine e r "i64" "__mdk_apply" operands)
  else
    emit
      e
      (rtLine
        e
        r
        "i64"
        "mdk_apply_at"
        (operands ++ [("ptr", "null"), ("i64", site)]))
  r

-- store each arg word into the argv alloca at index `i` (getelementptr i64 stride).
export
storeArgv : Emit -> String -> List String -> Int -> Unit
storeArgv e arr args0 i0 = go args0 i0
  where
    go [] _ = ()
    go (a :: rest) i =
      let p = freshReg e
      emit e "  \{p} = getelementptr i64, ptr \{arr}, i64 \{intToString i}"
      emit e "  store i64 \{a}, ptr \{p}"
      go rest (i + 1)

-- build a partial-application closure over `@fname` with `argOps` already-supplied
-- arg words captured.  Emits a forwarder `@mdk_pap_..(%clos, %arg0..%arg(rem-1))`
-- that loads the captured words from the closure cell (fields 1..k, code_ptr is
-- field 0) and tail-calls `@fname(captured.., remaining..)`; allocates the closure
-- capturing `argOps`.  The residual is a closure VALUE (LTClosure) consumed at an
-- indirect call site — the same cell shape emitClosureAlloc / emitIndirect use.
emitPapClosure : Emit -> String -> List String -> Int -> (String, LTy)
emitPapClosure e fname argOps arity =
  let supplied = lengthS argOps
  let remaining = arity - supplied
  let papName = generatedName e LN.GenNamedPap fname
  emitPapDefine e papName fname supplied remaining
  emitClosureAlloc e papName remaining argOps

-- emit the PAP forwarder define into the side buffer (same swap discipline as
-- emitEtaDefine).  `supplied` captured words are loaded from %clos fields 1..k;
-- `remaining` fresh %argK params follow; the body calls @fname with the captured
-- words first, then the fresh params, in original order, and returns the result.
emitPapDefine : Emit -> String -> String -> Int -> Int -> Unit
emitPapDefine e papName fname supplied remaining = liftDefine e (_ =>
  defineHeader e LiftedDefine papName (wordProto (etaParamDecls remaining))
  emit e "entry:"
  let capOps = loadPapCaptures e supplied 0
  let allArgs = capOps ++ argNames remaining
  let r = freshReg e
  let call =
    directCallWith e MustTailCall (Generated fname) "i64" (i64Ops allArgs)
  emit e "  \{r} = \{call}"
  emit e ("  ret i64 " ++ r))

-- UNDER-APPLICATION of an INDIRECT closure VALUE `cw` of arity `arity`, given
-- `argOps` supplied (1..arity-1).  Unlike emitPapClosure (which closes over a known
-- @fname symbol), here the callee is a runtime closure word, so the cell captures
-- BOTH the inner closure word and the supplied args: field 1 = inner closure, fields
-- 2.. = supplied args.  The forwarder loads them and does an INDIRECT call of the
-- inner closure with (supplied.. ++ remaining..) — now saturated.  Recorded with its
-- residual arity so a further over-application of the PAP also splits correctly.
emitPapClosureIndirect : Emit -> String -> List String -> Int -> (String, LTy)
emitPapClosureIndirect e cw argOps arity =
  let supplied = lengthS argOps
  let remaining = arity - supplied
  let papName = generatedName e LN.GenIndirectPap ""
  emitPapDefineIndirect e papName supplied remaining
  emitClosureAlloc e papName remaining (cw :: argOps)

-- emit the indirect-PAP forwarder define into the side buffer.  field 1 = the
-- captured inner closure word; fields 2.. = `supplied` captured arg words; then
-- `remaining` fresh %argK params.  Body: load the inner closure's code_ptr (its
-- field 0) and `call` it with (innerClosure, supplied.., remaining..).
emitPapDefineIndirect : Emit -> String -> Int -> Int -> Unit
emitPapDefineIndirect e papName supplied remaining = liftDefine e (_ =>
  defineHeader e LiftedDefine papName (wordProto (etaParamDecls remaining))
  emit e "entry:"
  let innerCw = loadField e "%clos" (closureCaptureStart - 1)
  let capOps = loadPapCaptures e (supplied + 1) 1
  let allArgs = capOps ++ argNames remaining
  emitApplyAnyRet e "0" innerCw allArgs)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "checkedDirectCall" false) (mem "rtLine" false) (mem "i64Ops" false) (mem "closureCall" false) (mem "nativeIndirectCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "loadHeader" false) (mem "loadField" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "loadPapCaptures" false) (mem "emitClosureAlloc" false) (mem "etaParamDecls" false) (mem "argNames" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "tagToLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "isCurSelfFnParam" false) (mem "Emit" false) (mem "packageMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "withProgramScope" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false) (mem "emitEntryAlloca" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "closureCodeSlot" false) (mem "closureCaptureStart" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CallMode" true))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "callModeFor" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DTypeSig true "directLamOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "directLamOf" ((PVar "e") (PVar "cw") (PVar "nargs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "cw")) (EUnOp "!" (EFieldAccess (EVar "e") "directFn")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lam") (PVar "arity")) () (EIf (EBinOp "==" (EVar "arity") (EVar "nargs")) (EApp (EVar "Some") (EVar "lam")) (EVar "None")))))))
(DTypeSig true "emitIndirectMode" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CallMode") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitIndirectMode" ((PVar "e") (PVar "cw") (PVar "argOps") (PVar "hd") (PCon "CallExact") (PVar "site")) (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "emitApplyAnyWith") (EVar "e")) (EVar "OrdinaryCall")) (EVar "site")) (EVar "cw")) (EVar "argOps")) (EApp (EApp (EApp (EVar "indirectRetTy") (EVar "e")) (EVar "cw")) (EVar "hd"))))
(DFunDef false "emitIndirectMode" ((PVar "e") (PVar "cw") (PVar "argOps") PWild (PCon "CallPartial" (PVar "missing")) PWild) (EApp (EApp (EApp (EApp (EVar "emitPapClosureIndirect") (EVar "e")) (EVar "cw")) (EVar "argOps")) (EBinOp "+" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "missing"))))
(DFunDef false "emitIndirectMode" ((PVar "e") (PVar "cw") (PVar "argOps") PWild (PCon "CallOver" PWild) (PVar "site")) (ETuple (EApp (EApp (EApp (EApp (EVar "emitApplyAt") (EVar "e")) (EVar "site")) (EVar "cw")) (EVar "argOps")) (EVar "LTInt")))
(DFunDef false "emitIndirectMode" ((PVar "e") (PVar "cw") (PVar "argOps") (PVar "hd") (PCon "CallDynamic") (PVar "site")) (ETuple (EApp (EApp (EApp (EApp (EVar "emitApplyAt") (EVar "e")) (EVar "site")) (EVar "cw")) (EVar "argOps")) (EApp (EApp (EApp (EVar "indirectRetTy") (EVar "e")) (EVar "cw")) (EVar "hd"))))
(DTypeSig false "emitNativeClosureCall" (TyFun (TyCon "Emit") (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitNativeClosureCall" ((PVar "e") (PVar "modifier") (PVar "cw") (PVar "argOps")) (EBlock (DoLet false false (PVar "cp") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "cw")) (EBinOp "-" (EVar "closureCodeSlot") (ELit (LInt 1))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "cp"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EVar "closureCall") (EVar "e")) (EVar "modifier")) (EVar "fp")) (EBinOp "::" (EVar "cw") (EVar "argOps")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "indirectResultTy" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "LTy"))))
(DFunDef false "indirectResultTy" ((PVar "e") (PCon "CVar" (PVar "f") PWild)) (EIf (EApp (EApp (EVar "isCurSelfFnParam") (EVar "e")) (EVar "f")) (EApp (EVar "tagToLTy") (EUnOp "!" (EFieldAccess (EVar "e") "curImplTag"))) (EVar "LTInt")))
(DFunDef false "indirectResultTy" (PWild PWild) (EVar "LTInt"))
(DTypeSig true "indirectRetTy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "LTy")))))
(DFunDef false "indirectRetTy" ((PVar "e") (PVar "cw") (PVar "hd")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "cw")) (EUnOp "!" (EFieldAccess (EVar "e") "closureRetTy"))) (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EApp (EApp (EVar "indirectResultTy") (EVar "e")) (EVar "hd")))))
(DTypeSig false "emitImplCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitImplCall" ((PVar "e") (PVar "fname") (PVar "argOps") (PVar "resTy")) (EApp (EApp (EApp (EApp (EApp (EVar "emitImplCallWith") (EVar "e")) (EVar "OrdinaryCall")) (EVar "fname")) (EVar "argOps")) (EVar "resTy")))
(DTypeSig true "emitImplCallWith" (TyFun (TyCon "Emit") (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitImplCallWith" ((PVar "e") (PVar "modifier") (PVar "fname") (PVar "argOps") (PVar "resTy")) (EBlock (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "modifier")) (EApp (EVar "Generated") (EVar "fname"))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "argOps")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "resTy")))))
(DTypeSig true "emitCallMode" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallMode") (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitCallMode" ((PVar "e") (PVar "sym") (PVar "argOps") (PCon "CallPartial" (PVar "missing")) PWild) (EApp (EApp (EApp (EApp (EVar "emitPapClosure") (EVar "e")) (EVar "sym")) (EVar "argOps")) (EBinOp "+" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "missing"))))
(DFunDef false "emitCallMode" ((PVar "e") (PVar "sym") (PVar "argOps") (PCon "CallOver" (PVar "surplus")) (PVar "resTy")) (EApp (EApp (EApp (EApp (EApp (EVar "emitOverApp") (EVar "e")) (EVar "sym")) (EVar "argOps")) (EBinOp "-" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "surplus"))) (EVar "resTy")))
(DFunDef false "emitCallMode" ((PVar "e") (PVar "sym") (PVar "argOps") PWild (PVar "resTy")) (EApp (EApp (EApp (EApp (EVar "emitImplCall") (EVar "e")) (EVar "sym")) (EVar "argOps")) (EVar "resTy")))
(DTypeSig true "emitArityCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitArityCall" ((PVar "e") (PVar "sym") (PVar "argOps") (PVar "arity") (PVar "resTy")) (EApp (EApp (EApp (EApp (EApp (EVar "emitCallMode") (EVar "e")) (EVar "sym")) (EVar "argOps")) (EApp (EApp (EVar "callModeFor") (EApp (EVar "Some") (EVar "arity"))) (EApp (EVar "lengthS") (EVar "argOps")))) (EVar "resTy")))
(DTypeSig false "emitOverApp" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitOverApp" ((PVar "e") (PVar "sym") (PVar "argOps") (PVar "arity") (PVar "resTy")) (EBlock (DoLet false false (PVar "satArgs") (EApp (EApp (EVar "take") (EVar "arity")) (EVar "argOps"))) (DoLet false false (PVar "extra") (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "argOps"))) (DoLet false false (PTuple (PVar "r0") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitImplCallWith") (EVar "e")) (EVar "NoTailCall")) (EVar "sym")) (EVar "satArgs")) (EVar "resTy"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "emitApplyAny") (EVar "e")) (EVar "r0")) (EVar "extra")) (EVar "LTInt")))))
(DTypeSig true "emitApplyAny" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitApplyAny" ((PVar "e") (PVar "cw") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitApplyAt") (EVar "e")) (ELit (LString "0"))) (EVar "cw")) (EVar "args")))
(DTypeSig false "emitApplyAt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitApplyAt" (PWild PWild (PVar "cw") (PList)) (EVar "cw"))
(DFunDef false "emitApplyAt" ((PVar "e") (PVar "site") (PVar "cw") (PVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "emitApplyAnyWith") (EVar "e")) (EVar "OrdinaryCall")) (EVar "site")) (EVar "cw")) (EVar "args")))
(DTypeSig true "emitApplyAnyWith" (TyFun (TyCon "Emit") (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "emitApplyAnyWith" ((PVar "e") (PVar "modifier") (PVar "site") (PVar "cw") (PVar "argOps")) (EBlock (DoLet false false (PVar "cmp") (EApp (EApp (EApp (EVar "emitNativeEntryTest") (EVar "e")) (EVar "cw")) (EApp (EVar "lengthS") (EVar "argOps")))) (DoLet false false (PVar "m") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "fastL") (EBinOp "++" (ELit (LString "apfast")) (EVar "m"))) (DoLet false false (PVar "slowL") (EBinOp "++" (ELit (LString "apslow")) (EVar "m"))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "apend")) (EVar "m"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitEntryAlloca") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "fastL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "slowL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "fastL") (ELit (LString ":"))))) (DoLet false false (PVar "rf") (EApp (EApp (EApp (EApp (EVar "emitNativeClosureCall") (EVar "e")) (EVar "modifier")) (EVar "cw")) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "rf"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "slowL") (ELit (LString ":"))))) (DoLet false false (PVar "rs") (EApp (EApp (EApp (EApp (EVar "emitApplyRuntime") (EVar "e")) (EVar "site")) (EVar "cw")) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "rs"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig true "emitApplyAnyRet" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "emitApplyAnyRet" ((PVar "e") (PVar "site") (PVar "cw") (PVar "argOps")) (EBlock (DoLet false false (PVar "cmp") (EApp (EApp (EApp (EVar "emitNativeEntryTest") (EVar "e")) (EVar "cw")) (EApp (EVar "lengthS") (EVar "argOps")))) (DoLet false false (PVar "m") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "fastL") (EBinOp "++" (ELit (LString "apfast")) (EVar "m"))) (DoLet false false (PVar "slowL") (EBinOp "++" (ELit (LString "apslow")) (EVar "m"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "fastL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "slowL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "fastL") (ELit (LString ":"))))) (DoLet false false (PVar "rf") (EApp (EApp (EApp (EApp (EVar "emitNativeClosureCall") (EVar "e")) (EVar "MustTailCall")) (EVar "cw")) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "rf")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "slowL") (ELit (LString ":"))))) (DoLet false false (PVar "arity") (EApp (EVar "lengthS") (EVar "argOps"))) (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LTailApply") (EVar "arity")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sharedCallHelpers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EApp (EApp (EApp (EVar "emitTailApplyHelper") (EVar "e")) (EVar "sym")) (EVar "arity")))))) (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "words") (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (EBinOp "::" (EVar "site") (EBinOp "::" (EVar "cw") (EVar "argOps"))) (EBinOp "::" (EVar "cw") (EVar "argOps")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedDirectCall") (EVar "e")) (EVar "MustTailCall")) (EVar "TailCC")) (EApp (EVar "Generated") (EVar "sym"))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "words")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "")))))))
(DTypeSig false "emitTailApplyHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "emitTailApplyHelper" ((PVar "e") (PVar "sym") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "args") (EApp (EVar "argNames") (EVar "arity"))) (DoLet false false (PVar "located") (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input"))) (DoLet false false (PVar "names") (EIf (EVar "located") (EBinOp "::" (ELit (LString "%site")) (EBinOp "::" (ELit (LString "%clos")) (EVar "args"))) (EBinOp "::" (ELit (LString "%clos")) (EVar "args")))) (DoLet false false (PVar "params") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EVar "name")))) (EVar "names"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EVar "params")) (ELit (LString " noinline"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EVar "arity"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  %argv = alloca i64, i64 ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %transfer = alloca { ptr, i64, ptr }")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeArgv") (EVar "e")) (ELit (LString "%argv"))) (EVar "args")) (ELit (LInt 0)))) (DoLet false false (PVar "operands") (EListLit (ETuple (ELit (LString "i64")) (ELit (LString "%clos"))) (ETuple (ELit (LString "i64")) (EVar "n")) (ETuple (ELit (LString "ptr")) (ELit (LString "%argv"))) (ETuple (ELit (LString "ptr")) (ELit (LString "%transfer"))))) (DoExpr (EIf (EVar "located") (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString "%value"))) (ELit (LString "i64"))) (ELit (LString "mdk_apply_at"))) (EBinOp "++" (EVar "operands") (EListLit (ETuple (ELit (LString "i64")) (ELit (LString "%site"))))))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString "%value"))) (ELit (LString "i64"))) (ELit (LString "mdk_apply_tail"))) (EVar "operands"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %adapter = load ptr, ptr %transfer")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %ready = icmp ne ptr %adapter, null")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  br i1 %ready, label %invoke, label %done")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "done:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 %value")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "invoke:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %cw.slot = getelementptr { ptr, i64, ptr }, ptr %transfer, i32 0, i32 1")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %cw = load i64, ptr %cw.slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %args.slot = getelementptr { ptr, i64, ptr }, ptr %transfer, i32 0, i32 2")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %args = load ptr, ptr %args.slot")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "nativeIndirectCall") (EVar "e")) (EVar "MustTailCall")) (ELit (LString "%adapter"))) (ELit (LString "i64"))) (EListLit (ETuple (ELit (LString "i64")) (ELit (LString "%cw"))) (ETuple (ELit (LString "ptr")) (ELit (LString "%args")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  %result = ")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 %result"))))))))
(DTypeSig false "emitNativeEntryTest" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "emitNativeEntryTest" ((PVar "e") (PVar "cw") (PVar "n")) (EBlock (DoLet false false (PVar "hdr") (EApp (EApp (EVar "loadHeader") (EVar "e")) (EVar "cw"))) (DoLet false false (PVar "arityOk") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "arityOk"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "hdr"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (DoLet false false (PVar "cp") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "cw")) (EBinOp "-" (EVar "closureCodeSlot") (ELit (LInt 1))))) (DoLet false false (PVar "codeOk") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "codeOk"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "cp"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = and i1 "))) (EApp (EVar "$core.display") (EVar "arityOk"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "codeOk"))) (ELit (LString ""))))) (DoExpr (EVar "cmp"))))
(DTypeSig false "emitApplyRuntime" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitApplyRuntime" ((PVar "e") (PVar "site") (PVar "cw") (PVar "argOps")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "argOps"))) (DoLet false false (PVar "arr") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitEntryAlloca") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "arr"))) (ELit (LString " = alloca i64, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeArgv") (EVar "e")) (EVar "arr")) (EVar "argOps")) (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "operands") (EListLit (ETuple (ELit (LString "i64")) (EVar "cw")) (ETuple (ELit (LString "i64")) (EApp (EVar "intToString") (EVar "n"))) (ETuple (ELit (LString "ptr")) (EVar "arr")))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LString "0"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "__mdk_apply"))) (EVar "operands"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_apply_at"))) (EBinOp "++" (EVar "operands") (EListLit (ETuple (ELit (LString "ptr")) (ELit (LString "null"))) (ETuple (ELit (LString "i64")) (EVar "site")))))))) (DoExpr (EVar "r"))))
(DTypeSig true "storeArgv" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "storeArgv" ((PVar "e") (PVar "arr") (PVar "args0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = getelementptr i64, ptr "))) (EApp (EVar "$core.display") (EVar "arr"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EApp (EVar "go") (EVar "args0")) (EVar "i0"))))
(DTypeSig false "emitPapClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitPapClosure" ((PVar "e") (PVar "fname") (PVar "argOps") (PVar "arity")) (EBlock (DoLet false false (PVar "supplied") (EApp (EVar "lengthS") (EVar "argOps"))) (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "arity") (EVar "supplied"))) (DoLet false false (PVar "papName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenNamedPap")) (EVar "fname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitPapDefine") (EVar "e")) (EVar "papName")) (EVar "fname")) (EVar "supplied")) (EVar "remaining"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "papName")) (EVar "remaining")) (EVar "argOps")))))
(DTypeSig false "emitPapDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitPapDefine" ((PVar "e") (PVar "papName") (PVar "fname") (PVar "supplied") (PVar "remaining")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "papName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "remaining"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "capOps") (EApp (EApp (EApp (EVar "loadPapCaptures") (EVar "e")) (EVar "supplied")) (ELit (LInt 0)))) (DoLet false false (PVar "allArgs") (EBinOp "++" (EVar "capOps") (EApp (EVar "argNames") (EVar "remaining")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EVar "fname"))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "allArgs")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig false "emitPapClosureIndirect" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitPapClosureIndirect" ((PVar "e") (PVar "cw") (PVar "argOps") (PVar "arity")) (EBlock (DoLet false false (PVar "supplied") (EApp (EVar "lengthS") (EVar "argOps"))) (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "arity") (EVar "supplied"))) (DoLet false false (PVar "papName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenIndirectPap")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPapDefineIndirect") (EVar "e")) (EVar "papName")) (EVar "supplied")) (EVar "remaining"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "papName")) (EVar "remaining")) (EBinOp "::" (EVar "cw") (EVar "argOps"))))))
(DTypeSig false "emitPapDefineIndirect" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitPapDefineIndirect" ((PVar "e") (PVar "papName") (PVar "supplied") (PVar "remaining")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "papName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "remaining"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "innerCw") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (ELit (LString "%clos"))) (EBinOp "-" (EVar "closureCaptureStart") (ELit (LInt 1))))) (DoLet false false (PVar "capOps") (EApp (EApp (EApp (EVar "loadPapCaptures") (EVar "e")) (EBinOp "+" (EVar "supplied") (ELit (LInt 1)))) (ELit (LInt 1)))) (DoLet false false (PVar "allArgs") (EBinOp "++" (EVar "capOps") (EApp (EVar "argNames") (EVar "remaining")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (ELit (LString "0"))) (EVar "innerCw")) (EVar "allArgs")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "checkedDirectCall" false) (mem "rtLine" false) (mem "i64Ops" false) (mem "closureCall" false) (mem "nativeIndirectCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "loadHeader" false) (mem "loadField" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "loadPapCaptures" false) (mem "emitClosureAlloc" false) (mem "etaParamDecls" false) (mem "argNames" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "tagToLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "isCurSelfFnParam" false) (mem "Emit" false) (mem "packageMode" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "withProgramScope" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false) (mem "emitEntryAlloca" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "closureCodeSlot" false) (mem "closureCaptureStart" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "CallMode" true))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "callModeFor" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "take" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "lookupAssoc" false))))
(DTypeSig true "directLamOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "directLamOf" ((PVar "e") (PVar "cw") (PVar "nargs")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "lookupAssoc") (EVar "cw")) (EUnOp "!" (EFieldAccess (EVar "e") "directFn")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "lam") (PVar "arity")) () (EIf (EBinOp "==" (EVar "arity") (EVar "nargs")) (EApp (EVar "Some") (EVar "lam")) (EVar "None")))))))
(DTypeSig true "emitIndirectMode" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyCon "CallMode") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitIndirectMode" ((PVar "e") (PVar "cw") (PVar "argOps") (PVar "hd") (PCon "CallExact") (PVar "site")) (ETuple (EApp (EApp (EApp (EApp (EApp (EVar "emitApplyAnyWith") (EVar "e")) (EVar "OrdinaryCall")) (EVar "site")) (EVar "cw")) (EVar "argOps")) (EApp (EApp (EApp (EVar "indirectRetTy") (EVar "e")) (EVar "cw")) (EVar "hd"))))
(DFunDef false "emitIndirectMode" ((PVar "e") (PVar "cw") (PVar "argOps") PWild (PCon "CallPartial" (PVar "missing")) PWild) (EApp (EApp (EApp (EApp (EVar "emitPapClosureIndirect") (EVar "e")) (EVar "cw")) (EVar "argOps")) (EBinOp "+" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "missing"))))
(DFunDef false "emitIndirectMode" ((PVar "e") (PVar "cw") (PVar "argOps") PWild (PCon "CallOver" PWild) (PVar "site")) (ETuple (EApp (EApp (EApp (EApp (EVar "emitApplyAt") (EVar "e")) (EVar "site")) (EVar "cw")) (EVar "argOps")) (EVar "LTInt")))
(DFunDef false "emitIndirectMode" ((PVar "e") (PVar "cw") (PVar "argOps") (PVar "hd") (PCon "CallDynamic") (PVar "site")) (ETuple (EApp (EApp (EApp (EApp (EVar "emitApplyAt") (EVar "e")) (EVar "site")) (EVar "cw")) (EVar "argOps")) (EApp (EApp (EApp (EVar "indirectRetTy") (EVar "e")) (EVar "cw")) (EVar "hd"))))
(DTypeSig false "emitNativeClosureCall" (TyFun (TyCon "Emit") (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitNativeClosureCall" ((PVar "e") (PVar "modifier") (PVar "cw") (PVar "argOps")) (EBlock (DoLet false false (PVar "cp") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "cw")) (EBinOp "-" (EVar "closureCodeSlot") (ELit (LInt 1))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "cp"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EVar "closureCall") (EVar "e")) (EVar "modifier")) (EVar "fp")) (EBinOp "::" (EVar "cw") (EVar "argOps")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "indirectResultTy" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "LTy"))))
(DFunDef false "indirectResultTy" ((PVar "e") (PCon "CVar" (PVar "f") PWild)) (EIf (EApp (EApp (EVar "isCurSelfFnParam") (EVar "e")) (EVar "f")) (EApp (EVar "tagToLTy") (EUnOp "!" (EFieldAccess (EVar "e") "curImplTag"))) (EVar "LTInt")))
(DFunDef false "indirectResultTy" (PWild PWild) (EVar "LTInt"))
(DTypeSig true "indirectRetTy" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "LTy")))))
(DFunDef false "indirectRetTy" ((PVar "e") (PVar "cw") (PVar "hd")) (EMatch (EApp (EApp (EVar "lookupAssoc") (EVar "cw")) (EUnOp "!" (EFieldAccess (EVar "e") "closureRetTy"))) (arm (PCon "Some" (PVar "t")) () (EVar "t")) (arm (PCon "None") () (EApp (EApp (EVar "indirectResultTy") (EVar "e")) (EVar "hd")))))
(DTypeSig false "emitImplCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitImplCall" ((PVar "e") (PVar "fname") (PVar "argOps") (PVar "resTy")) (EApp (EApp (EApp (EApp (EApp (EVar "emitImplCallWith") (EVar "e")) (EVar "OrdinaryCall")) (EVar "fname")) (EVar "argOps")) (EVar "resTy")))
(DTypeSig true "emitImplCallWith" (TyFun (TyCon "Emit") (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitImplCallWith" ((PVar "e") (PVar "modifier") (PVar "fname") (PVar "argOps") (PVar "resTy")) (EBlock (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "modifier")) (EApp (EVar "Generated") (EVar "fname"))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "argOps")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "resTy")))))
(DTypeSig true "emitCallMode" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallMode") (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitCallMode" ((PVar "e") (PVar "sym") (PVar "argOps") (PCon "CallPartial" (PVar "missing")) PWild) (EApp (EApp (EApp (EApp (EVar "emitPapClosure") (EVar "e")) (EVar "sym")) (EVar "argOps")) (EBinOp "+" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "missing"))))
(DFunDef false "emitCallMode" ((PVar "e") (PVar "sym") (PVar "argOps") (PCon "CallOver" (PVar "surplus")) (PVar "resTy")) (EApp (EApp (EApp (EApp (EApp (EVar "emitOverApp") (EVar "e")) (EVar "sym")) (EVar "argOps")) (EBinOp "-" (EApp (EVar "lengthS") (EVar "argOps")) (EVar "surplus"))) (EVar "resTy")))
(DFunDef false "emitCallMode" ((PVar "e") (PVar "sym") (PVar "argOps") PWild (PVar "resTy")) (EApp (EApp (EApp (EApp (EVar "emitImplCall") (EVar "e")) (EVar "sym")) (EVar "argOps")) (EVar "resTy")))
(DTypeSig true "emitArityCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitArityCall" ((PVar "e") (PVar "sym") (PVar "argOps") (PVar "arity") (PVar "resTy")) (EApp (EApp (EApp (EApp (EApp (EVar "emitCallMode") (EVar "e")) (EVar "sym")) (EVar "argOps")) (EApp (EApp (EVar "callModeFor") (EApp (EVar "Some") (EVar "arity"))) (EApp (EVar "lengthS") (EVar "argOps")))) (EVar "resTy")))
(DTypeSig false "emitOverApp" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitOverApp" ((PVar "e") (PVar "sym") (PVar "argOps") (PVar "arity") (PVar "resTy")) (EBlock (DoLet false false (PVar "satArgs") (EApp (EApp (EVar "take") (EVar "arity")) (EVar "argOps"))) (DoLet false false (PVar "extra") (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "argOps"))) (DoLet false false (PTuple (PVar "r0") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitImplCallWith") (EVar "e")) (EVar "NoTailCall")) (EVar "sym")) (EVar "satArgs")) (EVar "resTy"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "emitApplyAny") (EVar "e")) (EVar "r0")) (EVar "extra")) (EVar "LTInt")))))
(DTypeSig true "emitApplyAny" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))
(DFunDef false "emitApplyAny" ((PVar "e") (PVar "cw") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitApplyAt") (EVar "e")) (ELit (LString "0"))) (EVar "cw")) (EVar "args")))
(DTypeSig false "emitApplyAt" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitApplyAt" (PWild PWild (PVar "cw") (PList)) (EVar "cw"))
(DFunDef false "emitApplyAt" ((PVar "e") (PVar "site") (PVar "cw") (PVar "args")) (EApp (EApp (EApp (EApp (EApp (EVar "emitApplyAnyWith") (EVar "e")) (EVar "OrdinaryCall")) (EVar "site")) (EVar "cw")) (EVar "args")))
(DTypeSig true "emitApplyAnyWith" (TyFun (TyCon "Emit") (TyFun (TyCon "CallModifier") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))))))
(DFunDef false "emitApplyAnyWith" ((PVar "e") (PVar "modifier") (PVar "site") (PVar "cw") (PVar "argOps")) (EBlock (DoLet false false (PVar "cmp") (EApp (EApp (EApp (EVar "emitNativeEntryTest") (EVar "e")) (EVar "cw")) (EApp (EVar "lengthS") (EVar "argOps")))) (DoLet false false (PVar "m") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "fastL") (EBinOp "++" (ELit (LString "apfast")) (EVar "m"))) (DoLet false false (PVar "slowL") (EBinOp "++" (ELit (LString "apslow")) (EVar "m"))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "apend")) (EVar "m"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitEntryAlloca") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "fastL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "slowL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "fastL") (ELit (LString ":"))))) (DoLet false false (PVar "rf") (EApp (EApp (EApp (EApp (EVar "emitNativeClosureCall") (EVar "e")) (EVar "modifier")) (EVar "cw")) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "rf"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "slowL") (ELit (LString ":"))))) (DoLet false false (PVar "rs") (EApp (EApp (EApp (EApp (EVar "emitApplyRuntime") (EVar "e")) (EVar "site")) (EVar "cw")) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "rs"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig true "emitApplyAnyRet" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "emitApplyAnyRet" ((PVar "e") (PVar "site") (PVar "cw") (PVar "argOps")) (EBlock (DoLet false false (PVar "cmp") (EApp (EApp (EApp (EVar "emitNativeEntryTest") (EVar "e")) (EVar "cw")) (EApp (EVar "lengthS") (EVar "argOps")))) (DoLet false false (PVar "m") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "fastL") (EBinOp "++" (ELit (LString "apfast")) (EVar "m"))) (DoLet false false (PVar "slowL") (EBinOp "++" (ELit (LString "apslow")) (EVar "m"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "fastL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "slowL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "fastL") (ELit (LString ":"))))) (DoLet false false (PVar "rf") (EApp (EApp (EApp (EApp (EVar "emitNativeClosureCall") (EVar "e")) (EVar "MustTailCall")) (EVar "cw")) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "rf")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "slowL") (ELit (LString ":"))))) (DoLet false false (PVar "arity") (EApp (EVar "lengthS") (EVar "argOps"))) (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LTailApply") (EVar "arity")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers")))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sharedCallHelpers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EApp (EApp (EApp (EVar "emitTailApplyHelper") (EVar "e")) (EVar "sym")) (EVar "arity")))))) (ELit LUnit))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "words") (EIf (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input")) (EBinOp "::" (EVar "site") (EBinOp "::" (EVar "cw") (EVar "argOps"))) (EBinOp "::" (EVar "cw") (EVar "argOps")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "checkedDirectCall") (EVar "e")) (EVar "MustTailCall")) (EVar "TailCC")) (EApp (EVar "Generated") (EVar "sym"))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "words")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "")))))))
(DTypeSig false "emitTailApplyHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "emitTailApplyHelper" ((PVar "e") (PVar "sym") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "args") (EApp (EVar "argNames") (EVar "arity"))) (DoLet false false (PVar "located") (EApp (EVar "packageMode") (EFieldAccess (EVar "e") "input"))) (DoLet false false (PVar "names") (EIf (EVar "located") (EBinOp "::" (ELit (LString "%site")) (EBinOp "::" (ELit (LString "%clos")) (EVar "args"))) (EBinOp "::" (ELit (LString "%clos")) (EVar "args")))) (DoLet false false (PVar "params") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EVar "name")))) (EVar "names"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EVar "params")) (ELit (LString " noinline"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EVar "arity"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  %argv = alloca i64, i64 ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %transfer = alloca { ptr, i64, ptr }")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeArgv") (EVar "e")) (ELit (LString "%argv"))) (EVar "args")) (ELit (LInt 0)))) (DoLet false false (PVar "operands") (EListLit (ETuple (ELit (LString "i64")) (ELit (LString "%clos"))) (ETuple (ELit (LString "i64")) (EVar "n")) (ETuple (ELit (LString "ptr")) (ELit (LString "%argv"))) (ETuple (ELit (LString "ptr")) (ELit (LString "%transfer"))))) (DoExpr (EIf (EVar "located") (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString "%value"))) (ELit (LString "i64"))) (ELit (LString "mdk_apply_at"))) (EBinOp "++" (EVar "operands") (EListLit (ETuple (ELit (LString "i64")) (ELit (LString "%site"))))))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString "%value"))) (ELit (LString "i64"))) (ELit (LString "mdk_apply_tail"))) (EVar "operands"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %adapter = load ptr, ptr %transfer")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %ready = icmp ne ptr %adapter, null")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  br i1 %ready, label %invoke, label %done")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "done:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 %value")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "invoke:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %cw.slot = getelementptr { ptr, i64, ptr }, ptr %transfer, i32 0, i32 1")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %cw = load i64, ptr %cw.slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %args.slot = getelementptr { ptr, i64, ptr }, ptr %transfer, i32 0, i32 2")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %args = load ptr, ptr %args.slot")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "nativeIndirectCall") (EVar "e")) (EVar "MustTailCall")) (ELit (LString "%adapter"))) (ELit (LString "i64"))) (EListLit (ETuple (ELit (LString "i64")) (ELit (LString "%cw"))) (ETuple (ELit (LString "ptr")) (ELit (LString "%args")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  %result = ")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 %result"))))))))
(DTypeSig false "emitNativeEntryTest" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "emitNativeEntryTest" ((PVar "e") (PVar "cw") (PVar "n")) (EBlock (DoLet false false (PVar "hdr") (EApp (EApp (EVar "loadHeader") (EVar "e")) (EVar "cw"))) (DoLet false false (PVar "arityOk") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "arityOk"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "hdr"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (DoLet false false (PVar "cp") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "cw")) (EBinOp "-" (EVar "closureCodeSlot") (ELit (LInt 1))))) (DoLet false false (PVar "codeOk") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "codeOk"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "cp"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = and i1 "))) (EApp (EVar "$core.display") (EVar "arityOk"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "codeOk"))) (ELit (LString ""))))) (DoExpr (EVar "cmp"))))
(DTypeSig false "emitApplyRuntime" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "emitApplyRuntime" ((PVar "e") (PVar "site") (PVar "cw") (PVar "argOps")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "argOps"))) (DoLet false false (PVar "arr") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emitEntryAlloca") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "arr"))) (ELit (LString " = alloca i64, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeArgv") (EVar "e")) (EVar "arr")) (EVar "argOps")) (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "operands") (EListLit (ETuple (ELit (LString "i64")) (EVar "cw")) (ETuple (ELit (LString "i64")) (EApp (EVar "intToString") (EVar "n"))) (ETuple (ELit (LString "ptr")) (EVar "arr")))) (DoExpr (EIf (EBinOp "==" (EVar "site") (ELit (LString "0"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "__mdk_apply"))) (EVar "operands"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_apply_at"))) (EBinOp "++" (EVar "operands") (EListLit (ETuple (ELit (LString "ptr")) (ELit (LString "null"))) (ETuple (ELit (LString "i64")) (EVar "site")))))))) (DoExpr (EVar "r"))))
(DTypeSig true "storeArgv" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "storeArgv" ((PVar "e") (PVar "arr") (PVar "args0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (ELit LUnit)) (clause ((PCons (PVar "a") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = getelementptr i64, ptr "))) (EApp (EVar "$core.display") (EVar "arr"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EApp (EVar "go") (EVar "args0")) (EVar "i0"))))
(DTypeSig false "emitPapClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitPapClosure" ((PVar "e") (PVar "fname") (PVar "argOps") (PVar "arity")) (EBlock (DoLet false false (PVar "supplied") (EApp (EVar "lengthS") (EVar "argOps"))) (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "arity") (EVar "supplied"))) (DoLet false false (PVar "papName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenNamedPap")) (EVar "fname"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitPapDefine") (EVar "e")) (EVar "papName")) (EVar "fname")) (EVar "supplied")) (EVar "remaining"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "papName")) (EVar "remaining")) (EVar "argOps")))))
(DTypeSig false "emitPapDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitPapDefine" ((PVar "e") (PVar "papName") (PVar "fname") (PVar "supplied") (PVar "remaining")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "papName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "remaining"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "capOps") (EApp (EApp (EApp (EVar "loadPapCaptures") (EVar "e")) (EVar "supplied")) (ELit (LInt 0)))) (DoLet false false (PVar "allArgs") (EBinOp "++" (EVar "capOps") (EApp (EVar "argNames") (EVar "remaining")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EVar "fname"))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "allArgs")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig false "emitPapClosureIndirect" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitPapClosureIndirect" ((PVar "e") (PVar "cw") (PVar "argOps") (PVar "arity")) (EBlock (DoLet false false (PVar "supplied") (EApp (EVar "lengthS") (EVar "argOps"))) (DoLet false false (PVar "remaining") (EBinOp "-" (EVar "arity") (EVar "supplied"))) (DoLet false false (PVar "papName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenIndirectPap")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitPapDefineIndirect") (EVar "e")) (EVar "papName")) (EVar "supplied")) (EVar "remaining"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "papName")) (EVar "remaining")) (EBinOp "::" (EVar "cw") (EVar "argOps"))))))
(DTypeSig false "emitPapDefineIndirect" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitPapDefineIndirect" ((PVar "e") (PVar "papName") (PVar "supplied") (PVar "remaining")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "papName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "remaining"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "innerCw") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (ELit (LString "%clos"))) (EBinOp "-" (EVar "closureCaptureStart") (ELit (LInt 1))))) (DoLet false false (PVar "capOps") (EApp (EApp (EApp (EVar "loadPapCaptures") (EVar "e")) (EBinOp "+" (EVar "supplied") (ELit (LInt 1)))) (ELit (LInt 1)))) (DoLet false false (PVar "allArgs") (EBinOp "++" (EVar "capOps") (EApp (EVar "argNames") (EVar "remaining")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (ELit (LString "0"))) (EVar "innerCw")) (EVar "allArgs")))))))
