# META
source_lines=290
stages=DESUGAR,MARK
# SOURCE
-- Closure cells: allocating one, the constant cell of a closure that captures
-- nothing, its vector entry, and the define that wraps a function as a value.

import backend.llvm_emit_calls.{
  wordProto, directCallWith, i64Ops, symRef, nativeIndirectCall
}
import backend.llvm_emit_cells.{allocCell, storeFields, loadField}
import backend.llvm_emit_globals.{emitGlobal, registerGlobal}
import backend.llvm_emit_literals.{constCellKey, noteStaticCell}
import backend.llvm_emit_params.{implParamDecls, closParam, paramDecls}
import backend.llvm_emit_sigs.{definedArity}
import backend.llvm_emit_state.{PackageCallbacks, Emit}
import backend.llvm_emit_text.{
  generatedName, withProgramScope, freshReg, liftDefine, emit, DefineSite(..),
  defineHeader, defineHeaderAs
}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_emit_vars.{capTypeOf, capWords}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..)
}
import backend.llvm_text_coverage.{CallModifier(..)}
import backend.runtime_layout.{closureCodeSlot, closureCaptureStart}
import frontend.ast.{Pat, Addr(..)}
import ir.core_ir.{CExpr(..)}
import support.ordmap.{OrdMap, omInsert, omLookup, omHasKey, omEmpty}

-- shadow-insert a placeholder env entry per run name (word "0", LTClosure) over
-- `env`, for capture-name computation only — siblings shadow the same name in the
-- enclosing scope, matching the old `sibEnv ++ env` first-match-wins concat.
export
sibPlaceholderEnv : List String -> OrdMap (String, LTy) -> OrdMap (String, LTy)
sibPlaceholderEnv [] env = env
sibPlaceholderEnv (n :: rest) env =
  sibPlaceholderEnv rest (omInsert n ("0", LTClosure) env)

-- a knot cell records the binding name, its allocated cell POINTER (for stores),
-- and its ordered capture-name list (matching the lifted define's field layout).
public export data KnotCell = KnotCell String String (List String)

-- store each knot cell's real capture words, read from the env that binds every
-- sibling, into its capture fields
export
knotPatch : Emit -> OrdMap (String, LTy) -> List KnotCell -> Unit
knotPatch e env xs0 = go xs0
  where
    go [] = ()
    go ((KnotCell _ cellPtr captureNames) :: rest) =
      let words = capWords e env captureNames
      storeFields e cellPtr words (closureCaptureStart - 1)
      go rest

-- `emitClosureAlloc` with `nCap` zero capture words, for a cell whose captures are
-- stored later (`knotPatch`).  Returns the raw cell pointer beside the word.
export
emitClosureAllocPatch : Emit -> String -> Int -> Int -> (String, String)
emitClosureAllocPatch e lamName callArity nCap =
  emitClosureCell e lamName callArity (zeroWords nCap)

-- Allocate a closure cell: the header is the call arity, and the fields are the code
-- pointer, the pointer a vector call enters by, and the captured words.
emitClosureCell : Emit -> String -> Int -> List String -> (String, String)
emitClosureCell e lamName arity captureWords =
  let codePtr = "ptrtoint (ptr @" ++ symRef e lamName ++ " to i64)"
  let vectorPtr = vectorCallPtr e arity
  allocCell e arity (codePtr :: vectorPtr :: captureWords)

zeroWords : Int -> List String
zeroWords n = if n <= 0 then [] else "0" :: zeroWords (n - 1)

-- load the `k` captured argument words from %clos fields 1..k (code_ptr is 0).
export
loadPapCaptures : Emit -> Int -> Int -> List String
loadPapCaptures e k i0 = go i0
  where
    go i
      | i >= k = []
      | otherwise =
        loadField e "%clos" (i + closureCaptureStart - 1) :: go (i + 1)

-- The runtime calls a borrowed argument vector; native calls retain their
-- individual word parameters. One adapter per arity bridges those conventions.
export
vectorCallPtr : Emit -> Int -> String
vectorCallPtr e arity =
  let sym = LN.llvmName (LN.LVectorCall arity)
  if omHasKey sym !e.sharedCallHelpers then
    ()
  else
    e.sharedCallHelpers := omInsert sym () !e.sharedCallHelpers
    e.vectorArities := arity :: !e.vectorArities
    withProgramScope e (_ =>
      emitVectorCallHelper e sym arity CCall NoTailCall
      emitVectorCallHelper
        e
        (LN.llvmName (LN.LVectorTail arity))
        arity
        TailCC
        MustTailCall)
  "ptrtoint (ptr @\{symRef e sym} to i64)"

emitVectorCallHelper : Emit ->
  String ->
  Int ->
  CallConvention ->
  CallModifier ->
  Unit
emitVectorCallHelper e sym arity convention modifier = liftDefine e (_ =>
  defineHeaderAs
    e
    "define internal"
    LiftedDefine
    sym
    (FuncProto
      convention
      "i64"
      [closParam, LlvmParam "ptr" "%argv"]
      " noinline")
  emit e "entry:"
  let args = vectorCallArgs e arity 0
  let code = loadField e "%clos" (closureCodeSlot - 1)
  emit e "  %callee = inttoptr i64 \{code} to ptr"
  let call =
    nativeIndirectCall e modifier "%callee" "i64" (i64Ops ("%clos" :: args))
  emit e ("  %result = " ++ call)
  emit e "  ret i64 %result")

vectorCallArgs : Emit -> Int -> Int -> List String
vectorCallArgs e arity start = go start
  where
    go i =
      if i >= arity then
        []
      else
        let p = freshReg e
        let w = freshReg e
        emit e "  \{p} = getelementptr i64, ptr %argv, i64 \{intToString i}"
        emit e "  \{w} = load i64, ptr \{p}"
        w :: go (i + 1)

export
wordNames : String -> Int -> Int -> List String
wordNames pre n i0 = go i0
  where
    go i
      | i >= n = []
      | otherwise = pre ++ intToString i :: go (i + 1)

-- Allocate a closure cell [ arity | code | vector code | capture0 .. ].  The code
-- takes the closure word and then `arity` words; the runtime applies the closure
-- through the vector entry, and decides exact, partial or over-application by the
-- arity word, which therefore has to equal the define's parameter count.
export
emitClosureAlloc : Emit -> String -> Int -> List String -> (String, LTy)
emitClosureAlloc e lamName arity captureWords =
  (snd (emitClosureCell e lamName arity captureWords), LTClosure)

-- The cell of a closure that captures nothing: every word is known when the program
-- is compiled, so it is one `internal constant` global, laid out as
-- `emitClosureCell` lays out the heap cell, and the word is a constant expression.
-- A closure cell is written after it is built only by `knotPatch`, and those cells
-- are allocated (`emitClosureAllocPatch`).
emitConstClosureCell : Emit -> String -> Int -> String
emitConstClosureCell e lamName arity =
  let codePtr = "ptrtoint (ptr @" ++ symRef e lamName ++ " to i64)"
  let vectorPtr = vectorCallPtr e arity
  let initBody =
    "[3 x i64] [i64 \{intToString arity}, i64 \{codePtr}, i64 \{vectorPtr}]"
  let key = constCellKey e initBody
  match omLookup key !e.closConstCache
    Some gname => "ptrtoint (ptr @" ++ symRef e gname ++ " to i64)"
    None =>
      let gname = generatedName e LN.GenCtorCell ""
      registerGlobal e False gname "[3 x i64]"
      emitGlobal e "@\{gname} = internal constant \{initBody}"
      noteStaticCell e gname 3
      e.closConstCache := omInsert key gname !e.closConstCache
      "ptrtoint (ptr @" ++ symRef e gname ++ " to i64)"

-- emitConstClosureCell as a closure value: the drop-in replacement for
-- `emitClosureAlloc e lam arity []`.
export
emitConstClosure : Emit -> String -> Int -> (String, LTy)
emitConstClosure e lamName arity =
  (emitConstClosureCell e lamName arity, LTClosure)

-- drop every occurrence of a name from a list (the recursive-closure self name is
-- removed from its own free-variable set before computing the capture set).
export
removeStr : String -> List String -> List String
removeStr _ [] = []
removeStr x (y :: ys) = if x == y then removeStr x ys else y :: removeStr x ys

-- eta-wrap a NAMED top-level function used as a value into a captureless static
-- closure whose lifted body forwards every argument to `@mdk_<fname>`.  The arity
-- is the function's defined parameter count.
export
emitEtaClosure : Emit -> String -> (String, LTy)
emitEtaClosure e fname =
  let arity = optionOr 0 (definedArity e (CVar fname AGlobal))
  let lamName = generatedName e LN.GenEta fname
  emitEtaDefine e lamName fname arity
  emitConstClosure e lamName arity

-- emit the captureless eta-forwarder `@mdk_etaN(i64 %clos, %arg…) { ret = call
-- @mdk_fname(%arg…); ret }` into the side buffer (same swap discipline).
emitEtaDefine : Emit -> String -> String -> Int -> Unit
emitEtaDefine e lamName fname arity = liftDefine e (_ =>
  defineHeader e LiftedDefine lamName (wordProto (etaParamDecls arity))
  emit e "entry:"
  let r = freshReg e
  let call =
    directCallWith
      e
      MustTailCall
      (Generated (LN.llvmName (LN.LUserFunction fname)))
      "i64"
      (i64Ops (argNames arity))
  emit e "  \{r} = \{call}"
  emit e ("  ret i64 " ++ r))

-- env binding `$eta_argK -> (%argK, LTInt)` for K in [i, arity) — so the
-- replayed applied-form emitter resolves each synthetic arg to its `%argK` reg.
export
etaArgEnv : Int -> Int -> OrdMap (String, LTy)
etaArgEnv n i =
  if i >= n then
    omEmpty
  else
    omInsert
      (etaArgName i)
      ("%arg" ++ intToString i, LTInt)
      (etaArgEnv n (i + 1))

-- the synthetic argument exprs `CVar "$eta_argK" AGlobal` for K in [i, arity).
export
etaArgVars : Int -> Int -> List CExpr
etaArgVars n i =
  if i >= n then [] else CVar (etaArgName i) AGlobal :: etaArgVars n (i + 1)

etaArgName : Int -> String
etaArgName i = "$eta_arg" ++ intToString i

-- the eta-define's `%arg0..%arg(n-1)` parameter OPERAND words (as raw register
-- strings), for an eta body that consumes operands directly (emitMethodArgDispatch)
-- rather than re-emitting CVars through an env.
export
argNames : Int -> List String
argNames n = wordNames "%arg" n 0

export
closureParamDecls : List Pat -> List LlvmParam
closureParamDecls pats = closParam :: paramDecls pats 0

-- the eta-forwarder's parameter list: `%clos` then `arity` `%argK`s.
export
etaParamDecls : Int -> List LlvmParam
etaParamDecls n = closParam :: implParamDecls n 0

-- the `%argK` operand names 0..n-1 (the eta-forwarder's call arguments).

-- bind each captured variable by loading `%clos` field i+1 (field 0 is code_ptr).
export
loadCaptures : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  Int ->
  OrdMap (String, LTy)
loadCaptures e env xs0 i0 = go xs0 i0
  where
    go [] _ = omEmpty
    go (c :: rest) i =
      let r = loadField e "%clos" (i + closureCaptureStart - 1)
      omInsert c (r, capTypeOf env c) (go rest (i + 1))

export
liftedAdapterType : String
liftedAdapterType = "{ ptr, ptr, i64, ptr }"

-- A function row carries its static closure; a global row the address of the
-- value's cell, which `mdk_vm_export_init` fills.
export
exportClosure : Emit -> PackageCallbacks -> String -> String
exportClosure e callbacks name = match omLookup name !callbacks.closures
  Some word => word
  None =>
    let (word, _) = emitEtaClosure e name
    callbacks.closures := omInsert name word !callbacks.closures
    word
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "i64Ops" false) (mem "symRef" false) (mem "nativeIndirectCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "allocCell" false) (mem "storeFields" false) (mem "loadField" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "constCellKey" false) (mem "noteStaticCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "implParamDecls" false) (mem "closParam" false) (mem "paramDecls" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "definedArity" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "PackageCallbacks" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "withProgramScope" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "llvm_emit_vars") ((mem "capTypeOf" false) (mem "capWords" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "closureCodeSlot" false) (mem "closureCaptureStart" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false) (mem "Addr" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omEmpty" false))))
(DTypeSig true "sibPlaceholderEnv" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "sibPlaceholderEnv" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "sibPlaceholderEnv" ((PCons (PVar "n") (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "sibPlaceholderEnv") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ETuple (ELit (LString "0")) (EVar "LTClosure"))) (EVar "env"))))
(DData Public "KnotCell" () ((variant "KnotCell" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "knotPatch" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "KnotCell")) (TyCon "Unit")))))
(DFunDef false "knotPatch" ((PVar "e") (PVar "env") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "KnotCell" PWild (PVar "cellPtr") (PVar "captureNames")) (PVar "rest"))) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captureNames"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeFields") (EVar "e")) (EVar "cellPtr")) (EVar "words")) (EBinOp "-" (EVar "closureCaptureStart") (ELit (LInt 1))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "emitClosureAllocPatch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "emitClosureAllocPatch" ((PVar "e") (PVar "lamName") (PVar "callArity") (PVar "nCap")) (EApp (EApp (EApp (EApp (EVar "emitClosureCell") (EVar "e")) (EVar "lamName")) (EVar "callArity")) (EApp (EVar "zeroWords") (EVar "nCap"))))
(DTypeSig false "emitClosureCell" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "emitClosureCell" ((PVar "e") (PVar "lamName") (PVar "arity") (PVar "captureWords")) (EBlock (DoLet false false (PVar "codePtr") (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "lamName"))) (ELit (LString " to i64)")))) (DoLet false false (PVar "vectorPtr") (EApp (EApp (EVar "vectorCallPtr") (EVar "e")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "allocCell") (EVar "e")) (EVar "arity")) (EBinOp "::" (EVar "codePtr") (EBinOp "::" (EVar "vectorPtr") (EVar "captureWords")))))))
(DTypeSig false "zeroWords" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "zeroWords" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBinOp "::" (ELit (LString "0")) (EApp (EVar "zeroWords") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTypeSig true "loadPapCaptures" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "loadPapCaptures" ((PVar "e") (PVar "k") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "k")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (ELit (LString "%clos"))) (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "closureCaptureStart")) (ELit (LInt 1)))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "vectorCallPtr" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "vectorCallPtr" ((PVar "e") (PVar "arity")) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorCall") (EVar "arity")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sharedCallHelpers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "vectorArities")) (EBinOp "::" (EVar "arity") (EUnOp "!" (EFieldAccess (EVar "e") "vectorArities"))))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitVectorCallHelper") (EVar "e")) (EVar "sym")) (EVar "arity")) (EVar "CCall")) (EVar "NoTailCall"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitVectorCallHelper") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorTail") (EVar "arity")))) (EVar "arity")) (EVar "TailCC")) (EVar "MustTailCall")))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString " to i64)"))))))
(DTypeSig false "emitVectorCallHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "CallConvention") (TyFun (TyCon "CallModifier") (TyCon "Unit")))))))
(DFunDef false "emitVectorCallHelper" ((PVar "e") (PVar "sym") (PVar "arity") (PVar "convention") (PVar "modifier")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "convention")) (ELit (LString "i64"))) (EListLit (EVar "closParam") (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))))) (ELit (LString " noinline"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "args") (EApp (EApp (EApp (EVar "vectorCallArgs") (EVar "e")) (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "code") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (ELit (LString "%clos"))) (EBinOp "-" (EVar "closureCodeSlot") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  %callee = inttoptr i64 ")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "nativeIndirectCall") (EVar "e")) (EVar "modifier")) (ELit (LString "%callee"))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EBinOp "::" (ELit (LString "%clos")) (EVar "args"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  %result = ")) (EVar "call")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 %result"))))))))
(DTypeSig false "vectorCallArgs" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "vectorCallArgs" ((PVar "e") (PVar "arity") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "arity")) (EListLit) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = getelementptr i64, ptr %argv, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EBinOp "::" (EVar "w") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig true "wordNames" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wordNames" ((PVar "pre") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EVar "pre") (EApp (EVar "intToString") (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "emitClosureAlloc" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitClosureAlloc" ((PVar "e") (PVar "lamName") (PVar "arity") (PVar "captureWords")) (ETuple (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "emitClosureCell") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EVar "captureWords"))) (EVar "LTClosure")))
(DTypeSig false "emitConstClosureCell" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "emitConstClosureCell" ((PVar "e") (PVar "lamName") (PVar "arity")) (EBlock (DoLet false false (PVar "codePtr") (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "lamName"))) (ELit (LString " to i64)")))) (DoLet false false (PVar "vectorPtr") (EApp (EApp (EVar "vectorCallPtr") (EVar "e")) (EVar "arity"))) (DoLet false false (PVar "initBody") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[3 x i64] [i64 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "codePtr"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "vectorPtr"))) (ELit (LString "]")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "constCellKey") (EVar "e")) (EVar "initBody"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "e") "closConstCache"))) (arm (PCon "Some" (PVar "gname")) () (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gname"))) (ELit (LString " to i64)")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "gname") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenCtorCell")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gname")) (ELit (LString "[3 x i64]")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "initBody"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gname")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closConstCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "gname")) (EUnOp "!" (EFieldAccess (EVar "e") "closConstCache"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gname"))) (ELit (LString " to i64)"))))))))))
(DTypeSig true "emitConstClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitConstClosure" ((PVar "e") (PVar "lamName") (PVar "arity")) (ETuple (EApp (EApp (EApp (EVar "emitConstClosureCell") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EVar "LTClosure")))
(DTypeSig true "removeStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "removeStr" (PWild (PList)) (EListLit))
(DFunDef false "removeStr" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "removeStr") (EVar "x")) (EVar "ys")) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "removeStr") (EVar "x")) (EVar "ys")))))
(DTypeSig true "emitEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitEtaClosure" ((PVar "e") (PVar "fname")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "definedArity") (EVar "e")) (EApp (EApp (EVar "CVar") (EVar "fname")) (EVar "AGlobal"))))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenEta")) (EVar "fname"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "fname")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "emitEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitEtaDefine" ((PVar "e") (PVar "lamName") (PVar "fname") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "fname"))))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EApp (EVar "argNames") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig true "etaArgEnv" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "etaArgEnv" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "omEmpty") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "etaArgName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EVar "etaArgEnv") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig true "etaArgVars" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "etaArgVars" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EBinOp "::" (EApp (EApp (EVar "CVar") (EApp (EVar "etaArgName") (EVar "i"))) (EVar "AGlobal")) (EApp (EApp (EVar "etaArgVars") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "etaArgName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "etaArgName" ((PVar "i")) (EBinOp "++" (ELit (LString "$eta_arg")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "argNames" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argNames" ((PVar "n")) (EApp (EApp (EApp (EVar "wordNames") (ELit (LString "%arg"))) (EVar "n")) (ELit (LInt 0))))
(DTypeSig true "closureParamDecls" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "LlvmParam"))))
(DFunDef false "closureParamDecls" ((PVar "pats")) (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "paramDecls") (EVar "pats")) (ELit (LInt 0)))))
(DTypeSig true "etaParamDecls" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam"))))
(DFunDef false "etaParamDecls" ((PVar "n")) (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "implParamDecls") (EVar "n")) (ELit (LInt 0)))))
(DTypeSig true "loadCaptures" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "loadCaptures" ((PVar "e") (PVar "env") (PVar "xs0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "omEmpty")) (clause ((PCons (PVar "c") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (ELit (LString "%clos"))) (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "closureCaptureStart")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ETuple (EVar "r") (EApp (EApp (EVar "capTypeOf") (EVar "env")) (EVar "c")))) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "i0"))))
(DTypeSig true "liftedAdapterType" (TyCon "String"))
(DFunDef false "liftedAdapterType" () (ELit (LString "{ ptr, ptr, i64, ptr }")))
(DTypeSig true "exportClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "PackageCallbacks") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "exportClosure" ((PVar "e") (PVar "callbacks") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "callbacks") "closures"))) (arm (PCon "Some" (PVar "word")) () (EVar "word")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "word") PWild) (EApp (EApp (EVar "emitEtaClosure") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "callbacks") "closures")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "word")) (EUnOp "!" (EFieldAccess (EVar "callbacks") "closures"))))) (DoExpr (EVar "word"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "i64Ops" false) (mem "symRef" false) (mem "nativeIndirectCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "allocCell" false) (mem "storeFields" false) (mem "loadField" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "constCellKey" false) (mem "noteStaticCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "implParamDecls" false) (mem "closParam" false) (mem "paramDecls" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "definedArity" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "PackageCallbacks" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "withProgramScope" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseGroup ("backend" "llvm_emit_vars") ((mem "capTypeOf" false) (mem "capWords" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "runtime_layout") ((mem "closureCodeSlot" false) (mem "closureCaptureStart" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false) (mem "Addr" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omEmpty" false))))
(DTypeSig true "sibPlaceholderEnv" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "sibPlaceholderEnv" ((PList) (PVar "env")) (EVar "env"))
(DFunDef false "sibPlaceholderEnv" ((PCons (PVar "n") (PVar "rest")) (PVar "env")) (EApp (EApp (EVar "sibPlaceholderEnv") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ETuple (ELit (LString "0")) (EVar "LTClosure"))) (EVar "env"))))
(DData Public "KnotCell" () ((variant "KnotCell" (ConPos (TyCon "String") (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) ())
(DTypeSig true "knotPatch" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "KnotCell")) (TyCon "Unit")))))
(DFunDef false "knotPatch" ((PVar "e") (PVar "env") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PCon "KnotCell" PWild (PVar "cellPtr") (PVar "captureNames")) (PVar "rest"))) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captureNames"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeFields") (EVar "e")) (EVar "cellPtr")) (EVar "words")) (EBinOp "-" (EVar "closureCaptureStart") (ELit (LInt 1))))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "emitClosureAllocPatch" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "emitClosureAllocPatch" ((PVar "e") (PVar "lamName") (PVar "callArity") (PVar "nCap")) (EApp (EApp (EApp (EApp (EVar "emitClosureCell") (EVar "e")) (EVar "lamName")) (EVar "callArity")) (EApp (EVar "zeroWords") (EVar "nCap"))))
(DTypeSig false "emitClosureCell" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "emitClosureCell" ((PVar "e") (PVar "lamName") (PVar "arity") (PVar "captureWords")) (EBlock (DoLet false false (PVar "codePtr") (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "lamName"))) (ELit (LString " to i64)")))) (DoLet false false (PVar "vectorPtr") (EApp (EApp (EVar "vectorCallPtr") (EVar "e")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "allocCell") (EVar "e")) (EVar "arity")) (EBinOp "::" (EVar "codePtr") (EBinOp "::" (EVar "vectorPtr") (EVar "captureWords")))))))
(DTypeSig false "zeroWords" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "zeroWords" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EListLit) (EBinOp "::" (ELit (LString "0")) (EApp (EVar "zeroWords") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))
(DTypeSig true "loadPapCaptures" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "loadPapCaptures" ((PVar "e") (PVar "k") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "k")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (ELit (LString "%clos"))) (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "closureCaptureStart")) (ELit (LInt 1)))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "vectorCallPtr" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "vectorCallPtr" ((PVar "e") (PVar "arity")) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorCall") (EVar "arity")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sharedCallHelpers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "vectorArities")) (EBinOp "::" (EVar "arity") (EUnOp "!" (EFieldAccess (EVar "e") "vectorArities"))))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitVectorCallHelper") (EVar "e")) (EVar "sym")) (EVar "arity")) (EVar "CCall")) (EVar "NoTailCall"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitVectorCallHelper") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorTail") (EVar "arity")))) (EVar "arity")) (EVar "TailCC")) (EVar "MustTailCall")))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "sym")))) (ELit (LString " to i64)"))))))
(DTypeSig false "emitVectorCallHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "CallConvention") (TyFun (TyCon "CallModifier") (TyCon "Unit")))))))
(DFunDef false "emitVectorCallHelper" ((PVar "e") (PVar "sym") (PVar "arity") (PVar "convention") (PVar "modifier")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "convention")) (ELit (LString "i64"))) (EListLit (EVar "closParam") (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))))) (ELit (LString " noinline"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "args") (EApp (EApp (EApp (EVar "vectorCallArgs") (EVar "e")) (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "code") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (ELit (LString "%clos"))) (EBinOp "-" (EVar "closureCodeSlot") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  %callee = inttoptr i64 ")) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "nativeIndirectCall") (EVar "e")) (EVar "modifier")) (ELit (LString "%callee"))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EBinOp "::" (ELit (LString "%clos")) (EVar "args"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  %result = ")) (EVar "call")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret i64 %result"))))))))
(DTypeSig false "vectorCallArgs" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "vectorCallArgs" ((PVar "e") (PVar "arity") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "arity")) (EListLit) (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = getelementptr i64, ptr %argv, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ""))))) (DoExpr (EBinOp "::" (EVar "w") (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig true "wordNames" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wordNames" ((PVar "pre") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EBinOp "++" (EVar "pre") (EApp (EVar "intToString") (EVar "i"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "emitClosureAlloc" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitClosureAlloc" ((PVar "e") (PVar "lamName") (PVar "arity") (PVar "captureWords")) (ETuple (EApp (EVar "snd") (EApp (EApp (EApp (EApp (EVar "emitClosureCell") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EVar "captureWords"))) (EVar "LTClosure")))
(DTypeSig false "emitConstClosureCell" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "emitConstClosureCell" ((PVar "e") (PVar "lamName") (PVar "arity")) (EBlock (DoLet false false (PVar "codePtr") (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "lamName"))) (ELit (LString " to i64)")))) (DoLet false false (PVar "vectorPtr") (EApp (EApp (EVar "vectorCallPtr") (EVar "e")) (EVar "arity"))) (DoLet false false (PVar "initBody") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "[3 x i64] [i64 ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "codePtr"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "vectorPtr"))) (ELit (LString "]")))) (DoLet false false (PVar "key") (EApp (EApp (EVar "constCellKey") (EVar "e")) (EVar "initBody"))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "e") "closConstCache"))) (arm (PCon "Some" (PVar "gname")) () (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gname"))) (ELit (LString " to i64)")))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "gname") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenCtorCell")) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "gname")) (ELit (LString "[3 x i64]")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "gname"))) (ELit (LString " = internal constant "))) (EApp (EVar "$core.display") (EVar "initBody"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "gname")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "closConstCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "key")) (EVar "gname")) (EUnOp "!" (EFieldAccess (EVar "e") "closConstCache"))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "gname"))) (ELit (LString " to i64)"))))))))))
(DTypeSig true "emitConstClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitConstClosure" ((PVar "e") (PVar "lamName") (PVar "arity")) (ETuple (EApp (EApp (EApp (EVar "emitConstClosureCell") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EVar "LTClosure")))
(DTypeSig true "removeStr" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "removeStr" (PWild (PList)) (EListLit))
(DFunDef false "removeStr" ((PVar "x") (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EVar "removeStr") (EVar "x")) (EVar "ys")) (EBinOp "::" (EVar "y") (EApp (EApp (EVar "removeStr") (EVar "x")) (EVar "ys")))))
(DTypeSig true "emitEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitEtaClosure" ((PVar "e") (PVar "fname")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "definedArity") (EVar "e")) (EApp (EApp (EVar "CVar") (EVar "fname")) (EVar "AGlobal"))))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenEta")) (EVar "fname"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "fname")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "emitEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitEtaDefine" ((PVar "e") (PVar "lamName") (PVar "fname") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "fname"))))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EApp (EVar "argNames") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig true "etaArgEnv" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "etaArgEnv" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "omEmpty") (EApp (EApp (EApp (EVar "omInsert") (EApp (EVar "etaArgName") (EVar "i"))) (ETuple (EBinOp "++" (ELit (LString "%arg")) (EApp (EVar "intToString") (EVar "i"))) (EVar "LTInt"))) (EApp (EApp (EVar "etaArgEnv") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig true "etaArgVars" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "CExpr")))))
(DFunDef false "etaArgVars" ((PVar "n") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EBinOp "::" (EApp (EApp (EVar "CVar") (EApp (EVar "etaArgName") (EVar "i"))) (EVar "AGlobal")) (EApp (EApp (EVar "etaArgVars") (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "etaArgName" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "etaArgName" ((PVar "i")) (EBinOp "++" (ELit (LString "$eta_arg")) (EApp (EVar "intToString") (EVar "i"))))
(DTypeSig true "argNames" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "argNames" ((PVar "n")) (EApp (EApp (EApp (EVar "wordNames") (ELit (LString "%arg"))) (EVar "n")) (ELit (LInt 0))))
(DTypeSig true "closureParamDecls" (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyCon "List") (TyCon "LlvmParam"))))
(DFunDef false "closureParamDecls" ((PVar "pats")) (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "paramDecls") (EVar "pats")) (ELit (LInt 0)))))
(DTypeSig true "etaParamDecls" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam"))))
(DFunDef false "etaParamDecls" ((PVar "n")) (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "implParamDecls") (EVar "n")) (ELit (LInt 0)))))
(DTypeSig true "loadCaptures" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Int") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "loadCaptures" ((PVar "e") (PVar "env") (PVar "xs0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EVar "omEmpty")) (clause ((PCons (PVar "c") (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (ELit (LString "%clos"))) (EBinOp "-" (EBinOp "+" (EVar "i") (EVar "closureCaptureStart")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "c")) (ETuple (EVar "r") (EApp (EApp (EVar "capTypeOf") (EVar "env")) (EVar "c")))) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "i0"))))
(DTypeSig true "liftedAdapterType" (TyCon "String"))
(DFunDef false "liftedAdapterType" () (ELit (LString "{ ptr, ptr, i64, ptr }")))
(DTypeSig true "exportClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "PackageCallbacks") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "exportClosure" ((PVar "e") (PVar "callbacks") (PVar "name")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "callbacks") "closures"))) (arm (PCon "Some" (PVar "word")) () (EVar "word")) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "word") PWild) (EApp (EApp (EVar "emitEtaClosure") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "callbacks") "closures")) (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "word")) (EUnOp "!" (EFieldAccess (EVar "callbacks") "closures"))))) (DoExpr (EVar "word"))))))
