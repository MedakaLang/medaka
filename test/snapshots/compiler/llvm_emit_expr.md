# META
source_lines=3979
stages=DESUGAR,MARK
# SOURCE
-- The expression emitter. One Core node is lowered at a time, and nearly every
-- construct holds subexpressions, so these functions call each other in one cycle:
-- a construct belongs here when it must emit a subexpression, and what it does with
-- the operands' words belongs in the module that owns them.

import backend.emit_plan.{interfaceSlots}
import backend.emit_support.{
  isFallthroughSentinel, appParts, appSourceLoc, siteLiteralLoc, isExactCall,
  isTailCall
}
import backend.extern_catalog.{LlvmFamily(..), llvmFamily}
import backend.float_reads.{floatReads}
import backend.let_group_uses.{closureUses}
import backend.llvm_emit_apply.{
  directLamOf, emitIndirectMode, indirectRetTy, emitImplCallWith, emitCallMode,
  emitApplyAnyWith, emitApplyAnyRet, storeArgv
}
import backend.llvm_emit_arg_dispatch.{emitMethodArgDispatch}
import backend.llvm_emit_arith.{
  emitDivRem, intRawBitOp, emitW64Op, constNanFold, fenceFloatOperand,
  emitU64ArithW, u64Op, emitIntArithChecked, emitOverflowChecked,
  emitIntDivZeroChecked, emitDivZeroGuard, emitU64CmpW, w64Pred, u64Pred,
  emitValueCmp, emitValueEq, emitStrCmp, boolFromI1, emitW64Neg
}
import backend.llvm_emit_arrays.{
  emitArrayAlloc, emitArrayDynAlloc, loadFieldDyn, storeFieldDyn, emitRtList,
  emitConstList
}
import backend.llvm_emit_boxes.{
  untagInt, tagInt, ensureFloatDot, boxFloat, boxU64, boxI64, boxW64, w64LTy,
  unboxU64, unboxFloat, tagW32, boxesHandedOn, loadBoxSlot, rawOfWord,
  wordOfRaw, tagU32, tagI32, untagU32, u32Const, copyDouble, openBoxSlot,
  unpackFloat, packFloat, emitRawWordRet, emitJoinedRet
}
import backend.llvm_emit_calls.{
  wordProto, directCallWith, wordCall, rtLine, i64Ops, symRef,
  sourceCallModifier, emitDirectTailCall
}
import backend.llvm_emit_cells.{
  emitCtorAlloc, staticSomeWord, ctorFieldWords, loadTag, loadField,
  gapSwitchHead, discReg, discExpected, emitStoreBarrier, buildUpdateWords
}
import backend.llvm_emit_closures.{
  sibPlaceholderEnv, KnotCell(..), knotPatch, emitClosureAllocPatch, argNames,
  emitClosureAlloc, emitConstClosure, removeStr, emitEtaClosure, etaArgEnv,
  etaArgVars, closureParamDecls, etaParamDecls, loadCaptures, liftedAdapterType,
  exportClosure
}
import backend.llvm_emit_ctor_values.{emitCtorApp, emitCtorEtaClosure}
import backend.llvm_emit_ctors.{
  isCtor, ctorArity, cellTag, conHeadInfo, switchIsExhaustive, coveredCtorNames,
  switchDiscRep, ctag
}
import backend.llvm_emit_dest.{
  emitDestCell, gDispIsFn, gDispFnArity, trmcStoreParamSlots, gDispLabel,
  gDispSpine
}
import backend.llvm_emit_dicts.{
  emitIntNumTest, emitDictApp, dictWordsOf, dictWordOfRoute
}
import backend.llvm_emit_externs.{
  plannedArgument, isAnyExtern, isRefCellName, isConstantName,
  notAnExternFamily, ffiSigOf, ffiSymOf, isFfiExtern, ffiExternArity,
  externArity
}
import backend.llvm_emit_ffi.{ffiMarshalOut, ffiArrayCopyBack, ffiEmitCall}
import backend.llvm_emit_impls.{
  bareMethodDeclaredArity, implForSite, implEntryFnName, isImplMethod
}
import backend.llvm_emit_literals.{
  emitConstantVar, emitLit, allConstWords, emitConstDataCell
}
import backend.llvm_emit_methods.{
  emitMethod, emitMethodValue, emitDictValue, staticEntryDictRoutes,
  emitMethodEtaClosure
}
import backend.llvm_emit_ops.{
  isArithOp, isEqOp, intOp, floatOp, numOp, intPred, floatPred, isCmpOp
}
import backend.llvm_emit_or_arms.{leafArm, orJoinEdge, orPhis, emitArmWord}
import backend.llvm_emit_params.{
  implParamDecls, closParam, implParamEnv, ftClause, chainNextLabel,
  implScrutVars, clauseArm, implRows, paramEnv
}
import backend.llvm_emit_patterns.{
  refutableCsLet, emitRefutableCsLet, allGuardsEmittable, bindArm, emitRefutArm,
  bindPattern, emitRefutMatch, emitFloatLitEq
}
import backend.llvm_emit_raw_exprs.{
  staticIsU64, isW32Head, isTruncate32, mayBeFloat, isFloatLit, floatLetBudget,
  static32Kind, u64Escapes, isW64RawKernel, computesAsDouble, FloatCall(..),
  floatCallOf, floatComputes, argDoubles, floatVarReg, scalarTagIsFloat,
  scalarTagIsInt, isFloatFieldAccess
}
import backend.llvm_emit_shapes.{
  flattenConcat, letBinds, takeFnRun, clausesReads, clausePairs, hasArgs,
  clauseArity, allPVar
}
import backend.llvm_emit_sigs.{
  isKnownFn, canonFnName, fnRetTy, rawWorkerRet, rawWorkerCall,
  rawWorkerReturning, rawWorkerReturning32, tailWorker
}
import backend.llvm_emit_sites.{
  emitFallthrough, siteFtLabel, siteImm, siteOperand, emitSiteLiteral,
  emitTrapCall, emitFailTrap, packageCallSite
}
import backend.llvm_emit_slots.{slotOf, loadSlot}
import backend.llvm_emit_state.{
  TrmcCtx(..), GDispCtx(..), gapE, gapU, gapEnv, TailDefine(..),
  ClauseReturn(..), PackageCallbacks, Emit, bufRef, lamsRef, OrScope(..),
  OrJoin, isOwnClosure, tailDefineSym, tailDefineRet
}
import backend.llvm_emit_static_types.{
  recordClosureResult, recordFloatClosureResult, patLTy, typeOf
}
import backend.llvm_emit_text.{
  generatedName, freshLocal, freshReg, beginDefine, endDefine, liftDefine, emit,
  DefineSite(..), defineHeader, defineHeaderAs, closeDefine, runtimeName
}
import backend.llvm_emit_types.{
  fieldNameToLTy, LTy(..), isLocal, RawKind(..), RawWorker(..), rawKindOfHead,
  rawKindTy, isRawWord, isRaw32, sameRawKind, w32LocalLTy, isStrLTy, isU64LTy,
  isI64LTy, isLTUnknown, keepInEnv, envMergeL, dedupS, DiscRep, runtimeLTy
}
import backend.llvm_emit_vars.{lookupVarG, stampWord, capWords, isGlobalValue}
import backend.llvm_emit_vm_transfer.{
  emitPackageTailCall, fileBoundArgs, emitFileBoundRet, emitVmBridgeArguments,
  emitTransferTo, emitVmBridgeValue
}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..)
}
import backend.llvm_text_coverage.{CallModifier(..)}
import backend.llvm_vm_bridge.{tailsToExport}
import backend.native_call_plan.{
  NativeArgument(..), NativeResult(..), emitterCall
}
import backend.trmc_analysis.{
  flattenApp, lengthS, freeVars, bindNames, isCtorTail, isSelfSatApp, selfFree,
  consTailArgs, ctorTailName, ctorTailLeadFields, ctorTailSelfIdx,
  dispIsBaseLeaf, dispCallee, dispSaturates, lastStmtExpr
}
import frontend.ast.{
  Lit(..), Pat(..), Route(..), Loc, BinderId, noDeclLoc, fixedWidthMask,
  isI32Head, isI64Head, isBoxed64Head
}
import ir.core_ir.{
  CExpr(..), MethodEvidence(..), isGivenRooted, isRuntimeBoundHead,
  runtimeBoundKind, CField(..), CBind(..), CClause(..), CStmt(..), CArm,
  CGuard(..), CTree(..), CTBranch(..), CHead(..), FailSite(..), CallMode(..),
  CallSite(..), intNumTestName, siteSentinelName
}
import ir.match_tree.{compileTree, patNeedsGuard}
import ir.core_walk.{fieldExpr, patBinders}
import ir.match_decision.{sharedArms}
import list.{drop, mapWithIndex, take, zip}
import support.ordmap.{
  OrdMap, omInsert, omLookup, omHasKey, omFromNames, omFromPairs, omSize,
  omEmpty
}
import support.util.{
  reverseL, listLen, contains, filterList, anyList, startsWith, isEmptyL
}
import types.runtime_types.{RuntimeType(..)}

export
emitExpr : Emit -> OrdMap (String, LTy) -> CExpr -> (String, LTy)
emitExpr e _ (CLit l) = emitLit e l
emitExpr e env (CVar x _) = emitVar e env x
emitExpr e env (CBinPrim op l r tag site) = emitBin e env op l r tag site
emitExpr e env (CUnOp op x tag loc) = emitUn e env op x tag loc
emitExpr e env (CIf c t f) = emitIf e env c t f
emitExpr e env (CLet recF pat e1 e2) = emitLet e env recF pat e1 e2
emitExpr e env (CLetGroup binds body) = emitLetGroup e env binds body
emitExpr e env (CBlock stmts) = emitBlock e env stmts
emitExpr e env (app@(CApp _ _ _)) = emitApp e env app
emitExpr e env (CLam pats body) = emitLam e env pats body
emitExpr e env (CDecision scrut arms tree) = emitDecision e env scrut arms tree
emitExpr e env (CTuple es) = emitTuple e env es
emitExpr e env (CRecord name fields) = emitRecordCreate e env name fields
emitExpr e env (CFieldAccess ex label _ ord) =
  emitFieldAccess e env ex label ord
emitExpr e env (CRecordUpdate name base updates) =
  emitRecordUpdate e env name base updates
emitExpr e env (CVariantUpdate con base updates) =
  emitVariantUpdate e env con base updates
emitExpr e env (CMethod name ev) = emitMethodValue e env name ev
emitExpr e env (CDict name routes) = emitDictValue e env name routes
emitExpr e env (CArray es) = emitArrayCreate e env es
emitExpr e env (CRangeArray lo hi incl) = emitRangeArray e env lo hi incl
emitExpr e env (CList es) = emitList e env es
emitExpr e env (CStatic x) = emitStaticData e env x
emitExpr e env (CRangeList lo hi incl) = emitRangeList e env lo hi incl
emitExpr e _ other = gapE e ("unsupported Core IR node " ++ ctag other)

-- A marked node is closed, immutable data: every cell becomes an `internal constant`
-- global (deduped by `emitConstDataCell`) and the word is a constant expression, so
-- nothing is allocated.  The layouts are those of `emitCtorAlloc`, `emitTuple`,
-- `emitConstList` and `emitRecordCreate`.  Equal constants in one scope share a
-- cell.  The globals carry no unnamed_addr, so the linker cannot merge cells
-- across scopes.  The address-compare fallbacks in `mdk_value_eq` and its
-- relatives are reachable only by values whose type was lost.
emitStaticData : Emit -> OrdMap (String, LTy) -> CExpr -> (String, LTy)
emitStaticData e env (CApp (CVar "Some" _) [x] _) =
  (staticSomeWord (staticWord e env x), LTCon)
emitStaticData e env (CApp (CVar c _) args _) =
  (emitConstDataCell e (cellTag e c) (staticWords e env args), LTCon)
emitStaticData e env (CTuple es) =
  (emitConstDataCell e (cellTag e "$tuple") (staticWords e env es), LTCon)
emitStaticData e env (CList es) = emitConstList e (staticWords e env es)
emitStaticData e env (CBinPrim "::" l r _ _) =
  (emitConstDataCell e (cellTag e "Cons") (staticWords e env [l, r]), LTCon)
emitStaticData e env (CRecord name fields) = (
  emitConstDataCell
    e
    (cellTag e name)
    (staticWords e env (map fieldExpr fields)),
  LTCon,
)
emitStaticData e env leaf = emitExpr e env leaf

staticWord : Emit -> OrdMap (String, LTy) -> CExpr -> String
staticWord e env x = fst (emitStaticData e env x)

staticWords : Emit -> OrdMap (String, LTy) -> List CExpr -> List String
staticWords e env xs = map (staticWord e env) xs

-- a variable occurrence: a bare constructor name is a NULLARY ADT value
-- → allocate its heap cell; a bare KNOWN top-level FUNCTION name used as a VALUE
-- (not the head of a saturated call) must become a closure, so eta-wrap
-- it into a captureless static closure forwarding to `@mdk_<name>`; anything else
-- is a let/param-bound local operand.
--
-- The math/bound constants (`pi`/`e`/`intMaxBound`/…) are ordinary PRELUDE
-- bindings, so a LOCAL of the same name must shadow them — check the local env
-- FIRST for those; `otherwise` is one of them (a local `otherwise` is that local,
-- and the prelude's reaches the emitter under its core-encoded name).  `True`/`False`
-- and constructors are reserved, so they stay ahead of the env check.
-- This matters for real code: the self-hosted lexer uses `e` as a parameter name
-- pervasively (`let e = identEnd …`); intercepting it as Euler's number wrecked
-- every `substr … e` call (B1 bootstrap bug).
emitVar : Emit -> OrdMap (String, LTy) -> String -> (String, LTy)
emitVar e env x =
  if x == "True" then
    ("3", LTBool)
  else if x == "False" then
    ("1", LTBool)
  else if isLocal env x then
    lookupVarG e env x
  else if isConstantName e x then
    emitConstantVar e (runtimeName e x)
  else if isCtor e x then
    if ctorArity e x == 0 then emitCtorAlloc e x [] else emitCtorEtaClosure e x
  else if isKnownFn e x then
    emitEtaClosure e x
  else if isKnownFn e (canonFnName e x) then
    emitEtaClosure e (canonFnName e x)
  else if isAnyExtern e x then
    emitExternEtaClosure e x
  else if isFfiExtern e x then
    emitFfiEtaClosure e x
  else if isImplMethod e x then
    emitMethodEtaClosure e x
  else
    lookupVarG e env x

-- The String externs that are one call of a C function, which returns a cell of the
-- collected heap (compiler/RUNTIME-DESIGN.md §5).
emitStrExtern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitStrExtern e env "stringLength" args = match emitArgs e env args
  [a] =>
    let p = freshReg e
    emit e "  \{p} = inttoptr i64 \{a} to ptr"
    let cpp = freshReg e
    emit e "  \{cpp} = getelementptr i8, ptr \{p}, i64 16"
    let n = freshReg e
    emit e "  \{n} = load i64, ptr \{cpp}"
    (tagInt e n, LTInt)
  _ => panic "llvm: stringLength takes one argument"
-- INTRINSIC: load byte_len@8, tag it
emitStrExtern e env "stringByteLength" args = match emitArgs e env args
  [a] =>
    let p = freshReg e
    emit e "  \{p} = inttoptr i64 \{a} to ptr"
    let bp = freshReg e
    emit e "  \{bp} = getelementptr i8, ptr \{p}, i64 8"
    let n = freshReg e
    emit e "  \{n} = load i64, ptr \{bp}"
    (tagInt e n, LTInt)
  _ => panic "llvm: stringByteLength takes one argument"
emitStrExtern e env name args = emitPlannedNative e env name args

-- numeric conversion externs.
-- intToFloat / floatToInt are INTRINSIC: inline sitofp / fptosi + box/untag.
emitNumExtern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitNumExtern e env "intToFloat" args = match emitArgs e env args
  [a] =>
    let i = untagInt e a
    let r = freshReg e
    emit e "  \{r} = sitofp i64 \{i} to double"
    (boxFloat e r, LTFloat)
  _ => panic "llvm: intToFloat takes exactly one argument"
-- floatToInt saturates: NaN gives 0, and a double outside Int's range the nearer
-- bound.  A plain `fptosi` of such a double is poison, which x86 reads back as
-- whatever the register held (#346).  `llvm.fptosi.sat` saturates to i64's bounds,
-- wider than Int's -2^62 .. 2^62 - 1, so the result is clamped to those before it is
-- tagged.
emitNumExtern e env "floatToInt" [a] =
  let d = emitFloatD e env a
  let r = freshReg e
  emit e (rtLine e r "i64" "llvm.fptosi.sat.i64.f64" [("double", d)])
  let hi = freshReg e
  emit e "  \{hi} = icmp sgt i64 \{r}, 4611686018427387903"
  let rhi = freshReg e
  emit e "  \{rhi} = select i1 \{hi}, i64 4611686018427387903, i64 \{r}"
  let lo = freshReg e
  emit e "  \{lo} = icmp slt i64 \{rhi}, -4611686018427387904"
  let rlo = freshReg e
  emit e "  \{rlo} = select i1 \{lo}, i64 -4611686018427387904, i64 \{rhi}"
  (tagInt e rlo, LTInt)
emitNumExtern _ _ "floatToInt" _ =
  panic "llvm: floatToInt takes exactly one argument"
emitNumExtern e env name args = emitPlannedNative e env name args

-- Each argument of a planned call as its C operand, evaluated left to right.
plannedOperands : Emit ->
  OrdMap (String, LTy) ->
  List NativeArgument ->
  List CExpr ->
  List (String, String)
plannedOperands e env kinds args = map operand (zip kinds args)
  where
    operand (UnboxFloat, a) = ("double", emitFloatD e env a)
    operand (kind, a) = plannedArgument e (kind, fst (emitExpr e env a))

-- One call into the C runtime, read off the extern's native call plan.
-- An extern whose path is an authority takes, after its value arguments, the
-- authority granted for each path (EFFECTS-SEMANTICS §8): elaboration saturates
-- every use of one, and the plan's lowered arity counts them.
emitPlannedNative : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitPlannedNative e env name args = match emitterCall name
  Err fault => gapE e (display fault)
  Ok None => gapE e ("missing native call plan for " ++ name)
  Ok (Some plan) =>
    if lengthS args /= plan.shape.loweredCoreArity then
      gapE e ("native call arity mismatch for " ++ name)
    else
      let arguments = plannedOperands e env plan.arguments args
      let ty =
        option LTCon (value => value) (fieldNameToLTy plan.shape.resultHead)
      match plan.result
        ReturnNever => gapE e "nonreturning native calls require abort lowering"
        ReturnUnit =>
          emit e (rtLine e "" "void" plan.symbol arguments)
          ("1", LTUnit)
        ReturnWord | TagInt | WrapInt | BoxFloat =>
          let result = freshReg e
          emit
            e
            (rtLine
              e
              result
              (if plan.result == BoxFloat then "double" else "i64")
              plan.symbol
              arguments)
          match plan.result
            TagInt | WrapInt => (tagInt e result, ty)
            BoxFloat => (boxFloat e result, LTFloat)
            _ => (result, ty)

-- abort externs.
-- panic/exit terminate the process; the call itself never returns, so the
-- auto-print emitted downstream is dead code.  Return ("1", LTUnit) so
-- emitPrint sees LTUnit (safe) rather than LTCon/LTClosure (compile panic).
emitAbortExtern : Loc ->
  Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
-- panicAt (site, msg): `panic msg` reporting the packed site.  The lowering
-- passes a trap-site literal, which is packed here straight to the immediate.
emitAbortExtern _ e env "panicAt" [site, msg] = match emitArgs e env [msg]
  [m] =>
    let raw = match siteLiteralLoc site
      Some l => siteImm e l
      None => untagInt e (fst (emitExpr e env site))
    emitTrapCall e "mdk_panic" [m] raw
    ("1", LTUnit)
  _ => panic "llvm: emitAbortExtern: panicAt takes a site and a message"
emitAbortExtern loc e env name args = match emitArgs e env args
  [a] =>
    if name == "indexError" then
      -- indexError carries its message into the coded E-INDEX-OOB abort
      -- (@mdk_oob_msg), which prints "runtime error [E-INDEX-OOB]: <msg>" --
      -- the same line the interpreter has always printed.  `a` is a tagged
      -- string pointer passed through unchanged, as in the panic/exit branch
      -- below; only the int-carrying arms untag.
      emitTrapCall e "mdk_oob_msg" [a] (siteImm e loc)
      ("1", LTUnit)
    else if name == "indexErrorAt" then
      -- indexErrorAt carries the offending index into the abort (@mdk_oob_at),
      -- which formats it -- so a built binary prints the same "index N out of
      -- bounds" text `run` does without the caller interpolating a string on a
      -- path whose inline budget cannot afford one (#1787).  The arg is a RAW
      -- i64 there, as in sliceError.
      let idx_raw = untagInt e a
      emitTrapCall e "mdk_oob_at" [idx_raw] (siteImm e loc)
      ("1", LTUnit)
    else
      if name == "panic" then
        emitTrapCall e "mdk_panic" [a] (siteImm e loc)
      else
        emit e (rtLine e "" "void" "mdk_exit" (i64Ops [a]))
      ("1", LTUnit)
  [a, b] =>
    if name == "sliceError" then
      -- sliceError (lo, hiIncl) reuses the existing coded E-SLICE-OOB abort
      -- (@mdk_slice_oob), which prints `slice [lo..hi] out of bounds`.  Both
      -- args are RAW i64s there, so untag the tagged-Int operands first.
      let lo_raw = untagInt e a
      let hi_raw = untagInt e b
      emitTrapCall e "mdk_slice_oob" [lo_raw, hi_raw] (siteImm e loc)
      ("1", LTUnit)
    else if name == "indexErrorAtSite" then
      -- indexErrorAtSite (site, idx): indexErrorAt idx reporting the caller's
      -- packed site, which an `Index` impl's twin receives as a parameter.
      let idx_raw = untagInt e b
      emitTrapCall e "mdk_oob_at" [idx_raw] (untagInt e a)
      ("1", LTUnit)
    else
      panic ("llvm: emitAbortExtern: " ++ name ++ " takes two arguments")
  _ => panic ("llvm: emitAbortExtern: " ++ name ++ " bad arity")

-- array intrinsics.
-- pure-inline: no C helper; all three reuse loadTag/loadFieldDyn/storeFieldDyn.
-- arrayLength: header word = raw element count; tag it as a Medaka Int.
-- arrayGetUnsafe: array-index path minus bounds-check.
-- arraySetUnsafe: store to element slot; returns Unit.
emitArrIntrinsic : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitArrIntrinsic e env "arrayLength" args = match emitArgs e env args
  [arr] => (tagInt e (loadTag e arr), LTInt)
  _ => panic "llvm: arrayLength takes one argument"
emitArrIntrinsic e env "arrayGetUnsafe" args = match emitArgs e env args
  [i, arr] =>
    let idx_raw = untagInt e i
    (loadFieldDyn e arr idx_raw, LTInt)
  _ => panic "llvm: arrayGetUnsafe takes two arguments"
emitArrIntrinsic e env "arraySetUnsafe" args = match emitArgs e env args
  [i, x, arr] =>
    let idx_raw = untagInt e i
    storeFieldDyn e arr idx_raw x
    ("1", LTUnit)
  _ => panic "llvm: arraySetUnsafe takes three arguments"
emitArrIntrinsic e _ name _ = gapE e ("unsupported array intrinsic " ++ name)

-- char scalar externs.
-- charCode is INTRINSIC: Char and Int share the same tagged word encoding, so
-- charCode is a pure re-type — emit the operand as-is and return LTInt.
-- charToStr delegates to mdk_char_to_str (runtime/medaka_rt.c).
emitCharExtern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitCharExtern e env "charCode" args = match emitArgs e env args
  [a] => (a, LTInt)
  _ => panic "llvm: charCode takes one argument"
emitCharExtern e env name args = emitPlannedNative e env name args

-- Net externs (NET-DESIGN.md): a family apart from `LlvmFile`, so the catalog can
-- give the whole set one wasm refusal.
emitNetExtern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
-- A socket is the descriptor's tagged word (RUNTIME-DESIGN §8), so its number
-- is the same word read as an Int.
emitNetExtern e env "socketFd" args = match emitArgs e env args
  [s] => (s, LTInt)
  _ => panic "llvm: socketFd takes one argument"
emitNetExtern e env "listenSocketFd" args = match emitArgs e env args
  [s] => (s, LTInt)
  _ => panic "llvm: listenSocketFd takes one argument"
emitNetExtern e env name args = emitPlannedNative e env name args

emitVmExtern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitVmExtern e env name args =
  let call arity expected symbol =
    if length args /= arity then
      gapE e ("\{name} takes " ++ expected)
    else
      let operands = emitArgs e env args
      let result = freshReg e
      emit e (rtLine e result "i64" symbol (i64Ops operands))
      (result, LTCon)
  match name
    "vmOpenSession" => call 1 "one argument" "mdk_vm_open_session"
    "vmLoadInput" =>
      e.loadsObjects := True
      call 3 "three arguments" "mdk_vm_load_input"
    "vmRunValue" => call 2 "two arguments" "mdk_vm_run_value"
    "vmReadBinding" => call 2 "two arguments" "mdk_vm_read_binding"
    "vmValueScalar" => call 2 "two arguments" "mdk_vm_value_scalar"
    "vmLoadObject" =>
      e.loadsObjects := True
      call 2 "two arguments" "mdk_vm_load_object"
    "vmPackageInterface" => call 1 "one argument" "mdk_vm_package_interface"
    "vmRunInt" => call 2 "two arguments" "mdk_vm_run_int"
    "vmRunScalar" => call 3 "three arguments" "mdk_vm_run_scalar"
    "vmExecuteReported" =>
      e.loadsObjects := True
      call 7 "seven arguments" "mdk_vm_execute_reported"
    _ => gapE e ("unsupported VM extern " ++ name)

-- Hashable per-type hashers.
-- Each unpacks the native arg the C helper wants (untagged int / codepoint /
-- unboxed double / String cell pointer) and tags the RAW Int result.  hashBool
-- untags the 0/1 bool word.  See runtime/medaka_rt.c mdk_hash_*.
-- Bitwise / shift externs (PURE).  Args are tagged ints — untag each operand,
-- call the C helper on the raw values, retag the result.  shiftRight is LOGICAL
-- (C >> on the untagged non-negative value == OCaml lsr for non-negative);
-- bitNot's retag (shl/or) drops the top bit so it matches OCaml lnot on the
-- 63-bit rep.  See runtime/medaka_rt.c mdk_bit_*/mdk_shift_*.  The `int`-prefixed
-- names (`intBitAnd`, …) are the same primitives under names a module defining its
-- own `bitAnd` can still reach; they emit exactly what the bare name does.
emitBitBin : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitBitBin e env sym args = match emitArgs e env args
  [a, b] =>
    let x = untagInt e a
    let y = untagInt e b
    let r = freshReg e
    emit e (rtLine e r "i64" sym (i64Ops [x, y]))
    (tagInt e r, LTInt)
  _ => panic ("llvm: " ++ sym ++ " takes two arguments")

emitBitExtern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitBitExtern e env name0 args = go name0
  where
    go "bitAnd" = emitBitBin e env "mdk_bit_and" args
    go "bitOr" = emitBitBin e env "mdk_bit_or" args
    go "bitXor" = emitBitBin e env "mdk_bit_xor" args
    go "shiftLeft" = emitBitBin e env "mdk_shift_left" args
    go "shiftRight" = emitBitBin e env "mdk_shift_right" args
    go "intBitAnd" = go "bitAnd"
    go "intBitOr" = go "bitOr"
    go "intBitXor" = go "bitXor"
    go "intShiftLeft" = go "shiftLeft"
    go "intShiftRight" = go "shiftRight"
    go "intBitNot" = go "bitNot"
    go "bitNot" = match emitArgs e env args
      [a] =>
        let x = untagInt e a
        let r = freshReg e
        emit e (rtLine e r "i64" "mdk_bit_not" (i64Ops [x]))
        (tagInt e r, LTInt)
      _ => panic "llvm: bitNot takes one argument"
    go name = gapE e ("unsupported bit extern " ++ name)

-- Fixed-width integer conversions (PURE).  A `U8`/`U16`/`U32` is Int's tagged
-- word, so the ToInt externs are the identity on it, and the Truncate externs keep the low `n`
-- bits of the payload with one `and` on the TAGGED word: the mask shifted over
-- the tag bit, tag bit kept (`(2^n - 1) << 1 | 1`), which is exact for a
-- negative payload too.  An `I32` is the same word held sign-extended:
-- `i32ToInt` is the identity and `i32Truncate` the low 32 bits sign-extended.
emitFixedWidthTruncate : Emit ->
  OrdMap (String, LTy) ->
  Int ->
  List CExpr ->
  (String, LTy)
emitFixedWidthTruncate e env mask args = match emitArgs e env args
  [a] =>
    let r = freshReg e
    let taggedMask = intToString (mask * 2 + 1)
    emit e "  \{r} = and i64 \{a}, \{taggedMask}"
    (r, LTInt)
  _ => panic "llvm: a fixed-width truncation takes one argument"

emitFixedWidthExtern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitFixedWidthExtern e env "u8Truncate" args =
  emitFixedWidthTruncate e env 255 args
emitFixedWidthExtern e env "u16Truncate" args =
  emitFixedWidthTruncate e env 65535 args
emitFixedWidthExtern e env "u32Truncate" [a] =
  (tagU32 e (u32TruncateRaw e env a), LTInt)
emitFixedWidthExtern e env "u32Truncate" args =
  emitFixedWidthTruncate e env 4294967295 args
emitFixedWidthExtern e env "i32Truncate" [a] =
  (tagI32 e (u32TruncateRaw e env a), LTInt)
emitFixedWidthExtern e env "u8ToInt" args = emitFixedWidthToInt e env args
emitFixedWidthExtern e env "u16ToInt" args = emitFixedWidthToInt e env args
emitFixedWidthExtern e env "u32ToInt" args = emitFixedWidthToInt e env args
emitFixedWidthExtern e env "i32ToInt" args = emitFixedWidthToInt e env args
emitFixedWidthExtern e _ name args =
  gapE
    e
    "no fixed-width lowering of \{name} at \{intToString (listLen args)} arguments"

emitFixedWidthToInt : Emit ->
  OrdMap (String, LTy) ->
  List CExpr ->
  (String, LTy)
emitFixedWidthToInt e env args = match emitArgs e env args
  [a] => (a, LTInt)
  _ => panic "llvm: a fixed-width widening takes one argument"

-- The `U64` kernels (PURE), all inline IR on the unboxed payload.  They are the
-- only doors between a U64 cell and an Int word: `u64Truncate` sign-extends the
-- 63-bit Int to 64 bits (the ashr untag is exactly that), and
-- `u64TruncateToInt` retags the low 63 bits (`shl` drops bit 63).  The shifts take
-- an Int amount and give 0 for any amount outside `0 .. 63`, by a select rather
-- than a branch; the amount is masked first, so the `shl`/`lshr` itself never sees
-- an out-of-range count.
-- Each backend records the kernels it implements in its own column of the
-- extern catalog (`LlvmU64` here; wasm lists a `UseU64` demand in `wasmUseRows`).
-- `i64FromBits` and `i64ToBits` keep the payload and change only the header, so
-- they are kernels of this family too: on payloads they are the identity.
emitU64Extern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitU64Extern e env "u64TruncateToInt" [a] =
  (tagInt e (emitU64Raw e env a), LTInt)
emitU64Extern _ _ "u64TruncateToInt" _ =
  panic "llvm: u64TruncateToInt takes one argument"
emitU64Extern e env "i64FromBits" args =
  (boxI64 e (emitU64Kernel e env "i64FromBits" args), LTI64)
emitU64Extern e env name args =
  (boxU64 e (emitU64Kernel e env name args), LTU64)

-- The raw 64-bit payload of a `U64`- or `I64`-valued expression.  Nested U64 and
-- I64 arithmetic and the kernels below compute on payloads and are boxed once, by
-- the outermost node that needs a cell: every intermediate cell would be a heap
-- allocation, and the allocator was most of a boxed-U64 fold's cost
-- (docs/design/INTEGER-TYPES-DESIGN.md §6.2).  A payload does not say which of
-- the two it is: each arithmetic node reads its own stamp, and whoever boxes the
-- result knows its type.  Anything else is emitted as usual and unboxed; a
-- literal is a static cell, so that is a load.
emitU64Raw : Emit -> OrdMap (String, LTy) -> CExpr -> String
emitU64Raw e env (CBinPrim op l r tag site)
  | isBoxed64Head tag && isArithOp op =
    emitU64RawArith e env (isI64Head tag) op l r site
  | otherwise = unboxU64 e (fst (emitExpr e env (CBinPrim op l r tag site)))
emitU64Raw e env (CVar x a) = match omLookup x env
  Some (reg, LTU64U) => reg
  _ => emitU64RawApp e env (CVar x a) (CVar x a, [])
emitU64Raw e env (CIf c t f) = emitRawIf e env RawU64 c t f
emitU64Raw e env (CBlock stmts) = emitRawBlock e env RawU64 stmts
emitU64Raw e env (CLet False (PVar x a bid) e1 e2) = match e1
  CLam _ _ =>
    unboxU64 e (fst (emitExpr e env (CLet False (PVar x a bid) e1 e2)))
  _ => emitU64Raw e (bindLetRaw e env x bid e1 e2) e2
emitU64Raw e env ex = emitU64RawApp e env ex (flattenApp ex [])

-- a saturated call of a kernel is computed on payloads; anything else is boxed
-- by its own emission and unboxed here.
emitU64RawApp : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  (CExpr, List CExpr) ->
  String
emitU64RawApp e env ex (CVar f _, args)
  | isW64RawKernel (runtimeName e f) (lengthS args) && not (isLocal env f) =
    emitU64Kernel e env (runtimeName e f) args
  | isLocal env f = unboxU64 e (fst (emitExpr e env ex))
  | otherwise = match rawWorkerReturning e f (lengthS args) RawU64
    Some (sym, w) => emitRawWorkerCall e NoTailCall env sym w args
    None => unboxU64 e (fst (emitExpr e env ex))
emitU64RawApp e env ex _ = unboxU64 e (fst (emitExpr e env ex))

-- A call of a raw worker: each argument as its position's kind (a payload, an
-- `i32`, a `double` alone or beside its box, or a word), evaluated left to right.
-- Returns the result register, of the worker's result kind.
emitRawWorkerCall : Emit ->
  CallModifier ->
  OrdMap (String, LTy) ->
  String ->
  RawWorker ->
  List CExpr ->
  String
emitRawWorkerCall e modifier env sym (RawWorker _ ks r) args =
  let ops = emitRawArgs e env False ks args
  let res = freshReg e
  let call = directCallWith e modifier (Generated sym) (rawKindTy r) ops
  emit e "  \{res} = \{call}"
  res

-- [last] says that nothing after the call reads a local: a Float local that keeps
-- its box then hands on what the slot holds once every argument is evaluated,
-- box or none.  One that two positions take is boxed first, or each would box it.
emitRawArgs : Emit ->
  OrdMap (String, LTy) ->
  Bool ->
  List RawKind ->
  List CExpr ->
  List (String, String)
emitRawArgs e env last kinds0 args0 = map ((ty, op) => if ty == "slot" then ("i64", loadBoxSlot e op) else (ty, op)) (go kinds0 args0)
  where
    handed = if last then boxesHandedOn env kinds0 args0 else []
    once x = lengthS (filterList (== x) handed) == 1
    go (RawF64B :: ks) ((CVar x _) :: rest)
      | once x =
        let reg = option "" fst (omLookup x env)
        ("double", reg) :: ("slot", reg) :: go ks rest
    go (RawF64B :: ks) (a :: rest) =
      let (d, w) = emitFloatPair e env a
      ("double", d) :: ("i64", w) :: go ks rest
    go (k :: ks) (a :: rest) =
      let op = emitRawAs e env k a
      (rawKindTy k, op) :: go ks rest
    go _ _ = []

-- `ex` as a value of kind `k` when it is an `if`, a block, a `let` or a `match`:
-- the expression that gives it its value is computed as that kind, so no arm boxes
-- or retags.
emitRawFlow : Emit -> OrdMap (String, LTy) -> RawKind -> CExpr -> Option String
emitRawFlow e env k (CIf c t f) = Some (emitRawIf e env k c t f)
emitRawFlow e env k (CBlock stmts) = Some (emitRawBlock e env k stmts)
emitRawFlow e env k (CDecision scrut arms tree) =
  Some (fst (emitDecisionAs e env k scrut arms tree))
emitRawFlow _ _ _ (CLet _ _ (CLam _ _) _) = None
emitRawFlow e env k (CLet False (PVar x _ bid) e1 e2) =
  Some (emitRawAs e (bindLetRaw e env x bid e1 e2) k e2)
emitRawFlow _ _ _ _ = None

-- A U64- or U32-valued `if` or block on raw values: each arm stores its raw
-- value in the slot, so neither boxes or retags (emitIf's slot holds words).
emitRawIf : Emit ->
  OrdMap (String, LTy) ->
  RawKind ->
  CExpr ->
  CExpr ->
  CExpr ->
  String
emitRawIf e env k c t f =
  let ty = rawKindTy k
  let (cv, _) = emitExpr e env c
  let ci = untagInt e cv
  let cb = freshReg e
  emit e "  \{cb} = icmp ne i64 \{ci}, 0"
  let n = intToString (freshLocal e)
  let thenL = "then" ++ n
  let elseL = "else" ++ n
  let endL = "end" ++ n
  let slot = freshReg e
  emit e "  \{slot} = alloca \{ty}"
  emit e "  br i1 \{cb}, label %\{thenL}, label %\{elseL}"
  emit e (thenL ++ ":")
  let tv = emitRawAs e env k t
  emit e "  store \{ty} \{tv}, ptr \{slot}"
  emit e ("  br label %" ++ endL)
  emit e (elseL ++ ":")
  let fv = emitRawAs e env k f
  emit e "  store \{ty} \{fv}, ptr \{slot}"
  emit e ("  br label %" ++ endL)
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load \{ty}, ptr \{slot}"
  r

emitRawBlock : Emit -> OrdMap (String, LTy) -> RawKind -> List CStmt -> String
emitRawBlock e env0 k xs0 = go env0 xs0
  where
    go env [CSExpr ex] = emitRawAs e env k ex
    go env (s :: rest) = match rest
      [] => rawOfWord e k (fst (emitBlockLast e env s))
      _ => go (emitBlockLead e env s rest) rest
    go _ [] = rawOfWord e k (fst (gapE e "empty block"))

-- `a` as a value of kind `k`.
emitRawAs : Emit -> OrdMap (String, LTy) -> RawKind -> CExpr -> String
emitRawAs e env RawU64 a = emitU64Raw e env a
emitRawAs e env RawU32 a = emitU32Raw e env a
emitRawAs e env RawI32 a = emitU32Raw e env a
emitRawAs e env RawF64 a = emitFloatD e env a
emitRawAs e env RawF64B a = match emitRawFlow e env RawF64B a
  Some r => r
  None => packFloat e (emitFloatPair e env a)
emitRawAs e env RawWord a = fst (emitExpr e env a)

-- The word result of a saturated call of a raw worker, for an ordinary (word)
-- context: a raw `U64` result is boxed and a raw `U32` retagged, once, here.
emitRawWorkerCallW : Emit ->
  OrdMap (String, LTy) ->
  String ->
  RawWorker ->
  List CExpr ->
  LTy ->
  (String, LTy)
emitRawWorkerCallW e env sym w args resTy =
  let modifier =
    if sameRawKind (rawWorkerRet w) RawWord then
      !e.nativeCallModifier
    else
      NoTailCall
  let r = emitRawWorkerCall e modifier env sym w args
  let ret = rawWorkerRet w
  let ty = match ret
    RawU64 => LTU64
    RawU32 | RawI32 => LTInt
    RawF64 | RawF64B => LTFloat
    RawWord => resTy
  (wordOfRaw e ret r, ty)

-- The `i32` of a U32- or I32-valued expression.
emitU32Raw : Emit -> OrdMap (String, LTy) -> CExpr -> String
emitU32Raw _ _ (CLit (LInt n)) = u32Const n
emitU32Raw e env (CBinPrim op l r tag site)
  | isW32Head tag && isArithOp op =
    emitU32RawArith e env (isI32Head tag) op l r site
  | otherwise = untagU32 e (fst (emitExpr e env (CBinPrim op l r tag site)))
emitU32Raw e env (CVar x a) = match omLookup x env
  Some (reg, LTU32U) => reg
  Some (reg, LTI32U) => reg
  _ => untagU32 e (fst (emitExpr e env (CVar x a)))
emitU32Raw e env (CIf c t f) = emitRawIf e env RawU32 c t f
emitU32Raw e env (CBlock stmts) = emitRawBlock e env RawU32 stmts
emitU32Raw e env (CLet False (PVar x a bid) e1 e2) = match e1
  CLam _ _ =>
    untagU32 e (fst (emitExpr e env (CLet False (PVar x a bid) e1 e2)))
  _ => emitU32Raw e (bindLetRaw e env x bid e1 e2) e2
emitU32Raw e env ex = match flattenApp ex []
  (CVar f _, [a]) if isTruncate32 (runtimeName e f) && not (isLocal env f) =>
    u32TruncateRaw e env a
  (CVar f _, args) =>
    if isLocal env f then
      untagU32 e (fst (emitExpr e env ex))
    else match rawWorkerReturning32 e f (lengthS args)
      Some (sym, w) => emitRawWorkerCall e NoTailCall env sym w args
      None => untagU32 e (fst (emitExpr e env ex))
  _ => untagU32 e (fst (emitExpr e env ex))

-- Bind a `let` for the rest of its scope, keeping a statically Float, U64, U32
-- or I32 value in its raw register.
-- `scope` is what the binding is visible in.  Another local's name is an alias
-- and shares that local's register, raw or not.  A U64 is kept as a payload
-- unless it would be boxed more than once in `scope` (`u64Escapes`), where one
-- box at the binding is cheaper.
bindLetRaw : Emit ->
  OrdMap (String, LTy) ->
  String ->
  BinderId ->
  CExpr ->
  CExpr ->
  OrdMap (String, LTy)
bindLetRaw e env x bid (CVar y a) _ = match omLookup y env
  Some entry => omInsert x (stampWord e bid entry) env
  None => omInsert x (stampWord e bid (emitExpr e env (CVar y a))) env
bindLetRaw e env x bid ex scope =
  if isFloatLit ex then
    omInsert x (emitExpr e env ex) env
  else if mayBeFloat e bid && floatComputes e env ex then
    omInsert x (bindFloat e env x ex scope) env
  else if staticIsU64 e env ex && u64Escapes e x False scope <= 1 then
    omInsert x (emitU64Raw e env ex, LTU64U) env
  else
    let k = static32Kind e env ex
    if isRaw32 k then
      omInsert x (emitU32Raw e env ex, w32LocalLTy k) env
    else
      omInsert x (stampWord e bid (emitExpr e env ex)) env

-- The Float `ex` in a `double` for the rest of its scope.  Read as a word at most
-- once a run, it is boxed there; read so more often, or boxed already, it keeps
-- its box in a slot (LTFloatS), so that no run boxes it twice.
bindFloat : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  (String, LTy)
bindFloat e env x ex scope =
  let reads = floatReads (argDoubles e env) floatLetBudget x scope
  if reads.asWord == 0 then
    (emitFloatD e env ex, LTFloatU)
  else
    let (d, w) = emitFloatPair e env ex
    if w == "0" && reads.asWord == 1 then
      (d, LTFloatU)
    else
      let reg = if startsWith "%" d then d else copyDouble e d
      (reg, openBoxSlot e reg w)

-- `+`, `-` and `*` are the `i32` instructions, which wrap modulo 2^32; `/` and
-- `%` are udiv/urem for a U32 and sdiv/srem for an I32 (`signed`), behind
-- Int's zero-divisor abort.
emitU32RawArith : Emit ->
  OrdMap (String, LTy) ->
  Bool ->
  String ->
  CExpr ->
  CExpr ->
  Loc ->
  String
emitU32RawArith e env signed op l r site =
  let a = emitU32Raw e env l
  let b = emitU32Raw e env r
  if op == "/" || op == "%" then
    let wide = freshReg e
    emit e "  \{wide} = zext i32 \{b} to i64"
    emitDivZeroGuard e op wide site
    emitDivRem e signed "i32" op a b
  else
    let res = freshReg e
    emit e "  \{res} = \{u64Op op} i32 \{a}, \{b}"
    res

-- A comparison typecheck stamped `U32`: the unsigned predicate on the `i32`s.
emitU32Cmp : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitU32Cmp e env op l r =
  let a = emitU32Raw e env l
  let b = emitU32Raw e env r
  let c = freshReg e
  emit e "  \{c} = icmp \{u64Pred op} i32 \{a}, \{b}"
  boolFromI1 e c

-- `u32Truncate x` or `i32Truncate x`, the low 32 bits of an Int: the Int is
-- computed untagged (`intRaw`), so a bit operation over `u32ToInt` operands
-- becomes the `i64` operation on zero-extended `i32`s, which LLVM narrows back
-- to `i32`.
u32TruncateRaw : Emit -> OrdMap (String, LTy) -> CExpr -> String
u32TruncateRaw e env x =
  let i = intRaw e env x
  let t = freshReg e
  emit e "  \{t} = trunc i64 \{i} to i32"
  t

-- The untagged `i64` of an Int-valued expression, looking through `u32ToInt`
-- of a U32, `i32ToInt` of an I32 and the `int` bit primitives' and/or/xor/not,
-- which have no overflow and no domain check.  Anything else is emitted as usual
-- and untagged.
intRaw : Emit -> OrdMap (String, LTy) -> CExpr -> String
intRaw e env x0 = go x0
  where
    go x = match flattenApp x []
      (CVar f _, args) =>
        if isLocal env f then
          untagInt e (fst (emitExpr e env x))
        else match (intRawBitOp (runtimeName e f), args)
          (Some instr, [a, b]) =>
            let p = go a
            let q = go b
            let r = freshReg e
            emit e "  \{r} = \{instr} i64 \{p}, \{q}"
            r
          _ => match (runtimeName e f, args)
            ("u32ToInt", [a]) =>
              let v = emitU32Raw e env a
              let z = freshReg e
              emit e "  \{z} = zext i32 \{v} to i64"
              z
            ("i32ToInt", [a]) =>
              let v = emitU32Raw e env a
              let z = freshReg e
              emit e "  \{z} = sext i32 \{v} to i64"
              z
            ("intBitNot", [a]) =>
              let p = go a
              let r = freshReg e
              emit e "  \{r} = xor i64 \{p}, -1"
              r
            _ => untagInt e (fst (emitExpr e env x))
      _ => untagInt e (fst (emitExpr e env x))

-- A U64 or I64 (`signed`) arithmetic operator on its operands' payloads: `+`,
-- `-` and `*` are the 64-bit instructions, which wrap modulo 2^64; `/` and `%` are
-- udiv/urem or sdiv/srem (`emitDivRem`) behind Int's zero-divisor abort.
emitU64RawArith : Emit ->
  OrdMap (String, LTy) ->
  Bool ->
  String ->
  CExpr ->
  CExpr ->
  Loc ->
  String
emitU64RawArith e env signed op l r site =
  let a = emitU64Raw e env l
  let b = emitU64Raw e env r
  emitW64Op e signed op a b site

-- The kernels on payloads: `u64Truncate` sign-extends the untagged Int, the
-- bitwise kernels are one instruction, the shifts give 0 outside `0 .. 63` by a
-- select, `u64MulHigh` is the top half of the 128-bit product, and the two
-- retypings between `U64` and `I64` are the identity.
emitU64Kernel : Emit -> OrdMap (String, LTy) -> String -> List CExpr -> String
emitU64Kernel e env "u64Truncate" [a] = untagInt e (fst (emitExpr e env a))
emitU64Kernel e env "i64FromBits" [a] = emitU64Raw e env a
emitU64Kernel e env "i64ToBits" [a] = emitU64Raw e env a
emitU64Kernel e env "u64BitAnd" [a, b] = emitU64Bin e env "and" a b
emitU64Kernel e env "u64BitOr" [a, b] = emitU64Bin e env "or" a b
emitU64Kernel e env "u64BitXor" [a, b] = emitU64Bin e env "xor" a b
emitU64Kernel e env "u64ShiftLeft" [a, k] = emitU64Shift e env "shl" a k
emitU64Kernel e env "u64ShiftRight" [a, k] = emitU64Shift e env "lshr" a k
emitU64Kernel e env "u64MulHigh" [a, b] =
  let x = emitU64Raw e env a
  let y = emitU64Raw e env b
  let wa = freshReg e
  emit e "  \{wa} = zext i64 \{x} to i128"
  let wb = freshReg e
  emit e "  \{wb} = zext i64 \{y} to i128"
  let p = freshReg e
  emit e "  \{p} = mul i128 \{wa}, \{wb}"
  let h = freshReg e
  emit e "  \{h} = lshr i128 \{p}, 64"
  let r = freshReg e
  emit e "  \{r} = trunc i128 \{h} to i64"
  r
emitU64Kernel _ _ name _ =
  panic ("llvm: U64 kernel " ++ name ++ " applied to the wrong arguments")

-- a bitwise U64 kernel: one instruction on the two payloads.
emitU64Bin : Emit -> OrdMap (String, LTy) -> String -> CExpr -> CExpr -> String
emitU64Bin e env instr a b =
  let x = emitU64Raw e env a
  let y = emitU64Raw e env b
  let r = freshReg e
  emit e "  \{r} = \{instr} i64 \{x}, \{y}"
  r

-- a logical U64 shift by a tagged Int amount; 0 outside `0 .. 63`.
emitU64Shift : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  String
emitU64Shift e env instr a k =
  let x = emitU64Raw e env a
  let n = untagInt e (fst (emitExpr e env k))
  let inRange = freshReg e
  emit e "  \{inRange} = icmp ult i64 \{n}, 64"
  let masked = freshReg e
  emit e "  \{masked} = and i64 \{n}, 63"
  let shifted = freshReg e
  emit e "  \{shifted} = \{instr} i64 \{x}, \{masked}"
  let r = freshReg e
  emit e "  \{r} = select i1 \{inRange}, i64 \{shifted}, i64 0"
  r

-- The emitter of each runtime extern family (`backend.extern_catalog`).
-- `isAnyExtern` reads the same catalog, so the two agree about what an extern is.
type ExternEmitter = Emit -> OrdMap (String, LTy) -> String -> List CExpr -> (String, LTy)

-- The emitter for a family a saturated call dispatches through.  `LlvmRefCell`,
-- `LlvmConstant` and `LlvmFallthrough` have none: `emitApp`, `emitVar` and
-- `isFallthroughSentinel` match those names at their own sites.
externEmitter : Loc -> LlvmFamily -> Option ExternEmitter
externEmitter _ LlvmStr = Some emitStrExtern
externEmitter _ LlvmNum = Some emitNumExtern
externEmitter loc LlvmAbort = Some (emitAbortExtern loc)
externEmitter _ LlvmArrIntrinsic = Some emitArrIntrinsic
externEmitter _ LlvmChar = Some emitCharExtern
externEmitter _ LlvmNet = Some emitNetExtern
externEmitter _ LlvmBit = Some emitBitExtern
externEmitter _ LlvmFixedWidth = Some emitFixedWidthExtern
externEmitter _ LlvmU64 = Some emitU64Extern
externEmitter _ LlvmVm = Some emitVmExtern
externEmitter _ LlvmArrayMakeWith =
  Some (e env _ args => emitArrayMakeWith e env args)
externEmitter _ (LlvmIo | LlvmArrLeaf | LlvmByteBlock | LlvmStrChar | LlvmUnicode | LlvmAdt | LlvmEnv | LlvmFile | LlvmRng | LlvmHash | LlvmDebugLit | LlvmPerf) =
  Some emitPlannedNative
externEmitter _ (LlvmRefCell | LlvmConstant | LlvmFallthrough) = None

-- SATURATED extern application: route a known extern + its (non-empty) argument
-- list to the right family emitter.  Factored out of emitApp's CVar-head ladder
-- so that the VALUE-position eta-wrap (emitExternEtaClosure) can REPLAY the exact
-- applied-form codegen on synthetic `%argK` operands — value/applied byte-
-- consistency by construction, no parallel codegen to drift.  Both callers
-- guard `isAnyExtern fname`, which holds only for a family `externEmitter`
-- maps, so the two panics are invariant checks: a runtime extern llvm does not
-- lower is refused before emission (`core_validate.validateExterns`).  Caller
-- guards `hasArgs args`.
emitExternApplied : Loc ->
  Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitExternApplied loc e env symbol args =
  let fname = runtimeName e symbol
  let site = siteImm e loc
  if fname == "stringSliceBytes" && site /= "0" then
    let r = freshReg e
    let ops = emitArgs e env args ++ [siteOperand e site]
    emit e (rtLine e r "i64" "mdk_string_slice_bytes_at" (i64Ops ops))
    (r, LTStr)
  else match llvmFamily fname
    Some f => match externEmitter loc f
      Some fn => fn e env fname args
      None => panic (notAnExternFamily fname)
    None => panic (notAnExternFamily fname)

-- SATURATED foreign call.  Arguments emit left-to-right exactly as every other
-- call shape does, then each is marshalled per its DECLARED type head — never per
-- the inferred `LTy`, because the declared signature IS the ABI contract and the
-- emitter's structural type guess is not.
emitFfiCall : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitFfiCall e env fname args = match ffiSigOf e fname
  None => gapE e ("not a user-declared extern: " ++ fname)
  Some (ptys, rty) =>
    let argOps = emitArgs e env args
    if lengthS argOps /= lengthS ptys then
      -- Partial / over-application of a foreign symbol.  A C symbol has no arity
      -- cell to curry through, so this is LOUD rather than silently mis-called.
      gapE
        e
        "foreign call '\{fname}' applied to \{intToString (lengthS argOps)} argument(s) but declared with \{intToString (lengthS ptys)} — partial application of an FFI extern is not supported"
    else
      -- Marshal, call, THEN copy back (§2.4, #2164), then hand the result on.
      -- The order is the whole point: a copy-back emitted before the call would
      -- restore the pre-call words over whatever C wrote.
      let (cargs, abufs) = ffiMarshalOut e [] ptys argOps
      let r = ffiEmitCall e (ffiSymOf e fname) rty cargs
      ffiArrayCopyBack e abufs
      r

emitBin : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  String ->
  Loc ->
  (String, LTy)
emitBin e env op l r tag site
  | isCmpOp op = emitCmp e env op l r tag
  | isArithOp op = emitArith e env op l r tag site
  | op == "::" =
    let (lv, _) = emitExpr e env l
    let (rv, _) = emitExpr e env r
    emitCtorAlloc e "Cons" [lv, rv]
  | op == "++" = emitConcatChain e env (flattenConcat l [r])
  | otherwise = gapE e ("unsupported binary operator '" ++ op ++ "'")

-- `a ++ b ++ ...` (>= 2 operands, left to right).  The head's static LTy decides
-- the lowering, and it is known only after the head is emitted, so the head is
-- emitted first.  A String head with >= 3 operands becomes ONE
-- @mdk_string_append_n over all operands (one allocation, one blit each).  Every
-- other shape is the left fold of the 2-operand lowering below, which emits the
-- same instructions in the same order as the old nested emitBin recursion did.
emitConcatChain : Emit -> OrdMap (String, LTy) -> List CExpr -> (String, LTy)
emitConcatChain e env (first :: rest) =
  let (v0, t0) = emitExpr e env first
  match t0
    LTStr =>
      if lengthS rest >= 2 then
        emitStrConcatN e env v0 rest
      else
        concatFoldEmit e env v0 LTStr rest
    _ => concatFoldEmit e env v0 t0 rest
emitConcatChain e _ [] = gapE e "empty '++' operand chain"

-- fold the remaining operands onto the accumulated value `v` of static kind `t`:
-- one binary append per operand, the kind chosen as the old 2-operand `++` did.
concatFoldEmit : Emit ->
  OrdMap (String, LTy) ->
  String ->
  LTy ->
  List CExpr ->
  (String, LTy)
concatFoldEmit e env reg0 ty0 xs0 = go reg0 ty0 xs0
  where
    go v t [] = (v, t)
    go v t (x :: xs) =
      let (rv, _) = emitExpr e env x
      let r2 = freshReg e
      match t
        LTStr =>
          emit e (rtLine e r2 "i64" "mdk_string_append" (i64Ops [v, rv]))
          go r2 LTStr xs
        LTCon =>
          emit e (rtLine e r2 "i64" "mdk_list_append" (i64Ops [v, rv]))
          go r2 LTCon xs
        _ =>
          emit e (rtLine e r2 "i64" "mdk_append" (i64Ops [v, rv]))
          go r2 LTUnknown xs

-- the N-ary String chain: operands emitted in order (the head already is `v0`),
-- their words stored in an argv alloca, then one runtime call.  Same shape as
-- emitApplyRuntime.
emitStrConcatN : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitStrConcatN e env v0 rest =
  let ops = v0 :: emitOperandWords e env rest
  let n = lengthS ops
  let arr = freshReg e
  emit e "  \{arr} = alloca i64, i64 \{intToString n}"
  storeArgv e arr ops 0
  let r = freshReg e
  emit
    e
    (rtLine e r "i64" "mdk_string_append_n" [
      ("i64", intToString n),
      ("ptr", arr),
    ])
  (r, LTStr)

-- emit each expression strictly left to right, returning the operand words.
emitOperandWords : Emit -> OrdMap (String, LTy) -> List CExpr -> List String
emitOperandWords e env exprs = go exprs
  where
    go [] = []
    go (x :: xs) =
      let (v, _) = emitExpr e env x
      v :: go xs

-- Emit `ex` as an unboxed double register (no heap box).  Float arithmetic and
-- negation compute on doubles, an `if`, a block, a `let` and a `match` hand the
-- context on to the arms that give their value, and a call that returns a double
-- is used as it is; any other leaf is emitted to a word and unboxed once.  Only
-- called in statically-Float context.
emitFloatD : Emit -> OrdMap (String, LTy) -> CExpr -> String
emitFloatD e env ex0 = go ex0
  where
    go (CLit (LFloat f)) = ensureFloatDot (floatToString f)
    go (ex@(CBinPrim op l r _ _)) =
      if isArithOp op then match constNanFold op l r
        -- #672: a compile-time-constant NaN → the host's exact NaN bits (a valid
        -- `double` operand), so clang keeps −NaN instead of re-folding to +NaN.
        Some hexC => hexC
        None =>
          let ld = go l
          let rd = go r
          let ldf = fenceFloatOperand e l r ld
          let res = freshReg e
          emit e "  \{res} = \{floatOp op} double \{ldf}, \{rd}"
          res
      else
        unboxFloat e (fst (emitExpr e env ex))
    go (CUnOp "-" x _ _) =
      let d = go x
      let r = freshReg e
      emit e "  \{r} = fneg double \{d}"
      r
    go ex = match emitRawFlow e env RawF64 ex
      Some r => r
      None => match emitFloatCall e env ex
        Some (d, _) => d
        None => match floatVarReg env ex
          Some reg => reg
          None => unboxFloat e (fst (emitExpr e env ex))

-- `ex` as a double and the word of its box, "0" when it has none yet.  A local
-- whose box is kept (LTFloatS) is boxed here if it was not: what the pair is
-- handed to could box it too, and the local still read as a word later.
emitFloatPair : Emit -> OrdMap (String, LTy) -> CExpr -> (String, String)
emitFloatPair e env ex = match ex
  CLit (LFloat f) =>
    (ensureFloatDot (floatToString f), fst (emitLit e (LFloat f)))
  CVar x _ => match omLookup x env
    Some (reg, LTFloatU) => (reg, "0")
    Some (reg, LTFloatS) => (reg, fst (lookupVarG e env x))
    _ => boxedPair ()
  CBinPrim op _ _ _ _ if isArithOp op => (emitFloatD e env ex, "0")
  CUnOp "-" _ _ _ => (emitFloatD e env ex, "0")
  _ => match emitRawFlow e env RawF64B ex
    Some r => unpackFloat e r
    None => match emitFloatCall e env ex
      Some pair => pair
      None => boxedPair ()
  where
    boxedPair () =
      let (w, _) = emitExpr e env ex
      (unboxFloat e w, w)

-- A call whose result is a double before it is a word, as `emitFloatPair`: the
-- conversion `intToFloat`, a math function of the C runtime, a function whose
-- worker returns one.
emitFloatCall : Emit -> OrdMap (String, LTy) -> CExpr -> Option (String, String)
emitFloatCall e env ex = match floatCallOf e env ex
  None => None
  Some (FromInt a) =>
    let i = untagInt e (fst (emitExpr e env a))
    let r = freshReg e
    emit e "  \{r} = sitofp i64 \{i} to double"
    Some (r, "0")
  Some (FromNative plan args) =>
    let ops = plannedOperands e env plan.arguments args
    let r = freshReg e
    emit e (rtLine e r "double" plan.symbol ops)
    Some (r, "0")
  Some (FromWorker sym w args) =>
    let call = emitRawWorkerCall e NoTailCall env sym w args
    Some (unpackFloat e call)

-- [site] is the node's trap site, the location an overflow or zero-divisor abort
-- prints.
emitArith : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  String ->
  Loc ->
  (String, LTy)
emitArith e env op l r tag site =
  if isBoxed64Head tag then
    emitU64Arith e env (isI64Head tag) op l r site
  else if isW32Head tag then
    let k = rawKindOfHead tag
    (tagW32 e k (emitU32RawArith e env (isI32Head tag) op l r site), LTInt)
  else match fixedWidthMask tag
    Some mask => emitFixedWidthArith e env op l r mask site
    None => emitArithUnsized e env op l r tag site

-- An arithmetic node typecheck stamped `U64` or `I64` (`signed`): both operands
-- are boxed cells, so the stamp is tested before every Float or Int route (a
-- payload read as a double or untagged as an Int is silently wrong).  `+`, `-`
-- and `*` are the 64-bit instructions, which wrap modulo 2^64; `/` and `%` are
-- unsigned or signed behind Int's zero-divisor abort.
emitU64Arith : Emit ->
  OrdMap (String, LTy) ->
  Bool ->
  String ->
  CExpr ->
  CExpr ->
  Loc ->
  (String, LTy)
emitU64Arith e env signed op l r site =
  (boxW64 e signed (emitU64RawArith e env signed op l r site), w64LTy signed)

-- An arithmetic node typecheck stamped with a fixed-width head: both operands are
-- tagged Int words, so the operand LTys (which may read `LTNum` for a param of a
-- polymorphic-looking body) are not consulted.  `+`, `-` and `*` run the Int
-- instruction and keep the low `n` bits (`and` with `2^n - 1`) before retagging;
-- the 64-bit `mul` wraps modulo 2^64, whose low 32 bits are the true product's.
-- `/` and `%` of two non-negative in-range values are already in range, so they
-- keep Int's lowering, zero-divisor abort included.
emitFixedWidthArith : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  Int ->
  Loc ->
  (String, LTy)
emitFixedWidthArith e env op l r mask site =
  let (lv, _) = emitExpr e env l
  let (rv, _) = emitExpr e env r
  let li = untagInt e lv
  let ri = untagInt e rv
  if op == "/" || op == "%" then
    emitIntDivZeroChecked e op li ri site
  else
    let res = freshReg e
    emit e "  \{res} = \{intOp op} i64 \{li}, \{ri}"
    let masked = freshReg e
    emit e "  \{masked} = and i64 \{res}, \{intToString mask}"
    (tagInt e masked, LTInt)

emitArithUnsized : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  String ->
  Loc ->
  (String, LTy)
emitArithUnsized e env op l r tag site =
  if scalarTagIsFloat tag
    || computesAsDouble env l
    || computesAsDouble env r
    || isFloatFieldAccess e l
    || isFloatFieldAccess e r then
    emitFloatArith e env op l r
  else if tag == "Int" then
    let (lv, _) = emitExpr e env l
    let (rv, _) = emitExpr e env r
    emitIntArithChecked e op lv rv site
  else
    emitArithW e env op l r site

-- fused statically-Float arithmetic: both operands as unboxed doubles, one float
-- op, box ONCE (replaces N intermediate boxes with 1).
emitFloatArith : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitFloatArith e env op l r = match constNanFold op l r
  -- #672: box the host's exact NaN bits so clang keeps −NaN (matches runtime/eval on
  -- this box) rather than folding `fdiv 0.0,0.0` to its canonical +NaN.
  Some hexC => (boxFloat e hexC, LTFloat)
  None =>
    let ld = emitFloatD e env l
    let rd = emitFloatD e env r
    let ldf = fenceFloatOperand e l r ld
    let res = freshReg e
    emit e "  \{res} = \{floatOp op} double \{ldf}, \{rd}"
    (boxFloat e res, LTFloat)

-- the boxing fallback path (left operand not statically float): unchanged from the
-- original emitArith.  Still reached for float values the static check misses (e.g.
-- a float-returning CALL on the left) — its LTFloat branch boxes as before.
emitArithW : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  Loc ->
  (String, LTy)
emitArithW e env op l r site =
  let (lv, lty) = emitExpr e env l
  let (rv, rty) = emitExpr e env r
  match lty
    -- An operand the emitter knows is a U64 or I64 cell, on a node that reached
    -- here without the stamp: its payload, never an Int untag.
    LTU64 => emitU64ArithW e False op lv rv site
    LTI64 => emitU64ArithW e True op lv rv site
    LTFloat =>
      let ld = unboxFloat e lv
      let rd = unboxFloat e rv
      let ldf = fenceFloatOperand e l r ld
      let res = freshReg e
      emit e "  \{res} = \{floatOp op} double \{ldf}, \{rd}"
      (boxFloat e res, LTFloat)
    LTNum =>
      let res = freshReg e
      emit e (rtLine e res "i64" (numOp op) (i64Ops [lv, rv]))
      (res, LTNum)
    _ => match rty
      LTU64 => emitU64ArithW e False op lv rv site
      LTI64 => emitU64ArithW e True op lv rv site
      LTFloat =>
        let ld = unboxFloat e lv
        let rd = unboxFloat e rv
        let ldf = fenceFloatOperand e l r ld
        let res = freshReg e
        emit e "  \{res} = \{floatOp op} double \{ldf}, \{rd}"
        (boxFloat e res, LTFloat)
      LTNum =>
        let res = freshReg e
        emit e (rtLine e res "i64" (numOp op) (i64Ops [lv, rv]))
        (res, LTNum)
      _ => emitIntArithChecked e op lv rv site

-- comparison always yields a Bool word; dispatch the compare on operand type.
emitCmp : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  String ->
  (String, LTy)
emitCmp e env op l r tag =
  if isBoxed64Head tag then
    emitU64Cmp e env (isI64Head tag) op l r
  else if tag == "U32" then
    emitU32Cmp e env op l r
  else if scalarTagIsInt tag then
    emitIntCmp e env op l r
  else if tag == "String" then
    emitStrTagCmp e env op l r
  else if scalarTagIsFloat tag
    || computesAsDouble env l
    || computesAsDouble env r then
    emitFloatCmp e env op l r
  else
    emitCmpW e env op l r

-- #2356: a comparison typecheck GROUNDED to `Int`.  Both operands are tagged Int
-- words (`w = 2n+1`, emitted by tagInt), and that tagging is strictly monotonic on
-- the 63-bit payload, so the signed predicate on the tagged words answers exactly
-- what the untagged payloads would — no untag, no @mdk_value_eq/@mdk_value_lt call,
-- and no opaque callee for LLVM to re-establish the tag invariant around.  Reached
-- ONLY through scalarTagIsInt, never through an LTy default.
emitIntCmp : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitIntCmp e env op l r =
  let (lv, _) = emitExpr e env l
  let (rv, _) = emitExpr e env r
  let c = freshReg e
  emit e "  \{c} = icmp \{intPred op} i64 \{lv}, \{rv}"
  boolFromI1 e c

-- A comparison typecheck stamped `String`: both operands are string cells
-- whatever LTy the emitter recovers for them, so the byte compare is chosen from
-- the stamp.  An inlined `Ord String` method body is the case that needs it: its
-- parameters become the caller's binders, which carry no LTy, so the operands'
-- LTy alone would send it to the type-lost @mdk_value_lt/@mdk_value_gt route.
emitStrTagCmp : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitStrTagCmp e env op l r =
  let (lv, _) = emitExpr e env l
  let (rv, _) = emitExpr e env r
  emitStrCmp e op lv rv

-- A comparison typecheck stamped `U64` or `I64` (`signed`): the unsigned or
-- signed predicate on the two payloads, so a U64 at or above 2^63 orders above
-- every smaller one and an I64 there below zero.  Tested before the Float and
-- type-lost routes, as the arithmetic stamp is.
emitU64Cmp : Emit ->
  OrdMap (String, LTy) ->
  Bool ->
  String ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitU64Cmp e env signed op l r =
  let a = emitU64Raw e env l
  let b = emitU64Raw e env r
  let c = freshReg e
  emit e "  \{c} = icmp \{w64Pred signed op} i64 \{a}, \{b}"
  boolFromI1 e c

-- fused statically-Float comparison: operands as unboxed doubles, fcmp, NO box.
emitFloatCmp : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitFloatCmp e env op l r =
  let ld = emitFloatD e env l
  let rd = emitFloatD e env r
  let c = freshReg e
  emit e "  \{c} = fcmp \{floatPred op} double \{ld}, \{rd}"
  boolFromI1 e c

emitCmpW : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitCmpW e env op l r =
  let (lv, lty) = emitExpr e env l
  let (rv, rty) = emitExpr e env r
  if (isLTUnknown lty || isLTUnknown rty) && isEqOp op then
    emitValueEq e op lv rv
  else if isStrLTy lty || isStrLTy rty then
    emitStrCmp e op lv rv
  else if isU64LTy lty || isU64LTy rty then
    emitU64CmpW e False op lv rv
  else if isI64LTy lty || isI64LTy rty then
    emitU64CmpW e True op lv rv
  else match lty
    LTFloat =>
      let ld = unboxFloat e lv
      let rd = unboxFloat e rv
      let c = freshReg e
      emit e "  \{c} = fcmp \{floatPred op} double \{ld}, \{rd}"
      boolFromI1 e c
    LTInt =>
      if isEqOp op then emitValueEq e op lv rv else emitValueCmp e op lv rv
    _ => if isEqOp op then emitValueEq e op lv rv else emitValueCmp e op lv rv

emitUn : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  String ->
  Loc ->
  (String, LTy)
emitUn e env "-" x tag loc
  | scalarTagIsFloat tag = (
    boxFloat e (emitFloatD e env (CUnOp "-" x tag loc)),
    LTFloat,
  )
emitUn e env "-" x tag loc =
  let (v, ty) = emitExpr e env x
  -- The tag outranks the operand's recovered type, which defaults to `Int` for a
  -- word such as a field read or a local function's result.
  match optionOr ty (fieldNameToLTy tag)
    LTFloat =>
      let d = unboxFloat e v
      let r = freshReg e
      emit e "  \{r} = fneg double \{d}"
      (boxFloat e r, LTFloat)
    -- Typecheck routes a U64 or I64 `-x` through `negate`, so such an operand
    -- arrives here only on a path that lost that routing; two's complement,
    -- never an untag.
    LTU64 => emitW64Neg e False v
    LTI64 => emitW64Neg e True v
    -- Int negation traps at intMinBound, whose negation is 2^62.  On the tagged
    -- word, 2 - (2a+1) = 2(-a)+1, which overflows exactly there.
    _ => (emitOverflowChecked e "ssub" "2" v "4" v "1" loc, LTInt)
emitUn e _ op _ _ _ = gapE e ("unsupported unary op " ++ op)

-- `if` joins through a stack slot, not a phi, so a branch may end in any block; the
-- optimiser promotes the slot.  Both arms share a type; report the then-arm's.
emitIf : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitIf e env c t f =
  let (cv, _) = emitExpr e env c
  let ci = untagInt e cv
  let cb = freshReg e
  emit e "  \{cb} = icmp ne i64 \{ci}, 0"
  let n = intToString (freshLocal e)
  let thenL = "then" ++ n
  let elseL = "else" ++ n
  let endL = "end" ++ n
  let slot = freshReg e
  emit e ("  " ++ slot ++ " = alloca i64")
  emit e "  br i1 \{cb}, label %\{thenL}, label %\{elseL}"
  emit e (thenL ++ ":")
  let (tv, tty) = emitExpr e env t
  emit e "  store i64 \{tv}, ptr \{slot}"
  emit e ("  br label %" ++ endL)
  emit e (elseL ++ ":")
  let (fv, _) = emitExpr e env f
  emit e "  store i64 \{fv}, ptr \{slot}"
  emit e ("  br label %" ++ endL)
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{slot}"
  (r, tty)

emitLet : Emit ->
  OrdMap (String, LTy) ->
  Bool ->
  Pat ->
  CExpr ->
  CExpr ->
  (String, LTy)
emitLet e env recF pat e1 e2 =
  if letBinds recF pat e1 then
    emitExpr e (bindLet e env recF pat e1 e2) e2
  else
    gapE
      e
      "unsupported let (only non-recursive let var/_/tuple = e, or function-let)"

-- emit a `let pat = e1`'s binding and return the env `e2` (its scope) sees.
-- Callers gate on `letBinds`.  Shared by the value path (`emitLet`) and the
-- tail-position descents (`emitFnBody`, `emitTailArm`), so a let emits the
-- same instructions whether or not its body is in tail position.
bindLet : Emit ->
  OrdMap (String, LTy) ->
  Bool ->
  Pat ->
  CExpr ->
  CExpr ->
  OrdMap (String, LTy)
bindLet e env False (PVar x _ bid) e1 e2 = bindLetRaw e env x bid e1 e2
-- a recursive (function-`let`) closure: `let f p… = … in e2` lowers to
-- CLet True (PVar f) (CLam …).  The lambda's own name `f` is the
-- closure itself, so it is EXCLUDED from the capture set at the alloc site and
-- bound to `%clos` (the leading closure pointer) inside the lifted define — a
-- recursive self-call re-enters the same code with the same cell.  Non-recursive
-- function-lets take the same path harmlessly (`f` simply never appears free).
bindLet e env True (PVar f _ _) (CLam pats body) _ =
  let (w, ty) = emitRecLam e env f pats body
  omInsert f (w, ty) env
bindLet e env False pat e1 _ = emitPatternLet e env pat e1
bindLet e env _ _ _ _ =
  gapEnv
    e
    "unsupported let (only non-recursive let var/_/tuple = e, or function-let)"
    env

-- Emit `let pat = ex` for a pattern other than a variable, and return the env its
-- scope sees.  A pattern that can fail is tested and traps when it does, as the
-- interpreters panic with E-LET-REFUTE; any other only extracts.
emitPatternLet : Emit ->
  OrdMap (String, LTy) ->
  Pat ->
  CExpr ->
  OrdMap (String, LTy)
emitPatternLet e env pat ex =
  let (v, _) = emitExpr e env ex
  if refutableCsLet e pat then
    emitRefutableCsLet e env pat v
  else
    bindPattern e env pat v

-- a `let`/`where` group.  Bindings emit one at a time, left-to-right, threading
-- the growing env, so a later binding sees the earlier ones (and the body sees
-- all).  Two binding shapes:
--   • `CBind name [CClause [] rhs]` — a nullary VALUE binding: emit the
--     rhs, bind the word, recurse.
--   • `CBind name clauses` with non-empty params (a LOCAL FUNCTION, possibly
--     multi-clause / self-recursive — the `go`/`step`/`g` workers core.mdk writes
--     with `where`): lambda-lift it into a (self-recursive) closure via
--     `emitGroupBind` and bind its closure word, then recurse.
-- A binding that forward/mutually references a LATER sibling can't be lifted
-- one-at-a-time — the referent's closure word isn't allocated when this binding's
-- captures are taken.  When that happens the maximal contiguous run of LOCAL
-- FUNCTION bindings starting here is KNOT-TIED together (`emitLetGroupKnot`): all
-- their closure cells are allocated up front (so every sibling word exists), every
-- sibling name is bound in the env, and each cell's capture fields are then
-- back-patched with the now-available sibling words (and any enclosing-scope
-- captures).  References to EARLIER siblings, self-references (bound to `%clos`),
-- arbitrary forward refs and true mutual recursion all emit correctly.  A value
-- binding interleaved INSIDE such a run (a mutual ref crossing a non-function
-- sibling) is the residue this scheme doesn't cover — it is rejected precisely
-- (`letGroupGap`) rather than miscompiled.
emitLetGroup : Emit ->
  OrdMap (String, LTy) ->
  List CBind ->
  CExpr ->
  (String, LTy)
emitLetGroup e env binds body = match bindLetGroup e env binds body
  Some env2 => emitExpr e env2 body
  None => letGroupGap e

-- emit a `let`/`where` group's bindings (see `emitLetGroup`) and return the env
-- `body` sees, or None at the knot-tying residue, whose gap the caller reports
-- with `letGroupGap` after the bindings before it are emitted.  `body` is read
-- only for `closureUses`; it is not emitted.  Shared by the value path and the
-- tail-position descents (`emitFnBody`, `emitTailArm`), so a group emits the
-- same instructions whether or not its body is in tail position.
bindLetGroup : Emit ->
  OrdMap (String, LTy) ->
  List CBind ->
  CExpr ->
  Option (OrdMap (String, LTy))
bindLetGroup e env0 xs0 body = go env0 0 xs0
  where
    positions =
      omFromPairs (mapWithIndex (i n => (n, i)) (bindNames xs0)) omEmpty
    usedAsValue = closureUses xs0 body
    after i at = match at
      Some p => p > i
      None => False
    go env _ [] = Some env
    go env i ((CBind name [CClause [] rhs] _ bid) :: rest) =
      let vt = stampWord e bid (emitExpr e env rhs)
      go (omInsert name vt env) (i + 1) rest
    go env i (binds@((bind@(CBind name clauses _ _)) :: rest)) =
      let reads = clausesReads name clauses
      if anyList (x => after i (omLookup x positions)) reads then
        emitKnotRun e env binds body
      else
        -- The region this binding is in scope over is the rest of the group plus the
        -- body.  When every occurrence of `name` there is the head of an application
        -- of exactly its arity, its call sites may skip the closure's code_ptr load
        -- (`e.directFn`).
        let direct = not (after i (omLookup name usedAsValue))
        let (w, ty) = emitGroupBind e env bind reads direct
        go (omInsert name (w, ty) env) (i + 1) rest

letGroupGap : Emit -> (String, LTy)
letGroupGap e =
  gapE
    e
    "unsupported let-group: a binding forward/mutually references a later value binding (knot-tying covers only mutual function bindings)"

-- knot-tie the maximal leading run of function bindings of `binds`, then continue
-- the group with the remainder.  A forward/mutual ref crossing into a LATER value
-- binding (outside the run) is the uncovered residue: None, emitting nothing.
emitKnotRun : Emit ->
  OrdMap (String, LTy) ->
  List CBind ->
  CExpr ->
  Option (OrdMap (String, LTy))
emitKnotRun e env binds body =
  let run = takeFnRun binds
  let after = drop (lengthS run) binds
  let runNames = bindNames run
  let withReads =
    map
      ((bind@(CBind name clauses _ _)) => (bind, clausesReads name clauses))
      run
  let later = omFromNames (bindNames after) omEmpty
  -- a reference to a later value binding, outside the run, is one that knot-tying
  -- cannot tie
  if anyList
    ((_, reads) => anyList (x => omHasKey x later) reads)
    withReads then
    None
  else
    let env2 = emitLetGroupKnot e env withReads runNames
    bindLetGroup e env2 after body

-- lambda-lift a LOCAL FUNCTION binding from a `let`/`where` group into a (possibly
-- self-recursive) closure.  Captures are the free variables across all clauses
-- present in the emit env, MINUS the binding's own name (it is the closure cell
-- itself, bound to `%clos` inside the lift — a self-call re-enters the same cell).
-- The lifted body reuses the E1a decision-tree path (`emitClauseTree`), so a
-- multi-clause worker or a patterned param lowers exactly as a top-level fn does.
-- `direct` says the caller's use analysis proved every occurrence of `name` in
-- the binding's scope is a saturated application head; the cell is built either
-- way, and the flag only registers it as a direct-call target (`e.directFn`).
-- `reads` is the binding's free names (`clausesReads`).
emitGroupBind : Emit ->
  OrdMap (String, LTy) ->
  CBind ->
  List String ->
  Bool ->
  (String, LTy)
emitGroupBind e env (CBind name clauses site _) reads direct =
  let lamName = generatedName e LN.GenLambda ""
  let arity = clauseArity (clausePairs clauses)
  let captured = keepInEnv env reads
  let captureWords = capWords e env captured
  emitGroupBindDefine e env lamName name arity clauses captured site
  let (w, ty) = match captureWords
    -- S-1: capture-free ⇒ every cell field is a compile-time constant, so hoist the
    -- cell to an `internal constant` module global instead of allocating a fresh one
    -- on every entry to the enclosing function (emitConstClosure).  This is the
    -- non-mutual path only — `emitLetGroup` routes forward/mutual runs to
    -- `emitLetGroupKnot`, whose cells are back-patched and must stay heap cells (F9).
    [] => emitConstClosure e lamName arity
    _ => emitClosureAlloc e lamName arity captureWords
  if direct then e.directFn := (w, (lamName, arity)) :: !e.directFn
  (w, ty)

-- emit the lifted multi-clause `define` for a let-group local function into the
-- SIDE buffer (same swap discipline as emitPatLamDefine).  Captures load from
-- `%clos` fields 1.., the self name binds to `%clos` (recursive self-call
-- re-enters the same cell), and `emitTailClauseTree` lowers the clauses over the
-- `%argK` words (arity ≥1 here — nullary values take the fast path above) with
-- their bodies in the define's tail position.
emitGroupBindDefine : Emit ->
  OrdMap (String, LTy) ->
  String ->
  String ->
  Int ->
  List CClause ->
  List String ->
  Loc ->
  Unit
emitGroupBindDefine e env lamName name arity clauses captured site = liftDefine
  e
  (_ =>
    defineHeader
      e
      LiftedDefine
      lamName
      (wordProto (closParam :: implParamDecls arity 0))
    emit e "entry:"
    let cenv = loadCaptures e env captured 0
    emitTailClauseTree
      e
      (envMergeL
        (omInsert name ("%clos", LTClosure) cenv)
        (implParamEnv arity 0))
      (TailDefine lamName arity True RawWord)
      arity
      (clausePairs clauses)
      site)

-- Bind a run of local functions that refer to each other, in two passes: allocate
-- every closure cell with zero capture words (`emitClosureAllocPatch`), which gives
-- each sibling's name its word, then store the capture words (`knotPatch`).  A
-- function's own name is its closure word and is not captured.  A binding's capture
-- names are taken against an env that holds the siblings, and their order is the
-- order in which the lifted define reads them (`loadCaptures`).
emitLetGroupKnot : Emit ->
  OrdMap (String, LTy) ->
  List (CBind, List String) ->
  List String ->
  OrdMap (String, LTy)
emitLetGroupKnot e env run runNames =
  let cellEnv = sibPlaceholderEnv runNames env
  let (cells, env2) = knotAlloc e env cellEnv run
  knotPatch e env2 cells
  env2

-- pass 1: for each fn binding, lift it and alloc its closure cell with placeholder
-- captures; thread the env binding each cell word.  `cellEnv` (siblings + outer)
-- is used to compute the capture NAME set so a sibling ref is kept and indexed.
knotAlloc : Emit ->
  OrdMap (String, LTy) ->
  OrdMap (String, LTy) ->
  List (CBind, List String) ->
  (List KnotCell, OrdMap (String, LTy))
knotAlloc e env0 cellEnv xs0 = go env0 xs0
  where
    go env [] = ([], env)
    go env ((CBind name clauses site _, reads) :: rest) =
      let lamName = generatedName e LN.GenLambda ""
      let arity = clauseArity (clausePairs clauses)
      let captured = keepInEnv cellEnv reads
      emitGroupBindDefine e cellEnv lamName name arity clauses captured site
      let (cellPtr, cellWord) =
        emitClosureAllocPatch e lamName arity (lengthS captured)
      let (cells, env2) = go (omInsert name (cellWord, LTClosure) env) rest
      (KnotCell name cellPtr captured :: cells, env2)

emitBlock : Emit -> OrdMap (String, LTy) -> List CStmt -> (String, LTy)
emitBlock e env [s] = emitBlockLast e env s
emitBlock e env (s :: rest) = emitBlock e (emitBlockLead e env s rest) rest
emitBlock e _ [] = gapE e "empty block"

-- The last statement of a block, which is its value.
emitBlockLast : Emit -> OrdMap (String, LTy) -> CStmt -> (String, LTy)
emitBlockLast e env (CSExpr ex) = emitExpr e env ex
-- A binding or an assignment that ends a block binds nothing any code reads; it runs
-- for its effect, a pattern that fails included, and the block is `()`.
emitBlockLast e env (CSLet _ pat ex) =
  let _ = emitPatternLet e env pat ex
  ("1", LTUnit)
emitBlockLast e env (CSAssign _ ex) =
  let _ = emitExpr e env ex
  ("1", LTUnit)

-- A statement that is not the block's last (`rest` follows it): emitted for its
-- effect, it returns the env the rest of the block sees.
emitBlockLead : Emit ->
  OrdMap (String, LTy) ->
  CStmt ->
  List CStmt ->
  OrdMap (String, LTy)
emitBlockLead e env (CSExpr ex) _ =
  let _ = emitExpr e env ex
  env
-- A function bound by a block's `let` may call itself.  The statement does not say it
-- is recursive, so its name reads as a global in the body: `emitRecLam` binds the name
-- to the closure inside the define.  One that does not call itself loses nothing by it.
emitBlockLead e env (CSLet _ (PVar x _ _) (CLam pats body)) _ =
  let (w, ty) = emitRecLam e env x pats body
  omInsert x (w, ty) env
emitBlockLead e env (CSLet _ (PVar x _ bid) ex) rest =
  bindLetRaw e env x bid ex (CBlock rest)
emitBlockLead e env (CSLet _ pat ex) _ = emitPatternLet e env pat ex
-- An assignment rebinds the name for the rest of the block.  Nothing branches back
-- into a block, so that reads the same as a store to a slot.
emitBlockLead e env (CSAssign x ex) _ = omInsert x (emitExpr e env ex) env

-- Three call shapes, by the application's head:
--   • a known top-level FUNCTION — a direct `call @mdk_<name>`.
--   • a CONSTRUCTOR — heap-cell allocation.
--   • ANYTHING ELSE — a closure-valued head (a parameter, a let-bound
--     lambda, an immediately-applied `CLam`, or a returned closure): emit the head
--     to a closure word, load its code_ptr, and INDIRECT-call it passing the
--     closure word as the leading argument.
-- Whether the call supplies exactly the callee's parameters, fewer (a residual
-- closure) or more (the rest applied to its result) is the application's stamped
-- `CallMode`; no arm here measures it again.
emitApp : Emit -> OrdMap (String, LTy) -> CExpr -> (String, LTy)
emitApp e env app =
  let saved = !e.nativeCallModifier
  e.nativeCallModifier := sourceCallModifier app
  let result = emitAppBody e env app
  e.nativeCallModifier := saved
  result

emitAppBody : Emit -> OrdMap (String, LTy) -> CExpr -> (String, LTy)
emitAppBody e env app =
  let (hd, args, mode) = appParts app
  match hd
    CVar fname _ =>
      if isRuntimeBoundHead fname then match emitArgs e env args
        [grant, thunk] =>
          let r = freshReg e
          let mode = intToString (optionOr 0 (runtimeBoundKind fname))
          emit
            e
            (rtLine
              e
              r
              "i64"
              "mdk_with_file_bound"
              (i64Ops [mode, grant, thunk]))
          let resultTy = match args
            [_, CLam _ body] => typeOf e env body
            _ => runtimeLTy RTValue
          (r, resultTy)
        _ => panic "llvm: file bound takes a grant and a thunk"
      else if fname == siteSentinelName then
        emitSiteLiteral e args
      else if fname == intNumTestName then
        emitIntNumTest e env args
      else if isLocal env fname then
        -- A local shadows a constructor, function, method or extern of its name, as
        -- `emitVar` has it for an occurrence that is not applied.
        emitIndirect e env hd args mode (packageCallSite e app)
      else if isRefCellName e fname then
        emitRefCellExtern e env (runtimeName e fname) args
      else if isAnyExtern e fname && hasArgs args then
        emitExternApplied (appSourceLoc app) e env fname args
      else if isFfiExtern e fname && hasArgs args then
        emitFfiCall e env fname args
      else if isCtor e fname then
        let argOps = emitArgs e env args
        emitCtorApp e fname argOps (ctorArity e fname)
      else
        let fname2 = canonFnName e fname
        if isKnownFn e fname2 && hasArgs args then
          emitKnownFnApp e env fname2 args mode
        else if isImplMethod e fname && hasArgs args then
          let argOps = emitArgs e env args
          emitMethodArgDispatch
            e
            fname
            ""
            (bareMethodDeclaredArity e fname)
            argOps
        else if isFallthroughSentinel fname then
          emitFallthrough e fname
        else
          emitIndirect e env hd args mode (packageCallSite e app)
    CMethod name ev =>
      let argOps = emitArgs e env args
      emitMethod e env name ev argOps mode
    CDict name routes =>
      let argOps = emitArgs e env args
      emitDictApp e env name routes argOps mode
    _ => emitIndirect e env hd args mode (packageCallSite e app)

-- A known top-level function applied to arguments: its raw worker when it has one
-- of this arity, else the uniform-ABI call in the application's mode.
emitKnownFnApp : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  CallMode ->
  (String, LTy)
emitKnownFnApp e env fname args mode =
  match rawWorkerCall e fname (lengthS args)
    Some (sym, w) =>
      let res = emitRawWorkerCallW e env sym w args (fnRetTy e fname)
      recordFloatClosureResult e fname CallExact res
      res
    None => emitKnownFnCall e env fname args mode

emitKnownFnCall : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  CallMode ->
  (String, LTy)
emitKnownFnCall e env fname args mode =
  let argOps = emitArgs e env args
  let res =
    emitCallMode
      e
      (LN.llvmName (LN.LUserFunction fname))
      argOps
      mode
      (fnRetTy e fname)
  recordFloatClosureResult e fname mode res
  res

-- a saturated INDIRECT call: emit the head to a closure word, load its
-- code_ptr (cell field 0), and `call` the loaded pointer with the closure word as
-- the leading argument.  The result type is unknown to the type-erased call site;
-- default Int — EXCEPT (native backend) when the head is a self-returning function
-- PARAM of the impl currently being emitted (`andThen`'s `f` in `f x`): that
-- callback yields the container, so type the result as `tagToLTy <curImplTag>`.
emitIndirect : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  List CExpr ->
  CallMode ->
  String ->
  (String, LTy)
emitIndirect e env hd args mode site =
  let (cw, _) = emitExpr e env hd
  let argOps = emitArgs e env args
  match directLamOf e cw (lengthS argOps)
    -- KNOWN-AT-EMIT head: this closure word is the cell of a let-group local
    -- function that `closureUses` proved is only ever applied to exactly its
    -- arity, and this application supplies exactly that many args.  The cell's
    -- code_ptr therefore cannot be anything but `@mdk_lamN`, so call it directly
    -- and skip the load + inttoptr the indirect shape needs.  The cell word is
    -- still passed as the leading argument (the lifted define reads its captures
    -- and its self-reference out of `%clos`), and the result type comes from the
    -- same `indirectRetTy` the exact-arity indirect branch below uses — so a
    -- float-returning local function keeps its LTFloat result.
    Some lam =>
      let r = freshReg e
      let call = wordCall e lam (cw :: argOps)
      emit e "  \{r} = \{call}"
      (r, indirectRetTy e cw hd)
    None => emitIndirectMode e cw argOps hd mode site

-- emit each argument expression (left-to-right); collect the i64 operand words.
emitArgs : Emit -> OrdMap (String, LTy) -> List CExpr -> List String
emitArgs e env args = go args
  where
    go [] = []
    go (a :: rest) =
      let (v, _) = emitExpr e env a
      v :: go rest

-- A tail call through a given dictionary applies its slot closure to the
-- receiver, method witnesses and value arguments, in native ABI order.
slotTailOperands : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  Option (String, List String)
slotTailOperands e env ex =
  let (hd, args, _) = appParts ex
  match hd
    CMethod name (MethodEvidence iface _ dict _ methRoutes) if isGivenRooted
      dict => do
      (i, _) <- slotOf name (interfaceSlots e.methodTables iface) 0
      let argOps = emitArgs e env args
      let dictPtr = dictWordOfRoute e env dict
      let methWords = dictWordsOf e env methRoutes
      let clos = loadSlot e iface name dictPtr i
      Some (clos, dictPtr :: methWords ++ argOps)
    _ => None

-- The body of a function or impl method whose clauses need a decision tree.  `env`
-- binds the synthetic scrutinee parameters to their operands.  Each parameter is a
-- column of the tree's matrix whose word is the parameter's own, so no tuple is built
-- (`implRows`, `bindArm`).
--
-- `outer` is where the last clause falls through to (`emitClauseChain`).  It is a
-- parameter and not state of the emission: a define that inherited the enclosing
-- function's label would branch into another function (#53, #354).
-- `site` is the function's first-clause site, where a call no clause accepts aborts
-- (`noDeclLoc` for an impl method, which has none).
export
emitClauseTree : Emit ->
  OrdMap (String, LTy) ->
  Int ->
  List (List Pat, CExpr) ->
  String ->
  Loc ->
  Unit
emitClauseTree e env arity clauses outer site =
  let word = emitClauseResult e env arity clauses outer site
  emit e ("  ret i64 " ++ word)

export
emitClauseResult : Emit ->
  OrdMap (String, LTy) ->
  Int ->
  List (List Pat, CExpr) ->
  String ->
  Loc ->
  String
emitClauseResult e env arity clauses outer site =
  let roots = map (clauseRoot e env) (implScrutVars arity 0)
  let slot = freshReg e
  emit e ("  " ++ slot ++ " = alloca i64")
  let endL = "decend" ++ intToString (freshLocal e)
  let rty = Ref LTInt
  emitClauseChain e env arity clauses roots slot endL rty outer site
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{slot}"
  r

-- emit clause chain: each clause's fallthrough target is the NEXT clause's entry
-- block; the LAST clause falls through to `outer` (the fallthrough that was in
-- effect when the chain began — "" at top level → oob; a nested chain inside a
-- guarded clause body inherits the enclosing clause's next-clause label).  A
-- single-clause function degenerates to `outer` directly, preserving the historical
-- single-tree behaviour.
emitClauseChain : Emit ->
  OrdMap (String, LTy) ->
  Int ->
  List (List Pat, CExpr) ->
  List String ->
  String ->
  String ->
  Ref LTy ->
  String ->
  Loc ->
  Unit
emitClauseChain e env arity xs0 roots slot endL rty outer site = go xs0
  where
    go [] = ()
    go (c :: rest) =
      let nextL = chainNextLabel e rest outer
      -- Stamp this clause's next-clause label INTO its fall-through sentinels
      -- (emit_support's labelFallthrough) before building the arms, so the sentinel
      -- lowers to `br %nextL` from the var name alone.  Leaving the sentinel
      -- bare and having emitFallthrough read a module-level fallthrough Ref — which
      -- emitDecision NULLED, so a refutable pattern-guard clause (whose guard chain
      -- desugars to a body-level CDecision) fell through to `@mdk_oob` instead of the
      -- next clause.  (That Ref is gone as of issue #354; the label is now threaded.)
      let c2 = ftClause (if nextL == "" then siteFtLabel e site else nextL) c
      let arms = [clauseArm arity c2]
      -- A range is a wildcard in the matrix, so the leaf of a clause that holds one
      -- must be a guard leaf: it tests the pattern, and a miss resumes at nextL.
      let retest = anyList patNeedsGuard (fst c2)
      let tree = compileTree (NoArm site) [retest] (implRows [c2] 0)
      -- This tree is SINGLE-ROW (one clause), so its CTFail means "this clause's pattern
      -- missed" → resume at nextL.  Handed to emitTree as an argument (issue #354); it is
      -- the only emitTree entry point with a live fallthrough — the other three (a
      -- self-contained expression match, and the two tail-match descents) pass "".
      emitTreeShared e env roots arms roots slot endL nextL rty tree
      if isEmptyL rest then
        ()
      else
        emit e (nextL ++ ":")
        go rest

-- A root is the word its column tests.  A worker's `double` parameter has none:
-- its column is all wildcards (`rawClause`), so no test reads this one.
clauseRoot : Emit -> OrdMap (String, LTy) -> CExpr -> String
clauseRoot e env root = match floatVarReg env root
  Some _ => "0"
  None => fst (emitExpr e env root)

-- A lambda: lift its body to a define of its own and allocate the closure cell that
-- holds the words it captures.  Parameters that are not all variables are bound by a
-- one-clause decision tree (`emitLamPat`).
emitLam : Emit -> OrdMap (String, LTy) -> List Pat -> CExpr -> (String, LTy)
emitLam e env pats body =
  if allPVar pats then emitLamGo e env pats body else emitLamPat e env pats body

emitLamGo : Emit -> OrdMap (String, LTy) -> List Pat -> CExpr -> (String, LTy)
emitLamGo e env pats body =
  let lamName = generatedName e LN.GenLambda ""
  let pnames = flatMap patBinders pats
  let captured = keepInEnv env (dedupS (freeVars pnames body))
  let captureWords = capWords e env captured
  match e.packageCallbacks
    Some callbacks if tailsToExport callbacks.targets body =>
      emitLiftedTransfer e callbacks env lamName pats captured body
    _ => emitLamDefine e env lamName pats captured body
  -- S-1-style hoist (mirrors `emitGroupBind`): capture-free ⇒ every cell field
  -- is a compile-time constant, so hoist to an `internal constant` module
  -- global via `emitConstClosure` instead of allocating a fresh cell on every
  -- entry to the enclosing function.
  let (cw, clty) = match captureWords
    [] => emitConstClosure e lamName (listLen pats)
    _ => emitClosureAlloc e lamName (listLen pats) captureWords
  recordClosureResult e env cw pats body
  (cw, clty)

emitLamPat : Emit -> OrdMap (String, LTy) -> List Pat -> CExpr -> (String, LTy)
emitLamPat e env pats body =
  let lamName = generatedName e LN.GenLambda ""
  let pnames = flatMap patBinders pats
  let captured = keepInEnv env (dedupS (freeVars pnames body))
  let captureWords = capWords e env captured
  emitPatLamDefine e env lamName omEmpty pats captured body
  -- Same S-1-style hoist as `emitLamGo` above; see that comment.
  let (cw, clty) = match captureWords
    [] => emitConstClosure e lamName (listLen pats)
    _ => emitClosureAlloc e lamName (listLen pats) captureWords
  recordClosureResult e env cw pats body
  (cw, clty)

-- emit a RECURSIVE function-`let` closure: lambda-lift exactly like
-- emitLam, but EXCLUDE the binding's own name `f` from the captured set (it is the
-- closure cell itself, not an external free variable) and, inside the lifted body,
-- bind `f` to `%clos` so a self-call re-enters the same code with the same cell.
emitRecLam : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Pat ->
  CExpr ->
  (String, LTy)
emitRecLam e env f pats body =
  if allPVar pats then
    emitRecLamGo e env f pats body
  else
    emitRecLamPat e env f pats body

emitRecLamGo : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Pat ->
  CExpr ->
  (String, LTy)
emitRecLamGo e env f pats body =
  let lamName = generatedName e LN.GenLambda ""
  let pnames = flatMap patBinders pats
  let captured = keepInEnv env (removeStr f (dedupS (freeVars pnames body)))
  let captureWords = capWords e env captured
  emitRecLamDefine e env lamName f pats captured body
  let (cw, clty) = emitClosureAlloc e lamName (listLen pats) captureWords
  recordClosureResult e env cw pats body
  (cw, clty)

-- E2b — recursive-`let` lambda with non-`PVar` params: same patterned-frame body
-- as `emitLamPat`, but binds `f -> %clos` ahead of captures so a self-call
-- re-enters the same code with the same cell (mirrors `emitRecLamGo` vs
-- `emitLamGo`).  `f` is removed from the free set before computing captures.
emitRecLamPat : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Pat ->
  CExpr ->
  (String, LTy)
emitRecLamPat e env f pats body =
  let lamName = generatedName e LN.GenLambda ""
  let pnames = flatMap patBinders pats
  let captured = keepInEnv env (removeStr f (dedupS (freeVars pnames body)))
  let captureWords = capWords e env captured
  emitPatLamDefine
    e
    env
    lamName
    (omInsert f ("%clos", LTClosure) omEmpty)
    pats
    captured
    body
  let (cw, clty) = emitClosureAlloc e lamName (listLen pats) captureWords
  recordClosureResult e env cw pats body
  (cw, clty)

-- like emitLamDefine, but prepends `f -> %clos` to the body's env so the lifted
-- body's recursive references resolve to the closure pointer (the leading param).
-- (Gap E3: each lambda param is typed by its binder stamp, so a Float-param
-- lambda gets float instruction selection.)
emitRecLamDefine : Emit ->
  OrdMap (String, LTy) ->
  String ->
  String ->
  List Pat ->
  List String ->
  CExpr ->
  Unit
emitRecLamDefine e env lamName f pats captured body = liftDefine e (_ =>
  defineHeader e LiftedDefine lamName (wordProto (closureParamDecls pats))
  emit e "entry:"
  let cenv = loadCaptures e env captured 0
  let penv = paramEnv pats (map (patLTy e) pats) 0
  emitFnBody
    e
    (envMergeL (omInsert f ("%clos", LTClosure) cenv) penv)
    (TailDefine lamName (listLen pats) True RawWord)
    body)

-- Emit a lifted lambda with a parameter that is not a variable.  Captures load from
-- the closure word; the parameters are the synthetic scrutinee words
-- (`implParamEnv`), and the body is a one-clause decision tree in tail position.
-- `extra` is a recursive lambda's binding of its own name to the closure word.
emitPatLamDefine : Emit ->
  OrdMap (String, LTy) ->
  String ->
  OrdMap (String, LTy) ->
  List Pat ->
  List String ->
  CExpr ->
  Unit
emitPatLamDefine e env lamName extra pats captured body = liftDefine e (_ =>
  let arity = listLen pats
  defineHeader
    e
    LiftedDefine
    lamName
    (wordProto (closParam :: implParamDecls arity 0))
  emit e "entry:"
  let cenv = loadCaptures e env captured 0
  emitTailClauseTree
    e
    (envMergeL extra (envMergeL cenv (implParamEnv arity 0)))
    (TailDefine lamName arity True RawWord)
    arity
    [(pats, body)]
    noDeclLoc)

emitLiftedTransfer : Emit ->
  PackageCallbacks ->
  OrdMap (String, LTy) ->
  String ->
  List Pat ->
  List String ->
  CExpr ->
  Unit
emitLiftedTransfer e callbacks env lamName pats captured body =
  let raw = LN.llvmName (LN.LVmBridge lamName)
  let worker = generatedName e LN.GenLambda "package"
  let arity = lengthS pats
  let args = argNames arity
  let parameters = closureParamDecls pats
  let self = TailDefine lamName arity True RawWord
  let saved = (bufRef e).value
  bufRef e := []
  let scope = beginDefine e
  defineHeaderAs
    e
    "define internal"
    LiftedDefine
    worker
    (wordProto (parameters ++ [LlvmParam "i64" "%sink"]))
  emit e "entry:"
  let cenv = loadCaptures e env captured 0
  let penv = paramEnv pats (map (patLTy e) pats) 0
  let slot = freshReg e
  emit e "  \{slot} = alloca i64"
  let endL = "vmend" ++ intToString (freshLocal e)
  let mode = PackageTail self
  e.clauseReturn := mode
  emitTailArm e (envMergeL cenv penv) mode body slot endL (Ref LTInt)
  emit e (endL ++ ":")
  let word = freshReg e
  emit e "  \{word} = load i64, ptr \{slot}"
  emit e "  ret i64 \{word}"
  closeDefine e
  endDefine e scope
  let wrappers = beginDefine e
  defineHeader e LiftedDefine lamName (wordProto parameters)
  emit e "entry:"
  emitDirectTailCall e self worker ("%clos" :: args ++ ["0"])
  closeDefine e
  defineHeaderAs
    e
    "define internal"
    LiftedDefine
    raw
    (FuncProto
      CCall
      "void"
      [closParam, LlvmParam "ptr" "%argv", LlvmParam "ptr" "%out"]
      "")
  emit e "entry:"
  emitVmBridgeArguments e args
  -- Clearing the caller's slot means the worker already wrote a transfer.
  emit e "  %box = alloca ptr"
  emit e "  store ptr %out, ptr %box"
  emit e "  %sink = ptrtoint ptr %box to i64"
  let call = wordCall e worker ("%clos" :: args ++ ["%sink"])
  emit e "  %value = \{call}"
  emit e "  %pending = load ptr, ptr %box"
  emit e "  %returned = icmp ne ptr %pending, null"
  emit e "  br i1 %returned, label %value_return, label %transferred"
  emit e "value_return:"
  emitVmBridgeValue e "%value"
  emit e "transferred:"
  emit e "  ret void"
  closeDefine e
  emit e ""
  lamsRef e := (bufRef e).value ++ (lamsRef e).value
  endDefine e wrappers
  bufRef e := saved
  let vector = symRef e (LN.llvmName (LN.LVectorCall arity))
  callbacks.lifted :=
    "\{liftedAdapterType} { ptr @\{symRef e lamName}, ptr @\{vector}, i64 \{intToString arity}, ptr @\{symRef e raw} }"
      :: !callbacks.lifted

-- emit a lifted lambda's top-level `define` into the SIDE buffer (LLVM forbids a
-- nested define).  Swap the main buffer out, emit the define with `emit` (so it
-- lands in a private buffer), then move those lines (forward order) into the lams
-- buffer and restore the main buffer.  Captures bind by loading `%clos` fields
-- 1.., params bind to `%argK`; the body is emitted in TAIL position (it `ret`s).
-- (Gap E3: each param is typed by its binder stamp — a Float-param lambda gets
-- float ops.)
emitLamDefine : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Pat ->
  List String ->
  CExpr ->
  Unit
emitLamDefine e env lamName pats captured body = liftDefine e (_ =>
  defineHeader e LiftedDefine lamName (wordProto (closureParamDecls pats))
  emit e "entry:"
  let cenv = loadCaptures e env captured 0
  let penv = paramEnv pats (map (patLTy e) pats) 0
  emitFnBody
    e
    (envMergeL cenv penv)
    (TailDefine lamName (listLen pats) True RawWord)
    body)

-- gap-2 (GENERAL): a known extern of ANY family (str/num/io/char/file/hash/…)
-- referenced as a FIRST-CLASS value (point-free alias `f = stringLength`, or
-- passed to a HOF like a fold that applies the extern).  emitApp lowers an extern
-- only when SATURATED (via emitExternApplied); a bare name reaches emitVar.  Eta-
-- wrap it into a captureless static closure whose lifted body REPLAYS
-- emitExternApplied's applied-form codegen on the incoming `%argK` operands, so
-- the value form is byte-consistent with the applied form for every family —
-- including INTRINSICS with no C symbol (e.g. `stringLength`, which inlines a load
-- of the cached codepoint count) since we reuse the exact applied emitter.  Arity
-- comes from the runtime extern decls' declared arity (`externArity`), so no
-- per-family arity is hardcoded.
emitExternEtaClosure : Emit -> String -> (String, LTy)
emitExternEtaClosure e name =
  let lamName = generatedName e LN.GenExternEta name
  emitExternEtaDefine e lamName name (externArity e name)
  emitConstClosure e lamName (externArity e name)

-- emit the captureless extern-eta forwarder `@mdk_etaN(i64 %clos, %arg…) {
-- <inline applied-extern body over %arg0..%arg(N-1)>; ret }` into the side buffer
-- (same swap discipline as emitEtaDefine).  The body is produced by calling
-- emitExternApplied with synthetic `$eta_argK` CVars bound to the `%argK`
-- regs — reuses the EXACT applied-form codegen, guaranteeing value/applied
-- consistency across all families.
emitExternEtaDefine : Emit -> String -> String -> Int -> Unit
emitExternEtaDefine e lamName name arity = liftDefine e (_ =>
  defineHeader e LiftedDefine lamName (wordProto (etaParamDecls arity))
  emit e "entry:"
  let argEnv = etaArgEnv arity 0
  let synArgs = etaArgVars arity 0
  let (r, _) = emitExternApplied noDeclLoc e argEnv name synArgs
  emit e ("  ret i64 " ++ r))

-- #2074, VALUE position: a user-declared extern referenced as a first-class value
-- (`f = myCFn`, or passed to a HOF).  Exactly the shape `emitExternEtaClosure`
-- gives a builtin, and deliberately built the same way — a captureless static
-- closure whose lifted body REPLAYS `emitFfiCall` on the incoming `%argK`
-- operands.  Value/applied consistency is therefore by CONSTRUCTION: there is one
-- marshalling implementation, not two that could drift.  Arity comes from the
-- declared signature (`ffiExternArity`).
emitFfiEtaClosure : Emit -> String -> (String, LTy)
emitFfiEtaClosure e name =
  -- `injectiveIdent`: a `bind c` extern's Medaka name is not its C symbol, so it
  -- may hold a character an unquoted LLVM name cannot (`f'`).
  let lamName = generatedName e LN.GenExternEta name
  emitFfiEtaDefine e lamName name (ffiExternArity e name)
  emitConstClosure e lamName (ffiExternArity e name)

emitFfiEtaDefine : Emit -> String -> String -> Int -> Unit
emitFfiEtaDefine e lamName name arity = liftDefine e (_ =>
  defineHeader e LiftedDefine lamName (wordProto (etaParamDecls arity))
  emit e "entry:"
  let argEnv = etaArgEnv arity 0
  let synArgs = etaArgVars arity 0
  let (r, _) = emitFfiCall e argEnv name synArgs
  emit e ("  ret i64 " ++ r))

-- a `match` lowered to a decision tree (CDecision).  Mirrors core_ir_eval's
-- cevalDecision exactly, but emits an LLVM CFG instead of walking values: the
-- scrutinee word, an `alloca` result slot, the tree (which routes control via
-- br/icmp to the selected arm, where the arm stores its body value into the slot
-- and branches to the end label), then a load of the slot in the end block.  The
-- arm's static result type is captured into `rty` as the arm body is emitted (all
-- arms agree — well-typed match).
emitDecision : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  List CArm ->
  CTree ->
  (String, LTy)
emitDecision e env scrut arms tree =
  emitDecisionAs e env RawWord scrut arms tree

-- the same with every arm's value, and the result, of kind [k].
emitDecisionAs : Emit ->
  OrdMap (String, LTy) ->
  RawKind ->
  CExpr ->
  List CArm ->
  CTree ->
  (String, LTy)
emitDecisionAs e env k scrut arms tree =
  let (sv, _) = emitExpr e env scrut
  let slot = freshReg e
  emit e "  \{slot} = alloca \{rawKindTy k}"
  let endL = "decend" ++ intToString (freshLocal e)
  let rty = Ref LTInt
  let savedTrmc = !e.trmcCtx
  e.trmcCtx := TrmcOff
  let savedGDisp = !e.gDispCtx
  e.gDispCtx := GDispOff
  let savedSelfTail = !e.clauseReturn
  e.clauseReturn := if isRawWord k then JoinValue else JoinRaw k
  -- "" = a miss in an expression-position match is a genuine non-exhaustive abort,
  -- NOT the enclosing clause chain's fallthrough (the clause's pattern already
  -- matched to get here).  Passing it as an argument replaces the old
  -- save+null+restore of fallthroughLabelRef (issue #354).
  emitTreeShared e env [sv] arms [sv] slot endL "" rty tree
  e.trmcCtx := savedTrmc
  e.gDispCtx := savedGDisp
  e.clauseReturn := savedSelfTail
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load \{rawKindTy k}, ptr \{slot}"
  (r, !rty)

-- walk the compiled CTree, emitting basic blocks.  `root` is the whole scrutinee
-- word (kept for the leaf re-match that recovers bindings — mirrors ceval's
-- `root`); `occs` is the live column words (the matrix columns), starting as just
-- [root] and expanding into a constructor's fields as the tree descends.  Every
-- path terminates its current block (a `br` to `endL` after storing, a `br` into
-- a sibling test block, or `unreachable` for CTFail).
emitTree : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  List CArm ->
  List String ->
  String ->
  String ->
  String ->
  Ref LTy ->
  CTree ->
  Unit
-- CTFail: the matrix path matched no row.  In a CHAINED single-clause tree
-- (emitClauseChain) this is "this clause's pattern didn't match" → resume the next
-- clause via `ftL`, the fallthrough label THREADED IN by the caller; with no next
-- clause (`""`) it is a genuine non-exhaustive-match abort.  A bare `unreachable`
-- here was UB (LLVM `ud2` → a
-- silent SIGTRAP, no output); call the noreturn abort the leaf's site names
-- (`emitFailTrap`: E-NONEXHAUSTIVE-MATCH or E-LET-REFUTE, located as the
-- interpreter's message is) before the `unreachable`, mirroring the div-by-zero
-- trap.  (The GUARD-chain half of "try the
-- next clause" is NOT this arm — that is the fall-through sentinel, lowered by
-- emitFallthrough from the label stamped into the node.)
--
-- `ftL` is a PLAIN PARAMETER, not ambient state (issue #354).  A
-- module-level Ref that four entry points save+NULL+restore makes "is the
-- fallthrough live here?" a whole-call-graph question — the exact shape that made the
-- fall-through sentinel branch to @mdk_oob instead of the next clause (a run≠build
-- miscompile, fixed 2026-07-13 by moving THAT label into the node).  Threading it makes
-- the answer local and the hazard structurally impossible: an entry point that means
-- "a miss here is a genuine abort" passes "" and cannot forget to restore.
emitTree e env roots arms occs0 slot endL ftL rty tr0 = go occs0 tr0
  where
    go _ (CTFail site) = match ftL
      "" => emitFailTrap e site
      lbl => emit e ("  br label %" ++ lbl)
    go _ (CTLeaf i) = emitLeaf e env roots arms i slot endL rty
    -- CTGuard i fail: arm i matched but is GUARDED.  Re-bind its pattern (like a
    -- leaf), evaluate its guards; all pass → eval the body (emitLeaf-style); any
    -- guard fails → branch to the `fail` subtree, which resumes the ordered match at
    -- the same column context `occs` (mirrors core_ir_eval's `cevalGuardedBody`).
    -- This CLOSES the historical CTGuard emitter gap — `compiler/` code on the native
    -- self-compile path no longer needs the guard-free convention for `CGBool`
    -- guards.  A refutable `p <- e` pattern guard stays a contained gap (not produced
    -- by current source); a bad arm index likewise.
    go occs (CTGuard i fail) = match leafArm e arms i
      Some (pat, guards, body, share) =>
        if allGuardsEmittable guards then
          emitGuardedArm
            e
            env
            roots
            arms
            occs
            pat
            guards
            body
            share
            fail
            slot
            endL
            ftL
            rty
        else
          gapU
            e
            "refutable pattern guard (`p <- e`) in a match arm (CTGuard) — not yet lowered"
          emit e ("  store i64 0, ptr " ++ slot)
          emit e ("  br label %" ++ endL)
      None =>
        gapU e "guarded arm index out of range (CTGuard)"
        emit e ("  store i64 0, ptr " ++ slot)
        emit e ("  br label %" ++ endL)
    go occs (CTDrop sub) = go (drop 1 occs) sub
    go occs (CTSwitch branches dft) =
      emitSwitch e env roots arms occs branches dft slot endL ftL rty

-- a terminal leaf: re-match the selected arm's ORIGINAL pattern against the leaf's
-- root word(s) — `roots` (the tree path guarantees it matches) to bind its
-- variables — emitting getelementptr loads for each field a `PVar` deconstructs —
-- then emit the body, store the result, and branch to the end block.
emitLeaf : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  List CArm ->
  Int ->
  String ->
  String ->
  Ref LTy ->
  Unit
emitLeaf e env roots arms i slot endL rty = match leafArm e arms i
  Some (pat, guards, body, share) =>
    let env2 = bindArm e env pat roots
    match share
      Some owner => orJoinEdge e env env2 arms owner body
      None => emitLeafBody e env2 body slot endL rty
  None => gapU e "decision arm index out of range"

-- A selected arm's body, as the active tail context descends it.
emitLeafBody : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  String ->
  String ->
  Ref LTy ->
  Unit
emitLeafBody e env body slot endL rty = match !e.gDispCtx
  GDispOn _ _ _ _ _ => emitGDispBody e env body
  GDispOff => match !e.trmcCtx
    TrmcOn _ _ _ _ _ _ => emitTrmcBody e env body
    TrmcOff => emitArmBody e env body slot endL rty

-- a guarded clause: re-match the arm pattern against `root` (a RANGE/`PRng` arm
-- canonicalizes to PWild in the matrix, so the tree routed here unconditionally
-- and the actual range comparison happens HERE — `emitRefutMatch` branches to
-- `failL` on no-match; an irrefutable pattern emits no test, preserving the
-- plain-`if`-guard case), run the guards (branching to `failL` on any failure),
-- and on all-pass eval the body into `slot`; then emit `failL` and the `fail`
-- subtree (resumes the match at the same column context `occs`).
emitGuardedArm : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  List CArm ->
  List String ->
  Pat ->
  List CGuard ->
  CExpr ->
  Option Int ->
  CTree ->
  String ->
  String ->
  String ->
  Ref LTy ->
  Unit
emitGuardedArm e env roots arms occs pat guards body share fail slot endL ftL rty =
  let failL = "guardfail" ++ intToString (freshLocal e)
  let env2 = emitRefutArm e env pat roots failL
  let env3 = emitGuardChain e env2 guards failL
  -- Under an ACTIVE TRMC loop the guarded arm's body is a TAIL leaf: descend it
  -- via emitTrmcBody (cons-into-dest+loop / plain-tail+loop / base+exit), exactly
  -- like emitLeaf's TrmcOn branch.  Value-emitting it here instead stored into
  -- `slot` and branched to the TAIL match's DEAD end block (`trmcdecend:` … loads
  -- then `unreachable`) — runtime UB, a SILENT MISCOMPILE (native returned `[]`/0
  -- where the interpreter and WasmGC returned the right list; wasm's tail engine
  -- always handled guards).  Fixture: test/stack_fixtures/guard_arm_trmc.mdk.
  match share
    Some owner => orJoinEdge e env env3 arms owner body
    None => emitLeafBody e env3 body slot endL rty
  emit e (failL ++ ":")
  emitTree e env roots arms occs slot endL ftL rty fail

-- [arms]' tree, under a scope of its own: a tree nested in one of its bodies
-- must not read the outer tree's shared arms.
emitTreeShared : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  List CArm ->
  List String ->
  String ->
  String ->
  String ->
  Ref LTy ->
  CTree ->
  Unit
emitTreeShared e env roots arms occs slot endL ftL rty tree =
  let saved = !e.orScope
  let owners = sharedArms arms tree
  let scope = OrScope { osOwners = owners, osJoins = [] }
  e.orScope := if omSize owners == 0 then None else Some scope
  emitTree e env roots arms occs slot endL ftL rty tree
  let joins = match !e.orScope
    Some sc => sc.osJoins
    None => []
  e.orScope := saved
  each (emitOrJoin e slot endL rty) joins

-- A join block: one `phi` per variable over the block's edges, then the body.
emitOrJoin : Emit -> String -> String -> Ref LTy -> OrJoin -> Unit
emitOrJoin e slot endL rty j =
  emit e (j.ojLabel ++ ":")
  let edges = reverseL j.ojEdges
  let env = orPhis e edges 0 (zip j.ojNames j.ojTys) j.ojEnv
  emitLeafBody e env j.ojBody slot endL rty

-- A tail-position arm can return directly from the enclosing native function
-- or hand its final callback to the VM. Value-position arms join at endL.
emitArmBody : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  String ->
  String ->
  Ref LTy ->
  Unit
emitArmBody e env body slot endL rty = match !e.clauseReturn
  JoinValue => emitArmValue e env body slot endL rty
  JoinRaw k =>
    let r = emitRawAs e env k body
    emit e "  store \{rawKindTy k} \{r}, ptr \{slot}"
    emit e ("  br label %" ++ endL)
  mode => emitTailArm e env mode body slot endL rty

emitArmValue : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  String ->
  String ->
  Ref LTy ->
  Unit
emitArmValue e env body slot endL rty =
  emitArmWord e (emitExpr e env body) slot endL rty

-- A nested decision shares the outer result slot. Prefix bindings and block
-- statements run in value position before their final expression.
emitTailArm : Emit ->
  OrdMap (String, LTy) ->
  ClauseReturn ->
  CExpr ->
  String ->
  String ->
  Ref LTy ->
  Unit
emitTailArm e env0 mode body0 slot endL rty = go env0 body0
  where
    go env (CIf c t f) =
      let (thenL, elseL) = emitTailIfHead e env c
      emit e (thenL ++ ":")
      go env t
      emit e (elseL ++ ":")
      go env f
    go env (CDecision scrut arms tree) =
      let (sv, _) = emitExpr e env scrut
      emitTreeShared e env [sv] arms [sv] slot endL "" rty tree
    go env (CLet recF pat e1 e2) =
      if letBinds recF pat e1 then
        go (bindLet e env recF pat e1 e2) e2
      else
        leaf env (CLet recF pat e1 e2)
    go env (CLetGroup binds body) = match bindLetGroup e env binds body
      Some env2 => go env2 body
      None => emitArmWord e (letGroupGap e) slot endL rty
    go env (CBlock stmts) = match lastStmtExpr stmts
      Some last => go (emitBlockInit e env stmts) last
      None => leaf env (CBlock stmts)
    go env body =
      let value _ = leaf env body
      match (mode, body)
        (NativeTail self, _) => emitTailLeaf e env self body value
        (VmTransfer, CApp _ _ _) => match vmTailOperands e env body
          Some (closure, arguments) =>
            emitTransferTo e "%out" body closure arguments
            emit e "  ret void"
          None => value ()
        (PackageTail self, CApp hd _ _) => match vmTailOperands e env body
          Some (closure, arguments) =>
            emitPackageTailCall e env self hd body closure arguments
          None => emitTailLeaf e env self body value
        _ => value ()
    -- a raw result has no slot to join in: each leaf returns it
    leaf env body = match mode
      NativeTail self if not (isRawWord (tailDefineRet self)) =>
        emitRet e env self body
      _ => emitArmValue e env body slot endL rty

vmTailOperands : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  Option (String, List String)
vmTailOperands e env (body@(CApp (CVar name _) args (CallSite mode _ _))) =
  match e.packageCallbacks
    Some callbacks if not (isLocal env name) =>
      if isExactCall mode
        && omLookup name callbacks.targets == Some (lengthS args) then
        Some (exportClosure e callbacks name, emitArgs e env args)
      else
        None
    _ => closureTailOperands e env body
vmTailOperands e env (body@(CApp (CMethod _ _) _ _)) =
  slotTailOperands e env body
vmTailOperands _ _ _ = None

-- emit the guard tests left-to-right: a `CGBool` tests a Bool (`True` = the word
-- 3) and branches to `failL` on failure, falling through on success; a
-- `CGBind p <- e` evaluates `e` and refutably matches `p` against it via
-- `emitRefutMatch` (an irrefutable `p` emits no test + just binds; a refutable
-- `Just x <- e` tests the discriminant and branches to `failL` on no-match — G5).
-- Returns the env extended by any `CGBind` bindings (visible to later guards +
-- the body).
emitGuardChain : Emit ->
  OrdMap (String, LTy) ->
  List CGuard ->
  String ->
  OrdMap (String, LTy)
emitGuardChain e env0 xs0 failL = go env0 xs0
  where
    go env [] = env
    go env ((CGBool g) :: rest) =
      let (bw, _) = emitExpr e env g
      let cmp = freshReg e
      emit e "  \{cmp} = icmp eq i64 \{bw}, 3"
      let pass = "guardok" ++ intToString (freshLocal e)
      emit e "  br i1 \{cmp}, label %\{pass}, label %\{failL}"
      emit e (pass ++ ":")
      go env rest
    go env ((CGBind p ex) :: rest) =
      let (v, _) = emitExpr e env ex
      let env2 = emitRefutMatch e env p v failL
      go env2 rest

-- a switch on the focus column (occs head): constructor-LIKE heads (named ADT
-- constructors HCon, built-in list HCons/HNil, and tuples HTuple) test a
-- DISCRIMINANT word (`loadDiscriminant`: an immediate nullary ctor's `ashr 1`
-- payload, or a boxed cell's loaded header — both the composite `cellTag`); int
-- literals test the immediate directly.  A homogeneous switch (the
-- matrix is either all-constructor-like or all-literal in a column), so the first
-- branch's head selects the test kind.  HCons/HNil/HTuple map to the same tag the
-- alloc site stamps (`cellTag` of "Cons"/"Nil"/"$tuple"), so a constructor
-- test reaches them with no special case beyond the name/arity (see conHeadInfo).
emitSwitch : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  List CArm ->
  List String ->
  List CTBranch ->
  CTree ->
  String ->
  String ->
  String ->
  Ref LTy ->
  Unit
emitSwitch e env roots arms [] _branches dft slot endL ftL rty =
  emitTree e env roots arms [] slot endL ftL rty dft
emitSwitch e env roots arms (_foc :: rest) [] dft slot endL ftL rty =
  emitTree e env roots arms rest slot endL ftL rty dft
emitSwitch e env roots arms (foc :: rest) (branches@((CTBranch (HLit _) _) :: _)) dft slot endL ftL rty =
  emitLitChain e env roots arms foc rest branches dft slot endL ftL rty
emitSwitch e env roots arms (_foc :: rest) ((CTBranch HUnit sub) :: _) _dft slot endL ftL rty =
  emitTree e env roots arms rest slot endL ftL rty sub
emitSwitch e env roots arms (foc :: rest) (branches@((CTBranch h _) :: _)) dft slot endL ftL rty =
  match conHeadInfo h
    Some _ =>
      let rep = switchDiscRep e branches
      let tagReg = discReg e rep foc
      let exh = switchIsExhaustive e (coveredCtorNames branches)
      emitConChain
        e
        env
        roots
        arms
        foc
        rest
        tagReg
        rep
        branches
        dft
        slot
        endL
        ftL
        rty
        exh
    None => gapSwitchHead e slot endL

-- the constructor-switch test chain: compare the discriminant register `tagReg`
-- (produced by `discReg` for `rep`) against the constant `discExpected` says
-- identifies each branch's constructor; on a match, descend with the matched
-- cell's fields as the new leading columns; on exhausting the branches, take the
-- default (focus dropped).
-- `exh` (`switchIsExhaustive`) proves the default is unreachable, but the default
-- is still emitted as a DEFINED abort rather than a bare `unreachable`: an
-- unreachable that control does reach is UB (LLVM `ud2` → a silent SIGTRAP, no
-- output), so the proof would have to be infallible to be worth the trade, and it
-- is derived from the constructor table rather than from the value in hand.  This
-- clause therefore matches `emitTree`'s own `ftL == ""` CTFail arm, and is where a
-- wrong roster answer is paid for in a loud abort (#2848).
emitConChain : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  List CArm ->
  String ->
  List String ->
  String ->
  DiscRep ->
  List CTBranch ->
  CTree ->
  String ->
  String ->
  String ->
  Ref LTy ->
  Bool ->
  Unit
-- Bound: a where-local go would take 15 parameters and captures, past the lambda-lift cap of six, so it would allocate a closure on every call.
-- lint-disable-next-line rule-threaded-invariant
emitConChain e env roots arms _ rest _ _ [] dft slot endL ftL rty exh
  | exh && ftL == "" = match dft
    CTFail site => emitFailTrap e site
    _ => emitTree e env roots arms rest slot endL ftL rty dft
  | otherwise = emitTree e env roots arms rest slot endL ftL rty dft
emitConChain e env roots arms foc rest tagReg rep ((CTBranch h sub) :: more) dft slot endL ftL rty exh =
  match conHeadInfo h
    Some (c, a) =>
      let cmp = freshReg e
      emit e "  \{cmp} = icmp eq i64 \{tagReg}, \{discExpected e rep c}"
      let n = intToString (freshLocal e)
      let yes = "conyes" ++ n
      let next = "connext" ++ n
      emit e "  br i1 \{cmp}, label %\{yes}, label %\{next}"
      emit e (yes ++ ":")
      let fields = ctorFieldWords e c foc a
      emitTree e env roots arms (fields ++ rest) slot endL ftL rty sub
      emit e (next ++ ":")
      emitConChain
        e
        env
        roots
        arms
        foc
        rest
        tagReg
        rep
        more
        dft
        slot
        endL
        ftL
        rty
        exh
    None =>
      gapU
        e
        "heterogeneous constructor switch (a column is all-constructor or all-literal)"
      emit e ("  store i64 0, ptr " ++ slot)
      emit e ("  br label %" ++ endL)

-- the literal-switch test chain: compare the focus immediate against each branch's
-- tagged-int constant; a literal head has arity 0, so a match descends with the
-- focus simply dropped (no field columns).
emitLitChain : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  List CArm ->
  String ->
  List String ->
  List CTBranch ->
  CTree ->
  String ->
  String ->
  String ->
  Ref LTy ->
  Unit
emitLitChain e env roots arms foc rest xs0 dft slot endL ftL rty = go xs0
  where
    go [] = emitTree e env roots arms rest slot endL ftL rty dft
    go ((CTBranch (HLit (LInt k)) sub) :: more) =
      -- Tag the pattern head with the SAME full-width lowering the value-construction
      -- path uses (emitLit): for |k| >= 2^61 the `k*2+1` tag overflows the emitter's own
      -- 63-bit Medaka Int and bakes a WRONG comparison constant (#759, an S0 wrong-arm
      -- miscompile). emitLit shifts at full i64 width via LLVM so the head can't wrap.
      let (kw, _) = emitLit e (LInt k)
      let cmp = freshReg e
      emit e "  \{cmp} = icmp eq i64 \{foc}, \{kw}"
      let n = intToString (freshLocal e)
      let yes = "lityes" ++ n
      let next = "litnext" ++ n
      emit e "  br i1 \{cmp}, label %\{yes}, label %\{next}"
      emit e (yes ++ ":")
      emitTree e env roots arms rest slot endL ftL rty sub
      emit e (next ++ ":")
      go more
    -- Char = immediate codepoint word (cp << 1) | 1 — same comparison shape as Int.
    go ((CTBranch (HLit (LChar c)) sub) :: more) =
      let cp = charCode (arrayGetUnsafe 0 (stringToChars c))
      let cmp = freshReg e
      emit e "  \{cmp} = icmp eq i64 \{foc}, \{intToString (cp * 2 + 1)}"
      let n = intToString (freshLocal e)
      let yes = "lityes" ++ n
      let next = "litnext" ++ n
      emit e "  br i1 \{cmp}, label %\{yes}, label %\{next}"
      emit e (yes ++ ":")
      emitTree e env roots arms rest slot endL ftL rty sub
      emit e (next ++ ":")
      go more
    -- String = boxed cell; equality via the @mdk_string_eq runtime helper, which
    -- returns a TAGGED Bool word (3 = True), so branch on `icmp eq i64 r, 3`.
    -- Materialize the literal operand the same way emitLit (LString _) does.
    go ((CTBranch (HLit (LString s)) sub) :: more) =
      let (lit, _) = emitLit e (LString s)
      let r = freshReg e
      emit e (rtLine e r "i64" "mdk_string_eq" (i64Ops [foc, lit]))
      let cmp = freshReg e
      emit e "  \{cmp} = icmp eq i64 \{r}, 3"
      let n = intToString (freshLocal e)
      let yes = "lityes" ++ n
      let next = "litnext" ++ n
      emit e "  br i1 \{cmp}, label %\{yes}, label %\{next}"
      emit e (yes ++ ":")
      emitTree e env roots arms rest slot endL ftL rty sub
      emit e (next ++ ":")
      go more
    go ((CTBranch (HLit (LFloat f)) sub) :: more) =
      let cmp = emitFloatLitEq e foc f
      let n = intToString (freshLocal e)
      let yes = "lityes" ++ n
      let next = "litnext" ++ n
      emit e "  br i1 \{cmp}, label %\{yes}, label %\{next}"
      emit e (yes ++ ":")
      emitTree e env roots arms rest slot endL ftL rty sub
      emit e (next ++ ":")
      go more
    go _ = gapU e "a literal switch head of an unexpected type"

-- single-clause TRMC body in TAIL position: descend CIf/CLet/CLetGroup/CBlock wrappers,
-- emit each leaf via the TRMC context (cons leaf or base leaf).  Mirrors
-- emitFnBody's descent but redirects the value leaves.  `trmcBodyOk` looks for the
-- self-calls below every one of these, whatever a let binds, so each is descended:
-- a wrapper emitted whole would keep its self-calls as calls (`emitTrmcLeaf`).
export
emitTrmcBody : Emit -> OrdMap (String, LTy) -> CExpr -> Unit
emitTrmcBody e env (CIf c t f) =
  let (cv, _) = emitExpr e env c
  let ci = untagInt e cv
  let cb = freshReg e
  emit e "  \{cb} = icmp ne i64 \{ci}, 0"
  let n = intToString (freshLocal e)
  let thenL = "trmcthen" ++ n
  let elseL = "trmcelse" ++ n
  emit e "  br i1 \{cb}, label %\{thenL}, label %\{elseL}"
  emit e (thenL ++ ":")
  emitTrmcBody e env t
  emit e (elseL ++ ":")
  emitTrmcBody e env f
emitTrmcBody e env (CLet recF pat rhs b) =
  if letBinds recF pat rhs then
    emitTrmcBody e (bindLet e env recF pat rhs b) b
  else
    emitTrmcLeaf e env (CLet recF pat rhs b)
emitTrmcBody e env (CLetGroup binds b) = match bindLetGroup e env binds b
  Some env2 => emitTrmcBody e env2 b
  None => emitTrmcLeaf e env (CLetGroup binds b)
emitTrmcBody e env (CBlock [CSExpr ex]) = emitTrmcBody e env ex
emitTrmcBody e env (CBlock (s :: rest@(_ :: _))) =
  emitTrmcBody e (emitBlockLead e env s rest) (CBlock rest)
-- A decision tree in tail position is walked as `emitDecision` walks one, but with
-- `e.trmcCtx` left in force, so each arm is a tail leaf of the loop.  Every leaf
-- branches to the loop's head or exit, so the slot and end label passed here belong to
-- a block nothing reaches.  The fallthrough label is "": a match that no arm accepts
-- aborts.
emitTrmcBody e env (CDecision scrut arms tree) =
  let (sv, _) = emitExpr e env scrut
  let slot = freshReg e
  emit e ("  " ++ slot ++ " = alloca i64")
  let endL = "trmcdecend" ++ intToString (freshLocal e)
  let rty = Ref LTInt
  emitTreeShared e env [sv] arms [sv] slot endL "" rty tree
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{slot}"
  emit e "  unreachable"

emitTrmcBody e env ex = emitTrmcLeaf e env ex

-- a TRMC tail leaf: an eligible ctor-tail conses into the destination + loops; a
-- bare plain-tail self-call (F3 — `None => self …`, no enclosing cons/ctor)
-- recomputes its args + loops with NO cell alloc + NO dest store (iterate on a
-- shorter list); any other leaf stores its value into the destination + exits.
emitTrmcLeaf : Emit -> OrdMap (String, LTy) -> CExpr -> Unit
emitTrmcLeaf e env ex = match !e.trmcCtx
  TrmcOff => emitValueRet e env ex
  TrmcOn self arity destSlot loopL exitL pslots =>
    if isCtorTail (isCtor e) (ctorArity e) self arity ex then
      emitTrmcCtor
        e
        env
        (ctorTailName ex)
        (ctorTailLeadFields ex)
        (consTailArgs ex)
        (ctorTailSelfIdx ex)
        destSlot
        loopL
        pslots
    else if isSelfSatApp self arity ex then
      emitTrmcTailCall e env ex loopL pslots
    else
      if not (selfFree self ex) then
        gapU e "a self-call is left inside the loop that replaces it"
      emitTrmcBase e env ex destSlot exitL

-- A bare self-call in tail position (`None => filterMap f xs`): the cons leaf without
-- its cell.  The next iteration fills the same destination.
emitTrmcTailCall : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  String ->
  List String ->
  Unit
emitTrmcTailCall e env ex loopL pslots =
  let args = match flattenApp ex []
    (_, as_) => as_
  let argOps = emitArgs e env args
  -- a dict-carrying (CDict-headed) self-call's args cover only the VALUE params;
  -- its leading dict slots are loop-invariant (identity-forwarded routes,
  -- trmc_analysis dictRoutesForwarded) — store into the LAST |args| slots only.
  trmcStoreParamSlots e (drop (lengthS pslots - lengthS argOps) pslots) argOps
  emit e ("  br label %" ++ loopL)

-- A constructor leaf: allocate the cell, store its other fields, link it into the
-- destination, make its self-call field (`selfIdx`) the next destination, store the
-- call's arguments into the parameter slots and branch to the loop's head.  The cell's
-- self-call field is 0 until the next iteration fills it: `@mdk_alloc_fields` leaves
-- a cell's words unspecified, and the collector follows no null word.
emitTrmcCtor : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  List CExpr ->
  Int ->
  String ->
  String ->
  List String ->
  Unit
emitTrmcCtor e _ "Some" _ _ _ _ _ _ =
  gapU e "a tail call under `Some`, which has no cell for it to fill"
emitTrmcCtor e env ctor leadFields args selfIdx destSlot loopL pslots =
  emitDestCell e destSlot (cellTag e ctor) (emitArgs e env leadFields) selfIdx
  let argOps = emitArgs e env args
  -- dict-carrying self-call: skip the loop-invariant leading dict slots (see
  -- emitTrmcTailCall); non-dict is |argOps| == |pslots| ⇒ drop 0.
  trmcStoreParamSlots e (drop (lengthS pslots - lengthS argOps) pslots) argOps
  emit e ("  br label %" ++ loopL)

-- base/other leaf: store the value into the current destination, branch to exit.
emitTrmcBase : Emit -> OrdMap (String, LTy) -> CExpr -> String -> String -> Unit
emitTrmcBase e env ex destSlot exitL =
  let (v, _) = emitExpr e env ex
  let d = freshReg e
  emit e "  \{d} = load ptr, ptr \{destSlot}"
  emit e "  store i64 \{v}, ptr \{d}"
  emit e ("  br label %" ++ exitL)

-- member-body TAIL descent.  Mirrors the shared detection's wrapper set EXACTLY
-- (dispLeavesOk: CIf / non-rec CLet PVar+PWild / CBlock / CDecision), so the
-- emit redirects precisely the leaves the detection sanctioned.  A CLetGroup is
-- deliberately NOT descended (the detection treats it as a leaf: base if
-- member-free, else the group was rejected).
export
emitGDispBody : Emit -> OrdMap (String, LTy) -> CExpr -> Unit
emitGDispBody e env (CIf c t f) =
  let (cv, _) = emitExpr e env c
  let ci = untagInt e cv
  let cb = freshReg e
  emit e "  \{cb} = icmp ne i64 \{ci}, 0"
  let n = intToString (freshLocal e)
  let thenL = "gdispthen" ++ n
  let elseL = "gdispelse" ++ n
  emit e "  br i1 \{cb}, label %\{thenL}, label %\{elseL}"
  emit e (thenL ++ ":")
  emitGDispBody e env t
  emit e (elseL ++ ":")
  emitGDispBody e env f
emitGDispBody e env (CLet False (PVar x _ bid) rhs b) =
  let vt = stampWord e bid (emitExpr e env rhs)
  emitGDispBody e (omInsert x vt env) b
emitGDispBody e env (CLet False PWild rhs b) =
  let _ = emitExpr e env rhs
  emitGDispBody e env b
emitGDispBody e env (CBlock stmts) = emitGDispBlock e env stmts
-- tail-position decision tree: keep `e.gDispCtx` LIVE across the tree (each arm
-- body is a redirected tail leaf via emitLeaf/emitGuardedArm), save+null the
-- fallthrough label (a non-exhaustive tail match's CTFail is a genuine abort).
-- The result slot + end label are a DEAD block (no leaf stores there under an
-- active group ctx) — the Stage-1 B-match precedent.
emitGDispBody e env (CDecision scrut arms tree) =
  let (sv, _) = emitExpr e env scrut
  let slot = freshReg e
  emit e ("  " ++ slot ++ " = alloca i64")
  let endL = "gdispdecend" ++ intToString (freshLocal e)
  let rty = Ref LTInt
  emitTreeShared e env [sv] arms [sv] slot endL "" rty tree
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{slot}"
  emit e "  unreachable"
emitGDispBody e env ex = emitGDispLeaf e env ex

-- block TAIL descent: emit the prefix statements exactly as emitBlock does, then
-- descend the final CSExpr.  The detection only sanctions blocks whose LAST
-- statement is a CSExpr (lastStmtExpr); any other tail form falls to the base
-- leaf (member-free by detection, so emitting it whole as a value is sound).
emitGDispBlock : Emit -> OrdMap (String, LTy) -> List CStmt -> Unit
emitGDispBlock e env [CSExpr ex] = emitGDispBody e env ex
emitGDispBlock e env (s :: rest@(_ :: _)) =
  emitGDispBlock e (emitBlockLead e env s rest) rest
emitGDispBlock e env stmts = emitGDispLeaf e env (CBlock stmts)

-- a group TAIL leaf.  Three classes, matching the detection's dispLeafOk:
--   • spine cons `<h1> :: … :: f <sat>` (f a member) — link the 1..N cells into
--     the dest in source order, then edge to `f`;
--   • bare saturated member call — edge to `f` (dest threads through untouched);
--   • anything else — a base value: close the dest + exit (emitTrmcBase; the
--     detection guarantees it references no member, so no member symbol — which
--     does not exist — can be emitted).
emitGDispLeaf : Emit -> OrdMap (String, LTy) -> CExpr -> Unit
emitGDispLeaf e env ex = match !e.gDispCtx
  GDispOff => emitValueRet e env ex
  GDispOn _ members uslots destSlot exitL => match gDispSpine e members ex
    Some (heads, f, routes, args) =>
      emitGDispCells e env heads destSlot
      emitGDispEdge e env f routes args uslots
    None => match dispCallee (canonFnName e) ex
      Some (f, routes, args) =>
        if contains f members
          && dispSaturates (gDispFnArity e f) routes args then
          emitGDispEdge e env f routes args uslots
        else
          emitGDispBase e env members ex destSlot exitL
      None => emitGDispBase e env members ex destSlot exitL

-- a leaf no member's block follows: the analysis found no edge below it either.
emitGDispBase : Emit ->
  OrdMap (String, LTy) ->
  List String ->
  CExpr ->
  String ->
  String ->
  Unit
emitGDispBase e env members ex destSlot exitL =
  if not
    (dispIsBaseLeaf
      (canonFnName e)
      (gDispIsFn e)
      (gDispFnArity e)
      members
      ex) then
    gapU e "a group call is left inside the loop that replaces it"
  emitTrmcBase e env ex destSlot exitL

-- Link a Cons cell for each peeled head into the destination, in source order.
emitGDispCells : Emit -> OrdMap (String, LTy) -> List CExpr -> String -> Unit
emitGDispCells e env xs0 destSlot = go xs0
  where
    go [] = ()
    go (h :: rest) =
      let hv = emitArgs e env [h]
      emitDestCell e destSlot (cellTag e "Cons") hv 1
      go rest

-- a sanctioned tail edge: recompute the callee's dictionary words and args into
-- fresh regs FIRST (either may read the current member's params), store them into the
-- shared slots
-- (positional, first arity_f slots), branch to the callee's entry block.  NO
-- call — the branch IS the loop edge.
emitGDispEdge : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Route ->
  List CExpr ->
  List String ->
  Unit
emitGDispEdge e env f routes args uslots =
  let dictWords = dictWordsOf e env routes
  let argOps = emitArgs e env args
  trmcStoreParamSlots e uslots (dictWords ++ argOps)
  emit e ("  br label %" ++ gDispLabel f)

-- emit a function body in TAIL position: every control path ends in a `ret`.
-- An `if` recurses into both arms (each arm is itself in tail position and rets);
-- a `let`, a `let`/`where` group or a block emits its bindings as the value
-- path does and passes tail position to its body; a `match` puts its arms in
-- tail position (`emitTailDecision`); a leaf is `emitTailLeaf`'s, and one that is
-- not a flagged tail call is computed as a value and returned.  `self` is the
-- enclosing define.  A `musttail` callee must not receive a pointer into the
-- caller's frame: every closure a let or group binds is an `@mdk_alloc` cell or
-- a constant global, never an `alloca`, so this is sound.
export
emitFnBody : Emit -> OrdMap (String, LTy) -> TailDefine -> CExpr -> Unit
emitFnBody e env0 self other0 = go env0 other0
  where
    go env (CIf c t f) =
      let (thenL, elseL) = emitTailIfHead e env c
      emit e (thenL ++ ":")
      go env t
      emit e (elseL ++ ":")
      go env f
    go env (CDecision scrut arms tree) =
      emitTailDecision e env self scrut arms tree
    go env (CLet recF pat e1 e2) =
      if letBinds recF pat e1 then
        go (bindLet e env recF pat e1 e2) e2
      else
        emitRet e env self (CLet recF pat e1 e2)
    go env (CLetGroup binds body) = match bindLetGroup e env binds body
      Some env2 => go env2 body
      None =>
        let (v, _) = letGroupGap e
        emitRawWordRet e (tailDefineRet self) v
    go env (CBlock stmts) = match lastStmtExpr stmts
      Some last => go (emitBlockInit e env stmts) last
      None => emitRet e env self (CBlock stmts)
    go env other = emitTailLeaf e env self other (_ => emitRet e env self other)

-- emit every statement of a block but the last, exactly as `emitBlock` does
-- (each one's scope is the rest of the block, the last statement included), and
-- return the env the last statement sees.
emitBlockInit : Emit ->
  OrdMap (String, LTy) ->
  List CStmt ->
  OrdMap (String, LTy)
emitBlockInit _ env [] = env
emitBlockInit _ env [_] = env
emitBlockInit e env (s :: rest) =
  emitBlockInit e (emitBlockLead e env s rest) rest

-- test a tail `if`'s condition and branch on it; returns the (then, else) block
-- labels, which the caller opens.
emitTailIfHead : Emit -> OrdMap (String, LTy) -> CExpr -> (String, String)
emitTailIfHead e env c =
  let (cv, _) = emitExpr e env c
  let ci = untagInt e cv
  let cb = freshReg e
  emit e "  \{cb} = icmp ne i64 \{ci}, 0"
  let n = intToString (freshLocal e)
  let thenL = "then" ++ n
  let elseL = "else" ++ n
  emit e "  br i1 \{cb}, label %\{thenL}, label %\{elseL}"
  (thenL, elseL)

-- a `match` in the tail position of the define `self`: `emitDecision`'s shape
-- (result slot, join block, load + `ret`), with the arms descended under
-- `e.clauseReturn` so a flagged tail call returns from its own leaf.
emitTailDecision : Emit ->
  OrdMap (String, LTy) ->
  TailDefine ->
  CExpr ->
  List CArm ->
  CTree ->
  Unit
emitTailDecision e env self scrut arms tree =
  let (sv, _) = emitExpr e env scrut
  let slot = freshReg e
  emit e ("  " ++ slot ++ " = alloca i64")
  let endL = "decend" ++ intToString (freshLocal e)
  let rty = Ref LTInt
  let saved = !e.clauseReturn
  e.clauseReturn := NativeTail self
  emitTreeShared e env [sv] arms [sv] slot endL "" rty tree
  e.clauseReturn := saved
  emit e (endL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{slot}"
  emitJoinedRet e self r

-- `emitClauseTree` for a define whose clause bodies are its tail position: the
-- leaves are descended under `e.clauseReturn` (see `emitArmBody`).
export
emitTailClauseTree : Emit ->
  OrdMap (String, LTy) ->
  TailDefine ->
  Int ->
  List (List Pat, CExpr) ->
  Loc ->
  Unit
emitTailClauseTree e env self arity clauses site =
  let saved = !e.clauseReturn
  e.clauseReturn := NativeTail self
  let word = emitClauseResult e env arity clauses "" site
  emitJoinedRet e self word
  e.clauseReturn := saved

-- A leaf in the tail position of the define `self`.  An application the
-- lowering flagged as the tail call (`isTailCall`) returns its result from the
-- leaf: an exact call of a statically known define calls it directly
-- (`directCallOperands`), one with surplus arguments calls it and applies the
-- closure it returns in tail position (`overCallOperands`), a call of `self` through its own closure word calls
-- `self` directly (`ownClosureOperands`), a dictionary call applies the
-- slot closure to its receiver and arguments, and the remaining leaves return their value.
-- Exact native calls use tailcc musttail; a dynamic closure tests its arity
-- before taking that path. A leaf that is not flagged is `orValue`'s.
emitTailLeaf : Emit ->
  OrdMap (String, LTy) ->
  TailDefine ->
  CExpr ->
  (Unit -> Unit) ->
  Unit
emitTailLeaf e env self ex orValue =
  if not (isTailCall ex) then
    orValue ()
  else match tailWorker e env self ex
    Some (sym, w, args) => emitWorkerTailCall e env sym w args
    None =>
      if isRawWord (tailDefineRet self) then
        emitWordTailLeaf e env self ex
      else
        emitRet e env self ex

emitWorkerTailCall : Emit ->
  OrdMap (String, LTy) ->
  String ->
  RawWorker ->
  List CExpr ->
  Unit
emitWorkerTailCall e env sym (RawWorker _ ks ret) args =
  let ops = emitRawArgs e env True ks args
  let ty = rawKindTy ret
  let r = freshReg e
  emit e "  \{r} = \{directCallWith e MustTailCall (Generated sym) ty ops}"
  emit e "  ret \{ty} \{r}"

-- a flagged tail call in a define that returns a word.
emitWordTailLeaf : Emit -> OrdMap (String, LTy) -> TailDefine -> CExpr -> Unit
emitWordTailLeaf e env self ex = match directCallOperands e env ex
  Some (sym, ops) => emitDirectTailCall e self sym ops
  None => match overCallOperands e env ex
    Some (sym, ops, extra) =>
      let (cw, _) = emitImplCallWith e NoTailCall sym ops LTInt
      emitApplyAnyRet e (packageCallSite e ex) cw extra
    None => match ownClosureOperands e env self ex
      Some ops =>
        emitDirectTailCall e self (tailDefineSym self) ("%clos" :: ops)
      None => match slotTailOperands e env ex
        Some (clos, ops) => emitApplyAnyRet e "0" clos ops
        None => match closureTailOperands e env ex
          Some (cw, ops) => emitApplyAnyRet e (packageCallSite e ex) cw ops
          None => match fileBoundArgs ex
            Some (mode, args) => emitFileBoundRet e mode (emitArgs e env args)
            None => emitValueRet e env ex

-- Classify before emitting operands so the value fallback neither repeats
-- effects nor bypasses builtin and worker lowering.
closureTailOperands : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  Option (String, List String)
closureTailOperands e env ex =
  let (hd, args, _) = appParts ex
  match hd
    CVar name _ =>
      if (isLocal env name || isGlobalValue e name)
        && not (isRuntimeBoundHead name)
        && name /= siteSentinelName
        && not (isRefCellName e name) then
        let (cw, _) = emitExpr e env hd
        Some (cw, emitArgs e env args)
      else
        None
    CDict name routes =>
      if isLocal env name then
        let ops = emitArgs e env args
        let (cw, _) = lookupVarG e env name
        Some (cw, dictWordsOf e env routes ++ ops)
      else
        None
    CMethod _ _ => None
    _ =>
      let (cw, _) = emitExpr e env hd
      Some (cw, emitArgs e env args)

-- The callee symbol and operand words of an exact application whose head is
-- statically known: a top-level function (one with no raw worker or `u64`
-- kernel for this call, which `emitApp` emits instead), a constrained one (its
-- dictionary words lead), or the impl entry an `RKey` route selects
-- (`emitMethod`'s choice).  None for any other application, emitting nothing.
--
-- #1101: only an application stamped `CallExact` passes every argument to the
-- define; an over- or under-application goes through `emitApp` in its own mode.
directCallOperands : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  Option (String, List String)
directCallOperands e env ex = match appParts ex
  (_, _, CallExact) => knownCallOperands e env ex
  _ => None

-- `directCallOperands` of an application with more arguments than its head has
-- parameters: the callee, the operands it takes, and the surplus ones.
overCallOperands : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  Option (String, List String, List String)
overCallOperands e env ex = match appParts ex
  (_, _, CallOver surplus) =>
    map
      ((sym, ops) =>
        let arity = lengthS ops - surplus
        (sym, take arity ops, drop arity ops))
      (knownCallOperands e env ex)
  _ => None

-- The callee and every operand word of an application of a known define.
knownCallOperands : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  Option (String, List String)
knownCallOperands e env ex =
  let (hd, args, _) = appParts ex
  match hd
    CVar fname0 _ =>
      let fname = canonFnName e fname0
      if not (isLocal env fname0)
        && isKnownFn e fname
        && hasArgs args
        && isNone (rawWorkerCall e fname (lengthS args)) then
        Some (LN.llvmName (LN.LUserFunction fname), emitArgs e env args)
      else
        None
    CDict fname routes =>
      if not (isLocal env fname)
        && isKnownFn e fname
        && listLen routes + lengthS args > 0 then
        let dictWords = dictWordsOf e env routes
        Some (
          LN.llvmName (LN.LUserFunction fname),
          dictWords ++ emitArgs e env args,
        )
      else
        None
    CMethod name (MethodEvidence iface siteArity (route@(RKey _ tag _ _)) implRoutes methRoutes) =>
      if hasArgs args then do
        ent <- implForSite e name iface tag siteArity
        let argOps = emitArgs e env args
        let dictRoutes =
          staticEntryDictRoutes
            e
            name
            ent
            (MethodEvidence iface siteArity route implRoutes methRoutes)
        let dictWords = dictWordsOf e env dictRoutes
        Some (implEntryFnName e name ent, dictWords ++ argOps)
      else
        None
    _ => None

-- The operand words, after `%clos`, of an exact call of `self` through its own
-- closure word: a let-group function or recursive lambda calling itself by
-- name, which its define binds to `%clos` (`emitGroupBindDefine`,
-- `emitRecLamDefine`).  The cell's code pointer is `self`, so the call can name
-- `self` directly.  A constrained local's dictionary words lead its arguments,
-- as `emitLocalDictApp` passes them.  None for any other application, emitting
-- nothing.
ownClosureOperands : Emit ->
  OrdMap (String, LTy) ->
  TailDefine ->
  CExpr ->
  Option (List String)
ownClosureOperands e env (TailDefine _ _ True _) ex =
  let (hd, args, mode) = appParts ex
  if not (isExactCall mode) then
    None
  else match hd
    CVar f _ => if isOwnClosure env f then Some (emitArgs e env args) else None
    CDict f routes =>
      if isOwnClosure env f then
        let argOps = emitArgs e env args
        Some (dictWordsOf e env routes ++ argOps)
      else
        None
    _ => None
ownClosureOperands _ _ _ _ = None

-- Compute [ex] and return it in the kind the define's result is returned as.  No
-- local is read after it, so a Float local that keeps its box hands on what its
-- slot holds.
emitRet : Emit -> OrdMap (String, LTy) -> TailDefine -> CExpr -> Unit
emitRet e env self ex = match tailDefineRet self
  RawWord => emitValueRet e env ex
  ret =>
    let r = match (ret, ex)
      (RawF64B, CVar x _) => match omLookup x env
        Some (reg, LTFloatS) => packFloat e (reg, loadBoxSlot e reg)
        _ => emitRawAs e env ret ex
      _ => emitRawAs e env ret ex
    emit e "  ret \{rawKindTy ret} \{r}"

emitValueRet : Emit -> OrdMap (String, LTy) -> CExpr -> Unit
emitValueRet e env ex =
  let (v, _) = emitExpr e env ex
  emit e ("  ret i64 " ++ v)

emitTuple : Emit -> OrdMap (String, LTy) -> List CExpr -> (String, LTy)
emitTuple e env es =
  let words = emitArgs e env es
  if allConstWords words then
    (emitConstDataCell e (cellTag e "$tuple") words, LTCon)
  else
    emitCtorAlloc e "$tuple" words

emitRecordCreate : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CField ->
  (String, LTy)
emitRecordCreate e env name fields =
  let words = emitFieldExprs e env fields
  if allConstWords words then
    (emitConstDataCell e (cellTag e name) words, LTCon)
  else
    emitCtorAlloc e name words

emitFieldAccess : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  String ->
  Int ->
  (String, LTy)
emitFieldAccess e env ex label ord =
  let (w, _) = emitExpr e env ex
  -- An unstamped `.value` is the `Ref` read, the cell's one word.
  if label == "value" && ord < 0 then
    let f = loadField e w 0
    (f, LTInt)
  else
    let f = loadField e w ord
    (f, LTInt)

emitRecordUpdate : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  List CField ->
  (String, LTy)
emitRecordUpdate e env recName base updates =
  let (bw, _) = emitExpr e env base
  let updatePairs = emitUpdatePairs e env updates
  let words = buildUpdateWords e bw (ctorArity e recName) updatePairs 0
  emitCtorAlloc e recName words

emitVariantUpdate : Emit ->
  OrdMap (String, LTy) ->
  String ->
  CExpr ->
  List CField ->
  (String, LTy)
emitVariantUpdate e env con base updates =
  let (bw, _) = emitExpr e env base
  let updatePairs = emitUpdatePairs e env updates
  let words = buildUpdateWords e bw (ctorArity e con) updatePairs 0
  emitCtorAlloc e con words

-- The `LlvmRefCell` family: `Ref` allocates a cell, `setRef` stores into one.
emitRefCellExtern : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List CExpr ->
  (String, LTy)
emitRefCellExtern e env "Ref" args = emitRefAlloc e env args
emitRefCellExtern e env _ args = emitSetRef e env args

emitRefAlloc : Emit -> OrdMap (String, LTy) -> List CExpr -> (String, LTy)
emitRefAlloc e env [x] =
  let (xw, _) = emitExpr e env x
  emitCtorAlloc e "$ref" [xw]
emitRefAlloc e _env _ = gapE e "Ref expects exactly 1 argument"

emitSetRef : Emit -> OrdMap (String, LTy) -> List CExpr -> (String, LTy)
emitSetRef e env [r, x] =
  let (rw, _) = emitExpr e env r
  let (xw, _) = emitExpr e env x
  let p = freshReg e
  emit e "  \{p} = inttoptr i64 \{rw} to ptr"
  let fp = freshReg e
  emit e "  \{fp} = getelementptr i8, ptr \{p}, i64 8"
  emit e "  store i64 \{xw}, ptr \{fp}"
  emitStoreBarrier e p xw
  ("1", LTInt)
emitSetRef e _env _ = gapE e "setRef expects exactly 2 arguments"

emitFieldExprs : Emit -> OrdMap (String, LTy) -> List CField -> List String
emitFieldExprs e env fields = go fields
  where
    go [] = []
    go ((CField _ _ ex) :: rest) =
      let (w, _) = emitExpr e env ex
      w :: go rest

-- (ordinal, word) per override, evaluated in list order; `core_ir_lower` has made
-- that the written order.
emitUpdatePairs : Emit ->
  OrdMap (String, LTy) ->
  List CField ->
  List (Int, String)
emitUpdatePairs e env fields = go fields
  where
    go [] = []
    go ((CField _ ord ex) :: rest) =
      let (w, _) = emitExpr e env ex
      (ord, w) :: go rest

-- CArray [e0, e1, …]: allocate a static-size array cell, emit each element,
-- store them as fields, return the cell pointer word.
emitArrayCreate : Emit -> OrdMap (String, LTy) -> List CExpr -> (String, LTy)
emitArrayCreate e env es =
  let words = emitArgs e env es
  emitArrayAlloc e (lengthS words) words

-- CRangeArray lo hi incl: compute count, alloc, fill with alloca-counter loop.
emitRangeArray : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  CExpr ->
  Bool ->
  (String, LTy)
emitRangeArray e env lo hi incl =
  let (lo_w, _) = emitExpr e env lo
  let (hi_w, _) = emitExpr e env hi
  let lo_raw = untagInt e lo_w
  let hi_raw = untagInt e hi_w
  let hi_adj =
    if incl then
      let r = freshReg e
      emit e "  \{r} = add i64 \{hi_raw}, 1"
      r
    else
      hi_raw
  let rawCount = freshReg e
  emit e "  \{rawCount} = sub i64 \{hi_adj}, \{lo_raw}"
  let empty = freshReg e
  emit e "  \{empty} = icmp sle i64 \{hi_adj}, \{lo_raw}"
  let count = freshReg e
  emit e "  \{count} = select i1 \{empty}, i64 0, i64 \{rawCount}"
  let p = emitArrayDynAlloc e count
  let n = intToString (freshLocal e)
  let condL = "rng_cond" ++ n
  let bodyL = "rng_body" ++ n
  let doneL = "rng_done" ++ n
  let ic = freshReg e
  emit e ("  " ++ ic ++ " = alloca i64")
  emit e ("  store i64 0, ptr " ++ ic)
  emit e ("  br label %" ++ condL)
  emit e (condL ++ ":")
  let iv = freshReg e
  emit e "  \{iv} = load i64, ptr \{ic}"
  let cmp = freshReg e
  emit e "  \{cmp} = icmp sge i64 \{iv}, \{count}"
  emit e "  br i1 \{cmp}, label %\{doneL}, label %\{bodyL}"
  emit e (bodyL ++ ":")
  let elem_sum = freshReg e
  emit e "  \{elem_sum} = add i64 \{lo_raw}, \{iv}"
  let elem_w = tagInt e elem_sum
  let off1 = freshReg e
  emit e "  \{off1} = add i64 \{iv}, 1"
  let off = freshReg e
  emit e "  \{off} = mul i64 \{off1}, 8"
  let fp = freshReg e
  emit e "  \{fp} = getelementptr i8, ptr \{p}, i64 \{off}"
  emit e "  store i64 \{elem_w}, ptr \{fp}"
  let iv2 = freshReg e
  emit e "  \{iv2} = add i64 \{iv}, 1"
  emit e "  store i64 \{iv2}, ptr \{ic}"
  emit e ("  br label %" ++ condL)
  emit e (doneL ++ ":")
  let w = freshReg e
  emit e "  \{w} = ptrtoint ptr \{p} to i64"
  (w, LTCon)

-- arrayMakeWith n f: INLINE INTRINSIC.  Allocates a dynamic array of `n` elements;
-- fills element i by calling the Medaka closure `f` with the tagged index `i`.
-- Shape mirrors emitRangeArray (alloca-counter loop) + emitIndirect (closure call).
-- No C extern; the closure is called directly from the emitted loop body.
emitArrayMakeWith : Emit -> OrdMap (String, LTy) -> List CExpr -> (String, LTy)
emitArrayMakeWith e env [nExpr, fExpr] =
  let (n_w, _) = emitExpr e env nExpr
  let (fw, _) = emitExpr e env fExpr
  let count = untagInt e n_w
  let p = emitArrayDynAlloc e count
  let n = intToString (freshLocal e)
  let condL = "mw_cond" ++ n
  let bodyL = "mw_body" ++ n
  let doneL = "mw_done" ++ n
  let ic = freshReg e
  emit e ("  " ++ ic ++ " = alloca i64")
  emit e ("  store i64 0, ptr " ++ ic)
  emit e ("  br label %" ++ condL)
  emit e (condL ++ ":")
  let iv = freshReg e
  emit e "  \{iv} = load i64, ptr \{ic}"
  let cmp = freshReg e
  emit e "  \{cmp} = icmp sge i64 \{iv}, \{count}"
  emit e "  br i1 \{cmp}, label %\{doneL}, label %\{bodyL}"
  emit e (bodyL ++ ":")
  let ti = tagInt e iv
  let elem = emitApplyAnyWith e NoTailCall "0" fw [ti]
  let off1 = freshReg e
  emit e "  \{off1} = add i64 \{iv}, 1"
  let off = freshReg e
  emit e "  \{off} = mul i64 \{off1}, 8"
  let ep = freshReg e
  emit e "  \{ep} = getelementptr i8, ptr \{p}, i64 \{off}"
  emit e "  store i64 \{elem}, ptr \{ep}"
  let iv2 = freshReg e
  emit e "  \{iv2} = add i64 \{iv}, 1"
  emit e "  store i64 \{iv2}, ptr \{ic}"
  emit e ("  br label %" ++ condL)
  emit e (doneL ++ ":")
  let w = freshReg e
  emit e "  \{w} = ptrtoint ptr \{p} to i64"
  (w, LTCon)
emitArrayMakeWith e _env _ = gapE e "arrayMakeWith takes two arguments"

-- CList [e0, e1, …, en]: right-fold to Cons cells, innermost first.
emitList : Emit -> OrdMap (String, LTy) -> List CExpr -> (String, LTy)
emitList e _ [] = emitCtorAlloc e "Nil" []
emitList e env xs =
  let words = emitListWords e env xs
  if allConstWords words then emitConstList e words else emitRtList e words

-- emit every element to its operand word, head-to-tail (same order as the original
-- recursive emitList's element emission).
emitListWords : Emit -> OrdMap (String, LTy) -> List CExpr -> List String
emitListWords e env exprs = go exprs
  where
    go [] = []
    go (x :: xs) =
      let (w, _) = emitExpr e env x
      w :: go xs

-- CRangeList lo hi incl: build an ascending list [lo…hi] (or [lo…<hi]) via a
-- back-to-front alloca-counter loop.  An alloca i64 `acc` holds the current
-- head pointer; a second alloca i64 `ic` holds the loop counter (count-1 downto 0).
emitRangeList : Emit ->
  OrdMap (String, LTy) ->
  CExpr ->
  CExpr ->
  Bool ->
  (String, LTy)
emitRangeList e env lo hi incl =
  let (lo_w, _) = emitExpr e env lo
  let (hi_w, _) = emitExpr e env hi
  let lo_raw = untagInt e lo_w
  let hi_raw = untagInt e hi_w
  let hi_adj =
    if incl then
      let r = freshReg e
      emit e "  \{r} = add i64 \{hi_raw}, 1"
      r
    else
      hi_raw
  let count = freshReg e
  emit e "  \{count} = sub i64 \{hi_adj}, \{lo_raw}"
  let (nil_w, _) = emitCtorAlloc e "Nil" []
  let acc = freshReg e
  emit e ("  " ++ acc ++ " = alloca i64")
  emit e "  store i64 \{nil_w}, ptr \{acc}"
  let ic = freshReg e
  emit e ("  " ++ ic ++ " = alloca i64")
  let im1 = freshReg e
  emit e "  \{im1} = sub i64 \{count}, 1"
  emit e "  store i64 \{im1}, ptr \{ic}"
  let n = intToString (freshLocal e)
  let condL = "rl_cond" ++ n
  let bodyL = "rl_body" ++ n
  let doneL = "rl_done" ++ n
  emit e ("  br label %" ++ condL)
  emit e (condL ++ ":")
  let iv = freshReg e
  emit e "  \{iv} = load i64, ptr \{ic}"
  let cmp = freshReg e
  emit e "  \{cmp} = icmp slt i64 \{iv}, 0"
  emit e "  br i1 \{cmp}, label %\{doneL}, label %\{bodyL}"
  emit e (bodyL ++ ":")
  let elem_raw = freshReg e
  emit e "  \{elem_raw} = add i64 \{lo_raw}, \{iv}"
  let elem_w = tagInt e elem_raw
  let tail_w = freshReg e
  emit e "  \{tail_w} = load i64, ptr \{acc}"
  let (cons_w, _) = emitCtorAlloc e "Cons" [elem_w, tail_w]
  emit e "  store i64 \{cons_w}, ptr \{acc}"
  let iv2 = freshReg e
  emit e "  \{iv2} = sub i64 \{iv}, 1"
  emit e "  store i64 \{iv2}, ptr \{ic}"
  emit e ("  br label %" ++ condL)
  emit e (doneL ++ ":")
  let r = freshReg e
  emit e "  \{r} = load i64, ptr \{acc}"
  (r, LTCon)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "isFallthroughSentinel" false) (mem "appParts" false) (mem "appSourceLoc" false) (mem "siteLiteralLoc" false) (mem "isExactCall" false) (mem "isTailCall" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "LlvmFamily" true) (mem "llvmFamily" false))))
(DUse false (UseGroup ("backend" "float_reads") ((mem "floatReads" false))))
(DUse false (UseGroup ("backend" "let_group_uses") ((mem "closureUses" false))))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "directLamOf" false) (mem "emitIndirectMode" false) (mem "indirectRetTy" false) (mem "emitImplCallWith" false) (mem "emitCallMode" false) (mem "emitApplyAnyWith" false) (mem "emitApplyAnyRet" false) (mem "storeArgv" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arg_dispatch") ((mem "emitMethodArgDispatch" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arith") ((mem "emitDivRem" false) (mem "intRawBitOp" false) (mem "emitW64Op" false) (mem "constNanFold" false) (mem "fenceFloatOperand" false) (mem "emitU64ArithW" false) (mem "u64Op" false) (mem "emitIntArithChecked" false) (mem "emitOverflowChecked" false) (mem "emitIntDivZeroChecked" false) (mem "emitDivZeroGuard" false) (mem "emitU64CmpW" false) (mem "w64Pred" false) (mem "u64Pred" false) (mem "emitValueCmp" false) (mem "emitValueEq" false) (mem "emitStrCmp" false) (mem "boolFromI1" false) (mem "emitW64Neg" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arrays") ((mem "emitArrayAlloc" false) (mem "emitArrayDynAlloc" false) (mem "loadFieldDyn" false) (mem "storeFieldDyn" false) (mem "emitRtList" false) (mem "emitConstList" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "tagInt" false) (mem "ensureFloatDot" false) (mem "boxFloat" false) (mem "boxU64" false) (mem "boxI64" false) (mem "boxW64" false) (mem "w64LTy" false) (mem "unboxU64" false) (mem "unboxFloat" false) (mem "tagW32" false) (mem "boxesHandedOn" false) (mem "loadBoxSlot" false) (mem "rawOfWord" false) (mem "wordOfRaw" false) (mem "tagU32" false) (mem "tagI32" false) (mem "untagU32" false) (mem "u32Const" false) (mem "copyDouble" false) (mem "openBoxSlot" false) (mem "unpackFloat" false) (mem "packFloat" false) (mem "emitRawWordRet" false) (mem "emitJoinedRet" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "wordCall" false) (mem "rtLine" false) (mem "i64Ops" false) (mem "symRef" false) (mem "sourceCallModifier" false) (mem "emitDirectTailCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "emitCtorAlloc" false) (mem "staticSomeWord" false) (mem "ctorFieldWords" false) (mem "loadTag" false) (mem "loadField" false) (mem "gapSwitchHead" false) (mem "discReg" false) (mem "discExpected" false) (mem "emitStoreBarrier" false) (mem "buildUpdateWords" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "sibPlaceholderEnv" false) (mem "KnotCell" true) (mem "knotPatch" false) (mem "emitClosureAllocPatch" false) (mem "argNames" false) (mem "emitClosureAlloc" false) (mem "emitConstClosure" false) (mem "removeStr" false) (mem "emitEtaClosure" false) (mem "etaArgEnv" false) (mem "etaArgVars" false) (mem "closureParamDecls" false) (mem "etaParamDecls" false) (mem "loadCaptures" false) (mem "liftedAdapterType" false) (mem "exportClosure" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctor_values") ((mem "emitCtorApp" false) (mem "emitCtorEtaClosure" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "isCtor" false) (mem "ctorArity" false) (mem "cellTag" false) (mem "conHeadInfo" false) (mem "switchIsExhaustive" false) (mem "coveredCtorNames" false) (mem "switchDiscRep" false) (mem "ctag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_dest") ((mem "emitDestCell" false) (mem "gDispIsFn" false) (mem "gDispFnArity" false) (mem "trmcStoreParamSlots" false) (mem "gDispLabel" false) (mem "gDispSpine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_dicts") ((mem "emitIntNumTest" false) (mem "emitDictApp" false) (mem "dictWordsOf" false) (mem "dictWordOfRoute" false))))
(DUse false (UseGroup ("backend" "llvm_emit_externs") ((mem "plannedArgument" false) (mem "isAnyExtern" false) (mem "isRefCellName" false) (mem "isConstantName" false) (mem "notAnExternFamily" false) (mem "ffiSigOf" false) (mem "ffiSymOf" false) (mem "isFfiExtern" false) (mem "ffiExternArity" false) (mem "externArity" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ffi") ((mem "ffiMarshalOut" false) (mem "ffiArrayCopyBack" false) (mem "ffiEmitCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "bareMethodDeclaredArity" false) (mem "implForSite" false) (mem "implEntryFnName" false) (mem "isImplMethod" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitConstantVar" false) (mem "emitLit" false) (mem "allConstWords" false) (mem "emitConstDataCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_methods") ((mem "emitMethod" false) (mem "emitMethodValue" false) (mem "emitDictValue" false) (mem "staticEntryDictRoutes" false) (mem "emitMethodEtaClosure" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ops") ((mem "isArithOp" false) (mem "isEqOp" false) (mem "intOp" false) (mem "floatOp" false) (mem "numOp" false) (mem "intPred" false) (mem "floatPred" false) (mem "isCmpOp" false))))
(DUse false (UseGroup ("backend" "llvm_emit_or_arms") ((mem "leafArm" false) (mem "orJoinEdge" false) (mem "orPhis" false) (mem "emitArmWord" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "implParamDecls" false) (mem "closParam" false) (mem "implParamEnv" false) (mem "ftClause" false) (mem "chainNextLabel" false) (mem "implScrutVars" false) (mem "clauseArm" false) (mem "implRows" false) (mem "paramEnv" false))))
(DUse false (UseGroup ("backend" "llvm_emit_patterns") ((mem "refutableCsLet" false) (mem "emitRefutableCsLet" false) (mem "allGuardsEmittable" false) (mem "bindArm" false) (mem "emitRefutArm" false) (mem "bindPattern" false) (mem "emitRefutMatch" false) (mem "emitFloatLitEq" false))))
(DUse false (UseGroup ("backend" "llvm_emit_raw_exprs") ((mem "staticIsU64" false) (mem "isW32Head" false) (mem "isTruncate32" false) (mem "mayBeFloat" false) (mem "isFloatLit" false) (mem "floatLetBudget" false) (mem "static32Kind" false) (mem "u64Escapes" false) (mem "isW64RawKernel" false) (mem "computesAsDouble" false) (mem "FloatCall" true) (mem "floatCallOf" false) (mem "floatComputes" false) (mem "argDoubles" false) (mem "floatVarReg" false) (mem "scalarTagIsFloat" false) (mem "scalarTagIsInt" false) (mem "isFloatFieldAccess" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "flattenConcat" false) (mem "letBinds" false) (mem "takeFnRun" false) (mem "clausesReads" false) (mem "clausePairs" false) (mem "hasArgs" false) (mem "clauseArity" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "isKnownFn" false) (mem "canonFnName" false) (mem "fnRetTy" false) (mem "rawWorkerRet" false) (mem "rawWorkerCall" false) (mem "rawWorkerReturning" false) (mem "rawWorkerReturning32" false) (mem "tailWorker" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "emitFallthrough" false) (mem "siteFtLabel" false) (mem "siteImm" false) (mem "siteOperand" false) (mem "emitSiteLiteral" false) (mem "emitTrapCall" false) (mem "emitFailTrap" false) (mem "packageCallSite" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "slotOf" false) (mem "loadSlot" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TrmcCtx" true) (mem "GDispCtx" true) (mem "gapE" false) (mem "gapU" false) (mem "gapEnv" false) (mem "TailDefine" true) (mem "ClauseReturn" true) (mem "PackageCallbacks" false) (mem "Emit" false) (mem "bufRef" false) (mem "lamsRef" false) (mem "OrScope" true) (mem "OrJoin" false) (mem "isOwnClosure" false) (mem "tailDefineSym" false) (mem "tailDefineRet" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "recordClosureResult" false) (mem "recordFloatClosureResult" false) (mem "patLTy" false) (mem "typeOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "beginDefine" false) (mem "endDefine" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false) (mem "closeDefine" false) (mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "fieldNameToLTy" false) (mem "LTy" true) (mem "isLocal" false) (mem "RawKind" true) (mem "RawWorker" true) (mem "rawKindOfHead" false) (mem "rawKindTy" false) (mem "isRawWord" false) (mem "isRaw32" false) (mem "sameRawKind" false) (mem "w32LocalLTy" false) (mem "isStrLTy" false) (mem "isU64LTy" false) (mem "isI64LTy" false) (mem "isLTUnknown" false) (mem "keepInEnv" false) (mem "envMergeL" false) (mem "dedupS" false) (mem "DiscRep" false) (mem "runtimeLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vars") ((mem "lookupVarG" false) (mem "stampWord" false) (mem "capWords" false) (mem "isGlobalValue" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vm_transfer") ((mem "emitPackageTailCall" false) (mem "fileBoundArgs" false) (mem "emitFileBoundRet" false) (mem "emitVmBridgeArguments" false) (mem "emitTransferTo" false) (mem "emitVmBridgeValue" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "llvm_vm_bridge") ((mem "tailsToExport" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeArgument" true) (mem "NativeResult" true) (mem "emitterCall" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "flattenApp" false) (mem "lengthS" false) (mem "freeVars" false) (mem "bindNames" false) (mem "isCtorTail" false) (mem "isSelfSatApp" false) (mem "selfFree" false) (mem "consTailArgs" false) (mem "ctorTailName" false) (mem "ctorTailLeadFields" false) (mem "ctorTailSelfIdx" false) (mem "dispIsBaseLeaf" false) (mem "dispCallee" false) (mem "dispSaturates" false) (mem "lastStmtExpr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "Route" true) (mem "Loc" false) (mem "BinderId" false) (mem "noDeclLoc" false) (mem "fixedWidthMask" false) (mem "isI32Head" false) (mem "isI64Head" false) (mem "isBoxed64Head" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "isGivenRooted" false) (mem "isRuntimeBoundHead" false) (mem "runtimeBoundKind" false) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CStmt" true) (mem "CArm" false) (mem "CGuard" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true) (mem "CallMode" true) (mem "CallSite" true) (mem "intNumTestName" false) (mem "siteSentinelName" false))))
(DUse false (UseGroup ("ir" "match_tree") ((mem "compileTree" false) (mem "patNeedsGuard" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "fieldExpr" false) (mem "patBinders" false))))
(DUse false (UseGroup ("ir" "match_decision") ((mem "sharedArms" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "mapWithIndex" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omSize" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "listLen" false) (mem "contains" false) (mem "filterList" false) (mem "anyList" false) (mem "startsWith" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "emitExpr" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitExpr" ((PVar "e") PWild (PCon "CLit" (PVar "l"))) (EApp (EApp (EVar "emitLit") (EVar "e")) (EVar "l")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "emitVar") (EVar "e")) (EVar "env")) (EVar "x")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitBin") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUn") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "x")) (EVar "tag")) (EVar "loc")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitIf") (EVar "e")) (EVar "env")) (EVar "c")) (EVar "t")) (EVar "f")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "emitLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "emitBlock") (EVar "e")) (EVar "env")) (EVar "stmts")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EApp (EVar "emitApp") (EVar "e")) (EVar "env")) (EVar "app")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "emitLam") (EVar "e")) (EVar "env")) (EVar "pats")) (EVar "body")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitDecision") (EVar "e")) (EVar "env")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "emitTuple") (EVar "e")) (EVar "env")) (EVar "es")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "emitRecordCreate") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "fields")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CFieldAccess" (PVar "ex") (PVar "label") PWild (PVar "ord"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitFieldAccess") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "label")) (EVar "ord")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "updates"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecordUpdate") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "base")) (EVar "updates")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "updates"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitVariantUpdate") (EVar "e")) (EVar "env")) (EVar "con")) (EVar "base")) (EVar "updates")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EApp (EApp (EVar "emitMethodValue") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "ev")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EApp (EApp (EVar "emitDictValue") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "emitArrayCreate") (EVar "e")) (EVar "env")) (EVar "es")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeArray") (EVar "e")) (EVar "env")) (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "emitList") (EVar "e")) (EVar "env")) (EVar "es")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CStatic" (PVar "x"))) (EApp (EApp (EApp (EVar "emitStaticData") (EVar "e")) (EVar "env")) (EVar "x")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeList") (EVar "e")) (EVar "env")) (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DFunDef false "emitExpr" ((PVar "e") PWild (PVar "other")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported Core IR node ")) (EApp (EVar "ctag") (EVar "other")))))
(DTypeSig false "emitStaticData" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CApp" (PCon "CVar" (PLit (LString "Some")) PWild) (PList (PVar "x")) PWild)) (ETuple (EApp (EVar "staticSomeWord") (EApp (EApp (EApp (EVar "staticWord") (EVar "e")) (EVar "env")) (EVar "x"))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c"))) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EVar "args"))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CTuple" (PVar "es"))) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "$tuple")))) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EVar "es"))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "emitConstList") (EVar "e")) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EVar "es"))))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PLit (LString "::")) (PVar "l") (PVar "r") PWild PWild)) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "Cons")))) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EListLit (EVar "l") (EVar "r")))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CRecord" (PVar "name") (PVar "fields"))) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "name"))) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "map") (EVar "fieldExpr")) (EVar "fields")))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PVar "leaf")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "leaf")))
(DTypeSig false "staticWord" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "staticWord" ((PVar "e") (PVar "env") (PVar "x")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitStaticData") (EVar "e")) (EVar "env")) (EVar "x"))))
(DTypeSig false "staticWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "staticWords" ((PVar "e") (PVar "env") (PVar "xs")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "staticWord") (EVar "e")) (EVar "env"))) (EVar "xs")))
(DTypeSig false "emitVar" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitVar" ((PVar "e") (PVar "env") (PVar "x")) (EIf (EBinOp "==" (EVar "x") (ELit (LString "True"))) (ETuple (ELit (LString "3")) (EVar "LTBool")) (EIf (EBinOp "==" (EVar "x") (ELit (LString "False"))) (ETuple (ELit (LString "1")) (EVar "LTBool")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "x")) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "x")) (EIf (EApp (EApp (EVar "isConstantName") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitConstantVar") (EVar "e")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "x"))) (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "x")) (EIf (EBinOp "==" (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "x")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "x")) (EListLit)) (EApp (EApp (EVar "emitCtorEtaClosure") (EVar "e")) (EVar "x"))) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitEtaClosure") (EVar "e")) (EVar "x")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "x"))) (EApp (EApp (EVar "emitEtaClosure") (EVar "e")) (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "x"))) (EIf (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitExternEtaClosure") (EVar "e")) (EVar "x")) (EIf (EApp (EApp (EVar "isFfiExtern") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitFfiEtaClosure") (EVar "e")) (EVar "x")) (EIf (EApp (EApp (EVar "isImplMethod") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitMethodEtaClosure") (EVar "e")) (EVar "x")) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "x")))))))))))))
(DTypeSig false "emitStrExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitStrExtern" ((PVar "e") (PVar "env") (PLit (LString "stringLength")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "cpp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cpp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 16"))))) (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "cpp"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "n")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: stringLength takes one argument"))))))
(DFunDef false "emitStrExtern" ((PVar "e") (PVar "env") (PLit (LString "stringByteLength")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "bp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "bp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "bp"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "n")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: stringByteLength takes one argument"))))))
(DFunDef false "emitStrExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitPlannedNative") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args")))
(DTypeSig false "emitNumExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitNumExtern" ((PVar "e") (PVar "env") (PLit (LString "intToFloat")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = sitofp i64 "))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " to double"))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "r")) (EVar "LTFloat"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: intToFloat takes exactly one argument"))))))
(DFunDef false "emitNumExtern" ((PVar "e") (PVar "env") (PLit (LString "floatToInt")) (PList (PVar "a"))) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "llvm.fptosi.sat.i64.f64"))) (EListLit (ETuple (ELit (LString "double")) (EVar "d")))))) (DoLet false false (PVar "hi") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " = icmp sgt i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 4611686018427387903"))))) (DoLet false false (PVar "rhi") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "rhi"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ", i64 4611686018427387903, i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (DoLet false false (PVar "lo") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " = icmp slt i64 "))) (EApp (EVar "$core.display") (EVar "rhi"))) (ELit (LString ", -4611686018427387904"))))) (DoLet false false (PVar "rlo") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "rlo"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ", i64 -4611686018427387904, i64 "))) (EApp (EVar "$core.display") (EVar "rhi"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "rlo")) (EVar "LTInt")))))
(DFunDef false "emitNumExtern" (PWild PWild (PLit (LString "floatToInt")) PWild) (EApp (EVar "panic") (ELit (LString "llvm: floatToInt takes exactly one argument"))))
(DFunDef false "emitNumExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitPlannedNative") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args")))
(DTypeSig false "plannedOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "NativeArgument")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "plannedOperands" ((PVar "e") (PVar "env") (PVar "kinds") (PVar "args")) (ELetGroup ((lgb "operand" (clause ((PTuple (PCon "UnboxFloat") (PVar "a"))) (ETuple (ELit (LString "double")) (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "a")))) (clause ((PTuple (PVar "kind") (PVar "a"))) (EApp (EApp (EVar "plannedArgument") (EVar "e")) (ETuple (EVar "kind") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a")))))))) (EApp (EApp (EVar "map") (EVar "operand")) (EApp (EApp (EVar "zip") (EVar "kinds")) (EVar "args")))))
(DTypeSig false "emitPlannedNative" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitPlannedNative" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EMatch (EApp (EVar "emitterCall") (EVar "name")) (arm (PCon "Err" (PVar "fault")) () (EApp (EApp (EVar "gapE") (EVar "e")) (EApp (EVar "display") (EVar "fault")))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "missing native call plan for ")) (EVar "name")))) (arm (PCon "Ok" (PCon "Some" (PVar "plan"))) () (EIf (EBinOp "/=" (EApp (EVar "lengthS") (EVar "args")) (EFieldAccess (EFieldAccess (EVar "plan") "shape") "loweredCoreArity")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "native call arity mismatch for ")) (EVar "name"))) (EBlock (DoLet false false (PVar "arguments") (EApp (EApp (EApp (EApp (EVar "plannedOperands") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "plan") "arguments")) (EVar "args"))) (DoLet false false (PVar "ty") (EApp (EApp (EApp (EVar "option") (EVar "LTCon")) (ELam ((PVar "value")) (EVar "value"))) (EApp (EVar "fieldNameToLTy") (EFieldAccess (EFieldAccess (EVar "plan") "shape") "resultHead")))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "result") (arm (PCon "ReturnNever") () (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "nonreturning native calls require abort lowering")))) (arm (PCon "ReturnUnit") () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EFieldAccess (EVar "plan") "symbol")) (EVar "arguments")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit"))))) (arm (POr (PCon "ReturnWord") (PCon "TagInt") (PCon "WrapInt") (PCon "BoxFloat")) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "result")) (EIf (EBinOp "==" (EFieldAccess (EVar "plan") "result") (EVar "BoxFloat")) (ELit (LString "double")) (ELit (LString "i64")))) (EFieldAccess (EVar "plan") "symbol")) (EVar "arguments")))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "result") (arm (POr (PCon "TagInt") (PCon "WrapInt")) () (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "result")) (EVar "ty"))) (arm (PCon "BoxFloat") () (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "result")) (EVar "LTFloat"))) (arm PWild () (ETuple (EVar "result") (EVar "ty"))))))))))))))
(DTypeSig false "emitAbortExtern" (TyFun (TyCon "Loc") (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitAbortExtern" (PWild (PVar "e") (PVar "env") (PLit (LString "panicAt")) (PList (PVar "site") (PVar "msg"))) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EListLit (EVar "msg"))) (arm (PList (PVar "m")) () (EBlock (DoLet false false (PVar "raw") (EMatch (EApp (EVar "siteLiteralLoc") (EVar "site")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l"))) (arm (PCon "None") () (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "site"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_panic"))) (EListLit (EVar "m"))) (EVar "raw"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: emitAbortExtern: panicAt takes a site and a message"))))))
(DFunDef false "emitAbortExtern" ((PVar "loc") (PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EIf (EBinOp "==" (EVar "name") (ELit (LString "indexError"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_oob_msg"))) (EListLit (EVar "a"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))) (EIf (EBinOp "==" (EVar "name") (ELit (LString "indexErrorAt"))) (EBlock (DoLet false false (PVar "idx_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_oob_at"))) (EListLit (EVar "idx_raw"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))) (EBlock (DoExpr (EIf (EBinOp "==" (EVar "name") (ELit (LString "panic"))) (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_panic"))) (EListLit (EVar "a"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_exit"))) (EApp (EVar "i64Ops") (EListLit (EVar "a"))))))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit"))))))) (arm (PList (PVar "a") (PVar "b")) () (EIf (EBinOp "==" (EVar "name") (ELit (LString "sliceError"))) (EBlock (DoLet false false (PVar "lo_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoLet false false (PVar "hi_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_slice_oob"))) (EListLit (EVar "lo_raw") (EVar "hi_raw"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))) (EIf (EBinOp "==" (EVar "name") (ELit (LString "indexErrorAtSite"))) (EBlock (DoLet false false (PVar "idx_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_oob_at"))) (EListLit (EVar "idx_raw"))) (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: emitAbortExtern: ")) (EVar "name")) (ELit (LString " takes two arguments"))))))) (arm PWild () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: emitAbortExtern: ")) (EVar "name")) (ELit (LString " bad arity")))))))
(DTypeSig false "emitArrIntrinsic" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitArrIntrinsic" ((PVar "e") (PVar "env") (PLit (LString "arrayLength")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "arr")) () (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EApp (EApp (EVar "loadTag") (EVar "e")) (EVar "arr"))) (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: arrayLength takes one argument"))))))
(DFunDef false "emitArrIntrinsic" ((PVar "e") (PVar "env") (PLit (LString "arrayGetUnsafe")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "i") (PVar "arr")) () (EBlock (DoLet false false (PVar "idx_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "i"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "loadFieldDyn") (EVar "e")) (EVar "arr")) (EVar "idx_raw")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: arrayGetUnsafe takes two arguments"))))))
(DFunDef false "emitArrIntrinsic" ((PVar "e") (PVar "env") (PLit (LString "arraySetUnsafe")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "i") (PVar "x") (PVar "arr")) () (EBlock (DoLet false false (PVar "idx_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "i"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeFieldDyn") (EVar "e")) (EVar "arr")) (EVar "idx_raw")) (EVar "x"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: arraySetUnsafe takes three arguments"))))))
(DFunDef false "emitArrIntrinsic" ((PVar "e") PWild (PVar "name") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported array intrinsic ")) (EVar "name"))))
(DTypeSig false "emitCharExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitCharExtern" ((PVar "e") (PVar "env") (PLit (LString "charCode")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (ETuple (EVar "a") (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: charCode takes one argument"))))))
(DFunDef false "emitCharExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitPlannedNative") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args")))
(DTypeSig false "emitNetExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitNetExtern" ((PVar "e") (PVar "env") (PLit (LString "socketFd")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "s")) () (ETuple (EVar "s") (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: socketFd takes one argument"))))))
(DFunDef false "emitNetExtern" ((PVar "e") (PVar "env") (PLit (LString "listenSocketFd")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "s")) () (ETuple (EVar "s") (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: listenSocketFd takes one argument"))))))
(DFunDef false "emitNetExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitPlannedNative") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args")))
(DTypeSig false "emitVmExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitVmExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EBlock (DoLet false true (PVar "call") (ELam ((PVar "arity")) (ELam ((PVar "expected")) (ELam ((PVar "symbol")) (EIf (EBinOp "/=" (EApp (EVar "length") (EVar "args")) (EVar "arity")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " takes "))) (EVar "expected"))) (EBlock (DoLet false false (PVar "operands") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoLet false false (PVar "result") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "result")) (ELit (LString "i64"))) (EVar "symbol")) (EApp (EVar "i64Ops") (EVar "operands"))))) (DoExpr (ETuple (EVar "result") (EVar "LTCon"))))))))) (DoExpr (EMatch (EVar "name") (arm (PLit (LString "vmOpenSession")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 1))) (ELit (LString "one argument"))) (ELit (LString "mdk_vm_open_session")))) (arm (PLit (LString "vmLoadInput")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "loadsObjects")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "call") (ELit (LInt 3))) (ELit (LString "three arguments"))) (ELit (LString "mdk_vm_load_input")))))) (arm (PLit (LString "vmRunValue")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_run_value")))) (arm (PLit (LString "vmReadBinding")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_read_binding")))) (arm (PLit (LString "vmValueScalar")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_value_scalar")))) (arm (PLit (LString "vmLoadObject")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "loadsObjects")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_load_object")))))) (arm (PLit (LString "vmPackageInterface")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 1))) (ELit (LString "one argument"))) (ELit (LString "mdk_vm_package_interface")))) (arm (PLit (LString "vmRunInt")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_run_int")))) (arm (PLit (LString "vmRunScalar")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 3))) (ELit (LString "three arguments"))) (ELit (LString "mdk_vm_run_scalar")))) (arm (PLit (LString "vmExecuteReported")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "loadsObjects")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "call") (ELit (LInt 7))) (ELit (LString "seven arguments"))) (ELit (LString "mdk_vm_execute_reported")))))) (arm PWild () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported VM extern ")) (EVar "name"))))))))
(DTypeSig false "emitBitBin" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitBitBin" ((PVar "e") (PVar "env") (PVar "sym") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a") (PVar "b")) () (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "b"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EVar "sym")) (EApp (EVar "i64Ops") (EListLit (EVar "x") (EVar "y")))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "r")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: ")) (EVar "sym")) (ELit (LString " takes two arguments")))))))
(DTypeSig false "emitBitExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitBitExtern" ((PVar "e") (PVar "env") (PVar "name0") (PVar "args")) (ELetGroup ((lgb "go" (clause ((PLit (LString "bitAnd"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_bit_and"))) (EVar "args"))) (clause ((PLit (LString "bitOr"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_bit_or"))) (EVar "args"))) (clause ((PLit (LString "bitXor"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_bit_xor"))) (EVar "args"))) (clause ((PLit (LString "shiftLeft"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_shift_left"))) (EVar "args"))) (clause ((PLit (LString "shiftRight"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_shift_right"))) (EVar "args"))) (clause ((PLit (LString "intBitAnd"))) (EApp (EVar "go") (ELit (LString "bitAnd")))) (clause ((PLit (LString "intBitOr"))) (EApp (EVar "go") (ELit (LString "bitOr")))) (clause ((PLit (LString "intBitXor"))) (EApp (EVar "go") (ELit (LString "bitXor")))) (clause ((PLit (LString "intShiftLeft"))) (EApp (EVar "go") (ELit (LString "shiftLeft")))) (clause ((PLit (LString "intShiftRight"))) (EApp (EVar "go") (ELit (LString "shiftRight")))) (clause ((PLit (LString "intBitNot"))) (EApp (EVar "go") (ELit (LString "bitNot")))) (clause ((PLit (LString "bitNot"))) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_bit_not"))) (EApp (EVar "i64Ops") (EListLit (EVar "x")))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "r")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: bitNot takes one argument")))))) (clause ((PVar "name")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported bit extern ")) (EVar "name")))))) (EApp (EVar "go") (EVar "name0"))))
(DTypeSig false "emitFixedWidthTruncate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitFixedWidthTruncate" ((PVar "e") (PVar "env") (PVar "mask") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "taggedMask") (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "mask") (ELit (LInt 2))) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "taggedMask"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: a fixed-width truncation takes one argument"))))))
(DTypeSig false "emitFixedWidthExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u8Truncate")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitFixedWidthTruncate") (EVar "e")) (EVar "env")) (ELit (LInt 255))) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u16Truncate")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitFixedWidthTruncate") (EVar "e")) (EVar "env")) (ELit (LInt 65535))) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u32Truncate")) (PList (PVar "a"))) (ETuple (EApp (EApp (EVar "tagU32") (EVar "e")) (EApp (EApp (EApp (EVar "u32TruncateRaw") (EVar "e")) (EVar "env")) (EVar "a"))) (EVar "LTInt")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u32Truncate")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitFixedWidthTruncate") (EVar "e")) (EVar "env")) (ELit (LInt 4294967295))) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "i32Truncate")) (PList (PVar "a"))) (ETuple (EApp (EApp (EVar "tagI32") (EVar "e")) (EApp (EApp (EApp (EVar "u32TruncateRaw") (EVar "e")) (EVar "env")) (EVar "a"))) (EVar "LTInt")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u8ToInt")) (PVar "args")) (EApp (EApp (EApp (EVar "emitFixedWidthToInt") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u16ToInt")) (PVar "args")) (EApp (EApp (EApp (EVar "emitFixedWidthToInt") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u32ToInt")) (PVar "args")) (EApp (EApp (EApp (EVar "emitFixedWidthToInt") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "i32ToInt")) (PVar "args")) (EApp (EApp (EApp (EVar "emitFixedWidthToInt") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") PWild (PVar "name") (PVar "args")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no fixed-width lowering of ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " at "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "args"))))) (ELit (LString " arguments")))))
(DTypeSig false "emitFixedWidthToInt" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitFixedWidthToInt" ((PVar "e") (PVar "env") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (ETuple (EVar "a") (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: a fixed-width widening takes one argument"))))))
(DTypeSig false "emitU64Extern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitU64Extern" ((PVar "e") (PVar "env") (PLit (LString "u64TruncateToInt")) (PList (PVar "a"))) (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (EVar "LTInt")))
(DFunDef false "emitU64Extern" (PWild PWild (PLit (LString "u64TruncateToInt")) PWild) (EApp (EVar "panic") (ELit (LString "llvm: u64TruncateToInt takes one argument"))))
(DFunDef false "emitU64Extern" ((PVar "e") (PVar "env") (PLit (LString "i64FromBits")) (PVar "args")) (ETuple (EApp (EApp (EVar "boxI64") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitU64Kernel") (EVar "e")) (EVar "env")) (ELit (LString "i64FromBits"))) (EVar "args"))) (EVar "LTI64")))
(DFunDef false "emitU64Extern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (ETuple (EApp (EApp (EVar "boxU64") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitU64Kernel") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args"))) (EVar "LTU64")))
(DTypeSig false "emitU64Raw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EIf (EBinOp "&&" (EApp (EVar "isBoxed64Head") (EVar "tag")) (EApp (EVar "isArithOp") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64RawArith") (EVar "e")) (EVar "env")) (EApp (EVar "isI64Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site")) (EIf (EVar "otherwise") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CVar" (PVar "x") (PVar "a"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTU64U"))) () (EVar "reg")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitU64RawApp") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "a"))) (ETuple (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "a")) (EListLit))))))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawIf") (EVar "e")) (EVar "env")) (EVar "RawU64")) (EVar "c")) (EVar "t")) (EVar "f")))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "emitRawBlock") (EVar "e")) (EVar "env")) (EVar "RawU64")) (EVar "stmts")))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") (PVar "a") (PVar "bid")) (PVar "e1") (PVar "e2"))) (EMatch (EVar "e1") (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "a")) (EVar "bid"))) (EVar "e1")) (EVar "e2")))))) (arm PWild () (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (EVar "e2")))))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PVar "ex")) (EApp (EApp (EApp (EApp (EVar "emitU64RawApp") (EVar "e")) (EVar "env")) (EVar "ex")) (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit))))
(DTypeSig false "emitU64RawApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))) (TyCon "String"))))))
(DFunDef false "emitU64RawApp" ((PVar "e") (PVar "env") (PVar "ex") (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isW64RawKernel") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EApp (EVar "lengthS") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")))) (EApp (EApp (EApp (EApp (EVar "emitU64Kernel") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EVar "args")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "RawU64")) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "w"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCall") (EVar "e")) (EVar "NoTailCall")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "emitU64RawApp" ((PVar "e") (PVar "env") (PVar "ex") PWild) (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))
(DTypeSig false "emitRawWorkerCall" (TyFun (TyCon "Emit") (TyFun (TyCon "CallModifier") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "RawWorker") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String"))))))))
(DFunDef false "emitRawWorkerCall" ((PVar "e") (PVar "modifier") (PVar "env") (PVar "sym") (PCon "RawWorker" PWild (PVar "ks") (PVar "r")) (PVar "args")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EApp (EApp (EVar "emitRawArgs") (EVar "e")) (EVar "env")) (EVar "False")) (EVar "ks")) (EVar "args"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "modifier")) (EApp (EVar "Generated") (EVar "sym"))) (EApp (EVar "rawKindTy") (EVar "r"))) (EVar "ops"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EVar "res"))))
(DTypeSig false "emitRawArgs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "emitRawArgs" ((PVar "e") (PVar "env") (PVar "last") (PVar "kinds0") (PVar "args0")) (ELetGroup ((lgb "handed" (clause () (EIf (EVar "last") (EApp (EApp (EApp (EVar "boxesHandedOn") (EVar "env")) (EVar "kinds0")) (EVar "args0")) (EListLit)))) (lgb "once" (clause ((PVar "x")) (EBinOp "==" (EApp (EVar "lengthS") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "handed"))) (ELit (LInt 1))))) (lgb "go" (clause ((PCons (PCon "RawF64B") (PVar "ks")) (PCons (PCon "CVar" (PVar "x") PWild) (PVar "rest"))) (EIf (EApp (EVar "once") (EVar "x")) (EBlock (DoLet false false (PVar "reg") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "fst")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")))) (DoExpr (EBinOp "::" (ETuple (ELit (LString "double")) (EVar "reg")) (EBinOp "::" (ETuple (ELit (LString "slot")) (EVar "reg")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PCon "RawF64B") (PVar "ks")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "w")) (EApp (EApp (EApp (EVar "emitFloatPair") (EVar "e")) (EVar "env")) (EVar "a"))) (DoExpr (EBinOp "::" (ETuple (ELit (LString "double")) (EVar "d")) (EBinOp "::" (ETuple (ELit (LString "i64")) (EVar "w")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "rest"))))))) (clause ((PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "op") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "a"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "rawKindTy") (EVar "k")) (EVar "op")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "rest")))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "ty") (PVar "op"))) (EIf (EBinOp "==" (EVar "ty") (ELit (LString "slot"))) (ETuple (ELit (LString "i64")) (EApp (EApp (EVar "loadBoxSlot") (EVar "e")) (EVar "op"))) (ETuple (EVar "ty") (EVar "op"))))) (EApp (EApp (EVar "go") (EVar "kinds0")) (EVar "args0")))))
(DTypeSig false "emitRawFlow" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "emitRawFlow" ((PVar "e") (PVar "env") (PVar "k") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawIf") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "c")) (EVar "t")) (EVar "f"))))
(DFunDef false "emitRawFlow" ((PVar "e") (PVar "env") (PVar "k") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "emitRawBlock") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "stmts"))))
(DFunDef false "emitRawFlow" ((PVar "e") (PVar "env") (PVar "k") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EVar "Some") (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))))
(DFunDef false "emitRawFlow" (PWild PWild PWild (PCon "CLet" PWild PWild (PCon "CLam" PWild PWild) PWild)) (EVar "None"))
(DFunDef false "emitRawFlow" ((PVar "e") (PVar "env") (PVar "k") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "e1") (PVar "e2"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (EVar "k")) (EVar "e2"))))
(DFunDef false "emitRawFlow" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "emitRawIf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "String"))))))))
(DFunDef false "emitRawIf" ((PVar "e") (PVar "env") (PVar "k") (PVar "c") (PVar "t") (PVar "f")) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "rawKindTy") (EVar "k"))) (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "then")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "else")) (EVar "n"))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "end")) (EVar "n"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString " = alloca "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoLet false false (PVar "tv") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "tv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoLet false false (PVar "fv") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "fv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitRawBlock" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "String"))))))
(DFunDef false "emitRawBlock" ((PVar "e") (PVar "env0") (PVar "k") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "ex"))) (clause ((PVar "env") (PCons (PVar "s") (PVar "rest"))) (EMatch (EVar "rest") (arm (PList) () (EApp (EApp (EApp (EVar "rawOfWord") (EVar "e")) (EVar "k")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitBlockLast") (EVar "e")) (EVar "env")) (EVar "s"))))) (arm PWild () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EVar "rest"))))) (clause (PWild (PList)) (EApp (EApp (EApp (EVar "rawOfWord") (EVar "e")) (EVar "k")) (EApp (EVar "fst") (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "empty block")))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitRawAs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyCon "String"))))))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawU64") (PVar "a")) (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawU32") (PVar "a")) (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawI32") (PVar "a")) (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawF64") (PVar "a")) (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawF64B") (PVar "a")) (EMatch (EApp (EApp (EApp (EApp (EVar "emitRawFlow") (EVar "e")) (EVar "env")) (EVar "RawF64B")) (EVar "a")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EApp (EApp (EVar "packFloat") (EVar "e")) (EApp (EApp (EApp (EVar "emitFloatPair") (EVar "e")) (EVar "env")) (EVar "a"))))))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawWord") (PVar "a")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a"))))
(DTypeSig false "emitRawWorkerCallW" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "RawWorker") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitRawWorkerCallW" ((PVar "e") (PVar "env") (PVar "sym") (PVar "w") (PVar "args") (PVar "resTy")) (EBlock (DoLet false false (PVar "modifier") (EIf (EApp (EApp (EVar "sameRawKind") (EApp (EVar "rawWorkerRet") (EVar "w"))) (EVar "RawWord")) (EUnOp "!" (EFieldAccess (EVar "e") "nativeCallModifier")) (EVar "NoTailCall"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCall") (EVar "e")) (EVar "modifier")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (DoLet false false (PVar "ret") (EApp (EVar "rawWorkerRet") (EVar "w"))) (DoLet false false (PVar "ty") (EMatch (EVar "ret") (arm (PCon "RawU64") () (EVar "LTU64")) (arm (POr (PCon "RawU32") (PCon "RawI32")) () (EVar "LTInt")) (arm (POr (PCon "RawF64") (PCon "RawF64B")) () (EVar "LTFloat")) (arm (PCon "RawWord") () (EVar "resTy")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "wordOfRaw") (EVar "e")) (EVar "ret")) (EVar "r")) (EVar "ty")))))
(DTypeSig false "emitU32Raw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "emitU32Raw" (PWild PWild (PCon "CLit" (PCon "LInt" (PVar "n")))) (EApp (EVar "u32Const") (EVar "n")))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EIf (EBinOp "&&" (EApp (EVar "isW32Head") (EVar "tag")) (EApp (EVar "isArithOp") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU32RawArith") (EVar "e")) (EVar "env")) (EApp (EVar "isI32Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site")) (EIf (EVar "otherwise") (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CVar" (PVar "x") (PVar "a"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTU32U"))) () (EVar "reg")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTI32U"))) () (EVar "reg")) (arm PWild () (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "a"))))))))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawIf") (EVar "e")) (EVar "env")) (EVar "RawU32")) (EVar "c")) (EVar "t")) (EVar "f")))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "emitRawBlock") (EVar "e")) (EVar "env")) (EVar "RawU32")) (EVar "stmts")))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") (PVar "a") (PVar "bid")) (PVar "e1") (PVar "e2"))) (EMatch (EVar "e1") (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "a")) (EVar "bid"))) (EVar "e1")) (EVar "e2")))))) (arm PWild () (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (EVar "e2")))))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PList (PVar "a"))) ((GBool (EBinOp "&&" (EApp (EVar "isTruncate32") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")))))) (EApp (EApp (EApp (EVar "u32TruncateRaw") (EVar "e")) (EVar "env")) (EVar "a"))) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))) (EMatch (EApp (EApp (EApp (EVar "rawWorkerReturning32") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "w"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCall") (EVar "e")) (EVar "NoTailCall")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))))) (arm PWild () (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))))
(DTypeSig false "bindLetRaw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "bindLetRaw" ((PVar "e") (PVar "env") (PVar "x") (PVar "bid") (PCon "CVar" (PVar "y") (PVar "a")) PWild) (EMatch (EApp (EApp (EVar "omLookup") (EVar "y")) (EVar "env")) (arm (PCon "Some" (PVar "entry")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EVar "entry"))) (EVar "env"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "CVar") (EVar "y")) (EVar "a"))))) (EVar "env")))))
(DFunDef false "bindLetRaw" ((PVar "e") (PVar "env") (PVar "x") (PVar "bid") (PVar "ex") (PVar "scope")) (EIf (EApp (EVar "isFloatLit") (EVar "ex")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (EVar "env")) (EIf (EBinOp "&&" (EApp (EApp (EVar "mayBeFloat") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "floatComputes") (EVar "e")) (EVar "env")) (EVar "ex"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EApp (EApp (EVar "bindFloat") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "ex")) (EVar "scope"))) (EVar "env")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "staticIsU64") (EVar "e")) (EVar "env")) (EVar "ex")) (EBinOp "<=" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "scope")) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "LTU64U"))) (EVar "env")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EApp (EVar "static32Kind") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EIf (EApp (EVar "isRaw32") (EVar "k")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "ex")) (EApp (EVar "w32LocalLTy") (EVar "k")))) (EVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))) (EVar "env")))))))))
(DTypeSig false "bindFloat" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "bindFloat" ((PVar "e") (PVar "env") (PVar "x") (PVar "ex") (PVar "scope")) (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "floatReads") (EApp (EApp (EVar "argDoubles") (EVar "e")) (EVar "env"))) (EVar "floatLetBudget")) (EVar "x")) (EVar "scope"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "reads") "asWord") (ELit (LInt 0))) (ETuple (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "LTFloatU")) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "w")) (EApp (EApp (EApp (EVar "emitFloatPair") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "w") (ELit (LString "0"))) (EBinOp "==" (EFieldAccess (EVar "reads") "asWord") (ELit (LInt 1)))) (ETuple (EVar "d") (EVar "LTFloatU")) (EBlock (DoLet false false (PVar "reg") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "%"))) (EVar "d")) (EVar "d") (EApp (EApp (EVar "copyDouble") (EVar "e")) (EVar "d")))) (DoExpr (ETuple (EVar "reg") (EApp (EApp (EApp (EVar "openBoxSlot") (EVar "e")) (EVar "reg")) (EVar "w"))))))))))))
(DTypeSig false "emitU32RawArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "emitU32RawArith" ((PVar "e") (PVar "env") (PVar "signed") (PVar "op") (PVar "l") (PVar "r") (PVar "site")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBlock (DoLet false false (PVar "wide") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "wide"))) (ELit (LString " = zext i32 "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " to i64"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EVar "e")) (EVar "op")) (EVar "wide")) (EVar "site"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDivRem") (EVar "e")) (EVar "signed")) (ELit (LString "i32"))) (EVar "op")) (EVar "a")) (EVar "b")))) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "u64Op") (EVar "op")))) (ELit (LString " i32 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EVar "res")))))))
(DTypeSig false "emitU32Cmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitU32Cmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EVar "u64Pred") (EVar "op")))) (ELit (LString " i32 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig false "u32TruncateRaw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "u32TruncateRaw" ((PVar "e") (PVar "env") (PVar "x")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "intRaw") (EVar "e")) (EVar "env")) (EVar "x"))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = trunc i64 "))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " to i32"))))) (DoExpr (EVar "t"))))
(DTypeSig false "intRaw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "intRaw" ((PVar "e") (PVar "env") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PVar "x")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "x")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x")))) (EMatch (ETuple (EApp (EVar "intRawBitOp") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EVar "args")) (arm (PTuple (PCon "Some" (PVar "instr")) (PList (PVar "a") (PVar "b"))) () (EBlock (DoLet false false (PVar "p") (EApp (EVar "go") (EVar "a"))) (DoLet false false (PVar "q") (EApp (EVar "go") (EVar "b"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ""))))) (DoExpr (EVar "r")))) (arm PWild () (EMatch (ETuple (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f")) (EVar "args")) (arm (PTuple (PLit (LString "u32ToInt")) (PList (PVar "a"))) () (EBlock (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = zext i32 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to i64"))))) (DoExpr (EVar "z")))) (arm (PTuple (PLit (LString "i32ToInt")) (PList (PVar "a"))) () (EBlock (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = sext i32 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to i64"))))) (DoExpr (EVar "z")))) (arm (PTuple (PLit (LString "intBitNot")) (PList (PVar "a"))) () (EBlock (DoLet false false (PVar "p") (EApp (EVar "go") (EVar "a"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = xor i64 "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", -1"))))) (DoExpr (EVar "r")))) (arm PWild () (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x")))))))))) (arm PWild () (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "emitU64RawArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "emitU64RawArith" ((PVar "e") (PVar "env") (PVar "signed") (PVar "op") (PVar "l") (PVar "r") (PVar "site")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitW64Op") (EVar "e")) (EVar "signed")) (EVar "op")) (EVar "a")) (EVar "b")) (EVar "site")))))
(DTypeSig false "emitU64Kernel" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String"))))))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64Truncate")) (PList (PVar "a"))) (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a")))))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "i64FromBits")) (PList (PVar "a"))) (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "i64ToBits")) (PList (PVar "a"))) (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64BitAnd")) (PList (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Bin") (EVar "e")) (EVar "env")) (ELit (LString "and"))) (EVar "a")) (EVar "b")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64BitOr")) (PList (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Bin") (EVar "e")) (EVar "env")) (ELit (LString "or"))) (EVar "a")) (EVar "b")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64BitXor")) (PList (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Bin") (EVar "e")) (EVar "env")) (ELit (LString "xor"))) (EVar "a")) (EVar "b")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64ShiftLeft")) (PList (PVar "a") (PVar "k"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Shift") (EVar "e")) (EVar "env")) (ELit (LString "shl"))) (EVar "a")) (EVar "k")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64ShiftRight")) (PList (PVar "a") (PVar "k"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Shift") (EVar "e")) (EVar "env")) (ELit (LString "lshr"))) (EVar "a")) (EVar "k")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64MulHigh")) (PList (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "y") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "b"))) (DoLet false false (PVar "wa") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "wa"))) (ELit (LString " = zext i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " to i128"))))) (DoLet false false (PVar "wb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "wb"))) (ELit (LString " = zext i64 "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString " to i128"))))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = mul i128 "))) (EApp (EVar "$core.display") (EVar "wa"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "wb"))) (ELit (LString ""))))) (DoLet false false (PVar "h") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString " = lshr i128 "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", 64"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = trunc i128 "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString " to i64"))))) (DoExpr (EVar "r"))))
(DFunDef false "emitU64Kernel" (PWild PWild (PVar "name") PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: U64 kernel ")) (EVar "name")) (ELit (LString " applied to the wrong arguments")))))
(DTypeSig false "emitU64Bin" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "String")))))))
(DFunDef false "emitU64Bin" ((PVar "e") (PVar "env") (PVar "instr") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "y") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "b"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitU64Shift" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "String")))))))
(DFunDef false "emitU64Shift" ((PVar "e") (PVar "env") (PVar "instr") (PVar "a") (PVar "k")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "n") (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "k"))))) (DoLet false false (PVar "inRange") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "inRange"))) (ELit (LString " = icmp ult i64 "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ", 64"))))) (DoLet false false (PVar "masked") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "masked"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ", 63"))))) (DoLet false false (PVar "shifted") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "shifted"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "masked"))) (ELit (LString ""))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "inRange"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "shifted"))) (ELit (LString ", i64 0"))))) (DoExpr (EVar "r"))))
(DTypeAlias false "ExternEmitter" () (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DTypeSig false "externEmitter" (TyFun (TyCon "Loc") (TyFun (TyCon "LlvmFamily") (TyApp (TyCon "Option") (TyCon "ExternEmitter")))))
(DFunDef false "externEmitter" (PWild (PCon "LlvmStr")) (EApp (EVar "Some") (EVar "emitStrExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmNum")) (EApp (EVar "Some") (EVar "emitNumExtern")))
(DFunDef false "externEmitter" ((PVar "loc") (PCon "LlvmAbort")) (EApp (EVar "Some") (EApp (EVar "emitAbortExtern") (EVar "loc"))))
(DFunDef false "externEmitter" (PWild (PCon "LlvmArrIntrinsic")) (EApp (EVar "Some") (EVar "emitArrIntrinsic")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmChar")) (EApp (EVar "Some") (EVar "emitCharExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmNet")) (EApp (EVar "Some") (EVar "emitNetExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmBit")) (EApp (EVar "Some") (EVar "emitBitExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmFixedWidth")) (EApp (EVar "Some") (EVar "emitFixedWidthExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmU64")) (EApp (EVar "Some") (EVar "emitU64Extern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmVm")) (EApp (EVar "Some") (EVar "emitVmExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmArrayMakeWith")) (EApp (EVar "Some") (ELam ((PVar "e") (PVar "env") PWild (PVar "args")) (EApp (EApp (EApp (EVar "emitArrayMakeWith") (EVar "e")) (EVar "env")) (EVar "args")))))
(DFunDef false "externEmitter" (PWild (POr (PCon "LlvmIo") (PCon "LlvmArrLeaf") (PCon "LlvmByteBlock") (PCon "LlvmStrChar") (PCon "LlvmUnicode") (PCon "LlvmAdt") (PCon "LlvmEnv") (PCon "LlvmFile") (PCon "LlvmRng") (PCon "LlvmHash") (PCon "LlvmDebugLit") (PCon "LlvmPerf"))) (EApp (EVar "Some") (EVar "emitPlannedNative")))
(DFunDef false "externEmitter" (PWild (POr (PCon "LlvmRefCell") (PCon "LlvmConstant") (PCon "LlvmFallthrough"))) (EVar "None"))
(DTypeSig false "emitExternApplied" (TyFun (TyCon "Loc") (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitExternApplied" ((PVar "loc") (PVar "e") (PVar "env") (PVar "symbol") (PVar "args")) (EBlock (DoLet false false (PVar "fname") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "symbol"))) (DoLet false false (PVar "site") (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "fname") (ELit (LString "stringSliceBytes"))) (EBinOp "/=" (EVar "site") (ELit (LString "0")))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "ops") (EBinOp "++" (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (EListLit (EApp (EApp (EVar "siteOperand") (EVar "e")) (EVar "site"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_slice_bytes_at"))) (EApp (EVar "i64Ops") (EVar "ops"))))) (DoExpr (ETuple (EVar "r") (EVar "LTStr")))) (EMatch (EApp (EVar "llvmFamily") (EVar "fname")) (arm (PCon "Some" (PVar "f")) () (EMatch (EApp (EApp (EVar "externEmitter") (EVar "loc")) (EVar "f")) (arm (PCon "Some" (PVar "fn")) () (EApp (EApp (EApp (EApp (EVar "fn") (EVar "e")) (EVar "env")) (EVar "fname")) (EVar "args"))) (arm (PCon "None") () (EApp (EVar "panic") (EApp (EVar "notAnExternFamily") (EVar "fname")))))) (arm (PCon "None") () (EApp (EVar "panic") (EApp (EVar "notAnExternFamily") (EVar "fname")))))))))
(DTypeSig false "emitFfiCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitFfiCall" ((PVar "e") (PVar "env") (PVar "fname") (PVar "args")) (EMatch (EApp (EApp (EVar "ffiSigOf") (EVar "e")) (EVar "fname")) (arm (PCon "None") () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "not a user-declared extern: ")) (EVar "fname")))) (arm (PCon "Some" (PTuple (PVar "ptys") (PVar "rty"))) () (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "lengthS") (EVar "argOps")) (EApp (EVar "lengthS") (EVar "ptys"))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "' applied to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "argOps"))))) (ELit (LString " argument(s) but declared with "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "ptys"))))) (ELit (LString " — partial application of an FFI extern is not supported")))) (EBlock (DoLet false false (PTuple (PVar "cargs") (PVar "abufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EListLit)) (EVar "ptys")) (EVar "argOps"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "ffiEmitCall") (EVar "e")) (EApp (EApp (EVar "ffiSymOf") (EVar "e")) (EVar "fname"))) (EVar "rty")) (EVar "cargs"))) (DoExpr (EApp (EApp (EVar "ffiArrayCopyBack") (EVar "e")) (EVar "abufs"))) (DoExpr (EVar "r")))))))))
(DTypeSig false "emitBin" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitBin" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site")) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitCmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EIf (EApp (EVar "isArithOp") (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArith") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Cons"))) (EListLit (EVar "lv") (EVar "rv"))))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EApp (EVar "emitConcatChain") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "flattenConcat") (EVar "l")) (EListLit (EVar "r")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "unsupported binary operator '")) (EVar "op")) (ELit (LString "'")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "emitConcatChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitConcatChain" ((PVar "e") (PVar "env") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "v0") (PVar "t0")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "first"))) (DoExpr (EMatch (EVar "t0") (arm (PCon "LTStr") () (EIf (EBinOp ">=" (EApp (EVar "lengthS") (EVar "rest")) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "emitStrConcatN") (EVar "e")) (EVar "env")) (EVar "v0")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "concatFoldEmit") (EVar "e")) (EVar "env")) (EVar "v0")) (EVar "LTStr")) (EVar "rest")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "concatFoldEmit") (EVar "e")) (EVar "env")) (EVar "v0")) (EVar "t0")) (EVar "rest")))))))
(DFunDef false "emitConcatChain" ((PVar "e") PWild (PList)) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "empty '++' operand chain"))))
(DTypeSig false "concatFoldEmit" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "LTy") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "concatFoldEmit" ((PVar "e") (PVar "env") (PVar "reg0") (PVar "ty0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "v") (PVar "t") (PList)) (ETuple (EVar "v") (EVar "t"))) (clause ((PVar "v") (PVar "t") (PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoLet false false (PVar "r2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EMatch (EVar "t") (arm (PCon "LTStr") () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r2")) (ELit (LString "i64"))) (ELit (LString "mdk_string_append"))) (EApp (EVar "i64Ops") (EListLit (EVar "v") (EVar "rv")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "r2")) (EVar "LTStr")) (EVar "xs"))))) (arm (PCon "LTCon") () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r2")) (ELit (LString "i64"))) (ELit (LString "mdk_list_append"))) (EApp (EVar "i64Ops") (EListLit (EVar "v") (EVar "rv")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "r2")) (EVar "LTCon")) (EVar "xs"))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r2")) (ELit (LString "i64"))) (ELit (LString "mdk_append"))) (EApp (EVar "i64Ops") (EListLit (EVar "v") (EVar "rv")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "r2")) (EVar "LTUnknown")) (EVar "xs"))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "reg0")) (EVar "ty0")) (EVar "xs0"))))
(DTypeSig false "emitStrConcatN" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitStrConcatN" ((PVar "e") (PVar "env") (PVar "v0") (PVar "rest")) (EBlock (DoLet false false (PVar "ops") (EBinOp "::" (EVar "v0") (EApp (EApp (EApp (EVar "emitOperandWords") (EVar "e")) (EVar "env")) (EVar "rest")))) (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "ops"))) (DoLet false false (PVar "arr") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "arr"))) (ELit (LString " = alloca i64, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeArgv") (EVar "e")) (EVar "arr")) (EVar "ops")) (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_append_n"))) (EListLit (ETuple (ELit (LString "i64")) (EApp (EVar "intToString") (EVar "n"))) (ETuple (ELit (LString "ptr")) (EVar "arr")))))) (DoExpr (ETuple (EVar "r") (EVar "LTStr")))))
(DTypeSig false "emitOperandWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitOperandWords" ((PVar "e") (PVar "env") (PVar "exprs")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EVar "go") (EVar "xs")))))))) (EApp (EVar "go") (EVar "exprs"))))
(DTypeSig false "emitFloatD" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "emitFloatD" ((PVar "e") (PVar "env") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CLit" (PCon "LFloat" (PVar "f")))) (EApp (EVar "ensureFloatDot") (EApp (EVar "floatToString") (EVar "f")))) (clause ((PAs "ex" (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") PWild PWild))) (EIf (EApp (EVar "isArithOp") (EVar "op")) (EMatch (EApp (EApp (EApp (EVar "constNanFold") (EVar "op")) (EVar "l")) (EVar "r")) (arm (PCon "Some" (PVar "hexC")) () (EVar "hexC")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ld") (EApp (EVar "go") (EVar "l"))) (DoLet false false (PVar "rd") (EApp (EVar "go") (EVar "r"))) (DoLet false false (PVar "ldf") (EApp (EApp (EApp (EApp (EVar "fenceFloatOperand") (EVar "e")) (EVar "l")) (EVar "r")) (EVar "ld"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "floatOp") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ldf"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (EVar "res"))))) (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))) (clause ((PCon "CUnOp" (PLit (LString "-")) (PVar "x") PWild PWild)) (EBlock (DoLet false false (PVar "d") (EApp (EVar "go") (EVar "x"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = fneg double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (DoExpr (EVar "r")))) (clause ((PVar "ex")) (EMatch (EApp (EApp (EApp (EApp (EVar "emitRawFlow") (EVar "e")) (EVar "env")) (EVar "RawF64")) (EVar "ex")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "emitFloatCall") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "d") PWild)) () (EVar "d")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "floatVarReg") (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PVar "reg")) () (EVar "reg")) (arm (PCon "None") () (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))))))))))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig false "emitFloatPair" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "emitFloatPair" ((PVar "e") (PVar "env") (PVar "ex")) (ELetGroup ((lgb "boxedPair" (clause ((PLit LUnit)) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (ETuple (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "w")) (EVar "w"))))))) (EMatch (EVar "ex") (arm (PCon "CLit" (PCon "LFloat" (PVar "f"))) () (ETuple (EApp (EVar "ensureFloatDot") (EApp (EVar "floatToString") (EVar "f"))) (EApp (EVar "fst") (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LFloat") (EVar "f")))))) (arm (PCon "CVar" (PVar "x") PWild) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatU"))) () (ETuple (EVar "reg") (ELit (LString "0")))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatS"))) () (ETuple (EVar "reg") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "x"))))) (arm PWild () (EApp (EVar "boxedPair") (ELit LUnit))))) (arm (PCon "CBinPrim" (PVar "op") PWild PWild PWild PWild) ((GBool (EApp (EVar "isArithOp") (EVar "op")))) (ETuple (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "ex")) (ELit (LString "0")))) (arm (PCon "CUnOp" (PLit (LString "-")) PWild PWild PWild) () (ETuple (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "ex")) (ELit (LString "0")))) (arm PWild () (EMatch (EApp (EApp (EApp (EApp (EVar "emitRawFlow") (EVar "e")) (EVar "env")) (EVar "RawF64B")) (EVar "ex")) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "unpackFloat") (EVar "e")) (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "emitFloatCall") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PVar "pair")) () (EVar "pair")) (arm (PCon "None") () (EApp (EVar "boxedPair") (ELit LUnit))))))))))
(DTypeSig false "emitFloatCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "emitFloatCall" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EApp (EApp (EVar "floatCallOf") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PCon "FromInt" (PVar "a"))) () (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = sitofp i64 "))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " to double"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "r") (ELit (LString "0"))))))) (arm (PCon "Some" (PCon "FromNative" (PVar "plan") (PVar "args"))) () (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EApp (EVar "plannedOperands") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "plan") "arguments")) (EVar "args"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "double"))) (EFieldAccess (EVar "plan") "symbol")) (EVar "ops")))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "r") (ELit (LString "0"))))))) (arm (PCon "Some" (PCon "FromWorker" (PVar "sym") (PVar "w") (PVar "args"))) () (EBlock (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCall") (EVar "e")) (EVar "NoTailCall")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "unpackFloat") (EVar "e")) (EVar "call"))))))))
(DTypeSig false "emitArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitArith" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site")) (EIf (EApp (EVar "isBoxed64Head") (EVar "tag")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Arith") (EVar "e")) (EVar "env")) (EApp (EVar "isI64Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site")) (EIf (EApp (EVar "isW32Head") (EVar "tag")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "rawKindOfHead") (EVar "tag"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "tagW32") (EVar "e")) (EVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU32RawArith") (EVar "e")) (EVar "env")) (EApp (EVar "isI32Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site"))) (EVar "LTInt")))) (EMatch (EApp (EVar "fixedWidthMask") (EVar "tag")) (arm (PCon "Some" (PVar "mask")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFixedWidthArith") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "mask")) (EVar "site"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArithUnsized") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site")))))))
(DTypeSig false "emitU64Arith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitU64Arith" ((PVar "e") (PVar "env") (PVar "signed") (PVar "op") (PVar "l") (PVar "r") (PVar "site")) (ETuple (EApp (EApp (EApp (EVar "boxW64") (EVar "e")) (EVar "signed")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64RawArith") (EVar "e")) (EVar "env")) (EVar "signed")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site"))) (EApp (EVar "w64LTy") (EVar "signed"))))
(DTypeSig false "emitFixedWidthArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitFixedWidthArith" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "mask") (PVar "site")) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "li") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "ri") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "rv"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitIntDivZeroChecked") (EVar "e")) (EVar "op")) (EVar "li")) (EVar "ri")) (EVar "site")) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intOp") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "li"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ri"))) (ELit (LString ""))))) (DoLet false false (PVar "masked") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "masked"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mask")))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "masked")) (EVar "LTInt"))))))))
(DTypeSig false "emitArithUnsized" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitArithUnsized" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "scalarTagIsFloat") (EVar "tag")) (EApp (EApp (EVar "computesAsDouble") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "computesAsDouble") (EVar "env")) (EVar "r"))) (EApp (EApp (EVar "isFloatFieldAccess") (EVar "e")) (EVar "l"))) (EApp (EApp (EVar "isFloatFieldAccess") (EVar "e")) (EVar "r"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitFloatArith") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitIntArithChecked") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArithW") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site")))))
(DTypeSig false "emitFloatArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitFloatArith" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EMatch (EApp (EApp (EApp (EVar "constNanFold") (EVar "op")) (EVar "l")) (EVar "r")) (arm (PCon "Some" (PVar "hexC")) () (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "hexC")) (EVar "LTFloat"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rd") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "ldf") (EApp (EApp (EApp (EApp (EVar "fenceFloatOperand") (EVar "e")) (EVar "l")) (EVar "r")) (EVar "ld"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "floatOp") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ldf"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "res")) (EVar "LTFloat")))))))
(DTypeSig false "emitArithW" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitArithW" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "site")) (EBlock (DoLet false false (PTuple (PVar "lv") (PVar "lty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") (PVar "rty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EMatch (EVar "lty") (arm (PCon "LTU64") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64ArithW") (EVar "e")) (EVar "False")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site"))) (arm (PCon "LTI64") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64ArithW") (EVar "e")) (EVar "True")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site"))) (arm (PCon "LTFloat") () (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "rd") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "rv"))) (DoLet false false (PVar "ldf") (EApp (EApp (EApp (EApp (EVar "fenceFloatOperand") (EVar "e")) (EVar "l")) (EVar "r")) (EVar "ld"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "floatOp") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ldf"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "res")) (EVar "LTFloat"))))) (arm (PCon "LTNum") () (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "res")) (ELit (LString "i64"))) (EApp (EVar "numOp") (EVar "op"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "res") (EVar "LTNum"))))) (arm PWild () (EMatch (EVar "rty") (arm (PCon "LTU64") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64ArithW") (EVar "e")) (EVar "False")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site"))) (arm (PCon "LTI64") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64ArithW") (EVar "e")) (EVar "True")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site"))) (arm (PCon "LTFloat") () (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "rd") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "rv"))) (DoLet false false (PVar "ldf") (EApp (EApp (EApp (EApp (EVar "fenceFloatOperand") (EVar "e")) (EVar "l")) (EVar "r")) (EVar "ld"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "floatOp") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ldf"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "res")) (EVar "LTFloat"))))) (arm (PCon "LTNum") () (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "res")) (ELit (LString "i64"))) (EApp (EVar "numOp") (EVar "op"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "res") (EVar "LTNum"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitIntArithChecked") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site")))))))))
(DTypeSig false "emitCmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitCmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (EIf (EApp (EVar "isBoxed64Head") (EVar "tag")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Cmp") (EVar "e")) (EVar "env")) (EApp (EVar "isI64Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "U32"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU32Cmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EApp (EVar "scalarTagIsInt") (EVar "tag")) (EApp (EApp (EApp (EApp (EApp (EVar "emitIntCmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "String"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitStrTagCmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "scalarTagIsFloat") (EVar "tag")) (EApp (EApp (EVar "computesAsDouble") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "computesAsDouble") (EVar "env")) (EVar "r"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitFloatCmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "emitCmpW") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r"))))))))
(DTypeSig false "emitIntCmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitIntCmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EVar "intPred") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "lv"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rv"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig false "emitStrTagCmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitStrTagCmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitStrCmp") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")))))
(DTypeSig false "emitU64Cmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitU64Cmp" ((PVar "e") (PVar "env") (PVar "signed") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "w64Pred") (EVar "signed")) (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig false "emitFloatCmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitFloatCmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rd") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = fcmp "))) (EApp (EVar "$core.display") (EApp (EVar "floatPred") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ld"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig false "emitCmpW" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitCmpW" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "lv") (PVar "lty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") (PVar "rty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isLTUnknown") (EVar "lty")) (EApp (EVar "isLTUnknown") (EVar "rty"))) (EApp (EVar "isEqOp") (EVar "op"))) (EApp (EApp (EApp (EApp (EVar "emitValueEq") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EIf (EBinOp "||" (EApp (EVar "isStrLTy") (EVar "lty")) (EApp (EVar "isStrLTy") (EVar "rty"))) (EApp (EApp (EApp (EApp (EVar "emitStrCmp") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EIf (EBinOp "||" (EApp (EVar "isU64LTy") (EVar "lty")) (EApp (EVar "isU64LTy") (EVar "rty"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64CmpW") (EVar "e")) (EVar "False")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EIf (EBinOp "||" (EApp (EVar "isI64LTy") (EVar "lty")) (EApp (EVar "isI64LTy") (EVar "rty"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64CmpW") (EVar "e")) (EVar "True")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EMatch (EVar "lty") (arm (PCon "LTFloat") () (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "rd") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "rv"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = fcmp "))) (EApp (EVar "$core.display") (EApp (EVar "floatPred") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ld"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c"))))) (arm (PCon "LTInt") () (EIf (EApp (EVar "isEqOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "emitValueEq") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EApp (EApp (EApp (EApp (EVar "emitValueCmp") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")))) (arm PWild () (EIf (EApp (EVar "isEqOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "emitValueEq") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EApp (EApp (EApp (EApp (EVar "emitValueCmp") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv"))))))))))))
(DTypeSig false "emitUn" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitUn" ((PVar "e") (PVar "env") (PLit (LString "-")) (PVar "x") (PVar "tag") (PVar "loc")) (EIf (EApp (EVar "scalarTagIsFloat") (EVar "tag")) (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CUnOp") (ELit (LString "-"))) (EVar "x")) (EVar "tag")) (EVar "loc")))) (EVar "LTFloat")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "emitUn" ((PVar "e") (PVar "env") (PLit (LString "-")) (PVar "x") (PVar "tag") (PVar "loc")) (EBlock (DoLet false false (PTuple (PVar "v") (PVar "ty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoExpr (EMatch (EApp (EApp (EVar "optionOr") (EVar "ty")) (EApp (EVar "fieldNameToLTy") (EVar "tag"))) (arm (PCon "LTFloat") () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "v"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = fneg double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "r")) (EVar "LTFloat"))))) (arm (PCon "LTU64") () (EApp (EApp (EApp (EVar "emitW64Neg") (EVar "e")) (EVar "False")) (EVar "v"))) (arm (PCon "LTI64") () (EApp (EApp (EApp (EVar "emitW64Neg") (EVar "e")) (EVar "True")) (EVar "v"))) (arm PWild () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "ssub"))) (ELit (LString "2"))) (EVar "v")) (ELit (LString "4"))) (EVar "v")) (ELit (LString "1"))) (EVar "loc")) (EVar "LTInt")))))))
(DFunDef false "emitUn" ((PVar "e") PWild (PVar "op") PWild PWild PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported unary op ")) (EVar "op"))))
(DTypeSig false "emitIf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitIf" ((PVar "e") (PVar "env") (PVar "c") (PVar "t") (PVar "f")) (EBlock (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "then")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "else")) (EVar "n"))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "end")) (EVar "n"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "tv") (PVar "tty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "tv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "fv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "fv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "tty")))))
(DTypeSig false "emitLet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitLet" ((PVar "e") (PVar "env") (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2")) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))) (EVar "e2")) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "unsupported let (only non-recursive let var/_/tuple = e, or function-let)")))))
(DTypeSig false "bindLet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "bindLet" ((PVar "e") (PVar "env") (PCon "False") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "e1") (PVar "e2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "e1")) (EVar "e2")))
(DFunDef false "bindLet" ((PVar "e") (PVar "env") (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PCon "CLam" (PVar "pats") (PVar "body")) PWild) (EBlock (DoLet false false (PTuple (PVar "w") (PVar "ty")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLam") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (ETuple (EVar "w") (EVar "ty"))) (EVar "env")))))
(DFunDef false "bindLet" ((PVar "e") (PVar "env") (PCon "False") (PVar "pat") (PVar "e1") PWild) (EApp (EApp (EApp (EApp (EVar "emitPatternLet") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "e1")))
(DFunDef false "bindLet" ((PVar "e") (PVar "env") PWild PWild PWild PWild) (EApp (EApp (EApp (EVar "gapEnv") (EVar "e")) (ELit (LString "unsupported let (only non-recursive let var/_/tuple = e, or function-let)"))) (EVar "env")))
(DTypeSig false "emitPatternLet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitPatternLet" ((PVar "e") (PVar "env") (PVar "pat") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EIf (EApp (EApp (EVar "refutableCsLet") (EVar "e")) (EVar "pat")) (EApp (EApp (EApp (EApp (EVar "emitRefutableCsLet") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "bindPattern") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "v"))))))
(DTypeSig false "emitLetGroup" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitLetGroup" ((PVar "e") (PVar "env") (PVar "binds") (PVar "body")) (EMatch (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "letGroupGap") (EVar "e")))))
(DTypeSig false "bindLetGroup" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "bindLetGroup" ((PVar "e") (PVar "env0") (PVar "xs0") (PVar "body")) (ELetGroup ((lgb "positions" (clause () (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "n")) (ETuple (EVar "n") (EVar "i")))) (EApp (EVar "bindNames") (EVar "xs0")))) (EVar "omEmpty")))) (lgb "usedAsValue" (clause () (EApp (EApp (EVar "closureUses") (EVar "xs0")) (EVar "body")))) (lgb "after" (clause ((PVar "i") (PVar "at")) (EMatch (EVar "at") (arm (PCon "Some" (PVar "p")) () (EBinOp ">" (EVar "p") (EVar "i"))) (arm (PCon "None") () (EVar "False"))))) (lgb "go" (clause ((PVar "env") PWild (PList)) (EApp (EVar "Some") (EVar "env"))) (clause ((PVar "env") (PVar "i") (PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PVar "vt") (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "rhs")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "vt")) (EVar "env"))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (clause ((PVar "env") (PVar "i") (PAs "binds" (PCons (PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (PVar "rest")))) (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EVar "clausesReads") (EVar "name")) (EVar "clauses"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "after") (EVar "i")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "positions"))))) (EVar "reads")) (EApp (EApp (EApp (EApp (EVar "emitKnotRun") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")) (EBlock (DoLet false false (PVar "direct") (EApp (EVar "not") (EApp (EApp (EVar "after") (EVar "i")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "usedAsValue"))))) (DoLet false false (PTuple (PVar "w") (PVar "ty")) (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupBind") (EVar "e")) (EVar "env")) (EVar "bind")) (EVar "reads")) (EVar "direct"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "w") (EVar "ty"))) (EVar "env"))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (ELit (LInt 0))) (EVar "xs0"))))
(DTypeSig false "letGroupGap" (TyFun (TyCon "Emit") (TyTuple (TyCon "String") (TyCon "LTy"))))
(DFunDef false "letGroupGap" ((PVar "e")) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "unsupported let-group: a binding forward/mutually references a later value binding (knot-tying covers only mutual function bindings)"))))
(DTypeSig false "emitKnotRun" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitKnotRun" ((PVar "e") (PVar "env") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "run") (EApp (EVar "takeFnRun") (EVar "binds"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "drop") (EApp (EVar "lengthS") (EVar "run"))) (EVar "binds"))) (DoLet false false (PVar "runNames") (EApp (EVar "bindNames") (EVar "run"))) (DoLet false false (PVar "withReads") (EApp (EApp (EVar "map") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (ETuple (EVar "bind") (EApp (EApp (EVar "clausesReads") (EVar "name")) (EVar "clauses"))))) (EVar "run"))) (DoLet false false (PVar "later") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "after"))) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild (PVar "reads"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "later")))) (EVar "reads")))) (EVar "withReads")) (EVar "None") (EBlock (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EVar "emitLetGroupKnot") (EVar "e")) (EVar "env")) (EVar "withReads")) (EVar "runNames"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env2")) (EVar "after")) (EVar "body"))))))))
(DTypeSig false "emitGroupBind" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CBind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitGroupBind" ((PVar "e") (PVar "env") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") PWild) (PVar "reads") (PVar "direct")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "arity") (EApp (EVar "clauseArity") (EApp (EVar "clausePairs") (EVar "clauses")))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EVar "reads"))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupBindDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EVar "name")) (EVar "arity")) (EVar "clauses")) (EVar "captured")) (EVar "site"))) (DoLet false false (PTuple (PVar "w") (PVar "ty")) (EMatch (EVar "captureWords") (arm (PList) () (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EVar "arity"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EVar "captureWords"))))) (DoExpr (EIf (EVar "direct") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "directFn")) (EBinOp "::" (ETuple (EVar "w") (ETuple (EVar "lamName") (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "e") "directFn")))) (ELit LUnit))) (DoExpr (ETuple (EVar "w") (EVar "ty")))))
(DTypeSig false "emitGroupBindDefine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Loc") (TyCon "Unit"))))))))))
(DFunDef false "emitGroupBindDefine" ((PVar "e") (PVar "env") (PVar "lamName") (PVar "name") (PVar "arity") (PVar "clauses") (PVar "captured") (PVar "site")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (ELit (LString "%clos")) (EVar "LTClosure"))) (EVar "cenv"))) (EApp (EApp (EVar "implParamEnv") (EVar "arity")) (ELit (LInt 0))))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EVar "arity")) (EVar "True")) (EVar "RawWord"))) (EVar "arity")) (EApp (EVar "clausePairs") (EVar "clauses"))) (EVar "site")))))))
(DTypeSig false "emitLetGroupKnot" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitLetGroupKnot" ((PVar "e") (PVar "env") (PVar "run") (PVar "runNames")) (EBlock (DoLet false false (PVar "cellEnv") (EApp (EApp (EVar "sibPlaceholderEnv") (EVar "runNames")) (EVar "env"))) (DoLet false false (PTuple (PVar "cells") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "knotAlloc") (EVar "e")) (EVar "env")) (EVar "cellEnv")) (EVar "run"))) (DoExpr (EApp (EApp (EApp (EVar "knotPatch") (EVar "e")) (EVar "env2")) (EVar "cells"))) (DoExpr (EVar "env2"))))
(DTypeSig false "knotAlloc" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))) (TyTuple (TyApp (TyCon "List") (TyCon "KnotCell")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "knotAlloc" ((PVar "e") (PVar "env0") (PVar "cellEnv") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList)) (ETuple (EListLit) (EVar "env"))) (clause ((PVar "env") (PCons (PTuple (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") PWild) (PVar "reads")) (PVar "rest"))) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "arity") (EApp (EVar "clauseArity") (EApp (EVar "clausePairs") (EVar "clauses")))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "cellEnv")) (EVar "reads"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupBindDefine") (EVar "e")) (EVar "cellEnv")) (EVar "lamName")) (EVar "name")) (EVar "arity")) (EVar "clauses")) (EVar "captured")) (EVar "site"))) (DoLet false false (PTuple (PVar "cellPtr") (PVar "cellWord")) (EApp (EApp (EApp (EApp (EVar "emitClosureAllocPatch") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EApp (EVar "lengthS") (EVar "captured")))) (DoLet false false (PTuple (PVar "cells") (PVar "env2")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "cellWord") (EVar "LTClosure"))) (EVar "env"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "KnotCell") (EVar "name")) (EVar "cellPtr")) (EVar "captured")) (EVar "cells")) (EVar "env2"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitBlock" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitBlock" ((PVar "e") (PVar "env") (PList (PVar "s"))) (EApp (EApp (EApp (EVar "emitBlockLast") (EVar "e")) (EVar "env")) (EVar "s")))
(DFunDef false "emitBlock" ((PVar "e") (PVar "env") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "emitBlock") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EVar "rest")))
(DFunDef false "emitBlock" ((PVar "e") PWild (PList)) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "empty block"))))
(DTypeSig false "emitBlockLast" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CStmt") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitBlockLast" ((PVar "e") (PVar "env") (PCon "CSExpr" (PVar "ex"))) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))
(DFunDef false "emitBlockLast" ((PVar "e") (PVar "env") (PCon "CSLet" PWild (PVar "pat") (PVar "ex"))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "emitPatternLet") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "ex"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))))
(DFunDef false "emitBlockLast" ((PVar "e") (PVar "env") (PCon "CSAssign" PWild (PVar "ex"))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))))
(DTypeSig false "emitBlockLead" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSExpr" (PVar "ex")) PWild) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EVar "env"))))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSLet" PWild (PCon "PVar" (PVar "x") PWild PWild) (PCon "CLam" (PVar "pats") (PVar "body"))) PWild) (EBlock (DoLet false false (PTuple (PVar "w") (PVar "ty")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLam") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EVar "w") (EVar "ty"))) (EVar "env")))))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSLet" PWild (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "ex")) (PVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "ex")) (EApp (EVar "CBlock") (EVar "rest"))))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSLet" PWild (PVar "pat") (PVar "ex")) PWild) (EApp (EApp (EApp (EApp (EVar "emitPatternLet") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "ex")))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSAssign" (PVar "x") (PVar "ex")) PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (EVar "env")))
(DTypeSig false "emitApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitApp" ((PVar "e") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "nativeCallModifier"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "nativeCallModifier")) (EApp (EVar "sourceCallModifier") (EVar "app")))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "emitAppBody") (EVar "e")) (EVar "env")) (EVar "app"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "nativeCallModifier")) (EVar "saved"))) (DoExpr (EVar "result"))))
(DTypeSig false "emitAppBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitAppBody" ((PVar "e") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "fname") PWild) () (EIf (EApp (EVar "isRuntimeBoundHead") (EVar "fname")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "grant") (PVar "thunk")) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "mode") (EApp (EVar "intToString") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "runtimeBoundKind") (EVar "fname"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_with_file_bound"))) (EApp (EVar "i64Ops") (EListLit (EVar "mode") (EVar "grant") (EVar "thunk")))))) (DoLet false false (PVar "resultTy") (EMatch (EVar "args") (arm (PList PWild (PCon "CLam" PWild (PVar "body"))) () (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "body"))) (arm PWild () (EApp (EVar "runtimeLTy") (EVar "RTValue"))))) (DoExpr (ETuple (EVar "r") (EVar "resultTy"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: file bound takes a grant and a thunk"))))) (EIf (EBinOp "==" (EVar "fname") (EVar "siteSentinelName")) (EApp (EApp (EVar "emitSiteLiteral") (EVar "e")) (EVar "args")) (EIf (EBinOp "==" (EVar "fname") (EVar "intNumTestName")) (EApp (EApp (EApp (EVar "emitIntNumTest") (EVar "e")) (EVar "env")) (EVar "args")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirect") (EVar "e")) (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "mode")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "app"))) (EIf (EApp (EApp (EVar "isRefCellName") (EVar "e")) (EVar "fname")) (EApp (EApp (EApp (EApp (EVar "emitRefCellExtern") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "fname"))) (EVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "fname")) (EApp (EVar "hasArgs") (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitExternApplied") (EApp (EVar "appSourceLoc") (EVar "app"))) (EVar "e")) (EVar "env")) (EVar "fname")) (EVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EVar "isFfiExtern") (EVar "e")) (EVar "fname")) (EApp (EVar "hasArgs") (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "emitFfiCall") (EVar "e")) (EVar "env")) (EVar "fname")) (EVar "args")) (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "fname")) (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitCtorApp") (EVar "e")) (EVar "fname")) (EVar "argOps")) (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "fname"))))) (EBlock (DoLet false false (PVar "fname2") (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "fname"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "fname2")) (EApp (EVar "hasArgs") (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitKnownFnApp") (EVar "e")) (EVar "env")) (EVar "fname2")) (EVar "args")) (EVar "mode")) (EIf (EBinOp "&&" (EApp (EApp (EVar "isImplMethod") (EVar "e")) (EVar "fname")) (EApp (EVar "hasArgs") (EVar "args"))) (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodArgDispatch") (EVar "e")) (EVar "fname")) (ELit (LString ""))) (EApp (EApp (EVar "bareMethodDeclaredArity") (EVar "e")) (EVar "fname"))) (EVar "argOps")))) (EIf (EApp (EVar "isFallthroughSentinel") (EVar "fname")) (EApp (EApp (EVar "emitFallthrough") (EVar "e")) (EVar "fname")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirect") (EVar "e")) (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "mode")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "app"))))))))))))))))) (arm (PCon "CMethod" (PVar "name") (PVar "ev")) () (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "ev")) (EVar "argOps")) (EVar "mode"))))) (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictApp") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")) (EVar "argOps")) (EVar "mode"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirect") (EVar "e")) (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "mode")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "app"))))))))
(DTypeSig false "emitKnownFnApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitKnownFnApp" ((PVar "e") (PVar "env") (PVar "fname") (PVar "args") (PVar "mode")) (EMatch (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "fname")) (EApp (EVar "lengthS") (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "w"))) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCallW") (EVar "e")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args")) (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "fname")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordFloatClosureResult") (EVar "e")) (EVar "fname")) (EVar "CallExact")) (EVar "res"))) (DoExpr (EVar "res")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitKnownFnCall") (EVar "e")) (EVar "env")) (EVar "fname")) (EVar "args")) (EVar "mode")))))
(DTypeSig false "emitKnownFnCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitKnownFnCall" ((PVar "e") (PVar "env") (PVar "fname") (PVar "args") (PVar "mode")) (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "emitCallMode") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "fname")))) (EVar "argOps")) (EVar "mode")) (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "fname")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordFloatClosureResult") (EVar "e")) (EVar "fname")) (EVar "mode")) (EVar "res"))) (DoExpr (EVar "res"))))
(DTypeSig false "emitIndirect" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitIndirect" ((PVar "e") (PVar "env") (PVar "hd") (PVar "args") (PVar "mode") (PVar "site")) (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hd"))) (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "directLamOf") (EVar "e")) (EVar "cw")) (EApp (EVar "lengthS") (EVar "argOps"))) (arm (PCon "Some" (PVar "lam")) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "wordCall") (EVar "e")) (EVar "lam")) (EBinOp "::" (EVar "cw") (EVar "argOps")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EApp (EApp (EApp (EVar "indirectRetTy") (EVar "e")) (EVar "cw")) (EVar "hd")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectMode") (EVar "e")) (EVar "cw")) (EVar "argOps")) (EVar "hd")) (EVar "mode")) (EVar "site")))))))
(DTypeSig false "emitArgs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitArgs" ((PVar "e") (PVar "env") (PVar "args")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a"))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "args"))))
(DTypeSig false "slotTailOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "slotTailOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") PWild) (EApp (EVar "appParts") (EVar "ex"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") PWild (PVar "dict") PWild (PVar "methRoutes"))) ((GBool (EApp (EVar "isGivenRooted") (EVar "dict")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "slotOf") (EVar "name")) (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EVar "iface"))) (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "i") PWild) () (ELet false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (ELet false (PVar "dictPtr") (EApp (EApp (EApp (EVar "dictWordOfRoute") (EVar "e")) (EVar "env")) (EVar "dict")) (ELet false (PVar "methWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "methRoutes")) (ELet false (PVar "clos") (EApp (EApp (EApp (EApp (EApp (EVar "loadSlot") (EVar "e")) (EVar "iface")) (EVar "name")) (EVar "dictPtr")) (EVar "i")) (EApp (EVar "Some") (ETuple (EVar "clos") (EBinOp "::" (EVar "dictPtr") (EBinOp "++" (EVar "methWords") (EVar "argOps")))))))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig true "emitClauseTree" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))))
(DFunDef false "emitClauseTree" ((PVar "e") (PVar "env") (PVar "arity") (PVar "clauses") (PVar "outer") (PVar "site")) (EBlock (DoLet false false (PVar "word") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseResult") (EVar "e")) (EVar "env")) (EVar "arity")) (EVar "clauses")) (EVar "outer")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "word"))))))
(DTypeSig true "emitClauseResult" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "emitClauseResult" ((PVar "e") (PVar "env") (PVar "arity") (PVar "clauses") (PVar "outer") (PVar "site")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EVar "map") (EApp (EApp (EVar "clauseRoot") (EVar "e")) (EVar "env"))) (EApp (EApp (EVar "implScrutVars") (EVar "arity")) (ELit (LInt 0))))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "decend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseChain") (EVar "e")) (EVar "env")) (EVar "arity")) (EVar "clauses")) (EVar "roots")) (EVar "slot")) (EVar "endL")) (EVar "rty")) (EVar "outer")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitClauseChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))))))))
(DFunDef false "emitClauseChain" ((PVar "e") (PVar "env") (PVar "arity") (PVar "xs0") (PVar "roots") (PVar "slot") (PVar "endL") (PVar "rty") (PVar "outer") (PVar "site")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PVar "nextL") (EApp (EApp (EApp (EVar "chainNextLabel") (EVar "e")) (EVar "rest")) (EVar "outer"))) (DoLet false false (PVar "c2") (EApp (EApp (EVar "ftClause") (EIf (EBinOp "==" (EVar "nextL") (ELit (LString ""))) (EApp (EApp (EVar "siteFtLabel") (EVar "e")) (EVar "site")) (EVar "nextL"))) (EVar "c"))) (DoLet false false (PVar "arms") (EListLit (EApp (EApp (EVar "clauseArm") (EVar "arity")) (EVar "c2")))) (DoLet false false (PVar "retest") (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EApp (EVar "fst") (EVar "c2")))) (DoLet false false (PVar "tree") (EApp (EApp (EApp (EVar "compileTree") (EApp (EVar "NoArm") (EVar "site"))) (EListLit (EVar "retest"))) (EApp (EApp (EVar "implRows") (EListLit (EVar "c2"))) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "roots")) (EVar "slot")) (EVar "endL")) (EVar "nextL")) (EVar "rty")) (EVar "tree"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "nextL") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "clauseRoot" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "clauseRoot" ((PVar "e") (PVar "env") (PVar "root")) (EMatch (EApp (EApp (EVar "floatVarReg") (EVar "env")) (EVar "root")) (arm (PCon "Some" PWild) () (ELit (LString "0"))) (arm (PCon "None") () (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "root"))))))
(DTypeSig false "emitLam" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitLam" ((PVar "e") (PVar "env") (PVar "pats") (PVar "body")) (EIf (EApp (EVar "allPVar") (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "emitLamGo") (EVar "e")) (EVar "env")) (EVar "pats")) (EVar "body")) (EApp (EApp (EApp (EApp (EVar "emitLamPat") (EVar "e")) (EVar "env")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "emitLamGo" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitLamGo" ((PVar "e") (PVar "env") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "pnames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVars") (EVar "pnames")) (EVar "body"))))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EMatch (EFieldAccess (EVar "e") "packageCallbacks") (arm (PCon "Some" (PVar "callbacks")) ((GBool (EApp (EApp (EVar "tailsToExport") (EFieldAccess (EVar "callbacks") "targets")) (EVar "body")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLiftedTransfer") (EVar "e")) (EVar "callbacks")) (EVar "env")) (EVar "lamName")) (EVar "pats")) (EVar "captured")) (EVar "body"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLamDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EVar "pats")) (EVar "captured")) (EVar "body"))))) (DoLet false false (PTuple (PVar "cw") (PVar "clty")) (EMatch (EVar "captureWords") (arm (PList) () (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "captureWords"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordClosureResult") (EVar "e")) (EVar "env")) (EVar "cw")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "cw") (EVar "clty")))))
(DTypeSig false "emitLamPat" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitLamPat" ((PVar "e") (PVar "env") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "pnames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVars") (EVar "pnames")) (EVar "body"))))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPatLamDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EVar "omEmpty")) (EVar "pats")) (EVar "captured")) (EVar "body"))) (DoLet false false (PTuple (PVar "cw") (PVar "clty")) (EMatch (EVar "captureWords") (arm (PList) () (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "captureWords"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordClosureResult") (EVar "e")) (EVar "env")) (EVar "cw")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "cw") (EVar "clty")))))
(DTypeSig false "emitRecLam" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRecLam" ((PVar "e") (PVar "env") (PVar "f") (PVar "pats") (PVar "body")) (EIf (EApp (EVar "allPVar") (EVar "pats")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLamGo") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "pats")) (EVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLamPat") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "emitRecLamGo" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRecLamGo" ((PVar "e") (PVar "env") (PVar "f") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "pnames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EApp (EApp (EVar "removeStr") (EVar "f")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVars") (EVar "pnames")) (EVar "body")))))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLamDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EVar "f")) (EVar "pats")) (EVar "captured")) (EVar "body"))) (DoLet false false (PTuple (PVar "cw") (PVar "clty")) (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "captureWords"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordClosureResult") (EVar "e")) (EVar "env")) (EVar "cw")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "cw") (EVar "clty")))))
(DTypeSig false "emitRecLamPat" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRecLamPat" ((PVar "e") (PVar "env") (PVar "f") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "pnames") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EApp (EApp (EVar "removeStr") (EVar "f")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVars") (EVar "pnames")) (EVar "body")))))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPatLamDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (ETuple (ELit (LString "%clos")) (EVar "LTClosure"))) (EVar "omEmpty"))) (EVar "pats")) (EVar "captured")) (EVar "body"))) (DoLet false false (PTuple (PVar "cw") (PVar "clty")) (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "captureWords"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordClosureResult") (EVar "e")) (EVar "env")) (EVar "cw")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "cw") (EVar "clty")))))
(DTypeSig false "emitRecLamDefine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))))))
(DFunDef false "emitRecLamDefine" ((PVar "e") (PVar "env") (PVar "lamName") (PVar "f") (PVar "pats") (PVar "captured") (PVar "body")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "closureParamDecls") (EVar "pats"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoLet false false (PVar "penv") (EApp (EApp (EApp (EVar "paramEnv") (EVar "pats")) (EApp (EApp (EVar "map") (EApp (EVar "patLTy") (EVar "e"))) (EVar "pats"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (ETuple (ELit (LString "%clos")) (EVar "LTClosure"))) (EVar "cenv"))) (EVar "penv"))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "True")) (EVar "RawWord"))) (EVar "body")))))))
(DTypeSig false "emitPatLamDefine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))))))
(DFunDef false "emitPatLamDefine" ((PVar "e") (PVar "env") (PVar "lamName") (PVar "extra") (PVar "pats") (PVar "captured") (PVar "body")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EVar "extra")) (EApp (EApp (EVar "envMergeL") (EVar "cenv")) (EApp (EApp (EVar "implParamEnv") (EVar "arity")) (ELit (LInt 0)))))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EVar "arity")) (EVar "True")) (EVar "RawWord"))) (EVar "arity")) (EListLit (ETuple (EVar "pats") (EVar "body")))) (EVar "noDeclLoc")))))))
(DTypeSig false "emitLiftedTransfer" (TyFun (TyCon "Emit") (TyFun (TyCon "PackageCallbacks") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))))))
(DFunDef false "emitLiftedTransfer" ((PVar "e") (PVar "callbacks") (PVar "env") (PVar "lamName") (PVar "pats") (PVar "captured") (PVar "body")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVmBridge") (EVar "lamName")))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "package")))) (DoLet false false (PVar "arity") (EApp (EVar "lengthS") (EVar "pats"))) (DoLet false false (PVar "args") (EApp (EVar "argNames") (EVar "arity"))) (DoLet false false (PVar "parameters") (EApp (EVar "closureParamDecls") (EVar "pats"))) (DoLet false false (PVar "self") (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EVar "arity")) (EVar "True")) (EVar "RawWord"))) (DoLet false false (PVar "saved") (EFieldAccess (EApp (EVar "bufRef") (EVar "e")) "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EListLit))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "worker")) (EApp (EVar "wordProto") (EBinOp "++" (EVar "parameters") (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (ELit (LString "%sink")))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoLet false false (PVar "penv") (EApp (EApp (EApp (EVar "paramEnv") (EVar "pats")) (EApp (EApp (EVar "map") (EApp (EVar "patLTy") (EVar "e"))) (EVar "pats"))) (ELit (LInt 0)))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "vmend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "mode") (EApp (EVar "PackageTail") (EVar "self"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "mode"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailArm") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EVar "cenv")) (EVar "penv"))) (EVar "mode")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EApp (EVar "Ref") (EVar "LTInt")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "word") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope"))) (DoLet false false (PVar "wrappers") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EVar "parameters")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDirectTailCall") (EVar "e")) (EVar "self")) (EVar "worker")) (EBinOp "::" (ELit (LString "%clos")) (EBinOp "++" (EVar "args") (EListLit (ELit (LString "0"))))))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "raw")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit (EVar "closParam") (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%out"))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emitVmBridgeArguments") (EVar "e")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %box = alloca ptr")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  store ptr %out, ptr %box")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %sink = ptrtoint ptr %box to i64")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "wordCall") (EVar "e")) (EVar "worker")) (EBinOp "::" (ELit (LString "%clos")) (EBinOp "++" (EVar "args") (EListLit (ELit (LString "%sink"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  %value = ")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %pending = load ptr, ptr %box")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %returned = icmp ne ptr %pending, null")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  br i1 %returned, label %value_return, label %transferred")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "value_return:")))) (DoExpr (EApp (EApp (EVar "emitVmBridgeValue") (EVar "e")) (ELit (LString "%value")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "transferred:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "lamsRef") (EVar "e"))) (EBinOp "++" (EFieldAccess (EApp (EVar "bufRef") (EVar "e")) "value") (EFieldAccess (EApp (EVar "lamsRef") (EVar "e")) "value")))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "wrappers"))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EVar "saved"))) (DoLet false false (PVar "vector") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorCall") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "callbacks") "lifted")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "liftedAdapterType"))) (ELit (LString " { ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "lamName")))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "vector"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "raw")))) (ELit (LString " }"))) (EUnOp "!" (EFieldAccess (EVar "callbacks") "lifted")))))))
(DTypeSig false "emitLamDefine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit"))))))))
(DFunDef false "emitLamDefine" ((PVar "e") (PVar "env") (PVar "lamName") (PVar "pats") (PVar "captured") (PVar "body")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "closureParamDecls") (EVar "pats"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoLet false false (PVar "penv") (EApp (EApp (EApp (EVar "paramEnv") (EVar "pats")) (EApp (EApp (EVar "map") (EApp (EVar "patLTy") (EVar "e"))) (EVar "pats"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EVar "cenv")) (EVar "penv"))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "True")) (EVar "RawWord"))) (EVar "body")))))))
(DTypeSig false "emitExternEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitExternEtaClosure" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenExternEta")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitExternEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EApp (EApp (EVar "externArity") (EVar "e")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EApp (EApp (EVar "externArity") (EVar "e")) (EVar "name"))))))
(DTypeSig false "emitExternEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitExternEtaDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "argEnv") (EApp (EApp (EVar "etaArgEnv") (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "synArgs") (EApp (EApp (EVar "etaArgVars") (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitExternApplied") (EVar "noDeclLoc")) (EVar "e")) (EVar "argEnv")) (EVar "name")) (EVar "synArgs"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig false "emitFfiEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitFfiEtaClosure" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenExternEta")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFfiEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EApp (EApp (EVar "ffiExternArity") (EVar "e")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EApp (EApp (EVar "ffiExternArity") (EVar "e")) (EVar "name"))))))
(DTypeSig false "emitFfiEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitFfiEtaDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "argEnv") (EApp (EApp (EVar "etaArgEnv") (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "synArgs") (EApp (EApp (EVar "etaArgVars") (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EVar "emitFfiCall") (EVar "e")) (EVar "argEnv")) (EVar "name")) (EVar "synArgs"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig false "emitDecision" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitDecision" ((PVar "e") (PVar "env") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionAs") (EVar "e")) (EVar "env")) (EVar "RawWord")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))
(DTypeSig false "emitDecisionAs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitDecisionAs" ((PVar "e") (PVar "env") (PVar "k") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString " = alloca "))) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "k")))) (ELit (LString ""))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "decend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoLet false false (PVar "savedTrmc") (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "TrmcOff"))) (DoLet false false (PVar "savedGDisp") (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "GDispOff"))) (DoLet false false (PVar "savedSelfTail") (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EIf (EApp (EVar "isRawWord") (EVar "k")) (EVar "JoinValue") (EApp (EVar "JoinRaw") (EVar "k"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "savedTrmc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "savedGDisp"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "savedSelfTail"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load "))) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "k")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EUnOp "!" (EVar "rty"))))))
(DTypeSig false "emitTree" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "CTree") (TyCon "Unit"))))))))))))
(DFunDef false "emitTree" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "occs0") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty") (PVar "tr0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CTFail" (PVar "site"))) (EMatch (EVar "ftL") (arm (PLit (LString "")) () (EApp (EApp (EVar "emitFailTrap") (EVar "e")) (EVar "site"))) (arm (PVar "lbl") () (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "lbl")))))) (clause (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLeaf") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "i")) (EVar "slot")) (EVar "endL")) (EVar "rty"))) (clause ((PVar "occs") (PCon "CTGuard" (PVar "i") (PVar "fail"))) (EMatch (EApp (EApp (EApp (EVar "leafArm") (EVar "e")) (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PTuple (PVar "pat") (PVar "guards") (PVar "body") (PVar "share"))) () (EIf (EApp (EVar "allGuardsEmittable") (EVar "guards")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGuardedArm") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "occs")) (EVar "pat")) (EVar "guards")) (EVar "body")) (EVar "share")) (EVar "fail")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "refutable pattern guard (`p <- e`) in a match arm (CTGuard) — not yet lowered")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "guarded arm index out of range (CTGuard)")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))))))) (clause ((PVar "occs") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "occs"))) (EVar "sub"))) (clause ((PVar "occs") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSwitch") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "occs")) (EVar "branches")) (EVar "dft")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty"))))) (EApp (EApp (EVar "go") (EVar "occs0")) (EVar "tr0"))))
(DTypeSig false "emitLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))))
(DFunDef false "emitLeaf" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "i") (PVar "slot") (PVar "endL") (PVar "rty")) (EMatch (EApp (EApp (EApp (EVar "leafArm") (EVar "e")) (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PTuple (PVar "pat") (PVar "guards") (PVar "body") (PVar "share"))) () (EBlock (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EVar "bindArm") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "roots"))) (DoExpr (EMatch (EVar "share") (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "orJoinEdge") (EVar "e")) (EVar "env")) (EVar "env2")) (EVar "arms")) (EVar "owner")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLeafBody") (EVar "e")) (EVar "env2")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty"))))))) (arm (PCon "None") () (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "decision arm index out of range"))))))
(DTypeSig false "emitLeafBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))
(DFunDef false "emitLeafBody" ((PVar "e") (PVar "env") (PVar "body") (PVar "slot") (PVar "endL") (PVar "rty")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx")) (arm (PCon "GDispOn" PWild PWild PWild PWild PWild) () (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "body"))) (arm (PCon "GDispOff") () (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx")) (arm (PCon "TrmcOn" PWild PWild PWild PWild PWild PWild) () (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "body"))) (arm (PCon "TrmcOff") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArmBody") (EVar "e")) (EVar "env")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty")))))))
(DTypeSig false "emitGuardedArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "CTree") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))))))))))
(DFunDef false "emitGuardedArm" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "occs") (PVar "pat") (PVar "guards") (PVar "body") (PVar "share") (PVar "fail") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EBlock (DoLet false false (PVar "failL") (EBinOp "++" (ELit (LString "guardfail")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EApp (EVar "emitRefutArm") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "roots")) (EVar "failL"))) (DoLet false false (PVar "env3") (EApp (EApp (EApp (EApp (EVar "emitGuardChain") (EVar "e")) (EVar "env2")) (EVar "guards")) (EVar "failL"))) (DoExpr (EMatch (EVar "share") (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "orJoinEdge") (EVar "e")) (EVar "env")) (EVar "env3")) (EVar "arms")) (EVar "owner")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLeafBody") (EVar "e")) (EVar "env3")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "failL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "occs")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "fail")))))
(DTypeSig false "emitTreeShared" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "CTree") (TyCon "Unit"))))))))))))
(DFunDef false "emitTreeShared" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "occs") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty") (PVar "tree")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "orScope"))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "sharedArms") (EVar "arms")) (EVar "tree"))) (DoLet false false (PVar "scope") (ERecordCreate "OrScope" ((fa "osOwners" (EVar "owners")) (fa "osJoins" (EListLit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "orScope")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "owners")) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "scope"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "occs")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "tree"))) (DoLet false false (PVar "joins") (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "orScope")) (arm (PCon "Some" (PVar "sc")) () (EFieldAccess (EVar "sc") "osJoins")) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "orScope")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "each") (EApp (EApp (EApp (EApp (EVar "emitOrJoin") (EVar "e")) (EVar "slot")) (EVar "endL")) (EVar "rty"))) (EVar "joins")))))
(DTypeSig false "emitOrJoin" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "OrJoin") (TyCon "Unit")))))))
(DFunDef false "emitOrJoin" ((PVar "e") (PVar "slot") (PVar "endL") (PVar "rty") (PVar "j")) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EFieldAccess (EVar "j") "ojLabel") (ELit (LString ":"))))) (DoLet false false (PVar "edges") (EApp (EVar "reverseL") (EFieldAccess (EVar "j") "ojEdges"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EVar "orPhis") (EVar "e")) (EVar "edges")) (ELit (LInt 0))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "j") "ojNames")) (EFieldAccess (EVar "j") "ojTys"))) (EFieldAccess (EVar "j") "ojEnv"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLeafBody") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "j") "ojBody")) (EVar "slot")) (EVar "endL")) (EVar "rty")))))
(DTypeSig false "emitArmBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))
(DFunDef false "emitArmBody" ((PVar "e") (PVar "env") (PVar "body") (PVar "slot") (PVar "endL") (PVar "rty")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn")) (arm (PCon "JoinValue") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArmValue") (EVar "e")) (EVar "env")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty"))) (arm (PCon "JoinRaw" (PVar "k")) () (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ")) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "k")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))))) (arm (PVar "mode") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailArm") (EVar "e")) (EVar "env")) (EVar "mode")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty")))))
(DTypeSig false "emitArmValue" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))
(DFunDef false "emitArmValue" ((PVar "e") (PVar "env") (PVar "body") (PVar "slot") (PVar "endL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EVar "emitArmWord") (EVar "e")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "body"))) (EVar "slot")) (EVar "endL")) (EVar "rty")))
(DTypeSig false "emitTailArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "ClauseReturn") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit")))))))))
(DFunDef false "emitTailArm" ((PVar "e") (PVar "env0") (PVar "mode") (PVar "body0") (PVar "slot") (PVar "endL") (PVar "rty")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PTuple (PVar "thenL") (PVar "elseL")) (EApp (EApp (EApp (EVar "emitTailIfHead") (EVar "e")) (EVar "env")) (EVar "c"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "f"))))) (clause ((PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))))) (clause ((PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))) (EVar "e2")) (EApp (EApp (EVar "leaf") (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))))) (clause ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "go") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitArmWord") (EVar "e")) (EApp (EVar "letGroupGap") (EVar "e"))) (EVar "slot")) (EVar "endL")) (EVar "rty"))))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "emitBlockInit") (EVar "e")) (EVar "env")) (EVar "stmts"))) (EVar "last"))) (arm (PCon "None") () (EApp (EApp (EVar "leaf") (EVar "env")) (EApp (EVar "CBlock") (EVar "stmts")))))) (clause ((PVar "env") (PVar "body")) (EBlock (DoLet false true (PVar "value") (ELam (PWild) (EApp (EApp (EVar "leaf") (EVar "env")) (EVar "body")))) (DoExpr (EMatch (ETuple (EVar "mode") (EVar "body")) (arm (PTuple (PCon "NativeTail" (PVar "self")) PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "emitTailLeaf") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "body")) (EVar "value"))) (arm (PTuple (PCon "VmTransfer") (PCon "CApp" PWild PWild PWild)) () (EMatch (EApp (EApp (EApp (EVar "vmTailOperands") (EVar "e")) (EVar "env")) (EVar "body")) (arm (PCon "Some" (PTuple (PVar "closure") (PVar "arguments"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitTransferTo") (EVar "e")) (ELit (LString "%out"))) (EVar "body")) (EVar "closure")) (EVar "arguments"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))))) (arm (PCon "None") () (EApp (EVar "value") (ELit LUnit))))) (arm (PTuple (PCon "PackageTail" (PVar "self")) (PCon "CApp" (PVar "hd") PWild PWild)) () (EMatch (EApp (EApp (EApp (EVar "vmTailOperands") (EVar "e")) (EVar "env")) (EVar "body")) (arm (PCon "Some" (PTuple (PVar "closure") (PVar "arguments"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPackageTailCall") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "hd")) (EVar "body")) (EVar "closure")) (EVar "arguments"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitTailLeaf") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "body")) (EVar "value"))))) (arm PWild () (EApp (EVar "value") (ELit LUnit)))))))) (lgb "leaf" (clause ((PVar "env") (PVar "body")) (EMatch (EVar "mode") (arm (PCon "NativeTail" (PVar "self")) ((GBool (EApp (EVar "not") (EApp (EVar "isRawWord") (EApp (EVar "tailDefineRet") (EVar "self")))))) (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "body"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArmValue") (EVar "e")) (EVar "env")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "body0"))))
(DTypeSig false "vmTailOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "vmTailOperands" ((PVar "e") (PVar "env") (PAs "body" (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PVar "args") (PCon "CallSite" (PVar "mode") PWild PWild)))) (EMatch (EFieldAccess (EVar "e") "packageCallbacks") (arm (PCon "Some" (PVar "callbacks")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name"))))) (EIf (EBinOp "&&" (EApp (EVar "isExactCall") (EVar "mode")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "callbacks") "targets")) (EApp (EVar "Some") (EApp (EVar "lengthS") (EVar "args"))))) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "exportClosure") (EVar "e")) (EVar "callbacks")) (EVar "name")) (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))) (EVar "None"))) (arm PWild () (EApp (EApp (EApp (EVar "closureTailOperands") (EVar "e")) (EVar "env")) (EVar "body")))))
(DFunDef false "vmTailOperands" ((PVar "e") (PVar "env") (PAs "body" (PCon "CApp" (PCon "CMethod" PWild PWild) PWild PWild))) (EApp (EApp (EApp (EVar "slotTailOperands") (EVar "e")) (EVar "env")) (EVar "body")))
(DFunDef false "vmTailOperands" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "emitGuardChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitGuardChain" ((PVar "e") (PVar "env0") (PVar "xs0") (PVar "failL")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList)) (EVar "env")) (clause ((PVar "env") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "bw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "g"))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "bw"))) (ELit (LString ", 3"))))) (DoLet false false (PVar "pass") (EBinOp "++" (ELit (LString "guardok")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "pass"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "failL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "pass") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest"))))) (clause ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EApp (EVar "emitRefutMatch") (EVar "e")) (EVar "env")) (EVar "p")) (EVar "v")) (EVar "failL"))) (DoExpr (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitSwitch" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit")))))))))))))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PList) (PVar "_branches") (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EListLit)) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft")))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PCons (PVar "_foc") (PVar "rest")) (PList) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft")))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PCons (PVar "foc") (PVar "rest")) (PAs "branches" (PCons (PCon "CTBranch" (PCon "HLit" PWild) PWild) PWild)) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLitChain") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "foc")) (EVar "rest")) (EVar "branches")) (EVar "dft")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PCons (PVar "_foc") (PVar "rest")) (PCons (PCon "CTBranch" (PCon "HUnit") (PVar "sub")) PWild) (PVar "_dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "sub")))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PCons (PVar "foc") (PVar "rest")) (PAs "branches" (PCons (PCon "CTBranch" (PVar "h") PWild) PWild)) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "rep") (EApp (EApp (EVar "switchDiscRep") (EVar "e")) (EVar "branches"))) (DoLet false false (PVar "tagReg") (EApp (EApp (EApp (EVar "discReg") (EVar "e")) (EVar "rep")) (EVar "foc"))) (DoLet false false (PVar "exh") (EApp (EApp (EVar "switchIsExhaustive") (EVar "e")) (EApp (EVar "coveredCtorNames") (EVar "branches")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConChain") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "foc")) (EVar "rest")) (EVar "tagReg")) (EVar "rep")) (EVar "branches")) (EVar "dft")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "exh"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "gapSwitchHead") (EVar "e")) (EVar "slot")) (EVar "endL")))))
(DTypeSig false "emitConChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DiscRep") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "Bool") (TyCon "Unit")))))))))))))))))
(DFunDef false "emitConChain" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") PWild (PVar "rest") PWild PWild (PList) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty") (PVar "exh")) (EIf (EBinOp "&&" (EVar "exh") (EBinOp "==" (EVar "ftL") (ELit (LString "")))) (EMatch (EVar "dft") (arm (PCon "CTFail" (PVar "site")) () (EApp (EApp (EVar "emitFailTrap") (EVar "e")) (EVar "site"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "emitConChain" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "foc") (PVar "rest") (PVar "tagReg") (PVar "rep") (PCons (PCon "CTBranch" (PVar "h") (PVar "sub")) (PVar "more")) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty") (PVar "exh")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") (PVar "a"))) () (EBlock (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "tagReg"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "discExpected") (EVar "e")) (EVar "rep")) (EVar "c")))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "conyes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "connext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoLet false false (PVar "fields") (EApp (EApp (EApp (EApp (EVar "ctorFieldWords") (EVar "e")) (EVar "c")) (EVar "foc")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EBinOp "++" (EVar "fields") (EVar "rest"))) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConChain") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "foc")) (EVar "rest")) (EVar "tagReg")) (EVar "rep")) (EVar "more")) (EVar "dft")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "exh"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "heterogeneous constructor switch (a column is all-constructor or all-literal)")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))))
(DTypeSig false "emitLitChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))))))))
(DFunDef false "emitLitChain" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "foc") (PVar "rest") (PVar "xs0") (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft"))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PCon "LInt" (PVar "k"))) (PVar "sub")) (PVar "more"))) (EBlock (DoLet false false (PTuple (PVar "kw") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EVar "k")))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "foc"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "kw"))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "lityes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "litnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "more"))))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PCon "LChar" (PVar "c"))) (PVar "sub")) (PVar "more"))) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c"))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "foc"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "cp") (ELit (LInt 2))) (ELit (LInt 1)))))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "lityes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "litnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "more"))))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PCon "LString" (PVar "s"))) (PVar "sub")) (PVar "more"))) (EBlock (DoLet false false (PTuple (PVar "lit") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EVar "s")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "foc") (EVar "lit")))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 3"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "lityes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "litnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "more"))))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PCon "LFloat" (PVar "f"))) (PVar "sub")) (PVar "more"))) (EBlock (DoLet false false (PVar "cmp") (EApp (EApp (EApp (EVar "emitFloatLitEq") (EVar "e")) (EVar "foc")) (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "lityes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "litnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "more"))))) (clause (PWild) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a literal switch head of an unexpected type")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "emitTrmcBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "trmcthen")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "trmcelse")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "f")))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "b"))) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "rhs")) (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "rhs")) (EVar "b"))) (EVar "b")) (EApp (EApp (EApp (EVar "emitTrmcLeaf") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "rhs")) (EVar "b")))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "b")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env2")) (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "emitTrmcLeaf") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EVar "b"))))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CBlock" (PList (PCon "CSExpr" (PVar "ex"))))) (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "ex")))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CBlock" (PCons (PVar "s") (PAs "rest" (PCons PWild PWild))))) (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EApp (EVar "CBlock") (EVar "rest"))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "trmcdecend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PVar "ex")) (EApp (EApp (EApp (EVar "emitTrmcLeaf") (EVar "e")) (EVar "env")) (EVar "ex")))
(DTypeSig false "emitTrmcLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitTrmcLeaf" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx")) (arm (PCon "TrmcOff") () (EApp (EApp (EApp (EVar "emitValueRet") (EVar "e")) (EVar "env")) (EVar "ex"))) (arm (PCon "TrmcOn" (PVar "self") (PVar "arity") (PVar "destSlot") (PVar "loopL") (PVar "exitL") (PVar "pslots")) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "isCtorTail") (EApp (EVar "isCtor") (EVar "e"))) (EApp (EVar "ctorArity") (EVar "e"))) (EVar "self")) (EVar "arity")) (EVar "ex")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcCtor") (EVar "e")) (EVar "env")) (EApp (EVar "ctorTailName") (EVar "ex"))) (EApp (EVar "ctorTailLeadFields") (EVar "ex"))) (EApp (EVar "consTailArgs") (EVar "ex"))) (EApp (EVar "ctorTailSelfIdx") (EVar "ex"))) (EVar "destSlot")) (EVar "loopL")) (EVar "pslots")) (EIf (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "ex")) (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcTailCall") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "loopL")) (EVar "pslots")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "ex"))) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a self-call is left inside the loop that replaces it"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcBase") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "destSlot")) (EVar "exitL")))))))))
(DTypeSig false "emitTrmcTailCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "emitTrmcTailCall" ((PVar "e") (PVar "env") (PVar "ex") (PVar "loopL") (PVar "pslots")) (EBlock (DoLet false false (PVar "args") (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple PWild (PVar "as_")) () (EVar "as_")))) (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "trmcStoreParamSlots") (EVar "e")) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "lengthS") (EVar "pslots")) (EApp (EVar "lengthS") (EVar "argOps")))) (EVar "pslots"))) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "loopL"))))))
(DTypeSig false "emitTrmcCtor" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "emitTrmcCtor" ((PVar "e") PWild (PLit (LString "Some")) PWild PWild PWild PWild PWild PWild) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a tail call under `Some`, which has no cell for it to fill"))))
(DFunDef false "emitTrmcCtor" ((PVar "e") (PVar "env") (PVar "ctor") (PVar "leadFields") (PVar "args") (PVar "selfIdx") (PVar "destSlot") (PVar "loopL") (PVar "pslots")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitDestCell") (EVar "e")) (EVar "destSlot")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "ctor"))) (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "leadFields"))) (EVar "selfIdx"))) (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "trmcStoreParamSlots") (EVar "e")) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "lengthS") (EVar "pslots")) (EApp (EVar "lengthS") (EVar "argOps")))) (EVar "pslots"))) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "loopL"))))))
(DTypeSig false "emitTrmcBase" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "emitTrmcBase" ((PVar "e") (PVar "env") (PVar "ex") (PVar "destSlot") (PVar "exitL")) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = load ptr, ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "exitL"))))))
(DTypeSig true "emitGDispBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "gdispthen")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "gdispelse")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "f")))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "rhs") (PVar "b"))) (EBlock (DoLet false false (PVar "vt") (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "rhs")))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "vt")) (EVar "env"))) (EVar "b")))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CLet" (PCon "False") (PCon "PWild") (PVar "rhs") (PVar "b"))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "b")))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "emitGDispBlock") (EVar "e")) (EVar "env")) (EVar "stmts")))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "gdispdecend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PVar "ex")) (EApp (EApp (EApp (EVar "emitGDispLeaf") (EVar "e")) (EVar "env")) (EVar "ex")))
(DTypeSig false "emitGDispBlock" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Unit")))))
(DFunDef false "emitGDispBlock" ((PVar "e") (PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "ex")))
(DFunDef false "emitGDispBlock" ((PVar "e") (PVar "env") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EApp (EVar "emitGDispBlock") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EVar "rest")))
(DFunDef false "emitGDispBlock" ((PVar "e") (PVar "env") (PVar "stmts")) (EApp (EApp (EApp (EVar "emitGDispLeaf") (EVar "e")) (EVar "env")) (EApp (EVar "CBlock") (EVar "stmts"))))
(DTypeSig false "emitGDispLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitGDispLeaf" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx")) (arm (PCon "GDispOff") () (EApp (EApp (EApp (EVar "emitValueRet") (EVar "e")) (EVar "env")) (EVar "ex"))) (arm (PCon "GDispOn" PWild (PVar "members") (PVar "uslots") (PVar "destSlot") (PVar "exitL")) () (EMatch (EApp (EApp (EApp (EVar "gDispSpine") (EVar "e")) (EVar "members")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "heads") (PVar "f") (PVar "routes") (PVar "args"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitGDispCells") (EVar "e")) (EVar "env")) (EVar "heads")) (EVar "destSlot"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGDispEdge") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "routes")) (EVar "args")) (EVar "uslots"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "dispCallee") (EApp (EVar "canonFnName") (EVar "e"))) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "routes") (PVar "args"))) () (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "f")) (EVar "members")) (EApp (EApp (EApp (EVar "dispSaturates") (EApp (EApp (EVar "gDispFnArity") (EVar "e")) (EVar "f"))) (EVar "routes")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGDispEdge") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "routes")) (EVar "args")) (EVar "uslots")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGDispBase") (EVar "e")) (EVar "env")) (EVar "members")) (EVar "ex")) (EVar "destSlot")) (EVar "exitL")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGDispBase") (EVar "e")) (EVar "env")) (EVar "members")) (EVar "ex")) (EVar "destSlot")) (EVar "exitL")))))))))
(DTypeSig false "emitGDispBase" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "emitGDispBase" ((PVar "e") (PVar "env") (PVar "members") (PVar "ex") (PVar "destSlot") (PVar "exitL")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "dispIsBaseLeaf") (EApp (EVar "canonFnName") (EVar "e"))) (EApp (EVar "gDispIsFn") (EVar "e"))) (EApp (EVar "gDispFnArity") (EVar "e"))) (EVar "members")) (EVar "ex"))) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a group call is left inside the loop that replaces it"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcBase") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "destSlot")) (EVar "exitL")))))
(DTypeSig false "emitGDispCells" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitGDispCells" ((PVar "e") (PVar "env") (PVar "xs0") (PVar "destSlot")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "h") (PVar "rest"))) (EBlock (DoLet false false (PVar "hv") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EListLit (EVar "h")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitDestCell") (EVar "e")) (EVar "destSlot")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "Cons")))) (EVar "hv")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "emitGDispEdge" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "emitGDispEdge" ((PVar "e") (PVar "env") (PVar "f") (PVar "routes") (PVar "args") (PVar "uslots")) (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "trmcStoreParamSlots") (EVar "e")) (EVar "uslots")) (EBinOp "++" (EVar "dictWords") (EVar "argOps")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EApp (EVar "gDispLabel") (EVar "f")))))))
(DTypeSig true "emitFnBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitFnBody" ((PVar "e") (PVar "env0") (PVar "self") (PVar "other0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PTuple (PVar "thenL") (PVar "elseL")) (EApp (EApp (EApp (EVar "emitTailIfHead") (EVar "e")) (EVar "env")) (EVar "c"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "f"))))) (clause ((PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailDecision") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))) (clause ((PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))) (EVar "e2")) (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))))) (clause ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "go") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EVar "letGroupGap") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "emitRawWordRet") (EVar "e")) (EApp (EVar "tailDefineRet") (EVar "self"))) (EVar "v"))))))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "emitBlockInit") (EVar "e")) (EVar "env")) (EVar "stmts"))) (EVar "last"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EApp (EVar "CBlock") (EVar "stmts")))))) (clause ((PVar "env") (PVar "other")) (EApp (EApp (EApp (EApp (EApp (EVar "emitTailLeaf") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "other")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "other"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "other0"))))
(DTypeSig false "emitBlockInit" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitBlockInit" (PWild (PVar "env") (PList)) (EVar "env"))
(DFunDef false "emitBlockInit" (PWild (PVar "env") (PList PWild)) (EVar "env"))
(DFunDef false "emitBlockInit" ((PVar "e") (PVar "env") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "emitBlockInit") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EVar "rest")))
(DTypeSig false "emitTailIfHead" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "emitTailIfHead" ((PVar "e") (PVar "env") (PVar "c")) (EBlock (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "then")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "else")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "thenL") (EVar "elseL")))))
(DTypeSig false "emitTailDecision" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyCon "Unit"))))))))
(DFunDef false "emitTailDecision" ((PVar "e") (PVar "env") (PVar "self") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "decend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EApp (EVar "NativeTail") (EVar "self")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "emitJoinedRet") (EVar "e")) (EVar "self")) (EVar "r")))))
(DTypeSig true "emitTailClauseTree" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Loc") (TyCon "Unit"))))))))
(DFunDef false "emitTailClauseTree" ((PVar "e") (PVar "env") (PVar "self") (PVar "arity") (PVar "clauses") (PVar "site")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EApp (EVar "NativeTail") (EVar "self")))) (DoLet false false (PVar "word") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseResult") (EVar "e")) (EVar "env")) (EVar "arity")) (EVar "clauses")) (ELit (LString ""))) (EVar "site"))) (DoExpr (EApp (EApp (EApp (EVar "emitJoinedRet") (EVar "e")) (EVar "self")) (EVar "word"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "saved")))))
(DTypeSig false "emitTailLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit")))))))
(DFunDef false "emitTailLeaf" ((PVar "e") (PVar "env") (PVar "self") (PVar "ex") (PVar "orValue")) (EIf (EApp (EVar "not") (EApp (EVar "isTailCall") (EVar "ex"))) (EApp (EVar "orValue") (ELit LUnit)) (EMatch (EApp (EApp (EApp (EApp (EVar "tailWorker") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "w") (PVar "args"))) () (EApp (EApp (EApp (EApp (EApp (EVar "emitWorkerTailCall") (EVar "e")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (arm (PCon "None") () (EIf (EApp (EVar "isRawWord") (EApp (EVar "tailDefineRet") (EVar "self"))) (EApp (EApp (EApp (EApp (EVar "emitWordTailLeaf") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "ex")) (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "ex")))))))
(DTypeSig false "emitWorkerTailCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "RawWorker") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Unit")))))))
(DFunDef false "emitWorkerTailCall" ((PVar "e") (PVar "env") (PVar "sym") (PCon "RawWorker" PWild (PVar "ks") (PVar "ret")) (PVar "args")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EApp (EApp (EVar "emitRawArgs") (EVar "e")) (EVar "env")) (EVar "True")) (EVar "ks")) (EVar "args"))) (DoLet false false (PVar "ty") (EApp (EVar "rawKindTy") (EVar "ret"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EVar "sym"))) (EVar "ty")) (EVar "ops")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ret ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "")))))))
(DTypeSig false "emitWordTailLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitWordTailLeaf" ((PVar "e") (PVar "env") (PVar "self") (PVar "ex")) (EMatch (EApp (EApp (EApp (EVar "directCallOperands") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "ops"))) () (EApp (EApp (EApp (EApp (EVar "emitDirectTailCall") (EVar "e")) (EVar "self")) (EVar "sym")) (EVar "ops"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "overCallOperands") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "ops") (PVar "extra"))) () (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitImplCallWith") (EVar "e")) (EVar "NoTailCall")) (EVar "sym")) (EVar "ops")) (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "ex"))) (EVar "cw")) (EVar "extra"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "ownClosureOperands") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "ex")) (arm (PCon "Some" (PVar "ops")) () (EApp (EApp (EApp (EApp (EVar "emitDirectTailCall") (EVar "e")) (EVar "self")) (EApp (EVar "tailDefineSym") (EVar "self"))) (EBinOp "::" (ELit (LString "%clos")) (EVar "ops")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "slotTailOperands") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "clos") (PVar "ops"))) () (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (ELit (LString "0"))) (EVar "clos")) (EVar "ops"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "closureTailOperands") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "cw") (PVar "ops"))) () (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "ex"))) (EVar "cw")) (EVar "ops"))) (arm (PCon "None") () (EMatch (EApp (EVar "fileBoundArgs") (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "mode") (PVar "args"))) () (EApp (EApp (EApp (EVar "emitFileBoundRet") (EVar "e")) (EVar "mode")) (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "emitValueRet") (EVar "e")) (EVar "env")) (EVar "ex")))))))))))))))
(DTypeSig false "closureTailOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "closureTailOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") PWild) (EApp (EVar "appParts") (EVar "ex"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "name") PWild) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "isGlobalValue") (EVar "e")) (EVar "name"))) (EApp (EVar "not") (EApp (EVar "isRuntimeBoundHead") (EVar "name")))) (EBinOp "/=" (EVar "name") (EVar "siteSentinelName"))) (EApp (EVar "not") (EApp (EApp (EVar "isRefCellName") (EVar "e")) (EVar "name")))) (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hd"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "cw") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))))) (EVar "None"))) (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "name"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "cw") (EBinOp "++" (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes")) (EVar "ops")))))) (EVar "None"))) (arm (PCon "CMethod" PWild PWild) () (EVar "None")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hd"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "cw") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))))))))))
(DTypeSig false "directCallOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "directCallOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple PWild PWild (PCon "CallExact")) () (EApp (EApp (EApp (EVar "knownCallOperands") (EVar "e")) (EVar "env")) (EVar "ex"))) (arm PWild () (EVar "None"))))
(DTypeSig false "overCallOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "overCallOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple PWild PWild (PCon "CallOver" (PVar "surplus"))) () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "sym") (PVar "ops"))) (EBlock (DoLet false false (PVar "arity") (EBinOp "-" (EApp (EVar "lengthS") (EVar "ops")) (EVar "surplus"))) (DoExpr (ETuple (EVar "sym") (EApp (EApp (EVar "take") (EVar "arity")) (EVar "ops")) (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "ops"))))))) (EApp (EApp (EApp (EVar "knownCallOperands") (EVar "e")) (EVar "env")) (EVar "ex")))) (arm PWild () (EVar "None"))))
(DTypeSig false "knownCallOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "knownCallOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") PWild) (EApp (EVar "appParts") (EVar "ex"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "fname0") PWild) () (EBlock (DoLet false false (PVar "fname") (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "fname0"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname0"))) (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "fname"))) (EApp (EVar "hasArgs") (EVar "args"))) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "fname")) (EApp (EVar "lengthS") (EVar "args"))))) (EApp (EVar "Some") (ETuple (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "fname"))) (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))) (EVar "None"))))) (arm (PCon "CDict" (PVar "fname") (PVar "routes")) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname"))) (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "fname"))) (EBinOp ">" (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "lengthS") (EVar "args"))) (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "fname"))) (EBinOp "++" (EVar "dictWords") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))))))) (EVar "None"))) (arm (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "siteArity") (PAs "route" (PCon "RKey" PWild (PVar "tag") PWild PWild)) (PVar "implRoutes") (PVar "methRoutes"))) () (EIf (EApp (EVar "hasArgs") (EVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "implForSite") (EVar "e")) (EVar "name")) (EVar "iface")) (EVar "tag")) (EVar "siteArity"))) (ELam ((PVar "ent")) (ELet false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (ELet false (PVar "dictRoutes") (EApp (EApp (EApp (EApp (EVar "staticEntryDictRoutes") (EVar "e")) (EVar "name")) (EVar "ent")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "siteArity")) (EVar "route")) (EVar "implRoutes")) (EVar "methRoutes"))) (ELet false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "dictRoutes")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "implEntryFnName") (EVar "e")) (EVar "name")) (EVar "ent")) (EBinOp "++" (EVar "dictWords") (EVar "argOps"))))))))) (EVar "None"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "ownClosureOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ownClosureOperands" ((PVar "e") (PVar "env") (PCon "TailDefine" PWild PWild (PCon "True") PWild) (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "ex"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isExactCall") (EVar "mode"))) (EVar "None") (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f") PWild) () (EIf (EApp (EApp (EVar "isOwnClosure") (EVar "env")) (EVar "f")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (EVar "None"))) (arm (PCon "CDict" (PVar "f") (PVar "routes")) () (EIf (EApp (EApp (EVar "isOwnClosure") (EVar "env")) (EVar "f")) (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes")) (EVar "argOps"))))) (EVar "None"))) (arm PWild () (EVar "None")))))))
(DFunDef false "ownClosureOperands" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "emitRet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitRet" ((PVar "e") (PVar "env") (PVar "self") (PVar "ex")) (EMatch (EApp (EVar "tailDefineRet") (EVar "self")) (arm (PCon "RawWord") () (EApp (EApp (EApp (EVar "emitValueRet") (EVar "e")) (EVar "env")) (EVar "ex"))) (arm (PVar "ret") () (EBlock (DoLet false false (PVar "r") (EMatch (ETuple (EVar "ret") (EVar "ex")) (arm (PTuple (PCon "RawF64B") (PCon "CVar" (PVar "x") PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatS"))) () (EApp (EApp (EVar "packFloat") (EVar "e")) (ETuple (EVar "reg") (EApp (EApp (EVar "loadBoxSlot") (EVar "e")) (EVar "reg"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "ret")) (EVar "ex"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "ret")) (EVar "ex"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ret ")) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "ret")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "")))))))))
(DTypeSig false "emitValueRet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitValueRet" ((PVar "e") (PVar "env") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "v"))))))
(DTypeSig false "emitTuple" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitTuple" ((PVar "e") (PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "es"))) (DoExpr (EIf (EApp (EVar "allConstWords") (EVar "words")) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "$tuple")))) (EVar "words")) (EVar "LTCon")) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "$tuple"))) (EVar "words"))))))
(DTypeSig false "emitRecordCreate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitRecordCreate" ((PVar "e") (PVar "env") (PVar "name") (PVar "fields")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "emitFieldExprs") (EVar "e")) (EVar "env")) (EVar "fields"))) (DoExpr (EIf (EApp (EVar "allConstWords") (EVar "words")) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "name"))) (EVar "words")) (EVar "LTCon")) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EVar "words"))))))
(DTypeSig false "emitFieldAccess" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitFieldAccess" ((PVar "e") (PVar "env") (PVar "ex") (PVar "label") (PVar "ord")) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "label") (ELit (LString "value"))) (EBinOp "<" (EVar "ord") (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "w")) (ELit (LInt 0)))) (DoExpr (ETuple (EVar "f") (EVar "LTInt")))) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "w")) (EVar "ord"))) (DoExpr (ETuple (EVar "f") (EVar "LTInt"))))))))
(DTypeSig false "emitRecordUpdate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRecordUpdate" ((PVar "e") (PVar "env") (PVar "recName") (PVar "base") (PVar "updates")) (EBlock (DoLet false false (PTuple (PVar "bw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "base"))) (DoLet false false (PVar "updatePairs") (EApp (EApp (EApp (EVar "emitUpdatePairs") (EVar "e")) (EVar "env")) (EVar "updates"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EApp (EApp (EVar "buildUpdateWords") (EVar "e")) (EVar "bw")) (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "recName"))) (EVar "updatePairs")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "recName")) (EVar "words")))))
(DTypeSig false "emitVariantUpdate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitVariantUpdate" ((PVar "e") (PVar "env") (PVar "con") (PVar "base") (PVar "updates")) (EBlock (DoLet false false (PTuple (PVar "bw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "base"))) (DoLet false false (PVar "updatePairs") (EApp (EApp (EApp (EVar "emitUpdatePairs") (EVar "e")) (EVar "env")) (EVar "updates"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EApp (EApp (EVar "buildUpdateWords") (EVar "e")) (EVar "bw")) (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "con"))) (EVar "updatePairs")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "con")) (EVar "words")))))
(DTypeSig false "emitRefCellExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitRefCellExtern" ((PVar "e") (PVar "env") (PLit (LString "Ref")) (PVar "args")) (EApp (EApp (EApp (EVar "emitRefAlloc") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitRefCellExtern" ((PVar "e") (PVar "env") PWild (PVar "args")) (EApp (EApp (EApp (EVar "emitSetRef") (EVar "e")) (EVar "env")) (EVar "args")))
(DTypeSig false "emitRefAlloc" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitRefAlloc" ((PVar "e") (PVar "env") (PList (PVar "x"))) (EBlock (DoLet false false (PTuple (PVar "xw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "$ref"))) (EListLit (EVar "xw"))))))
(DFunDef false "emitRefAlloc" ((PVar "e") (PVar "_env") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "Ref expects exactly 1 argument"))))
(DTypeSig false "emitSetRef" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitSetRef" ((PVar "e") (PVar "env") (PList (PVar "r") (PVar "x"))) (EBlock (DoLet false false (PTuple (PVar "rw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PTuple (PVar "xw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "rw"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "xw"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "emitStoreBarrier") (EVar "e")) (EVar "p")) (EVar "xw"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTInt")))))
(DFunDef false "emitSetRef" ((PVar "e") (PVar "_env") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "setRef expects exactly 2 arguments"))))
(DTypeSig false "emitFieldExprs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitFieldExprs" ((PVar "e") (PVar "env") (PVar "fields")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "CField" PWild PWild (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EBinOp "::" (EVar "w") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "fields"))))
(DTypeSig false "emitUpdatePairs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "emitUpdatePairs" ((PVar "e") (PVar "env") (PVar "fields")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "CField" PWild (PVar "ord") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EBinOp "::" (ETuple (EVar "ord") (EVar "w")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "fields"))))
(DTypeSig false "emitArrayCreate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitArrayCreate" ((PVar "e") (PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "es"))) (DoExpr (EApp (EApp (EApp (EVar "emitArrayAlloc") (EVar "e")) (EApp (EVar "lengthS") (EVar "words"))) (EVar "words")))))
(DTypeSig false "emitRangeArray" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRangeArray" ((PVar "e") (PVar "env") (PVar "lo") (PVar "hi") (PVar "incl")) (EBlock (DoLet false false (PTuple (PVar "lo_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hi"))) (DoLet false false (PVar "lo_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lo_w"))) (DoLet false false (PVar "hi_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "hi_w"))) (DoLet false false (PVar "hi_adj") (EIf (EVar "incl") (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "hi_raw"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))) (EVar "hi_raw"))) (DoLet false false (PVar "rawCount") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "rawCount"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "hi_adj"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ""))))) (DoLet false false (PVar "empty") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "empty"))) (ELit (LString " = icmp sle i64 "))) (EApp (EVar "$core.display") (EVar "hi_adj"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ""))))) (DoLet false false (PVar "count") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "empty"))) (ELit (LString ", i64 0, i64 "))) (EApp (EVar "$core.display") (EVar "rawCount"))) (ELit (LString ""))))) (DoLet false false (PVar "p") (EApp (EApp (EVar "emitArrayDynAlloc") (EVar "e")) (EVar "count"))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "condL") (EBinOp "++" (ELit (LString "rng_cond")) (EVar "n"))) (DoLet false false (PVar "bodyL") (EBinOp "++" (ELit (LString "rng_body")) (EVar "n"))) (DoLet false false (PVar "doneL") (EBinOp "++" (ELit (LString "rng_done")) (EVar "n"))) (DoLet false false (PVar "ic") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "ic")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "ic")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "condL") (ELit (LString ":"))))) (DoLet false false (PVar "iv") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp sge i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "doneL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "bodyL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "bodyL") (ELit (LString ":"))))) (DoLet false false (PVar "elem_sum") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "elem_sum"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ""))))) (DoLet false false (PVar "elem_w") (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "elem_sum"))) (DoLet false false (PVar "off1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "off") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString " = mul i64 "))) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString ", 8"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "elem_w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoLet false false (PVar "iv2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "doneL") (ELit (LString ":"))))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = ptrtoint ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EVar "w") (EVar "LTCon")))))
(DTypeSig false "emitArrayMakeWith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitArrayMakeWith" ((PVar "e") (PVar "env") (PList (PVar "nExpr") (PVar "fExpr"))) (EBlock (DoLet false false (PTuple (PVar "n_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "nExpr"))) (DoLet false false (PTuple (PVar "fw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "fExpr"))) (DoLet false false (PVar "count") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "n_w"))) (DoLet false false (PVar "p") (EApp (EApp (EVar "emitArrayDynAlloc") (EVar "e")) (EVar "count"))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "condL") (EBinOp "++" (ELit (LString "mw_cond")) (EVar "n"))) (DoLet false false (PVar "bodyL") (EBinOp "++" (ELit (LString "mw_body")) (EVar "n"))) (DoLet false false (PVar "doneL") (EBinOp "++" (ELit (LString "mw_done")) (EVar "n"))) (DoLet false false (PVar "ic") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "ic")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "ic")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "condL") (ELit (LString ":"))))) (DoLet false false (PVar "iv") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp sge i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "doneL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "bodyL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "bodyL") (ELit (LString ":"))))) (DoLet false false (PVar "ti") (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "iv"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EApp (EApp (EVar "emitApplyAnyWith") (EVar "e")) (EVar "NoTailCall")) (ELit (LString "0"))) (EVar "fw")) (EListLit (EVar "ti")))) (DoLet false false (PVar "off1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "off") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString " = mul i64 "))) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString ", 8"))))) (DoLet false false (PVar "ep") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "ep"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "elem"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ep"))) (ELit (LString ""))))) (DoLet false false (PVar "iv2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "doneL") (ELit (LString ":"))))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = ptrtoint ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EVar "w") (EVar "LTCon")))))
(DFunDef false "emitArrayMakeWith" ((PVar "e") (PVar "_env") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "arrayMakeWith takes two arguments"))))
(DTypeSig false "emitList" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitList" ((PVar "e") PWild (PList)) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Nil"))) (EListLit)))
(DFunDef false "emitList" ((PVar "e") (PVar "env") (PVar "xs")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "emitListWords") (EVar "e")) (EVar "env")) (EVar "xs"))) (DoExpr (EIf (EApp (EVar "allConstWords") (EVar "words")) (EApp (EApp (EVar "emitConstList") (EVar "e")) (EVar "words")) (EApp (EApp (EVar "emitRtList") (EVar "e")) (EVar "words"))))))
(DTypeSig false "emitListWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitListWords" ((PVar "e") (PVar "env") (PVar "exprs")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoExpr (EBinOp "::" (EVar "w") (EApp (EVar "go") (EVar "xs")))))))) (EApp (EVar "go") (EVar "exprs"))))
(DTypeSig false "emitRangeList" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRangeList" ((PVar "e") (PVar "env") (PVar "lo") (PVar "hi") (PVar "incl")) (EBlock (DoLet false false (PTuple (PVar "lo_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hi"))) (DoLet false false (PVar "lo_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lo_w"))) (DoLet false false (PVar "hi_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "hi_w"))) (DoLet false false (PVar "hi_adj") (EIf (EVar "incl") (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "hi_raw"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))) (EVar "hi_raw"))) (DoLet false false (PVar "count") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "hi_adj"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ""))))) (DoLet false false (PTuple (PVar "nil_w") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Nil"))) (EListLit))) (DoLet false false (PVar "acc") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "acc")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "nil_w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ""))))) (DoLet false false (PVar "ic") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "ic")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "im1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "im1"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "im1"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "condL") (EBinOp "++" (ELit (LString "rl_cond")) (EVar "n"))) (DoLet false false (PVar "bodyL") (EBinOp "++" (ELit (LString "rl_body")) (EVar "n"))) (DoLet false false (PVar "doneL") (EBinOp "++" (ELit (LString "rl_done")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "condL") (ELit (LString ":"))))) (DoLet false false (PVar "iv") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp slt i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 0"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "doneL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "bodyL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "bodyL") (ELit (LString ":"))))) (DoLet false false (PVar "elem_raw") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "elem_raw"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ""))))) (DoLet false false (PVar "elem_w") (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "elem_raw"))) (DoLet false false (PVar "tail_w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "tail_w"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ""))))) (DoLet false false (PTuple (PVar "cons_w") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Cons"))) (EListLit (EVar "elem_w") (EVar "tail_w")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "cons_w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ""))))) (DoLet false false (PVar "iv2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "doneL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTCon")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "isFallthroughSentinel" false) (mem "appParts" false) (mem "appSourceLoc" false) (mem "siteLiteralLoc" false) (mem "isExactCall" false) (mem "isTailCall" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "LlvmFamily" true) (mem "llvmFamily" false))))
(DUse false (UseGroup ("backend" "float_reads") ((mem "floatReads" false))))
(DUse false (UseGroup ("backend" "let_group_uses") ((mem "closureUses" false))))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "directLamOf" false) (mem "emitIndirectMode" false) (mem "indirectRetTy" false) (mem "emitImplCallWith" false) (mem "emitCallMode" false) (mem "emitApplyAnyWith" false) (mem "emitApplyAnyRet" false) (mem "storeArgv" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arg_dispatch") ((mem "emitMethodArgDispatch" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arith") ((mem "emitDivRem" false) (mem "intRawBitOp" false) (mem "emitW64Op" false) (mem "constNanFold" false) (mem "fenceFloatOperand" false) (mem "emitU64ArithW" false) (mem "u64Op" false) (mem "emitIntArithChecked" false) (mem "emitOverflowChecked" false) (mem "emitIntDivZeroChecked" false) (mem "emitDivZeroGuard" false) (mem "emitU64CmpW" false) (mem "w64Pred" false) (mem "u64Pred" false) (mem "emitValueCmp" false) (mem "emitValueEq" false) (mem "emitStrCmp" false) (mem "boolFromI1" false) (mem "emitW64Neg" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arrays") ((mem "emitArrayAlloc" false) (mem "emitArrayDynAlloc" false) (mem "loadFieldDyn" false) (mem "storeFieldDyn" false) (mem "emitRtList" false) (mem "emitConstList" false))))
(DUse false (UseGroup ("backend" "llvm_emit_boxes") ((mem "untagInt" false) (mem "tagInt" false) (mem "ensureFloatDot" false) (mem "boxFloat" false) (mem "boxU64" false) (mem "boxI64" false) (mem "boxW64" false) (mem "w64LTy" false) (mem "unboxU64" false) (mem "unboxFloat" false) (mem "tagW32" false) (mem "boxesHandedOn" false) (mem "loadBoxSlot" false) (mem "rawOfWord" false) (mem "wordOfRaw" false) (mem "tagU32" false) (mem "tagI32" false) (mem "untagU32" false) (mem "u32Const" false) (mem "copyDouble" false) (mem "openBoxSlot" false) (mem "unpackFloat" false) (mem "packFloat" false) (mem "emitRawWordRet" false) (mem "emitJoinedRet" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "wordCall" false) (mem "rtLine" false) (mem "i64Ops" false) (mem "symRef" false) (mem "sourceCallModifier" false) (mem "emitDirectTailCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "emitCtorAlloc" false) (mem "staticSomeWord" false) (mem "ctorFieldWords" false) (mem "loadTag" false) (mem "loadField" false) (mem "gapSwitchHead" false) (mem "discReg" false) (mem "discExpected" false) (mem "emitStoreBarrier" false) (mem "buildUpdateWords" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "sibPlaceholderEnv" false) (mem "KnotCell" true) (mem "knotPatch" false) (mem "emitClosureAllocPatch" false) (mem "argNames" false) (mem "emitClosureAlloc" false) (mem "emitConstClosure" false) (mem "removeStr" false) (mem "emitEtaClosure" false) (mem "etaArgEnv" false) (mem "etaArgVars" false) (mem "closureParamDecls" false) (mem "etaParamDecls" false) (mem "loadCaptures" false) (mem "liftedAdapterType" false) (mem "exportClosure" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctor_values") ((mem "emitCtorApp" false) (mem "emitCtorEtaClosure" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ctors") ((mem "isCtor" false) (mem "ctorArity" false) (mem "cellTag" false) (mem "conHeadInfo" false) (mem "switchIsExhaustive" false) (mem "coveredCtorNames" false) (mem "switchDiscRep" false) (mem "ctag" false))))
(DUse false (UseGroup ("backend" "llvm_emit_dest") ((mem "emitDestCell" false) (mem "gDispIsFn" false) (mem "gDispFnArity" false) (mem "trmcStoreParamSlots" false) (mem "gDispLabel" false) (mem "gDispSpine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_dicts") ((mem "emitIntNumTest" false) (mem "emitDictApp" false) (mem "dictWordsOf" false) (mem "dictWordOfRoute" false))))
(DUse false (UseGroup ("backend" "llvm_emit_externs") ((mem "plannedArgument" false) (mem "isAnyExtern" false) (mem "isRefCellName" false) (mem "isConstantName" false) (mem "notAnExternFamily" false) (mem "ffiSigOf" false) (mem "ffiSymOf" false) (mem "isFfiExtern" false) (mem "ffiExternArity" false) (mem "externArity" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ffi") ((mem "ffiMarshalOut" false) (mem "ffiArrayCopyBack" false) (mem "ffiEmitCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "bareMethodDeclaredArity" false) (mem "implForSite" false) (mem "implEntryFnName" false) (mem "isImplMethod" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "emitConstantVar" false) (mem "emitLit" false) (mem "allConstWords" false) (mem "emitConstDataCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_methods") ((mem "emitMethod" false) (mem "emitMethodValue" false) (mem "emitDictValue" false) (mem "staticEntryDictRoutes" false) (mem "emitMethodEtaClosure" false))))
(DUse false (UseGroup ("backend" "llvm_emit_ops") ((mem "isArithOp" false) (mem "isEqOp" false) (mem "intOp" false) (mem "floatOp" false) (mem "numOp" false) (mem "intPred" false) (mem "floatPred" false) (mem "isCmpOp" false))))
(DUse false (UseGroup ("backend" "llvm_emit_or_arms") ((mem "leafArm" false) (mem "orJoinEdge" false) (mem "orPhis" false) (mem "emitArmWord" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "implParamDecls" false) (mem "closParam" false) (mem "implParamEnv" false) (mem "ftClause" false) (mem "chainNextLabel" false) (mem "implScrutVars" false) (mem "clauseArm" false) (mem "implRows" false) (mem "paramEnv" false))))
(DUse false (UseGroup ("backend" "llvm_emit_patterns") ((mem "refutableCsLet" false) (mem "emitRefutableCsLet" false) (mem "allGuardsEmittable" false) (mem "bindArm" false) (mem "emitRefutArm" false) (mem "bindPattern" false) (mem "emitRefutMatch" false) (mem "emitFloatLitEq" false))))
(DUse false (UseGroup ("backend" "llvm_emit_raw_exprs") ((mem "staticIsU64" false) (mem "isW32Head" false) (mem "isTruncate32" false) (mem "mayBeFloat" false) (mem "isFloatLit" false) (mem "floatLetBudget" false) (mem "static32Kind" false) (mem "u64Escapes" false) (mem "isW64RawKernel" false) (mem "computesAsDouble" false) (mem "FloatCall" true) (mem "floatCallOf" false) (mem "floatComputes" false) (mem "argDoubles" false) (mem "floatVarReg" false) (mem "scalarTagIsFloat" false) (mem "scalarTagIsInt" false) (mem "isFloatFieldAccess" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "flattenConcat" false) (mem "letBinds" false) (mem "takeFnRun" false) (mem "clausesReads" false) (mem "clausePairs" false) (mem "hasArgs" false) (mem "clauseArity" false) (mem "allPVar" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "isKnownFn" false) (mem "canonFnName" false) (mem "fnRetTy" false) (mem "rawWorkerRet" false) (mem "rawWorkerCall" false) (mem "rawWorkerReturning" false) (mem "rawWorkerReturning32" false) (mem "tailWorker" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sites") ((mem "emitFallthrough" false) (mem "siteFtLabel" false) (mem "siteImm" false) (mem "siteOperand" false) (mem "emitSiteLiteral" false) (mem "emitTrapCall" false) (mem "emitFailTrap" false) (mem "packageCallSite" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "slotOf" false) (mem "loadSlot" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "TrmcCtx" true) (mem "GDispCtx" true) (mem "gapE" false) (mem "gapU" false) (mem "gapEnv" false) (mem "TailDefine" true) (mem "ClauseReturn" true) (mem "PackageCallbacks" false) (mem "Emit" false) (mem "bufRef" false) (mem "lamsRef" false) (mem "OrScope" true) (mem "OrJoin" false) (mem "isOwnClosure" false) (mem "tailDefineSym" false) (mem "tailDefineRet" false))))
(DUse false (UseGroup ("backend" "llvm_emit_static_types") ((mem "recordClosureResult" false) (mem "recordFloatClosureResult" false) (mem "patLTy" false) (mem "typeOf" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "beginDefine" false) (mem "endDefine" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false) (mem "closeDefine" false) (mem "runtimeName" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "fieldNameToLTy" false) (mem "LTy" true) (mem "isLocal" false) (mem "RawKind" true) (mem "RawWorker" true) (mem "rawKindOfHead" false) (mem "rawKindTy" false) (mem "isRawWord" false) (mem "isRaw32" false) (mem "sameRawKind" false) (mem "w32LocalLTy" false) (mem "isStrLTy" false) (mem "isU64LTy" false) (mem "isI64LTy" false) (mem "isLTUnknown" false) (mem "keepInEnv" false) (mem "envMergeL" false) (mem "dedupS" false) (mem "DiscRep" false) (mem "runtimeLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vars") ((mem "lookupVarG" false) (mem "stampWord" false) (mem "capWords" false) (mem "isGlobalValue" false))))
(DUse false (UseGroup ("backend" "llvm_emit_vm_transfer") ((mem "emitPackageTailCall" false) (mem "fileBoundArgs" false) (mem "emitFileBoundRet" false) (mem "emitVmBridgeArguments" false) (mem "emitTransferTo" false) (mem "emitVmBridgeValue" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "llvm_vm_bridge") ((mem "tailsToExport" false))))
(DUse false (UseGroup ("backend" "native_call_plan") ((mem "NativeArgument" true) (mem "NativeResult" true) (mem "emitterCall" false))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "flattenApp" false) (mem "lengthS" false) (mem "freeVars" false) (mem "bindNames" false) (mem "isCtorTail" false) (mem "isSelfSatApp" false) (mem "selfFree" false) (mem "consTailArgs" false) (mem "ctorTailName" false) (mem "ctorTailLeadFields" false) (mem "ctorTailSelfIdx" false) (mem "dispIsBaseLeaf" false) (mem "dispCallee" false) (mem "dispSaturates" false) (mem "lastStmtExpr" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "Pat" true) (mem "Route" true) (mem "Loc" false) (mem "BinderId" false) (mem "noDeclLoc" false) (mem "fixedWidthMask" false) (mem "isI32Head" false) (mem "isI64Head" false) (mem "isBoxed64Head" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "isGivenRooted" false) (mem "isRuntimeBoundHead" false) (mem "runtimeBoundKind" false) (mem "CField" true) (mem "CBind" true) (mem "CClause" true) (mem "CStmt" true) (mem "CArm" false) (mem "CGuard" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true) (mem "CallMode" true) (mem "CallSite" true) (mem "intNumTestName" false) (mem "siteSentinelName" false))))
(DUse false (UseGroup ("ir" "match_tree") ((mem "compileTree" false) (mem "patNeedsGuard" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "fieldExpr" false) (mem "patBinders" false))))
(DUse false (UseGroup ("ir" "match_decision") ((mem "sharedArms" false))))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "mapWithIndex" false) (mem "take" false) (mem "zip" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omSize" false) (mem "omEmpty" false))))
(DUse false (UseGroup ("support" "util") ((mem "reverseL" false) (mem "listLen" false) (mem "contains" false) (mem "filterList" false) (mem "anyList" false) (mem "startsWith" false) (mem "isEmptyL" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DTypeSig true "emitExpr" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitExpr" ((PVar "e") PWild (PCon "CLit" (PVar "l"))) (EApp (EApp (EVar "emitLit") (EVar "e")) (EVar "l")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EApp (EVar "emitVar") (EVar "e")) (EVar "env")) (EVar "x")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitBin") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUn") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "x")) (EVar "tag")) (EVar "loc")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitIf") (EVar "e")) (EVar "env")) (EVar "c")) (EVar "t")) (EVar "f")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "emitLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "emitBlock") (EVar "e")) (EVar "env")) (EVar "stmts")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EApp (EVar "emitApp") (EVar "e")) (EVar "env")) (EVar "app")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CLam" (PVar "pats") (PVar "body"))) (EApp (EApp (EApp (EApp (EVar "emitLam") (EVar "e")) (EVar "env")) (EVar "pats")) (EVar "body")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitDecision") (EVar "e")) (EVar "env")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CTuple" (PVar "es"))) (EApp (EApp (EApp (EVar "emitTuple") (EVar "e")) (EVar "env")) (EVar "es")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CRecord" (PVar "name") (PVar "fields"))) (EApp (EApp (EApp (EApp (EVar "emitRecordCreate") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "fields")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CFieldAccess" (PVar "ex") (PVar "label") PWild (PVar "ord"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitFieldAccess") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "label")) (EVar "ord")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CRecordUpdate" (PVar "name") (PVar "base") (PVar "updates"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecordUpdate") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "base")) (EVar "updates")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "updates"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitVariantUpdate") (EVar "e")) (EVar "env")) (EVar "con")) (EVar "base")) (EVar "updates")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CMethod" (PVar "name") (PVar "ev"))) (EApp (EApp (EApp (EApp (EVar "emitMethodValue") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "ev")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CDict" (PVar "name") (PVar "routes"))) (EApp (EApp (EApp (EApp (EVar "emitDictValue") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CArray" (PVar "es"))) (EApp (EApp (EApp (EVar "emitArrayCreate") (EVar "e")) (EVar "env")) (EVar "es")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeArray") (EVar "e")) (EVar "env")) (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CList" (PVar "es"))) (EApp (EApp (EApp (EVar "emitList") (EVar "e")) (EVar "env")) (EVar "es")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CStatic" (PVar "x"))) (EApp (EApp (EApp (EVar "emitStaticData") (EVar "e")) (EVar "env")) (EVar "x")))
(DFunDef false "emitExpr" ((PVar "e") (PVar "env") (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeList") (EVar "e")) (EVar "env")) (EVar "lo")) (EVar "hi")) (EVar "incl")))
(DFunDef false "emitExpr" ((PVar "e") PWild (PVar "other")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported Core IR node ")) (EApp (EVar "ctag") (EVar "other")))))
(DTypeSig false "emitStaticData" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CApp" (PCon "CVar" (PLit (LString "Some")) PWild) (PList (PVar "x")) PWild)) (ETuple (EApp (EVar "staticSomeWord") (EApp (EApp (EApp (EVar "staticWord") (EVar "e")) (EVar "env")) (EVar "x"))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CApp" (PCon "CVar" (PVar "c") PWild) (PVar "args") PWild)) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "c"))) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EVar "args"))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CTuple" (PVar "es"))) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "$tuple")))) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EVar "es"))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CList" (PVar "es"))) (EApp (EApp (EVar "emitConstList") (EVar "e")) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EVar "es"))))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PLit (LString "::")) (PVar "l") (PVar "r") PWild PWild)) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "Cons")))) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EListLit (EVar "l") (EVar "r")))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PCon "CRecord" (PVar "name") (PVar "fields"))) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "name"))) (EApp (EApp (EApp (EVar "staticWords") (EVar "e")) (EVar "env")) (EApp (EApp (EMethodRef "map") (EVar "fieldExpr")) (EVar "fields")))) (EVar "LTCon")))
(DFunDef false "emitStaticData" ((PVar "e") (PVar "env") (PVar "leaf")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "leaf")))
(DTypeSig false "staticWord" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "staticWord" ((PVar "e") (PVar "env") (PVar "x")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitStaticData") (EVar "e")) (EVar "env")) (EVar "x"))))
(DTypeSig false "staticWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "staticWords" ((PVar "e") (PVar "env") (PVar "xs")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "staticWord") (EVar "e")) (EVar "env"))) (EVar "xs")))
(DTypeSig false "emitVar" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitVar" ((PVar "e") (PVar "env") (PVar "x")) (EIf (EBinOp "==" (EVar "x") (ELit (LString "True"))) (ETuple (ELit (LString "3")) (EVar "LTBool")) (EIf (EBinOp "==" (EVar "x") (ELit (LString "False"))) (ETuple (ELit (LString "1")) (EVar "LTBool")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "x")) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "x")) (EIf (EApp (EApp (EVar "isConstantName") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitConstantVar") (EVar "e")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "x"))) (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "x")) (EIf (EBinOp "==" (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "x")) (ELit (LInt 0))) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "x")) (EListLit)) (EApp (EApp (EVar "emitCtorEtaClosure") (EVar "e")) (EVar "x"))) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitEtaClosure") (EVar "e")) (EVar "x")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "x"))) (EApp (EApp (EVar "emitEtaClosure") (EVar "e")) (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "x"))) (EIf (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitExternEtaClosure") (EVar "e")) (EVar "x")) (EIf (EApp (EApp (EVar "isFfiExtern") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitFfiEtaClosure") (EVar "e")) (EVar "x")) (EIf (EApp (EApp (EVar "isImplMethod") (EVar "e")) (EVar "x")) (EApp (EApp (EVar "emitMethodEtaClosure") (EVar "e")) (EVar "x")) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "x")))))))))))))
(DTypeSig false "emitStrExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitStrExtern" ((PVar "e") (PVar "env") (PLit (LString "stringLength")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "cpp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cpp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 16"))))) (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "cpp"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "n")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: stringLength takes one argument"))))))
(DFunDef false "emitStrExtern" ((PVar "e") (PVar "env") (PLit (LString "stringByteLength")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "bp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "bp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoLet false false (PVar "n") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "bp"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "n")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: stringByteLength takes one argument"))))))
(DFunDef false "emitStrExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitPlannedNative") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args")))
(DTypeSig false "emitNumExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitNumExtern" ((PVar "e") (PVar "env") (PLit (LString "intToFloat")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = sitofp i64 "))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " to double"))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "r")) (EVar "LTFloat"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: intToFloat takes exactly one argument"))))))
(DFunDef false "emitNumExtern" ((PVar "e") (PVar "env") (PLit (LString "floatToInt")) (PList (PVar "a"))) (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "llvm.fptosi.sat.i64.f64"))) (EListLit (ETuple (ELit (LString "double")) (EVar "d")))))) (DoLet false false (PVar "hi") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString " = icmp sgt i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 4611686018427387903"))))) (DoLet false false (PVar "rhi") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "rhi"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ", i64 4611686018427387903, i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ""))))) (DoLet false false (PVar "lo") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " = icmp slt i64 "))) (EApp (EVar "$core.display") (EVar "rhi"))) (ELit (LString ", -4611686018427387904"))))) (DoLet false false (PVar "rlo") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "rlo"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString ", i64 -4611686018427387904, i64 "))) (EApp (EVar "$core.display") (EVar "rhi"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "rlo")) (EVar "LTInt")))))
(DFunDef false "emitNumExtern" (PWild PWild (PLit (LString "floatToInt")) PWild) (EApp (EVar "panic") (ELit (LString "llvm: floatToInt takes exactly one argument"))))
(DFunDef false "emitNumExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitPlannedNative") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args")))
(DTypeSig false "plannedOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "NativeArgument")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))))
(DFunDef false "plannedOperands" ((PVar "e") (PVar "env") (PVar "kinds") (PVar "args")) (ELetGroup ((lgb "operand" (clause ((PTuple (PCon "UnboxFloat") (PVar "a"))) (ETuple (ELit (LString "double")) (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "a")))) (clause ((PTuple (PVar "kind") (PVar "a"))) (EApp (EApp (EVar "plannedArgument") (EVar "e")) (ETuple (EVar "kind") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a")))))))) (EApp (EApp (EMethodRef "map") (EVar "operand")) (EApp (EApp (EVar "zip") (EVar "kinds")) (EVar "args")))))
(DTypeSig false "emitPlannedNative" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitPlannedNative" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EMatch (EApp (EVar "emitterCall") (EVar "name")) (arm (PCon "Err" (PVar "fault")) () (EApp (EApp (EVar "gapE") (EVar "e")) (EApp (EMethodRef "display") (EVar "fault")))) (arm (PCon "Ok" (PCon "None")) () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "missing native call plan for ")) (EVar "name")))) (arm (PCon "Ok" (PCon "Some" (PVar "plan"))) () (EIf (EBinOp "/=" (EApp (EVar "lengthS") (EVar "args")) (EFieldAccess (EFieldAccess (EVar "plan") "shape") "loweredCoreArity")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "native call arity mismatch for ")) (EVar "name"))) (EBlock (DoLet false false (PVar "arguments") (EApp (EApp (EApp (EApp (EVar "plannedOperands") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "plan") "arguments")) (EVar "args"))) (DoLet false false (PVar "ty") (EApp (EApp (EApp (EVar "option") (EVar "LTCon")) (ELam ((PVar "value")) (EVar "value"))) (EApp (EVar "fieldNameToLTy") (EFieldAccess (EFieldAccess (EVar "plan") "shape") "resultHead")))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "result") (arm (PCon "ReturnNever") () (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "nonreturning native calls require abort lowering")))) (arm (PCon "ReturnUnit") () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (EFieldAccess (EVar "plan") "symbol")) (EVar "arguments")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit"))))) (arm (POr (PCon "ReturnWord") (PCon "TagInt") (PCon "WrapInt") (PCon "BoxFloat")) () (EBlock (DoLet false false (PVar "result") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "result")) (EIf (EBinOp "==" (EFieldAccess (EVar "plan") "result") (EVar "BoxFloat")) (ELit (LString "double")) (ELit (LString "i64")))) (EFieldAccess (EVar "plan") "symbol")) (EVar "arguments")))) (DoExpr (EMatch (EFieldAccess (EVar "plan") "result") (arm (POr (PCon "TagInt") (PCon "WrapInt")) () (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "result")) (EVar "ty"))) (arm (PCon "BoxFloat") () (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "result")) (EVar "LTFloat"))) (arm PWild () (ETuple (EVar "result") (EVar "ty"))))))))))))))
(DTypeSig false "emitAbortExtern" (TyFun (TyCon "Loc") (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitAbortExtern" (PWild (PVar "e") (PVar "env") (PLit (LString "panicAt")) (PList (PVar "site") (PVar "msg"))) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EListLit (EVar "msg"))) (arm (PList (PVar "m")) () (EBlock (DoLet false false (PVar "raw") (EMatch (EApp (EVar "siteLiteralLoc") (EVar "site")) (arm (PCon "Some" (PVar "l")) () (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "l"))) (arm (PCon "None") () (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "site"))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_panic"))) (EListLit (EVar "m"))) (EVar "raw"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: emitAbortExtern: panicAt takes a site and a message"))))))
(DFunDef false "emitAbortExtern" ((PVar "loc") (PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EIf (EBinOp "==" (EVar "name") (ELit (LString "indexError"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_oob_msg"))) (EListLit (EVar "a"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))) (EIf (EBinOp "==" (EVar "name") (ELit (LString "indexErrorAt"))) (EBlock (DoLet false false (PVar "idx_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_oob_at"))) (EListLit (EVar "idx_raw"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))) (EBlock (DoExpr (EIf (EBinOp "==" (EVar "name") (ELit (LString "panic"))) (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_panic"))) (EListLit (EVar "a"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc"))) (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_exit"))) (EApp (EVar "i64Ops") (EListLit (EVar "a"))))))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit"))))))) (arm (PList (PVar "a") (PVar "b")) () (EIf (EBinOp "==" (EVar "name") (ELit (LString "sliceError"))) (EBlock (DoLet false false (PVar "lo_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoLet false false (PVar "hi_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_slice_oob"))) (EListLit (EVar "lo_raw") (EVar "hi_raw"))) (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))) (EIf (EBinOp "==" (EVar "name") (ELit (LString "indexErrorAtSite"))) (EBlock (DoLet false false (PVar "idx_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitTrapCall") (EVar "e")) (ELit (LString "mdk_oob_at"))) (EListLit (EVar "idx_raw"))) (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a")))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: emitAbortExtern: ")) (EVar "name")) (ELit (LString " takes two arguments"))))))) (arm PWild () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: emitAbortExtern: ")) (EVar "name")) (ELit (LString " bad arity")))))))
(DTypeSig false "emitArrIntrinsic" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitArrIntrinsic" ((PVar "e") (PVar "env") (PLit (LString "arrayLength")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "arr")) () (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EApp (EApp (EVar "loadTag") (EVar "e")) (EVar "arr"))) (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: arrayLength takes one argument"))))))
(DFunDef false "emitArrIntrinsic" ((PVar "e") (PVar "env") (PLit (LString "arrayGetUnsafe")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "i") (PVar "arr")) () (EBlock (DoLet false false (PVar "idx_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "i"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "loadFieldDyn") (EVar "e")) (EVar "arr")) (EVar "idx_raw")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: arrayGetUnsafe takes two arguments"))))))
(DFunDef false "emitArrIntrinsic" ((PVar "e") (PVar "env") (PLit (LString "arraySetUnsafe")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "i") (PVar "x") (PVar "arr")) () (EBlock (DoLet false false (PVar "idx_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "i"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeFieldDyn") (EVar "e")) (EVar "arr")) (EVar "idx_raw")) (EVar "x"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: arraySetUnsafe takes three arguments"))))))
(DFunDef false "emitArrIntrinsic" ((PVar "e") PWild (PVar "name") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported array intrinsic ")) (EVar "name"))))
(DTypeSig false "emitCharExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitCharExtern" ((PVar "e") (PVar "env") (PLit (LString "charCode")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (ETuple (EVar "a") (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: charCode takes one argument"))))))
(DFunDef false "emitCharExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitPlannedNative") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args")))
(DTypeSig false "emitNetExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitNetExtern" ((PVar "e") (PVar "env") (PLit (LString "socketFd")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "s")) () (ETuple (EVar "s") (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: socketFd takes one argument"))))))
(DFunDef false "emitNetExtern" ((PVar "e") (PVar "env") (PLit (LString "listenSocketFd")) (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "s")) () (ETuple (EVar "s") (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: listenSocketFd takes one argument"))))))
(DFunDef false "emitNetExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitPlannedNative") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args")))
(DTypeSig false "emitVmExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitVmExtern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (EBlock (DoLet false true (PVar "call") (ELam ((PVar "arity")) (ELam ((PVar "expected")) (ELam ((PVar "symbol")) (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EVar "args")) (EVar "arity")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " takes "))) (EVar "expected"))) (EBlock (DoLet false false (PVar "operands") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoLet false false (PVar "result") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "result")) (ELit (LString "i64"))) (EVar "symbol")) (EApp (EVar "i64Ops") (EVar "operands"))))) (DoExpr (ETuple (EVar "result") (EVar "LTCon"))))))))) (DoExpr (EMatch (EVar "name") (arm (PLit (LString "vmOpenSession")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 1))) (ELit (LString "one argument"))) (ELit (LString "mdk_vm_open_session")))) (arm (PLit (LString "vmLoadInput")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "loadsObjects")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "call") (ELit (LInt 3))) (ELit (LString "three arguments"))) (ELit (LString "mdk_vm_load_input")))))) (arm (PLit (LString "vmRunValue")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_run_value")))) (arm (PLit (LString "vmReadBinding")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_read_binding")))) (arm (PLit (LString "vmValueScalar")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_value_scalar")))) (arm (PLit (LString "vmLoadObject")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "loadsObjects")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_load_object")))))) (arm (PLit (LString "vmPackageInterface")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 1))) (ELit (LString "one argument"))) (ELit (LString "mdk_vm_package_interface")))) (arm (PLit (LString "vmRunInt")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 2))) (ELit (LString "two arguments"))) (ELit (LString "mdk_vm_run_int")))) (arm (PLit (LString "vmRunScalar")) () (EApp (EApp (EApp (EVar "call") (ELit (LInt 3))) (ELit (LString "three arguments"))) (ELit (LString "mdk_vm_run_scalar")))) (arm (PLit (LString "vmExecuteReported")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "loadsObjects")) (EVar "True"))) (DoExpr (EApp (EApp (EApp (EVar "call") (ELit (LInt 7))) (ELit (LString "seven arguments"))) (ELit (LString "mdk_vm_execute_reported")))))) (arm PWild () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported VM extern ")) (EVar "name"))))))))
(DTypeSig false "emitBitBin" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitBitBin" ((PVar "e") (PVar "env") (PVar "sym") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a") (PVar "b")) () (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "b"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (EVar "sym")) (EApp (EVar "i64Ops") (EListLit (EVar "x") (EVar "y")))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "r")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: ")) (EVar "sym")) (ELit (LString " takes two arguments")))))))
(DTypeSig false "emitBitExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitBitExtern" ((PVar "e") (PVar "env") (PVar "name0") (PVar "args")) (ELetGroup ((lgb "go" (clause ((PLit (LString "bitAnd"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_bit_and"))) (EVar "args"))) (clause ((PLit (LString "bitOr"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_bit_or"))) (EVar "args"))) (clause ((PLit (LString "bitXor"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_bit_xor"))) (EVar "args"))) (clause ((PLit (LString "shiftLeft"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_shift_left"))) (EVar "args"))) (clause ((PLit (LString "shiftRight"))) (EApp (EApp (EApp (EApp (EVar "emitBitBin") (EVar "e")) (EVar "env")) (ELit (LString "mdk_shift_right"))) (EVar "args"))) (clause ((PLit (LString "intBitAnd"))) (EApp (EVar "go") (ELit (LString "bitAnd")))) (clause ((PLit (LString "intBitOr"))) (EApp (EVar "go") (ELit (LString "bitOr")))) (clause ((PLit (LString "intBitXor"))) (EApp (EVar "go") (ELit (LString "bitXor")))) (clause ((PLit (LString "intShiftLeft"))) (EApp (EVar "go") (ELit (LString "shiftLeft")))) (clause ((PLit (LString "intShiftRight"))) (EApp (EVar "go") (ELit (LString "shiftRight")))) (clause ((PLit (LString "intBitNot"))) (EApp (EVar "go") (ELit (LString "bitNot")))) (clause ((PLit (LString "bitNot"))) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "a"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_bit_not"))) (EApp (EVar "i64Ops") (EListLit (EVar "x")))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "r")) (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: bitNot takes one argument")))))) (clause ((PVar "name")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported bit extern ")) (EVar "name")))))) (EApp (EVar "go") (EVar "name0"))))
(DTypeSig false "emitFixedWidthTruncate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitFixedWidthTruncate" ((PVar "e") (PVar "env") (PVar "mask") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "taggedMask") (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "mask") (ELit (LInt 2))) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "taggedMask"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTInt"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: a fixed-width truncation takes one argument"))))))
(DTypeSig false "emitFixedWidthExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u8Truncate")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitFixedWidthTruncate") (EVar "e")) (EVar "env")) (ELit (LInt 255))) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u16Truncate")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitFixedWidthTruncate") (EVar "e")) (EVar "env")) (ELit (LInt 65535))) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u32Truncate")) (PList (PVar "a"))) (ETuple (EApp (EApp (EVar "tagU32") (EVar "e")) (EApp (EApp (EApp (EVar "u32TruncateRaw") (EVar "e")) (EVar "env")) (EVar "a"))) (EVar "LTInt")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u32Truncate")) (PVar "args")) (EApp (EApp (EApp (EApp (EVar "emitFixedWidthTruncate") (EVar "e")) (EVar "env")) (ELit (LInt 4294967295))) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "i32Truncate")) (PList (PVar "a"))) (ETuple (EApp (EApp (EVar "tagI32") (EVar "e")) (EApp (EApp (EApp (EVar "u32TruncateRaw") (EVar "e")) (EVar "env")) (EVar "a"))) (EVar "LTInt")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u8ToInt")) (PVar "args")) (EApp (EApp (EApp (EVar "emitFixedWidthToInt") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u16ToInt")) (PVar "args")) (EApp (EApp (EApp (EVar "emitFixedWidthToInt") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "u32ToInt")) (PVar "args")) (EApp (EApp (EApp (EVar "emitFixedWidthToInt") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") (PVar "env") (PLit (LString "i32ToInt")) (PVar "args")) (EApp (EApp (EApp (EVar "emitFixedWidthToInt") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitFixedWidthExtern" ((PVar "e") PWild (PVar "name") (PVar "args")) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no fixed-width lowering of ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " at "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "args"))))) (ELit (LString " arguments")))))
(DTypeSig false "emitFixedWidthToInt" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitFixedWidthToInt" ((PVar "e") (PVar "env") (PVar "args")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "a")) () (ETuple (EVar "a") (EVar "LTInt"))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: a fixed-width widening takes one argument"))))))
(DTypeSig false "emitU64Extern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitU64Extern" ((PVar "e") (PVar "env") (PLit (LString "u64TruncateToInt")) (PList (PVar "a"))) (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (EVar "LTInt")))
(DFunDef false "emitU64Extern" (PWild PWild (PLit (LString "u64TruncateToInt")) PWild) (EApp (EVar "panic") (ELit (LString "llvm: u64TruncateToInt takes one argument"))))
(DFunDef false "emitU64Extern" ((PVar "e") (PVar "env") (PLit (LString "i64FromBits")) (PVar "args")) (ETuple (EApp (EApp (EVar "boxI64") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitU64Kernel") (EVar "e")) (EVar "env")) (ELit (LString "i64FromBits"))) (EVar "args"))) (EVar "LTI64")))
(DFunDef false "emitU64Extern" ((PVar "e") (PVar "env") (PVar "name") (PVar "args")) (ETuple (EApp (EApp (EVar "boxU64") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitU64Kernel") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "args"))) (EVar "LTU64")))
(DTypeSig false "emitU64Raw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EIf (EBinOp "&&" (EApp (EVar "isBoxed64Head") (EVar "tag")) (EApp (EVar "isArithOp") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64RawArith") (EVar "e")) (EVar "env")) (EApp (EVar "isI64Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site")) (EIf (EVar "otherwise") (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CVar" (PVar "x") (PVar "a"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTU64U"))) () (EVar "reg")) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitU64RawApp") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "a"))) (ETuple (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "a")) (EListLit))))))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawIf") (EVar "e")) (EVar "env")) (EVar "RawU64")) (EVar "c")) (EVar "t")) (EVar "f")))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "emitRawBlock") (EVar "e")) (EVar "env")) (EVar "RawU64")) (EVar "stmts")))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") (PVar "a") (PVar "bid")) (PVar "e1") (PVar "e2"))) (EMatch (EVar "e1") (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "a")) (EVar "bid"))) (EVar "e1")) (EVar "e2")))))) (arm PWild () (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (EVar "e2")))))
(DFunDef false "emitU64Raw" ((PVar "e") (PVar "env") (PVar "ex")) (EApp (EApp (EApp (EApp (EVar "emitU64RawApp") (EVar "e")) (EVar "env")) (EVar "ex")) (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit))))
(DTypeSig false "emitU64RawApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyTuple (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "CExpr"))) (TyCon "String"))))))
(DFunDef false "emitU64RawApp" ((PVar "e") (PVar "env") (PVar "ex") (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "isW64RawKernel") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EApp (EVar "lengthS") (EVar "args"))) (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")))) (EApp (EApp (EApp (EApp (EVar "emitU64Kernel") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EVar "args")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EApp (EApp (EVar "rawWorkerReturning") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (EVar "RawU64")) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "w"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCall") (EVar "e")) (EVar "NoTailCall")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "emitU64RawApp" ((PVar "e") (PVar "env") (PVar "ex") PWild) (EApp (EApp (EVar "unboxU64") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))
(DTypeSig false "emitRawWorkerCall" (TyFun (TyCon "Emit") (TyFun (TyCon "CallModifier") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "RawWorker") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String"))))))))
(DFunDef false "emitRawWorkerCall" ((PVar "e") (PVar "modifier") (PVar "env") (PVar "sym") (PCon "RawWorker" PWild (PVar "ks") (PVar "r")) (PVar "args")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EApp (EApp (EVar "emitRawArgs") (EVar "e")) (EVar "env")) (EVar "False")) (EVar "ks")) (EVar "args"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "modifier")) (EApp (EVar "Generated") (EVar "sym"))) (EApp (EVar "rawKindTy") (EVar "r"))) (EVar "ops"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EVar "res"))))
(DTypeSig false "emitRawArgs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "RawKind")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))))
(DFunDef false "emitRawArgs" ((PVar "e") (PVar "env") (PVar "last") (PVar "kinds0") (PVar "args0")) (ELetGroup ((lgb "handed" (clause () (EIf (EVar "last") (EApp (EApp (EApp (EVar "boxesHandedOn") (EVar "env")) (EVar "kinds0")) (EVar "args0")) (EListLit)))) (lgb "once" (clause ((PVar "x")) (EBinOp "==" (EApp (EVar "lengthS") (EApp (EApp (EVar "filterList") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "x")))) (EVar "handed"))) (ELit (LInt 1))))) (lgb "go" (clause ((PCons (PCon "RawF64B") (PVar "ks")) (PCons (PCon "CVar" (PVar "x") PWild) (PVar "rest"))) (EIf (EApp (EVar "once") (EVar "x")) (EBlock (DoLet false false (PVar "reg") (EApp (EApp (EApp (EVar "option") (ELit (LString ""))) (EVar "fst")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")))) (DoExpr (EBinOp "::" (ETuple (ELit (LString "double")) (EVar "reg")) (EBinOp "::" (ETuple (ELit (LString "slot")) (EVar "reg")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "rest")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PCons (PCon "RawF64B") (PVar "ks")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "w")) (EApp (EApp (EApp (EVar "emitFloatPair") (EVar "e")) (EVar "env")) (EVar "a"))) (DoExpr (EBinOp "::" (ETuple (ELit (LString "double")) (EVar "d")) (EBinOp "::" (ETuple (ELit (LString "i64")) (EVar "w")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "rest"))))))) (clause ((PCons (PVar "k") (PVar "ks")) (PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PVar "op") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "a"))) (DoExpr (EBinOp "::" (ETuple (EApp (EVar "rawKindTy") (EVar "k")) (EVar "op")) (EApp (EApp (EVar "go") (EVar "ks")) (EVar "rest")))))) (clause (PWild PWild) (EListLit)))) (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "ty") (PVar "op"))) (EIf (EBinOp "==" (EVar "ty") (ELit (LString "slot"))) (ETuple (ELit (LString "i64")) (EApp (EApp (EVar "loadBoxSlot") (EVar "e")) (EVar "op"))) (ETuple (EVar "ty") (EVar "op"))))) (EApp (EApp (EVar "go") (EVar "kinds0")) (EVar "args0")))))
(DTypeSig false "emitRawFlow" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "emitRawFlow" ((PVar "e") (PVar "env") (PVar "k") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawIf") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "c")) (EVar "t")) (EVar "f"))))
(DFunDef false "emitRawFlow" ((PVar "e") (PVar "env") (PVar "k") (PCon "CBlock" (PVar "stmts"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "emitRawBlock") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "stmts"))))
(DFunDef false "emitRawFlow" ((PVar "e") (PVar "env") (PVar "k") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EVar "Some") (EApp (EVar "fst") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))))
(DFunDef false "emitRawFlow" (PWild PWild PWild (PCon "CLet" PWild PWild (PCon "CLam" PWild PWild) PWild)) (EVar "None"))
(DFunDef false "emitRawFlow" ((PVar "e") (PVar "env") (PVar "k") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "e1") (PVar "e2"))) (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (EVar "k")) (EVar "e2"))))
(DFunDef false "emitRawFlow" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "emitRawIf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "String"))))))))
(DFunDef false "emitRawIf" ((PVar "e") (PVar "env") (PVar "k") (PVar "c") (PVar "t") (PVar "f")) (EBlock (DoLet false false (PVar "ty") (EApp (EVar "rawKindTy") (EVar "k"))) (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "then")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "else")) (EVar "n"))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "end")) (EVar "n"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString " = alloca "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoLet false false (PVar "tv") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "tv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoLet false false (PVar "fv") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "fv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitRawBlock" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "String"))))))
(DFunDef false "emitRawBlock" ((PVar "e") (PVar "env0") (PVar "k") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "ex"))) (clause ((PVar "env") (PCons (PVar "s") (PVar "rest"))) (EMatch (EVar "rest") (arm (PList) () (EApp (EApp (EApp (EVar "rawOfWord") (EVar "e")) (EVar "k")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitBlockLast") (EVar "e")) (EVar "env")) (EVar "s"))))) (arm PWild () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EVar "rest"))))) (clause (PWild (PList)) (EApp (EApp (EApp (EVar "rawOfWord") (EVar "e")) (EVar "k")) (EApp (EVar "fst") (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "empty block")))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitRawAs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyCon "String"))))))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawU64") (PVar "a")) (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawU32") (PVar "a")) (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawI32") (PVar "a")) (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawF64") (PVar "a")) (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawF64B") (PVar "a")) (EMatch (EApp (EApp (EApp (EApp (EVar "emitRawFlow") (EVar "e")) (EVar "env")) (EVar "RawF64B")) (EVar "a")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EApp (EApp (EVar "packFloat") (EVar "e")) (EApp (EApp (EApp (EVar "emitFloatPair") (EVar "e")) (EVar "env")) (EVar "a"))))))
(DFunDef false "emitRawAs" ((PVar "e") (PVar "env") (PCon "RawWord") (PVar "a")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a"))))
(DTypeSig false "emitRawWorkerCallW" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "RawWorker") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "LTy") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitRawWorkerCallW" ((PVar "e") (PVar "env") (PVar "sym") (PVar "w") (PVar "args") (PVar "resTy")) (EBlock (DoLet false false (PVar "modifier") (EIf (EApp (EApp (EVar "sameRawKind") (EApp (EVar "rawWorkerRet") (EVar "w"))) (EVar "RawWord")) (EUnOp "!" (EFieldAccess (EVar "e") "nativeCallModifier")) (EVar "NoTailCall"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCall") (EVar "e")) (EVar "modifier")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (DoLet false false (PVar "ret") (EApp (EVar "rawWorkerRet") (EVar "w"))) (DoLet false false (PVar "ty") (EMatch (EVar "ret") (arm (PCon "RawU64") () (EVar "LTU64")) (arm (POr (PCon "RawU32") (PCon "RawI32")) () (EVar "LTInt")) (arm (POr (PCon "RawF64") (PCon "RawF64B")) () (EVar "LTFloat")) (arm (PCon "RawWord") () (EVar "resTy")))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "wordOfRaw") (EVar "e")) (EVar "ret")) (EVar "r")) (EVar "ty")))))
(DTypeSig false "emitU32Raw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "emitU32Raw" (PWild PWild (PCon "CLit" (PCon "LInt" (PVar "n")))) (EApp (EVar "u32Const") (EVar "n")))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site"))) (EIf (EBinOp "&&" (EApp (EVar "isW32Head") (EVar "tag")) (EApp (EVar "isArithOp") (EVar "op"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU32RawArith") (EVar "e")) (EVar "env")) (EApp (EVar "isI32Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site")) (EIf (EVar "otherwise") (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "CBinPrim") (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CVar" (PVar "x") (PVar "a"))) (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTU32U"))) () (EVar "reg")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTI32U"))) () (EVar "reg")) (arm PWild () (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "CVar") (EVar "x")) (EVar "a"))))))))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawIf") (EVar "e")) (EVar "env")) (EVar "RawU32")) (EVar "c")) (EVar "t")) (EVar "f")))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "emitRawBlock") (EVar "e")) (EVar "env")) (EVar "RawU32")) (EVar "stmts")))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") (PVar "a") (PVar "bid")) (PVar "e1") (PVar "e2"))) (EMatch (EVar "e1") (arm (PCon "CLam" PWild PWild) () (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "False")) (EApp (EApp (EApp (EVar "PVar") (EVar "x")) (EVar "a")) (EVar "bid"))) (EVar "e1")) (EVar "e2")))))) (arm PWild () (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "e1")) (EVar "e2"))) (EVar "e2")))))
(DFunDef false "emitU32Raw" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PList (PVar "a"))) ((GBool (EBinOp "&&" (EApp (EVar "isTruncate32") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")))))) (EApp (EApp (EApp (EVar "u32TruncateRaw") (EVar "e")) (EVar "env")) (EVar "a"))) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))) (EMatch (EApp (EApp (EApp (EVar "rawWorkerReturning32") (EVar "e")) (EVar "f")) (EApp (EVar "lengthS") (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "w"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCall") (EVar "e")) (EVar "NoTailCall")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))))) (arm PWild () (EApp (EApp (EVar "untagU32") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))))
(DTypeSig false "bindLetRaw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "bindLetRaw" ((PVar "e") (PVar "env") (PVar "x") (PVar "bid") (PCon "CVar" (PVar "y") (PVar "a")) PWild) (EMatch (EApp (EApp (EVar "omLookup") (EVar "y")) (EVar "env")) (arm (PCon "Some" (PVar "entry")) () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EVar "entry"))) (EVar "env"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "CVar") (EVar "y")) (EVar "a"))))) (EVar "env")))))
(DFunDef false "bindLetRaw" ((PVar "e") (PVar "env") (PVar "x") (PVar "bid") (PVar "ex") (PVar "scope")) (EIf (EApp (EVar "isFloatLit") (EVar "ex")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (EVar "env")) (EIf (EBinOp "&&" (EApp (EApp (EVar "mayBeFloat") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "floatComputes") (EVar "e")) (EVar "env")) (EVar "ex"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EApp (EApp (EVar "bindFloat") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "ex")) (EVar "scope"))) (EVar "env")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "staticIsU64") (EVar "e")) (EVar "env")) (EVar "ex")) (EBinOp "<=" (EApp (EApp (EApp (EApp (EVar "u64Escapes") (EVar "e")) (EVar "x")) (EVar "False")) (EVar "scope")) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "LTU64U"))) (EVar "env")) (EBlock (DoLet false false (PVar "k") (EApp (EApp (EApp (EVar "static32Kind") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EIf (EApp (EVar "isRaw32") (EVar "k")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "ex")) (EApp (EVar "w32LocalLTy") (EVar "k")))) (EVar "env")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))) (EVar "env")))))))))
(DTypeSig false "bindFloat" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "bindFloat" ((PVar "e") (PVar "env") (PVar "x") (PVar "ex") (PVar "scope")) (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EApp (EApp (EVar "floatReads") (EApp (EApp (EVar "argDoubles") (EVar "e")) (EVar "env"))) (EVar "floatLetBudget")) (EVar "x")) (EVar "scope"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EVar "reads") "asWord") (ELit (LInt 0))) (ETuple (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "LTFloatU")) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "w")) (EApp (EApp (EApp (EVar "emitFloatPair") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "w") (ELit (LString "0"))) (EBinOp "==" (EFieldAccess (EVar "reads") "asWord") (ELit (LInt 1)))) (ETuple (EVar "d") (EVar "LTFloatU")) (EBlock (DoLet false false (PVar "reg") (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "%"))) (EVar "d")) (EVar "d") (EApp (EApp (EVar "copyDouble") (EVar "e")) (EVar "d")))) (DoExpr (ETuple (EVar "reg") (EApp (EApp (EApp (EVar "openBoxSlot") (EVar "e")) (EVar "reg")) (EVar "w"))))))))))))
(DTypeSig false "emitU32RawArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "emitU32RawArith" ((PVar "e") (PVar "env") (PVar "signed") (PVar "op") (PVar "l") (PVar "r") (PVar "site")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EBlock (DoLet false false (PVar "wide") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "wide"))) (ELit (LString " = zext i32 "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString " to i64"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EVar "e")) (EVar "op")) (EVar "wide")) (EVar "site"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDivRem") (EVar "e")) (EVar "signed")) (ELit (LString "i32"))) (EVar "op")) (EVar "a")) (EVar "b")))) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "u64Op") (EVar "op")))) (ELit (LString " i32 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EVar "res")))))))
(DTypeSig false "emitU32Cmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitU32Cmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EVar "u64Pred") (EVar "op")))) (ELit (LString " i32 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig false "u32TruncateRaw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "u32TruncateRaw" ((PVar "e") (PVar "env") (PVar "x")) (EBlock (DoLet false false (PVar "i") (EApp (EApp (EApp (EVar "intRaw") (EVar "e")) (EVar "env")) (EVar "x"))) (DoLet false false (PVar "t") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString " = trunc i64 "))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " to i32"))))) (DoExpr (EVar "t"))))
(DTypeSig false "intRaw" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "intRaw" ((PVar "e") (PVar "env") (PVar "x0")) (ELetGroup ((lgb "go" (clause ((PVar "x")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "x")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f") PWild) (PVar "args")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "f")) (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x")))) (EMatch (ETuple (EApp (EVar "intRawBitOp") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f"))) (EVar "args")) (arm (PTuple (PCon "Some" (PVar "instr")) (PList (PVar "a") (PVar "b"))) () (EBlock (DoLet false false (PVar "p") (EApp (EVar "go") (EVar "a"))) (DoLet false false (PVar "q") (EApp (EVar "go") (EVar "b"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "q"))) (ELit (LString ""))))) (DoExpr (EVar "r")))) (arm PWild () (EMatch (ETuple (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "f")) (EVar "args")) (arm (PTuple (PLit (LString "u32ToInt")) (PList (PVar "a"))) () (EBlock (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = zext i32 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to i64"))))) (DoExpr (EVar "z")))) (arm (PTuple (PLit (LString "i32ToInt")) (PList (PVar "a"))) () (EBlock (DoLet false false (PVar "v") (EApp (EApp (EApp (EVar "emitU32Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "z") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "z"))) (ELit (LString " = sext i32 "))) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString " to i64"))))) (DoExpr (EVar "z")))) (arm (PTuple (PLit (LString "intBitNot")) (PList (PVar "a"))) () (EBlock (DoLet false false (PVar "p") (EApp (EVar "go") (EVar "a"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = xor i64 "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", -1"))))) (DoExpr (EVar "r")))) (arm PWild () (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x")))))))))) (arm PWild () (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))))))))) (EApp (EVar "go") (EVar "x0"))))
(DTypeSig false "emitU64RawArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyCon "String")))))))))
(DFunDef false "emitU64RawArith" ((PVar "e") (PVar "env") (PVar "signed") (PVar "op") (PVar "l") (PVar "r") (PVar "site")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitW64Op") (EVar "e")) (EVar "signed")) (EVar "op")) (EVar "a")) (EVar "b")) (EVar "site")))))
(DTypeSig false "emitU64Kernel" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "String"))))))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64Truncate")) (PList (PVar "a"))) (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a")))))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "i64FromBits")) (PList (PVar "a"))) (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "i64ToBits")) (PList (PVar "a"))) (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64BitAnd")) (PList (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Bin") (EVar "e")) (EVar "env")) (ELit (LString "and"))) (EVar "a")) (EVar "b")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64BitOr")) (PList (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Bin") (EVar "e")) (EVar "env")) (ELit (LString "or"))) (EVar "a")) (EVar "b")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64BitXor")) (PList (PVar "a") (PVar "b"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Bin") (EVar "e")) (EVar "env")) (ELit (LString "xor"))) (EVar "a")) (EVar "b")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64ShiftLeft")) (PList (PVar "a") (PVar "k"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Shift") (EVar "e")) (EVar "env")) (ELit (LString "shl"))) (EVar "a")) (EVar "k")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64ShiftRight")) (PList (PVar "a") (PVar "k"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Shift") (EVar "e")) (EVar "env")) (ELit (LString "lshr"))) (EVar "a")) (EVar "k")))
(DFunDef false "emitU64Kernel" ((PVar "e") (PVar "env") (PLit (LString "u64MulHigh")) (PList (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "y") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "b"))) (DoLet false false (PVar "wa") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "wa"))) (ELit (LString " = zext i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString " to i128"))))) (DoLet false false (PVar "wb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "wb"))) (ELit (LString " = zext i64 "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString " to i128"))))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = mul i128 "))) (EApp (EVar "$core.display") (EVar "wa"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "wb"))) (ELit (LString ""))))) (DoLet false false (PVar "h") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString " = lshr i128 "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", 64"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = trunc i128 "))) (EApp (EVar "$core.display") (EVar "h"))) (ELit (LString " to i64"))))) (DoExpr (EVar "r"))))
(DFunDef false "emitU64Kernel" (PWild PWild (PVar "name") PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "llvm: U64 kernel ")) (EVar "name")) (ELit (LString " applied to the wrong arguments")))))
(DTypeSig false "emitU64Bin" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "String")))))))
(DFunDef false "emitU64Bin" ((PVar "e") (PVar "env") (PVar "instr") (PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "y") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "b"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "y"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitU64Shift" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyCon "String")))))))
(DFunDef false "emitU64Shift" ((PVar "e") (PVar "env") (PVar "instr") (PVar "a") (PVar "k")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "a"))) (DoLet false false (PVar "n") (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "k"))))) (DoLet false false (PVar "inRange") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "inRange"))) (ELit (LString " = icmp ult i64 "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ", 64"))))) (DoLet false false (PVar "masked") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "masked"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ", 63"))))) (DoLet false false (PVar "shifted") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "shifted"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "instr"))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "masked"))) (ELit (LString ""))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EVar "inRange"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "shifted"))) (ELit (LString ", i64 0"))))) (DoExpr (EVar "r"))))
(DTypeAlias false "ExternEmitter" () (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DTypeSig false "externEmitter" (TyFun (TyCon "Loc") (TyFun (TyCon "LlvmFamily") (TyApp (TyCon "Option") (TyCon "ExternEmitter")))))
(DFunDef false "externEmitter" (PWild (PCon "LlvmStr")) (EApp (EVar "Some") (EVar "emitStrExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmNum")) (EApp (EVar "Some") (EVar "emitNumExtern")))
(DFunDef false "externEmitter" ((PVar "loc") (PCon "LlvmAbort")) (EApp (EVar "Some") (EApp (EVar "emitAbortExtern") (EVar "loc"))))
(DFunDef false "externEmitter" (PWild (PCon "LlvmArrIntrinsic")) (EApp (EVar "Some") (EVar "emitArrIntrinsic")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmChar")) (EApp (EVar "Some") (EVar "emitCharExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmNet")) (EApp (EVar "Some") (EVar "emitNetExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmBit")) (EApp (EVar "Some") (EVar "emitBitExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmFixedWidth")) (EApp (EVar "Some") (EVar "emitFixedWidthExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmU64")) (EApp (EVar "Some") (EVar "emitU64Extern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmVm")) (EApp (EVar "Some") (EVar "emitVmExtern")))
(DFunDef false "externEmitter" (PWild (PCon "LlvmArrayMakeWith")) (EApp (EVar "Some") (ELam ((PVar "e") (PVar "env") PWild (PVar "args")) (EApp (EApp (EApp (EVar "emitArrayMakeWith") (EVar "e")) (EVar "env")) (EVar "args")))))
(DFunDef false "externEmitter" (PWild (POr (PCon "LlvmIo") (PCon "LlvmArrLeaf") (PCon "LlvmByteBlock") (PCon "LlvmStrChar") (PCon "LlvmUnicode") (PCon "LlvmAdt") (PCon "LlvmEnv") (PCon "LlvmFile") (PCon "LlvmRng") (PCon "LlvmHash") (PCon "LlvmDebugLit") (PCon "LlvmPerf"))) (EApp (EVar "Some") (EVar "emitPlannedNative")))
(DFunDef false "externEmitter" (PWild (POr (PCon "LlvmRefCell") (PCon "LlvmConstant") (PCon "LlvmFallthrough"))) (EVar "None"))
(DTypeSig false "emitExternApplied" (TyFun (TyCon "Loc") (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitExternApplied" ((PVar "loc") (PVar "e") (PVar "env") (PVar "symbol") (PVar "args")) (EBlock (DoLet false false (PVar "fname") (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "symbol"))) (DoLet false false (PVar "site") (EApp (EApp (EVar "siteImm") (EVar "e")) (EVar "loc"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "fname") (ELit (LString "stringSliceBytes"))) (EBinOp "/=" (EVar "site") (ELit (LString "0")))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "ops") (EBinOp "++" (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (EListLit (EApp (EApp (EVar "siteOperand") (EVar "e")) (EVar "site"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_slice_bytes_at"))) (EApp (EVar "i64Ops") (EVar "ops"))))) (DoExpr (ETuple (EVar "r") (EVar "LTStr")))) (EMatch (EApp (EVar "llvmFamily") (EVar "fname")) (arm (PCon "Some" (PVar "f")) () (EMatch (EApp (EApp (EVar "externEmitter") (EVar "loc")) (EVar "f")) (arm (PCon "Some" (PVar "fn")) () (EApp (EApp (EApp (EApp (EVar "fn") (EVar "e")) (EVar "env")) (EVar "fname")) (EVar "args"))) (arm (PCon "None") () (EApp (EVar "panic") (EApp (EVar "notAnExternFamily") (EVar "fname")))))) (arm (PCon "None") () (EApp (EVar "panic") (EApp (EVar "notAnExternFamily") (EVar "fname")))))))))
(DTypeSig false "emitFfiCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitFfiCall" ((PVar "e") (PVar "env") (PVar "fname") (PVar "args")) (EMatch (EApp (EApp (EVar "ffiSigOf") (EVar "e")) (EVar "fname")) (arm (PCon "None") () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "not a user-declared extern: ")) (EVar "fname")))) (arm (PCon "Some" (PTuple (PVar "ptys") (PVar "rty"))) () (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EIf (EBinOp "/=" (EApp (EVar "lengthS") (EVar "argOps")) (EApp (EVar "lengthS") (EVar "ptys"))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "foreign call '")) (EApp (EVar "$core.display") (EVar "fname"))) (ELit (LString "' applied to "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "argOps"))))) (ELit (LString " argument(s) but declared with "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "lengthS") (EVar "ptys"))))) (ELit (LString " — partial application of an FFI extern is not supported")))) (EBlock (DoLet false false (PTuple (PVar "cargs") (PVar "abufs")) (EApp (EApp (EApp (EApp (EVar "ffiMarshalOut") (EVar "e")) (EListLit)) (EVar "ptys")) (EVar "argOps"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "ffiEmitCall") (EVar "e")) (EApp (EApp (EVar "ffiSymOf") (EVar "e")) (EVar "fname"))) (EVar "rty")) (EVar "cargs"))) (DoExpr (EApp (EApp (EVar "ffiArrayCopyBack") (EVar "e")) (EVar "abufs"))) (DoExpr (EVar "r")))))))))
(DTypeSig false "emitBin" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitBin" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site")) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitCmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EIf (EApp (EVar "isArithOp") (EVar "op")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArith") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site")) (EIf (EBinOp "==" (EVar "op") (ELit (LString "::"))) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Cons"))) (EListLit (EVar "lv") (EVar "rv"))))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "++"))) (EApp (EApp (EApp (EVar "emitConcatChain") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "flattenConcat") (EVar "l")) (EListLit (EVar "r")))) (EIf (EVar "otherwise") (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "unsupported binary operator '")) (EVar "op")) (ELit (LString "'")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))))
(DTypeSig false "emitConcatChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitConcatChain" ((PVar "e") (PVar "env") (PCons (PVar "first") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "v0") (PVar "t0")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "first"))) (DoExpr (EMatch (EVar "t0") (arm (PCon "LTStr") () (EIf (EBinOp ">=" (EApp (EVar "lengthS") (EVar "rest")) (ELit (LInt 2))) (EApp (EApp (EApp (EApp (EVar "emitStrConcatN") (EVar "e")) (EVar "env")) (EVar "v0")) (EVar "rest")) (EApp (EApp (EApp (EApp (EApp (EVar "concatFoldEmit") (EVar "e")) (EVar "env")) (EVar "v0")) (EVar "LTStr")) (EVar "rest")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "concatFoldEmit") (EVar "e")) (EVar "env")) (EVar "v0")) (EVar "t0")) (EVar "rest")))))))
(DFunDef false "emitConcatChain" ((PVar "e") PWild (PList)) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "empty '++' operand chain"))))
(DTypeSig false "concatFoldEmit" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "LTy") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "concatFoldEmit" ((PVar "e") (PVar "env") (PVar "reg0") (PVar "ty0") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "v") (PVar "t") (PList)) (ETuple (EVar "v") (EVar "t"))) (clause ((PVar "v") (PVar "t") (PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoLet false false (PVar "r2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EMatch (EVar "t") (arm (PCon "LTStr") () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r2")) (ELit (LString "i64"))) (ELit (LString "mdk_string_append"))) (EApp (EVar "i64Ops") (EListLit (EVar "v") (EVar "rv")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "r2")) (EVar "LTStr")) (EVar "xs"))))) (arm (PCon "LTCon") () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r2")) (ELit (LString "i64"))) (ELit (LString "mdk_list_append"))) (EApp (EVar "i64Ops") (EListLit (EVar "v") (EVar "rv")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "r2")) (EVar "LTCon")) (EVar "xs"))))) (arm PWild () (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r2")) (ELit (LString "i64"))) (ELit (LString "mdk_append"))) (EApp (EVar "i64Ops") (EListLit (EVar "v") (EVar "rv")))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "r2")) (EVar "LTUnknown")) (EVar "xs"))))))))))) (EApp (EApp (EApp (EVar "go") (EVar "reg0")) (EVar "ty0")) (EVar "xs0"))))
(DTypeSig false "emitStrConcatN" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitStrConcatN" ((PVar "e") (PVar "env") (PVar "v0") (PVar "rest")) (EBlock (DoLet false false (PVar "ops") (EBinOp "::" (EVar "v0") (EApp (EApp (EApp (EVar "emitOperandWords") (EVar "e")) (EVar "env")) (EVar "rest")))) (DoLet false false (PVar "n") (EApp (EVar "lengthS") (EVar "ops"))) (DoLet false false (PVar "arr") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "arr"))) (ELit (LString " = alloca i64, i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "storeArgv") (EVar "e")) (EVar "arr")) (EVar "ops")) (ELit (LInt 0)))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_append_n"))) (EListLit (ETuple (ELit (LString "i64")) (EApp (EVar "intToString") (EVar "n"))) (ETuple (ELit (LString "ptr")) (EVar "arr")))))) (DoExpr (ETuple (EVar "r") (EVar "LTStr")))))
(DTypeSig false "emitOperandWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitOperandWords" ((PVar "e") (PVar "env") (PVar "exprs")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EVar "go") (EVar "xs")))))))) (EApp (EVar "go") (EVar "exprs"))))
(DTypeSig false "emitFloatD" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "emitFloatD" ((PVar "e") (PVar "env") (PVar "ex0")) (ELetGroup ((lgb "go" (clause ((PCon "CLit" (PCon "LFloat" (PVar "f")))) (EApp (EVar "ensureFloatDot") (EApp (EVar "floatToString") (EVar "f")))) (clause ((PAs "ex" (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") PWild PWild))) (EIf (EApp (EVar "isArithOp") (EVar "op")) (EMatch (EApp (EApp (EApp (EVar "constNanFold") (EVar "op")) (EVar "l")) (EVar "r")) (arm (PCon "Some" (PVar "hexC")) () (EVar "hexC")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ld") (EApp (EVar "go") (EVar "l"))) (DoLet false false (PVar "rd") (EApp (EVar "go") (EVar "r"))) (DoLet false false (PVar "ldf") (EApp (EApp (EApp (EApp (EVar "fenceFloatOperand") (EVar "e")) (EVar "l")) (EVar "r")) (EVar "ld"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "floatOp") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ldf"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (EVar "res"))))) (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))))) (clause ((PCon "CUnOp" (PLit (LString "-")) (PVar "x") PWild PWild)) (EBlock (DoLet false false (PVar "d") (EApp (EVar "go") (EVar "x"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = fneg double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (DoExpr (EVar "r")))) (clause ((PVar "ex")) (EMatch (EApp (EApp (EApp (EApp (EVar "emitRawFlow") (EVar "e")) (EVar "env")) (EVar "RawF64")) (EVar "ex")) (arm (PCon "Some" (PVar "r")) () (EVar "r")) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "emitFloatCall") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "d") PWild)) () (EVar "d")) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "floatVarReg") (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PVar "reg")) () (EVar "reg")) (arm (PCon "None") () (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))))))))))))) (EApp (EVar "go") (EVar "ex0"))))
(DTypeSig false "emitFloatPair" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "emitFloatPair" ((PVar "e") (PVar "env") (PVar "ex")) (ELetGroup ((lgb "boxedPair" (clause ((PLit LUnit)) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (ETuple (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "w")) (EVar "w"))))))) (EMatch (EVar "ex") (arm (PCon "CLit" (PCon "LFloat" (PVar "f"))) () (ETuple (EApp (EVar "ensureFloatDot") (EApp (EVar "floatToString") (EVar "f"))) (EApp (EVar "fst") (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LFloat") (EVar "f")))))) (arm (PCon "CVar" (PVar "x") PWild) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatU"))) () (ETuple (EVar "reg") (ELit (LString "0")))) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatS"))) () (ETuple (EVar "reg") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "x"))))) (arm PWild () (EApp (EVar "boxedPair") (ELit LUnit))))) (arm (PCon "CBinPrim" (PVar "op") PWild PWild PWild PWild) ((GBool (EApp (EVar "isArithOp") (EVar "op")))) (ETuple (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "ex")) (ELit (LString "0")))) (arm (PCon "CUnOp" (PLit (LString "-")) PWild PWild PWild) () (ETuple (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "ex")) (ELit (LString "0")))) (arm PWild () (EMatch (EApp (EApp (EApp (EApp (EVar "emitRawFlow") (EVar "e")) (EVar "env")) (EVar "RawF64B")) (EVar "ex")) (arm (PCon "Some" (PVar "r")) () (EApp (EApp (EVar "unpackFloat") (EVar "e")) (EVar "r"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "emitFloatCall") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PVar "pair")) () (EVar "pair")) (arm (PCon "None") () (EApp (EVar "boxedPair") (ELit LUnit))))))))))
(DTypeSig false "emitFloatCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "emitFloatCall" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EApp (EApp (EVar "floatCallOf") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PCon "FromInt" (PVar "a"))) () (EBlock (DoLet false false (PVar "i") (EApp (EApp (EVar "untagInt") (EVar "e")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = sitofp i64 "))) (EApp (EVar "$core.display") (EVar "i"))) (ELit (LString " to double"))))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "r") (ELit (LString "0"))))))) (arm (PCon "Some" (PCon "FromNative" (PVar "plan") (PVar "args"))) () (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EApp (EVar "plannedOperands") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "plan") "arguments")) (EVar "args"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "double"))) (EFieldAccess (EVar "plan") "symbol")) (EVar "ops")))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "r") (ELit (LString "0"))))))) (arm (PCon "Some" (PCon "FromWorker" (PVar "sym") (PVar "w") (PVar "args"))) () (EBlock (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCall") (EVar "e")) (EVar "NoTailCall")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "unpackFloat") (EVar "e")) (EVar "call"))))))))
(DTypeSig false "emitArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitArith" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site")) (EIf (EApp (EVar "isBoxed64Head") (EVar "tag")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Arith") (EVar "e")) (EVar "env")) (EApp (EVar "isI64Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site")) (EIf (EApp (EVar "isW32Head") (EVar "tag")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "rawKindOfHead") (EVar "tag"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "tagW32") (EVar "e")) (EVar "k")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU32RawArith") (EVar "e")) (EVar "env")) (EApp (EVar "isI32Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site"))) (EVar "LTInt")))) (EMatch (EApp (EVar "fixedWidthMask") (EVar "tag")) (arm (PCon "Some" (PVar "mask")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFixedWidthArith") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "mask")) (EVar "site"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArithUnsized") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "tag")) (EVar "site")))))))
(DTypeSig false "emitU64Arith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitU64Arith" ((PVar "e") (PVar "env") (PVar "signed") (PVar "op") (PVar "l") (PVar "r") (PVar "site")) (ETuple (EApp (EApp (EApp (EVar "boxW64") (EVar "e")) (EVar "signed")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64RawArith") (EVar "e")) (EVar "env")) (EVar "signed")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site"))) (EApp (EVar "w64LTy") (EVar "signed"))))
(DTypeSig false "emitFixedWidthArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitFixedWidthArith" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "mask") (PVar "site")) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "li") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "ri") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "rv"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitIntDivZeroChecked") (EVar "e")) (EVar "op")) (EVar "li")) (EVar "ri")) (EVar "site")) (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "intOp") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "li"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "ri"))) (ELit (LString ""))))) (DoLet false false (PVar "masked") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "masked"))) (ELit (LString " = and i64 "))) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mask")))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "masked")) (EVar "LTInt"))))))))
(DTypeSig false "emitArithUnsized" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "emitArithUnsized" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "site")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "scalarTagIsFloat") (EVar "tag")) (EApp (EApp (EVar "computesAsDouble") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "computesAsDouble") (EVar "env")) (EVar "r"))) (EApp (EApp (EVar "isFloatFieldAccess") (EVar "e")) (EVar "l"))) (EApp (EApp (EVar "isFloatFieldAccess") (EVar "e")) (EVar "r"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitFloatArith") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitIntArithChecked") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArithW") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EVar "site")))))
(DTypeSig false "emitFloatArith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitFloatArith" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EMatch (EApp (EApp (EApp (EVar "constNanFold") (EVar "op")) (EVar "l")) (EVar "r")) (arm (PCon "Some" (PVar "hexC")) () (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "hexC")) (EVar "LTFloat"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rd") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "ldf") (EApp (EApp (EApp (EApp (EVar "fenceFloatOperand") (EVar "e")) (EVar "l")) (EVar "r")) (EVar "ld"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "floatOp") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ldf"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "res")) (EVar "LTFloat")))))))
(DTypeSig false "emitArithW" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitArithW" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "site")) (EBlock (DoLet false false (PTuple (PVar "lv") (PVar "lty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") (PVar "rty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EMatch (EVar "lty") (arm (PCon "LTU64") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64ArithW") (EVar "e")) (EVar "False")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site"))) (arm (PCon "LTI64") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64ArithW") (EVar "e")) (EVar "True")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site"))) (arm (PCon "LTFloat") () (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "rd") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "rv"))) (DoLet false false (PVar "ldf") (EApp (EApp (EApp (EApp (EVar "fenceFloatOperand") (EVar "e")) (EVar "l")) (EVar "r")) (EVar "ld"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "floatOp") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ldf"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "res")) (EVar "LTFloat"))))) (arm (PCon "LTNum") () (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "res")) (ELit (LString "i64"))) (EApp (EVar "numOp") (EVar "op"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "res") (EVar "LTNum"))))) (arm PWild () (EMatch (EVar "rty") (arm (PCon "LTU64") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64ArithW") (EVar "e")) (EVar "False")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site"))) (arm (PCon "LTI64") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64ArithW") (EVar "e")) (EVar "True")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site"))) (arm (PCon "LTFloat") () (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "rd") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "rv"))) (DoLet false false (PVar "ldf") (EApp (EApp (EApp (EApp (EVar "fenceFloatOperand") (EVar "e")) (EVar "l")) (EVar "r")) (EVar "ld"))) (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "res"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EVar "floatOp") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ldf"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "res")) (EVar "LTFloat"))))) (arm (PCon "LTNum") () (EBlock (DoLet false false (PVar "res") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "res")) (ELit (LString "i64"))) (EApp (EVar "numOp") (EVar "op"))) (EApp (EVar "i64Ops") (EListLit (EVar "lv") (EVar "rv")))))) (DoExpr (ETuple (EVar "res") (EVar "LTNum"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EVar "emitIntArithChecked") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EVar "site")))))))))
(DTypeSig false "emitCmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitCmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r") (PVar "tag")) (EIf (EApp (EVar "isBoxed64Head") (EVar "tag")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitU64Cmp") (EVar "e")) (EVar "env")) (EApp (EVar "isI64Head") (EVar "tag"))) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "U32"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU32Cmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EApp (EVar "scalarTagIsInt") (EVar "tag")) (EApp (EApp (EApp (EApp (EApp (EVar "emitIntCmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EBinOp "==" (EVar "tag") (ELit (LString "String"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitStrTagCmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EIf (EBinOp "||" (EBinOp "||" (EApp (EVar "scalarTagIsFloat") (EVar "tag")) (EApp (EApp (EVar "computesAsDouble") (EVar "env")) (EVar "l"))) (EApp (EApp (EVar "computesAsDouble") (EVar "env")) (EVar "r"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitFloatCmp") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EApp (EVar "emitCmpW") (EVar "e")) (EVar "env")) (EVar "op")) (EVar "l")) (EVar "r"))))))))
(DTypeSig false "emitIntCmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitIntCmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EVar "intPred") (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "lv"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rv"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig false "emitStrTagCmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitStrTagCmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "lv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitStrCmp") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")))))
(DTypeSig false "emitU64Cmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitU64Cmp" ((PVar "e") (PVar "env") (PVar "signed") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "b") (EApp (EApp (EApp (EVar "emitU64Raw") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = icmp "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "w64Pred") (EVar "signed")) (EVar "op")))) (ELit (LString " i64 "))) (EApp (EVar "$core.display") (EVar "a"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig false "emitFloatCmp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitFloatCmp" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PVar "rd") (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = fcmp "))) (EApp (EVar "$core.display") (EApp (EVar "floatPred") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ld"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c")))))
(DTypeSig false "emitCmpW" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitCmpW" ((PVar "e") (PVar "env") (PVar "op") (PVar "l") (PVar "r")) (EBlock (DoLet false false (PTuple (PVar "lv") (PVar "lty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "l"))) (DoLet false false (PTuple (PVar "rv") (PVar "rty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "||" (EApp (EVar "isLTUnknown") (EVar "lty")) (EApp (EVar "isLTUnknown") (EVar "rty"))) (EApp (EVar "isEqOp") (EVar "op"))) (EApp (EApp (EApp (EApp (EVar "emitValueEq") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EIf (EBinOp "||" (EApp (EVar "isStrLTy") (EVar "lty")) (EApp (EVar "isStrLTy") (EVar "rty"))) (EApp (EApp (EApp (EApp (EVar "emitStrCmp") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EIf (EBinOp "||" (EApp (EVar "isU64LTy") (EVar "lty")) (EApp (EVar "isU64LTy") (EVar "rty"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64CmpW") (EVar "e")) (EVar "False")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EIf (EBinOp "||" (EApp (EVar "isI64LTy") (EVar "lty")) (EApp (EVar "isI64LTy") (EVar "rty"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitU64CmpW") (EVar "e")) (EVar "True")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EMatch (EVar "lty") (arm (PCon "LTFloat") () (EBlock (DoLet false false (PVar "ld") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "lv"))) (DoLet false false (PVar "rd") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "rv"))) (DoLet false false (PVar "c") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "c"))) (ELit (LString " = fcmp "))) (EApp (EVar "$core.display") (EApp (EVar "floatPred") (EVar "op")))) (ELit (LString " double "))) (EApp (EVar "$core.display") (EVar "ld"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "rd"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "boolFromI1") (EVar "e")) (EVar "c"))))) (arm (PCon "LTInt") () (EIf (EApp (EVar "isEqOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "emitValueEq") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EApp (EApp (EApp (EApp (EVar "emitValueCmp") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")))) (arm PWild () (EIf (EApp (EVar "isEqOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "emitValueEq") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv")) (EApp (EApp (EApp (EApp (EVar "emitValueCmp") (EVar "e")) (EVar "op")) (EVar "lv")) (EVar "rv"))))))))))))
(DTypeSig false "emitUn" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitUn" ((PVar "e") (PVar "env") (PLit (LString "-")) (PVar "x") (PVar "tag") (PVar "loc")) (EIf (EApp (EVar "scalarTagIsFloat") (EVar "tag")) (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EApp (EApp (EApp (EVar "emitFloatD") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CUnOp") (ELit (LString "-"))) (EVar "x")) (EVar "tag")) (EVar "loc")))) (EVar "LTFloat")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "emitUn" ((PVar "e") (PVar "env") (PLit (LString "-")) (PVar "x") (PVar "tag") (PVar "loc")) (EBlock (DoLet false false (PTuple (PVar "v") (PVar "ty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoExpr (EMatch (EApp (EApp (EVar "optionOr") (EVar "ty")) (EApp (EVar "fieldNameToLTy") (EVar "tag"))) (arm (PCon "LTFloat") () (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "unboxFloat") (EVar "e")) (EVar "v"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = fneg double "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (DoExpr (ETuple (EApp (EApp (EVar "boxFloat") (EVar "e")) (EVar "r")) (EVar "LTFloat"))))) (arm (PCon "LTU64") () (EApp (EApp (EApp (EVar "emitW64Neg") (EVar "e")) (EVar "False")) (EVar "v"))) (arm (PCon "LTI64") () (EApp (EApp (EApp (EVar "emitW64Neg") (EVar "e")) (EVar "True")) (EVar "v"))) (arm PWild () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOverflowChecked") (EVar "e")) (ELit (LString "ssub"))) (ELit (LString "2"))) (EVar "v")) (ELit (LString "4"))) (EVar "v")) (ELit (LString "1"))) (EVar "loc")) (EVar "LTInt")))))))
(DFunDef false "emitUn" ((PVar "e") PWild (PVar "op") PWild PWild PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (ELit (LString "unsupported unary op ")) (EVar "op"))))
(DTypeSig false "emitIf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitIf" ((PVar "e") (PVar "env") (PVar "c") (PVar "t") (PVar "f")) (EBlock (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "then")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "else")) (EVar "n"))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "end")) (EVar "n"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "tv") (PVar "tty")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "tv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoLet false false (PTuple (PVar "fv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "fv"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "tty")))))
(DTypeSig false "emitLet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitLet" ((PVar "e") (PVar "env") (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2")) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))) (EVar "e2")) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "unsupported let (only non-recursive let var/_/tuple = e, or function-let)")))))
(DTypeSig false "bindLet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))))
(DFunDef false "bindLet" ((PVar "e") (PVar "env") (PCon "False") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "e1") (PVar "e2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "e1")) (EVar "e2")))
(DFunDef false "bindLet" ((PVar "e") (PVar "env") (PCon "True") (PCon "PVar" (PVar "f") PWild PWild) (PCon "CLam" (PVar "pats") (PVar "body")) PWild) (EBlock (DoLet false false (PTuple (PVar "w") (PVar "ty")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLam") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (ETuple (EVar "w") (EVar "ty"))) (EVar "env")))))
(DFunDef false "bindLet" ((PVar "e") (PVar "env") (PCon "False") (PVar "pat") (PVar "e1") PWild) (EApp (EApp (EApp (EApp (EVar "emitPatternLet") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "e1")))
(DFunDef false "bindLet" ((PVar "e") (PVar "env") PWild PWild PWild PWild) (EApp (EApp (EApp (EVar "gapEnv") (EVar "e")) (ELit (LString "unsupported let (only non-recursive let var/_/tuple = e, or function-let)"))) (EVar "env")))
(DTypeSig false "emitPatternLet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitPatternLet" ((PVar "e") (PVar "env") (PVar "pat") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EIf (EApp (EApp (EVar "refutableCsLet") (EVar "e")) (EVar "pat")) (EApp (EApp (EApp (EApp (EVar "emitRefutableCsLet") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "v")) (EApp (EApp (EApp (EApp (EVar "bindPattern") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "v"))))))
(DTypeSig false "emitLetGroup" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitLetGroup" ((PVar "e") (PVar "env") (PVar "binds") (PVar "body")) (EMatch (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EVar "letGroupGap") (EVar "e")))))
(DTypeSig false "bindLetGroup" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "bindLetGroup" ((PVar "e") (PVar "env0") (PVar "xs0") (PVar "body")) (ELetGroup ((lgb "positions" (clause () (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "mapWithIndex") (ELam ((PVar "i") (PVar "n")) (ETuple (EVar "n") (EVar "i")))) (EApp (EVar "bindNames") (EVar "xs0")))) (EVar "omEmpty")))) (lgb "usedAsValue" (clause () (EApp (EApp (EVar "closureUses") (EVar "xs0")) (EVar "body")))) (lgb "after" (clause ((PVar "i") (PVar "at")) (EMatch (EVar "at") (arm (PCon "Some" (PVar "p")) () (EBinOp ">" (EVar "p") (EVar "i"))) (arm (PCon "None") () (EVar "False"))))) (lgb "go" (clause ((PVar "env") PWild (PList)) (EApp (EVar "Some") (EVar "env"))) (clause ((PVar "env") (PVar "i") (PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild (PVar "bid")) (PVar "rest"))) (EBlock (DoLet false false (PVar "vt") (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "rhs")))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (EVar "vt")) (EVar "env"))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))) (clause ((PVar "env") (PVar "i") (PAs "binds" (PCons (PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild)) (PVar "rest")))) (EBlock (DoLet false false (PVar "reads") (EApp (EApp (EVar "clausesReads") (EVar "name")) (EVar "clauses"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "after") (EVar "i")) (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "positions"))))) (EVar "reads")) (EApp (EApp (EApp (EApp (EVar "emitKnotRun") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")) (EBlock (DoLet false false (PVar "direct") (EApp (EVar "not") (EApp (EApp (EVar "after") (EVar "i")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "usedAsValue"))))) (DoLet false false (PTuple (PVar "w") (PVar "ty")) (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupBind") (EVar "e")) (EVar "env")) (EVar "bind")) (EVar "reads")) (EVar "direct"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "w") (EVar "ty"))) (EVar "env"))) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest")))))))))) (EApp (EApp (EApp (EVar "go") (EVar "env0")) (ELit (LInt 0))) (EVar "xs0"))))
(DTypeSig false "letGroupGap" (TyFun (TyCon "Emit") (TyTuple (TyCon "String") (TyCon "LTy"))))
(DFunDef false "letGroupGap" ((PVar "e")) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "unsupported let-group: a binding forward/mutually references a later value binding (knot-tying covers only mutual function bindings)"))))
(DTypeSig false "emitKnotRun" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitKnotRun" ((PVar "e") (PVar "env") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "run") (EApp (EVar "takeFnRun") (EVar "binds"))) (DoLet false false (PVar "after") (EApp (EApp (EVar "drop") (EApp (EVar "lengthS") (EVar "run"))) (EVar "binds"))) (DoLet false false (PVar "runNames") (EApp (EVar "bindNames") (EVar "run"))) (DoLet false false (PVar "withReads") (EApp (EApp (EMethodRef "map") (ELam ((PAs "bind" (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild))) (ETuple (EVar "bind") (EApp (EApp (EVar "clausesReads") (EVar "name")) (EVar "clauses"))))) (EVar "run"))) (DoLet false false (PVar "later") (EApp (EApp (EVar "omFromNames") (EApp (EVar "bindNames") (EVar "after"))) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PTuple PWild (PVar "reads"))) (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "later")))) (EVar "reads")))) (EVar "withReads")) (EVar "None") (EBlock (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EVar "emitLetGroupKnot") (EVar "e")) (EVar "env")) (EVar "withReads")) (EVar "runNames"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env2")) (EVar "after")) (EVar "body"))))))))
(DTypeSig false "emitGroupBind" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CBind") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitGroupBind" ((PVar "e") (PVar "env") (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") PWild) (PVar "reads") (PVar "direct")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "arity") (EApp (EVar "clauseArity") (EApp (EVar "clausePairs") (EVar "clauses")))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EVar "reads"))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupBindDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EVar "name")) (EVar "arity")) (EVar "clauses")) (EVar "captured")) (EVar "site"))) (DoLet false false (PTuple (PVar "w") (PVar "ty")) (EMatch (EVar "captureWords") (arm (PList) () (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EVar "arity"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EVar "captureWords"))))) (DoExpr (EIf (EVar "direct") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "directFn")) (EBinOp "::" (ETuple (EVar "w") (ETuple (EVar "lamName") (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "e") "directFn")))) (ELit LUnit))) (DoExpr (ETuple (EVar "w") (EVar "ty")))))
(DTypeSig false "emitGroupBindDefine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Loc") (TyCon "Unit"))))))))))
(DFunDef false "emitGroupBindDefine" ((PVar "e") (PVar "env") (PVar "lamName") (PVar "name") (PVar "arity") (PVar "clauses") (PVar "captured") (PVar "site")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (ELit (LString "%clos")) (EVar "LTClosure"))) (EVar "cenv"))) (EApp (EApp (EVar "implParamEnv") (EVar "arity")) (ELit (LInt 0))))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EVar "arity")) (EVar "True")) (EVar "RawWord"))) (EVar "arity")) (EApp (EVar "clausePairs") (EVar "clauses"))) (EVar "site")))))))
(DTypeSig false "emitLetGroupKnot" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitLetGroupKnot" ((PVar "e") (PVar "env") (PVar "run") (PVar "runNames")) (EBlock (DoLet false false (PVar "cellEnv") (EApp (EApp (EVar "sibPlaceholderEnv") (EVar "runNames")) (EVar "env"))) (DoLet false false (PTuple (PVar "cells") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "knotAlloc") (EVar "e")) (EVar "env")) (EVar "cellEnv")) (EVar "run"))) (DoExpr (EApp (EApp (EApp (EVar "knotPatch") (EVar "e")) (EVar "env2")) (EVar "cells"))) (DoExpr (EVar "env2"))))
(DTypeSig false "knotAlloc" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String")))) (TyTuple (TyApp (TyCon "List") (TyCon "KnotCell")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "knotAlloc" ((PVar "e") (PVar "env0") (PVar "cellEnv") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList)) (ETuple (EListLit) (EVar "env"))) (clause ((PVar "env") (PCons (PTuple (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "site") PWild) (PVar "reads")) (PVar "rest"))) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "arity") (EApp (EVar "clauseArity") (EApp (EVar "clausePairs") (EVar "clauses")))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "cellEnv")) (EVar "reads"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGroupBindDefine") (EVar "e")) (EVar "cellEnv")) (EVar "lamName")) (EVar "name")) (EVar "arity")) (EVar "clauses")) (EVar "captured")) (EVar "site"))) (DoLet false false (PTuple (PVar "cellPtr") (PVar "cellWord")) (EApp (EApp (EApp (EApp (EVar "emitClosureAllocPatch") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EApp (EVar "lengthS") (EVar "captured")))) (DoLet false false (PTuple (PVar "cells") (PVar "env2")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "omInsert") (EVar "name")) (ETuple (EVar "cellWord") (EVar "LTClosure"))) (EVar "env"))) (EVar "rest"))) (DoExpr (ETuple (EBinOp "::" (EApp (EApp (EApp (EVar "KnotCell") (EVar "name")) (EVar "cellPtr")) (EVar "captured")) (EVar "cells")) (EVar "env2"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitBlock" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitBlock" ((PVar "e") (PVar "env") (PList (PVar "s"))) (EApp (EApp (EApp (EVar "emitBlockLast") (EVar "e")) (EVar "env")) (EVar "s")))
(DFunDef false "emitBlock" ((PVar "e") (PVar "env") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "emitBlock") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EVar "rest")))
(DFunDef false "emitBlock" ((PVar "e") PWild (PList)) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "empty block"))))
(DTypeSig false "emitBlockLast" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CStmt") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitBlockLast" ((PVar "e") (PVar "env") (PCon "CSExpr" (PVar "ex"))) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex")))
(DFunDef false "emitBlockLast" ((PVar "e") (PVar "env") (PCon "CSLet" PWild (PVar "pat") (PVar "ex"))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EApp (EVar "emitPatternLet") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "ex"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))))
(DFunDef false "emitBlockLast" ((PVar "e") (PVar "env") (PCon "CSAssign" PWild (PVar "ex"))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTUnit")))))
(DTypeSig false "emitBlockLead" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CStmt") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSExpr" (PVar "ex")) PWild) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EVar "env"))))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSLet" PWild (PCon "PVar" (PVar "x") PWild PWild) (PCon "CLam" (PVar "pats") (PVar "body"))) PWild) (EBlock (DoLet false false (PTuple (PVar "w") (PVar "ty")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLam") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "pats")) (EVar "body"))) (DoExpr (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ETuple (EVar "w") (EVar "ty"))) (EVar "env")))))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSLet" PWild (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "ex")) (PVar "rest")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLetRaw") (EVar "e")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "ex")) (EApp (EVar "CBlock") (EVar "rest"))))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSLet" PWild (PVar "pat") (PVar "ex")) PWild) (EApp (EApp (EApp (EApp (EVar "emitPatternLet") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "ex")))
(DFunDef false "emitBlockLead" ((PVar "e") (PVar "env") (PCon "CSAssign" (PVar "x") (PVar "ex")) PWild) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (EVar "env")))
(DTypeSig false "emitApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitApp" ((PVar "e") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "nativeCallModifier"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "nativeCallModifier")) (EApp (EVar "sourceCallModifier") (EVar "app")))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "emitAppBody") (EVar "e")) (EVar "env")) (EVar "app"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "nativeCallModifier")) (EVar "saved"))) (DoExpr (EVar "result"))))
(DTypeSig false "emitAppBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitAppBody" ((PVar "e") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "fname") PWild) () (EIf (EApp (EVar "isRuntimeBoundHead") (EVar "fname")) (EMatch (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (arm (PList (PVar "grant") (PVar "thunk")) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "mode") (EApp (EVar "intToString") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "runtimeBoundKind") (EVar "fname"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_with_file_bound"))) (EApp (EVar "i64Ops") (EListLit (EVar "mode") (EVar "grant") (EVar "thunk")))))) (DoLet false false (PVar "resultTy") (EMatch (EVar "args") (arm (PList PWild (PCon "CLam" PWild (PVar "body"))) () (EApp (EApp (EApp (EVar "typeOf") (EVar "e")) (EVar "env")) (EVar "body"))) (arm PWild () (EApp (EVar "runtimeLTy") (EVar "RTValue"))))) (DoExpr (ETuple (EVar "r") (EVar "resultTy"))))) (arm PWild () (EApp (EVar "panic") (ELit (LString "llvm: file bound takes a grant and a thunk"))))) (EIf (EBinOp "==" (EVar "fname") (EVar "siteSentinelName")) (EApp (EApp (EVar "emitSiteLiteral") (EVar "e")) (EVar "args")) (EIf (EBinOp "==" (EVar "fname") (EVar "intNumTestName")) (EApp (EApp (EApp (EVar "emitIntNumTest") (EVar "e")) (EVar "env")) (EVar "args")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirect") (EVar "e")) (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "mode")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "app"))) (EIf (EApp (EApp (EVar "isRefCellName") (EVar "e")) (EVar "fname")) (EApp (EApp (EApp (EApp (EVar "emitRefCellExtern") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "runtimeName") (EVar "e")) (EVar "fname"))) (EVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EVar "isAnyExtern") (EVar "e")) (EVar "fname")) (EApp (EVar "hasArgs") (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitExternApplied") (EApp (EVar "appSourceLoc") (EVar "app"))) (EVar "e")) (EVar "env")) (EVar "fname")) (EVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EVar "isFfiExtern") (EVar "e")) (EVar "fname")) (EApp (EVar "hasArgs") (EVar "args"))) (EApp (EApp (EApp (EApp (EVar "emitFfiCall") (EVar "e")) (EVar "env")) (EVar "fname")) (EVar "args")) (EIf (EApp (EApp (EVar "isCtor") (EVar "e")) (EVar "fname")) (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitCtorApp") (EVar "e")) (EVar "fname")) (EVar "argOps")) (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "fname"))))) (EBlock (DoLet false false (PVar "fname2") (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "fname"))) (DoExpr (EIf (EBinOp "&&" (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "fname2")) (EApp (EVar "hasArgs") (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitKnownFnApp") (EVar "e")) (EVar "env")) (EVar "fname2")) (EVar "args")) (EVar "mode")) (EIf (EBinOp "&&" (EApp (EApp (EVar "isImplMethod") (EVar "e")) (EVar "fname")) (EApp (EVar "hasArgs") (EVar "args"))) (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodArgDispatch") (EVar "e")) (EVar "fname")) (ELit (LString ""))) (EApp (EApp (EVar "bareMethodDeclaredArity") (EVar "e")) (EVar "fname"))) (EVar "argOps")))) (EIf (EApp (EVar "isFallthroughSentinel") (EVar "fname")) (EApp (EApp (EVar "emitFallthrough") (EVar "e")) (EVar "fname")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirect") (EVar "e")) (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "mode")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "app"))))))))))))))))) (arm (PCon "CMethod" (PVar "name") (PVar "ev")) () (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "ev")) (EVar "argOps")) (EVar "mode"))))) (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictApp") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")) (EVar "argOps")) (EVar "mode"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirect") (EVar "e")) (EVar "env")) (EVar "hd")) (EVar "args")) (EVar "mode")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "app"))))))))
(DTypeSig false "emitKnownFnApp" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitKnownFnApp" ((PVar "e") (PVar "env") (PVar "fname") (PVar "args") (PVar "mode")) (EMatch (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "fname")) (EApp (EVar "lengthS") (EVar "args"))) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "w"))) () (EBlock (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRawWorkerCallW") (EVar "e")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args")) (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "fname")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordFloatClosureResult") (EVar "e")) (EVar "fname")) (EVar "CallExact")) (EVar "res"))) (DoExpr (EVar "res")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitKnownFnCall") (EVar "e")) (EVar "env")) (EVar "fname")) (EVar "args")) (EVar "mode")))))
(DTypeSig false "emitKnownFnCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitKnownFnCall" ((PVar "e") (PVar "env") (PVar "fname") (PVar "args") (PVar "mode")) (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoLet false false (PVar "res") (EApp (EApp (EApp (EApp (EApp (EVar "emitCallMode") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "fname")))) (EVar "argOps")) (EVar "mode")) (EApp (EApp (EVar "fnRetTy") (EVar "e")) (EVar "fname")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "recordFloatClosureResult") (EVar "e")) (EVar "fname")) (EVar "mode")) (EVar "res"))) (DoExpr (EVar "res"))))
(DTypeSig false "emitIndirect" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitIndirect" ((PVar "e") (PVar "env") (PVar "hd") (PVar "args") (PVar "mode") (PVar "site")) (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hd"))) (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "directLamOf") (EVar "e")) (EVar "cw")) (EApp (EVar "lengthS") (EVar "argOps"))) (arm (PCon "Some" (PVar "lam")) () (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "wordCall") (EVar "e")) (EVar "lam")) (EBinOp "::" (EVar "cw") (EVar "argOps")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EApp (EApp (EApp (EVar "indirectRetTy") (EVar "e")) (EVar "cw")) (EVar "hd")))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectMode") (EVar "e")) (EVar "cw")) (EVar "argOps")) (EVar "hd")) (EVar "mode")) (EVar "site")))))))
(DTypeSig false "emitArgs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitArgs" ((PVar "e") (PVar "env") (PVar "args")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "a") (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "a"))) (DoExpr (EBinOp "::" (EVar "v") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "args"))))
(DTypeSig false "slotTailOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "slotTailOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") PWild) (EApp (EVar "appParts") (EVar "ex"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") PWild (PVar "dict") PWild (PVar "methRoutes"))) ((GBool (EApp (EVar "isGivenRooted") (EVar "dict")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "slotOf") (EVar "name")) (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EVar "iface"))) (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "i") PWild) () (ELet false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (ELet false (PVar "dictPtr") (EApp (EApp (EApp (EVar "dictWordOfRoute") (EVar "e")) (EVar "env")) (EVar "dict")) (ELet false (PVar "methWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "methRoutes")) (ELet false (PVar "clos") (EApp (EApp (EApp (EApp (EApp (EVar "loadSlot") (EVar "e")) (EVar "iface")) (EVar "name")) (EVar "dictPtr")) (EVar "i")) (EApp (EVar "Some") (ETuple (EVar "clos") (EBinOp "::" (EVar "dictPtr") (EBinOp "++" (EVar "methWords") (EVar "argOps")))))))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig true "emitClauseTree" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))))
(DFunDef false "emitClauseTree" ((PVar "e") (PVar "env") (PVar "arity") (PVar "clauses") (PVar "outer") (PVar "site")) (EBlock (DoLet false false (PVar "word") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseResult") (EVar "e")) (EVar "env")) (EVar "arity")) (EVar "clauses")) (EVar "outer")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "word"))))))
(DTypeSig true "emitClauseResult" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "String"))))))))
(DFunDef false "emitClauseResult" ((PVar "e") (PVar "env") (PVar "arity") (PVar "clauses") (PVar "outer") (PVar "site")) (EBlock (DoLet false false (PVar "roots") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "clauseRoot") (EVar "e")) (EVar "env"))) (EApp (EApp (EVar "implScrutVars") (EVar "arity")) (ELit (LInt 0))))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "decend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseChain") (EVar "e")) (EVar "env")) (EVar "arity")) (EVar "clauses")) (EVar "roots")) (EVar "slot")) (EVar "endL")) (EVar "rty")) (EVar "outer")) (EVar "site"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "emitClauseChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyCon "Unit"))))))))))))
(DFunDef false "emitClauseChain" ((PVar "e") (PVar "env") (PVar "arity") (PVar "xs0") (PVar "roots") (PVar "slot") (PVar "endL") (PVar "rty") (PVar "outer") (PVar "site")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "c") (PVar "rest"))) (EBlock (DoLet false false (PVar "nextL") (EApp (EApp (EApp (EVar "chainNextLabel") (EVar "e")) (EVar "rest")) (EVar "outer"))) (DoLet false false (PVar "c2") (EApp (EApp (EVar "ftClause") (EIf (EBinOp "==" (EVar "nextL") (ELit (LString ""))) (EApp (EApp (EVar "siteFtLabel") (EVar "e")) (EVar "site")) (EVar "nextL"))) (EVar "c"))) (DoLet false false (PVar "arms") (EListLit (EApp (EApp (EVar "clauseArm") (EVar "arity")) (EVar "c2")))) (DoLet false false (PVar "retest") (EApp (EApp (EVar "anyList") (EVar "patNeedsGuard")) (EApp (EVar "fst") (EVar "c2")))) (DoLet false false (PVar "tree") (EApp (EApp (EApp (EVar "compileTree") (EApp (EVar "NoArm") (EVar "site"))) (EListLit (EVar "retest"))) (EApp (EApp (EVar "implRows") (EListLit (EVar "c2"))) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "roots")) (EVar "slot")) (EVar "endL")) (EVar "nextL")) (EVar "rty")) (EVar "tree"))) (DoExpr (EIf (EApp (EVar "isEmptyL") (EVar "rest")) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "nextL") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "rest")))))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "clauseRoot" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "String")))))
(DFunDef false "clauseRoot" ((PVar "e") (PVar "env") (PVar "root")) (EMatch (EApp (EApp (EVar "floatVarReg") (EVar "env")) (EVar "root")) (arm (PCon "Some" PWild) () (ELit (LString "0"))) (arm (PCon "None") () (EApp (EVar "fst") (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "root"))))))
(DTypeSig false "emitLam" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitLam" ((PVar "e") (PVar "env") (PVar "pats") (PVar "body")) (EIf (EApp (EVar "allPVar") (EVar "pats")) (EApp (EApp (EApp (EApp (EVar "emitLamGo") (EVar "e")) (EVar "env")) (EVar "pats")) (EVar "body")) (EApp (EApp (EApp (EApp (EVar "emitLamPat") (EVar "e")) (EVar "env")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "emitLamGo" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitLamGo" ((PVar "e") (PVar "env") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "pnames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVars") (EVar "pnames")) (EVar "body"))))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EMatch (EFieldAccess (EVar "e") "packageCallbacks") (arm (PCon "Some" (PVar "callbacks")) ((GBool (EApp (EApp (EVar "tailsToExport") (EFieldAccess (EVar "callbacks") "targets")) (EVar "body")))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLiftedTransfer") (EVar "e")) (EVar "callbacks")) (EVar "env")) (EVar "lamName")) (EVar "pats")) (EVar "captured")) (EVar "body"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLamDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EVar "pats")) (EVar "captured")) (EVar "body"))))) (DoLet false false (PTuple (PVar "cw") (PVar "clty")) (EMatch (EVar "captureWords") (arm (PList) () (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "captureWords"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordClosureResult") (EVar "e")) (EVar "env")) (EVar "cw")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "cw") (EVar "clty")))))
(DTypeSig false "emitLamPat" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitLamPat" ((PVar "e") (PVar "env") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "pnames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVars") (EVar "pnames")) (EVar "body"))))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPatLamDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EVar "omEmpty")) (EVar "pats")) (EVar "captured")) (EVar "body"))) (DoLet false false (PTuple (PVar "cw") (PVar "clty")) (EMatch (EVar "captureWords") (arm (PList) () (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats")))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "captureWords"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordClosureResult") (EVar "e")) (EVar "env")) (EVar "cw")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "cw") (EVar "clty")))))
(DTypeSig false "emitRecLam" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRecLam" ((PVar "e") (PVar "env") (PVar "f") (PVar "pats") (PVar "body")) (EIf (EApp (EVar "allPVar") (EVar "pats")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLamGo") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "pats")) (EVar "body")) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLamPat") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "pats")) (EVar "body"))))
(DTypeSig false "emitRecLamGo" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRecLamGo" ((PVar "e") (PVar "env") (PVar "f") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "pnames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EApp (EApp (EVar "removeStr") (EVar "f")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVars") (EVar "pnames")) (EVar "body")))))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRecLamDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EVar "f")) (EVar "pats")) (EVar "captured")) (EVar "body"))) (DoLet false false (PTuple (PVar "cw") (PVar "clty")) (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "captureWords"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordClosureResult") (EVar "e")) (EVar "env")) (EVar "cw")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "cw") (EVar "clty")))))
(DTypeSig false "emitRecLamPat" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRecLamPat" ((PVar "e") (PVar "env") (PVar "f") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "")))) (DoLet false false (PVar "pnames") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "keepInEnv") (EVar "env")) (EApp (EApp (EVar "removeStr") (EVar "f")) (EApp (EVar "dedupS") (EApp (EApp (EVar "freeVars") (EVar "pnames")) (EVar "body")))))) (DoLet false false (PVar "captureWords") (EApp (EApp (EApp (EVar "capWords") (EVar "e")) (EVar "env")) (EVar "captured"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPatLamDefine") (EVar "e")) (EVar "env")) (EVar "lamName")) (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (ETuple (ELit (LString "%clos")) (EVar "LTClosure"))) (EVar "omEmpty"))) (EVar "pats")) (EVar "captured")) (EVar "body"))) (DoLet false false (PTuple (PVar "cw") (PVar "clty")) (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "captureWords"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "recordClosureResult") (EVar "e")) (EVar "env")) (EVar "cw")) (EVar "pats")) (EVar "body"))) (DoExpr (ETuple (EVar "cw") (EVar "clty")))))
(DTypeSig false "emitRecLamDefine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))))))
(DFunDef false "emitRecLamDefine" ((PVar "e") (PVar "env") (PVar "lamName") (PVar "f") (PVar "pats") (PVar "captured") (PVar "body")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "closureParamDecls") (EVar "pats"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoLet false false (PVar "penv") (EApp (EApp (EApp (EVar "paramEnv") (EVar "pats")) (EApp (EApp (EMethodRef "map") (EApp (EVar "patLTy") (EVar "e"))) (EVar "pats"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EApp (EApp (EApp (EVar "omInsert") (EVar "f")) (ETuple (ELit (LString "%clos")) (EVar "LTClosure"))) (EVar "cenv"))) (EVar "penv"))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "True")) (EVar "RawWord"))) (EVar "body")))))))
(DTypeSig false "emitPatLamDefine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))))))
(DFunDef false "emitPatLamDefine" ((PVar "e") (PVar "env") (PVar "lamName") (PVar "extra") (PVar "pats") (PVar "captured") (PVar "body")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "implParamDecls") (EVar "arity")) (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailClauseTree") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EVar "extra")) (EApp (EApp (EVar "envMergeL") (EVar "cenv")) (EApp (EApp (EVar "implParamEnv") (EVar "arity")) (ELit (LInt 0)))))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EVar "arity")) (EVar "True")) (EVar "RawWord"))) (EVar "arity")) (EListLit (ETuple (EVar "pats") (EVar "body")))) (EVar "noDeclLoc")))))))
(DTypeSig false "emitLiftedTransfer" (TyFun (TyCon "Emit") (TyFun (TyCon "PackageCallbacks") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit")))))))))
(DFunDef false "emitLiftedTransfer" ((PVar "e") (PVar "callbacks") (PVar "env") (PVar "lamName") (PVar "pats") (PVar "captured") (PVar "body")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVmBridge") (EVar "lamName")))) (DoLet false false (PVar "worker") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenLambda")) (ELit (LString "package")))) (DoLet false false (PVar "arity") (EApp (EVar "lengthS") (EVar "pats"))) (DoLet false false (PVar "args") (EApp (EVar "argNames") (EVar "arity"))) (DoLet false false (PVar "parameters") (EApp (EVar "closureParamDecls") (EVar "pats"))) (DoLet false false (PVar "self") (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EVar "arity")) (EVar "True")) (EVar "RawWord"))) (DoLet false false (PVar "saved") (EFieldAccess (EApp (EVar "bufRef") (EVar "e")) "value")) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EListLit))) (DoLet false false (PVar "scope") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "worker")) (EApp (EVar "wordProto") (EBinOp "++" (EVar "parameters") (EListLit (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (ELit (LString "%sink")))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoLet false false (PVar "penv") (EApp (EApp (EApp (EVar "paramEnv") (EVar "pats")) (EApp (EApp (EMethodRef "map") (EApp (EVar "patLTy") (EVar "e"))) (EVar "pats"))) (ELit (LInt 0)))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "vmend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "mode") (EApp (EVar "PackageTail") (EVar "self"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "mode"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailArm") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EVar "cenv")) (EVar "penv"))) (EVar "mode")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EApp (EVar "Ref") (EVar "LTInt")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "word") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ret i64 ")) (EApp (EVar "$core.display") (EVar "word"))) (ELit (LString ""))))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "scope"))) (DoLet false false (PVar "wrappers") (EApp (EVar "beginDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EVar "parameters")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitDirectTailCall") (EVar "e")) (EVar "self")) (EVar "worker")) (EBinOp "::" (ELit (LString "%clos")) (EBinOp "++" (EVar "args") (EListLit (ELit (LString "0"))))))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "raw")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "CCall")) (ELit (LString "void"))) (EListLit (EVar "closParam") (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%argv"))) (EApp (EApp (EVar "LlvmParam") (ELit (LString "ptr"))) (ELit (LString "%out"))))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emitVmBridgeArguments") (EVar "e")) (EVar "args"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %box = alloca ptr")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  store ptr %out, ptr %box")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %sink = ptrtoint ptr %box to i64")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "wordCall") (EVar "e")) (EVar "worker")) (EBinOp "::" (ELit (LString "%clos")) (EBinOp "++" (EVar "args") (EListLit (ELit (LString "%sink"))))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  %value = ")) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %pending = load ptr, ptr %box")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %returned = icmp ne ptr %pending, null")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  br i1 %returned, label %value_return, label %transferred")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "value_return:")))) (DoExpr (EApp (EApp (EVar "emitVmBridgeValue") (EVar "e")) (ELit (LString "%value")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "transferred:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))) (DoExpr (EApp (EVar "closeDefine") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "")))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "lamsRef") (EVar "e"))) (EBinOp "++" (EFieldAccess (EApp (EVar "bufRef") (EVar "e")) "value") (EFieldAccess (EApp (EVar "lamsRef") (EVar "e")) "value")))) (DoExpr (EApp (EApp (EVar "endDefine") (EVar "e")) (EVar "wrappers"))) (DoExpr (EApp (EApp (EVar "$setRef") (EApp (EVar "bufRef") (EVar "e"))) (EVar "saved"))) (DoLet false false (PVar "vector") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LVectorCall") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "callbacks") "lifted")) (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "liftedAdapterType"))) (ELit (LString " { ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "lamName")))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EVar "vector"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ", ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "raw")))) (ELit (LString " }"))) (EUnOp "!" (EFieldAccess (EVar "callbacks") "lifted")))))))
(DTypeSig false "emitLamDefine" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyCon "Unit"))))))))
(DFunDef false "emitLamDefine" ((PVar "e") (PVar "env") (PVar "lamName") (PVar "pats") (PVar "captured") (PVar "body")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "closureParamDecls") (EVar "pats"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "captured")) (ELit (LInt 0)))) (DoLet false false (PVar "penv") (EApp (EApp (EApp (EVar "paramEnv") (EVar "pats")) (EApp (EApp (EMethodRef "map") (EApp (EVar "patLTy") (EVar "e"))) (EVar "pats"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFnBody") (EVar "e")) (EApp (EApp (EVar "envMergeL") (EVar "cenv")) (EVar "penv"))) (EApp (EApp (EApp (EApp (EVar "TailDefine") (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EVar "True")) (EVar "RawWord"))) (EVar "body")))))))
(DTypeSig false "emitExternEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitExternEtaClosure" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenExternEta")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitExternEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EApp (EApp (EVar "externArity") (EVar "e")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EApp (EApp (EVar "externArity") (EVar "e")) (EVar "name"))))))
(DTypeSig false "emitExternEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitExternEtaDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "argEnv") (EApp (EApp (EVar "etaArgEnv") (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "synArgs") (EApp (EApp (EVar "etaArgVars") (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitExternApplied") (EVar "noDeclLoc")) (EVar "e")) (EVar "argEnv")) (EVar "name")) (EVar "synArgs"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig false "emitFfiEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitFfiEtaClosure" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenExternEta")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitFfiEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EApp (EApp (EVar "ffiExternArity") (EVar "e")) (EVar "name")))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EApp (EApp (EVar "ffiExternArity") (EVar "e")) (EVar "name"))))))
(DTypeSig false "emitFfiEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitFfiEtaDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "argEnv") (EApp (EApp (EVar "etaArgEnv") (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PVar "synArgs") (EApp (EApp (EVar "etaArgVars") (EVar "arity")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EVar "emitFfiCall") (EVar "e")) (EVar "argEnv")) (EVar "name")) (EVar "synArgs"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig false "emitDecision" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitDecision" ((PVar "e") (PVar "env") (PVar "scrut") (PVar "arms") (PVar "tree")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionAs") (EVar "e")) (EVar "env")) (EVar "RawWord")) (EVar "scrut")) (EVar "arms")) (EVar "tree")))
(DTypeSig false "emitDecisionAs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "RawKind") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitDecisionAs" ((PVar "e") (PVar "env") (PVar "k") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString " = alloca "))) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "k")))) (ELit (LString ""))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "decend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoLet false false (PVar "savedTrmc") (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "TrmcOff"))) (DoLet false false (PVar "savedGDisp") (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "GDispOff"))) (DoLet false false (PVar "savedSelfTail") (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EIf (EApp (EVar "isRawWord") (EVar "k")) (EVar "JoinValue") (EApp (EVar "JoinRaw") (EVar "k"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "trmcCtx")) (EVar "savedTrmc"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "gDispCtx")) (EVar "savedGDisp"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "savedSelfTail"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load "))) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "k")))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EUnOp "!" (EVar "rty"))))))
(DTypeSig false "emitTree" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "CTree") (TyCon "Unit"))))))))))))
(DFunDef false "emitTree" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "occs0") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty") (PVar "tr0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CTFail" (PVar "site"))) (EMatch (EVar "ftL") (arm (PLit (LString "")) () (EApp (EApp (EVar "emitFailTrap") (EVar "e")) (EVar "site"))) (arm (PVar "lbl") () (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "lbl")))))) (clause (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLeaf") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "i")) (EVar "slot")) (EVar "endL")) (EVar "rty"))) (clause ((PVar "occs") (PCon "CTGuard" (PVar "i") (PVar "fail"))) (EMatch (EApp (EApp (EApp (EVar "leafArm") (EVar "e")) (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PTuple (PVar "pat") (PVar "guards") (PVar "body") (PVar "share"))) () (EIf (EApp (EVar "allGuardsEmittable") (EVar "guards")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGuardedArm") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "occs")) (EVar "pat")) (EVar "guards")) (EVar "body")) (EVar "share")) (EVar "fail")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "refutable pattern guard (`p <- e`) in a match arm (CTGuard) — not yet lowered")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "guarded arm index out of range (CTGuard)")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))))))) (clause ((PVar "occs") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "occs"))) (EMethodRef "sub"))) (clause ((PVar "occs") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSwitch") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "occs")) (EVar "branches")) (EVar "dft")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty"))))) (EApp (EApp (EVar "go") (EVar "occs0")) (EVar "tr0"))))
(DTypeSig false "emitLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))))
(DFunDef false "emitLeaf" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "i") (PVar "slot") (PVar "endL") (PVar "rty")) (EMatch (EApp (EApp (EApp (EVar "leafArm") (EVar "e")) (EVar "arms")) (EVar "i")) (arm (PCon "Some" (PTuple (PVar "pat") (PVar "guards") (PVar "body") (PVar "share"))) () (EBlock (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EVar "bindArm") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "roots"))) (DoExpr (EMatch (EVar "share") (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "orJoinEdge") (EVar "e")) (EVar "env")) (EVar "env2")) (EVar "arms")) (EVar "owner")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLeafBody") (EVar "e")) (EVar "env2")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty"))))))) (arm (PCon "None") () (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "decision arm index out of range"))))))
(DTypeSig false "emitLeafBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))
(DFunDef false "emitLeafBody" ((PVar "e") (PVar "env") (PVar "body") (PVar "slot") (PVar "endL") (PVar "rty")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx")) (arm (PCon "GDispOn" PWild PWild PWild PWild PWild) () (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "body"))) (arm (PCon "GDispOff") () (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx")) (arm (PCon "TrmcOn" PWild PWild PWild PWild PWild PWild) () (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "body"))) (arm (PCon "TrmcOff") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArmBody") (EVar "e")) (EVar "env")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty")))))))
(DTypeSig false "emitGuardedArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "CTree") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))))))))))
(DFunDef false "emitGuardedArm" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "occs") (PVar "pat") (PVar "guards") (PVar "body") (PVar "share") (PVar "fail") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EBlock (DoLet false false (PVar "failL") (EBinOp "++" (ELit (LString "guardfail")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EApp (EVar "emitRefutArm") (EVar "e")) (EVar "env")) (EVar "pat")) (EVar "roots")) (EVar "failL"))) (DoLet false false (PVar "env3") (EApp (EApp (EApp (EApp (EVar "emitGuardChain") (EVar "e")) (EVar "env2")) (EVar "guards")) (EVar "failL"))) (DoExpr (EMatch (EVar "share") (arm (PCon "Some" (PVar "owner")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "orJoinEdge") (EVar "e")) (EVar "env")) (EVar "env3")) (EVar "arms")) (EVar "owner")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLeafBody") (EVar "e")) (EVar "env3")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "failL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "occs")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "fail")))))
(DTypeSig false "emitTreeShared" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "CTree") (TyCon "Unit"))))))))))))
(DFunDef false "emitTreeShared" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "occs") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty") (PVar "tree")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "orScope"))) (DoLet false false (PVar "owners") (EApp (EApp (EVar "sharedArms") (EVar "arms")) (EVar "tree"))) (DoLet false false (PVar "scope") (ERecordCreate "OrScope" ((fa "osOwners" (EVar "owners")) (fa "osJoins" (EListLit))))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "orScope")) (EIf (EBinOp "==" (EApp (EVar "omSize") (EVar "owners")) (ELit (LInt 0))) (EVar "None") (EApp (EVar "Some") (EVar "scope"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "occs")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "tree"))) (DoLet false false (PVar "joins") (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "orScope")) (arm (PCon "Some" (PVar "sc")) () (EFieldAccess (EVar "sc") "osJoins")) (arm (PCon "None") () (EListLit)))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "orScope")) (EVar "saved"))) (DoExpr (EApp (EApp (EDictApp "each") (EApp (EApp (EApp (EApp (EVar "emitOrJoin") (EVar "e")) (EVar "slot")) (EVar "endL")) (EVar "rty"))) (EVar "joins")))))
(DTypeSig false "emitOrJoin" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "OrJoin") (TyCon "Unit")))))))
(DFunDef false "emitOrJoin" ((PVar "e") (PVar "slot") (PVar "endL") (PVar "rty") (PVar "j")) (EBlock (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EFieldAccess (EVar "j") "ojLabel") (ELit (LString ":"))))) (DoLet false false (PVar "edges") (EApp (EVar "reverseL") (EFieldAccess (EVar "j") "ojEdges"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EVar "orPhis") (EVar "e")) (EVar "edges")) (ELit (LInt 0))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "j") "ojNames")) (EFieldAccess (EVar "j") "ojTys"))) (EFieldAccess (EVar "j") "ojEnv"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLeafBody") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "j") "ojBody")) (EVar "slot")) (EVar "endL")) (EVar "rty")))))
(DTypeSig false "emitArmBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))
(DFunDef false "emitArmBody" ((PVar "e") (PVar "env") (PVar "body") (PVar "slot") (PVar "endL") (PVar "rty")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn")) (arm (PCon "JoinValue") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArmValue") (EVar "e")) (EVar "env")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty"))) (arm (PCon "JoinRaw" (PVar "k")) () (EBlock (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "k")) (EVar "body"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store ")) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "k")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL")))))) (arm (PVar "mode") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailArm") (EVar "e")) (EVar "env")) (EVar "mode")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty")))))
(DTypeSig false "emitArmValue" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))
(DFunDef false "emitArmValue" ((PVar "e") (PVar "env") (PVar "body") (PVar "slot") (PVar "endL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EVar "emitArmWord") (EVar "e")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "body"))) (EVar "slot")) (EVar "endL")) (EVar "rty")))
(DTypeSig false "emitTailArm" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "ClauseReturn") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit")))))))))
(DFunDef false "emitTailArm" ((PVar "e") (PVar "env0") (PVar "mode") (PVar "body0") (PVar "slot") (PVar "endL") (PVar "rty")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PTuple (PVar "thenL") (PVar "elseL")) (EApp (EApp (EApp (EVar "emitTailIfHead") (EVar "e")) (EVar "env")) (EVar "c"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "f"))))) (clause ((PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))))) (clause ((PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))) (EVar "e2")) (EApp (EApp (EVar "leaf") (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))))) (clause ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "go") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitArmWord") (EVar "e")) (EApp (EVar "letGroupGap") (EVar "e"))) (EVar "slot")) (EVar "endL")) (EVar "rty"))))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "emitBlockInit") (EVar "e")) (EVar "env")) (EVar "stmts"))) (EVar "last"))) (arm (PCon "None") () (EApp (EApp (EVar "leaf") (EVar "env")) (EApp (EVar "CBlock") (EVar "stmts")))))) (clause ((PVar "env") (PVar "body")) (EBlock (DoLet false true (PVar "value") (ELam (PWild) (EApp (EApp (EVar "leaf") (EVar "env")) (EVar "body")))) (DoExpr (EMatch (ETuple (EVar "mode") (EVar "body")) (arm (PTuple (PCon "NativeTail" (PVar "self")) PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "emitTailLeaf") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "body")) (EVar "value"))) (arm (PTuple (PCon "VmTransfer") (PCon "CApp" PWild PWild PWild)) () (EMatch (EApp (EApp (EApp (EVar "vmTailOperands") (EVar "e")) (EVar "env")) (EVar "body")) (arm (PCon "Some" (PTuple (PVar "closure") (PVar "arguments"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitTransferTo") (EVar "e")) (ELit (LString "%out"))) (EVar "body")) (EVar "closure")) (EVar "arguments"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  ret void")))))) (arm (PCon "None") () (EApp (EVar "value") (ELit LUnit))))) (arm (PTuple (PCon "PackageTail" (PVar "self")) (PCon "CApp" (PVar "hd") PWild PWild)) () (EMatch (EApp (EApp (EApp (EVar "vmTailOperands") (EVar "e")) (EVar "env")) (EVar "body")) (arm (PCon "Some" (PTuple (PVar "closure") (PVar "arguments"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitPackageTailCall") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "hd")) (EVar "body")) (EVar "closure")) (EVar "arguments"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitTailLeaf") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "body")) (EVar "value"))))) (arm PWild () (EApp (EVar "value") (ELit LUnit)))))))) (lgb "leaf" (clause ((PVar "env") (PVar "body")) (EMatch (EVar "mode") (arm (PCon "NativeTail" (PVar "self")) ((GBool (EApp (EVar "not") (EApp (EVar "isRawWord") (EApp (EVar "tailDefineRet") (EVar "self")))))) (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "body"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitArmValue") (EVar "e")) (EVar "env")) (EVar "body")) (EVar "slot")) (EVar "endL")) (EVar "rty"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "body0"))))
(DTypeSig false "vmTailOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "vmTailOperands" ((PVar "e") (PVar "env") (PAs "body" (PCon "CApp" (PCon "CVar" (PVar "name") PWild) (PVar "args") (PCon "CallSite" (PVar "mode") PWild PWild)))) (EMatch (EFieldAccess (EVar "e") "packageCallbacks") (arm (PCon "Some" (PVar "callbacks")) ((GBool (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name"))))) (EIf (EBinOp "&&" (EApp (EVar "isExactCall") (EVar "mode")) (EBinOp "==" (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EVar "callbacks") "targets")) (EApp (EVar "Some") (EApp (EVar "lengthS") (EVar "args"))))) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "exportClosure") (EVar "e")) (EVar "callbacks")) (EVar "name")) (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))) (EVar "None"))) (arm PWild () (EApp (EApp (EApp (EVar "closureTailOperands") (EVar "e")) (EVar "env")) (EVar "body")))))
(DFunDef false "vmTailOperands" ((PVar "e") (PVar "env") (PAs "body" (PCon "CApp" (PCon "CMethod" PWild PWild) PWild PWild))) (EApp (EApp (EApp (EVar "slotTailOperands") (EVar "e")) (EVar "env")) (EVar "body")))
(DFunDef false "vmTailOperands" (PWild PWild PWild) (EVar "None"))
(DTypeSig false "emitGuardChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyFun (TyCon "String") (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitGuardChain" ((PVar "e") (PVar "env0") (PVar "xs0") (PVar "failL")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList)) (EVar "env")) (clause ((PVar "env") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "bw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "g"))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "bw"))) (ELit (LString ", 3"))))) (DoLet false false (PVar "pass") (EBinOp "++" (ELit (LString "guardok")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "pass"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "failL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "pass") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest"))))) (clause ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EApp (EApp (EVar "emitRefutMatch") (EVar "e")) (EVar "env")) (EVar "p")) (EVar "v")) (EVar "failL"))) (DoExpr (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitSwitch" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit")))))))))))))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PList) (PVar "_branches") (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EListLit)) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft")))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PCons (PVar "_foc") (PVar "rest")) (PList) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft")))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PCons (PVar "foc") (PVar "rest")) (PAs "branches" (PCons (PCon "CTBranch" (PCon "HLit" PWild) PWild) PWild)) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLitChain") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "foc")) (EVar "rest")) (EVar "branches")) (EVar "dft")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PCons (PVar "_foc") (PVar "rest")) (PCons (PCon "CTBranch" (PCon "HUnit") (PVar "sub")) PWild) (PVar "_dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EMethodRef "sub")))
(DFunDef false "emitSwitch" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PCons (PVar "foc") (PVar "rest")) (PAs "branches" (PCons (PCon "CTBranch" (PVar "h") PWild) PWild)) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" PWild) () (EBlock (DoLet false false (PVar "rep") (EApp (EApp (EVar "switchDiscRep") (EVar "e")) (EVar "branches"))) (DoLet false false (PVar "tagReg") (EApp (EApp (EApp (EVar "discReg") (EVar "e")) (EVar "rep")) (EVar "foc"))) (DoLet false false (PVar "exh") (EApp (EApp (EVar "switchIsExhaustive") (EVar "e")) (EApp (EVar "coveredCtorNames") (EVar "branches")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConChain") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "foc")) (EVar "rest")) (EVar "tagReg")) (EVar "rep")) (EVar "branches")) (EVar "dft")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "exh"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "gapSwitchHead") (EVar "e")) (EVar "slot")) (EVar "endL")))))
(DTypeSig false "emitConChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "DiscRep") (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyFun (TyCon "Bool") (TyCon "Unit")))))))))))))))))
(DFunDef false "emitConChain" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") PWild (PVar "rest") PWild PWild (PList) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty") (PVar "exh")) (EIf (EBinOp "&&" (EVar "exh") (EBinOp "==" (EVar "ftL") (ELit (LString "")))) (EMatch (EVar "dft") (arm (PCon "CTFail" (PVar "site")) () (EApp (EApp (EVar "emitFailTrap") (EVar "e")) (EVar "site"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "emitConChain" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "foc") (PVar "rest") (PVar "tagReg") (PVar "rep") (PCons (PCon "CTBranch" (PVar "h") (PVar "sub")) (PVar "more")) (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty") (PVar "exh")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" (PTuple (PVar "c") (PVar "a"))) () (EBlock (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "tagReg"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "discExpected") (EVar "e")) (EVar "rep")) (EVar "c")))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "conyes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "connext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoLet false false (PVar "fields") (EApp (EApp (EApp (EApp (EVar "ctorFieldWords") (EVar "e")) (EVar "c")) (EVar "foc")) (EVar "a"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EBinOp "++" (EVar "fields") (EVar "rest"))) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EMethodRef "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConChain") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "foc")) (EVar "rest")) (EVar "tagReg")) (EVar "rep")) (EVar "more")) (EVar "dft")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "exh"))))) (arm (PCon "None") () (EBlock (DoExpr (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "heterogeneous constructor switch (a column is all-constructor or all-literal)")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "slot")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "endL"))))))))
(DTypeSig false "emitLitChain" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Ref") (TyCon "LTy")) (TyCon "Unit"))))))))))))))
(DFunDef false "emitLitChain" ((PVar "e") (PVar "env") (PVar "roots") (PVar "arms") (PVar "foc") (PVar "rest") (PVar "xs0") (PVar "dft") (PVar "slot") (PVar "endL") (PVar "ftL") (PVar "rty")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EVar "dft"))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PCon "LInt" (PVar "k"))) (PVar "sub")) (PVar "more"))) (EBlock (DoLet false false (PTuple (PVar "kw") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LInt") (EVar "k")))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "foc"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "kw"))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "lityes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "litnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EMethodRef "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "more"))))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PCon "LChar" (PVar "c"))) (PVar "sub")) (PVar "more"))) (EBlock (DoLet false false (PVar "cp") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c"))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "foc"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EBinOp "*" (EVar "cp") (ELit (LInt 2))) (ELit (LInt 1)))))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "lityes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "litnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EMethodRef "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "more"))))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PCon "LString" (PVar "s"))) (PVar "sub")) (PVar "more"))) (EBlock (DoLet false false (PTuple (PVar "lit") PWild) (EApp (EApp (EVar "emitLit") (EVar "e")) (EApp (EVar "LString") (EVar "s")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (EVar "r")) (ELit (LString "i64"))) (ELit (LString "mdk_string_eq"))) (EApp (EVar "i64Ops") (EListLit (EVar "foc") (EVar "lit")))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString ", 3"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "lityes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "litnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EMethodRef "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "more"))))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PCon "LFloat" (PVar "f"))) (PVar "sub")) (PVar "more"))) (EBlock (DoLet false false (PVar "cmp") (EApp (EApp (EApp (EVar "emitFloatLitEq") (EVar "e")) (EVar "foc")) (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "yes") (EBinOp "++" (ELit (LString "lityes")) (EVar "n"))) (DoLet false false (PVar "next") (EBinOp "++" (ELit (LString "litnext")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "yes"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "next"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "yes") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "e")) (EVar "env")) (EVar "roots")) (EVar "arms")) (EVar "rest")) (EVar "slot")) (EVar "endL")) (EVar "ftL")) (EVar "rty")) (EMethodRef "sub"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "next") (ELit (LString ":"))))) (DoExpr (EApp (EVar "go") (EVar "more"))))) (clause (PWild) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a literal switch head of an unexpected type")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "emitTrmcBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "trmcthen")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "trmcelse")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "f")))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "rhs") (PVar "b"))) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "rhs")) (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "rhs")) (EVar "b"))) (EVar "b")) (EApp (EApp (EApp (EVar "emitTrmcLeaf") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "rhs")) (EVar "b")))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "b"))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "b")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env2")) (EVar "b"))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "emitTrmcLeaf") (EVar "e")) (EVar "env")) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EVar "b"))))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CBlock" (PList (PCon "CSExpr" (PVar "ex"))))) (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EVar "env")) (EVar "ex")))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CBlock" (PCons (PVar "s") (PAs "rest" (PCons PWild PWild))))) (EApp (EApp (EApp (EVar "emitTrmcBody") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EApp (EVar "CBlock") (EVar "rest"))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "trmcdecend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DFunDef false "emitTrmcBody" ((PVar "e") (PVar "env") (PVar "ex")) (EApp (EApp (EApp (EVar "emitTrmcLeaf") (EVar "e")) (EVar "env")) (EVar "ex")))
(DTypeSig false "emitTrmcLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitTrmcLeaf" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "trmcCtx")) (arm (PCon "TrmcOff") () (EApp (EApp (EApp (EVar "emitValueRet") (EVar "e")) (EVar "env")) (EVar "ex"))) (arm (PCon "TrmcOn" (PVar "self") (PVar "arity") (PVar "destSlot") (PVar "loopL") (PVar "exitL") (PVar "pslots")) () (EIf (EApp (EApp (EApp (EApp (EApp (EVar "isCtorTail") (EApp (EVar "isCtor") (EVar "e"))) (EApp (EVar "ctorArity") (EVar "e"))) (EVar "self")) (EVar "arity")) (EVar "ex")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcCtor") (EVar "e")) (EVar "env")) (EApp (EVar "ctorTailName") (EVar "ex"))) (EApp (EVar "ctorTailLeadFields") (EVar "ex"))) (EApp (EVar "consTailArgs") (EVar "ex"))) (EApp (EVar "ctorTailSelfIdx") (EVar "ex"))) (EVar "destSlot")) (EVar "loopL")) (EVar "pslots")) (EIf (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "ex")) (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcTailCall") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "loopL")) (EVar "pslots")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "ex"))) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a self-call is left inside the loop that replaces it"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcBase") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "destSlot")) (EVar "exitL")))))))))
(DTypeSig false "emitTrmcTailCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "emitTrmcTailCall" ((PVar "e") (PVar "env") (PVar "ex") (PVar "loopL") (PVar "pslots")) (EBlock (DoLet false false (PVar "args") (EMatch (EApp (EApp (EVar "flattenApp") (EVar "ex")) (EListLit)) (arm (PTuple PWild (PVar "as_")) () (EVar "as_")))) (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "trmcStoreParamSlots") (EVar "e")) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "lengthS") (EVar "pslots")) (EApp (EVar "lengthS") (EVar "argOps")))) (EVar "pslots"))) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "loopL"))))))
(DTypeSig false "emitTrmcCtor" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit")))))))))))
(DFunDef false "emitTrmcCtor" ((PVar "e") PWild (PLit (LString "Some")) PWild PWild PWild PWild PWild PWild) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a tail call under `Some`, which has no cell for it to fill"))))
(DFunDef false "emitTrmcCtor" ((PVar "e") (PVar "env") (PVar "ctor") (PVar "leadFields") (PVar "args") (PVar "selfIdx") (PVar "destSlot") (PVar "loopL") (PVar "pslots")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitDestCell") (EVar "e")) (EVar "destSlot")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "ctor"))) (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "leadFields"))) (EVar "selfIdx"))) (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "trmcStoreParamSlots") (EVar "e")) (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "lengthS") (EVar "pslots")) (EApp (EVar "lengthS") (EVar "argOps")))) (EVar "pslots"))) (EVar "argOps"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "loopL"))))))
(DTypeSig false "emitTrmcBase" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit")))))))
(DFunDef false "emitTrmcBase" ((PVar "e") (PVar "env") (PVar "ex") (PVar "destSlot") (PVar "exitL")) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoLet false false (PVar "d") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString " = load ptr, ptr "))) (EApp (EVar "$core.display") (EVar "destSlot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "v"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "d"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "exitL"))))))
(DTypeSig true "emitGDispBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "gdispthen")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "gdispelse")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "f")))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CLet" (PCon "False") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "rhs") (PVar "b"))) (EBlock (DoLet false false (PVar "vt") (EApp (EApp (EApp (EVar "stampWord") (EVar "e")) (EVar "bid")) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "rhs")))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (EVar "vt")) (EVar "env"))) (EVar "b")))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CLet" (PCon "False") (PCon "PWild") (PVar "rhs") (PVar "b"))) (EBlock (DoLet false false PWild (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "rhs"))) (DoExpr (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "b")))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "emitGDispBlock") (EVar "e")) (EVar "env")) (EVar "stmts")))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "gdispdecend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable"))))))
(DFunDef false "emitGDispBody" ((PVar "e") (PVar "env") (PVar "ex")) (EApp (EApp (EApp (EVar "emitGDispLeaf") (EVar "e")) (EVar "env")) (EVar "ex")))
(DTypeSig false "emitGDispBlock" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "Unit")))))
(DFunDef false "emitGDispBlock" ((PVar "e") (PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EVar "emitGDispBody") (EVar "e")) (EVar "env")) (EVar "ex")))
(DFunDef false "emitGDispBlock" ((PVar "e") (PVar "env") (PCons (PVar "s") (PAs "rest" (PCons PWild PWild)))) (EApp (EApp (EApp (EVar "emitGDispBlock") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EVar "rest")))
(DFunDef false "emitGDispBlock" ((PVar "e") (PVar "env") (PVar "stmts")) (EApp (EApp (EApp (EVar "emitGDispLeaf") (EVar "e")) (EVar "env")) (EApp (EVar "CBlock") (EVar "stmts"))))
(DTypeSig false "emitGDispLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitGDispLeaf" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EUnOp "!" (EFieldAccess (EVar "e") "gDispCtx")) (arm (PCon "GDispOff") () (EApp (EApp (EApp (EVar "emitValueRet") (EVar "e")) (EVar "env")) (EVar "ex"))) (arm (PCon "GDispOn" PWild (PVar "members") (PVar "uslots") (PVar "destSlot") (PVar "exitL")) () (EMatch (EApp (EApp (EApp (EVar "gDispSpine") (EVar "e")) (EVar "members")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "heads") (PVar "f") (PVar "routes") (PVar "args"))) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "emitGDispCells") (EVar "e")) (EVar "env")) (EVar "heads")) (EVar "destSlot"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGDispEdge") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "routes")) (EVar "args")) (EVar "uslots"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "dispCallee") (EApp (EVar "canonFnName") (EVar "e"))) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "routes") (PVar "args"))) () (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "f")) (EVar "members")) (EApp (EApp (EApp (EVar "dispSaturates") (EApp (EApp (EVar "gDispFnArity") (EVar "e")) (EVar "f"))) (EVar "routes")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGDispEdge") (EVar "e")) (EVar "env")) (EVar "f")) (EVar "routes")) (EVar "args")) (EVar "uslots")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGDispBase") (EVar "e")) (EVar "env")) (EVar "members")) (EVar "ex")) (EVar "destSlot")) (EVar "exitL")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitGDispBase") (EVar "e")) (EVar "env")) (EVar "members")) (EVar "ex")) (EVar "destSlot")) (EVar "exitL")))))))))
(DTypeSig false "emitGDispBase" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "emitGDispBase" ((PVar "e") (PVar "env") (PVar "members") (PVar "ex") (PVar "destSlot") (PVar "exitL")) (EBlock (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EApp (EApp (EVar "dispIsBaseLeaf") (EApp (EVar "canonFnName") (EVar "e"))) (EApp (EVar "gDispIsFn") (EVar "e"))) (EApp (EVar "gDispFnArity") (EVar "e"))) (EVar "members")) (EVar "ex"))) (EApp (EApp (EVar "gapU") (EVar "e")) (ELit (LString "a group call is left inside the loop that replaces it"))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitTrmcBase") (EVar "e")) (EVar "env")) (EVar "ex")) (EVar "destSlot")) (EVar "exitL")))))
(DTypeSig false "emitGDispCells" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "emitGDispCells" ((PVar "e") (PVar "env") (PVar "xs0") (PVar "destSlot")) (ELetGroup ((lgb "go" (clause ((PList)) (ELit LUnit)) (clause ((PCons (PVar "h") (PVar "rest"))) (EBlock (DoLet false false (PVar "hv") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EListLit (EVar "h")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitDestCell") (EVar "e")) (EVar "destSlot")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "Cons")))) (EVar "hv")) (ELit (LInt 1)))) (DoExpr (EApp (EVar "go") (EVar "rest"))))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "emitGDispEdge" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Unit"))))))))
(DFunDef false "emitGDispEdge" ((PVar "e") (PVar "env") (PVar "f") (PVar "routes") (PVar "args") (PVar "uslots")) (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EApp (EApp (EVar "trmcStoreParamSlots") (EVar "e")) (EVar "uslots")) (EBinOp "++" (EVar "dictWords") (EVar "argOps")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EApp (EVar "gDispLabel") (EVar "f")))))))
(DTypeSig true "emitFnBody" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitFnBody" ((PVar "e") (PVar "env0") (PVar "self") (PVar "other0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PTuple (PVar "thenL") (PVar "elseL")) (EApp (EApp (EApp (EVar "emitTailIfHead") (EVar "e")) (EVar "env")) (EVar "c"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "thenL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "t"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "elseL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "go") (EVar "env")) (EVar "f"))))) (clause ((PVar "env") (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTailDecision") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))) (clause ((PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EIf (EApp (EApp (EApp (EVar "letBinds") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "bindLet") (EVar "e")) (EVar "env")) (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))) (EVar "e2")) (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EApp (EApp (EApp (EApp (EVar "CLet") (EVar "recF")) (EVar "pat")) (EVar "e1")) (EVar "e2"))))) (clause ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EMatch (EApp (EApp (EApp (EApp (EVar "bindLetGroup") (EVar "e")) (EVar "env")) (EVar "binds")) (EVar "body")) (arm (PCon "Some" (PVar "env2")) () (EApp (EApp (EVar "go") (EVar "env2")) (EVar "body"))) (arm (PCon "None") () (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EVar "letGroupGap") (EVar "e"))) (DoExpr (EApp (EApp (EApp (EVar "emitRawWordRet") (EVar "e")) (EApp (EVar "tailDefineRet") (EVar "self"))) (EVar "v"))))))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EMatch (EApp (EVar "lastStmtExpr") (EVar "stmts")) (arm (PCon "Some" (PVar "last")) () (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "emitBlockInit") (EVar "e")) (EVar "env")) (EVar "stmts"))) (EVar "last"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EApp (EVar "CBlock") (EVar "stmts")))))) (clause ((PVar "env") (PVar "other")) (EApp (EApp (EApp (EApp (EApp (EVar "emitTailLeaf") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "other")) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "other"))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "other0"))))
(DTypeSig false "emitBlockInit" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitBlockInit" (PWild (PVar "env") (PList)) (EVar "env"))
(DFunDef false "emitBlockInit" (PWild (PVar "env") (PList PWild)) (EVar "env"))
(DFunDef false "emitBlockInit" ((PVar "e") (PVar "env") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "emitBlockInit") (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitBlockLead") (EVar "e")) (EVar "env")) (EVar "s")) (EVar "rest"))) (EVar "rest")))
(DTypeSig false "emitTailIfHead" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "emitTailIfHead" ((PVar "e") (PVar "env") (PVar "c")) (EBlock (DoLet false false (PTuple (PVar "cv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "c"))) (DoLet false false (PVar "ci") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "cv"))) (DoLet false false (PVar "cb") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString " = icmp ne i64 "))) (EApp (EVar "$core.display") (EVar "ci"))) (ELit (LString ", 0"))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "thenL") (EBinOp "++" (ELit (LString "then")) (EVar "n"))) (DoLet false false (PVar "elseL") (EBinOp "++" (ELit (LString "else")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cb"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "thenL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "elseL"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "thenL") (EVar "elseL")))))
(DTypeSig false "emitTailDecision" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyCon "Unit"))))))))
(DFunDef false "emitTailDecision" ((PVar "e") (PVar "env") (PVar "self") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PTuple (PVar "sv") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "scrut"))) (DoLet false false (PVar "slot") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "slot")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "endL") (EBinOp "++" (ELit (LString "decend")) (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e"))))) (DoLet false false (PVar "rty") (EApp (EVar "Ref") (EVar "LTInt"))) (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EApp (EVar "NativeTail") (EVar "self")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitTreeShared") (EVar "e")) (EVar "env")) (EListLit (EVar "sv"))) (EVar "arms")) (EListLit (EVar "sv"))) (EVar "slot")) (EVar "endL")) (ELit (LString ""))) (EVar "rty")) (EVar "tree"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "saved"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "endL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "slot"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "emitJoinedRet") (EVar "e")) (EVar "self")) (EVar "r")))))
(DTypeSig true "emitTailClauseTree" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyApp (TyCon "List") (TyCon "Pat")) (TyCon "CExpr"))) (TyFun (TyCon "Loc") (TyCon "Unit"))))))))
(DFunDef false "emitTailClauseTree" ((PVar "e") (PVar "env") (PVar "self") (PVar "arity") (PVar "clauses") (PVar "site")) (EBlock (DoLet false false (PVar "saved") (EUnOp "!" (EFieldAccess (EVar "e") "clauseReturn"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EApp (EVar "NativeTail") (EVar "self")))) (DoLet false false (PVar "word") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitClauseResult") (EVar "e")) (EVar "env")) (EVar "arity")) (EVar "clauses")) (ELit (LString ""))) (EVar "site"))) (DoExpr (EApp (EApp (EApp (EVar "emitJoinedRet") (EVar "e")) (EVar "self")) (EVar "word"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "clauseReturn")) (EVar "saved")))))
(DTypeSig false "emitTailLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "Unit") (TyCon "Unit")) (TyCon "Unit")))))))
(DFunDef false "emitTailLeaf" ((PVar "e") (PVar "env") (PVar "self") (PVar "ex") (PVar "orValue")) (EIf (EApp (EVar "not") (EApp (EVar "isTailCall") (EVar "ex"))) (EApp (EVar "orValue") (ELit LUnit)) (EMatch (EApp (EApp (EApp (EApp (EVar "tailWorker") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "w") (PVar "args"))) () (EApp (EApp (EApp (EApp (EApp (EVar "emitWorkerTailCall") (EVar "e")) (EVar "env")) (EVar "sym")) (EVar "w")) (EVar "args"))) (arm (PCon "None") () (EIf (EApp (EVar "isRawWord") (EApp (EVar "tailDefineRet") (EVar "self"))) (EApp (EApp (EApp (EApp (EVar "emitWordTailLeaf") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "ex")) (EApp (EApp (EApp (EApp (EVar "emitRet") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "ex")))))))
(DTypeSig false "emitWorkerTailCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "RawWorker") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "Unit")))))))
(DFunDef false "emitWorkerTailCall" ((PVar "e") (PVar "env") (PVar "sym") (PCon "RawWorker" PWild (PVar "ks") (PVar "ret")) (PVar "args")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EApp (EApp (EVar "emitRawArgs") (EVar "e")) (EVar "env")) (EVar "True")) (EVar "ks")) (EVar "args"))) (DoLet false false (PVar "ty") (EApp (EVar "rawKindTy") (EVar "ret"))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EVar "sym"))) (EVar "ty")) (EVar "ops")))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ret ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "")))))))
(DTypeSig false "emitWordTailLeaf" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitWordTailLeaf" ((PVar "e") (PVar "env") (PVar "self") (PVar "ex")) (EMatch (EApp (EApp (EApp (EVar "directCallOperands") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "ops"))) () (EApp (EApp (EApp (EApp (EVar "emitDirectTailCall") (EVar "e")) (EVar "self")) (EVar "sym")) (EVar "ops"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "overCallOperands") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "sym") (PVar "ops") (PVar "extra"))) () (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitImplCallWith") (EVar "e")) (EVar "NoTailCall")) (EVar "sym")) (EVar "ops")) (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "ex"))) (EVar "cw")) (EVar "extra"))))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EApp (EVar "ownClosureOperands") (EVar "e")) (EVar "env")) (EVar "self")) (EVar "ex")) (arm (PCon "Some" (PVar "ops")) () (EApp (EApp (EApp (EApp (EVar "emitDirectTailCall") (EVar "e")) (EVar "self")) (EApp (EVar "tailDefineSym") (EVar "self"))) (EBinOp "::" (ELit (LString "%clos")) (EVar "ops")))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "slotTailOperands") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "clos") (PVar "ops"))) () (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (ELit (LString "0"))) (EVar "clos")) (EVar "ops"))) (arm (PCon "None") () (EMatch (EApp (EApp (EApp (EVar "closureTailOperands") (EVar "e")) (EVar "env")) (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "cw") (PVar "ops"))) () (EApp (EApp (EApp (EApp (EVar "emitApplyAnyRet") (EVar "e")) (EApp (EApp (EVar "packageCallSite") (EVar "e")) (EVar "ex"))) (EVar "cw")) (EVar "ops"))) (arm (PCon "None") () (EMatch (EApp (EVar "fileBoundArgs") (EVar "ex")) (arm (PCon "Some" (PTuple (PVar "mode") (PVar "args"))) () (EApp (EApp (EApp (EVar "emitFileBoundRet") (EVar "e")) (EVar "mode")) (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "emitValueRet") (EVar "e")) (EVar "env")) (EVar "ex")))))))))))))))
(DTypeSig false "closureTailOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "closureTailOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") PWild) (EApp (EVar "appParts") (EVar "ex"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "name") PWild) () (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "||" (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name")) (EApp (EApp (EVar "isGlobalValue") (EVar "e")) (EVar "name"))) (EApp (EVar "not") (EApp (EVar "isRuntimeBoundHead") (EVar "name")))) (EBinOp "/=" (EVar "name") (EVar "siteSentinelName"))) (EApp (EVar "not") (EApp (EApp (EVar "isRefCellName") (EVar "e")) (EVar "name")))) (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hd"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "cw") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))))) (EVar "None"))) (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name")) (EBlock (DoLet false false (PVar "ops") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "lookupVarG") (EVar "e")) (EVar "env")) (EVar "name"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "cw") (EBinOp "++" (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes")) (EVar "ops")))))) (EVar "None"))) (arm (PCon "CMethod" PWild PWild) () (EVar "None")) (arm PWild () (EBlock (DoLet false false (PTuple (PVar "cw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hd"))) (DoExpr (EApp (EVar "Some") (ETuple (EVar "cw") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))))))))))
(DTypeSig false "directCallOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "directCallOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple PWild PWild (PCon "CallExact")) () (EApp (EApp (EApp (EVar "knownCallOperands") (EVar "e")) (EVar "env")) (EVar "ex"))) (arm PWild () (EVar "None"))))
(DTypeSig false "overCallOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "overCallOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EMatch (EApp (EVar "appParts") (EVar "ex")) (arm (PTuple PWild PWild (PCon "CallOver" (PVar "surplus"))) () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "sym") (PVar "ops"))) (EBlock (DoLet false false (PVar "arity") (EBinOp "-" (EApp (EVar "lengthS") (EVar "ops")) (EVar "surplus"))) (DoExpr (ETuple (EVar "sym") (EApp (EApp (EVar "take") (EVar "arity")) (EVar "ops")) (EApp (EApp (EVar "drop") (EVar "arity")) (EVar "ops"))))))) (EApp (EApp (EApp (EVar "knownCallOperands") (EVar "e")) (EVar "env")) (EVar "ex")))) (arm PWild () (EVar "None"))))
(DTypeSig false "knownCallOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "knownCallOperands" ((PVar "e") (PVar "env") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") PWild) (EApp (EVar "appParts") (EVar "ex"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "fname0") PWild) () (EBlock (DoLet false false (PVar "fname") (EApp (EApp (EVar "canonFnName") (EVar "e")) (EVar "fname0"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname0"))) (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "fname"))) (EApp (EVar "hasArgs") (EVar "args"))) (EApp (EVar "isNone") (EApp (EApp (EApp (EVar "rawWorkerCall") (EVar "e")) (EVar "fname")) (EApp (EVar "lengthS") (EVar "args"))))) (EApp (EVar "Some") (ETuple (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "fname"))) (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")))) (EVar "None"))))) (arm (PCon "CDict" (PVar "fname") (PVar "routes")) () (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "fname"))) (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "fname"))) (EBinOp ">" (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "lengthS") (EVar "args"))) (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoExpr (EApp (EVar "Some") (ETuple (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "fname"))) (EBinOp "++" (EVar "dictWords") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))))))) (EVar "None"))) (arm (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "siteArity") (PAs "route" (PCon "RKey" PWild (PVar "tag") PWild PWild)) (PVar "implRoutes") (PVar "methRoutes"))) () (EIf (EApp (EVar "hasArgs") (EVar "args")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "implForSite") (EVar "e")) (EVar "name")) (EVar "iface")) (EVar "tag")) (EVar "siteArity"))) (ELam ((PVar "ent")) (ELet false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args")) (ELet false (PVar "dictRoutes") (EApp (EApp (EApp (EApp (EVar "staticEntryDictRoutes") (EVar "e")) (EVar "name")) (EVar "ent")) (EApp (EApp (EApp (EApp (EApp (EVar "MethodEvidence") (EVar "iface")) (EVar "siteArity")) (EVar "route")) (EVar "implRoutes")) (EVar "methRoutes"))) (ELet false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "dictRoutes")) (EApp (EVar "Some") (ETuple (EApp (EApp (EApp (EVar "implEntryFnName") (EVar "e")) (EVar "name")) (EVar "ent")) (EBinOp "++" (EVar "dictWords") (EVar "argOps"))))))))) (EVar "None"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "ownClosureOperands" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "ownClosureOperands" ((PVar "e") (PVar "env") (PCon "TailDefine" PWild PWild (PCon "True") PWild) (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "ex"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "isExactCall") (EVar "mode"))) (EVar "None") (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f") PWild) () (EIf (EApp (EApp (EVar "isOwnClosure") (EVar "env")) (EVar "f")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (EVar "None"))) (arm (PCon "CDict" (PVar "f") (PVar "routes")) () (EIf (EApp (EApp (EVar "isOwnClosure") (EVar "env")) (EVar "f")) (EBlock (DoLet false false (PVar "argOps") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "args"))) (DoExpr (EApp (EVar "Some") (EBinOp "++" (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes")) (EVar "argOps"))))) (EVar "None"))) (arm PWild () (EVar "None")))))))
(DFunDef false "ownClosureOperands" (PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "emitRet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "TailDefine") (TyFun (TyCon "CExpr") (TyCon "Unit"))))))
(DFunDef false "emitRet" ((PVar "e") (PVar "env") (PVar "self") (PVar "ex")) (EMatch (EApp (EVar "tailDefineRet") (EVar "self")) (arm (PCon "RawWord") () (EApp (EApp (EApp (EVar "emitValueRet") (EVar "e")) (EVar "env")) (EVar "ex"))) (arm (PVar "ret") () (EBlock (DoLet false false (PVar "r") (EMatch (ETuple (EVar "ret") (EVar "ex")) (arm (PTuple (PCon "RawF64B") (PCon "CVar" (PVar "x") PWild)) () (EMatch (EApp (EApp (EVar "omLookup") (EVar "x")) (EVar "env")) (arm (PCon "Some" (PTuple (PVar "reg") (PCon "LTFloatS"))) () (EApp (EApp (EVar "packFloat") (EVar "e")) (ETuple (EVar "reg") (EApp (EApp (EVar "loadBoxSlot") (EVar "e")) (EVar "reg"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "ret")) (EVar "ex"))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitRawAs") (EVar "e")) (EVar "env")) (EVar "ret")) (EVar "ex"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ret ")) (EApp (EVar "$core.display") (EApp (EVar "rawKindTy") (EVar "ret")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "")))))))))
(DTypeSig false "emitValueRet" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyCon "Unit")))))
(DFunDef false "emitValueRet" ((PVar "e") (PVar "env") (PVar "ex")) (EBlock (DoLet false false (PTuple (PVar "v") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "v"))))))
(DTypeSig false "emitTuple" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitTuple" ((PVar "e") (PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "es"))) (DoExpr (EIf (EApp (EVar "allConstWords") (EVar "words")) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (ELit (LString "$tuple")))) (EVar "words")) (EVar "LTCon")) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "$tuple"))) (EVar "words"))))))
(DTypeSig false "emitRecordCreate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitRecordCreate" ((PVar "e") (PVar "env") (PVar "name") (PVar "fields")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "emitFieldExprs") (EVar "e")) (EVar "env")) (EVar "fields"))) (DoExpr (EIf (EApp (EVar "allConstWords") (EVar "words")) (ETuple (EApp (EApp (EApp (EVar "emitConstDataCell") (EVar "e")) (EApp (EApp (EVar "cellTag") (EVar "e")) (EVar "name"))) (EVar "words")) (EVar "LTCon")) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "name")) (EVar "words"))))))
(DTypeSig false "emitFieldAccess" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitFieldAccess" ((PVar "e") (PVar "env") (PVar "ex") (PVar "label") (PVar "ord")) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EVar "label") (ELit (LString "value"))) (EBinOp "<" (EVar "ord") (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "w")) (ELit (LInt 0)))) (DoExpr (ETuple (EVar "f") (EVar "LTInt")))) (EBlock (DoLet false false (PVar "f") (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "w")) (EVar "ord"))) (DoExpr (ETuple (EVar "f") (EVar "LTInt"))))))))
(DTypeSig false "emitRecordUpdate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRecordUpdate" ((PVar "e") (PVar "env") (PVar "recName") (PVar "base") (PVar "updates")) (EBlock (DoLet false false (PTuple (PVar "bw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "base"))) (DoLet false false (PVar "updatePairs") (EApp (EApp (EApp (EVar "emitUpdatePairs") (EVar "e")) (EVar "env")) (EVar "updates"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EApp (EApp (EVar "buildUpdateWords") (EVar "e")) (EVar "bw")) (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "recName"))) (EVar "updatePairs")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "recName")) (EVar "words")))))
(DTypeSig false "emitVariantUpdate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitVariantUpdate" ((PVar "e") (PVar "env") (PVar "con") (PVar "base") (PVar "updates")) (EBlock (DoLet false false (PTuple (PVar "bw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "base"))) (DoLet false false (PVar "updatePairs") (EApp (EApp (EApp (EVar "emitUpdatePairs") (EVar "e")) (EVar "env")) (EVar "updates"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EApp (EApp (EVar "buildUpdateWords") (EVar "e")) (EVar "bw")) (EApp (EApp (EVar "ctorArity") (EVar "e")) (EVar "con"))) (EVar "updatePairs")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (EVar "con")) (EVar "words")))))
(DTypeSig false "emitRefCellExtern" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitRefCellExtern" ((PVar "e") (PVar "env") (PLit (LString "Ref")) (PVar "args")) (EApp (EApp (EApp (EVar "emitRefAlloc") (EVar "e")) (EVar "env")) (EVar "args")))
(DFunDef false "emitRefCellExtern" ((PVar "e") (PVar "env") PWild (PVar "args")) (EApp (EApp (EApp (EVar "emitSetRef") (EVar "e")) (EVar "env")) (EVar "args")))
(DTypeSig false "emitRefAlloc" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitRefAlloc" ((PVar "e") (PVar "env") (PList (PVar "x"))) (EBlock (DoLet false false (PTuple (PVar "xw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoExpr (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "$ref"))) (EListLit (EVar "xw"))))))
(DFunDef false "emitRefAlloc" ((PVar "e") (PVar "_env") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "Ref expects exactly 1 argument"))))
(DTypeSig false "emitSetRef" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitSetRef" ((PVar "e") (PVar "env") (PList (PVar "r") (PVar "x"))) (EBlock (DoLet false false (PTuple (PVar "rw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "r"))) (DoLet false false (PTuple (PVar "xw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoLet false false (PVar "p") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " = inttoptr i64 "))) (EApp (EVar "$core.display") (EVar "rw"))) (ELit (LString " to ptr"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 8"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "xw"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EApp (EVar "emitStoreBarrier") (EVar "e")) (EVar "p")) (EVar "xw"))) (DoExpr (ETuple (ELit (LString "1")) (EVar "LTInt")))))
(DFunDef false "emitSetRef" ((PVar "e") (PVar "_env") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "setRef expects exactly 2 arguments"))))
(DTypeSig false "emitFieldExprs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitFieldExprs" ((PVar "e") (PVar "env") (PVar "fields")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "CField" PWild PWild (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EBinOp "::" (EVar "w") (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "fields"))))
(DTypeSig false "emitUpdatePairs" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))))
(DFunDef false "emitUpdatePairs" ((PVar "e") (PVar "env") (PVar "fields")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PCon "CField" PWild (PVar "ord") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "ex"))) (DoExpr (EBinOp "::" (ETuple (EVar "ord") (EVar "w")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "fields"))))
(DTypeSig false "emitArrayCreate" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitArrayCreate" ((PVar "e") (PVar "env") (PVar "es")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "emitArgs") (EVar "e")) (EVar "env")) (EVar "es"))) (DoExpr (EApp (EApp (EApp (EVar "emitArrayAlloc") (EVar "e")) (EApp (EVar "lengthS") (EVar "words"))) (EVar "words")))))
(DTypeSig false "emitRangeArray" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRangeArray" ((PVar "e") (PVar "env") (PVar "lo") (PVar "hi") (PVar "incl")) (EBlock (DoLet false false (PTuple (PVar "lo_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hi"))) (DoLet false false (PVar "lo_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lo_w"))) (DoLet false false (PVar "hi_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "hi_w"))) (DoLet false false (PVar "hi_adj") (EIf (EVar "incl") (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "hi_raw"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))) (EVar "hi_raw"))) (DoLet false false (PVar "rawCount") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "rawCount"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "hi_adj"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ""))))) (DoLet false false (PVar "empty") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EMethodRef "empty"))) (ELit (LString " = icmp sle i64 "))) (EApp (EVar "$core.display") (EVar "hi_adj"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ""))))) (DoLet false false (PVar "count") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString " = select i1 "))) (EApp (EVar "$core.display") (EMethodRef "empty"))) (ELit (LString ", i64 0, i64 "))) (EApp (EVar "$core.display") (EVar "rawCount"))) (ELit (LString ""))))) (DoLet false false (PVar "p") (EApp (EApp (EVar "emitArrayDynAlloc") (EVar "e")) (EDictApp "count"))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "condL") (EBinOp "++" (ELit (LString "rng_cond")) (EVar "n"))) (DoLet false false (PVar "bodyL") (EBinOp "++" (ELit (LString "rng_body")) (EVar "n"))) (DoLet false false (PVar "doneL") (EBinOp "++" (ELit (LString "rng_done")) (EVar "n"))) (DoLet false false (PVar "ic") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "ic")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "ic")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "condL") (ELit (LString ":"))))) (DoLet false false (PVar "iv") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp sge i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "doneL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "bodyL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "bodyL") (ELit (LString ":"))))) (DoLet false false (PVar "elem_sum") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "elem_sum"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ""))))) (DoLet false false (PVar "elem_w") (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "elem_sum"))) (DoLet false false (PVar "off1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "off") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString " = mul i64 "))) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString ", 8"))))) (DoLet false false (PVar "fp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "elem_w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "fp"))) (ELit (LString ""))))) (DoLet false false (PVar "iv2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "doneL") (ELit (LString ":"))))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = ptrtoint ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EVar "w") (EVar "LTCon")))))
(DTypeSig false "emitArrayMakeWith" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitArrayMakeWith" ((PVar "e") (PVar "env") (PList (PVar "nExpr") (PVar "fExpr"))) (EBlock (DoLet false false (PTuple (PVar "n_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "nExpr"))) (DoLet false false (PTuple (PVar "fw") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "fExpr"))) (DoLet false false (PVar "count") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "n_w"))) (DoLet false false (PVar "p") (EApp (EApp (EVar "emitArrayDynAlloc") (EVar "e")) (EDictApp "count"))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "condL") (EBinOp "++" (ELit (LString "mw_cond")) (EVar "n"))) (DoLet false false (PVar "bodyL") (EBinOp "++" (ELit (LString "mw_body")) (EVar "n"))) (DoLet false false (PVar "doneL") (EBinOp "++" (ELit (LString "mw_done")) (EVar "n"))) (DoLet false false (PVar "ic") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "ic")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  store i64 0, ptr ")) (EVar "ic")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "condL") (ELit (LString ":"))))) (DoLet false false (PVar "iv") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp sge i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "doneL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "bodyL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "bodyL") (ELit (LString ":"))))) (DoLet false false (PVar "ti") (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "iv"))) (DoLet false false (PVar "elem") (EApp (EApp (EApp (EApp (EApp (EVar "emitApplyAnyWith") (EVar "e")) (EVar "NoTailCall")) (ELit (LString "0"))) (EVar "fw")) (EListLit (EVar "ti")))) (DoLet false false (PVar "off1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoLet false false (PVar "off") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString " = mul i64 "))) (EApp (EVar "$core.display") (EVar "off1"))) (ELit (LString ", 8"))))) (DoLet false false (PVar "ep") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "ep"))) (ELit (LString " = getelementptr i8, ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString ", i64 "))) (EApp (EVar "$core.display") (EVar "off"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EDictApp "elem"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ep"))) (ELit (LString ""))))) (DoLet false false (PVar "iv2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "doneL") (ELit (LString ":"))))) (DoLet false false (PVar "w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "w"))) (ELit (LString " = ptrtoint ptr "))) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString " to i64"))))) (DoExpr (ETuple (EVar "w") (EVar "LTCon")))))
(DFunDef false "emitArrayMakeWith" ((PVar "e") (PVar "_env") PWild) (EApp (EApp (EVar "gapE") (EVar "e")) (ELit (LString "arrayMakeWith takes two arguments"))))
(DTypeSig false "emitList" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyTuple (TyCon "String") (TyCon "LTy"))))))
(DFunDef false "emitList" ((PVar "e") PWild (PList)) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Nil"))) (EListLit)))
(DFunDef false "emitList" ((PVar "e") (PVar "env") (PVar "xs")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "emitListWords") (EVar "e")) (EVar "env")) (EVar "xs"))) (DoExpr (EIf (EApp (EVar "allConstWords") (EVar "words")) (EApp (EApp (EVar "emitConstList") (EVar "e")) (EVar "words")) (EApp (EApp (EVar "emitRtList") (EVar "e")) (EVar "words"))))))
(DTypeSig false "emitListWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitListWords" ((PVar "e") (PVar "env") (PVar "exprs")) (ELetGroup ((lgb "go" (clause ((PList)) (EListLit)) (clause ((PCons (PVar "x") (PVar "xs"))) (EBlock (DoLet false false (PTuple (PVar "w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "x"))) (DoExpr (EBinOp "::" (EVar "w") (EApp (EVar "go") (EVar "xs")))))))) (EApp (EVar "go") (EVar "exprs"))))
(DTypeSig false "emitRangeList" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Bool") (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitRangeList" ((PVar "e") (PVar "env") (PVar "lo") (PVar "hi") (PVar "incl")) (EBlock (DoLet false false (PTuple (PVar "lo_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "lo"))) (DoLet false false (PTuple (PVar "hi_w") PWild) (EApp (EApp (EApp (EVar "emitExpr") (EVar "e")) (EVar "env")) (EVar "hi"))) (DoLet false false (PVar "lo_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "lo_w"))) (DoLet false false (PVar "hi_raw") (EApp (EApp (EVar "untagInt") (EVar "e")) (EVar "hi_w"))) (DoLet false false (PVar "hi_adj") (EIf (EVar "incl") (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "hi_raw"))) (ELit (LString ", 1"))))) (DoExpr (EVar "r"))) (EVar "hi_raw"))) (DoLet false false (PVar "count") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "hi_adj"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ""))))) (DoLet false false (PTuple (PVar "nil_w") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Nil"))) (EListLit))) (DoLet false false (PVar "acc") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "acc")) (ELit (LString " = alloca i64"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "nil_w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ""))))) (DoLet false false (PVar "ic") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EVar "ic")) (ELit (LString " = alloca i64"))))) (DoLet false false (PVar "im1") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "im1"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "im1"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "condL") (EBinOp "++" (ELit (LString "rl_cond")) (EVar "n"))) (DoLet false false (PVar "bodyL") (EBinOp "++" (ELit (LString "rl_body")) (EVar "n"))) (DoLet false false (PVar "doneL") (EBinOp "++" (ELit (LString "rl_done")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "condL") (ELit (LString ":"))))) (DoLet false false (PVar "iv") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoLet false false (PVar "cmp") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString " = icmp slt i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 0"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "cmp"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "doneL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "bodyL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "bodyL") (ELit (LString ":"))))) (DoLet false false (PVar "elem_raw") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "elem_raw"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "lo_raw"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ""))))) (DoLet false false (PVar "elem_w") (EApp (EApp (EVar "tagInt") (EVar "e")) (EVar "elem_raw"))) (DoLet false false (PVar "tail_w") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "tail_w"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ""))))) (DoLet false false (PTuple (PVar "cons_w") PWild) (EApp (EApp (EApp (EVar "emitCtorAlloc") (EVar "e")) (ELit (LString "Cons"))) (EListLit (EVar "elem_w") (EVar "tail_w")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "cons_w"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ""))))) (DoLet false false (PVar "iv2") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString " = sub i64 "))) (EApp (EVar "$core.display") (EVar "iv"))) (ELit (LString ", 1"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  store i64 ")) (EApp (EVar "$core.display") (EVar "iv2"))) (ELit (LString ", ptr "))) (EApp (EVar "$core.display") (EVar "ic"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  br label %")) (EVar "condL")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "doneL") (ELit (LString ":"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = load i64, ptr "))) (EApp (EVar "$core.display") (EVar "acc"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTCon")))))
