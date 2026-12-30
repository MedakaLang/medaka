# META
source_lines=2552
stages=DESUGAR,MARK
# SOURCE
-- Expressions: `emitRefExpr` leaves a value on the stack, `emitRefTail` returns it.
-- The two and the lowerings of each form call one another, so they are one module.

import backend.wasm_symbol_names as WN
import support.diag_codes.{DiagCode(..)}
import backend.wasm_repr.{
  WasmRepr(..), WasmValue(..), physicalType, valueLines, valueRepr
}
import backend.wasm_demand.{
  Env, JsImport(..), envBindUnstamped, envEmpty, envHas, envRestrict,
  exprHasFallthrough, isCmpOp, paramEnvOver
}
import backend.wasm_demand as WD
import backend.trmc_analysis.{
  SelfRef(..), clauseArityOf, consTailArgs, ctorTailIsCons, ctorTailLeadFields,
  ctorTailName, dispCallee, dispIsBaseLeaf, dispSaturates, flattenApp, freeVars,
  freeVarsClauses, isCtorTail, isSelfSatApp, selfFree
}
import ir.core_walk.{bindName, patBinders}
import ir.let_group.{isValue}
import backend.wasm_let_groups.{LgCycle(..), LgMember(..), planLgCycles}
import backend.emit_target.{Backend(..)}
import frontend.ast.{
  Addr(..), BinderId(..), Lit(..), Loc(..), Pat(..), Route(..),
  isTaggedFixedHead, noBinderId, noDeclLoc
}
import ir.extern_lower.{externRuntimeKey}
import ir.core_ir.{
  CArm(..), CBind(..), CClause(..), CExpr(..), CField(..), CGuard(..),
  CHead(..), CStmt(..), CTBranch(..), CTree(..), CallMode(..),
  MethodEvidence(..), instanceWord, intNumKey, intNumTestName,
  isRuntimeBoundHead, siteSentinelName
}
import list.{chunks, drop, indexed, partition, range, replicate}
import backend.extern_catalog.{WasmFamily(..)}
import backend.core_validate.{isUnprovidedOn}
import support.ordmap.{omEmpty, omFromNames, omHasKey, omLookup}
import support.util.{anyList, contains, dedup, filterList, listLen, startsWith}
import ir.call_modes.{callModeFor}
import types.private_mangle.{dictTag}
import backend.emit_plan.{EmitPlan(..), MethodSlot(..), interfaceSlots}
import backend.emit_support.{
  appParts, appSourceLoc, forEachU, isExactCall, isFallthroughSentinel,
  isTailCall, labelFallthrough, siteLiteralLoc
}
import backend.wasm_text_coverage.{isCheckedCall}
import backend.wasm_preamble_text.{textWords}
import backend.wasm_emit_lines.{
  gname, indent, indentBy, labelName, symNameW, syntheticLocalName, userFnW,
  userGlobalW, wrapperW
}
import backend.wasm_emit_impl_entries.{implEntrySymW, staticEntryDictRoutesW}
import backend.wasm_emit_params.{
  WParam(..), allPlainParams, capLoadAt, codeHeadW, codeParamLoadsW,
  codeParamLocalsW, codeShapeW, selfClosureW, synthParams, synthWParams,
  syntheticEnv
}
import backend.wasm_emit_state.{WasmEmit(..), freshLamId}
import backend.wasm_emit_or_arms.{
  OrArm(..), orArms, orBlockExit, orBodyEnv, withOrBodies
}
import backend.wasm_emit_prog.{
  FnCtx(..), Prog(..), SelfLoopW(..), WDispCtx(..), WTrmcCtx(..),
  WasmProgramIndex(..), canonFn, cexprIsFloat, definedArityW, fnParamCountW,
  implForWSite, leafArm, methodValueArityW, progBinding, progEmit, progFnCtx,
  progFnMemberW, progForBinding, progInFn, progIndex, progValMemberW,
  progWithOrBlocks, progWithSelfLoop, rawProgramW, stampedAppW
}
import backend.wasm_emit_gaps.{ctag, gapLP, missLP, missOr, unprovidedExternW}
import backend.wasm_emit_registry.{globalW, noteFuncRef, typeNameW}
import backend.wasm_emit_calls.{
  CallEndW(..), applyLocalW, applyPackedW, applyW, boxIntW, callFnW,
  callOrJumpW, endValueW, rtCallW, selfLoopBodyW, unboxIntW
}
import backend.wasm_emit_constants.{
  constantLinesW, hoistConstW, staticOpOk, wConstClos
}
import backend.wasm_emit_lifted.{addLifted, addLiftedNamed, closNewW}
import backend.wasm_emit_ctors.{
  conHeadInfo, ctorArity, ctorOrdinal, ctorStructName, fieldReadStruct, isCtor,
  switchTypeName, syntheticCtorOrdinal, tupleCtorName, typeCtorCount
}
import backend.wasm_emit_locals.{
  cFieldExpr, clauseLocals, collectExprLocals, divrLocal, fileBoundW,
  localDeclRef, localTargetW, maxIndexAt, mintLocalW, notIn, projLocalName,
  scratchLocal, scratchLocalDecls
}
import backend.wasm_emit_literals.{
  emitLitI32, emitLitRef, floatLitOperands, strBytesW
}
import backend.wasm_emit_traps.{
  emitDivZeroGuard, siteLocInstrs, sitePackedW, trapOperands, trapWordInstr,
  wasmFailTrap, wasmNonexhTrap, wasmTrapBytes
}
import backend.wasm_emit_prim.{
  binBranchW, binOpReprW, fixedWidthWrapW, i32OrW, intChkCall, intChkNegCall,
  intOpCanOverflow, normInt64, safeDivisorW, unboxI64W, unboxU64W, unboxedW,
  valueArithName, valueRelName, wasmBinOp32, wasmBinOp64, wasmFloatArith,
  wasmFloatCmp, wasmU64Op
}
import backend.wasm_emit_dicts.{
  callSlotW, isDictRouteW, missesArity, routeWitnesses, slotArityW, slotFieldW,
  slotIndexW
}
import backend.wasm_emit_switch.{
  branchOrdMapW, conSwitchBodies, conSwitchOpen, conSwitchSlots, switchFieldOccs
}
import backend.wasm_emit_pattern.{
  bindParamAliases, bindPatRef, clausePatCodeEnv, envBind, patTestBind
}
import backend.wasm_emit_extern_call.{ExternCallW(..), OperandW(..), unitW}
import backend.wasm_emit_extern_strings.{stringExternW}
import backend.wasm_emit_extern_scalars.{scalarExternW}
import backend.wasm_emit_extern_host.{hostExternW, indexTrapW, messageTrapW}
import backend.wasm_emit_extern_arrays.{arrayExternW, byteBlockExternW}
import backend.wasm_emit_externs.{
  emitFfiEtaW, externDisplayW, externFamilyW, hasFamilyW, isFfiExternW,
  isRefSetW, isWasmEtaExtern, jsImportForW, jsffiWrapperW, runtimeNameW
}
import backend.wasm_emit_tmc.{
  emitFtSentinel, ftSentinelInstrs, isWDispWrapper, isWTrmcWrapper,
  trmcCellOrdinal, trmcCellStruct, wDispDestL, wDispEdgeTarget, wDispFirstL,
  wDispHeadL, wDispLoopName, wDispSpineParts, wTrmcDestL, wTrmcFirstL,
  wTrmcHeadL, wTrmcLinkParent, wTrmcRecordDctor, wTrmcStoreSlots, wTrmcTempL
}

-- a foreign function applied: its wrapper called with as many arguments as it has, else
-- its closure applied
emitFfiAppW : Prog ->
  Env ->
  Int ->
  CExpr ->
  String ->
  List CExpr ->
  CallEndW ->
  List String
emitFfiAppW prog env d hd name args end = match jsImportForW prog name
  Err gap => gap
  Ok imp =>
    if listLen args == listLen imp.params then
      flatMap (a => emitRefExpr prog env d a) args
        ++ [callFnW prog end (jsffiWrapperW prog imp) (listLen args)]
    else
      emitIndirectApp prog env d hd args end

-- Data fixed at compile time: one immutable global made when the module starts, where
-- every instruction of it may stand in an initializer; else the expression as it is.
emitStaticRef : Prog -> Env -> Int -> CExpr -> List String
emitStaticRef prog env d x =
  let emit = progEmit prog
  emit.inStatic := True
  let ins = emitRefExpr prog env d x
  emit.inStatic := False
  if all staticOpOk ins then
    hoistConstW prog "eq" (constantLinesW ins)
  else if any (i => startsWith "array.new_fixed $u8arr" i) ins then
    emitRefExpr prog env d x
  else
    ins

execBoundKind : Int
execBoundKind = 2

-- Entering a file bound pushes its grant and asks the host for a frame.  Off a tail
-- position ([keep]) the host always makes one, so leaving pops one.  In a tail position
-- it makes one only where no equal bound is active, and says whether it did, so a loop
-- that enters its bound again keeps its tail call.
fileBoundEnterW : Prog -> Env -> Int -> CExpr -> Int -> Bool -> List String
fileBoundEnterW prog env d g mode keep =
  emitRefExpr prog env d g
    ++ [
      rtCallW prog "mdk_push_grant" 1,
      "i32.const \{intToString mode}",
      "i32.const \{if keep then "1" else "0"}",
      rtCallW prog "mdk_file_bound_enter" 2,
    ]

export
programReprW : Prog -> WasmRepr
programReprW prog = if rawProgramW prog then WInt63 else WBoxEq

programValueW : Prog -> List String -> WasmValue
programValueW prog lines = WasmValue (programReprW prog) lines

prependValueW : List String -> WasmValue -> WasmValue
prependValueW prefix (WasmValue repr lines) = WasmValue repr (prefix ++ lines)

-- A position that consumes a machine value (a condition, an operand of a primitive
-- operator) asks for that value instead of a reference: `emitCondW`, `emitIntRawW`
-- and `emitFloatRawW` leave an i32, an i64 and an f64.  Each descends into the
-- expressions that pass a value on, and otherwise emits the reference: where its
-- last instruction boxes a value of the wanted kind, the box is left out, and where
-- it does not, an unbox follows.  In a scalar program every value is an i64 already.
emitCondW : Prog -> Env -> Int -> CExpr -> List String
emitCondW prog env0 d e0 = if rawProgramW prog then emitRefExpr prog env0 d e0 ++ ["i64.const 0", "i64.ne"] else go env0 e0
  where
    go _ (CLit (LBool b)) = [if b then "i32.const 1" else "i32.const 0"]
    go env (CBinPrim op l r tag loc)
      | isCmpOp op = compareI32W prog env d BinopW { op, l, r, tag, loc }
    go env (CIf c t f) =
      go env c
        ++ ["if (result i32)"]
        ++ indent (go env t)
        ++ ["else"]
        ++ indent (go env f)
        ++ ["end"]
    go env e =
      i32OrW ["ref.cast (ref i31)", "i31.get_u"] (emitRefExpr prog env d e)

emitIntRawW : Prog -> Env -> Int -> CExpr -> List String
emitIntRawW prog env0 d e0 = if rawProgramW prog then emitRefExpr prog env0 d e0 else go env0 e0
  where
    go _ (CLit (LInt n)) = ["i64.const " ++ intToString n]
    go env (CIf c t f) =
      emitCondW prog env d c
        ++ ["if (result i64)"]
        ++ indent (go env t)
        ++ ["else"]
        ++ indent (go env f)
        ++ ["end"]
    go env e =
      unboxedW
        ((box, before) =>
          if isCheckedCall "mdk_box_int" box then
            Some []
          else if box == "ref.i31" && before == "array.len" then
            Some ["i64.extend_i32_u"]
          else
            None)
        [unboxIntW prog]
        (emitRefExpr prog env d e)

-- An index already held to its container's bounds, as an i32.
emitIndexW : Prog -> Env -> Int -> CExpr -> List String
emitIndexW prog env d e =
  i32OrW ["ref.cast (ref i31)", "i31.get_s"] (emitRefExpr prog env d e)

emitFloatRawW : Prog -> Env -> Int -> CExpr -> List String
emitFloatRawW prog env0 d e0 = go env0 e0
  where
    go env (CIf c t f) =
      emitCondW prog env d c
        ++ ["if (result f64)"]
        ++ indent (go env t)
        ++ ["else"]
        ++ indent (go env f)
        ++ ["end"]
    go env e =
      unboxedW
        ((box, _) => if box == "struct.new $float" then Some [] else None)
        ["ref.cast (ref $float)", "struct.get $float 0"]
        (emitRefExpr prog env d e)

-- The clauses of a function over its parameters: each in a block that a clause whose
-- patterns miss, or whose guards all fail, leaves for the next one.  [base] is what is in
-- scope besides the parameters: what a local function captures.
--
-- A single clause of plain parameters has nothing to test and needs no block, unless its
-- guards can fall through.
export
emitClausesW : Prog -> Env -> List WParam -> List CClause -> List String
emitClausesW prog base params [CClause pats body]
  | allPlainParams pats && not (exprHasFallthrough body) =
    let aliases = bindParamAliases prog pats params
    aliases ++ emitRefTail prog (paramEnvOver pats base) body
emitClausesW prog base params clauses = go clauses 0
  where
    go [] _ = wasmNonexhTrap (progEmit prog) (progFnCtx prog).site
    go ((CClause pats body) :: rest) i =
      let label = labelName WN.WClause i
      let (tests, binds, env) = clausePatCodeEnv prog base pats params label
      -- the fall-through names its block in the tree, so what it lowers to does not
      -- depend on when it is lowered
      let labelled = labelFallthrough body label
      ["block " ++ label]
        ++ indent (tests ++ binds ++ emitRefTail prog env labelled)
        ++ ["end"]
        ++ go rest (i + 1)

-- Occurrences of methods and of constrained functions.  The evidence says which
-- dictionaries they take, and those go ahead of the values: the method's own, then the
-- instance's.  `backend/wasm_emit_dicts.mdk` has the dictionary itself.

-- The method [name] applied to [args].
--
-- A selected instance is a direct call where the arguments are as many as its function
-- takes.  Any other application goes through the method as a value, after every argument
-- is evaluated; a function with no value parameter is no value of that kind, and its call
-- is made once the arguments are evaluated.  Through a dictionary the site cannot know
-- how many the function takes, and calls its slot (`emitDictRoutedRef`).
emitMethodRef : Prog ->
  Env ->
  Int ->
  String ->
  MethodEvidence ->
  List CExpr ->
  CallMode ->
  CallEndW ->
  List String
emitMethodRef prog env d name ev args mode end = match ev.meDispatch
  RKey _ _ _ _ if missesArity mode =>
    let head = emitMethodValueRef prog env d name ev
    if methodValueArityW prog (CMethod name ev) <= 0 then
      emitLateHeadApp prog env d head args end
    else
      head
        ++ flatMap (a => emitRefExpr prog env d a) args
        ++ applyW prog end (listLen args)
  RKey _ _ _ _ => emitMethodRKeyCallRef prog env d name ev args end
  RDict dict => emitDictRoutedRef prog env d name ev dict args end
  RDictFwd dict => emitDictRoutedRef prog env d name ev dict args end
  route@(RProj r path) =>
    -- a super read out of a dictionary: into a local, then as any other
    let dict = projLocalName r path
    routeWitnesses prog env [route]
      ++ ["local.set $" ++ gname dict]
      ++ emitDictRoutedRef
        prog
        (envBindUnstamped dict env)
        d
        name
        ev
        dict
        args
        end
  RNone =>
    gapLP
        prog
        ("wasm W5: RNone arg-tag dispatch for '" ++ name ++ "' is out of slice")
      ++ endValueW end
  RScalar _ =>
    gapLP
        prog
        ("wasm W5: RScalar route for method '" ++ name ++ "' is out of slice")
      ++ endValueW end

-- The direct call of a selected instance's method.  A function that reads none of its
-- instance's dictionaries is defined without them, so the call passes only those the
-- definition has (`staticEntryDictRoutesW`).
emitMethodRKeyCallRef : Prog ->
  Env ->
  Int ->
  String ->
  MethodEvidence ->
  List CExpr ->
  CallEndW ->
  List String
emitMethodRKeyCallRef prog env d name ev args end =
  let tag = optionOr "" (instanceWord ev.meDispatch)
  let argInstrs = flatMap (a => emitRefExpr prog env d a) args
  match implForWSite prog name ev.meIface tag ev.meArity
    Some entry =>
      let kept = staticEntryDictRoutesW entry ev
      let words = routeWitnesses prog env kept
      words
        ++ argInstrs
        ++ callOrJumpW
          prog
          end
          (implEntrySymW name entry)
          (listLen kept + listLen args)
    None =>
      missLP
          prog
          "wasm layer-15: no impl of method '\{name}' for instance '\{tag}'"
        ++ endValueW end

-- The method [name] through its slot of the dictionary in the local [dict], given that
-- dictionary, the method's own and the values.  As many values as the interface declares
-- call the slot's function.  Any other count applies the slot's closure, which takes as
-- many as the instance's function does.  A word that is no dictionary traps.
emitDictRoutedRef : Prog ->
  Env ->
  Int ->
  String ->
  MethodEvidence ->
  String ->
  List CExpr ->
  CallEndW ->
  List String
emitDictRoutedRef prog env d name ev dict args end =
  let slots = interfaceSlots (progIndex prog).methodTables ev.meIface
  match slotIndexW name 0 slots
    None =>
      missLP
          prog
          "wasm: method '\{name}' is not a slot of interface '\{ev.meIface}'"
        ++ endValueW end
    Some (i, slot) =>
      if envHas dict env then
        let operands =
          ["local.get $" ++ gname dict]
            ++ routeWitnesses prog env ev.meContext
            ++ flatMap (a => emitRefExpr prog env d a) args
        if listLen args == slot.valueArity then
          operands
            ++ slotFieldW dict 2 "$slotarr" i
            ++ callSlotW prog (slotArityW slot) end
        else
          slotFieldW dict 3 "$dictarr" i
            ++ operands
            ++ applyW prog end (1 + listLen ev.meContext + listLen args)
      else
        missLP prog "wasm W5: dict param '\{dict}' not in scope"
          ++ endValueW end

-- The constrained function [name] applied to [args], a dictionary for each constraint
-- ahead of them.  Only an exact application is a direct call: a function written without
-- its last parameter returns a closure, and takes the rest through that.
emitDictRef : Prog ->
  Env ->
  Int ->
  String ->
  List Route ->
  List CExpr ->
  CallMode ->
  CallEndW ->
  List String
emitDictRef prog env d name routes args mode end =
  if envHas name env then
    emitLocalDictRef prog env d name routes args end
  else if not (progFnMemberW prog name) then
    missLP prog ("wasm W5: CDict over unknown function '" ++ name ++ "'")
      ++ endValueW end
  else if isExactCall mode then
    let words = routeWitnesses prog env routes
    let argInstrs = flatMap (a => emitRefExpr prog env d a) args
    words
      ++ argInstrs
      ++ callOrJumpW prog end (userFnW name) (listLen routes + listLen args)
  else if optionOr 0 (definedArityW prog (CDict name routes)) <= 0 then
    let head = emitDictValueRef prog env d name routes
    emitLateHeadApp prog env d head args end
  else
    emitIndirectApp prog env d (CDict name routes) args end

-- a constrained local function: a closure whose first parameters are the dictionaries
emitLocalDictRef : Prog ->
  Env ->
  Int ->
  String ->
  List Route ->
  List CExpr ->
  CallEndW ->
  List String
emitLocalDictRef prog env d name routes args end =
  let words = routeWitnesses prog env routes
  let argInstrs = flatMap (a => emitRefExpr prog env d a) args
  emitVarRef prog env d name
    ++ words
    ++ argInstrs
    ++ applyLocalW prog env name end (listLen routes + listLen args)

-- The method [name] as a value: a lambda of as many parameters as it takes, whose body is
-- the call with them all, and whose captures are the dictionaries the evidence names.
-- One that takes none is its call, and through a dictionary the value is the slot's
-- closure applied to the dictionaries alone.
emitMethodValueRef : Prog ->
  Env ->
  Int ->
  String ->
  MethodEvidence ->
  List String
emitMethodValueRef prog env d name ev =
  let node = CMethod name ev
  let arity = methodValueArityW prog node
  if arity <= 0 || isDictRouteW ev.meDispatch then
    let mode = callModeFor (definedArityW prog node) 0
    emitMethodRef prog env d name ev [] mode CallValueW
  else
    etaClosureW prog env node arity

-- the constrained function [name] as a value, the same way
emitDictValueRef : Prog -> Env -> Int -> String -> List Route -> List String
emitDictValueRef prog env d name routes =
  let node = CDict name routes
  if envHas name env then
    emitLocalDictRef prog env d name routes [] CallValueW
  else if progFnMemberW prog name then
    let arity = optionOr 0 (definedArityW prog node)
    if arity <= 0 then
      emitDictRef prog env d name routes [] CallExact CallValueW
    else
      etaClosureW prog env node arity
  else
    missLP prog ("wasm E23: CDict value over unknown function '" ++ name ++ "'")

-- [head] as a lambda of [arity] parameters; no source name starts with `$`
etaClosureW : Prog -> Env -> CExpr -> Int -> List String
etaClosureW prog env head arity =
  let names = map (i => "$hov" ++ intToString i) (range 0 arity)
  let params = map (n => PVar n (Loc "" 0 0 0 0) noBinderId) names
  let body = stampedAppW prog head (map (n => CVar n AGlobal) names)
  emitClosure prog env params body

-- An expression as a value: an i64 in a program whose every value is one, else a
-- `(ref eq)`.  [d] counts the matches and switches around it, each of which keeps what it
-- reads in the scratch local of its depth.

export
emitRefExpr : Prog -> Env -> Int -> CExpr -> List String
emitRefExpr prog env d expr = valueLines (emitValueW prog env d expr)

refOnlyValueW : Prog -> CExpr -> (Unit -> List String) -> WasmValue
refOnlyValueW prog expr body =
  if rawProgramW prog then
    programValueW
      prog
      (gapLP prog ("scalar-mode: unsupported Core IR node " ++ ctag expr))
  else
    WasmValue WBoxEq (body ())

export
emitValueW : Prog -> Env -> Int -> CExpr -> WasmValue
emitValueW prog env0 d app0 = go env0 app0
  where
    go _env (CLit l) =
      if rawProgramW prog then
        emitLitI32 prog l
      else
        WasmValue WBoxEq (emitLitRef prog l)
    go env (CVar x _) = programValueW prog (emitVarRef prog env d x)
    go env (CBinPrim op l r tag loc) =
      let b = BinopW { op, l, r, tag, loc }
      if rawProgramW prog then
        WasmValue (binOpReprW op) (emitIntBinRef prog env d b)
      else
        WasmValue WBoxEq (emitBinRef prog env d b)
    go env (CUnOp op x tag loc) =
      programValueW prog (emitUnRef prog env d op x tag loc)
    go env (CIf c t f) =
      let ci = emitCondW prog env d c
      let tv = go env t
      let fv = go env f
      WasmValue
        (valueRepr tv)
        (ci
          ++ ["if (result " ++ physicalType (programReprW prog) ++ ")"]
          ++ indent (valueLines tv)
          ++ ["else"]
          ++ indent (valueLines fv)
          ++ ["end"])
    go env (CLet recF pat e1 e2) =
      let (prefix, env2) = emitLetBindingW prog env d recF pat e1
      prependValueW prefix (go env2 e2)
    go env (CLetGroup binds body) = refOnlyValueW prog (CLetGroup
      binds
      body) (() =>
      emitLetGroupWith
        prog
        env
        d
        (env2 b => emitRefExpr prog env2 d b)
        binds
        body)
    go env (CBlock stmts) = emitBlockRef prog env d stmts
    go env (app@(CApp _ _ _)) = programValueW prog (emitAppRef prog env d app)
    go env (node@(CDecision scrut arms tree)) =
      refOnlyValueW prog node (() => emitDecisionRef prog env d scrut arms tree)
    go env (node@(CLam pats body)) =
      refOnlyValueW prog node (() => emitClosure prog env pats body)
    go env (node@(CMethod name ev)) =
      refOnlyValueW prog node (() => emitMethodValueRef prog env d name ev)
    go env (node@(CDict name routes)) =
      refOnlyValueW prog node (() => emitDictValueRef prog env d name routes)
    go env (node@(CTuple es)) =
      refOnlyValueW prog node (() => emitTupleRef prog env d es)
    go env (node@(CList es)) =
      refOnlyValueW prog node (() => emitListRef prog env d es)
    go env (node@(CRangeList lo hi incl)) =
      refOnlyValueW prog node (() => emitRangeListRef prog env d lo hi incl)
    go env (node@(CArray es)) =
      refOnlyValueW prog node (() => emitArrayCreateRef prog env d es)
    go env (node@(CRangeArray lo hi incl)) =
      refOnlyValueW prog node (() => emitRangeArrayRef prog env d lo hi incl)
    go env (node@(CRecord name fields)) =
      refOnlyValueW prog node (() => emitRecordRef prog env d name fields)
    go env (node@(CFieldAccess ex label recName ord)) = refOnlyValueW
      prog
      node
      (() => emitFieldAccessRef prog env d ex label recName ord)
    go env (node@(CRecordUpdate recName base fields)) = refOnlyValueW
      prog
      node
      (() => emitRecordUpdateRef prog env d recName base fields)
    go env (node@(CVariantUpdate con base fields)) = refOnlyValueW
      prog
      node
      (() => emitVariantUpdateRef prog env d con base fields)
    go env (CStatic x) =
      if rawProgramW prog then
        go env x
      else
        WasmValue WBoxEq (emitStaticRef prog env d x)
    go _env other =
      programValueW
        prog
        (gapLP prog (if rawProgramW prog then
          "scalar-mode: unsupported Core IR node " ++ ctag other
        else
          "ref-mode: unsupported Core IR node \{ctag other} [in \{progBinding prog}]"))

-- a name as a value: a local, a global, a constructor, or the closure of a function
emitVarRef : Prog -> Env -> Int -> String -> List String
emitVarRef prog env d x =
  if rawProgramW prog then
    if envHas x env then
      ["local.get " ++ localTargetW prog env x]
    else if progValMemberW prog x then
      [globalW prog "global.get" ("$" ++ userGlobalW x)]
    else if progFnMemberW prog x then
      [callFnW prog CallValueW (userFnW x) 0]
    else if isUnprovidedOn
      WasmBackend
      (optionOr "" (externRuntimeKey (progEmit prog).externFacts x)) then
      unprovidedExternW
        (progEmit prog)
        (optionOr "" (externRuntimeKey (progEmit prog).externFacts x))
    else
      missLP
        prog
        ("unbound variable '"
          ++ externDisplayW (progEmit prog) x
          ++ "' (scalar mode: not a local, global value, or known function)")
  else
    emitVarRefBoxed prog env d x

emitVarRefBoxed : Prog -> Env -> Int -> String -> List String
emitVarRefBoxed prog env d x = match emitFtSentinel x
  Some instrs => instrs
  None => emitVarRefPlain prog env d x

emitVarRefPlain : Prog -> Env -> Int -> String -> List String
emitVarRefPlain prog env d x =
  if envHas x env then
    ["local.get " ++ localTargetW prog env x]
  else if progValMemberW prog x then
    [globalW prog "global.get" ("$" ++ userGlobalW x), "ref.as_non_null"]
  else if x == "True" then
    ["i32.const 1", "ref.i31"]
  else if x == "False" then
    ["i32.const 0", "ref.i31"]
  else if hasFamilyW prog x "constant" then
    runtimeConstantW prog (runtimeNameW prog x)
  else if hasFamilyW prog x "fallthrough" then
    ftSentinelInstrs (runtimeNameW prog x)
  else if isCtor prog x then
    if ctorArity prog x == 0 then
      emitCtorConstruct prog env d x []
    else
      emitCtorEtaClosure prog x
  else if progFnMemberW prog x then
    noteFuncRef prog ("$" ++ wrapperW x)
    wConstClos prog ("$" ++ wrapperW x) (fnParamCountW prog x)
  else if canonFn prog x /= x then
    -- a prelude name that a desugaring wrote, under the name the prelude defines it by
    emitVarRef prog env d (canonFn prog x)
  else if isWasmEtaExtern (progEmit prog) (runtimeNameW prog x) then
    emitExternEtaClosure prog x
  else if isFfiExternW prog x then
    emitFfiEtaW prog x
  else if isUnprovidedOn WasmBackend (runtimeNameW prog x) then
    unprovidedExternW (progEmit prog) (runtimeNameW prog x)
  else
    missLP
      prog
      "unbound variable '\{x}' (not a local, global value, constructor, or known function) [in \{progBinding prog}]"

-- A constant of the runtime.  A Char is its codepoint; an Int has 63 bits, whose bounds
-- are written as text because their neighbours are past what the compiler itself computes
-- in.
runtimeConstantW : Prog -> String -> List String
runtimeConstantW _ "charMinBound" = ["i32.const 0", "ref.i31"]
runtimeConstantW _ "charMaxBound" = ["i32.const 1114111", "ref.i31"]
runtimeConstantW _ "pi" = ["f64.const 3.141592653589793", "struct.new $float"]
runtimeConstantW _ "e" = ["f64.const 2.718281828459045", "struct.new $float"]
runtimeConstantW prog "intMaxBound" =
  ["i64.const 4611686018427387903", boxIntW prog]
runtimeConstantW prog "intMinBound" =
  ["i64.const -4611686018427387904", boxIntW prog]
runtimeConstantW prog name = missLP prog "wasm: unknown constant '\{name}'"

-- an extern as a value: a closure whose code makes the call from its argument array
emitExternEtaClosure : Prog -> String -> List String
emitExternEtaClosure prog name =
  let arity = match omLookup name (progEmit prog).externFacts
    Some fact => match fact.callableShape
      Some shape => shape.loweredCoreArity
      None => panic ("internal error: missing-extern-abi: " ++ name)
    None => panic ("internal error: missing-extern-requirement: " ++ name)
  let lamName = "$" ++ WN.wasmName (WN.WGenerated WN.WExternEta name 0)
  noteFuncRef prog lamName
  addLiftedNamed
    prog
    lamName
    (codeShapeW arity)
    (emitExternEtaDefine prog lamName name arity)
  wConstClos prog lamName arity

-- The scratch locals of an array or byte-block call at depth 0
-- (`wasm_emit_extern_arrays.mdk`), which are all a wrapper of one declares.
arrayEtaScratchLocals : List String
arrayEtaScratchLocals = [
  "(local \{syntheticLocalName WN.W7Aexi 0} i32)",
  "(local \{syntheticLocalName WN.W7Aexn 0} i32)",
  "(local \{syntheticLocalName WN.W7Aexarr 0} (ref null $arr))",
  "(local \{syntheticLocalName WN.W7Aexlst 0} (ref eq))",
  "(local \{syntheticLocalName WN.W7Aexf 0} (ref eq))",
  "(local \{syntheticLocalName WN.W7Aexv 0} (ref eq))",
  "(local \{syntheticLocalName WN.W7Aexbits 0} i64)",
  "(local \{syntheticLocalName WN.W7Raarr 0} (ref null $arr))",
]

emitExternEtaDefine : Prog -> String -> String -> Int -> List String
emitExternEtaDefine outer lamName symbol arity =
  let prog = progInFn outer
  let params = synthParams arity
  let name = runtimeNameW prog symbol
  let family = optionOr WasmLeaf (externFamilyW (progEmit prog) name)
  let call =
    emitExternCallW
      prog
      (syntheticEnv params 0 envEmpty)
      0
      noDeclLoc
      family
      name
      (map (p => CVar p AGlobal) params)
  let arrayScratch = match family
    WasmArray => arrayEtaScratchLocals
    WasmByteBlock => arrayEtaScratchLocals
    _ => scratchLocalDecls prog
  let localLines = codeParamLocalsW arity ++ arrayScratch
  [codeHeadW lamName arity]
    ++ map ("  " ++ _) localLines
    ++ indent (codeParamLoadsW arity ++ call ++ ["return"])
    ++ ["  )"]

-- a constructor with fields as a value: a closure that builds the cell
emitCtorEtaClosure : Prog -> String -> List String
emitCtorEtaClosure prog ctor =
  let arity = ctorArity prog ctor
  let lamName = "$" ++ WN.wasmName (WN.WGenerated WN.WCtorEta ctor 0)
  noteFuncRef prog lamName
  addLiftedNamed
    prog
    lamName
    (codeShapeW arity)
    (emitCtorEtaDefine prog lamName ctor arity)
  wConstClos prog lamName arity

emitCtorEtaDefine : Prog -> String -> String -> Int -> List String
emitCtorEtaDefine prog lamName ctor arity =
  let params = synthParams arity
  let argVars = map (p => CVar p AGlobal) params
  let body =
    emitCtorConstruct prog (syntheticEnv params 0 envEmpty) 0 ctor argVars
  let localLines = codeParamLocalsW arity
  [codeHeadW lamName arity]
    ++ map ("  " ++ _) localLines
    ++ indent (codeParamLoadsW arity ++ body ++ ["return"])
    ++ ["  )"]

-- A primitive operator applied: the type its operands were stamped with, and its place.
data BinopW = BinopW {
  op : String,
  l : CExpr,
  r : CExpr,
  tag : String,
  loc : Loc,
}

siteOfW : Prog -> BinopW -> Int
siteOfW prog b = sitePackedW (progEmit prog) b.loc

emitBinRef : Prog -> Env -> Int -> BinopW -> List String
emitBinRef prog env d b
  -- the operands' type is not known here: the runtime looks at the left one's shape
  | b.op == "++" =
    emitRefExpr prog env d b.l
      ++ emitRefExpr prog env d b.r
      ++ [rtCallW prog "mdk_append" 2]
  | b.op == "::" =
    ["i32.const 0"]
      ++ emitRefExpr prog env d b.l
      ++ emitRefExpr prog env d b.r
      ++ ["struct.new $C_Cons"]
  | isCmpOp b.op && not (rawProgramW prog) =
    compareI32W prog env d b ++ ["ref.i31"]
  | otherwise = boxedBinW prog env d b

boxedBinW : Prog -> Env -> Int -> BinopW -> List String
boxedBinW prog env d b = match binBranchW prog env b.op b.l b.r b.tag
  "u64" => emitU64BinRef prog env d b
  "i64" => emitI64BinRef prog env d b
  "float" => emitFloatBinRef prog env d b
  branch if startsWith "value-" branch =>
    emitRefExpr prog env d b.l
      ++ emitRefExpr prog env d b.r
      ++ [rtCallW prog ("mdk_value_" ++ valueArithName b.op) 2]
  _ => emitIntBinRef prog env d b

-- A comparison in a ref-mode program, as an i32 0 or 1.
compareI32W : Prog -> Env -> Int -> BinopW -> List String
compareI32W prog env d b = match binBranchW prog env b.op b.l b.r b.tag
  "u64" => both (e => emitRefExpr prog env d e ++ unboxU64W) ++ [wasmU64Op b.op]
  "i64" =>
    both (e => emitRefExpr prog env d e ++ unboxI64W) ++ [wasmBinOp64 prog b.op]
  "float" => both (emitFloatRawW prog env d) ++ [wasmFloatCmp b.op]
  "string" =>
    let code = both (e => emitRefExpr prog env d e ++ ["ref.cast (ref $str)"])
    match b.op
      "==" => code ++ [rtCallW prog "mdk_str_eq" 2]
      "/=" => code ++ [rtCallW prog "mdk_str_eq" 2, "i32.eqz"]
      op =>
        code ++ [rtCallW prog "mdk_str_cmp" 2, "i32.const 0", wasmBinOp32 op]
  "compare" => emitValueCmpW prog env d "" b
  "compare-number" => emitValueCmpW prog env d "_num" b
  _ => both (emitIntRawW prog env d) ++ [wasmBinOp64 prog b.op]
  where
    both operand =
      let l = operand b.l
      l ++ operand b.r

-- An `Int` operator, or a fixed-width one of at most 32 bits, over i64s: an Int past
-- 2^30 is boxed, so no i32 holds every one.  `+ - * /` of `Int` go through a checked
-- operator, which stops the program where the result is no Int; a fixed-width result is
-- brought back into its range instead (`fixedWidthWrapW`).
emitIntBinRef : Prog -> Env -> Int -> BinopW -> List String
emitIntBinRef prog env d b =
  let raw = rawProgramW prog
  let box = if raw then [] else [boxIntW prog]
  let site = siteOfW prog b
  let li = emitIntRawW prog env d b.l
  let ri = emitIntRawW prog env d b.r

  let fixed = isTaggedFixedHead b.tag
  let instrs =
    if intOpCanOverflow b.op && not fixed then
      intChkCall prog b.op site
    else if raw && fixed && intOpCanOverflow b.op then
      wasmBinOp64 prog b.op :: normInt64
    else
      [wasmBinOp64 prog b.op]
  let wrap = fixedWidthWrapW b.tag b.op
  if isDivisionW b.op && safeDivisorW b.r then
    li ++ ri ++ [wasmBinOp64 prog b.op] ++ wrap ++ box
  else if isDivisionW b.op then
    let divisor =
      if raw then syntheticLocalName WN.WScalarDivr 0 else divrLocal prog d
    li
      ++ ri
      ++ emitDivZeroGuard (progEmit prog) b.op divisor site
      ++ instrs
      ++ wrap
      ++ box
  else if isCmpOp b.op then
    li ++ ri ++ [wasmBinOp64 prog b.op, "i64.extend_i32_u"]
  else
    li ++ ri ++ instrs ++ wrap ++ box

isDivisionW : String -> Bool
isDivisionW op = op == "/" || op == "%"

-- `U64` arithmetic, unsigned over the boxed i64s; `+ - *` wrap as i64s do.
emitU64BinRef : Prog -> Env -> Int -> BinopW -> List String
emitU64BinRef prog env d b =
  let li = emitRefExpr prog env d b.l ++ unboxU64W
  let ri = emitRefExpr prog env d b.r ++ unboxU64W
  li ++ ri ++ wideDivGuardW prog d b ++ [wasmU64Op b.op, "struct.new $u64"]

-- `I64` arithmetic.  `/` is a runtime function, since `i64.div_s` traps on
-- `minBound / -1`; `i64.rem_s` answers 0 there.
emitI64BinRef : Prog -> Env -> Int -> BinopW -> List String
emitI64BinRef prog env d b =
  let li = emitRefExpr prog env d b.l ++ unboxI64W
  let ri = emitRefExpr prog env d b.r ++ unboxI64W
  let instr =
    if b.op == "/" then rtCallW prog "mdk_i64_div" 2 else wasmBinOp64 prog b.op
  li ++ ri ++ wideDivGuardW prog d b ++ [instr, "struct.new $i64"]

wideDivGuardW : Prog -> Int -> BinopW -> List String
wideDivGuardW prog d b =
  if isDivisionW b.op then
    emitDivZeroGuard (progEmit prog) b.op (divrLocal prog d) (siteOfW prog b)
  else
    []

-- [value], and after it the location [site] holds.
locatedOperand : Prog -> Env -> Int -> CExpr -> CExpr -> List String
locatedOperand prog env d (CLit (LInt 0)) value = emitRefExpr prog env d value
locatedOperand prog env d site value = match siteLiteralLoc site
  Some loc =>
    emitRefExpr prog env d value
      ++ siteLocInstrs (progEmit prog) (sitePackedW (progEmit prog) loc)
  None => trapOperands prog d (emitIntRawW prog env d site) (emitRefExpr
    prog
    env
    d
    value) [
    rtCallW prog "mdk_write_err_loc" 1,
  ]

-- A comparison whose operands state no scalar type, through the runtime's
-- shape-dispatched helpers: `$mdk_value_*`, or where the program has no strings the
-- number-only `$mdk_value_*_num` ([suffix]).  Ordering has one helper an operator
-- and not a three-way result, which cannot say that NaN is unordered.
emitValueCmpW : Prog -> Env -> Int -> String -> BinopW -> List String
emitValueCmpW prog env d suffix b =
  let operands = emitRefExpr prog env d b.l ++ emitRefExpr prog env d b.r
  -- each helper answers with a boxed Bool
  let helper =
    name => [
      rtCallW prog "mdk_value_\{name}\{suffix}" 2,
      "ref.cast (ref i31)",
      "i31.get_u",
    ]
  match b.op
    "==" => operands ++ helper "eq"
    "/=" => operands ++ helper "eq" ++ ["i32.eqz"]
    op => operands ++ helper (valueRelName op)

-- Float arithmetic; Wasm has no remainder of f64s, so `%` is a runtime function.
emitFloatBinRef : Prog -> Env -> Int -> BinopW -> List String
emitFloatBinRef prog env d b =
  let l = emitFloatRawW prog env d b.l
  let r = emitFloatRawW prog env d b.r
  let instr =
    if b.op == "%" then rtCallW prog "mdk_float_rem" 2 else wasmFloatArith b.op
  l ++ r ++ [instr, "struct.new $float"]

envBindGroups : List CBind -> Env -> Env
envBindGroups = WD.envBindGroups

emitUnRef : Prog ->
  Env ->
  Int ->
  String ->
  CExpr ->
  String ->
  Loc ->
  List String
emitUnRef prog env d "-" x tag loc =
  if not (rawProgramW prog) && cexprIsFloat prog env (CUnOp "-" x tag loc) then
    emitFloatRawW prog env d x ++ ["f64.neg", "struct.new $float"]
  else
    -- checked: the least Int has no negation
    emitIntRawW prog env d x
      ++ intChkNegCall prog (sitePackedW (progEmit prog) loc)
      ++ (if rawProgramW prog then [] else [boxIntW prog])
emitUnRef prog _ _ op _ _ _ =
  gapLP
    prog
    "\{if rawProgramW prog then "scalar-mode" else "ref-mode"}: unsupported unary op '\{op}'"
-- A `let` of a pattern, which the typechecker proved to match: [e1] goes to a scratch
-- local one past those it uses itself, and the names are read out of that.
emitDestructureLet : Prog -> Env -> Int -> Pat -> CExpr -> (List String, Env)
emitDestructureLet prog env d pat e1 =
  let de = maxIndexAt e1 d + 1
  let sv = scratchLocal prog WN.WScratch de
  let rhs = emitRefExpr prog env d e1 ++ ["local.set " ++ sv]
  let (binds, env2) = bindPatRef prog env pat ["local.get " ++ sv]
  (rhs ++ binds, env2)

-- a `let`'s instructions, and the scope after it
emitLetBindingW : Prog ->
  Env ->
  Int ->
  Bool ->
  Pat ->
  CExpr ->
  (List String, Env)
emitLetBindingW prog env d False (PVar x _ bid) e1 =
  let rhs = emitRefExpr prog env d e1
  mintLocalW prog x bid
  let env2 = envBind x bid env
  (rhs ++ ["local.set " ++ localTargetW prog env2 x], env2)
emitLetBindingW prog env d False PWild e1 =
  (emitRefExpr prog env d e1 ++ ["drop"], env)
emitLetBindingW prog env d False pat e1 =
  if rawProgramW prog then
    (
      gapLP prog "scalar-mode: only non-recursive `let x = e` / `let _ = e`",
      env,
    )
  else
    emitDestructureLet prog env d pat e1
emitLetBindingW prog env _ True (PVar x _ bid) (CLam pats body) =
  if rawProgramW prog then
    (
      gapLP prog "scalar-mode: only non-recursive `let x = e` / `let _ = e`",
      env,
    )
  else
    emitSelfRecLocalBind prog env x bid pats body
emitLetBindingW prog env _ _ _ _ = (
  gapLP prog (if rawProgramW prog then
    "scalar-mode: only non-recursive `let x = e` / `let _ = e`"
  else
    "ref-mode: recursive non-function `let` binding (value knot)"),
  env,
)

emitBlockRef : Prog -> Env -> Int -> List CStmt -> WasmValue
emitBlockRef prog env0 d xs0 = go env0 xs0
  where
    go env [CSExpr ex] = emitValueW prog env d ex
    go env ((CSExpr ex) :: rest) =
      let prefix = emitRefExpr prog env d ex ++ ["drop"]
      prependValueW prefix (go env rest)
    go env ((CSLet recF pat ex) :: rest) =
      let (prefix, env2) = emitBlockBindingW prog env d recF pat ex
      prependValueW prefix (go env2 rest)
    go env ((CSAssign x ex) :: rest) =
      let prefix =
        emitRefExpr prog env d ex ++ ["local.set " ++ localTargetW prog env x]
      prependValueW prefix (go env rest)
    go env [] = emitValueW prog env d (CLit LUnit)

emitBlockBindingW : Prog ->
  Env ->
  Int ->
  Bool ->
  Pat ->
  CExpr ->
  (List String, Env)
emitBlockBindingW prog env d _ pat ex = match (pat, ex)
  (PVar x _ bid, CLam pats body) =>
    if rawProgramW prog then
      emitLetBindingW prog env d False pat ex
    else
      emitSelfRecLocalBind prog env x bid pats body
  _ => emitLetBindingW prog env d False pat ex

emitDirectRawCallW : Prog ->
  Env ->
  Int ->
  CExpr ->
  List CExpr ->
  Bool ->
  List String
emitDirectRawCallW prog env d (CVar f _) args tail =
  if progFnMemberW prog f then
    flatMap (a => emitRefExpr prog env d a) args
      ++ [
        callFnW
          prog
          (if tail then CallTailW else CallValueW)
          (userFnW f)
          (listLen args),
      ]
  else
    gapLP
      prog
      ("scalar-mode: application of non-top-level head '"
        ++ f
        ++ "' (closures/HOFs are W4)")
emitDirectRawCallW prog _ _ _ _ _ =
  gapLP
    prog
    "scalar-mode: application of a non-variable head (closures/HOFs are W4)"

-- An application whose value is wanted here.  A known function given exactly its
-- arguments is called; a constructor builds its cell; anything else is a closure value
-- applied to what it is given.
emitAppRef : Prog -> Env -> Int -> CExpr -> List String
emitAppRef prog env d app =
  let (hd, args, mode) = appParts app
  if rawProgramW prog then
    emitDirectRawCallW prog env d hd args False
  else match hd
    CVar f0 _ =>
      let f = canonFn prog f0
      if isRuntimeBoundHead f0 then match fileBoundW app
        Some (_, body, kind) if kind == execBoundKind =>
          emitRefExpr prog env d body
        Some (g, body, mode) =>
          fileBoundEnterW prog env d g mode True
            ++ ["drop"]
            ++ emitRefExpr prog env d body
            ++ [rtCallW prog "mdk_file_bound_exit" 0]
        None => missLP prog "wasm: a file bound requires a grant and a thunk"
      else if isFallthroughSentinel f0 || hasFamilyW prog f0 "fallthrough" then
        ftSentinelInstrs f0
      else if envHas f0 env then
        -- first, since a local name hides a constructor, function or extern of the same
        -- spelling
        emitIndirectApp prog env d hd args CallValueW
      else if isCtor prog f then
        emitCtorApp prog env d f args
      else if f0 == siteSentinelName then
        emitSiteLiteralW prog args
      else if f0 == intNumTestName then
        emitIntNumTestW prog env args
      else if hasFamilyW prog f0 "ref" && runtimeNameW prog f0 == "Ref" then
        emitRefBoxNew prog env d args
      else if isRefSetW prog f0 then
        emitRefBoxSet prog env d args
      else if isFfiExternW prog f then
        emitFfiAppW prog env d hd f args CallValueW
      else match externFamilyW (progEmit prog) (runtimeNameW prog f0)
        Some family =>
          emitExternCallW
            prog
            env
            d
            (appSourceLoc app)
            family
            (runtimeNameW prog f0)
            args
        _ =>
          if progFnMemberW prog f && isExactCall mode then
            let argInstrs = flatMap (a => emitRefExpr prog env d a) args
            argInstrs ++ [callFnW prog CallValueW (userFnW f) (listLen args)]
          else
            emitIndirectApp prog env d hd args CallValueW
    CMethod name ev => emitMethodRef prog env d name ev args mode CallValueW
    CDict name routes => emitDictRef prog env d name routes args mode CallValueW
    _ => emitIndirectApp prog env d hd args CallValueW

-- Whether the dictionary of the method occurrence in the arguments is
-- `Num Int`'s: its header is that instance key's tag.
emitIntNumTestW : Prog -> Env -> List CExpr -> List String
emitIntNumTestW prog env [CMethod _ ev] =
  routeWitnesses prog env [ev.meDispatch]
    ++ [
      "ref.cast (ref $dict)",
      "struct.get $dict 0",
      "i32.const " ++ intToString (dictTag intNumKey),
      "i32.eq",
      "ref.i31",
    ]
emitIntNumTestW prog _ _ =
  missLP prog "wasm: a Num Int test takes one method occurrence"

-- An extern of [family] lowered in line, called at [loc].
emitExternCallW : Prog ->
  Env ->
  Int ->
  Loc ->
  WasmFamily ->
  String ->
  List CExpr ->
  List String
emitExternCallW prog env d loc family name args0 = match (name, args0)
  -- writes are unbuffered, so nothing is left to do but evaluate the operand, a Unit
  ("flushStdout", [operand]) => emitRefExpr prog env d operand
  ("indexErrorAtSite", [site, index]) =>
    indexTrapW prog (locatedOperand prog env d site index)
  ("panicAt", [site, msg]) =>
    locatedOperand prog env d site msg ++ messageTrapW prog EPanic
  ("sliceError", [lo, hi]) => emitSliceErrorW prog env d loc lo hi
  _ => match externCallW prog d loc family name
    Some (ExternCallW operands rest) =>
      let pushed = emitOperandsW prog env d name operands args0
      pushed ++ rest ()
    None => gapLP prog "wasm: unsupported extern '\{name}'"

externCallW : Prog -> Int -> Loc -> WasmFamily -> String -> Option ExternCallW
externCallW prog _ loc WasmStr name = stringExternW prog loc name
externCallW prog d _ WasmArray name = arrayExternW prog d name
externCallW prog d _ WasmByteBlock name = byteBlockExternW prog d name
externCallW prog _ loc _ name = match scalarExternW prog name
  None => hostExternW prog loc name
  call => call

emitOperandsW : Prog ->
  Env ->
  Int ->
  String ->
  List OperandW ->
  List CExpr ->
  List String
emitOperandsW prog env d name = go
  where
    go ((Constant instrs) :: operands) args = instrs ++ go operands args
    go (operand :: operands) (arg :: args) =
      let pushed = emitOperandW prog env d operand arg
      pushed ++ go operands args
    go [] [] = []
    go _ _ = missLP prog "wasm: \{name} is given a wrong number of arguments"

emitOperandW : Prog -> Env -> Int -> OperandW -> CExpr -> List String
emitOperandW prog env d (Converted instrs) arg =
  emitRefExpr prog env d arg ++ instrs
emitOperandW prog env d AsInt arg = emitIntRawW prog env d arg
emitOperandW prog env d AsI32 arg =
  i32OrW [rtCallW prog "mdk_int_i32" 1] (emitRefExpr prog env d arg)
emitOperandW prog env d AsLowI32 arg =
  emitIntRawW prog env d arg ++ ["i32.wrap_i64"]
emitOperandW prog env d AsIndex arg = emitIndexW prog env d arg
emitOperandW prog env d AsFloat arg = emitFloatRawW prog env d arg
emitOperandW prog env d Discarded arg = emitRefExpr prog env d arg ++ ["drop"]
emitOperandW _ _ _ (Constant instrs) _ = instrs

emitSliceErrorW : Prog -> Env -> Int -> Loc -> CExpr -> CExpr -> List String
emitSliceErrorW prog env d loc lo hi =
  let emit = progEmit prog
  let writeInt = [unboxIntW prog, rtCallW prog "mdk_write_err_int" 1]
  trapOperands
      prog
      d
      (emitRefExpr prog env d lo)
      (emitRefExpr prog env d hi)
      (siteLocInstrs emit (sitePackedW emit loc)
        ++ wasmTrapBytes emit "runtime error [\{ESliceOob}]: slice ["
        ++ writeInt
        ++ flatMap (trapWordInstr emit) (textWords (strBytesW "..")))
    ++ [unboxIntW prog]
    ++ ["i64.const 1", "i64.add"]
    ++ [rtCallW prog "mdk_write_err_int" 1]
    ++ trapWordInstr emit (charCode ']')
    ++ wasmTrapBytes emit " out of bounds\n"
    ++ ["unreachable"]

-- A trap-site literal: a file and its range, packed as the runtime reads them.
emitSiteLiteralW : Prog -> List CExpr -> List String
emitSiteLiteralW prog [CLit (LString f), CLit (LInt line), CLit (LInt col), CLit (LInt endLine), CLit (LInt endCol)] =
  emitLitRef
    prog
    (LInt (sitePackedW (progEmit prog) (Loc f line col endLine endCol)))
emitSiteLiteralW prog _ =
  missLP
    prog
    "wasm: a trap-site literal takes a file and four range coordinates"

-- `Ref x`: a fresh one-field mutable `$refbox`.
emitRefBoxNew : Prog -> Env -> Int -> List CExpr -> List String
emitRefBoxNew prog env d [x] =
  emitRefExpr prog env d x ++ ["struct.new $refbox"]
emitRefBoxNew prog _env _d _ =
  missLP prog "wasm Ref: Ref takes exactly one argument"

-- `setRef r v`, whose value is `()`
emitRefBoxSet : Prog -> Env -> Int -> List CExpr -> List String
emitRefBoxSet prog env d [r, v] =
  emitRefExpr prog env d r
    ++ ["ref.cast (ref $refbox)"]
    ++ emitRefExpr prog env d v
    ++ ["struct.set $refbox 0", "i32.const 0", "ref.i31"]
emitRefBoxSet prog _env _d _ =
  missLP prog "wasm Ref: setRef takes exactly two arguments"

-- A constructor applied: its cell where it has all its fields, else its closure applied
-- to those it has.
emitCtorApp : Prog -> Env -> Int -> String -> List CExpr -> List String
emitCtorApp prog env d ctor args =
  if listLen args == ctorArity prog ctor then
    emitCtorConstruct prog env d ctor args
  else
    emitCtorEtaClosure prog ctor
      ++ flatMap (a => emitRefExpr prog env d a) args
      ++ applyW prog CallValueW (listLen args)

-- A closure value applied.  How many arguments it takes is read from the closure, so
-- fewer, as many and more are one call (`applyW`).
emitIndirectApp : Prog ->
  Env ->
  Int ->
  CExpr ->
  List CExpr ->
  CallEndW ->
  List String
emitIndirectApp prog env d hd args end =
  emitRefExpr prog env d hd
    ++ flatMap (a => emitRefExpr prog env d a) args
    ++ (match hd
      CVar x _ => applyLocalW prog env x end (listLen args)
      _ => applyW prog end (listLen args))

-- Apply the value [head] computes to [args], each of which is evaluated before
-- [head]'s instructions run: the head is a method or a constrained function with no
-- value parameter, so its body is what the application enters.
emitLateHeadApp : Prog ->
  Env ->
  Int ->
  List String ->
  List CExpr ->
  CallEndW ->
  List String
emitLateHeadApp prog env d head args end =
  let argsL = scratchLocal prog WN.W7Oargs d
  emitArgsArray prog env d args
    ++ ["local.set " ++ argsL]
    ++ head
    ++ [
      "local.get " ++ argsL,
      "ref.as_non_null",
      applyPackedW prog end (listLen args),
    ]

-- the arguments as an array, for a call of the general apply
emitArgsArray : Prog -> Env -> Int -> List CExpr -> List String
emitArgsArray prog env d args =
  let n = listLen args
  let argInstrs = flatMap (a => emitRefExpr prog env d a) args
  argInstrs ++ ["array.new_fixed $argarr " ++ intToString n]

-- An expression as the function's result.  A call in tail position replaces this frame
-- (`return_call`), so a loop written as one runs in constant stack; anything else
-- leaves its value and returns.
--
-- In a function emitted as a loop, or a member of a dispatch group, the leaves are the
-- loop's: only the forms that have a tail of their own are walked as usual.
export
emitRefTail : Prog -> Env -> CExpr -> List String
emitRefTail prog env e = match (progFnCtx prog).trmc
  WTrmcOn self sarity pslots ctorSet _ loopLbl exitLbl =>
    if isWTrmcWrapper e then
      emitRefTailWrap prog env e
    else
      emitWasmTrmcLeaf prog env self sarity pslots ctorSet loopLbl exitLbl e
  WTrmcOff => match (progFnCtx prog).disp
    WDispOn root loopLbl rootArity members entries =>
      if isWDispWrapper e then
        emitRefTailWrap prog env e
      else
        emitWDispLeaf prog env root loopLbl rootArity members entries e
    WDispOff => emitRefTailWrap prog env e

-- A leaf of a dispatch group's member.  Cells consed onto a call of a member are built
-- and linked, and the member is called; a call of a member alone is just called, the
-- destination untouched; any other value closes the destination.
emitWDispLeaf : Prog ->
  Env ->
  String ->
  String ->
  Int ->
  List String ->
  List String ->
  CExpr ->
  List String
emitWDispLeaf prog env root loopLbl _rootArity members entries (e@(CBinPrim "::" _ _ _ _)) =
  match wDispSpineParts prog (f => contains f members) e
    Some (heads, f, routes, args) =>
      emitWDispSpineCons
        prog
        env
        root
        (wDispEdgeTarget root loopLbl entries f)
        heads
        routes
        args
    None =>
      -- the plan found no member in it, so it is the end of the list
      emitWDispBase prog env root members e
emitWDispLeaf prog env root loopLbl rootArity members entries other =
  match flattenApp other []
    (CVar f0 _, _) if isFallthroughSentinel f0 => ftSentinelInstrs f0
    _ => match dispCallee (canonFn prog) other
      Some (f, routes, args) =>
        -- past the root's wrapper, which would start a new list
        if f == root && dispSaturates rootArity routes args then
          emitWDispEdge prog env loopLbl routes args
        else
          emitWDispTailOrBase prog env root members entries f routes args other
      None => emitWDispBase prog env root members other

-- the call of the member emitted as [target] (`wDispEdgeTarget`)
emitWDispEdge : Prog -> Env -> String -> List Route -> List CExpr -> List String
emitWDispEdge prog env target routes args =
  routeWitnesses prog env routes
    ++ flatMap (a => emitRefExpr prog env 0 a) args
    ++ [callFnW prog CallTailW target (listLen routes + listLen args)]

-- A leaf that calls [f].  An exact call of a member hands it the destination, past an
-- entry's wrapper; any other value closes it.
emitWDispTailOrBase : Prog ->
  Env ->
  String ->
  List String ->
  List String ->
  String ->
  List Route ->
  List CExpr ->
  CExpr ->
  List String
emitWDispTailOrBase prog env root members entries f routes args e =
  match appParts e
    (_, _, mode) =>
      if contains f members && isExactCall mode then
        if contains f entries then
          emitWDispEdge prog env (wDispLoopName f) routes args
        else
          emitAppTail prog env e
      else
        emitWDispBase prog env root members e

-- the tail of each form that has one, and any other expression's value returned
emitRefTailWrap : Prog -> Env -> CExpr -> List String
emitRefTailWrap prog env (CIf c t f) =
  let ci = emitCondW prog env 0 c
  let ti = emitRefTail prog env t
  let fi = emitRefTail prog env f
  ci ++ ["if"] ++ indent ti ++ ["else"] ++ indent fi ++ ["end", "unreachable"]
emitRefTailWrap prog env (CLet recF pat e1 e2) =
  let (prefix, env2) = emitLetBindingW prog env 0 recF pat e1
  prefix ++ emitRefTail prog env2 e2
emitRefTailWrap prog env (node@(CLetGroup binds body)) =
  valueLines
    (refOnlyValueW prog node (() =>
      emitLetGroupWith
        prog
        env
        0
        (env2 b => emitRefTail prog env2 b)
        binds
        body))
emitRefTailWrap prog env (CBlock stmts) = emitBlockTail prog env stmts
emitRefTailWrap prog env (node@(CDecision scrut arms tree)) =
  valueLines
    (refOnlyValueW prog node (() => emitDecisionTail prog env scrut arms tree))
emitRefTailWrap prog env (app@(CApp _ _ _)) = emitAppTail prog env app
-- a fall-through is a jump, and nothing may follow it
emitRefTailWrap prog env (e@(CVar x _)) =
  if not (rawProgramW prog) && isFallthroughSentinel x then
    ftSentinelInstrs x
  else
    emitRefExpr prog env 0 e ++ ["return"]
emitRefTailWrap prog env other = emitRefExpr prog env 0 other ++ ["return"]

-- A leaf of a function emitted as a loop: a cell to link, a call of itself, or the value
-- that ends the list.
emitWasmTrmcLeaf : Prog ->
  Env ->
  SelfRef ->
  Int ->
  List String ->
  List (String, Int) ->
  String ->
  String ->
  CExpr ->
  List String
emitWasmTrmcLeaf prog env self arity pslots ctorSet loopLbl exitLbl e =
  if isCtorTail (c => isCtor prog c) (c => ctorArity prog c) self arity e then
    -- `h :: t` builds the list's cell, a constructor the program calls `Cons` its own;
    -- all the leaves of one function build one type
    emitWasmTrmcCtor
      prog
      env
      pslots
      ctorSet
      (ctorTailIsCons e)
      (ctorTailName e)
      loopLbl
      (ctorTailLeadFields e)
      (consTailArgs e)
  else if isSelfSatApp self arity e then
    emitWasmTrmcTailCall prog env pslots loopLbl e
  else if selfFree self e then
    emitWasmTrmcBase prog env exitLbl e
  else
    [missOr prog "a self-call is left inside the loop that replaces it" "0"]

-- A leaf that conses: the cell with a placeholder for the recursive field, linked as the
-- last cell's tail or as the head, then the self-call's arguments in the parameters and
-- a jump back.  The last cell may be of another constructor (`wTrmcLinkParent`).
emitWasmTrmcCtor : Prog ->
  Env ->
  List String ->
  List (String, Int) ->
  Bool ->
  String ->
  String ->
  List CExpr ->
  List CExpr ->
  List String
emitWasmTrmcCtor prog env pslots ctorSet isBuiltinList ctorName loopLbl leadFields args =
  let cellStruct = trmcCellStruct isBuiltinList ctorName
  let tag =
    ["i32.const " ++ intToString (trmcCellOrdinal isBuiltinList prog ctorName)]
  let leadInstrs = flatMap (a => emitRefExpr prog env 0 a) leadFields
  -- written over before the list is read
  let placeholder = ["i32.const 1", "ref.i31"]
  let buildCell =
    tag
      ++ leadInstrs
      ++ placeholder
      ++ ["struct.new $" ++ typeNameW prog cellStruct]
  let stashNew = buildCell ++ ["local.set " ++ wTrmcTempL 0]
  let cellVal = ["local.get " ++ wTrmcTempL 0, "ref.as_non_null"]
  let linkSet = wTrmcLinkParent prog isBuiltinList ctorSet cellVal
  let linkSeed = [
    "local.get " ++ wTrmcTempL 0,
    "local.set " ++ wTrmcHeadL,
    "i32.const 0",
    "local.set " ++ wTrmcFirstL,
  ]
  let linkInstrs =
    ["local.get " ++ wTrmcFirstL, "if"]
      ++ indent linkSeed
      ++ ["else"]
      ++ indent linkSet
      ++ ["end"]
  let advance =
    ["local.get " ++ wTrmcTempL 0, "local.set " ++ wTrmcDestL]
      ++ wTrmcRecordDctor ctorSet ctorName
  -- All of them before the first parameter is written, since one may read a parameter.
  -- The leading parameters that are dictionaries do not change, and get no argument.
  let argTemps = wTrmcEmitArgsToTemps prog env args 1
  let storeSlots =
    wTrmcStoreSlots (drop (listLen pslots - listLen args) pslots) args 1
  stashNew
    ++ linkInstrs
    ++ advance
    ++ argTemps
    ++ storeSlots
    ++ ["br " ++ loopLbl]

-- a self-call that adds no cell: the arguments in the parameters and a jump back
emitWasmTrmcTailCall : Prog ->
  Env ->
  List String ->
  String ->
  CExpr ->
  List String
emitWasmTrmcTailCall prog env pslots loopLbl e =
  let (_, args) = flattenApp e []
  let argTemps = wTrmcEmitArgsToTemps prog env args 0
  let storeSlots =
    wTrmcStoreSlots (drop (listLen pslots - listLen args) pslots) args 0
  argTemps ++ storeSlots ++ ["br " ++ loopLbl]

-- the value that ends the list: the last cell's tail, or the whole result where there is
-- no cell
emitWasmTrmcBase : Prog -> Env -> String -> CExpr -> List String
emitWasmTrmcBase prog env exitLbl e =
  let valInstrs = emitRefExpr prog env 0 e
  match (progFnCtx prog).trmc
    WTrmcOn _ _ _ ctorSet isBuiltinList _ _ =>
      let storeBranch = wTrmcLinkParent prog isBuiltinList ctorSet valInstrs
      let seedBranch = valInstrs ++ ["local.set " ++ wTrmcHeadL]
      ["local.get " ++ wTrmcFirstL, "if"]
        ++ indent seedBranch
        ++ ["else"]
        ++ indent storeBranch
        ++ ["end", "br " ++ exitLbl]
    WTrmcOff => valInstrs ++ ["return"]

-- each argument into its temporary, the first into number [base]
wTrmcEmitArgsToTemps : Prog -> Env -> List CExpr -> Int -> List String
wTrmcEmitArgsToTemps prog env args base = wTrmcArgsGo prog env args base 0

wTrmcArgsGo : Prog -> Env -> List CExpr -> Int -> Int -> List String
wTrmcArgsGo prog env xs0 base k0 = go xs0 k0
  where
    go [] _ = []
    go (a :: rest) k =
      emitRefExpr prog env 0 a
        ++ ["local.set " ++ wTrmcTempL (base + k)]
        ++ go rest (k + 1)

-- Cells consed onto a call of a member: each is built in order and linked as the last
-- one's tail, then the member is called.
emitWDispSpineCons : Prog ->
  Env ->
  String ->
  String ->
  List CExpr ->
  List Route ->
  List CExpr ->
  List String
emitWDispSpineCons prog env root target heads routes args =
  flatMap (h => emitWDispCell prog env root h) heads
    ++ emitWDispEdge prog env target routes args

-- one of those cells: built, linked, and now the last
emitWDispCell : Prog -> Env -> String -> CExpr -> List String
emitWDispCell prog env root head =
  let cellStruct = "C_Cons"
  -- the list's own cell, whatever the program calls `Cons`
  let tag = ["i32.const " ++ intToString (syntheticCtorOrdinal "Cons")]
  let headInstrs = emitRefExpr prog env 0 head
  let placeholder = ["i32.const 1", "ref.i31"]
  let buildCell =
    tag
      ++ headInstrs
      ++ placeholder
      ++ ["struct.new $" ++ typeNameW prog cellStruct]
  let stashNew = buildCell ++ ["local.set " ++ wTrmcTempL 0]
  let linkSeed = [
    "local.get " ++ wTrmcTempL 0,
    globalW prog "global.set" (wDispHeadL root),
    "i32.const 0",
    globalW prog "global.set" (wDispFirstL root),
  ]
  let linkSet = [
    globalW prog "global.get" (wDispDestL root),
    "ref.cast (ref $" ++ typeNameW prog cellStruct ++ ")",
    "local.get " ++ wTrmcTempL 0,
    "ref.as_non_null",
    "struct.set $" ++ typeNameW prog cellStruct ++ " 2",
  ]
  let linkInstrs =
    [globalW prog "global.get" (wDispFirstL root), "if"]
      ++ indent linkSeed
      ++ ["else"]
      ++ indent linkSet
      ++ ["end"]
  let advance = [
    "local.get " ++ wTrmcTempL 0,
    globalW prog "global.set" (wDispDestL root),
  ]
  stashNew ++ linkInstrs ++ advance

-- the value that ends a dispatch group's list: the last cell's tail, or the whole result
-- where there is no cell
emitWDispBase : Prog -> Env -> String -> List String -> CExpr -> List String
emitWDispBase prog env root members e =
  if dispIsBaseLeaf
    (canonFn prog)
    (progFnMemberW prog)
    (fnParamCountW prog)
    members
    e then
    closeWDispDest prog env root e
  else
    [missOr prog "a group call is left inside the loop that replaces it" "0"]

closeWDispDest : Prog -> Env -> String -> CExpr -> List String
closeWDispDest prog env root e =
  let valInstrs = emitRefExpr prog env 0 e
  let cellStruct = "C_Cons"
  let storeBranch =
    [
        globalW prog "global.get" (wDispDestL root),
        "ref.cast (ref $" ++ typeNameW prog cellStruct ++ ")",
      ]
      ++ valInstrs
      ++ ["struct.set $" ++ typeNameW prog cellStruct ++ " 2"]
  let seedBranch = valInstrs ++ [globalW prog "global.set" (wDispHeadL root)]
  [globalW prog "global.get" (wDispFirstL root), "if"]
    ++ indent seedBranch
    ++ ["else"]
    ++ indent storeBranch
    ++ ["end"]
    ++ [
      globalW prog "global.get" (wDispHeadL root),
      "ref.as_non_null",
      "return",
    ]

-- A tail-position application.  A file bound and a fall-through sentinel are
-- control, not calls, and keep their own lowering.  An application the lowering
-- flagged as the tail call (`isTailCall`) replaces this function's frame
-- (`emitTailCallW`); any other is computed and returned.
emitAppTail : Prog -> Env -> CExpr -> List String
emitAppTail prog env app =
  let (hd, args, _) = appParts app
  if rawProgramW prog then
    if isTailCall app then
      emitDirectRawCallW prog env 0 hd args True
    else
      emitAppRef prog env 0 app ++ ["return"]
  else match hd
    CVar f0 _ =>
      if isRuntimeBoundHead f0 then match fileBoundW app
        Some (_, body, kind) if kind == execBoundKind =>
          emitRefTail prog env body
        Some (g, body, mode) =>
          let pushed =
            emitRefExpr prog env 0 body
              ++ [rtCallW prog "mdk_file_bound_exit" 0, "return"]
          fileBoundEnterW prog env 0 g mode False
            ++ ["if"]
            ++ indent pushed
            ++ ["else"]
            ++ indent (emitRefTail prog env body)
            ++ ["end", "unreachable"]
        None => missLP prog "wasm: a file bound requires a grant and a thunk"
      else if isFallthroughSentinel f0 || hasFamilyW prog f0 "fallthrough" then
        ftSentinelInstrs f0
      else
        emitFlaggedAppW prog env app
    _ => emitFlaggedAppW prog env app

emitFlaggedAppW : Prog -> Env -> CExpr -> List String
emitFlaggedAppW prog env app =
  if isTailCall app then
    emitTailCallW prog env app
  else
    emitAppRef prog env 0 app ++ ["return"]

-- The call `emitAppRef` would make, in place of this function's frame.  A constructor,
-- `Ref`, `setRef` and an extern compute a value and return it.
emitTailCallW : Prog -> Env -> CExpr -> List String
emitTailCallW prog env app =
  let (hd, args, mode) = appParts app
  match hd
    CVar f0 _ =>
      let f = canonFn prog f0
      if envHas f0 env then
        -- first, as in `emitAppRef`

        emitIndirectApp prog env 0 hd args CallTailW
      else if isCtor prog f then
        emitRefExpr prog env 0 app ++ ["return"]
      else if isFfiExternW prog f then
        emitFfiAppW prog env 0 hd f args CallTailW
      else if f0 == siteSentinelName
        || hasFamilyW prog f0 "ref" && runtimeNameW prog f0 == "Ref"
        || isRefSetW prog f0
        || isSome (externFamilyW (progEmit prog) (runtimeNameW prog f0)) then
        emitAppRef prog env 0 app ++ ["return"]
      else if progFnMemberW prog f && isExactCall mode then
        flatMap (a => emitRefExpr prog env 0 a) args
          ++ callOrJumpW prog CallTailW (userFnW f) (listLen args)
      else
        emitIndirectApp prog env 0 hd args CallTailW
    CMethod name ev => emitMethodRef prog env 0 name ev args mode CallTailW
    CDict name routes => emitDictRef prog env 0 name routes args mode CallTailW
    _ => emitIndirectApp prog env 0 hd args CallTailW

emitBlockTail : Prog -> Env -> List CStmt -> List String
emitBlockTail prog env0 ss0 = go env0 ss0
  where
    go env [CSExpr ex] = emitRefTail prog env ex
    go env ((CSExpr ex) :: rest) =
      emitRefExpr prog env 0 ex ++ ["drop"] ++ go env rest
    go env ((CSLet recF pat ex) :: rest) =
      let (prefix, env2) = emitBlockBindingW prog env 0 recF pat ex
      prefix ++ go env2 rest
    go env ((CSAssign x ex) :: rest) =
      emitRefExpr prog env 0 ex
        ++ ["local.set " ++ localTargetW prog env x]
        ++ go env rest
    go env [] = emitRefTail prog env (CLit LUnit)

-- A lambda as a closure: a lifted function that takes the closure and its arguments, and
-- the values of the enclosing names its body reads, in a fixed order.
emitClosure : Prog -> Env -> List Pat -> CExpr -> List String
emitClosure prog env pats body =
  let n = freshLamId (progEmit prog)
  let lamName = "$" ++ WN.wasmName (WN.WGenerated WN.WLambda "" n)
  let boundVars = flatMap patBinders pats
  let captured =
    filterList (c => envHas c env) (dedup (freeVars boundVars body))
  noteFuncRef prog lamName
  addLifted
    prog
    lamName
    (codeShapeW (listLen pats))
    (emitLamDefine prog lamName pats captured (envRestrict captured env) body)
  -- one that captures nothing is a constant
  match captured
    [] => wConstClos prog lamName (listLen pats)
    _ =>
      ["i32.const " ++ intToString (listLen pats)]
        ++ map (c => "local.get $" ++ gname c) captured
        ++ closNewW prog lamName (listLen pats) (listLen captured)

-- The lifted function: the captures out of the closure and the parameters into their
-- locals, then the body.
emitLamDefine : Prog ->
  String ->
  List Pat ->
  List String ->
  Env ->
  CExpr ->
  List String
emitLamDefine outer lamName pats captured capEnv body =
  -- a function of its own: it is in no loop and no dispatch group its place is in
  let prog = progInFn outer
  let arity = listLen pats
  let synthPs = synthWParams arity
  let capPrologue = flatMap (capLoadAt arity) (indexed captured)
  let missLabel = labelName WN.WClause 0
  let (paramTests, paramBinds, bodyEnv) =
    clausePatCodeEnv prog capEnv pats synthPs missLabel
  let patBoundVars = flatMap patBinders pats
  let bodyLocals =
    filterList
      (notIn (captured ++ patBoundVars))
      (dedup (collectExprLocals body))
  let (selfLocal, setup) = selfClosureW arity (not (isEmpty captured))
  let localLines =
    selfLocal
      ++ map (l => localDeclRef l) (captured ++ patBoundVars ++ bodyLocals)
      ++ codeParamLocalsW arity
  let bodyLines = emitRefTail prog bodyEnv body
  -- the tests of a pattern that can miss come before its bindings
  let paramsAndBody =
    if isEmpty paramTests then
      paramBinds ++ bodyLines
    else
      ["block " ++ missLabel]
        ++ indent (paramTests ++ paramBinds ++ bodyLines)
        ++ ["end"]
        ++ wasmNonexhTrap (progEmit prog) 0
  let scratch = scratchLocalDecls prog
  [codeHeadW lamName arity]
    ++ map ("  " ++ _) (localLines ++ scratch)
    ++ indent (setup ++ capPrologue ++ codeParamLoadsW arity ++ paramsAndBody)
    ++ ["  )"]

-- The local functions of a `where` or `let` group, lifted to functions of the module.
-- `backend/wasm_let_groups.mdk` decides what each closure holds:
--   * what the member itself reads, siblings included, and not what another member reads,
--     so a group's text grows with its references;
--   * the members are built one reference cycle at a time, after the cycles they read.  A
--     sibling of the same cycle that has no closure yet is a null in the captures, filled
--     once the cycle's closures exist (`$argarr` is mutable, `$clos` is not);
--   * a member that reads itself takes the closure it was called through;
--   * a cycle that captures nothing but constant closures is constant too: each member is
--     a global (`wConstClos`), and a sibling that reads it loads the global.
--
-- A binding without parameters is a value, evaluated into its local before the closures
-- that may capture it.  One that names a sibling function is refused here;
-- `ir/let_group.mdk` puts such a value in a group inside the function's.

-- a function bound by a `let` statement, as a group of one
emitSelfRecLocalBind : Prog ->
  Env ->
  String ->
  BinderId ->
  List Pat ->
  CExpr ->
  (List String, Env)
emitSelfRecLocalBind prog env x bid pats body =
  let gid = freshLamId (progEmit prog)
  bindLgFunctions prog env gid [CBind x [CClause pats body] noDeclLoc bid]

-- A let-group: its members, then `body` emitted by `emitBody` with every member
-- bound (the let-group contract).
emitLetGroupWith : Prog ->
  Env ->
  Int ->
  (Env -> CExpr -> List String) ->
  List CBind ->
  CExpr ->
  List String
emitLetGroupWith prog env d emitBody binds body =
  let gid = freshLamId (progEmit prog)
  let (valBinds, fnBinds) = partition isValue binds
  let names = omFromNames (map bindName fnBinds) omEmpty
  if anyList (x => omHasKey x names) (flatMap freeVarsOfBind valBinds) then
    gapLP
      prog
      "wasm W9: unsupported let-group — a VALUE binding's right-hand side calls a sibling FUNCTION of the same group; the value must be computed before the group's closures are built (peer of the native emitter's knot-tying restriction)"
  else
    let valInit = emitLgValBinds prog env d valBinds
    let (fnInit, scope) =
      bindLgFunctions prog (envBindGroups valBinds env) gid fnBinds
    valInit ++ fnInit ++ emitBody scope body

-- Lift the functions of group [gid] and bind each one's closure to its local, in
-- the scope returned.
bindLgFunctions : Prog -> Env -> Int -> List CBind -> (List String, Env)
bindLgFunctions prog env gid binds =
  let cycles =
    planLgCycles
      (x => envHas x env)
      (map (b => (b, dedup (freeVarsOfBind b))) binds)
  let bound =
    fold
      (scope (CBind name clauses _ bid) =>
        WD.envBindFunction
          name
          bid
          (symNameW (lgSymbol gid name))
          (clauseArityOf clauses)
          scope)
      env
      binds
  forEachU
    (cycle => forEachU (emitLgLifted prog gid bound) cycle.members)
    cycles
  (flatMap (installLgCycle prog gid) cycles, bound)

-- Build the closures of one cycle, each into its member's local.
installLgCycle : Prog -> Int -> LgCycle -> List String
installLgCycle prog gid cycle =
  if cycle.constant then
    flatMap
      (m => constLgClosure prog gid (bindName m.bind) (lgArity m))
      cycle.members
  else
    flatMap (buildLgClosure prog gid) cycle.members
      ++ flatMap fillLgSlots cycle.members

-- a constant member's closure, read from its global into the member's local
constLgClosure : Prog -> Int -> String -> Int -> List String
constLgClosure prog gid name arity =
  wConstClos prog (lgSymbol gid name) arity ++ ["local.set $" ++ gname name]

-- one member's closure, a null in each slot whose sibling has no closure yet
buildLgClosure : Prog -> Int -> LgMember -> List String
buildLgClosure prog gid m =
  let name = bindName m.bind
  ["i32.const " ++ intToString (lgArity m)]
    ++ map
      (c => if c.late then "ref.null eq" else "local.get $" ++ gname c.name)
      m.captures
    ++ closNewW prog (lgSymbol gid name) (lgArity m) (listLen m.captures)
    ++ ["local.set $" ++ gname name]

-- the null slots of [m]'s closure, filled now that every sibling has one
fillLgSlots : LgMember -> List String
fillLgSlots m =
  flatMap
    ((i, c) =>
      if c.late then
        [
          "local.get $" ++ gname (bindName m.bind),
          "ref.cast (ref $clos)",
          "struct.get $clos $env",
          "i32.const " ++ intToString i,
          "local.get $" ++ gname c.name,
          "array.set $argarr",
        ]
      else
        [])
    (indexed m.captures)

lgSymbol : Int -> String -> String
lgSymbol gid name = "$" ++ WN.wasmName (WN.WGenerated WN.WGroup name gid)

-- the group's values in order, each in scope for the next
emitLgValBinds : Prog -> Env -> Int -> List CBind -> List String
emitLgValBinds prog env0 d xs0 = go env0 xs0
  where
    go _ [] = []
    go env ((CBind name [CClause [] rhs] _ bid) :: rest) =
      emitRefExpr prog env d rhs
        ++ ["local.set $" ++ gname name]
        ++ go (envBind name bid env) rest
    go env (_ :: rest) = go env rest

-- The function of one member: its captures, itself and the constant siblings it reads
-- into their locals, then its parameters and clauses.
emitLgLifted : Prog -> Int -> Env -> LgMember -> Unit
emitLgLifted prog gid groupEnv m =
  let (CBind name clauses bindLoc _) = m.bind
  let lamName = lgSymbol gid name
  noteFuncRef prog lamName
  let arity = lgArity m
  let captured = map (c => c.name) m.captures
  let siblings = (if m.readsSelf then [name] else []) ++ map fst m.constants
  -- by position: a parameter's own name may be a capture's or a sibling's too
  let params = synthWParams arity
  let memberProg =
    prog
      |> progForBinding
        ("lg:" ++ name)
        bindLoc
        (sitePackedW (progEmit prog) bindLoc)
      |> progWithSelfLoop (symNameW lamName) params True
  let capPrologue = flatMap (capLoadAt arity) (indexed captured)
  let selfPrologue =
    if m.readsSelf then
      [
        "local.get \{syntheticLocalName WN.WAbiSelf 0}",
        "local.set $" ++ gname name,
      ]
    else
      []
  let constPrologue =
    flatMap ((x, xArity) => constLgClosure prog gid x xArity) m.constants
  let bodyLines =
    emitClausesW
      memberProg
      (envRestrict (captured ++ siblings) groupEnv)
      params
      clauses
  let boundLocals = dedup (clauseLocals clauses)
  let bodyLocals = filterList (notIn (captured ++ siblings)) boundLocals
  let closed = capPrologue ++ selfPrologue ++ constPrologue
  -- a body that binds the name of a capture or a sibling again overwrites its local,
  -- which every turn of the loop then loads anew
  let rebinds = anyList (x => contains x (captured ++ siblings)) boundLocals
  let (selfLocal, setup) = selfClosureW arity (not (isEmpty captured))
  let localLines =
    selfLocal
      ++ map (n => "(local $" ++ gname n ++ " (ref eq))") siblings
      ++ codeParamLocalsW arity
      ++ map localDeclRef (captured ++ bodyLocals)
      ++ scratchLocalDecls memberProg
  let def =
    [codeHeadW lamName arity]
      ++ map ("  " ++ _) localLines
      ++ indent
        (setup
          ++ codeParamLoadsW arity
          ++ (if rebinds then
            selfLoopBodyW memberProg (closed ++ bodyLines)
          else
            closed ++ selfLoopBodyW memberProg bodyLines))
      ++ ["  )"]
  addLifted prog lamName (codeShapeW arity) def

lgArity : LgMember -> Int
lgArity m = clauseArityOf (lgClauses m.bind)

lgClauses : CBind -> List CClause
lgClauses (CBind _ clauses _ _) = clauses

-- the names the clauses of a let-group binding read and do not bind
freeVarsOfBind : CBind -> List String
freeVarsOfBind b = freeVarsClauses omEmpty (lgClauses b)

-- A constructor with all its fields: a struct of its ordinal and them, or the ordinal
-- alone, as an i31, where it has none.  Ordinals count within a type, and a match only
-- meets values of one.
emitCtorConstruct : Prog -> Env -> Int -> String -> List CExpr -> List String
emitCtorConstruct prog env d ctor args =
  let arity = ctorArity prog ctor
  if arity == 0 then
    ["i32.const " ++ intToString (ctorOrdinal prog ctor), "ref.i31"]
  else
    let tagField = ["i32.const " ++ intToString (ctorOrdinal prog ctor)]
    let argInstrs = flatMap (a => emitRefExpr prog env d a) args
    tagField
      ++ argInstrs
      ++ ["struct.new $" ++ typeNameW prog (ctorStructName ctor)]

-- a tuple, laid out as the one constructor of its type
emitTupleRef : Prog -> Env -> Int -> List CExpr -> List String
emitTupleRef prog env d es =
  let n = listLen es
  let argInstrs = flatMap (a => emitRefExpr prog env d a) es
  ["i32.const 0"]
    ++ argInstrs
    ++ ["struct.new $" ++ typeNameW prog (ctorStructName (tupleCtorName n))]

-- A list: the ordinal and value of each cell in order, the list's own `Nil`, and as many
-- `struct.new`s.  Written so and not by recursion over the tail, which would copy the
-- text once an element.
emitListRef : Prog -> Env -> Int -> List CExpr -> List String
emitListRef prog env d es =
  let prefixes = flatMap (x => ["i32.const 0"] ++ emitRefExpr prog env d x) es
  let nilTerm =
    ["i32.const " ++ intToString (syntheticCtorOrdinal "Nil"), "ref.i31"]
  let closers = replicate (listLen es) "struct.new $C_Cons"
  prefixes ++ nilTerm ++ closers

-- a range as a list, built from its last element
emitRangeListRef : Prog -> Env -> Int -> CExpr -> CExpr -> Bool -> List String
-- As i64s: an Int past 2^30 is boxed, and `hi + 1` at the greatest Int is 2^62, which an
-- i64 holds.
emitRangeListRef prog env d lo hi incl =
  let loI = emitIntRawW prog env d lo
  let hiI = emitIntRawW prog env d hi
  let accL = scratchLocal prog WN.W7Rlacc d
  let iL = scratchLocal prog WN.W7Rli d
  let loL = scratchLocal prog WN.W7Rllo d
  let adj = if incl then ["i64.const 1", "i64.add"] else []
  loI
    ++ hiI
    ++ adj
    ++ ["local.set " ++ iL, "local.set " ++ loL]
    ++ ["i32.const 1", "ref.i31", "local.set " ++ accL]
    ++ [
      "local.get " ++ iL,
      "local.get " ++ loL,
      "i64.sub",
      "i64.const 1",
      "i64.sub",
      "local.set " ++ iL,
    ]
    ++ [
      "block " ++ labelName WN.WLabelRld d,
      "loop " ++ labelName WN.WLabelRll d,
    ]
    ++ [
      "local.get " ++ iL,
      "i64.const 0",
      "i64.lt_s",
      "br_if " ++ labelName WN.WLabelRld d,
    ]
    ++ ["i32.const 0"]
    ++ ["local.get " ++ loL, "local.get " ++ iL, "i64.add", boxIntW prog]
    ++ ["local.get " ++ accL]
    ++ ["struct.new $C_Cons", "local.set " ++ accL]
    ++ ["local.get " ++ iL, "i64.const 1", "i64.sub", "local.set " ++ iL]
    ++ ["br " ++ labelName WN.WLabelRll d, "end", "end"]
    ++ ["local.get " ++ accL]

emitArrayCreateRef : Prog -> Env -> Int -> List CExpr -> List String
emitArrayCreateRef prog env d es =
  let n = listLen es
  if n <= newFixedMax then
    flatMap (a => emitRefExpr prog env d a) es
      ++ ["array.new_fixed $arr " ++ intToString n]
  else
    let arrL = scratchLocal prog WN.W7Raarr d
    let copyPart at part =
      let m = intToString (listLen part)
      [
          "local.get " ++ arrL,
          "ref.as_non_null",
          "i32.const " ++ intToString at,
        ]
        ++ flatMap (a => emitRefExpr prog env (d + 1) a) part
        ++ [
          "array.new_fixed $arr " ++ m,
          "i32.const 0",
          "i32.const " ++ m,
          "array.copy $arr $arr",
        ]
    [
        "i32.const 0",
        "ref.i31",
        "i32.const " ++ intToString n,
        "array.new $arr",
        "local.set " ++ arrL,
      ]
      ++ flatMap
        ((i, part) => copyPart (i * newFixedMax) part)
        (indexed (chunks newFixedMax es))
      ++ ["local.get " ++ arrL, "ref.as_non_null"]

-- the most operands an engine takes for one `array.new_fixed` (the JS API's limit)
newFixedMax : Int
newFixedMax = 10000

-- a range as an array, filled by a loop
emitRangeArrayRef : Prog -> Env -> Int -> CExpr -> CExpr -> Bool -> List String
emitRangeArrayRef prog env d lo hi incl =
  let loI = emitIntRawW prog env d lo
  let hiI = emitIntRawW prog env d hi
  let arrL = scratchLocal prog WN.W7Raarr d
  let iL = scratchLocal prog WN.W7Rai d
  let loL = scratchLocal prog WN.W7Ralo d
  let cntL = scratchLocal prog WN.W7Racnt d
  -- as in `emitRangeListRef`; the index is an i32, which is what `array.set` takes
  let adj = if incl then ["i64.const 1", "i64.add"] else []
  loI
    ++ hiI
    ++ adj
    ++ ["local.set " ++ cntL, "local.set " ++ loL]
    ++ [
      "local.get " ++ cntL,
      "local.get " ++ loL,
      "i64.sub",
      "local.set " ++ cntL,
    ]
    -- an empty range has no elements
    ++ [
      "local.get " ++ cntL,
      "i64.const 0",
      "i64.lt_s",
      "if",
      "i64.const 0",
      "local.set " ++ cntL,
      "end",
    ]
    -- a count past an i32 is the greatest one, whose allocation fails, and not a small one
    ++ [
      "local.get " ++ cntL,
      "i64.const 2147483647",
      "i64.gt_s",
      "if",
      "i64.const 2147483647",
      "local.set " ++ cntL,
      "end",
    ]
    ++ [
      "i32.const 0",
      "ref.i31",
      "local.get " ++ cntL,
      "i32.wrap_i64",
      "array.new $arr",
      "local.set " ++ arrL,
    ]
    ++ ["i32.const 0", "local.set " ++ iL]
    ++ [
      "block " ++ labelName WN.WLabelRad d,
      "loop " ++ labelName WN.WLabelRal d,
    ]
    ++ [
      "local.get " ++ iL,
      "i64.extend_i32_u",
      "local.get " ++ cntL,
      "i64.ge_s",
      "br_if " ++ labelName WN.WLabelRad d,
    ]
    ++ ["local.get " ++ arrL, "ref.as_non_null", "local.get " ++ iL]
    ++ [
      "local.get " ++ loL,
      "local.get " ++ iL,
      "i64.extend_i32_u",
      "i64.add",
      boxIntW prog,
    ]
    ++ ["array.set $arr"]
    ++ ["local.get " ++ iL, "i32.const 1", "i32.add", "local.set " ++ iL]
    ++ ["br " ++ labelName WN.WLabelRal d, "end", "end"]
    ++ ["local.get " ++ arrL, "ref.as_non_null"]

-- a record, whose fields the lowering put in declared order
emitRecordRef : Prog -> Env -> Int -> String -> List CField -> List String
emitRecordRef prog env d name fields =
  let tagField = ["i32.const " ++ intToString (ctorOrdinal prog name)]
  let argInstrs = flatMap (f => emitRefExpr prog env d (cFieldExpr f)) fields
  tagField
    ++ argInstrs
    ++ ["struct.new $" ++ typeNameW prog (ctorStructName name)]

-- A field, by the index the lowering stamped.  The label `value` without an index reads a
-- `Ref`.  The stamp names one constructor of the record's type and the value may be of
-- another: a field they all have is read through the type's root struct
-- (`fieldReadStruct`).
emitFieldAccessRef : Prog ->
  Env ->
  Int ->
  CExpr ->
  String ->
  String ->
  Int ->
  List String
emitFieldAccessRef prog env d ex label recName ord =
  if label == "value" && ord < 0 then
    emitRefExpr prog env d ex
      ++ ["ref.cast (ref $refbox)", "struct.get $refbox 0"]
  else if ord >= 0 then
    let struct = typeNameW prog (fieldReadStruct prog recName ord)
    emitRefExpr prog env d ex
      ++ [
        "ref.cast (ref $\{struct})",
        "struct.get $\{struct} \{intToString (ord + 1)}",
      ]
  else
    missLP
      prog
      ("ref-mode: CFieldAccess on unknown field '"
        ++ label
        ++ "' (no record ctor in the field-order table)")

-- `{ base | f = v }`
emitRecordUpdateRef : Prog ->
  Env ->
  Int ->
  String ->
  CExpr ->
  List CField ->
  List String
emitRecordUpdateRef prog env d recName base fields =
  emitUpdateCopy prog env d recName base fields

-- `Con { base | f = v }`
emitVariantUpdateRef : Prog ->
  Env ->
  Int ->
  String ->
  CExpr ->
  List CField ->
  List String
emitVariantUpdateRef prog env d con base fields =
  emitUpdateCopy prog env d con base fields

-- A copy of the cell [base] with some fields replaced.  The base stays in a scratch local
-- while the new values are computed, so they are emitted a depth further in: an update
-- inside one of them keeps its own base elsewhere.
emitUpdateCopy : Prog ->
  Env ->
  Int ->
  String ->
  CExpr ->
  List CField ->
  List String
emitUpdateCopy prog env d ctor base fields =
  let bL = scratchLocal prog WN.W7Rub d
  let baseI =
    emitRefExpr prog env d base
      ++ [
        "ref.cast (ref $" ++ typeNameW prog (ctorStructName ctor) ++ ")",
        "local.set " ++ bL,
      ]
  let tagField = ["i32.const " ++ intToString (ctorOrdinal prog ctor)]
  baseI
    ++ tagField
    ++ flatMap
      (idx => oneUpdateField prog env d ctor bL fields idx)
      (range 0 (ctorArity prog ctor))
    ++ ["struct.new $" ++ typeNameW prog (ctorStructName ctor)]

oneUpdateField : Prog ->
  Env ->
  Int ->
  String ->
  String ->
  List CField ->
  Int ->
  List String
oneUpdateField prog env d ctor bL fields idx = match findUpdateExpr idx fields
  Some ex => emitRefExpr prog env (d + 1) ex
  None => [
    "local.get " ++ bL,
    "ref.cast (ref $" ++ typeNameW prog (ctorStructName ctor) ++ ")",
    "struct.get $\{typeNameW prog (ctorStructName ctor)} \{intToString (idx + 1)}",
  ]

findUpdateExpr : Int -> List CField -> Option CExpr
findUpdateExpr _ [] = None
findUpdateExpr idx ((CField _ o ex) :: rest) =
  if o == idx then Some ex else findUpdateExpr idx rest

-- ── matches ─────────────────────────────────────────────────────────────────

-- A match being emitted: the instructions that push its scrutinee, its arms, and the
-- block an arm leaves with its value; None in tail position, where an arm returns it.
data MatchW = MatchW {
  prog : Prog,
  env : Env,
  root : List String,
  arms : List CArm,
  exit : Option String,
}

-- A match as a value.  The scrutinee is kept in the scratch local of depth [d], and what
-- the match emits is at [d + 1], so a match inside it has locals and labels of its own.
emitDecisionRef : Prog ->
  Env ->
  Int ->
  CExpr ->
  List CArm ->
  CTree ->
  List String
emitDecisionRef prog env d scrut arms tree =
  let st = emitRefExpr prog env d scrut
  let scrutL = scratchLocal prog WN.WScratch d
  let label = labelName WN.WDecision d
  let shared = orArms ("$or" ++ intToString (d + 1)) arms tree
  let m = MatchW {
    prog = progWithOrBlocks shared prog,
    env = env,
    root = ["local.get " ++ scrutL],
    arms = arms,
    exit = Some label,
  }
  let treeCode = emitTreeW m (d + 1) [m.root] tree
  let body =
    withOrBodies
      ["br " ++ label]
      (a => emitRefExpr prog (orBodyEnv env a) (d + 1) a.oaBody)
      treeCode
      shared
  st
    ++ ["local.set " ++ scrutL]
    ++ ["block " ++ label ++ " (result (ref eq))"]
    ++ indent body
    ++ ["end"]

-- A match in tail position, whose arms are in tail position too: each leaves the
-- function, so there is no block for a value.
emitDecisionTail : Prog -> Env -> CExpr -> List CArm -> CTree -> List String
emitDecisionTail prog env scrut arms tree =
  let st = emitRefExpr prog env 0 scrut
  let scrutL = scratchLocal prog WN.WScratch 0
  let shared = orArms "$ort" arms tree
  let m = MatchW {
    prog = progWithOrBlocks shared prog,
    env = env,
    root = ["local.get " ++ scrutL],
    arms = arms,
    exit = None,
  }
  let treeCode = emitTreeW m 1 [m.root] tree
  st
    ++ ["local.set " ++ scrutL]
    ++ withOrBodies
      ["unreachable"]
      (a => emitRefTail prog (orBodyEnv env a) a.oaBody)
      treeCode
      shared

-- The decision tree over the columns [occs], each the instructions that push it.  No
-- path falls off its end: a leaf leaves the match and a failure traps.
emitTreeW : MatchW -> Int -> List (List String) -> CTree -> List String
emitTreeW m d = go
  where
    go _ (CTFail fs) = wasmFailTrap (progEmit m.prog) fs
    go _ (CTLeaf i) = emitLeafW m d i
    go occs (CTGuard i fail) = emitGuardArmW m d occs i fail
    go occs (CTDrop sub) = go (drop 1 occs) sub
    go occs (CTSwitch branches dft) = emitSwitchW m d occs branches dft

-- a leaf: the arm's pattern matched again to bind its names, then its body
emitLeafW : MatchW -> Int -> Int -> List String
emitLeafW m d i = match leafArm m.prog m.arms i
  Some (pat, _, body, share) =>
    let (binds, env) = bindPatRef m.prog m.env pat m.root
    binds ++ armExitW m env d body share
  None => missLP m.prog "ref-mode: decision arm index out of range"

-- a matched arm's body and the way out, or the branch to the block that holds the body
armExitW : MatchW -> Env -> Int -> CExpr -> Option OrArm -> List String
armExitW _ _ _ _ (Some shared) = orBlockExit shared
armExitW m env d body None = match m.exit
  Some label => emitRefExpr m.prog env d body ++ ["br " ++ label]
  None => emitRefTail m.prog env body

-- A guarded arm, in a block that a failed guard leaves for the [fail] subtree.  The
-- pattern is tested here and not only bound, because the tree treats a range as a
-- wildcard.  The guards are emitted at [d], above the locals [fail] reads.
emitGuardArmW : MatchW ->
  Int ->
  List (List String) ->
  Int ->
  CTree ->
  List String
emitGuardArmW m d occs i fail = match leafArm m.prog m.arms i
  Some (pat, guards, body, share) =>
    let family = match m.exit
      Some _ => WN.WGuardValue
      None => WN.WGuardTail
    let label = labelName family d
    let (tests, binds, patEnv) = patTestBind m.prog pat m.root label m.env
    let (guardCode, env) = emitGuardChainRef m.prog patEnv d label guards
    let armCode =
      ["block " ++ label]
        ++ indent (tests ++ binds ++ guardCode ++ armExitW m env d body share)
        ++ ["end"]
    armCode ++ emitTreeW m d occs fail
  None => missLP m.prog "ref-mode: guarded arm index out of range"

-- An arm's guards, each leaving [label] where it fails, and the scope they end with: the
-- names a `p <- e` binds are seen by the guards after it and by the body.
--
-- `patTestBind` reads what it matches once a test and once a name, so the value of a
-- `p <- e` goes to a local first.  One local serves the whole function: it is read at
-- once, after any guard inside [e] is done with it.
emitGuardChainRef : Prog ->
  Env ->
  Int ->
  String ->
  List CGuard ->
  (List String, Env)
emitGuardChainRef prog env0 d label = go env0
  where
    go env [] = ([], env)
    go env ((CGBool g) :: rest) =
      let check = emitCondW prog env d g ++ ["i32.eqz", "br_if " ++ label]
      let (more, env2) = go env rest
      (check ++ more, env2)
    go env ((CGBind p ex) :: rest) =
      let sv = scratchLocal prog WN.WGuard 0
      let rhs = emitRefExpr prog env d ex ++ ["local.set " ++ sv]
      let (tests, binds, env2) =
        patTestBind prog p ["local.get " ++ sv] label env
      let (more, env3) = go env2 rest
      (rhs ++ tests ++ binds ++ more, env3)

-- a switch on the first column, whose heads are all of one kind
emitSwitchW : MatchW ->
  Int ->
  List (List String) ->
  List CTBranch ->
  CTree ->
  List String
emitSwitchW m d [] _ dft = emitTreeW m d [] dft
emitSwitchW m d (_ :: rest) [] dft = emitTreeW m d rest dft
emitSwitchW m d (foc :: rest) (branches@((CTBranch (HLit _) _) :: _)) dft =
  emitLitSwitchW m d foc rest branches dft
emitSwitchW m d (_ :: rest) ((CTBranch HUnit sub) :: _) _ =
  emitTreeW m d rest sub
emitSwitchW m d (foc :: rest) (branches@((CTBranch h _) :: _)) dft =
  match conHeadInfo h
    Some _ => emitConSwitchW m d foc rest branches dft
    None =>
      gapLP
        m.prog
        "ref-mode: unsupported switch head (constructor / int-literal / unit only)"

-- A switch on a constructor: a block for each ordinal that has a branch, and a jump
-- table over all of them that sends the others to the default.  For branches at the
-- ordinals i < … < j:
--
--   block $swd
--     block $sw_i … block $sw_j
--       <ordinal>  br_table <a label for each ordinal> $swd
--     end           ;; $sw_j: ordinal j
--     <branch j>
--     …
--     end           ;; $sw_i: ordinal i
--     <branch i>
--   end             ;; $swd
--   <default>
--
-- Up to `ctorTestMax` branches are a test each instead of a table, where the last of a
-- type's constructors needs none; the branch of its only constructor needs no default.
emitConSwitchW : MatchW ->
  Int ->
  List String ->
  List (List String) ->
  List CTBranch ->
  CTree ->
  List String
emitConSwitchW m d foc rest branches dft =
  let ty = switchTypeName m.prog branches
  let nOrd = typeCtorCount m.prog ty
  let sv = scratchLocal m.prog WN.WScratch d
  let svRead = ["local.get " ++ sv]
  let slots = conSwitchSlots (branchOrdMapW m.prog branches) nOrd
  let slotBody (_, CTBranch h sub) =
    emitTreeW m (d + 1) (switchFieldOccs m.prog svRead h ++ rest) sub
  let family = match m.exit
    Some _ => WN.WSwitch
    None => WN.WSwitchTail
  let tower = match conSwitchOpen m.prog family svRead ty d nOrd slots
    None => flatMap slotBody slots
    Some open =>
      open
        ++ conSwitchBodies (map slotBody slots)
        ++ emitTreeW m (d + 1) rest dft
  foc ++ ["local.set " ++ sv] ++ tower

-- A switch on a literal: a chain of tests.  The `if` answers nothing, since its arms
-- leave the match; the `unreachable` after it says so to the validator, which takes the
-- end of an `if` without a result as reached.
--
-- [depth] is the chain's own indentation: a test's text is padded once, and not again
-- for each test above it (`indentBy`).
emitLitSwitchW : MatchW ->
  Int ->
  List String ->
  List (List String) ->
  List CTBranch ->
  CTree ->
  List String
emitLitSwitchW m d foc rest branches0 dft = go branches0 0
  where
    go [] depth = indentBy depth (emitTreeW m d rest dft)
    go ((CTBranch (HLit lit) sub) :: more) depth =
      indentBy depth (litTestW m.prog foc lit ++ ["if"])
        ++ indentBy (depth + 1) (emitTreeW m d rest sub)
        ++ indentBy depth ["else"]
        ++ go more (depth + 1)
        ++ indentBy depth ["end", "unreachable"]
    go _ _ = gapLP m.prog "ref-mode: unexpected literal switch head"

-- whether the value [foc] pushes is the literal, as an i32
litTestW : Prog -> List String -> Lit -> List String
litTestW prog foc (LInt k) =
  -- as i64: an Int past 2^30 is boxed, and is no i32 constant
  foc ++ [unboxIntW prog, "i64.const " ++ intToString k, "i64.eq"]
litTestW _ foc (LChar c) =
  foc
    ++ [
      "ref.cast (ref i31)",
      "i31.get_u",
      "i32.const "
        ++ intToString (charCode (arrayGetUnsafe 0 (stringToChars c))),
      "i32.eq",
    ]
litTestW prog foc (LString s) =
  foc
    ++ ["ref.cast (ref $str)"]
    ++ emitLitRef prog (LString s)
    ++ [rtCallW prog "mdk_str_eq" 2]
litTestW _ foc (LFloat f) = foc ++ floatLitOperands f ++ ["f64.eq"]
litTestW prog _ _ = gapLP prog "ref-mode: unexpected literal switch head"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "WasmRepr" true) (mem "WasmValue" true) (mem "physicalType" false) (mem "valueLines" false) (mem "valueRepr" false))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "JsImport" true) (mem "envBindUnstamped" false) (mem "envEmpty" false) (mem "envHas" false) (mem "envRestrict" false) (mem "exprHasFallthrough" false) (mem "isCmpOp" false) (mem "paramEnvOver" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" true) (mem "clauseArityOf" false) (mem "consTailArgs" false) (mem "ctorTailIsCons" false) (mem "ctorTailLeadFields" false) (mem "ctorTailName" false) (mem "dispCallee" false) (mem "dispIsBaseLeaf" false) (mem "dispSaturates" false) (mem "flattenApp" false) (mem "freeVars" false) (mem "freeVarsClauses" false) (mem "isCtorTail" false) (mem "isSelfSatApp" false) (mem "selfFree" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "patBinders" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "isValue" false))))
(DUse false (UseGroup ("backend" "wasm_let_groups") ((mem "LgCycle" true) (mem "LgMember" true) (mem "planLgCycles" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "Route" true) (mem "isTaggedFixedHead" false) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CHead" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "CallMode" true) (mem "MethodEvidence" true) (mem "instanceWord" false) (mem "intNumKey" false) (mem "intNumTestName" false) (mem "isRuntimeBoundHead" false) (mem "siteSentinelName" false))))
(DUse false (UseGroup ("list") ((mem "chunks" false) (mem "drop" false) (mem "indexed" false) (mem "partition" false) (mem "range" false) (mem "replicate" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmFamily" true))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "isUnprovidedOn" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "listLen" false) (mem "startsWith" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "callModeFor" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "dictTag" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" true) (mem "MethodSlot" true) (mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "appSourceLoc" false) (mem "forEachU" false) (mem "isExactCall" false) (mem "isFallthroughSentinel" false) (mem "isTailCall" false) (mem "labelFallthrough" false) (mem "siteLiteralLoc" false))))
(DUse false (UseGroup ("backend" "wasm_text_coverage") ((mem "isCheckedCall" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "textWords" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "indent" false) (mem "indentBy" false) (mem "labelName" false) (mem "symNameW" false) (mem "syntheticLocalName" false) (mem "userFnW" false) (mem "userGlobalW" false) (mem "wrapperW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "implEntrySymW" false) (mem "staticEntryDictRoutesW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "allPlainParams" false) (mem "capLoadAt" false) (mem "codeHeadW" false) (mem "codeParamLoadsW" false) (mem "codeParamLocalsW" false) (mem "codeShapeW" false) (mem "selfClosureW" false) (mem "synthParams" false) (mem "synthWParams" false) (mem "syntheticEnv" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "freshLamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_or_arms") ((mem "OrArm" true) (mem "orArms" false) (mem "orBlockExit" false) (mem "orBodyEnv" false) (mem "withOrBodies" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "SelfLoopW" true) (mem "WDispCtx" true) (mem "WTrmcCtx" true) (mem "WasmProgramIndex" true) (mem "canonFn" false) (mem "cexprIsFloat" false) (mem "definedArityW" false) (mem "fnParamCountW" false) (mem "implForWSite" false) (mem "leafArm" false) (mem "methodValueArityW" false) (mem "progBinding" false) (mem "progEmit" false) (mem "progFnCtx" false) (mem "progFnMemberW" false) (mem "progForBinding" false) (mem "progInFn" false) (mem "progIndex" false) (mem "progValMemberW" false) (mem "progWithOrBlocks" false) (mem "progWithSelfLoop" false) (mem "rawProgramW" false) (mem "stampedAppW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "ctag" false) (mem "gapLP" false) (mem "missLP" false) (mem "missOr" false) (mem "unprovidedExternW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false) (mem "noteFuncRef" false) (mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "applyLocalW" false) (mem "applyPackedW" false) (mem "applyW" false) (mem "boxIntW" false) (mem "callFnW" false) (mem "callOrJumpW" false) (mem "endValueW" false) (mem "rtCallW" false) (mem "selfLoopBodyW" false) (mem "unboxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "constantLinesW" false) (mem "hoistConstW" false) (mem "staticOpOk" false) (mem "wConstClos" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lifted") ((mem "addLifted" false) (mem "addLiftedNamed" false) (mem "closNewW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "conHeadInfo" false) (mem "ctorArity" false) (mem "ctorOrdinal" false) (mem "ctorStructName" false) (mem "fieldReadStruct" false) (mem "isCtor" false) (mem "switchTypeName" false) (mem "syntheticCtorOrdinal" false) (mem "tupleCtorName" false) (mem "typeCtorCount" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "cFieldExpr" false) (mem "clauseLocals" false) (mem "collectExprLocals" false) (mem "divrLocal" false) (mem "fileBoundW" false) (mem "localDeclRef" false) (mem "localTargetW" false) (mem "maxIndexAt" false) (mem "mintLocalW" false) (mem "notIn" false) (mem "projLocalName" false) (mem "scratchLocal" false) (mem "scratchLocalDecls" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "emitLitI32" false) (mem "emitLitRef" false) (mem "floatLitOperands" false) (mem "strBytesW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "emitDivZeroGuard" false) (mem "siteLocInstrs" false) (mem "sitePackedW" false) (mem "trapOperands" false) (mem "trapWordInstr" false) (mem "wasmFailTrap" false) (mem "wasmNonexhTrap" false) (mem "wasmTrapBytes" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prim") ((mem "binBranchW" false) (mem "binOpReprW" false) (mem "fixedWidthWrapW" false) (mem "i32OrW" false) (mem "intChkCall" false) (mem "intChkNegCall" false) (mem "intOpCanOverflow" false) (mem "normInt64" false) (mem "safeDivisorW" false) (mem "unboxI64W" false) (mem "unboxU64W" false) (mem "unboxedW" false) (mem "valueArithName" false) (mem "valueRelName" false) (mem "wasmBinOp32" false) (mem "wasmBinOp64" false) (mem "wasmFloatArith" false) (mem "wasmFloatCmp" false) (mem "wasmU64Op" false))))
(DUse false (UseGroup ("backend" "wasm_emit_dicts") ((mem "callSlotW" false) (mem "isDictRouteW" false) (mem "missesArity" false) (mem "routeWitnesses" false) (mem "slotArityW" false) (mem "slotFieldW" false) (mem "slotIndexW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_switch") ((mem "branchOrdMapW" false) (mem "conSwitchBodies" false) (mem "conSwitchOpen" false) (mem "conSwitchSlots" false) (mem "switchFieldOccs" false))))
(DUse false (UseGroup ("backend" "wasm_emit_pattern") ((mem "bindParamAliases" false) (mem "bindPatRef" false) (mem "clausePatCodeEnv" false) (mem "envBind" false) (mem "patTestBind" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_call") ((mem "ExternCallW" true) (mem "OperandW" true) (mem "unitW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_strings") ((mem "stringExternW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_scalars") ((mem "scalarExternW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_host") ((mem "hostExternW" false) (mem "indexTrapW" false) (mem "messageTrapW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_arrays") ((mem "arrayExternW" false) (mem "byteBlockExternW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_externs") ((mem "emitFfiEtaW" false) (mem "externDisplayW" false) (mem "externFamilyW" false) (mem "hasFamilyW" false) (mem "isFfiExternW" false) (mem "isRefSetW" false) (mem "isWasmEtaExtern" false) (mem "jsImportForW" false) (mem "jsffiWrapperW" false) (mem "runtimeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_tmc") ((mem "emitFtSentinel" false) (mem "ftSentinelInstrs" false) (mem "isWDispWrapper" false) (mem "isWTrmcWrapper" false) (mem "trmcCellOrdinal" false) (mem "trmcCellStruct" false) (mem "wDispDestL" false) (mem "wDispEdgeTarget" false) (mem "wDispFirstL" false) (mem "wDispHeadL" false) (mem "wDispLoopName" false) (mem "wDispSpineParts" false) (mem "wTrmcDestL" false) (mem "wTrmcFirstL" false) (mem "wTrmcHeadL" false) (mem "wTrmcLinkParent" false) (mem "wTrmcRecordDctor" false) (mem "wTrmcStoreSlots" false) (mem "wTrmcTempL" false))))
(DTypeSig false "emitFfiAppW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitFfiAppW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "hd") (PVar "name") (PVar "args") (PVar "end")) (EMatch (EApp (EApp (EVar "jsImportForW") (EVar "prog")) (EVar "name")) (arm (PCon "Err" (PVar "gap")) () (EVar "gap")) (arm (PCon "Ok" (PVar "imp")) () (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EFieldAccess (EVar "imp") "params"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args")) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (EApp (EApp (EVar "jsffiWrapperW") (EVar "prog")) (EVar "imp"))) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "end"))))))
(DTypeSig false "emitStaticRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitStaticRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "x")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "inStatic")) (EVar "True"))) (DoLet false false (PVar "ins") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "inStatic")) (EVar "False"))) (DoExpr (EIf (EApp (EApp (EVar "all") (EVar "staticOpOk")) (EVar "ins")) (EApp (EApp (EApp (EVar "hoistConstW") (EVar "prog")) (ELit (LString "eq"))) (EApp (EVar "constantLinesW") (EVar "ins"))) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "i")) (EApp (EApp (EVar "startsWith") (ELit (LString "array.new_fixed $u8arr"))) (EVar "i")))) (EVar "ins")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EVar "ins"))))))
(DTypeSig false "execBoundKind" (TyCon "Int"))
(DFunDef false "execBoundKind" () (ELit (LInt 2)))
(DTypeSig false "fileBoundEnterW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "fileBoundEnterW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "g") (PVar "mode") (PVar "keep")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "g")) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mode")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "$core.display") (EIf (EVar "keep") (ELit (LString "1")) (ELit (LString "0"))))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_file_bound_enter"))) (ELit (LInt 2))))))
(DTypeSig true "programReprW" (TyFun (TyCon "Prog") (TyCon "WasmRepr")))
(DFunDef false "programReprW" ((PVar "prog")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EVar "WInt63") (EVar "WBoxEq")))
(DTypeSig false "programValueW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "WasmValue"))))
(DFunDef false "programValueW" ((PVar "prog") (PVar "lines")) (EApp (EApp (EVar "WasmValue") (EApp (EVar "programReprW") (EVar "prog"))) (EVar "lines")))
(DTypeSig false "prependValueW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "WasmValue") (TyCon "WasmValue"))))
(DFunDef false "prependValueW" ((PVar "prefix") (PCon "WasmValue" (PVar "repr") (PVar "lines"))) (EApp (EApp (EVar "WasmValue") (EVar "repr")) (EBinOp "++" (EVar "prefix") (EVar "lines"))))
(DTypeSig false "emitCondW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitCondW" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CLit" (PCon "LBool" (PVar "b")))) (EListLit (EIf (EVar "b") (ELit (LString "i32.const 1")) (ELit (LString "i32.const 0"))))) (clause ((PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "compareI32W") (EVar "prog")) (EVar "env")) (EVar "d")) (ERecordCreate "BinopW" ((fa "op" (EVar "op")) (fa "l" (EVar "l")) (fa "r" (EVar "r")) (fa "tag" (EVar "tag")) (fa "loc" (EVar "loc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "go") (EVar "env")) (EVar "c")) (EListLit (ELit (LString "if (result i32)")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (EListLit (ELit (LString "end"))))) (clause ((PVar "env") (PVar "e")) (EApp (EApp (EVar "i32OrW") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")))))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env0")) (EVar "d")) (EVar "e0")) (EListLit (ELit (LString "i64.const 0")) (ELit (LString "i64.ne")))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "e0")))))
(DTypeSig false "emitIntRawW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitIntRawW" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CLit" (PCon "LInt" (PVar "n")))) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))))) (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "c")) (EListLit (ELit (LString "if (result i64)")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (EListLit (ELit (LString "end"))))) (clause ((PVar "env") (PVar "e")) (EApp (EApp (EApp (EVar "unboxedW") (ELam ((PTuple (PVar "box") (PVar "before"))) (EIf (EApp (EApp (EVar "isCheckedCall") (ELit (LString "mdk_box_int"))) (EVar "box")) (EApp (EVar "Some") (EListLit)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "box") (ELit (LString "ref.i31"))) (EBinOp "==" (EVar "before") (ELit (LString "array.len")))) (EApp (EVar "Some") (EListLit (ELit (LString "i64.extend_i32_u")))) (EVar "None"))))) (EListLit (EApp (EVar "unboxIntW") (EVar "prog")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")))))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env0")) (EVar "d")) (EVar "e0")) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "e0")))))
(DTypeSig false "emitIndexW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitIndexW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "e")) (EApp (EApp (EVar "i32OrW") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_s")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e"))))
(DTypeSig false "emitFloatRawW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitFloatRawW" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "c")) (EListLit (ELit (LString "if (result f64)")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (EListLit (ELit (LString "end"))))) (clause ((PVar "env") (PVar "e")) (EApp (EApp (EApp (EVar "unboxedW") (ELam ((PTuple (PVar "box") PWild)) (EIf (EBinOp "==" (EVar "box") (ELit (LString "struct.new $float"))) (EApp (EVar "Some") (EListLit)) (EVar "None")))) (EListLit (ELit (LString "ref.cast (ref $float)")) (ELit (LString "struct.get $float 0")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "e0"))))
(DTypeSig true "emitClausesW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitClausesW" ((PVar "prog") (PVar "base") (PVar "params") (PList (PCon "CClause" (PVar "pats") (PVar "body")))) (EIf (EBinOp "&&" (EApp (EVar "allPlainParams") (EVar "pats")) (EApp (EVar "not") (EApp (EVar "exprHasFallthrough") (EVar "body")))) (EBlock (DoLet false false (PVar "aliases") (EApp (EApp (EApp (EVar "bindParamAliases") (EVar "prog")) (EVar "pats")) (EVar "params"))) (DoExpr (EBinOp "++" (EVar "aliases") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EApp (EApp (EVar "paramEnvOver") (EVar "pats")) (EVar "base"))) (EVar "body"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "emitClausesW" ((PVar "prog") (PVar "base") (PVar "params") (PVar "clauses")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EApp (EApp (EVar "wasmNonexhTrap") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "site"))) (clause ((PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "label") (EApp (EApp (EVar "labelName") (EVar "WN.WClause")) (EVar "i"))) (DoLet false false (PTuple (PVar "tests") (PVar "binds") (PVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "clausePatCodeEnv") (EVar "prog")) (EVar "base")) (EVar "pats")) (EVar "params")) (EVar "label"))) (DoLet false false (PVar "labelled") (EApp (EApp (EVar "labelFallthrough") (EVar "body")) (EVar "label"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "label"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EVar "tests") (EVar "binds")) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "labelled"))))) (EListLit (ELit (LString "end")))) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (EVar "clauses")) (ELit (LInt 0)))))
(DTypeSig false "emitMethodRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "emitMethodRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "ev") (PVar "args") (PVar "mode") (PVar "end")) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" PWild PWild PWild PWild) ((GBool (EApp (EVar "missesArity") (EVar "mode")))) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodValueRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev"))) (DoExpr (EIf (EBinOp "<=" (EApp (EApp (EVar "methodValueArityW") (EVar "prog")) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLateHeadApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "head")) (EVar "args")) (EVar "end")) (EBinOp "++" (EBinOp "++" (EVar "head") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "end")) (EApp (EVar "listLen") (EVar "args")))))))) (arm (PCon "RKey" PWild PWild PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodRKeyCallRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "args")) (EVar "end"))) (arm (PCon "RDict" (PVar "dict")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRoutedRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "dict")) (EVar "args")) (EVar "end"))) (arm (PCon "RDictFwd" (PVar "dict")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRoutedRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "dict")) (EVar "args")) (EVar "end"))) (arm (PAs "route" (PCon "RProj" (PVar "r") (PVar "path"))) () (EBlock (DoLet false false (PVar "dict") (EApp (EApp (EVar "projLocalName") (EVar "r")) (EVar "path"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EListLit (EVar "route"))) (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "dict"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRoutedRef") (EVar "prog")) (EApp (EApp (EVar "envBindUnstamped") (EVar "dict")) (EVar "env"))) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "dict")) (EVar "args")) (EVar "end")))))) (arm (PCon "RNone") () (EBinOp "++" (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: RNone arg-tag dispatch for '")) (EVar "name")) (ELit (LString "' is out of slice")))) (EApp (EVar "endValueW") (EVar "end")))) (arm (PCon "RScalar" PWild) () (EBinOp "++" (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: RScalar route for method '")) (EVar "name")) (ELit (LString "' is out of slice")))) (EApp (EVar "endValueW") (EVar "end"))))))
(DTypeSig false "emitMethodRKeyCallRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitMethodRKeyCallRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "ev") (PVar "args") (PVar "end")) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "implForWSite") (EVar "prog")) (EVar "name")) (EFieldAccess (EVar "ev") "meIface")) (EVar "tag")) (EFieldAccess (EVar "ev") "meArity")) (arm (PCon "Some" (PVar "entry")) () (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "staticEntryDictRoutesW") (EVar "entry")) (EVar "ev"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EVar "kept"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "words") (EVar "argInstrs")) (EApp (EApp (EApp (EApp (EVar "callOrJumpW") (EVar "prog")) (EVar "end")) (EApp (EApp (EVar "implEntrySymW") (EVar "name")) (EVar "entry"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "kept")) (EApp (EVar "listLen") (EVar "args")))))))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "wasm layer-15: no impl of method '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' for instance '"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "'")))) (EApp (EVar "endValueW") (EVar "end"))))))))
(DTypeSig false "emitDictRoutedRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "emitDictRoutedRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "ev") (PVar "dict") (PVar "args") (PVar "end")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "methodTables")) (EFieldAccess (EVar "ev") "meIface"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "slotIndexW") (EVar "name")) (ELit (LInt 0))) (EVar "slots")) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: method '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is not a slot of interface '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "ev") "meIface"))) (ELit (LString "'")))) (EApp (EVar "endValueW") (EVar "end")))) (arm (PCon "Some" (PTuple (PVar "i") (PVar "slot"))) () (EIf (EApp (EApp (EVar "envHas") (EVar "dict")) (EVar "env")) (EBlock (DoLet false false (PVar "operands") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "dict")))) (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EFieldAccess (EVar "ev") "meContext"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EFieldAccess (EVar "slot") "valueArity")) (EBinOp "++" (EBinOp "++" (EVar "operands") (EApp (EApp (EApp (EApp (EVar "slotFieldW") (EVar "dict")) (ELit (LInt 2))) (ELit (LString "$slotarr"))) (EVar "i"))) (EApp (EApp (EApp (EVar "callSlotW") (EVar "prog")) (EApp (EVar "slotArityW") (EVar "slot"))) (EVar "end"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "slotFieldW") (EVar "dict")) (ELit (LInt 3))) (ELit (LString "$dictarr"))) (EVar "i")) (EVar "operands")) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "end")) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EFieldAccess (EVar "ev") "meContext"))) (EApp (EVar "listLen") (EVar "args")))))))) (EBinOp "++" (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: dict param '")) (EApp (EVar "$core.display") (EVar "dict"))) (ELit (LString "' not in scope")))) (EApp (EVar "endValueW") (EVar "end")))))))))
(DTypeSig false "emitDictRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "emitDictRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "routes") (PVar "args") (PVar "mode") (PVar "end")) (EIf (EApp (EApp (EVar "envHas") (EVar "name")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLocalDictRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes")) (EVar "args")) (EVar "end")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "name"))) (EBinOp "++" (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: CDict over unknown function '")) (EVar "name")) (ELit (LString "'")))) (EApp (EVar "endValueW") (EVar "end"))) (EIf (EApp (EVar "isExactCall") (EVar "mode")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "words") (EVar "argInstrs")) (EApp (EApp (EApp (EApp (EVar "callOrJumpW") (EVar "prog")) (EVar "end")) (EApp (EVar "userFnW") (EVar "name"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "listLen") (EVar "args"))))))) (EIf (EBinOp "<=" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EApp (EApp (EApp (EVar "emitDictValueRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLateHeadApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "head")) (EVar "args")) (EVar "end")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes"))) (EVar "args")) (EVar "end")))))))
(DTypeSig false "emitLocalDictRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitLocalDictRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "routes") (PVar "args") (PVar "end")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitVarRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "words")) (EVar "argInstrs")) (EApp (EApp (EApp (EApp (EApp (EVar "applyLocalW") (EVar "prog")) (EVar "env")) (EVar "name")) (EVar "end")) (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "listLen") (EVar "args"))))))))
(DTypeSig false "emitMethodValueRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitMethodValueRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "node") (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (DoLet false false (PVar "arity") (EApp (EApp (EVar "methodValueArityW") (EVar "prog")) (EVar "node"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (EApp (EVar "isDictRouteW") (EFieldAccess (EVar "ev") "meDispatch"))) (EBlock (DoLet false false (PVar "mode") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EVar "node"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EListLit)) (EVar "mode")) (EVar "CallValueW")))) (EApp (EApp (EApp (EApp (EVar "etaClosureW") (EVar "prog")) (EVar "env")) (EVar "node")) (EVar "arity"))))))
(DTypeSig false "emitDictValueRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitDictValueRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "routes")) (EBlock (DoLet false false (PVar "node") (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes"))) (DoExpr (EIf (EApp (EApp (EVar "envHas") (EVar "name")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLocalDictRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes")) (EListLit)) (EVar "CallValueW")) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "name")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EVar "node")))) (DoExpr (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes")) (EListLit)) (EVar "CallExact")) (EVar "CallValueW")) (EApp (EApp (EApp (EApp (EVar "etaClosureW") (EVar "prog")) (EVar "env")) (EVar "node")) (EVar "arity"))))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm E23: CDict value over unknown function '")) (EVar "name")) (ELit (LString "'")))))))))
(DTypeSig false "etaClosureW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "etaClosureW" ((PVar "prog") (PVar "env") (PVar "head") (PVar "arity")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (ELit (LString "$hov")) (EApp (EVar "intToString") (EVar "i"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "arity")))) (DoLet false false (PVar "params") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "PVar") (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))) (EVar "names"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EVar "stampedAppW") (EVar "prog")) (EVar "head")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EApp (EApp (EVar "CVar") (EVar "n")) (EVar "AGlobal")))) (EVar "names")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosure") (EVar "prog")) (EVar "env")) (EVar "params")) (EVar "body")))))
(DTypeSig true "emitRefExpr" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitRefExpr" ((PVar "prog") (PVar "env") (PVar "d") (PVar "expr")) (EApp (EVar "valueLines") (EApp (EApp (EApp (EApp (EVar "emitValueW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "expr"))))
(DTypeSig false "refOnlyValueW" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "WasmValue")))))
(DFunDef false "refOnlyValueW" ((PVar "prog") (PVar "expr") (PVar "body")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (ELit (LString "scalar-mode: unsupported Core IR node ")) (EApp (EVar "ctag") (EVar "expr"))))) (EApp (EApp (EVar "WasmValue") (EVar "WBoxEq")) (EApp (EVar "body") (ELit LUnit)))))
(DTypeSig true "emitValueW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "WasmValue"))))))
(DFunDef false "emitValueW" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "app0")) (ELetGroup ((lgb "go" (clause ((PVar "_env") (PCon "CLit" (PVar "l"))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EVar "emitLitI32") (EVar "prog")) (EVar "l")) (EApp (EApp (EVar "WasmValue") (EVar "WBoxEq")) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EVar "l"))))) (clause ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EApp (EApp (EVar "emitVarRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")))) (clause ((PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EBlock (DoLet false false (PVar "b") (ERecordCreate "BinopW" ((fa "op" (EVar "op")) (fa "l" (EVar "l")) (fa "r" (EVar "r")) (fa "tag" (EVar "tag")) (fa "loc" (EVar "loc"))))) (DoExpr (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EVar "WasmValue") (EApp (EVar "binOpReprW") (EVar "op"))) (EApp (EApp (EApp (EApp (EVar "emitIntBinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))) (EApp (EApp (EVar "WasmValue") (EVar "WBoxEq")) (EApp (EApp (EApp (EApp (EVar "emitBinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))))))) (clause ((PVar "env") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUnRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "op")) (EVar "x")) (EVar "tag")) (EVar "loc")))) (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PVar "ci") (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "c"))) (DoLet false false (PVar "tv") (EApp (EApp (EVar "go") (EVar "env")) (EVar "t"))) (DoLet false false (PVar "fv") (EApp (EApp (EVar "go") (EVar "env")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "WasmValue") (EApp (EVar "valueRepr") (EVar "tv"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "ci") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "if (result ")) (EApp (EVar "physicalType") (EApp (EVar "programReprW") (EVar "prog")))) (ELit (LString ")"))))) (EApp (EVar "indent") (EApp (EVar "valueLines") (EVar "tv")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EVar "valueLines") (EVar "fv")))) (EListLit (ELit (LString "end")))))))) (clause ((PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetBindingW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "recF")) (EVar "pat")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "prependValueW") (EVar "prefix")) (EApp (EApp (EVar "go") (EVar "env2")) (EVar "e2")))))) (clause ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EVar "body"))) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetGroupWith") (EVar "prog")) (EVar "env")) (EVar "d")) (ELam ((PVar "env2") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env2")) (EVar "d")) (EVar "b")))) (EVar "binds")) (EVar "body"))))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "emitBlockRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "stmts"))) (clause ((PVar "env") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EApp (EApp (EVar "emitAppRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "app")))) (clause ((PVar "env") (PAs "node" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))) (clause ((PVar "env") (PAs "node" (PCon "CLam" (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "emitClosure") (EVar "prog")) (EVar "env")) (EVar "pats")) (EVar "body"))))) (clause ((PVar "env") (PAs "node" (PCon "CMethod" (PVar "name") (PVar "ev")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodValueRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev"))))) (clause ((PVar "env") (PAs "node" (PCon "CDict" (PVar "name") (PVar "routes")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "emitDictValueRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes"))))) (clause ((PVar "env") (PAs "node" (PCon "CTuple" (PVar "es")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "emitTupleRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "es"))))) (clause ((PVar "env") (PAs "node" (PCon "CList" (PVar "es")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "emitListRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "es"))))) (clause ((PVar "env") (PAs "node" (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeListRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo")) (EVar "hi")) (EVar "incl"))))) (clause ((PVar "env") (PAs "node" (PCon "CArray" (PVar "es")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "emitArrayCreateRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "es"))))) (clause ((PVar "env") (PAs "node" (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeArrayRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo")) (EVar "hi")) (EVar "incl"))))) (clause ((PVar "env") (PAs "node" (PCon "CRecord" (PVar "name") (PVar "fields")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecordRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "fields"))))) (clause ((PVar "env") (PAs "node" (PCon "CFieldAccess" (PVar "ex") (PVar "label") (PVar "recName") (PVar "ord")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFieldAccessRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EVar "label")) (EVar "recName")) (EVar "ord"))))) (clause ((PVar "env") (PAs "node" (PCon "CRecordUpdate" (PVar "recName") (PVar "base") (PVar "fields")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRecordUpdateRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "recName")) (EVar "base")) (EVar "fields"))))) (clause ((PVar "env") (PAs "node" (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitVariantUpdateRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "con")) (EVar "base")) (EVar "fields"))))) (clause ((PVar "env") (PCon "CStatic" (PVar "x"))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "x")) (EApp (EApp (EVar "WasmValue") (EVar "WBoxEq")) (EApp (EApp (EApp (EApp (EVar "emitStaticRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x"))))) (clause ((PVar "_env") (PVar "other")) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EBinOp "++" (ELit (LString "scalar-mode: unsupported Core IR node ")) (EApp (EVar "ctag") (EVar "other"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ref-mode: unsupported Core IR node ")) (EApp (EVar "$core.display") (EApp (EVar "ctag") (EVar "other")))) (ELit (LString " [in "))) (EApp (EVar "$core.display") (EApp (EVar "progBinding") (EVar "prog")))) (ELit (LString "]"))))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "app0"))))
(DTypeSig false "emitVarRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitVarRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "x")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EIf (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "env")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env")) (EVar "x")))) (EIf (EApp (EApp (EVar "progValMemberW") (EVar "prog")) (EVar "x")) (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "userGlobalW") (EVar "x"))))) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "x")) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EApp (EVar "userFnW") (EVar "x"))) (ELit (LInt 0)))) (EIf (EApp (EApp (EVar "isUnprovidedOn") (EVar "WasmBackend")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (EVar "x")))) (EApp (EApp (EVar "unprovidedExternW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (EVar "x")))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable '")) (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "x"))) (ELit (LString "' (scalar mode: not a local, global value, or known function)")))))))) (EApp (EApp (EApp (EApp (EVar "emitVarRefBoxed") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x"))))
(DTypeSig false "emitVarRefBoxed" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitVarRefBoxed" ((PVar "prog") (PVar "env") (PVar "d") (PVar "x")) (EMatch (EApp (EVar "emitFtSentinel") (EVar "x")) (arm (PCon "Some" (PVar "instrs")) () (EVar "instrs")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "emitVarRefPlain") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")))))
(DTypeSig false "emitVarRefPlain" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitVarRefPlain" ((PVar "prog") (PVar "env") (PVar "d") (PVar "x")) (EIf (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "env")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env")) (EVar "x")))) (EIf (EApp (EApp (EVar "progValMemberW") (EVar "prog")) (EVar "x")) (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "userGlobalW") (EVar "x")))) (ELit (LString "ref.as_non_null"))) (EIf (EBinOp "==" (EVar "x") (ELit (LString "True"))) (EListLit (ELit (LString "i32.const 1")) (ELit (LString "ref.i31"))) (EIf (EBinOp "==" (EVar "x") (ELit (LString "False"))) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))) (EIf (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "x")) (ELit (LString "constant"))) (EApp (EApp (EVar "runtimeConstantW") (EVar "prog")) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EIf (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "x")) (ELit (LString "fallthrough"))) (EApp (EVar "ftSentinelInstrs") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EIf (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "x")) (EIf (EBinOp "==" (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "x")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorConstruct") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EListLit)) (EApp (EApp (EVar "emitCtorEtaClosure") (EVar "prog")) (EVar "x"))) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "wrapperW") (EVar "x"))))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "wrapperW") (EVar "x")))) (EApp (EApp (EVar "fnParamCountW") (EVar "prog")) (EVar "x"))))) (EIf (EBinOp "/=" (EApp (EApp (EVar "canonFn") (EVar "prog")) (EVar "x")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "emitVarRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EApp (EVar "canonFn") (EVar "prog")) (EVar "x"))) (EIf (EApp (EApp (EVar "isWasmEtaExtern") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EApp (EApp (EVar "emitExternEtaClosure") (EVar "prog")) (EVar "x")) (EIf (EApp (EApp (EVar "isFfiExternW") (EVar "prog")) (EVar "x")) (EApp (EApp (EVar "emitFfiEtaW") (EVar "prog")) (EVar "x")) (EIf (EApp (EApp (EVar "isUnprovidedOn") (EVar "WasmBackend")) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EApp (EApp (EVar "unprovidedExternW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable '")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "' (not a local, global value, constructor, or known function) [in "))) (EApp (EVar "$core.display") (EApp (EVar "progBinding") (EVar "prog")))) (ELit (LString "]")))))))))))))))))
(DTypeSig false "runtimeConstantW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "runtimeConstantW" (PWild (PLit (LString "charMinBound"))) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))))
(DFunDef false "runtimeConstantW" (PWild (PLit (LString "charMaxBound"))) (EListLit (ELit (LString "i32.const 1114111")) (ELit (LString "ref.i31"))))
(DFunDef false "runtimeConstantW" (PWild (PLit (LString "pi"))) (EListLit (ELit (LString "f64.const 3.141592653589793")) (ELit (LString "struct.new $float"))))
(DFunDef false "runtimeConstantW" (PWild (PLit (LString "e"))) (EListLit (ELit (LString "f64.const 2.718281828459045")) (ELit (LString "struct.new $float"))))
(DFunDef false "runtimeConstantW" ((PVar "prog") (PLit (LString "intMaxBound"))) (EListLit (ELit (LString "i64.const 4611686018427387903")) (EApp (EVar "boxIntW") (EVar "prog"))))
(DFunDef false "runtimeConstantW" ((PVar "prog") (PLit (LString "intMinBound"))) (EListLit (ELit (LString "i64.const -4611686018427387904")) (EApp (EVar "boxIntW") (EVar "prog"))))
(DFunDef false "runtimeConstantW" ((PVar "prog") (PVar "name")) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: unknown constant '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))
(DTypeSig false "emitExternEtaClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitExternEtaClosure" ((PVar "prog") (PVar "name")) (EBlock (DoLet false false (PVar "arity") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EFieldAccess (EVar "shape") "loweredCoreArity")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-abi: ")) (EVar "name")))))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-requirement: ")) (EVar "name")))))) (DoLet false false (PVar "lamName") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WExternEta")) (EVar "name")) (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EApp (EApp (EApp (EApp (EVar "emitExternEtaDefine") (EVar "prog")) (EVar "lamName")) (EVar "name")) (EVar "arity")))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "arrayEtaScratchLocals" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "arrayEtaScratchLocals" () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexi")) (ELit (LInt 0))))) (ELit (LString " i32)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexn")) (ELit (LInt 0))))) (ELit (LString " i32)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexarr")) (ELit (LInt 0))))) (ELit (LString " (ref null $arr))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexlst")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexf")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexv")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexbits")) (ELit (LInt 0))))) (ELit (LString " i64)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Raarr")) (ELit (LInt 0))))) (ELit (LString " (ref null $arr))")))))
(DTypeSig false "emitExternEtaDefine" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitExternEtaDefine" ((PVar "outer") (PVar "lamName") (PVar "symbol") (PVar "arity")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "progInFn") (EVar "outer"))) (DoLet false false (PVar "params") (EApp (EVar "synthParams") (EVar "arity"))) (DoLet false false (PVar "name") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "symbol"))) (DoLet false false (PVar "family") (EApp (EApp (EVar "optionOr") (EVar "WasmLeaf")) (EApp (EApp (EVar "externFamilyW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitExternCallW") (EVar "prog")) (EApp (EApp (EApp (EVar "syntheticEnv") (EVar "params")) (ELit (LInt 0))) (EVar "envEmpty"))) (ELit (LInt 0))) (EVar "noDeclLoc")) (EVar "family")) (EVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "CVar") (EVar "p")) (EVar "AGlobal")))) (EVar "params")))) (DoLet false false (PVar "arrayScratch") (EMatch (EVar "family") (arm (PCon "WasmArray") () (EVar "arrayEtaScratchLocals")) (arm (PCon "WasmByteBlock") () (EVar "arrayEtaScratchLocals")) (arm PWild () (EApp (EVar "scratchLocalDecls") (EVar "prog"))))) (DoLet false false (PVar "localLines") (EBinOp "++" (EApp (EVar "codeParamLocalsW") (EVar "arity")) (EVar "arrayScratch"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "localLines"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EApp (EVar "codeParamLoadsW") (EVar "arity")) (EVar "call")) (EListLit (ELit (LString "return")))))) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "emitCtorEtaClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitCtorEtaClosure" ((PVar "prog") (PVar "ctor")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))) (DoLet false false (PVar "lamName") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WCtorEta")) (EVar "ctor")) (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EApp (EApp (EApp (EApp (EVar "emitCtorEtaDefine") (EVar "prog")) (EVar "lamName")) (EVar "ctor")) (EVar "arity")))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "emitCtorEtaDefine" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitCtorEtaDefine" ((PVar "prog") (PVar "lamName") (PVar "ctor") (PVar "arity")) (EBlock (DoLet false false (PVar "params") (EApp (EVar "synthParams") (EVar "arity"))) (DoLet false false (PVar "argVars") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "CVar") (EVar "p")) (EVar "AGlobal")))) (EVar "params"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorConstruct") (EVar "prog")) (EApp (EApp (EApp (EVar "syntheticEnv") (EVar "params")) (ELit (LInt 0))) (EVar "envEmpty"))) (ELit (LInt 0))) (EVar "ctor")) (EVar "argVars"))) (DoLet false false (PVar "localLines") (EApp (EVar "codeParamLocalsW") (EVar "arity"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "localLines"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EApp (EVar "codeParamLoadsW") (EVar "arity")) (EVar "body")) (EListLit (ELit (LString "return")))))) (EListLit (ELit (LString "  )")))))))
(DData Private "BinopW" () ((variant "BinopW" (ConNamed (field "op" (TyCon "String")) (field "l" (TyCon "CExpr")) (field "r" (TyCon "CExpr")) (field "tag" (TyCon "String")) (field "loc" (TyCon "Loc"))))) ())
(DTypeSig false "siteOfW" (TyFun (TyCon "Prog") (TyFun (TyCon "BinopW") (TyCon "Int"))))
(DFunDef false "siteOfW" ((PVar "prog") (PVar "b")) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EVar "b") "loc")))
(DTypeSig false "emitBinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitBinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "op") (ELit (LString "++"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_append"))) (ELit (LInt 2))))) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "op") (ELit (LString "::"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 0"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (EListLit (ELit (LString "struct.new $C_Cons")))) (EIf (EBinOp "&&" (EApp (EVar "isCmpOp") (EFieldAccess (EVar "b") "op")) (EApp (EVar "not") (EApp (EVar "rawProgramW") (EVar "prog")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "compareI32W") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b")) (EListLit (ELit (LString "ref.i31")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "boxedBinW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "boxedBinW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "boxedBinW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binBranchW") (EVar "prog")) (EVar "env")) (EFieldAccess (EVar "b") "op")) (EFieldAccess (EVar "b") "l")) (EFieldAccess (EVar "b") "r")) (EFieldAccess (EVar "b") "tag")) (arm (PLit (LString "u64")) () (EApp (EApp (EApp (EApp (EVar "emitU64BinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))) (arm (PLit (LString "i64")) () (EApp (EApp (EApp (EApp (EVar "emitI64BinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))) (arm (PLit (LString "float")) () (EApp (EApp (EApp (EApp (EVar "emitFloatBinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))) (arm (PVar "branch") ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "value-"))) (EVar "branch")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EBinOp "++" (ELit (LString "mdk_value_")) (EApp (EVar "valueArithName") (EFieldAccess (EVar "b") "op")))) (ELit (LInt 2)))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitIntBinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b")))))
(DTypeSig false "compareI32W" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "compareI32W" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (ELetGroup ((lgb "both" (clause ((PVar "operand")) (EBlock (DoLet false false (PVar "l") (EApp (EVar "operand") (EFieldAccess (EVar "b") "l"))) (DoExpr (EBinOp "++" (EVar "l") (EApp (EVar "operand") (EFieldAccess (EVar "b") "r")))))))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binBranchW") (EVar "prog")) (EVar "env")) (EFieldAccess (EVar "b") "op")) (EFieldAccess (EVar "b") "l")) (EFieldAccess (EVar "b") "r")) (EFieldAccess (EVar "b") "tag")) (arm (PLit (LString "u64")) () (EBinOp "++" (EApp (EVar "both") (ELam ((PVar "e")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")) (EVar "unboxU64W")))) (EListLit (EApp (EVar "wasmU64Op") (EFieldAccess (EVar "b") "op"))))) (arm (PLit (LString "i64")) () (EBinOp "++" (EApp (EVar "both") (ELam ((PVar "e")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")) (EVar "unboxI64W")))) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op"))))) (arm (PLit (LString "float")) () (EBinOp "++" (EApp (EVar "both") (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d"))) (EListLit (EApp (EVar "wasmFloatCmp") (EFieldAccess (EVar "b") "op"))))) (arm (PLit (LString "string")) () (EBlock (DoLet false false (PVar "code") (EApp (EVar "both") (ELam ((PVar "e")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")) (EListLit (ELit (LString "ref.cast (ref $str)"))))))) (DoExpr (EMatch (EFieldAccess (EVar "b") "op") (arm (PLit (LString "==")) () (EBinOp "++" (EVar "code") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_eq"))) (ELit (LInt 2)))))) (arm (PLit (LString "/=")) () (EBinOp "++" (EVar "code") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_eq"))) (ELit (LInt 2))) (ELit (LString "i32.eqz"))))) (arm (PVar "op") () (EBinOp "++" (EVar "code") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_cmp"))) (ELit (LInt 2))) (ELit (LString "i32.const 0")) (EApp (EVar "wasmBinOp32") (EVar "op"))))))))) (arm (PLit (LString "compare")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitValueCmpW") (EVar "prog")) (EVar "env")) (EVar "d")) (ELit (LString ""))) (EVar "b"))) (arm (PLit (LString "compare-number")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitValueCmpW") (EVar "prog")) (EVar "env")) (EVar "d")) (ELit (LString "_num"))) (EVar "b"))) (arm PWild () (EBinOp "++" (EApp (EVar "both") (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d"))) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op"))))))))
(DTypeSig false "emitIntBinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitIntBinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawProgramW") (EVar "prog"))) (DoLet false false (PVar "box") (EIf (EVar "raw") (EListLit) (EListLit (EApp (EVar "boxIntW") (EVar "prog"))))) (DoLet false false (PVar "site") (EApp (EApp (EVar "siteOfW") (EVar "prog")) (EVar "b"))) (DoLet false false (PVar "li") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l"))) (DoLet false false (PVar "ri") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (DoLet false false (PVar "fixed") (EApp (EVar "isTaggedFixedHead") (EFieldAccess (EVar "b") "tag"))) (DoLet false false (PVar "instrs") (EIf (EBinOp "&&" (EApp (EVar "intOpCanOverflow") (EFieldAccess (EVar "b") "op")) (EApp (EVar "not") (EVar "fixed"))) (EApp (EApp (EApp (EVar "intChkCall") (EVar "prog")) (EFieldAccess (EVar "b") "op")) (EVar "site")) (EIf (EBinOp "&&" (EBinOp "&&" (EVar "raw") (EVar "fixed")) (EApp (EVar "intOpCanOverflow") (EFieldAccess (EVar "b") "op"))) (EBinOp "::" (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")) (EVar "normInt64")) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")))))) (DoLet false false (PVar "wrap") (EApp (EApp (EVar "fixedWidthWrapW") (EFieldAccess (EVar "b") "tag")) (EFieldAccess (EVar "b") "op"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isDivisionW") (EFieldAccess (EVar "b") "op")) (EApp (EVar "safeDivisorW") (EFieldAccess (EVar "b") "r"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")))) (EVar "wrap")) (EVar "box")) (EIf (EApp (EVar "isDivisionW") (EFieldAccess (EVar "b") "op")) (EBlock (DoLet false false (PVar "divisor") (EIf (EVar "raw") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WScalarDivr")) (ELit (LInt 0))) (EApp (EApp (EVar "divrLocal") (EVar "prog")) (EVar "d")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EVar "b") "op")) (EVar "divisor")) (EVar "site"))) (EVar "instrs")) (EVar "wrap")) (EVar "box")))) (EIf (EApp (EVar "isCmpOp") (EFieldAccess (EVar "b") "op")) (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")) (ELit (LString "i64.extend_i32_u")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EVar "instrs")) (EVar "wrap")) (EVar "box"))))))))
(DTypeSig false "isDivisionW" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDivisionW" ((PVar "op")) (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))))
(DTypeSig false "emitU64BinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitU64BinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EBlock (DoLet false false (PVar "li") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EVar "unboxU64W"))) (DoLet false false (PVar "ri") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r")) (EVar "unboxU64W"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EApp (EApp (EApp (EVar "wideDivGuardW") (EVar "prog")) (EVar "d")) (EVar "b"))) (EListLit (EApp (EVar "wasmU64Op") (EFieldAccess (EVar "b") "op")) (ELit (LString "struct.new $u64")))))))
(DTypeSig false "emitI64BinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitI64BinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EBlock (DoLet false false (PVar "li") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EVar "unboxI64W"))) (DoLet false false (PVar "ri") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r")) (EVar "unboxI64W"))) (DoLet false false (PVar "instr") (EIf (EBinOp "==" (EFieldAccess (EVar "b") "op") (ELit (LString "/"))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_i64_div"))) (ELit (LInt 2))) (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EApp (EApp (EApp (EVar "wideDivGuardW") (EVar "prog")) (EVar "d")) (EVar "b"))) (EListLit (EVar "instr") (ELit (LString "struct.new $i64")))))))
(DTypeSig false "wideDivGuardW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wideDivGuardW" ((PVar "prog") (PVar "d") (PVar "b")) (EIf (EApp (EVar "isDivisionW") (EFieldAccess (EVar "b") "op")) (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EVar "b") "op")) (EApp (EApp (EVar "divrLocal") (EVar "prog")) (EVar "d"))) (EApp (EApp (EVar "siteOfW") (EVar "prog")) (EVar "b"))) (EListLit)))
(DTypeSig false "locatedOperand" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "locatedOperand" ((PVar "prog") (PVar "env") (PVar "d") (PCon "CLit" (PCon "LInt" (PLit (LInt 0)))) (PVar "value")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "value")))
(DFunDef false "locatedOperand" ((PVar "prog") (PVar "env") (PVar "d") (PVar "site") (PVar "value")) (EMatch (EApp (EVar "siteLiteralLoc") (EVar "site")) (arm (PCon "Some" (PVar "loc")) () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "value")) (EApp (EApp (EVar "siteLocInstrs") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "loc"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "trapOperands") (EVar "prog")) (EVar "d")) (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "site"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "value"))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1))))))))
(DTypeSig false "emitValueCmpW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitValueCmpW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "suffix") (PVar "b")) (EBlock (DoLet false false (PVar "operands") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r")))) (DoLet false false (PVar "helper") (ELam ((PVar "name")) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_value_")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString "")))) (ELit (LInt 2))) (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u"))))) (DoExpr (EMatch (EFieldAccess (EVar "b") "op") (arm (PLit (LString "==")) () (EBinOp "++" (EVar "operands") (EApp (EVar "helper") (ELit (LString "eq"))))) (arm (PLit (LString "/=")) () (EBinOp "++" (EBinOp "++" (EVar "operands") (EApp (EVar "helper") (ELit (LString "eq")))) (EListLit (ELit (LString "i32.eqz"))))) (arm (PVar "op") () (EBinOp "++" (EVar "operands") (EApp (EVar "helper") (EApp (EVar "valueRelName") (EVar "op")))))))))
(DTypeSig false "emitFloatBinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitFloatBinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (DoLet false false (PVar "instr") (EIf (EBinOp "==" (EFieldAccess (EVar "b") "op") (ELit (LString "%"))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_float_rem"))) (ELit (LInt 2))) (EApp (EVar "wasmFloatArith") (EFieldAccess (EVar "b") "op")))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "l") (EVar "r")) (EListLit (EVar "instr") (ELit (LString "struct.new $float")))))))
(DTypeSig false "envBindGroups" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroups" () (EVar "WD.envBindGroups"))
(DTypeSig false "emitUnRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitUnRef" ((PVar "prog") (PVar "env") (PVar "d") (PLit (LString "-")) (PVar "x") (PVar "tag") (PVar "loc")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rawProgramW") (EVar "prog"))) (EApp (EApp (EApp (EVar "cexprIsFloat") (EVar "prog")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CUnOp") (ELit (LString "-"))) (EVar "x")) (EVar "tag")) (EVar "loc")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EListLit (ELit (LString "f64.neg")) (ELit (LString "struct.new $float")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EApp (EApp (EVar "intChkNegCall") (EVar "prog")) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "loc")))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EListLit) (EListLit (EApp (EVar "boxIntW") (EVar "prog")))))))
(DFunDef false "emitUnRef" ((PVar "prog") PWild PWild (PVar "op") PWild PWild PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (ELit (LString "scalar-mode")) (ELit (LString "ref-mode"))))) (ELit (LString ": unsupported unary op '"))) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString "'")))))
(DTypeSig false "emitDestructureLet" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "emitDestructureLet" ((PVar "prog") (PVar "env") (PVar "d") (PVar "pat") (PVar "e1")) (EBlock (DoLet false false (PVar "de") (EBinOp "+" (EApp (EApp (EVar "maxIndexAt") (EVar "e1")) (EVar "d")) (ELit (LInt 1)))) (DoLet false false (PVar "sv") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WScratch")) (EVar "de"))) (DoLet false false (PVar "rhs") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e1")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "sv"))))) (DoLet false false (PTuple (PVar "binds") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "pat")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "sv"))))) (DoExpr (ETuple (EBinOp "++" (EVar "rhs") (EVar "binds")) (EVar "env2")))))
(DTypeSig false "emitLetBindingW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "False") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "e1")) (EBlock (DoLet false false (PVar "rhs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e1"))) (DoExpr (EApp (EApp (EApp (EVar "mintLocalW") (EVar "prog")) (EVar "x")) (EVar "bid"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env"))) (DoExpr (ETuple (EBinOp "++" (EVar "rhs") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env2")) (EVar "x"))))) (EVar "env2")))))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "False") (PCon "PWild") (PVar "e1")) (ETuple (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e1")) (EListLit (ELit (LString "drop")))) (EVar "env")))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "False") (PVar "pat") (PVar "e1")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (ETuple (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "scalar-mode: only non-recursive `let x = e` / `let _ = e`"))) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "emitDestructureLet") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "pat")) (EVar "e1"))))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") PWild (PCon "True") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PCon "CLam" (PVar "pats") (PVar "body"))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (ETuple (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "scalar-mode: only non-recursive `let x = e` / `let _ = e`"))) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSelfRecLocalBind") (EVar "prog")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "pats")) (EVar "body"))))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") PWild PWild PWild PWild) (ETuple (EApp (EApp (EVar "gapLP") (EVar "prog")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (ELit (LString "scalar-mode: only non-recursive `let x = e` / `let _ = e`")) (ELit (LString "ref-mode: recursive non-function `let` binding (value knot)")))) (EVar "env")))
(DTypeSig false "emitBlockRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "WasmValue"))))))
(DFunDef false "emitBlockRef" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EApp (EVar "emitValueW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex"))) (clause ((PVar "env") (PCons (PCon "CSExpr" (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (ELit (LString "drop"))))) (DoExpr (EApp (EApp (EVar "prependValueW") (EVar "prefix")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")))))) (clause ((PVar "env") (PCons (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitBlockBindingW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "recF")) (EVar "pat")) (EVar "ex"))) (DoExpr (EApp (EApp (EVar "prependValueW") (EVar "prefix")) (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")))))) (clause ((PVar "env") (PCons (PCon "CSAssign" (PVar "x") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env")) (EVar "x")))))) (DoExpr (EApp (EApp (EVar "prependValueW") (EVar "prefix")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")))))) (clause ((PVar "env") (PList)) (EApp (EApp (EApp (EApp (EVar "emitValueW") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EVar "CLit") (EVar "LUnit")))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitBlockBindingW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "emitBlockBindingW" ((PVar "prog") (PVar "env") (PVar "d") PWild (PVar "pat") (PVar "ex")) (EMatch (ETuple (EVar "pat") (EVar "ex")) (arm (PTuple (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PCon "CLam" (PVar "pats") (PVar "body"))) () (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetBindingW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "False")) (EVar "pat")) (EVar "ex")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSelfRecLocalBind") (EVar "prog")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "pats")) (EVar "body")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetBindingW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "False")) (EVar "pat")) (EVar "ex")))))
(DTypeSig false "emitDirectRawCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitDirectRawCallW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "CVar" (PVar "f") PWild) (PVar "args") (PVar "tail")) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "f")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args")) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EIf (EVar "tail") (EVar "CallTailW") (EVar "CallValueW"))) (EApp (EVar "userFnW") (EVar "f"))) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "scalar-mode: application of non-top-level head '")) (EVar "f")) (ELit (LString "' (closures/HOFs are W4)"))))))
(DFunDef false "emitDirectRawCallW" ((PVar "prog") PWild PWild PWild PWild PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "scalar-mode: application of a non-variable head (closures/HOFs are W4)"))))
(DTypeSig false "emitAppRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitAppRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoExpr (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDirectRawCallW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "False")) (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f0") PWild) () (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "canonFn") (EVar "prog")) (EVar "f0"))) (DoExpr (EIf (EApp (EVar "isRuntimeBoundHead") (EVar "f0")) (EMatch (EApp (EVar "fileBoundW") (EVar "app")) (arm (PCon "Some" (PTuple PWild (PVar "body") (PVar "kind"))) ((GBool (EBinOp "==" (EVar "kind") (EVar "execBoundKind")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "body"))) (arm (PCon "Some" (PTuple (PVar "g") (PVar "body") (PVar "mode"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileBoundEnterW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "g")) (EVar "mode")) (EVar "True")) (EListLit (ELit (LString "drop")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "body"))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_file_bound_exit"))) (ELit (LInt 0)))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: a file bound requires a grant and a thunk"))))) (EIf (EBinOp "||" (EApp (EVar "isFallthroughSentinel") (EVar "f0")) (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "f0")) (ELit (LString "fallthrough")))) (EApp (EVar "ftSentinelInstrs") (EVar "f0")) (EIf (EApp (EApp (EVar "envHas") (EVar "f0")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "CallValueW")) (EIf (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "f")) (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "f")) (EVar "args")) (EIf (EBinOp "==" (EVar "f0") (EVar "siteSentinelName")) (EApp (EApp (EVar "emitSiteLiteralW") (EVar "prog")) (EVar "args")) (EIf (EBinOp "==" (EVar "f0") (EVar "intNumTestName")) (EApp (EApp (EApp (EVar "emitIntNumTestW") (EVar "prog")) (EVar "env")) (EVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "f0")) (ELit (LString "ref"))) (EBinOp "==" (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0")) (ELit (LString "Ref")))) (EApp (EApp (EApp (EApp (EVar "emitRefBoxNew") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "args")) (EIf (EApp (EApp (EVar "isRefSetW") (EVar "prog")) (EVar "f0")) (EApp (EApp (EApp (EApp (EVar "emitRefBoxSet") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "args")) (EIf (EApp (EApp (EVar "isFfiExternW") (EVar "prog")) (EVar "f")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFfiAppW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "f")) (EVar "args")) (EVar "CallValueW")) (EMatch (EApp (EApp (EVar "externFamilyW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0"))) (arm (PCon "Some" (PVar "family")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitExternCallW") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EVar "appSourceLoc") (EVar "app"))) (EVar "family")) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0"))) (EVar "args"))) (arm PWild () (EIf (EBinOp "&&" (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "f")) (EApp (EVar "isExactCall") (EVar "mode"))) (EBlock (DoLet false false (PVar "argInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EVar "argInstrs") (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EApp (EVar "userFnW") (EVar "f"))) (EApp (EVar "listLen") (EVar "args"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "CallValueW"))))))))))))))))) (arm (PCon "CMethod" (PVar "name") (PVar "ev")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "args")) (EVar "mode")) (EVar "CallValueW"))) (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes")) (EVar "args")) (EVar "mode")) (EVar "CallValueW"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "CallValueW"))))))))
(DTypeSig false "emitIntNumTestW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitIntNumTestW" ((PVar "prog") (PVar "env") (PList (PCon "CMethod" PWild (PVar "ev")))) (EBinOp "++" (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EListLit (EFieldAccess (EVar "ev") "meDispatch"))) (EListLit (ELit (LString "ref.cast (ref $dict)")) (ELit (LString "struct.get $dict 0")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "dictTag") (EVar "intNumKey")))) (ELit (LString "i32.eq")) (ELit (LString "ref.i31")))))
(DFunDef false "emitIntNumTestW" ((PVar "prog") PWild PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: a Num Int test takes one method occurrence"))))
(DTypeSig false "emitExternCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyFun (TyCon "WasmFamily") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitExternCallW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "loc") (PVar "family") (PVar "name") (PVar "args0")) (EMatch (ETuple (EVar "name") (EVar "args0")) (arm (PTuple (PLit (LString "flushStdout")) (PList (PVar "operand"))) () (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "operand"))) (arm (PTuple (PLit (LString "indexErrorAtSite")) (PList (PVar "site") (PVar "index"))) () (EApp (EApp (EVar "indexTrapW") (EVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "locatedOperand") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "site")) (EVar "index")))) (arm (PTuple (PLit (LString "panicAt")) (PList (PVar "site") (PVar "msg"))) () (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "locatedOperand") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "site")) (EVar "msg")) (EApp (EApp (EVar "messageTrapW") (EVar "prog")) (EVar "EPanic")))) (arm (PTuple (PLit (LString "sliceError")) (PList (PVar "lo") (PVar "hi"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSliceErrorW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "loc")) (EVar "lo")) (EVar "hi"))) (arm PWild () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "externCallW") (EVar "prog")) (EVar "d")) (EVar "loc")) (EVar "family")) (EVar "name")) (arm (PCon "Some" (PCon "ExternCallW" (PVar "operands") (PVar "rest"))) () (EBlock (DoLet false false (PVar "pushed") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOperandsW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "operands")) (EVar "args0"))) (DoExpr (EBinOp "++" (EVar "pushed") (EApp (EVar "rest") (ELit LUnit)))))) (arm (PCon "None") () (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: unsupported extern '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))))
(DTypeSig false "externCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyFun (TyCon "WasmFamily") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))))
(DFunDef false "externCallW" ((PVar "prog") PWild (PVar "loc") (PCon "WasmStr") (PVar "name")) (EApp (EApp (EApp (EVar "stringExternW") (EVar "prog")) (EVar "loc")) (EVar "name")))
(DFunDef false "externCallW" ((PVar "prog") (PVar "d") PWild (PCon "WasmArray") (PVar "name")) (EApp (EApp (EApp (EVar "arrayExternW") (EVar "prog")) (EVar "d")) (EVar "name")))
(DFunDef false "externCallW" ((PVar "prog") (PVar "d") PWild (PCon "WasmByteBlock") (PVar "name")) (EApp (EApp (EApp (EVar "byteBlockExternW") (EVar "prog")) (EVar "d")) (EVar "name")))
(DFunDef false "externCallW" ((PVar "prog") PWild (PVar "loc") PWild (PVar "name")) (EMatch (EApp (EApp (EVar "scalarExternW") (EVar "prog")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "hostExternW") (EVar "prog")) (EVar "loc")) (EVar "name"))) (arm (PVar "call") () (EVar "call"))))
(DTypeSig false "emitOperandsW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitOperandsW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "Constant" (PVar "instrs")) (PVar "operands")) (PVar "args")) (EBinOp "++" (EVar "instrs") (EApp (EApp (EVar "go") (EVar "operands")) (EVar "args")))) (clause ((PCons (PVar "operand") (PVar "operands")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PVar "pushed") (EApp (EApp (EApp (EApp (EApp (EVar "emitOperandW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "operand")) (EVar "arg"))) (DoExpr (EBinOp "++" (EVar "pushed") (EApp (EApp (EVar "go") (EVar "operands")) (EVar "args")))))) (clause ((PList) (PList)) (EListLit)) (clause (PWild PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " is given a wrong number of arguments"))))))) (EVar "go")))
(DTypeSig false "emitOperandW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "OperandW") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "Converted" (PVar "instrs")) (PVar "arg")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")) (EVar "instrs")))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsInt") (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsI32") (PVar "arg")) (EApp (EApp (EVar "i32OrW") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_int_i32"))) (ELit (LInt 1))))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg"))))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsLowI32") (PVar "arg")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")) (EListLit (ELit (LString "i32.wrap_i64")))))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsIndex") (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "emitIndexW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsFloat") (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "Discarded") (PVar "arg")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")) (EListLit (ELit (LString "drop")))))
(DFunDef false "emitOperandW" (PWild PWild PWild (PCon "Constant" (PVar "instrs")) PWild) (EVar "instrs"))
(DTypeSig false "emitSliceErrorW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitSliceErrorW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "loc") (PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "writeInt") (EListLit (EApp (EVar "unboxIntW") (EVar "prog")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "trapOperands") (EVar "prog")) (EVar "d")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hi"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "siteLocInstrs") (EVar "emit")) (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "loc"))) (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "ESliceOob"))) (ELit (LString "]: slice ["))))) (EVar "writeInt")) (EApp (EApp (EVar "flatMap") (EApp (EVar "trapWordInstr") (EVar "emit"))) (EApp (EVar "textWords") (EApp (EVar "strBytesW") (ELit (LString ".."))))))) (EListLit (EApp (EVar "unboxIntW") (EVar "prog")))) (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.add")))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (EApp (EApp (EVar "trapWordInstr") (EVar "emit")) (EApp (EVar "charCode") (ELit (LChar "]"))))) (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (ELit (LString " out of bounds\n")))) (EListLit (ELit (LString "unreachable")))))))
(DTypeSig false "emitSiteLiteralW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitSiteLiteralW" ((PVar "prog") (PList (PCon "CLit" (PCon "LString" (PVar "f"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "col"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endCol"))))) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LInt") (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol"))))))
(DFunDef false "emitSiteLiteralW" ((PVar "prog") PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: a trap-site literal takes a file and four range coordinates"))))
(DTypeSig false "emitRefBoxNew" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitRefBoxNew" ((PVar "prog") (PVar "env") (PVar "d") (PList (PVar "x"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EListLit (ELit (LString "struct.new $refbox")))))
(DFunDef false "emitRefBoxNew" ((PVar "prog") (PVar "_env") (PVar "_d") PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm Ref: Ref takes exactly one argument"))))
(DTypeSig false "emitRefBoxSet" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitRefBoxSet" ((PVar "prog") (PVar "env") (PVar "d") (PList (PVar "r") (PVar "v"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "r")) (EListLit (ELit (LString "ref.cast (ref $refbox)")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "v"))) (EListLit (ELit (LString "struct.set $refbox 0")) (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")))))
(DFunDef false "emitRefBoxSet" ((PVar "prog") (PVar "_env") (PVar "_d") PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm Ref: setRef takes exactly two arguments"))))
(DTypeSig false "emitCtorApp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitCtorApp" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ctor") (PVar "args")) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorConstruct") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ctor")) (EVar "args")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "emitCtorEtaClosure") (EVar "prog")) (EVar "ctor")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "CallValueW")) (EApp (EVar "listLen") (EVar "args"))))))
(DTypeSig false "emitIndirectApp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitIndirectApp" ((PVar "prog") (PVar "env") (PVar "d") (PVar "hd") (PVar "args") (PVar "end")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "x") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "applyLocalW") (EVar "prog")) (EVar "env")) (EVar "x")) (EVar "end")) (EApp (EVar "listLen") (EVar "args")))) (arm PWild () (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "end")) (EApp (EVar "listLen") (EVar "args")))))))
(DTypeSig false "emitLateHeadApp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitLateHeadApp" ((PVar "prog") (PVar "env") (PVar "d") (PVar "head") (PVar "args") (PVar "end")) (EBlock (DoLet false false (PVar "argsL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Oargs")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitArgsArray") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "args")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "argsL")))) (EVar "head")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "argsL")) (ELit (LString "ref.as_non_null")) (EApp (EApp (EApp (EVar "applyPackedW") (EVar "prog")) (EVar "end")) (EApp (EVar "listLen") (EVar "args"))))))))
(DTypeSig false "emitArgsArray" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitArgsArray" ((PVar "prog") (PVar "env") (PVar "d") (PVar "args")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "args"))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EVar "argInstrs") (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $argarr ")) (EApp (EVar "intToString") (EVar "n"))))))))
(DTypeSig true "emitRefTail" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefTail" ((PVar "prog") (PVar "env") (PVar "e")) (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "trmc") (arm (PCon "WTrmcOn" (PVar "self") (PVar "sarity") (PVar "pslots") (PVar "ctorSet") PWild (PVar "loopLbl") (PVar "exitLbl")) () (EIf (EApp (EVar "isWTrmcWrapper") (EVar "e")) (EApp (EApp (EApp (EVar "emitRefTailWrap") (EVar "prog")) (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWasmTrmcLeaf") (EVar "prog")) (EVar "env")) (EVar "self")) (EVar "sarity")) (EVar "pslots")) (EVar "ctorSet")) (EVar "loopLbl")) (EVar "exitLbl")) (EVar "e")))) (arm (PCon "WTrmcOff") () (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "disp") (arm (PCon "WDispOn" (PVar "root") (PVar "loopLbl") (PVar "rootArity") (PVar "members") (PVar "entries")) () (EIf (EApp (EVar "isWDispWrapper") (EVar "e")) (EApp (EApp (EApp (EVar "emitRefTailWrap") (EVar "prog")) (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispLeaf") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "loopLbl")) (EVar "rootArity")) (EVar "members")) (EVar "entries")) (EVar "e")))) (arm (PCon "WDispOff") () (EApp (EApp (EApp (EVar "emitRefTailWrap") (EVar "prog")) (EVar "env")) (EVar "e")))))))
(DTypeSig false "emitWDispLeaf" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "emitWDispLeaf" ((PVar "prog") (PVar "env") (PVar "root") (PVar "loopLbl") (PVar "_rootArity") (PVar "members") (PVar "entries") (PAs "e" (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "wDispSpineParts") (EVar "prog")) (ELam ((PVar "f")) (EApp (EApp (EVar "contains") (EVar "f")) (EVar "members")))) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "heads") (PVar "f") (PVar "routes") (PVar "args"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispSpineCons") (EVar "prog")) (EVar "env")) (EVar "root")) (EApp (EApp (EApp (EApp (EVar "wDispEdgeTarget") (EVar "root")) (EVar "loopLbl")) (EVar "entries")) (EVar "f"))) (EVar "heads")) (EVar "routes")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispBase") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "members")) (EVar "e")))))
(DFunDef false "emitWDispLeaf" ((PVar "prog") (PVar "env") (PVar "root") (PVar "loopLbl") (PVar "rootArity") (PVar "members") (PVar "entries") (PVar "other")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "other")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f0") PWild) PWild) ((GBool (EApp (EVar "isFallthroughSentinel") (EVar "f0")))) (EApp (EVar "ftSentinelInstrs") (EVar "f0"))) (arm PWild () (EMatch (EApp (EApp (EVar "dispCallee") (EApp (EVar "canonFn") (EVar "prog"))) (EVar "other")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "routes") (PVar "args"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "root")) (EApp (EApp (EApp (EVar "dispSaturates") (EVar "rootArity")) (EVar "routes")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispEdge") (EVar "prog")) (EVar "env")) (EVar "loopLbl")) (EVar "routes")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispTailOrBase") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "members")) (EVar "entries")) (EVar "f")) (EVar "routes")) (EVar "args")) (EVar "other")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispBase") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "members")) (EVar "other")))))))
(DTypeSig false "emitWDispEdge" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWDispEdge" ((PVar "prog") (PVar "env") (PVar "target") (PVar "routes") (PVar "args")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EVar "routes")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "a")))) (EVar "args"))) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallTailW")) (EVar "target")) (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "listLen") (EVar "args")))))))
(DTypeSig false "emitWDispTailOrBase" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "emitWDispTailOrBase" ((PVar "prog") (PVar "env") (PVar "root") (PVar "members") (PVar "entries") (PVar "f") (PVar "routes") (PVar "args") (PVar "e")) (EMatch (EApp (EVar "appParts") (EVar "e")) (arm (PTuple PWild PWild (PVar "mode")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "f")) (EVar "members")) (EApp (EVar "isExactCall") (EVar "mode"))) (EIf (EApp (EApp (EVar "contains") (EVar "f")) (EVar "entries")) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispEdge") (EVar "prog")) (EVar "env")) (EApp (EVar "wDispLoopName") (EVar "f"))) (EVar "routes")) (EVar "args")) (EApp (EApp (EApp (EVar "emitAppTail") (EVar "prog")) (EVar "env")) (EVar "e"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispBase") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "members")) (EVar "e"))))))
(DTypeSig false "emitRefTailWrap" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PVar "ci") (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "c"))) (DoLet false false (PVar "ti") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "t"))) (DoLet false false (PVar "fi") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "f"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "ci") (EListLit (ELit (LString "if")))) (EApp (EVar "indent") (EVar "ti"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "fi"))) (EListLit (ELit (LString "end")) (ELit (LString "unreachable")))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetBindingW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "recF")) (EVar "pat")) (EVar "e1"))) (DoExpr (EBinOp "++" (EVar "prefix") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env2")) (EVar "e2"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PAs "node" (PCon "CLetGroup" (PVar "binds") (PVar "body")))) (EApp (EVar "valueLines") (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetGroupWith") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (ELam ((PVar "env2") (PVar "b")) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env2")) (EVar "b")))) (EVar "binds")) (EVar "body"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "emitBlockTail") (EVar "prog")) (EVar "env")) (EVar "stmts")))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PAs "node" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EApp (EVar "valueLines") (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionTail") (EVar "prog")) (EVar "env")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EApp (EVar "emitAppTail") (EVar "prog")) (EVar "env")) (EVar "app")))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PAs "e" (PCon "CVar" (PVar "x") PWild))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rawProgramW") (EVar "prog"))) (EApp (EVar "isFallthroughSentinel") (EVar "x"))) (EApp (EVar "ftSentinelInstrs") (EVar "x")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "e")) (EListLit (ELit (LString "return"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PVar "other")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "other")) (EListLit (ELit (LString "return")))))
(DTypeSig false "emitWasmTrmcLeaf" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "emitWasmTrmcLeaf" ((PVar "prog") (PVar "env") (PVar "self") (PVar "arity") (PVar "pslots") (PVar "ctorSet") (PVar "loopLbl") (PVar "exitLbl") (PVar "e")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "isCtorTail") (ELam ((PVar "c")) (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "c")))) (ELam ((PVar "c")) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c")))) (EVar "self")) (EVar "arity")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWasmTrmcCtor") (EVar "prog")) (EVar "env")) (EVar "pslots")) (EVar "ctorSet")) (EApp (EVar "ctorTailIsCons") (EVar "e"))) (EApp (EVar "ctorTailName") (EVar "e"))) (EVar "loopLbl")) (EApp (EVar "ctorTailLeadFields") (EVar "e"))) (EApp (EVar "consTailArgs") (EVar "e"))) (EIf (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "emitWasmTrmcTailCall") (EVar "prog")) (EVar "env")) (EVar "pslots")) (EVar "loopLbl")) (EVar "e")) (EIf (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitWasmTrmcBase") (EVar "prog")) (EVar "env")) (EVar "exitLbl")) (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (ELit (LString "a self-call is left inside the loop that replaces it"))) (ELit (LString "0"))))))))
(DTypeSig false "emitWasmTrmcCtor" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "emitWasmTrmcCtor" ((PVar "prog") (PVar "env") (PVar "pslots") (PVar "ctorSet") (PVar "isBuiltinList") (PVar "ctorName") (PVar "loopLbl") (PVar "leadFields") (PVar "args")) (EBlock (DoLet false false (PVar "cellStruct") (EApp (EApp (EVar "trmcCellStruct") (EVar "isBuiltinList")) (EVar "ctorName"))) (DoLet false false (PVar "tag") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EApp (EVar "trmcCellOrdinal") (EVar "isBuiltinList")) (EVar "prog")) (EVar "ctorName")))))) (DoLet false false (PVar "leadInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "a")))) (EVar "leadFields"))) (DoLet false false (PVar "placeholder") (EListLit (ELit (LString "i32.const 1")) (ELit (LString "ref.i31")))) (DoLet false false (PVar "buildCell") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "tag") (EVar "leadInstrs")) (EVar "placeholder")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct")))))) (DoLet false false (PVar "stashNew") (EBinOp "++" (EVar "buildCell") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0))))))) (DoLet false false (PVar "cellVal") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (ELit (LString "ref.as_non_null")))) (DoLet false false (PVar "linkSet") (EApp (EApp (EApp (EApp (EVar "wTrmcLinkParent") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorSet")) (EVar "cellVal"))) (DoLet false false (PVar "linkSeed") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcHeadL")) (ELit (LString "i32.const 0")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcFirstL")))) (DoLet false false (PVar "linkInstrs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcFirstL")) (ELit (LString "if"))) (EApp (EVar "indent") (EVar "linkSeed"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "linkSet"))) (EListLit (ELit (LString "end"))))) (DoLet false false (PVar "advance") (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcDestL"))) (EApp (EApp (EVar "wTrmcRecordDctor") (EVar "ctorSet")) (EVar "ctorName")))) (DoLet false false (PVar "argTemps") (EApp (EApp (EApp (EApp (EVar "wTrmcEmitArgsToTemps") (EVar "prog")) (EVar "env")) (EVar "args")) (ELit (LInt 1)))) (DoLet false false (PVar "storeSlots") (EApp (EApp (EApp (EVar "wTrmcStoreSlots") (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "listLen") (EVar "pslots")) (EApp (EVar "listLen") (EVar "args")))) (EVar "pslots"))) (EVar "args")) (ELit (LInt 1)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "stashNew") (EVar "linkInstrs")) (EVar "advance")) (EVar "argTemps")) (EVar "storeSlots")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "loopLbl")))))))
(DTypeSig false "emitWasmTrmcTailCall" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWasmTrmcTailCall" ((PVar "prog") (PVar "env") (PVar "pslots") (PVar "loopLbl") (PVar "e")) (EBlock (DoLet false false (PTuple PWild (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "e")) (EListLit))) (DoLet false false (PVar "argTemps") (EApp (EApp (EApp (EApp (EVar "wTrmcEmitArgsToTemps") (EVar "prog")) (EVar "env")) (EVar "args")) (ELit (LInt 0)))) (DoLet false false (PVar "storeSlots") (EApp (EApp (EApp (EVar "wTrmcStoreSlots") (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "listLen") (EVar "pslots")) (EApp (EVar "listLen") (EVar "args")))) (EVar "pslots"))) (EVar "args")) (ELit (LInt 0)))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "argTemps") (EVar "storeSlots")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "loopLbl")))))))
(DTypeSig false "emitWasmTrmcBase" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitWasmTrmcBase" ((PVar "prog") (PVar "env") (PVar "exitLbl") (PVar "e")) (EBlock (DoLet false false (PVar "valInstrs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "e"))) (DoExpr (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "trmc") (arm (PCon "WTrmcOn" PWild PWild PWild (PVar "ctorSet") (PVar "isBuiltinList") PWild PWild) () (EBlock (DoLet false false (PVar "storeBranch") (EApp (EApp (EApp (EApp (EVar "wTrmcLinkParent") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorSet")) (EVar "valInstrs"))) (DoLet false false (PVar "seedBranch") (EBinOp "++" (EVar "valInstrs") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcHeadL"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcFirstL")) (ELit (LString "if"))) (EApp (EVar "indent") (EVar "seedBranch"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "storeBranch"))) (EListLit (ELit (LString "end")) (EBinOp "++" (ELit (LString "br ")) (EVar "exitLbl"))))))) (arm (PCon "WTrmcOff") () (EBinOp "++" (EVar "valInstrs") (EListLit (ELit (LString "return")))))))))
(DTypeSig false "wTrmcEmitArgsToTemps" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wTrmcEmitArgsToTemps" ((PVar "prog") (PVar "env") (PVar "args") (PVar "base")) (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcArgsGo") (EVar "prog")) (EVar "env")) (EVar "args")) (EVar "base")) (ELit (LInt 0))))
(DTypeSig false "wTrmcArgsGo" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "wTrmcArgsGo" ((PVar "prog") (PVar "env") (PVar "xs0") (PVar "base") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "a") (PVar "rest")) (PVar "k")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "a")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "wTrmcTempL") (EBinOp "+" (EVar "base") (EVar "k")))))) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "k0"))))
(DTypeSig false "emitWDispSpineCons" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitWDispSpineCons" ((PVar "prog") (PVar "env") (PVar "root") (PVar "target") (PVar "heads") (PVar "routes") (PVar "args")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "h")) (EApp (EApp (EApp (EApp (EVar "emitWDispCell") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "h")))) (EVar "heads")) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispEdge") (EVar "prog")) (EVar "env")) (EVar "target")) (EVar "routes")) (EVar "args"))))
(DTypeSig false "emitWDispCell" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitWDispCell" ((PVar "prog") (PVar "env") (PVar "root") (PVar "head")) (EBlock (DoLet false false (PVar "cellStruct") (ELit (LString "C_Cons"))) (DoLet false false (PVar "tag") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "syntheticCtorOrdinal") (ELit (LString "Cons"))))))) (DoLet false false (PVar "headInstrs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "head"))) (DoLet false false (PVar "placeholder") (EListLit (ELit (LString "i32.const 1")) (ELit (LString "ref.i31")))) (DoLet false false (PVar "buildCell") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "tag") (EVar "headInstrs")) (EVar "placeholder")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct")))))) (DoLet false false (PVar "stashNew") (EBinOp "++" (EVar "buildCell") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0))))))) (DoLet false false (PVar "linkSeed") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EApp (EVar "wDispHeadL") (EVar "root"))) (ELit (LString "i32.const 0")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EApp (EVar "wDispFirstL") (EVar "root"))))) (DoLet false false (PVar "linkSet") (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispDestL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString ")"))) (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (ELit (LString "ref.as_non_null")) (EBinOp "++" (EBinOp "++" (ELit (LString "struct.set $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString " 2"))))) (DoLet false false (PVar "linkInstrs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispFirstL") (EVar "root"))) (ELit (LString "if"))) (EApp (EVar "indent") (EVar "linkSeed"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "linkSet"))) (EListLit (ELit (LString "end"))))) (DoLet false false (PVar "advance") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EApp (EVar "wDispDestL") (EVar "root"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "stashNew") (EVar "linkInstrs")) (EVar "advance")))))
(DTypeSig false "emitWDispBase" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWDispBase" ((PVar "prog") (PVar "env") (PVar "root") (PVar "members") (PVar "e")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "dispIsBaseLeaf") (EApp (EVar "canonFn") (EVar "prog"))) (EApp (EVar "progFnMemberW") (EVar "prog"))) (EApp (EVar "fnParamCountW") (EVar "prog"))) (EVar "members")) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "closeWDispDest") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (ELit (LString "a group call is left inside the loop that replaces it"))) (ELit (LString "0"))))))
(DTypeSig false "closeWDispDest" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closeWDispDest" ((PVar "prog") (PVar "env") (PVar "root") (PVar "e")) (EBlock (DoLet false false (PVar "valInstrs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "e"))) (DoLet false false (PVar "cellStruct") (ELit (LString "C_Cons"))) (DoLet false false (PVar "storeBranch") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispDestL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString ")")))) (EVar "valInstrs")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "struct.set $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString " 2")))))) (DoLet false false (PVar "seedBranch") (EBinOp "++" (EVar "valInstrs") (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EApp (EVar "wDispHeadL") (EVar "root")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispFirstL") (EVar "root"))) (ELit (LString "if"))) (EApp (EVar "indent") (EVar "seedBranch"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "storeBranch"))) (EListLit (ELit (LString "end")))) (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispHeadL") (EVar "root"))) (ELit (LString "ref.as_non_null")) (ELit (LString "return")))))))
(DTypeSig false "emitAppTail" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitAppTail" ((PVar "prog") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") PWild) (EApp (EVar "appParts") (EVar "app"))) (DoExpr (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EIf (EApp (EVar "isTailCall") (EVar "app")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDirectRawCallW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "args")) (EVar "True")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitAppRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "app")) (EListLit (ELit (LString "return"))))) (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f0") PWild) () (EIf (EApp (EVar "isRuntimeBoundHead") (EVar "f0")) (EMatch (EApp (EVar "fileBoundW") (EVar "app")) (arm (PCon "Some" (PTuple PWild (PVar "body") (PVar "kind"))) ((GBool (EBinOp "==" (EVar "kind") (EVar "execBoundKind")))) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "body"))) (arm (PCon "Some" (PTuple (PVar "g") (PVar "body") (PVar "mode"))) () (EBlock (DoLet false false (PVar "pushed") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "body")) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_file_bound_exit"))) (ELit (LInt 0))) (ELit (LString "return"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileBoundEnterW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "g")) (EVar "mode")) (EVar "False")) (EListLit (ELit (LString "if")))) (EApp (EVar "indent") (EVar "pushed"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "body")))) (EListLit (ELit (LString "end")) (ELit (LString "unreachable"))))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: a file bound requires a grant and a thunk"))))) (EIf (EBinOp "||" (EApp (EVar "isFallthroughSentinel") (EVar "f0")) (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "f0")) (ELit (LString "fallthrough")))) (EApp (EVar "ftSentinelInstrs") (EVar "f0")) (EApp (EApp (EApp (EVar "emitFlaggedAppW") (EVar "prog")) (EVar "env")) (EVar "app"))))) (arm PWild () (EApp (EApp (EApp (EVar "emitFlaggedAppW") (EVar "prog")) (EVar "env")) (EVar "app"))))))))
(DTypeSig false "emitFlaggedAppW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitFlaggedAppW" ((PVar "prog") (PVar "env") (PVar "app")) (EIf (EApp (EVar "isTailCall") (EVar "app")) (EApp (EApp (EApp (EVar "emitTailCallW") (EVar "prog")) (EVar "env")) (EVar "app")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitAppRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "app")) (EListLit (ELit (LString "return"))))))
(DTypeSig false "emitTailCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitTailCallW" ((PVar "prog") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f0") PWild) () (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "canonFn") (EVar "prog")) (EVar "f0"))) (DoExpr (EIf (EApp (EApp (EVar "envHas") (EVar "f0")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "args")) (EVar "CallTailW")) (EIf (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "f")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "app")) (EListLit (ELit (LString "return")))) (EIf (EApp (EApp (EVar "isFfiExternW") (EVar "prog")) (EVar "f")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFfiAppW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "f")) (EVar "args")) (EVar "CallTailW")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "f0") (EVar "siteSentinelName")) (EBinOp "&&" (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "f0")) (ELit (LString "ref"))) (EBinOp "==" (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0")) (ELit (LString "Ref"))))) (EApp (EApp (EVar "isRefSetW") (EVar "prog")) (EVar "f0"))) (EApp (EVar "isSome") (EApp (EApp (EVar "externFamilyW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0"))))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitAppRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "app")) (EListLit (ELit (LString "return")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "f")) (EApp (EVar "isExactCall") (EVar "mode"))) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "a")))) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "callOrJumpW") (EVar "prog")) (EVar "CallTailW")) (EApp (EVar "userFnW") (EVar "f"))) (EApp (EVar "listLen") (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "args")) (EVar "CallTailW")))))))))) (arm (PCon "CMethod" (PVar "name") (PVar "ev")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "name")) (EVar "ev")) (EVar "args")) (EVar "mode")) (EVar "CallTailW"))) (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "name")) (EVar "routes")) (EVar "args")) (EVar "mode")) (EVar "CallTailW"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "args")) (EVar "CallTailW")))))))
(DTypeSig false "emitBlockTail" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitBlockTail" ((PVar "prog") (PVar "env0") (PVar "ss0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "ex"))) (clause ((PVar "env") (PCons (PCon "CSExpr" (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "ex")) (EListLit (ELit (LString "drop")))) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")))) (clause ((PVar "env") (PCons (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitBlockBindingW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "recF")) (EVar "pat")) (EVar "ex"))) (DoExpr (EBinOp "++" (EVar "prefix") (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")))))) (clause ((PVar "env") (PCons (PCon "CSAssign" (PVar "x") (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "ex")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env")) (EVar "x"))))) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")))) (clause ((PVar "env") (PList)) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EApp (EVar "CLit") (EVar "LUnit")))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "ss0"))))
(DTypeSig false "emitClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitClosure" ((PVar "prog") (PVar "env") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "freshLamId") (EApp (EVar "progEmit") (EVar "prog")))) (DoLet false false (PVar "lamName") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WLambda")) (ELit (LString ""))) (EVar "n"))))) (DoLet false false (PVar "boundVars") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "envHas") (EVar "c")) (EVar "env")))) (EApp (EVar "dedup") (EApp (EApp (EVar "freeVars") (EVar "boundVars")) (EVar "body"))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLifted") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EApp (EVar "listLen") (EVar "pats")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLamDefine") (EVar "prog")) (EVar "lamName")) (EVar "pats")) (EVar "captured")) (EApp (EApp (EVar "envRestrict") (EVar "captured")) (EVar "env"))) (EVar "body")))) (DoExpr (EMatch (EVar "captured") (arm (PList) () (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "pats"))))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "c"))))) (EVar "captured"))) (EApp (EApp (EApp (EApp (EVar "closNewW") (EVar "prog")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EApp (EVar "listLen") (EVar "captured")))))))))
(DTypeSig false "emitLamDefine" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitLamDefine" ((PVar "outer") (PVar "lamName") (PVar "pats") (PVar "captured") (PVar "capEnv") (PVar "body")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "progInFn") (EVar "outer"))) (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoLet false false (PVar "synthPs") (EApp (EVar "synthWParams") (EVar "arity"))) (DoLet false false (PVar "capPrologue") (EApp (EApp (EVar "flatMap") (EApp (EVar "capLoadAt") (EVar "arity"))) (EApp (EVar "indexed") (EVar "captured")))) (DoLet false false (PVar "missLabel") (EApp (EApp (EVar "labelName") (EVar "WN.WClause")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "paramTests") (PVar "paramBinds") (PVar "bodyEnv")) (EApp (EApp (EApp (EApp (EApp (EVar "clausePatCodeEnv") (EVar "prog")) (EVar "capEnv")) (EVar "pats")) (EVar "synthPs")) (EVar "missLabel"))) (DoLet false false (PVar "patBoundVars") (EApp (EApp (EVar "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "bodyLocals") (EApp (EApp (EVar "filterList") (EApp (EVar "notIn") (EBinOp "++" (EVar "captured") (EVar "patBoundVars")))) (EApp (EVar "dedup") (EApp (EVar "collectExprLocals") (EVar "body"))))) (DoLet false false (PTuple (PVar "selfLocal") (PVar "setup")) (EApp (EApp (EVar "selfClosureW") (EVar "arity")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "captured"))))) (DoLet false false (PVar "localLines") (EBinOp "++" (EBinOp "++" (EVar "selfLocal") (EApp (EApp (EVar "map") (ELam ((PVar "l")) (EApp (EVar "localDeclRef") (EVar "l")))) (EBinOp "++" (EBinOp "++" (EVar "captured") (EVar "patBoundVars")) (EVar "bodyLocals")))) (EApp (EVar "codeParamLocalsW") (EVar "arity")))) (DoLet false false (PVar "bodyLines") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "bodyEnv")) (EVar "body"))) (DoLet false false (PVar "paramsAndBody") (EIf (EApp (EVar "isEmpty") (EVar "paramTests")) (EBinOp "++" (EVar "paramBinds") (EVar "bodyLines")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "missLabel"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EVar "paramTests") (EVar "paramBinds")) (EVar "bodyLines")))) (EListLit (ELit (LString "end")))) (EApp (EApp (EVar "wasmNonexhTrap") (EApp (EVar "progEmit") (EVar "prog"))) (ELit (LInt 0)))))) (DoLet false false (PVar "scratch") (EApp (EVar "scratchLocalDecls") (EVar "prog"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EBinOp "++" (EVar "localLines") (EVar "scratch")))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "setup") (EVar "capPrologue")) (EApp (EVar "codeParamLoadsW") (EVar "arity"))) (EVar "paramsAndBody")))) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "emitSelfRecLocalBind" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "emitSelfRecLocalBind" ((PVar "prog") (PVar "env") (PVar "x") (PVar "bid") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "gid") (EApp (EVar "freshLamId") (EApp (EVar "progEmit") (EVar "prog")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindLgFunctions") (EVar "prog")) (EVar "env")) (EVar "gid")) (EListLit (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "x")) (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))) (EVar "noDeclLoc")) (EVar "bid")))))))
(DTypeSig false "emitLetGroupWith" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitLetGroupWith" ((PVar "prog") (PVar "env") (PVar "d") (PVar "emitBody") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "gid") (EApp (EVar "freshLamId") (EApp (EVar "progEmit") (EVar "prog")))) (DoLet false false (PTuple (PVar "valBinds") (PVar "fnBinds")) (EApp (EApp (EVar "partition") (EVar "isValue")) (EVar "binds"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EVar "map") (EVar "bindName")) (EVar "fnBinds"))) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "names")))) (EApp (EApp (EVar "flatMap") (EVar "freeVarsOfBind")) (EVar "valBinds"))) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "wasm W9: unsupported let-group — a VALUE binding's right-hand side calls a sibling FUNCTION of the same group; the value must be computed before the group's closures are built (peer of the native emitter's knot-tying restriction)"))) (EBlock (DoLet false false (PVar "valInit") (EApp (EApp (EApp (EApp (EVar "emitLgValBinds") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "valBinds"))) (DoLet false false (PTuple (PVar "fnInit") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "bindLgFunctions") (EVar "prog")) (EApp (EApp (EVar "envBindGroups") (EVar "valBinds")) (EVar "env"))) (EVar "gid")) (EVar "fnBinds"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "valInit") (EVar "fnInit")) (EApp (EApp (EVar "emitBody") (EVar "scope")) (EVar "body")))))))))
(DTypeSig false "bindLgFunctions" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))
(DFunDef false "bindLgFunctions" ((PVar "prog") (PVar "env") (PVar "gid") (PVar "binds")) (EBlock (DoLet false false (PVar "cycles") (EApp (EApp (EVar "planLgCycles") (ELam ((PVar "x")) (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "env")))) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EVar "dedup") (EApp (EVar "freeVarsOfBind") (EVar "b")))))) (EVar "binds")))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "scope") (PCon "CBind" (PVar "name") (PVar "clauses") PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EVar "WD.envBindFunction") (EVar "name")) (EVar "bid")) (EApp (EVar "symNameW") (EApp (EApp (EVar "lgSymbol") (EVar "gid")) (EVar "name")))) (EApp (EVar "clauseArityOf") (EVar "clauses"))) (EVar "scope")))) (EVar "env")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "cycle")) (EApp (EApp (EVar "forEachU") (EApp (EApp (EApp (EVar "emitLgLifted") (EVar "prog")) (EVar "gid")) (EVar "bound"))) (EFieldAccess (EVar "cycle") "members")))) (EVar "cycles"))) (DoExpr (ETuple (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "installLgCycle") (EVar "prog")) (EVar "gid"))) (EVar "cycles")) (EVar "bound")))))
(DTypeSig false "installLgCycle" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "LgCycle") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "installLgCycle" ((PVar "prog") (PVar "gid") (PVar "cycle")) (EIf (EFieldAccess (EVar "cycle") "constant") (EApp (EApp (EVar "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "constLgClosure") (EVar "prog")) (EVar "gid")) (EApp (EVar "bindName") (EFieldAccess (EVar "m") "bind"))) (EApp (EVar "lgArity") (EVar "m"))))) (EFieldAccess (EVar "cycle") "members")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "buildLgClosure") (EVar "prog")) (EVar "gid"))) (EFieldAccess (EVar "cycle") "members")) (EApp (EApp (EVar "flatMap") (EVar "fillLgSlots")) (EFieldAccess (EVar "cycle") "members")))))
(DTypeSig false "constLgClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "constLgClosure" ((PVar "prog") (PVar "gid") (PVar "name") (PVar "arity")) (EBinOp "++" (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EApp (EApp (EVar "lgSymbol") (EVar "gid")) (EVar "name"))) (EVar "arity")) (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "name"))))))
(DTypeSig false "buildLgClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "LgMember") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "buildLgClosure" ((PVar "prog") (PVar "gid") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EFieldAccess (EVar "m") "bind"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "lgArity") (EVar "m"))))) (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EIf (EFieldAccess (EVar "c") "late") (ELit (LString "ref.null eq")) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EFieldAccess (EVar "c") "name")))))) (EFieldAccess (EVar "m") "captures"))) (EApp (EApp (EApp (EApp (EVar "closNewW") (EVar "prog")) (EApp (EApp (EVar "lgSymbol") (EVar "gid")) (EVar "name"))) (EApp (EVar "lgArity") (EVar "m"))) (EApp (EVar "listLen") (EFieldAccess (EVar "m") "captures")))) (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "name"))))))))
(DTypeSig false "fillLgSlots" (TyFun (TyCon "LgMember") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fillLgSlots" ((PVar "m")) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "c"))) (EIf (EFieldAccess (EVar "c") "late") (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EApp (EVar "bindName") (EFieldAccess (EVar "m") "bind")))) (ELit (LString "ref.cast (ref $clos)")) (ELit (LString "struct.get $clos $env")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EFieldAccess (EVar "c") "name"))) (ELit (LString "array.set $argarr"))) (EListLit)))) (EApp (EVar "indexed") (EFieldAccess (EVar "m") "captures"))))
(DTypeSig false "lgSymbol" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lgSymbol" ((PVar "gid") (PVar "name")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WGroup")) (EVar "name")) (EVar "gid")))))
(DTypeSig false "emitLgValBinds" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitLgValBinds" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "env") (PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild (PVar "bid")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "rhs")) (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "name"))))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "envBind") (EVar "name")) (EVar "bid")) (EVar "env"))) (EVar "rest")))) (clause ((PVar "env") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitLgLifted" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "Env") (TyFun (TyCon "LgMember") (TyCon "Unit"))))))
(DFunDef false "emitLgLifted" ((PVar "prog") (PVar "gid") (PVar "groupEnv") (PVar "m")) (EBlock (DoLet false false (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "bindLoc") PWild) (EFieldAccess (EVar "m") "bind")) (DoLet false false (PVar "lamName") (EApp (EApp (EVar "lgSymbol") (EVar "gid")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoLet false false (PVar "arity") (EApp (EVar "lgArity") (EVar "m"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "name"))) (EFieldAccess (EVar "m") "captures"))) (DoLet false false (PVar "siblings") (EBinOp "++" (EIf (EFieldAccess (EVar "m") "readsSelf") (EListLit (EVar "name")) (EListLit)) (EApp (EApp (EVar "map") (EVar "fst")) (EFieldAccess (EVar "m") "constants")))) (DoLet false false (PVar "params") (EApp (EVar "synthWParams") (EVar "arity"))) (DoLet false false (PVar "memberProg") (EBinOp "|>" (EBinOp "|>" (EVar "prog") (EApp (EApp (EApp (EVar "progForBinding") (EBinOp "++" (ELit (LString "lg:")) (EVar "name"))) (EVar "bindLoc")) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "bindLoc")))) (EApp (EApp (EApp (EVar "progWithSelfLoop") (EApp (EVar "symNameW") (EVar "lamName"))) (EVar "params")) (EVar "True")))) (DoLet false false (PVar "capPrologue") (EApp (EApp (EVar "flatMap") (EApp (EVar "capLoadAt") (EVar "arity"))) (EApp (EVar "indexed") (EVar "captured")))) (DoLet false false (PVar "selfPrologue") (EIf (EFieldAccess (EVar "m") "readsSelf") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiSelf")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "name")))) (EListLit))) (DoLet false false (PVar "constPrologue") (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "x") (PVar "xArity"))) (EApp (EApp (EApp (EApp (EVar "constLgClosure") (EVar "prog")) (EVar "gid")) (EVar "x")) (EVar "xArity")))) (EFieldAccess (EVar "m") "constants"))) (DoLet false false (PVar "bodyLines") (EApp (EApp (EApp (EApp (EVar "emitClausesW") (EVar "memberProg")) (EApp (EApp (EVar "envRestrict") (EBinOp "++" (EVar "captured") (EVar "siblings"))) (EVar "groupEnv"))) (EVar "params")) (EVar "clauses"))) (DoLet false false (PVar "boundLocals") (EApp (EVar "dedup") (EApp (EVar "clauseLocals") (EVar "clauses")))) (DoLet false false (PVar "bodyLocals") (EApp (EApp (EVar "filterList") (EApp (EVar "notIn") (EBinOp "++" (EVar "captured") (EVar "siblings")))) (EVar "boundLocals"))) (DoLet false false (PVar "closed") (EBinOp "++" (EBinOp "++" (EVar "capPrologue") (EVar "selfPrologue")) (EVar "constPrologue"))) (DoLet false false (PVar "rebinds") (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "contains") (EVar "x")) (EBinOp "++" (EVar "captured") (EVar "siblings"))))) (EVar "boundLocals"))) (DoLet false false (PTuple (PVar "selfLocal") (PVar "setup")) (EApp (EApp (EVar "selfClosureW") (EVar "arity")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "captured"))))) (DoLet false false (PVar "localLines") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "selfLocal") (EApp (EApp (EVar "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "(local $")) (EApp (EVar "gname") (EVar "n"))) (ELit (LString " (ref eq))"))))) (EVar "siblings"))) (EApp (EVar "codeParamLocalsW") (EVar "arity"))) (EApp (EApp (EVar "map") (EVar "localDeclRef")) (EBinOp "++" (EVar "captured") (EVar "bodyLocals")))) (EApp (EVar "scratchLocalDecls") (EVar "memberProg")))) (DoLet false false (PVar "def") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "localLines"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EVar "setup") (EApp (EVar "codeParamLoadsW") (EVar "arity"))) (EIf (EVar "rebinds") (EApp (EApp (EVar "selfLoopBodyW") (EVar "memberProg")) (EBinOp "++" (EVar "closed") (EVar "bodyLines"))) (EBinOp "++" (EVar "closed") (EApp (EApp (EVar "selfLoopBodyW") (EVar "memberProg")) (EVar "bodyLines"))))))) (EListLit (ELit (LString "  )"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLifted") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EVar "def")))))
(DTypeSig false "lgArity" (TyFun (TyCon "LgMember") (TyCon "Int")))
(DFunDef false "lgArity" ((PVar "m")) (EApp (EVar "clauseArityOf") (EApp (EVar "lgClauses") (EFieldAccess (EVar "m") "bind"))))
(DTypeSig false "lgClauses" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CClause"))))
(DFunDef false "lgClauses" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EVar "clauses"))
(DTypeSig false "freeVarsOfBind" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "freeVarsOfBind" ((PVar "b")) (EApp (EApp (EVar "freeVarsClauses") (EVar "omEmpty")) (EApp (EVar "lgClauses") (EVar "b"))))
(DTypeSig false "emitCtorConstruct" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitCtorConstruct" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ctor") (PVar "args")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))) (DoExpr (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "ctor")))) (ELit (LString "ref.i31"))) (EBlock (DoLet false false (PVar "tagField") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "ctor")))))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "tagField") (EVar "argInstrs")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor"))))))))))))
(DTypeSig false "emitTupleRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitTupleRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "es")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "es"))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "es"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 0"))) (EVar "argInstrs")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EApp (EVar "tupleCtorName") (EVar "n"))))))))))
(DTypeSig false "emitListRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitListRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "es")) (EBlock (DoLet false false (PVar "prefixes") (EApp (EApp (EVar "flatMap") (ELam ((PVar "x")) (EBinOp "++" (EListLit (ELit (LString "i32.const 0"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x"))))) (EVar "es"))) (DoLet false false (PVar "nilTerm") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "syntheticCtorOrdinal") (ELit (LString "Nil"))))) (ELit (LString "ref.i31")))) (DoLet false false (PVar "closers") (EApp (EApp (EVar "replicate") (EApp (EVar "listLen") (EVar "es"))) (ELit (LString "struct.new $C_Cons")))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "prefixes") (EVar "nilTerm")) (EVar "closers")))))
(DTypeSig false "emitRangeListRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitRangeListRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "lo") (PVar "hi") (PVar "incl")) (EBlock (DoLet false false (PVar "loI") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo"))) (DoLet false false (PVar "hiI") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hi"))) (DoLet false false (PVar "accL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rlacc")) (EVar "d"))) (DoLet false false (PVar "iL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rli")) (EVar "d"))) (DoLet false false (PVar "loL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rllo")) (EVar "d"))) (DoLet false false (PVar "adj") (EIf (EVar "incl") (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.add"))) (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "loI") (EVar "hiI")) (EVar "adj")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "loL")))) (EListLit (ELit (LString "i32.const 1")) (ELit (LString "ref.i31")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "accL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "loL")) (ELit (LString "i64.sub")) (ELit (LString "i64.const 1")) (ELit (LString "i64.sub")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "block ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRld")) (EVar "d"))) (EBinOp "++" (ELit (LString "loop ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRll")) (EVar "d"))))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.const 0")) (ELit (LString "i64.lt_s")) (EBinOp "++" (ELit (LString "br_if ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRld")) (EVar "d"))))) (EListLit (ELit (LString "i32.const 0")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "loL")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.add")) (EApp (EVar "boxIntW") (EVar "prog")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "accL")))) (EListLit (ELit (LString "struct.new $C_Cons")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "accL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.const 1")) (ELit (LString "i64.sub")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRll")) (EVar "d"))) (ELit (LString "end")) (ELit (LString "end")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "accL")))))))
(DTypeSig false "emitArrayCreateRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitArrayCreateRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "es")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "es"))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (EVar "newFixedMax")) (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "es")) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $arr ")) (EApp (EVar "intToString") (EVar "n"))))) (EBlock (DoLet false false (PVar "arrL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Raarr")) (EVar "d"))) (DoLet false true (PVar "copyPart") (ELam ((PVar "at")) (ELam ((PVar "part")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "part")))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "arrL")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "at")))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EVar "a")))) (EVar "part"))) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $arr ")) (EVar "m")) (ELit (LString "i32.const 0")) (EBinOp "++" (ELit (LString "i32.const ")) (EVar "m")) (ELit (LString "array.copy $arr $arr"))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "array.new $arr")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "arrL"))) (EApp (EApp (EVar "flatMap") (ELam ((PTuple (PVar "i") (PVar "part"))) (EApp (EApp (EVar "copyPart") (EBinOp "*" (EVar "i") (EVar "newFixedMax"))) (EVar "part")))) (EApp (EVar "indexed") (EApp (EApp (EVar "chunks") (EVar "newFixedMax")) (EVar "es"))))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "arrL")) (ELit (LString "ref.as_non_null"))))))))))
(DTypeSig false "newFixedMax" (TyCon "Int"))
(DFunDef false "newFixedMax" () (ELit (LInt 10000)))
(DTypeSig false "emitRangeArrayRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitRangeArrayRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "lo") (PVar "hi") (PVar "incl")) (EBlock (DoLet false false (PVar "loI") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo"))) (DoLet false false (PVar "hiI") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hi"))) (DoLet false false (PVar "arrL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Raarr")) (EVar "d"))) (DoLet false false (PVar "iL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rai")) (EVar "d"))) (DoLet false false (PVar "loL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Ralo")) (EVar "d"))) (DoLet false false (PVar "cntL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Racnt")) (EVar "d"))) (DoLet false false (PVar "adj") (EIf (EVar "incl") (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.add"))) (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "loI") (EVar "hiI")) (EVar "adj")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "cntL")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "loL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "loL")) (ELit (LString "i64.sub")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "cntL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (ELit (LString "i64.const 0")) (ELit (LString "i64.lt_s")) (ELit (LString "if")) (ELit (LString "i64.const 0")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "cntL")) (ELit (LString "end")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (ELit (LString "i64.const 2147483647")) (ELit (LString "i64.gt_s")) (ELit (LString "if")) (ELit (LString "i64.const 2147483647")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "cntL")) (ELit (LString "end")))) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (ELit (LString "i32.wrap_i64")) (ELit (LString "array.new $arr")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "arrL")))) (EListLit (ELit (LString "i32.const 0")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "block ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRad")) (EVar "d"))) (EBinOp "++" (ELit (LString "loop ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRal")) (EVar "d"))))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.extend_i32_u")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (ELit (LString "i64.ge_s")) (EBinOp "++" (ELit (LString "br_if ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRad")) (EVar "d"))))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "arrL")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "loL")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.extend_i32_u")) (ELit (LString "i64.add")) (EApp (EVar "boxIntW") (EVar "prog")))) (EListLit (ELit (LString "array.set $arr")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i32.const 1")) (ELit (LString "i32.add")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRal")) (EVar "d"))) (ELit (LString "end")) (ELit (LString "end")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "arrL")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "emitRecordRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitRecordRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "fields")) (EBlock (DoLet false false (PVar "tagField") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "name")))))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EVar "flatMap") (ELam ((PVar "f")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EVar "cFieldExpr") (EVar "f"))))) (EVar "fields"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "tagField") (EVar "argInstrs")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "name")))))))))
(DTypeSig false "emitFieldAccessRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitFieldAccessRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ex") (PVar "label") (PVar "recName") (PVar "ord")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "label") (ELit (LString "value"))) (EBinOp "<" (EVar "ord") (ELit (LInt 0)))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (ELit (LString "ref.cast (ref $refbox)")) (ELit (LString "struct.get $refbox 0")))) (EIf (EBinOp ">=" (EVar "ord") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "struct") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EApp (EApp (EVar "fieldReadStruct") (EVar "prog")) (EVar "recName")) (EVar "ord")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EVar "$core.display") (EVar "struct"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EVar "struct"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "ord") (ELit (LInt 1)))))) (ELit (LString ""))))))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "ref-mode: CFieldAccess on unknown field '")) (EVar "label")) (ELit (LString "' (no record ctor in the field-order table)")))))))
(DTypeSig false "emitRecordUpdateRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitRecordUpdateRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "recName") (PVar "base") (PVar "fields")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUpdateCopy") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "recName")) (EVar "base")) (EVar "fields")))
(DTypeSig false "emitVariantUpdateRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitVariantUpdateRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "con") (PVar "base") (PVar "fields")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUpdateCopy") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "con")) (EVar "base")) (EVar "fields")))
(DTypeSig false "emitUpdateCopy" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitUpdateCopy" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ctor") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "bL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rub")) (EVar "d"))) (DoLet false false (PVar "baseI") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "base")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor")))) (ELit (LString ")"))) (EBinOp "++" (ELit (LString "local.set ")) (EVar "bL"))))) (DoLet false false (PVar "tagField") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "ctor")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "baseI") (EVar "tagField")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "idx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "oneUpdateField") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ctor")) (EVar "bL")) (EVar "fields")) (EVar "idx")))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))))) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor")))))))))
(DTypeSig false "oneUpdateField" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "oneUpdateField" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ctor") (PVar "bL") (PVar "fields") (PVar "idx")) (EMatch (EApp (EApp (EVar "findUpdateExpr") (EVar "idx")) (EVar "fields")) (arm (PCon "Some" (PVar "ex")) () (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EVar "ex"))) (arm (PCon "None") () (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "bL")) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "idx") (ELit (LInt 1)))))) (ELit (LString "")))))))
(DTypeSig false "findUpdateExpr" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "Option") (TyCon "CExpr")))))
(DFunDef false "findUpdateExpr" (PWild (PList)) (EVar "None"))
(DFunDef false "findUpdateExpr" ((PVar "idx") (PCons (PCon "CField" PWild (PVar "o") (PVar "ex")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "o") (EVar "idx")) (EApp (EVar "Some") (EVar "ex")) (EApp (EApp (EVar "findUpdateExpr") (EVar "idx")) (EVar "rest"))))
(DData Private "MatchW" () ((variant "MatchW" (ConNamed (field "prog" (TyCon "Prog")) (field "env" (TyCon "Env")) (field "root" (TyApp (TyCon "List") (TyCon "String"))) (field "arms" (TyApp (TyCon "List") (TyCon "CArm"))) (field "exit" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "emitDecisionRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitDecisionRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "st") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "scrut"))) (DoLet false false (PVar "scrutL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WScratch")) (EVar "d"))) (DoLet false false (PVar "label") (EApp (EApp (EVar "labelName") (EVar "WN.WDecision")) (EVar "d"))) (DoLet false false (PVar "shared") (EApp (EApp (EApp (EVar "orArms") (EBinOp "++" (ELit (LString "$or")) (EApp (EVar "intToString") (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "arms")) (EVar "tree"))) (DoLet false false (PVar "m") (ERecordCreate "MatchW" ((fa "prog" (EApp (EApp (EVar "progWithOrBlocks") (EVar "shared")) (EVar "prog"))) (fa "env" (EVar "env")) (fa "root" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "scrutL")))) (fa "arms" (EVar "arms")) (fa "exit" (EApp (EVar "Some") (EVar "label")))))) (DoLet false false (PVar "treeCode") (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EListLit (EFieldAccess (EVar "m") "root"))) (EVar "tree"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "withOrBodies") (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "label")))) (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EApp (EApp (EVar "orBodyEnv") (EVar "env")) (EVar "a"))) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EFieldAccess (EVar "a") "oaBody")))) (EVar "treeCode")) (EVar "shared"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "st") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "scrutL")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "block ")) (EVar "label")) (ELit (LString " (result (ref eq))"))))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "end")))))))
(DTypeSig false "emitDecisionTail" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitDecisionTail" ((PVar "prog") (PVar "env") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "st") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "scrut"))) (DoLet false false (PVar "scrutL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WScratch")) (ELit (LInt 0)))) (DoLet false false (PVar "shared") (EApp (EApp (EApp (EVar "orArms") (ELit (LString "$ort"))) (EVar "arms")) (EVar "tree"))) (DoLet false false (PVar "m") (ERecordCreate "MatchW" ((fa "prog" (EApp (EApp (EVar "progWithOrBlocks") (EVar "shared")) (EVar "prog"))) (fa "env" (EVar "env")) (fa "root" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "scrutL")))) (fa "arms" (EVar "arms")) (fa "exit" (EVar "None"))))) (DoLet false false (PVar "treeCode") (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (ELit (LInt 1))) (EListLit (EFieldAccess (EVar "m") "root"))) (EVar "tree"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "st") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "scrutL")))) (EApp (EApp (EApp (EApp (EVar "withOrBodies") (EListLit (ELit (LString "unreachable")))) (ELam ((PVar "a")) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EApp (EApp (EVar "orBodyEnv") (EVar "env")) (EVar "a"))) (EFieldAccess (EVar "a") "oaBody")))) (EVar "treeCode")) (EVar "shared"))))))
(DTypeSig false "emitTreeW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitTreeW" ((PVar "m") (PVar "d")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CTFail" (PVar "fs"))) (EApp (EApp (EVar "wasmFailTrap") (EApp (EVar "progEmit") (EFieldAccess (EVar "m") "prog"))) (EVar "fs"))) (clause (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EApp (EApp (EVar "emitLeafW") (EVar "m")) (EVar "d")) (EVar "i"))) (clause ((PVar "occs") (PCon "CTGuard" (PVar "i") (PVar "fail"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitGuardArmW") (EVar "m")) (EVar "d")) (EVar "occs")) (EVar "i")) (EVar "fail"))) (clause ((PVar "occs") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "occs"))) (EVar "sub"))) (clause ((PVar "occs") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitSwitchW") (EVar "m")) (EVar "d")) (EVar "occs")) (EVar "branches")) (EVar "dft"))))) (EVar "go")))
(DTypeSig false "emitLeafW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitLeafW" ((PVar "m") (PVar "d") (PVar "i")) (EMatch (EApp (EApp (EApp (EVar "leafArm") (EFieldAccess (EVar "m") "prog")) (EFieldAccess (EVar "m") "arms")) (EVar "i")) (arm (PCon "Some" (PTuple (PVar "pat") PWild (PVar "body") (PVar "share"))) () (EBlock (DoLet false false (PTuple (PVar "binds") (PVar "env")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EFieldAccess (EVar "m") "prog")) (EFieldAccess (EVar "m") "env")) (EVar "pat")) (EFieldAccess (EVar "m") "root"))) (DoExpr (EBinOp "++" (EVar "binds") (EApp (EApp (EApp (EApp (EApp (EVar "armExitW") (EVar "m")) (EVar "env")) (EVar "d")) (EVar "body")) (EVar "share")))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EFieldAccess (EVar "m") "prog")) (ELit (LString "ref-mode: decision arm index out of range"))))))
(DTypeSig false "armExitW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "Option") (TyCon "OrArm")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "armExitW" (PWild PWild PWild PWild (PCon "Some" (PVar "shared"))) (EApp (EVar "orBlockExit") (EVar "shared")))
(DFunDef false "armExitW" ((PVar "m") (PVar "env") (PVar "d") (PVar "body") (PCon "None")) (EMatch (EFieldAccess (EVar "m") "exit") (arm (PCon "Some" (PVar "label")) () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EFieldAccess (EVar "m") "prog")) (EVar "env")) (EVar "d")) (EVar "body")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "label"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "emitRefTail") (EFieldAccess (EVar "m") "prog")) (EVar "env")) (EVar "body")))))
(DTypeSig false "emitGuardArmW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitGuardArmW" ((PVar "m") (PVar "d") (PVar "occs") (PVar "i") (PVar "fail")) (EMatch (EApp (EApp (EApp (EVar "leafArm") (EFieldAccess (EVar "m") "prog")) (EFieldAccess (EVar "m") "arms")) (EVar "i")) (arm (PCon "Some" (PTuple (PVar "pat") (PVar "guards") (PVar "body") (PVar "share"))) () (EBlock (DoLet false false (PVar "family") (EMatch (EFieldAccess (EVar "m") "exit") (arm (PCon "Some" PWild) () (EVar "WN.WGuardValue")) (arm (PCon "None") () (EVar "WN.WGuardTail")))) (DoLet false false (PVar "label") (EApp (EApp (EVar "labelName") (EVar "family")) (EVar "d"))) (DoLet false false (PTuple (PVar "tests") (PVar "binds") (PVar "patEnv")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EFieldAccess (EVar "m") "prog")) (EVar "pat")) (EFieldAccess (EVar "m") "root")) (EVar "label")) (EFieldAccess (EVar "m") "env"))) (DoLet false false (PTuple (PVar "guardCode") (PVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "emitGuardChainRef") (EFieldAccess (EVar "m") "prog")) (EVar "patEnv")) (EVar "d")) (EVar "label")) (EVar "guards"))) (DoLet false false (PVar "armCode") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "label"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "tests") (EVar "binds")) (EVar "guardCode")) (EApp (EApp (EApp (EApp (EApp (EVar "armExitW") (EVar "m")) (EVar "env")) (EVar "d")) (EVar "body")) (EVar "share"))))) (EListLit (ELit (LString "end"))))) (DoExpr (EBinOp "++" (EVar "armCode") (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "occs")) (EVar "fail")))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EFieldAccess (EVar "m") "prog")) (ELit (LString "ref-mode: guarded arm index out of range"))))))
(DTypeSig false "emitGuardChainRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "emitGuardChainRef" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "label")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList)) (ETuple (EListLit) (EVar "env"))) (clause ((PVar "env") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PVar "check") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "g")) (EListLit (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "label"))))) (DoLet false false (PTuple (PVar "more") (PVar "env2")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EVar "check") (EVar "more")) (EVar "env2"))))) (clause ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PVar "sv") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WGuard")) (ELit (LInt 0)))) (DoLet false false (PVar "rhs") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "sv"))))) (DoLet false false (PTuple (PVar "tests") (PVar "binds") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "p")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "sv")))) (EVar "label")) (EVar "env"))) (DoLet false false (PTuple (PVar "more") (PVar "env3")) (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "rhs") (EVar "tests")) (EVar "binds")) (EVar "more")) (EVar "env3"))))))) (EApp (EVar "go") (EVar "env0"))))
(DTypeSig false "emitSwitchW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PList) PWild (PVar "dft")) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EListLit)) (EVar "dft")))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PCons PWild (PVar "rest")) (PList) (PVar "dft")) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "rest")) (EVar "dft")))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PCons (PVar "foc") (PVar "rest")) (PAs "branches" (PCons (PCon "CTBranch" (PCon "HLit" PWild) PWild) PWild)) (PVar "dft")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLitSwitchW") (EVar "m")) (EVar "d")) (EVar "foc")) (EVar "rest")) (EVar "branches")) (EVar "dft")))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PCons PWild (PVar "rest")) (PCons (PCon "CTBranch" (PCon "HUnit") (PVar "sub")) PWild) PWild) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "rest")) (EVar "sub")))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PCons (PVar "foc") (PVar "rest")) (PAs "branches" (PCons (PCon "CTBranch" (PVar "h") PWild) PWild)) (PVar "dft")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConSwitchW") (EVar "m")) (EVar "d")) (EVar "foc")) (EVar "rest")) (EVar "branches")) (EVar "dft"))) (arm (PCon "None") () (EApp (EApp (EVar "gapLP") (EFieldAccess (EVar "m") "prog")) (ELit (LString "ref-mode: unsupported switch head (constructor / int-literal / unit only)"))))))
(DTypeSig false "emitConSwitchW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitConSwitchW" ((PVar "m") (PVar "d") (PVar "foc") (PVar "rest") (PVar "branches") (PVar "dft")) (EBlock (DoLet false false (PVar "ty") (EApp (EApp (EVar "switchTypeName") (EFieldAccess (EVar "m") "prog")) (EVar "branches"))) (DoLet false false (PVar "nOrd") (EApp (EApp (EVar "typeCtorCount") (EFieldAccess (EVar "m") "prog")) (EVar "ty"))) (DoLet false false (PVar "sv") (EApp (EApp (EApp (EVar "scratchLocal") (EFieldAccess (EVar "m") "prog")) (EVar "WN.WScratch")) (EVar "d"))) (DoLet false false (PVar "svRead") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "sv")))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "conSwitchSlots") (EApp (EApp (EVar "branchOrdMapW") (EFieldAccess (EVar "m") "prog")) (EVar "branches"))) (EVar "nOrd"))) (DoLet false true (PVar "slotBody") (ELam ((PTuple PWild (PCon "CTBranch" (PVar "h") (PVar "sub")))) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "++" (EApp (EApp (EApp (EVar "switchFieldOccs") (EFieldAccess (EVar "m") "prog")) (EVar "svRead")) (EVar "h")) (EVar "rest"))) (EVar "sub")))) (DoLet false false (PVar "family") (EMatch (EFieldAccess (EVar "m") "exit") (arm (PCon "Some" PWild) () (EVar "WN.WSwitch")) (arm (PCon "None") () (EVar "WN.WSwitchTail")))) (DoLet false false (PVar "tower") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "conSwitchOpen") (EFieldAccess (EVar "m") "prog")) (EVar "family")) (EVar "svRead")) (EVar "ty")) (EVar "d")) (EVar "nOrd")) (EVar "slots")) (arm (PCon "None") () (EApp (EApp (EVar "flatMap") (EVar "slotBody")) (EVar "slots"))) (arm (PCon "Some" (PVar "open")) () (EBinOp "++" (EBinOp "++" (EVar "open") (EApp (EVar "conSwitchBodies") (EApp (EApp (EVar "map") (EVar "slotBody")) (EVar "slots")))) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EVar "rest")) (EVar "dft")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "foc") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "sv")))) (EVar "tower")))))
(DTypeSig false "emitLitSwitchW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitLitSwitchW" ((PVar "m") (PVar "d") (PVar "foc") (PVar "rest") (PVar "branches0") (PVar "dft")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "depth")) (EApp (EApp (EVar "indentBy") (EVar "depth")) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "rest")) (EVar "dft")))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PVar "lit")) (PVar "sub")) (PVar "more")) (PVar "depth")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "indentBy") (EVar "depth")) (EBinOp "++" (EApp (EApp (EApp (EVar "litTestW") (EFieldAccess (EVar "m") "prog")) (EVar "foc")) (EVar "lit")) (EListLit (ELit (LString "if"))))) (EApp (EApp (EVar "indentBy") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "rest")) (EVar "sub")))) (EApp (EApp (EVar "indentBy") (EVar "depth")) (EListLit (ELit (LString "else"))))) (EApp (EApp (EVar "go") (EVar "more")) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (EApp (EApp (EVar "indentBy") (EVar "depth")) (EListLit (ELit (LString "end")) (ELit (LString "unreachable")))))) (clause (PWild PWild) (EApp (EApp (EVar "gapLP") (EFieldAccess (EVar "m") "prog")) (ELit (LString "ref-mode: unexpected literal switch head")))))) (EApp (EApp (EVar "go") (EVar "branches0")) (ELit (LInt 0)))))
(DTypeSig false "litTestW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Lit") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "litTestW" ((PVar "prog") (PVar "foc") (PCon "LInt" (PVar "k"))) (EBinOp "++" (EVar "foc") (EListLit (EApp (EVar "unboxIntW") (EVar "prog")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "k"))) (ELit (LString "i64.eq")))))
(DFunDef false "litTestW" (PWild (PVar "foc") (PCon "LChar" (PVar "c"))) (EBinOp "++" (EVar "foc") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c")))))) (ELit (LString "i32.eq")))))
(DFunDef false "litTestW" ((PVar "prog") (PVar "foc") (PCon "LString" (PVar "s"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "foc") (EListLit (ELit (LString "ref.cast (ref $str)")))) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LString") (EVar "s")))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_eq"))) (ELit (LInt 2))))))
(DFunDef false "litTestW" (PWild (PVar "foc") (PCon "LFloat" (PVar "f"))) (EBinOp "++" (EBinOp "++" (EVar "foc") (EApp (EVar "floatLitOperands") (EVar "f"))) (EListLit (ELit (LString "f64.eq")))))
(DFunDef false "litTestW" ((PVar "prog") PWild PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "ref-mode: unexpected literal switch head"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "WasmRepr" true) (mem "WasmValue" true) (mem "physicalType" false) (mem "valueLines" false) (mem "valueRepr" false))))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "JsImport" true) (mem "envBindUnstamped" false) (mem "envEmpty" false) (mem "envHas" false) (mem "envRestrict" false) (mem "exprHasFallthrough" false) (mem "isCmpOp" false) (mem "paramEnvOver" false))))
(DUse false (UseAlias ("backend" "wasm_demand") "WD"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" true) (mem "clauseArityOf" false) (mem "consTailArgs" false) (mem "ctorTailIsCons" false) (mem "ctorTailLeadFields" false) (mem "ctorTailName" false) (mem "dispCallee" false) (mem "dispIsBaseLeaf" false) (mem "dispSaturates" false) (mem "flattenApp" false) (mem "freeVars" false) (mem "freeVarsClauses" false) (mem "isCtorTail" false) (mem "isSelfSatApp" false) (mem "selfFree" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false) (mem "patBinders" false))))
(DUse false (UseGroup ("ir" "let_group") ((mem "isValue" false))))
(DUse false (UseGroup ("backend" "wasm_let_groups") ((mem "LgCycle" true) (mem "LgMember" true) (mem "planLgCycles" false))))
(DUse false (UseGroup ("backend" "emit_target") ((mem "Backend" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "BinderId" true) (mem "Lit" true) (mem "Loc" true) (mem "Pat" true) (mem "Route" true) (mem "isTaggedFixedHead" false) (mem "noBinderId" false) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "extern_lower") ((mem "externRuntimeKey" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CClause" true) (mem "CExpr" true) (mem "CField" true) (mem "CGuard" true) (mem "CHead" true) (mem "CStmt" true) (mem "CTBranch" true) (mem "CTree" true) (mem "CallMode" true) (mem "MethodEvidence" true) (mem "instanceWord" false) (mem "intNumKey" false) (mem "intNumTestName" false) (mem "isRuntimeBoundHead" false) (mem "siteSentinelName" false))))
(DUse false (UseGroup ("list") ((mem "chunks" false) (mem "drop" false) (mem "indexed" false) (mem "partition" false) (mem "range" false) (mem "replicate" false))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "WasmFamily" true))))
(DUse false (UseGroup ("backend" "core_validate") ((mem "isUnprovidedOn" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "anyList" false) (mem "contains" false) (mem "dedup" false) (mem "filterList" false) (mem "listLen" false) (mem "startsWith" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "callModeFor" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "dictTag" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "EmitPlan" true) (mem "MethodSlot" true) (mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "appParts" false) (mem "appSourceLoc" false) (mem "forEachU" false) (mem "isExactCall" false) (mem "isFallthroughSentinel" false) (mem "isTailCall" false) (mem "labelFallthrough" false) (mem "siteLiteralLoc" false))))
(DUse false (UseGroup ("backend" "wasm_text_coverage") ((mem "isCheckedCall" false))))
(DUse false (UseGroup ("backend" "wasm_preamble_text") ((mem "textWords" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "indent" false) (mem "indentBy" false) (mem "labelName" false) (mem "symNameW" false) (mem "syntheticLocalName" false) (mem "userFnW" false) (mem "userGlobalW" false) (mem "wrapperW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "implEntrySymW" false) (mem "staticEntryDictRoutesW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "allPlainParams" false) (mem "capLoadAt" false) (mem "codeHeadW" false) (mem "codeParamLoadsW" false) (mem "codeParamLocalsW" false) (mem "codeShapeW" false) (mem "selfClosureW" false) (mem "synthParams" false) (mem "synthWParams" false) (mem "syntheticEnv" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "freshLamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_or_arms") ((mem "OrArm" true) (mem "orArms" false) (mem "orBlockExit" false) (mem "orBodyEnv" false) (mem "withOrBodies" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "FnCtx" true) (mem "Prog" true) (mem "SelfLoopW" true) (mem "WDispCtx" true) (mem "WTrmcCtx" true) (mem "WasmProgramIndex" true) (mem "canonFn" false) (mem "cexprIsFloat" false) (mem "definedArityW" false) (mem "fnParamCountW" false) (mem "implForWSite" false) (mem "leafArm" false) (mem "methodValueArityW" false) (mem "progBinding" false) (mem "progEmit" false) (mem "progFnCtx" false) (mem "progFnMemberW" false) (mem "progForBinding" false) (mem "progInFn" false) (mem "progIndex" false) (mem "progValMemberW" false) (mem "progWithOrBlocks" false) (mem "progWithSelfLoop" false) (mem "rawProgramW" false) (mem "stampedAppW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "ctag" false) (mem "gapLP" false) (mem "missLP" false) (mem "missOr" false) (mem "unprovidedExternW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "globalW" false) (mem "noteFuncRef" false) (mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "applyLocalW" false) (mem "applyPackedW" false) (mem "applyW" false) (mem "boxIntW" false) (mem "callFnW" false) (mem "callOrJumpW" false) (mem "endValueW" false) (mem "rtCallW" false) (mem "selfLoopBodyW" false) (mem "unboxIntW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "constantLinesW" false) (mem "hoistConstW" false) (mem "staticOpOk" false) (mem "wConstClos" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lifted") ((mem "addLifted" false) (mem "addLiftedNamed" false) (mem "closNewW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_ctors") ((mem "conHeadInfo" false) (mem "ctorArity" false) (mem "ctorOrdinal" false) (mem "ctorStructName" false) (mem "fieldReadStruct" false) (mem "isCtor" false) (mem "switchTypeName" false) (mem "syntheticCtorOrdinal" false) (mem "tupleCtorName" false) (mem "typeCtorCount" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "cFieldExpr" false) (mem "clauseLocals" false) (mem "collectExprLocals" false) (mem "divrLocal" false) (mem "fileBoundW" false) (mem "localDeclRef" false) (mem "localTargetW" false) (mem "maxIndexAt" false) (mem "mintLocalW" false) (mem "notIn" false) (mem "projLocalName" false) (mem "scratchLocal" false) (mem "scratchLocalDecls" false))))
(DUse false (UseGroup ("backend" "wasm_emit_literals") ((mem "emitLitI32" false) (mem "emitLitRef" false) (mem "floatLitOperands" false) (mem "strBytesW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_traps") ((mem "emitDivZeroGuard" false) (mem "siteLocInstrs" false) (mem "sitePackedW" false) (mem "trapOperands" false) (mem "trapWordInstr" false) (mem "wasmFailTrap" false) (mem "wasmNonexhTrap" false) (mem "wasmTrapBytes" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prim") ((mem "binBranchW" false) (mem "binOpReprW" false) (mem "fixedWidthWrapW" false) (mem "i32OrW" false) (mem "intChkCall" false) (mem "intChkNegCall" false) (mem "intOpCanOverflow" false) (mem "normInt64" false) (mem "safeDivisorW" false) (mem "unboxI64W" false) (mem "unboxU64W" false) (mem "unboxedW" false) (mem "valueArithName" false) (mem "valueRelName" false) (mem "wasmBinOp32" false) (mem "wasmBinOp64" false) (mem "wasmFloatArith" false) (mem "wasmFloatCmp" false) (mem "wasmU64Op" false))))
(DUse false (UseGroup ("backend" "wasm_emit_dicts") ((mem "callSlotW" false) (mem "isDictRouteW" false) (mem "missesArity" false) (mem "routeWitnesses" false) (mem "slotArityW" false) (mem "slotFieldW" false) (mem "slotIndexW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_switch") ((mem "branchOrdMapW" false) (mem "conSwitchBodies" false) (mem "conSwitchOpen" false) (mem "conSwitchSlots" false) (mem "switchFieldOccs" false))))
(DUse false (UseGroup ("backend" "wasm_emit_pattern") ((mem "bindParamAliases" false) (mem "bindPatRef" false) (mem "clausePatCodeEnv" false) (mem "envBind" false) (mem "patTestBind" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_call") ((mem "ExternCallW" true) (mem "OperandW" true) (mem "unitW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_strings") ((mem "stringExternW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_scalars") ((mem "scalarExternW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_host") ((mem "hostExternW" false) (mem "indexTrapW" false) (mem "messageTrapW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_extern_arrays") ((mem "arrayExternW" false) (mem "byteBlockExternW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_externs") ((mem "emitFfiEtaW" false) (mem "externDisplayW" false) (mem "externFamilyW" false) (mem "hasFamilyW" false) (mem "isFfiExternW" false) (mem "isRefSetW" false) (mem "isWasmEtaExtern" false) (mem "jsImportForW" false) (mem "jsffiWrapperW" false) (mem "runtimeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_tmc") ((mem "emitFtSentinel" false) (mem "ftSentinelInstrs" false) (mem "isWDispWrapper" false) (mem "isWTrmcWrapper" false) (mem "trmcCellOrdinal" false) (mem "trmcCellStruct" false) (mem "wDispDestL" false) (mem "wDispEdgeTarget" false) (mem "wDispFirstL" false) (mem "wDispHeadL" false) (mem "wDispLoopName" false) (mem "wDispSpineParts" false) (mem "wTrmcDestL" false) (mem "wTrmcFirstL" false) (mem "wTrmcHeadL" false) (mem "wTrmcLinkParent" false) (mem "wTrmcRecordDctor" false) (mem "wTrmcStoreSlots" false) (mem "wTrmcTempL" false))))
(DTypeSig false "emitFfiAppW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitFfiAppW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "hd") (PVar "name") (PVar "args") (PVar "end")) (EMatch (EApp (EApp (EVar "jsImportForW") (EVar "prog")) (EVar "name")) (arm (PCon "Err" (PVar "gap")) () (EVar "gap")) (arm (PCon "Ok" (PVar "imp")) () (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EApp (EVar "listLen") (EFieldAccess (EVar "imp") "params"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args")) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "end")) (EApp (EApp (EVar "jsffiWrapperW") (EVar "prog")) (EVar "imp"))) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "end"))))))
(DTypeSig false "emitStaticRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitStaticRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "x")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "inStatic")) (EVar "True"))) (DoLet false false (PVar "ins") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x"))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "emit") "inStatic")) (EVar "False"))) (DoExpr (EIf (EApp (EApp (EDictApp "all") (EVar "staticOpOk")) (EVar "ins")) (EApp (EApp (EApp (EVar "hoistConstW") (EVar "prog")) (ELit (LString "eq"))) (EApp (EVar "constantLinesW") (EVar "ins"))) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "i")) (EApp (EApp (EVar "startsWith") (ELit (LString "array.new_fixed $u8arr"))) (EVar "i")))) (EVar "ins")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EVar "ins"))))))
(DTypeSig false "execBoundKind" (TyCon "Int"))
(DFunDef false "execBoundKind" () (ELit (LInt 2)))
(DTypeSig false "fileBoundEnterW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "fileBoundEnterW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "g") (PVar "mode") (PVar "keep")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "g")) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_push_grant"))) (ELit (LInt 1))) (EBinOp "++" (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "mode")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "$core.display") (EIf (EVar "keep") (ELit (LString "1")) (ELit (LString "0"))))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_file_bound_enter"))) (ELit (LInt 2))))))
(DTypeSig true "programReprW" (TyFun (TyCon "Prog") (TyCon "WasmRepr")))
(DFunDef false "programReprW" ((PVar "prog")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EVar "WInt63") (EVar "WBoxEq")))
(DTypeSig false "programValueW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "WasmValue"))))
(DFunDef false "programValueW" ((PVar "prog") (PVar "lines")) (EApp (EApp (EVar "WasmValue") (EApp (EVar "programReprW") (EVar "prog"))) (EVar "lines")))
(DTypeSig false "prependValueW" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "WasmValue") (TyCon "WasmValue"))))
(DFunDef false "prependValueW" ((PVar "prefix") (PCon "WasmValue" (PVar "repr") (PVar "lines"))) (EApp (EApp (EVar "WasmValue") (EVar "repr")) (EBinOp "++" (EVar "prefix") (EVar "lines"))))
(DTypeSig false "emitCondW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitCondW" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CLit" (PCon "LBool" (PVar "b")))) (EListLit (EIf (EVar "b") (ELit (LString "i32.const 1")) (ELit (LString "i32.const 0"))))) (clause ((PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EIf (EApp (EVar "isCmpOp") (EVar "op")) (EApp (EApp (EApp (EApp (EVar "compareI32W") (EVar "prog")) (EVar "env")) (EVar "d")) (ERecordCreate "BinopW" ((fa "op" (EVar "op")) (fa "l" (EVar "l")) (fa "r" (EVar "r")) (fa "tag" (EVar "tag")) (fa "loc" (EVar "loc"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "go") (EVar "env")) (EVar "c")) (EListLit (ELit (LString "if (result i32)")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (EListLit (ELit (LString "end"))))) (clause ((PVar "env") (PVar "e")) (EApp (EApp (EVar "i32OrW") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")))))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env0")) (EVar "d")) (EVar "e0")) (EListLit (ELit (LString "i64.const 0")) (ELit (LString "i64.ne")))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "e0")))))
(DTypeSig false "emitIntRawW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitIntRawW" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "e0")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CLit" (PCon "LInt" (PVar "n")))) (EListLit (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "n"))))) (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "c")) (EListLit (ELit (LString "if (result i64)")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (EListLit (ELit (LString "end"))))) (clause ((PVar "env") (PVar "e")) (EApp (EApp (EApp (EVar "unboxedW") (ELam ((PTuple (PVar "box") (PVar "before"))) (EIf (EApp (EApp (EVar "isCheckedCall") (ELit (LString "mdk_box_int"))) (EVar "box")) (EApp (EVar "Some") (EListLit)) (EIf (EBinOp "&&" (EBinOp "==" (EVar "box") (ELit (LString "ref.i31"))) (EBinOp "==" (EVar "before") (ELit (LString "array.len")))) (EApp (EVar "Some") (EListLit (ELit (LString "i64.extend_i32_u")))) (EVar "None"))))) (EListLit (EApp (EVar "unboxIntW") (EVar "prog")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")))))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env0")) (EVar "d")) (EVar "e0")) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "e0")))))
(DTypeSig false "emitIndexW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitIndexW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "e")) (EApp (EApp (EVar "i32OrW") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_s")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e"))))
(DTypeSig false "emitFloatRawW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitFloatRawW" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "e0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "c")) (EListLit (ELit (LString "if (result f64)")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "t")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EVar "go") (EVar "env")) (EVar "f")))) (EListLit (ELit (LString "end"))))) (clause ((PVar "env") (PVar "e")) (EApp (EApp (EApp (EVar "unboxedW") (ELam ((PTuple (PVar "box") PWild)) (EIf (EBinOp "==" (EVar "box") (ELit (LString "struct.new $float"))) (EApp (EVar "Some") (EListLit)) (EVar "None")))) (EListLit (ELit (LString "ref.cast (ref $float)")) (ELit (LString "struct.get $float 0")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "e0"))))
(DTypeSig true "emitClausesW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyApp (TyCon "List") (TyCon "CClause")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitClausesW" ((PVar "prog") (PVar "base") (PVar "params") (PList (PCon "CClause" (PVar "pats") (PVar "body")))) (EIf (EBinOp "&&" (EApp (EVar "allPlainParams") (EVar "pats")) (EApp (EVar "not") (EApp (EVar "exprHasFallthrough") (EVar "body")))) (EBlock (DoLet false false (PVar "aliases") (EApp (EApp (EApp (EVar "bindParamAliases") (EVar "prog")) (EVar "pats")) (EVar "params"))) (DoExpr (EBinOp "++" (EVar "aliases") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EApp (EApp (EVar "paramEnvOver") (EVar "pats")) (EVar "base"))) (EVar "body"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "emitClausesW" ((PVar "prog") (PVar "base") (PVar "params") (PVar "clauses")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EApp (EApp (EVar "wasmNonexhTrap") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "site"))) (clause ((PCons (PCon "CClause" (PVar "pats") (PVar "body")) (PVar "rest")) (PVar "i")) (EBlock (DoLet false false (PVar "label") (EApp (EApp (EVar "labelName") (EVar "WN.WClause")) (EVar "i"))) (DoLet false false (PTuple (PVar "tests") (PVar "binds") (PVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "clausePatCodeEnv") (EVar "prog")) (EVar "base")) (EVar "pats")) (EVar "params")) (EVar "label"))) (DoLet false false (PVar "labelled") (EApp (EApp (EVar "labelFallthrough") (EVar "body")) (EVar "label"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "label"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EVar "tests") (EVar "binds")) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "labelled"))))) (EListLit (ELit (LString "end")))) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (EVar "clauses")) (ELit (LInt 0)))))
(DTypeSig false "emitMethodRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "emitMethodRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "ev") (PVar "args") (PVar "mode") (PVar "end")) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" PWild PWild PWild PWild) ((GBool (EApp (EVar "missesArity") (EVar "mode")))) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodValueRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev"))) (DoExpr (EIf (EBinOp "<=" (EApp (EApp (EVar "methodValueArityW") (EVar "prog")) (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLateHeadApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "head")) (EVar "args")) (EVar "end")) (EBinOp "++" (EBinOp "++" (EVar "head") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "end")) (EApp (EVar "listLen") (EVar "args")))))))) (arm (PCon "RKey" PWild PWild PWild PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodRKeyCallRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "args")) (EVar "end"))) (arm (PCon "RDict" (PVar "dict")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRoutedRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "dict")) (EVar "args")) (EVar "end"))) (arm (PCon "RDictFwd" (PVar "dict")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRoutedRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "dict")) (EVar "args")) (EVar "end"))) (arm (PAs "route" (PCon "RProj" (PVar "r") (PVar "path"))) () (EBlock (DoLet false false (PVar "dict") (EApp (EApp (EVar "projLocalName") (EVar "r")) (EVar "path"))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EListLit (EVar "route"))) (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "dict"))))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRoutedRef") (EVar "prog")) (EApp (EApp (EVar "envBindUnstamped") (EVar "dict")) (EVar "env"))) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "dict")) (EVar "args")) (EVar "end")))))) (arm (PCon "RNone") () (EBinOp "++" (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: RNone arg-tag dispatch for '")) (EVar "name")) (ELit (LString "' is out of slice")))) (EApp (EVar "endValueW") (EVar "end")))) (arm (PCon "RScalar" PWild) () (EBinOp "++" (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: RScalar route for method '")) (EVar "name")) (ELit (LString "' is out of slice")))) (EApp (EVar "endValueW") (EVar "end"))))))
(DTypeSig false "emitMethodRKeyCallRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitMethodRKeyCallRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "ev") (PVar "args") (PVar "end")) (EBlock (DoLet false false (PVar "tag") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "instanceWord") (EFieldAccess (EVar "ev") "meDispatch")))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "implForWSite") (EVar "prog")) (EVar "name")) (EFieldAccess (EVar "ev") "meIface")) (EVar "tag")) (EFieldAccess (EVar "ev") "meArity")) (arm (PCon "Some" (PVar "entry")) () (EBlock (DoLet false false (PVar "kept") (EApp (EApp (EVar "staticEntryDictRoutesW") (EVar "entry")) (EVar "ev"))) (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EVar "kept"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "words") (EVar "argInstrs")) (EApp (EApp (EApp (EApp (EVar "callOrJumpW") (EVar "prog")) (EVar "end")) (EApp (EApp (EVar "implEntrySymW") (EVar "name")) (EVar "entry"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "kept")) (EApp (EVar "listLen") (EVar "args")))))))) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "wasm layer-15: no impl of method '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' for instance '"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "'")))) (EApp (EVar "endValueW") (EVar "end"))))))))
(DTypeSig false "emitDictRoutedRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "emitDictRoutedRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "ev") (PVar "dict") (PVar "args") (PVar "end")) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "methodTables")) (EFieldAccess (EVar "ev") "meIface"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "slotIndexW") (EVar "name")) (ELit (LInt 0))) (EVar "slots")) (arm (PCon "None") () (EBinOp "++" (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: method '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is not a slot of interface '"))) (EApp (EVar "$core.display") (EFieldAccess (EVar "ev") "meIface"))) (ELit (LString "'")))) (EApp (EVar "endValueW") (EVar "end")))) (arm (PCon "Some" (PTuple (PVar "i") (PVar "slot"))) () (EIf (EApp (EApp (EVar "envHas") (EVar "dict")) (EVar "env")) (EBlock (DoLet false false (PVar "operands") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "dict")))) (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EFieldAccess (EVar "ev") "meContext"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args")))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EFieldAccess (EVar "slot") "valueArity")) (EBinOp "++" (EBinOp "++" (EVar "operands") (EApp (EApp (EApp (EApp (EVar "slotFieldW") (EVar "dict")) (ELit (LInt 2))) (ELit (LString "$slotarr"))) (EVar "i"))) (EApp (EApp (EApp (EVar "callSlotW") (EVar "prog")) (EApp (EVar "slotArityW") (EVar "slot"))) (EVar "end"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "slotFieldW") (EVar "dict")) (ELit (LInt 3))) (ELit (LString "$dictarr"))) (EVar "i")) (EVar "operands")) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "end")) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "listLen") (EFieldAccess (EVar "ev") "meContext"))) (EApp (EVar "listLen") (EVar "args")))))))) (EBinOp "++" (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: dict param '")) (EApp (EVar "$core.display") (EVar "dict"))) (ELit (LString "' not in scope")))) (EApp (EVar "endValueW") (EVar "end")))))))))
(DTypeSig false "emitDictRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallMode") (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "emitDictRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "routes") (PVar "args") (PVar "mode") (PVar "end")) (EIf (EApp (EApp (EVar "envHas") (EVar "name")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLocalDictRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes")) (EVar "args")) (EVar "end")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "name"))) (EBinOp "++" (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: CDict over unknown function '")) (EVar "name")) (ELit (LString "'")))) (EApp (EVar "endValueW") (EVar "end"))) (EIf (EApp (EVar "isExactCall") (EVar "mode")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "words") (EVar "argInstrs")) (EApp (EApp (EApp (EApp (EVar "callOrJumpW") (EVar "prog")) (EVar "end")) (EApp (EVar "userFnW") (EVar "name"))) (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "listLen") (EVar "args"))))))) (EIf (EBinOp "<=" (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes")))) (ELit (LInt 0))) (EBlock (DoLet false false (PVar "head") (EApp (EApp (EApp (EApp (EApp (EVar "emitDictValueRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLateHeadApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "head")) (EVar "args")) (EVar "end")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes"))) (EVar "args")) (EVar "end")))))))
(DTypeSig false "emitLocalDictRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitLocalDictRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "routes") (PVar "args") (PVar "end")) (EBlock (DoLet false false (PVar "words") (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitVarRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "words")) (EVar "argInstrs")) (EApp (EApp (EApp (EApp (EApp (EVar "applyLocalW") (EVar "prog")) (EVar "env")) (EVar "name")) (EVar "end")) (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "listLen") (EVar "args"))))))))
(DTypeSig false "emitMethodValueRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitMethodValueRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "node") (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (DoLet false false (PVar "arity") (EApp (EApp (EVar "methodValueArityW") (EVar "prog")) (EVar "node"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (EApp (EVar "isDictRouteW") (EFieldAccess (EVar "ev") "meDispatch"))) (EBlock (DoLet false false (PVar "mode") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EVar "node"))) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EListLit)) (EVar "mode")) (EVar "CallValueW")))) (EApp (EApp (EApp (EApp (EVar "etaClosureW") (EVar "prog")) (EVar "env")) (EVar "node")) (EVar "arity"))))))
(DTypeSig false "emitDictValueRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitDictValueRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "routes")) (EBlock (DoLet false false (PVar "node") (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes"))) (DoExpr (EIf (EApp (EApp (EVar "envHas") (EVar "name")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLocalDictRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes")) (EListLit)) (EVar "CallValueW")) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "name")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EVar "node")))) (DoExpr (EIf (EBinOp "<=" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes")) (EListLit)) (EVar "CallExact")) (EVar "CallValueW")) (EApp (EApp (EApp (EApp (EVar "etaClosureW") (EVar "prog")) (EVar "env")) (EVar "node")) (EVar "arity"))))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm E23: CDict value over unknown function '")) (EVar "name")) (ELit (LString "'")))))))))
(DTypeSig false "etaClosureW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "etaClosureW" ((PVar "prog") (PVar "env") (PVar "head") (PVar "arity")) (EBlock (DoLet false false (PVar "names") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (ELit (LString "$hov")) (EApp (EVar "intToString") (EVar "i"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "arity")))) (DoLet false false (PVar "params") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EApp (EVar "PVar") (EVar "n")) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "noBinderId")))) (EVar "names"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EVar "stampedAppW") (EVar "prog")) (EVar "head")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EApp (EApp (EVar "CVar") (EVar "n")) (EVar "AGlobal")))) (EVar "names")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosure") (EVar "prog")) (EVar "env")) (EVar "params")) (EVar "body")))))
(DTypeSig true "emitRefExpr" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitRefExpr" ((PVar "prog") (PVar "env") (PVar "d") (PVar "expr")) (EApp (EVar "valueLines") (EApp (EApp (EApp (EApp (EVar "emitValueW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "expr"))))
(DTypeSig false "refOnlyValueW" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyCon "WasmValue")))))
(DFunDef false "refOnlyValueW" ((PVar "prog") (PVar "expr") (PVar "body")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (ELit (LString "scalar-mode: unsupported Core IR node ")) (EApp (EVar "ctag") (EVar "expr"))))) (EApp (EApp (EVar "WasmValue") (EVar "WBoxEq")) (EApp (EVar "body") (ELit LUnit)))))
(DTypeSig true "emitValueW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyCon "WasmValue"))))))
(DFunDef false "emitValueW" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "app0")) (ELetGroup ((lgb "go" (clause ((PVar "_env") (PCon "CLit" (PVar "l"))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EVar "emitLitI32") (EVar "prog")) (EVar "l")) (EApp (EApp (EVar "WasmValue") (EVar "WBoxEq")) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EVar "l"))))) (clause ((PVar "env") (PCon "CVar" (PVar "x") PWild)) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EApp (EApp (EVar "emitVarRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")))) (clause ((PVar "env") (PCon "CBinPrim" (PVar "op") (PVar "l") (PVar "r") (PVar "tag") (PVar "loc"))) (EBlock (DoLet false false (PVar "b") (ERecordCreate "BinopW" ((fa "op" (EVar "op")) (fa "l" (EVar "l")) (fa "r" (EVar "r")) (fa "tag" (EVar "tag")) (fa "loc" (EVar "loc"))))) (DoExpr (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EVar "WasmValue") (EApp (EVar "binOpReprW") (EVar "op"))) (EApp (EApp (EApp (EApp (EVar "emitIntBinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))) (EApp (EApp (EVar "WasmValue") (EVar "WBoxEq")) (EApp (EApp (EApp (EApp (EVar "emitBinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))))))) (clause ((PVar "env") (PCon "CUnOp" (PVar "op") (PVar "x") (PVar "tag") (PVar "loc"))) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUnRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "op")) (EVar "x")) (EVar "tag")) (EVar "loc")))) (clause ((PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PVar "ci") (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "c"))) (DoLet false false (PVar "tv") (EApp (EApp (EVar "go") (EVar "env")) (EVar "t"))) (DoLet false false (PVar "fv") (EApp (EApp (EVar "go") (EVar "env")) (EVar "f"))) (DoExpr (EApp (EApp (EVar "WasmValue") (EApp (EVar "valueRepr") (EVar "tv"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "ci") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "if (result ")) (EApp (EVar "physicalType") (EApp (EVar "programReprW") (EVar "prog")))) (ELit (LString ")"))))) (EApp (EVar "indent") (EApp (EVar "valueLines") (EVar "tv")))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EVar "valueLines") (EVar "fv")))) (EListLit (ELit (LString "end")))))))) (clause ((PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetBindingW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "recF")) (EVar "pat")) (EVar "e1"))) (DoExpr (EApp (EApp (EVar "prependValueW") (EVar "prefix")) (EApp (EApp (EVar "go") (EVar "env2")) (EVar "e2")))))) (clause ((PVar "env") (PCon "CLetGroup" (PVar "binds") (PVar "body"))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EApp (EApp (EVar "CLetGroup") (EVar "binds")) (EVar "body"))) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetGroupWith") (EVar "prog")) (EVar "env")) (EVar "d")) (ELam ((PVar "env2") (PVar "b")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env2")) (EVar "d")) (EVar "b")))) (EVar "binds")) (EVar "body"))))) (clause ((PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EApp (EVar "emitBlockRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "stmts"))) (clause ((PVar "env") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EApp (EApp (EVar "emitAppRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "app")))) (clause ((PVar "env") (PAs "node" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))) (clause ((PVar "env") (PAs "node" (PCon "CLam" (PVar "pats") (PVar "body")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "emitClosure") (EVar "prog")) (EVar "env")) (EVar "pats")) (EVar "body"))))) (clause ((PVar "env") (PAs "node" (PCon "CMethod" (PVar "name") (PVar "ev")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodValueRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev"))))) (clause ((PVar "env") (PAs "node" (PCon "CDict" (PVar "name") (PVar "routes")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "emitDictValueRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes"))))) (clause ((PVar "env") (PAs "node" (PCon "CTuple" (PVar "es")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "emitTupleRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "es"))))) (clause ((PVar "env") (PAs "node" (PCon "CList" (PVar "es")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "emitListRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "es"))))) (clause ((PVar "env") (PAs "node" (PCon "CRangeList" (PVar "lo") (PVar "hi") (PVar "incl")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeListRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo")) (EVar "hi")) (EVar "incl"))))) (clause ((PVar "env") (PAs "node" (PCon "CArray" (PVar "es")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EVar "emitArrayCreateRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "es"))))) (clause ((PVar "env") (PAs "node" (PCon "CRangeArray" (PVar "lo") (PVar "hi") (PVar "incl")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRangeArrayRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo")) (EVar "hi")) (EVar "incl"))))) (clause ((PVar "env") (PAs "node" (PCon "CRecord" (PVar "name") (PVar "fields")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "emitRecordRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "fields"))))) (clause ((PVar "env") (PAs "node" (PCon "CFieldAccess" (PVar "ex") (PVar "label") (PVar "recName") (PVar "ord")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFieldAccessRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EVar "label")) (EVar "recName")) (EVar "ord"))))) (clause ((PVar "env") (PAs "node" (PCon "CRecordUpdate" (PVar "recName") (PVar "base") (PVar "fields")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitRecordUpdateRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "recName")) (EVar "base")) (EVar "fields"))))) (clause ((PVar "env") (PAs "node" (PCon "CVariantUpdate" (PVar "con") (PVar "base") (PVar "fields")))) (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitVariantUpdateRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "con")) (EVar "base")) (EVar "fields"))))) (clause ((PVar "env") (PCon "CStatic" (PVar "x"))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "x")) (EApp (EApp (EVar "WasmValue") (EVar "WBoxEq")) (EApp (EApp (EApp (EApp (EVar "emitStaticRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x"))))) (clause ((PVar "_env") (PVar "other")) (EApp (EApp (EVar "programValueW") (EVar "prog")) (EApp (EApp (EVar "gapLP") (EVar "prog")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EBinOp "++" (ELit (LString "scalar-mode: unsupported Core IR node ")) (EApp (EVar "ctag") (EVar "other"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ref-mode: unsupported Core IR node ")) (EApp (EVar "$core.display") (EApp (EVar "ctag") (EVar "other")))) (ELit (LString " [in "))) (EApp (EVar "$core.display") (EApp (EVar "progBinding") (EVar "prog")))) (ELit (LString "]"))))))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "app0"))))
(DTypeSig false "emitVarRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitVarRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "x")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EIf (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "env")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env")) (EVar "x")))) (EIf (EApp (EApp (EVar "progValMemberW") (EVar "prog")) (EVar "x")) (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "userGlobalW") (EVar "x"))))) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "x")) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EApp (EVar "userFnW") (EVar "x"))) (ELit (LInt 0)))) (EIf (EApp (EApp (EVar "isUnprovidedOn") (EVar "WasmBackend")) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (EVar "x")))) (EApp (EApp (EVar "unprovidedExternW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "externRuntimeKey") (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (EVar "x")))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable '")) (EApp (EApp (EVar "externDisplayW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "x"))) (ELit (LString "' (scalar mode: not a local, global value, or known function)")))))))) (EApp (EApp (EApp (EApp (EVar "emitVarRefBoxed") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x"))))
(DTypeSig false "emitVarRefBoxed" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitVarRefBoxed" ((PVar "prog") (PVar "env") (PVar "d") (PVar "x")) (EMatch (EApp (EVar "emitFtSentinel") (EVar "x")) (arm (PCon "Some" (PVar "instrs")) () (EVar "instrs")) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "emitVarRefPlain") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")))))
(DTypeSig false "emitVarRefPlain" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitVarRefPlain" ((PVar "prog") (PVar "env") (PVar "d") (PVar "x")) (EIf (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "env")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env")) (EVar "x")))) (EIf (EApp (EApp (EVar "progValMemberW") (EVar "prog")) (EVar "x")) (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "userGlobalW") (EVar "x")))) (ELit (LString "ref.as_non_null"))) (EIf (EBinOp "==" (EVar "x") (ELit (LString "True"))) (EListLit (ELit (LString "i32.const 1")) (ELit (LString "ref.i31"))) (EIf (EBinOp "==" (EVar "x") (ELit (LString "False"))) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))) (EIf (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "x")) (ELit (LString "constant"))) (EApp (EApp (EVar "runtimeConstantW") (EVar "prog")) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EIf (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "x")) (ELit (LString "fallthrough"))) (EApp (EVar "ftSentinelInstrs") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EIf (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "x")) (EIf (EBinOp "==" (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "x")) (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorConstruct") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EListLit)) (EApp (EApp (EVar "emitCtorEtaClosure") (EVar "prog")) (EVar "x"))) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "wrapperW") (EVar "x"))))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "wrapperW") (EVar "x")))) (EApp (EApp (EVar "fnParamCountW") (EVar "prog")) (EVar "x"))))) (EIf (EBinOp "/=" (EApp (EApp (EVar "canonFn") (EVar "prog")) (EVar "x")) (EVar "x")) (EApp (EApp (EApp (EApp (EVar "emitVarRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EApp (EVar "canonFn") (EVar "prog")) (EVar "x"))) (EIf (EApp (EApp (EVar "isWasmEtaExtern") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EApp (EApp (EVar "emitExternEtaClosure") (EVar "prog")) (EVar "x")) (EIf (EApp (EApp (EVar "isFfiExternW") (EVar "prog")) (EVar "x")) (EApp (EApp (EVar "emitFfiEtaW") (EVar "prog")) (EVar "x")) (EIf (EApp (EApp (EVar "isUnprovidedOn") (EVar "WasmBackend")) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EApp (EApp (EVar "unprovidedExternW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "x"))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unbound variable '")) (EApp (EVar "$core.display") (EVar "x"))) (ELit (LString "' (not a local, global value, constructor, or known function) [in "))) (EApp (EVar "$core.display") (EApp (EVar "progBinding") (EVar "prog")))) (ELit (LString "]")))))))))))))))))
(DTypeSig false "runtimeConstantW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "runtimeConstantW" (PWild (PLit (LString "charMinBound"))) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31"))))
(DFunDef false "runtimeConstantW" (PWild (PLit (LString "charMaxBound"))) (EListLit (ELit (LString "i32.const 1114111")) (ELit (LString "ref.i31"))))
(DFunDef false "runtimeConstantW" (PWild (PLit (LString "pi"))) (EListLit (ELit (LString "f64.const 3.141592653589793")) (ELit (LString "struct.new $float"))))
(DFunDef false "runtimeConstantW" (PWild (PLit (LString "e"))) (EListLit (ELit (LString "f64.const 2.718281828459045")) (ELit (LString "struct.new $float"))))
(DFunDef false "runtimeConstantW" ((PVar "prog") (PLit (LString "intMaxBound"))) (EListLit (ELit (LString "i64.const 4611686018427387903")) (EApp (EVar "boxIntW") (EVar "prog"))))
(DFunDef false "runtimeConstantW" ((PVar "prog") (PLit (LString "intMinBound"))) (EListLit (ELit (LString "i64.const -4611686018427387904")) (EApp (EVar "boxIntW") (EVar "prog"))))
(DFunDef false "runtimeConstantW" ((PVar "prog") (PVar "name")) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: unknown constant '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))
(DTypeSig false "emitExternEtaClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitExternEtaClosure" ((PVar "prog") (PVar "name")) (EBlock (DoLet false false (PVar "arity") (EMatch (EApp (EApp (EVar "omLookup") (EVar "name")) (EFieldAccess (EApp (EVar "progEmit") (EVar "prog")) "externFacts")) (arm (PCon "Some" (PVar "fact")) () (EMatch (EFieldAccess (EVar "fact") "callableShape") (arm (PCon "Some" (PVar "shape")) () (EFieldAccess (EVar "shape") "loweredCoreArity")) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-abi: ")) (EVar "name")))))) (arm (PCon "None") () (EApp (EVar "panic") (EBinOp "++" (ELit (LString "internal error: missing-extern-requirement: ")) (EVar "name")))))) (DoLet false false (PVar "lamName") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WExternEta")) (EVar "name")) (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EApp (EApp (EApp (EApp (EVar "emitExternEtaDefine") (EVar "prog")) (EVar "lamName")) (EVar "name")) (EVar "arity")))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "arrayEtaScratchLocals" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "arrayEtaScratchLocals" () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexi")) (ELit (LInt 0))))) (ELit (LString " i32)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexn")) (ELit (LInt 0))))) (ELit (LString " i32)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexarr")) (ELit (LInt 0))))) (ELit (LString " (ref null $arr))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexlst")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexf")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexv")) (ELit (LInt 0))))) (ELit (LString " (ref eq))"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Aexbits")) (ELit (LInt 0))))) (ELit (LString " i64)"))) (EBinOp "++" (EBinOp "++" (ELit (LString "(local ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.W7Raarr")) (ELit (LInt 0))))) (ELit (LString " (ref null $arr))")))))
(DTypeSig false "emitExternEtaDefine" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitExternEtaDefine" ((PVar "outer") (PVar "lamName") (PVar "symbol") (PVar "arity")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "progInFn") (EVar "outer"))) (DoLet false false (PVar "params") (EApp (EVar "synthParams") (EVar "arity"))) (DoLet false false (PVar "name") (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "symbol"))) (DoLet false false (PVar "family") (EApp (EApp (EVar "optionOr") (EVar "WasmLeaf")) (EApp (EApp (EVar "externFamilyW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "name")))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitExternCallW") (EVar "prog")) (EApp (EApp (EApp (EVar "syntheticEnv") (EVar "params")) (ELit (LInt 0))) (EVar "envEmpty"))) (ELit (LInt 0))) (EVar "noDeclLoc")) (EVar "family")) (EVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "CVar") (EVar "p")) (EVar "AGlobal")))) (EVar "params")))) (DoLet false false (PVar "arrayScratch") (EMatch (EVar "family") (arm (PCon "WasmArray") () (EVar "arrayEtaScratchLocals")) (arm (PCon "WasmByteBlock") () (EVar "arrayEtaScratchLocals")) (arm PWild () (EApp (EVar "scratchLocalDecls") (EVar "prog"))))) (DoLet false false (PVar "localLines") (EBinOp "++" (EApp (EVar "codeParamLocalsW") (EVar "arity")) (EVar "arrayScratch"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "localLines"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EApp (EVar "codeParamLoadsW") (EVar "arity")) (EVar "call")) (EListLit (ELit (LString "return")))))) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "emitCtorEtaClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitCtorEtaClosure" ((PVar "prog") (PVar "ctor")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))) (DoLet false false (PVar "lamName") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WCtorEta")) (EVar "ctor")) (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLiftedNamed") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EApp (EApp (EApp (EApp (EVar "emitCtorEtaDefine") (EVar "prog")) (EVar "lamName")) (EVar "ctor")) (EVar "arity")))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "emitCtorEtaDefine" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitCtorEtaDefine" ((PVar "prog") (PVar "lamName") (PVar "ctor") (PVar "arity")) (EBlock (DoLet false false (PVar "params") (EApp (EVar "synthParams") (EVar "arity"))) (DoLet false false (PVar "argVars") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "CVar") (EVar "p")) (EVar "AGlobal")))) (EVar "params"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorConstruct") (EVar "prog")) (EApp (EApp (EApp (EVar "syntheticEnv") (EVar "params")) (ELit (LInt 0))) (EVar "envEmpty"))) (ELit (LInt 0))) (EVar "ctor")) (EVar "argVars"))) (DoLet false false (PVar "localLines") (EApp (EVar "codeParamLocalsW") (EVar "arity"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "localLines"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EApp (EVar "codeParamLoadsW") (EVar "arity")) (EVar "body")) (EListLit (ELit (LString "return")))))) (EListLit (ELit (LString "  )")))))))
(DData Private "BinopW" () ((variant "BinopW" (ConNamed (field "op" (TyCon "String")) (field "l" (TyCon "CExpr")) (field "r" (TyCon "CExpr")) (field "tag" (TyCon "String")) (field "loc" (TyCon "Loc"))))) ())
(DTypeSig false "siteOfW" (TyFun (TyCon "Prog") (TyFun (TyCon "BinopW") (TyCon "Int"))))
(DFunDef false "siteOfW" ((PVar "prog") (PVar "b")) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EVar "b") "loc")))
(DTypeSig false "emitBinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitBinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "op") (ELit (LString "++"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_append"))) (ELit (LInt 2))))) (EIf (EBinOp "==" (EFieldAccess (EVar "b") "op") (ELit (LString "::"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 0"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (EListLit (ELit (LString "struct.new $C_Cons")))) (EIf (EBinOp "&&" (EApp (EVar "isCmpOp") (EFieldAccess (EVar "b") "op")) (EApp (EVar "not") (EApp (EVar "rawProgramW") (EVar "prog")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "compareI32W") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b")) (EListLit (ELit (LString "ref.i31")))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EVar "boxedBinW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "boxedBinW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "boxedBinW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binBranchW") (EVar "prog")) (EVar "env")) (EFieldAccess (EVar "b") "op")) (EFieldAccess (EVar "b") "l")) (EFieldAccess (EVar "b") "r")) (EFieldAccess (EVar "b") "tag")) (arm (PLit (LString "u64")) () (EApp (EApp (EApp (EApp (EVar "emitU64BinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))) (arm (PLit (LString "i64")) () (EApp (EApp (EApp (EApp (EVar "emitI64BinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))) (arm (PLit (LString "float")) () (EApp (EApp (EApp (EApp (EVar "emitFloatBinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b"))) (arm (PVar "branch") ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "value-"))) (EVar "branch")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EBinOp "++" (ELit (LString "mdk_value_")) (EApp (EVar "valueArithName") (EFieldAccess (EVar "b") "op")))) (ELit (LInt 2)))))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "emitIntBinRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "b")))))
(DTypeSig false "compareI32W" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "compareI32W" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (ELetGroup ((lgb "both" (clause ((PVar "operand")) (EBlock (DoLet false false (PVar "l") (EApp (EVar "operand") (EFieldAccess (EVar "b") "l"))) (DoExpr (EBinOp "++" (EVar "l") (EApp (EVar "operand") (EFieldAccess (EVar "b") "r")))))))) (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "binBranchW") (EVar "prog")) (EVar "env")) (EFieldAccess (EVar "b") "op")) (EFieldAccess (EVar "b") "l")) (EFieldAccess (EVar "b") "r")) (EFieldAccess (EVar "b") "tag")) (arm (PLit (LString "u64")) () (EBinOp "++" (EApp (EVar "both") (ELam ((PVar "e")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")) (EVar "unboxU64W")))) (EListLit (EApp (EVar "wasmU64Op") (EFieldAccess (EVar "b") "op"))))) (arm (PLit (LString "i64")) () (EBinOp "++" (EApp (EVar "both") (ELam ((PVar "e")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")) (EVar "unboxI64W")))) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op"))))) (arm (PLit (LString "float")) () (EBinOp "++" (EApp (EVar "both") (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d"))) (EListLit (EApp (EVar "wasmFloatCmp") (EFieldAccess (EVar "b") "op"))))) (arm (PLit (LString "string")) () (EBlock (DoLet false false (PVar "code") (EApp (EVar "both") (ELam ((PVar "e")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e")) (EListLit (ELit (LString "ref.cast (ref $str)"))))))) (DoExpr (EMatch (EFieldAccess (EVar "b") "op") (arm (PLit (LString "==")) () (EBinOp "++" (EVar "code") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_eq"))) (ELit (LInt 2)))))) (arm (PLit (LString "/=")) () (EBinOp "++" (EVar "code") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_eq"))) (ELit (LInt 2))) (ELit (LString "i32.eqz"))))) (arm (PVar "op") () (EBinOp "++" (EVar "code") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_cmp"))) (ELit (LInt 2))) (ELit (LString "i32.const 0")) (EApp (EVar "wasmBinOp32") (EVar "op"))))))))) (arm (PLit (LString "compare")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitValueCmpW") (EVar "prog")) (EVar "env")) (EVar "d")) (ELit (LString ""))) (EVar "b"))) (arm (PLit (LString "compare-number")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitValueCmpW") (EVar "prog")) (EVar "env")) (EVar "d")) (ELit (LString "_num"))) (EVar "b"))) (arm PWild () (EBinOp "++" (EApp (EVar "both") (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d"))) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op"))))))))
(DTypeSig false "emitIntBinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitIntBinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EBlock (DoLet false false (PVar "raw") (EApp (EVar "rawProgramW") (EVar "prog"))) (DoLet false false (PVar "box") (EIf (EVar "raw") (EListLit) (EListLit (EApp (EVar "boxIntW") (EVar "prog"))))) (DoLet false false (PVar "site") (EApp (EApp (EVar "siteOfW") (EVar "prog")) (EVar "b"))) (DoLet false false (PVar "li") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l"))) (DoLet false false (PVar "ri") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (DoLet false false (PVar "fixed") (EApp (EVar "isTaggedFixedHead") (EFieldAccess (EVar "b") "tag"))) (DoLet false false (PVar "instrs") (EIf (EBinOp "&&" (EApp (EVar "intOpCanOverflow") (EFieldAccess (EVar "b") "op")) (EApp (EVar "not") (EVar "fixed"))) (EApp (EApp (EApp (EVar "intChkCall") (EVar "prog")) (EFieldAccess (EVar "b") "op")) (EVar "site")) (EIf (EBinOp "&&" (EBinOp "&&" (EVar "raw") (EVar "fixed")) (EApp (EVar "intOpCanOverflow") (EFieldAccess (EVar "b") "op"))) (EBinOp "::" (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")) (EVar "normInt64")) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")))))) (DoLet false false (PVar "wrap") (EApp (EApp (EVar "fixedWidthWrapW") (EFieldAccess (EVar "b") "tag")) (EFieldAccess (EVar "b") "op"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isDivisionW") (EFieldAccess (EVar "b") "op")) (EApp (EVar "safeDivisorW") (EFieldAccess (EVar "b") "r"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")))) (EVar "wrap")) (EVar "box")) (EIf (EApp (EVar "isDivisionW") (EFieldAccess (EVar "b") "op")) (EBlock (DoLet false false (PVar "divisor") (EIf (EVar "raw") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WScalarDivr")) (ELit (LInt 0))) (EApp (EApp (EVar "divrLocal") (EVar "prog")) (EVar "d")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EVar "b") "op")) (EVar "divisor")) (EVar "site"))) (EVar "instrs")) (EVar "wrap")) (EVar "box")))) (EIf (EApp (EVar "isCmpOp") (EFieldAccess (EVar "b") "op")) (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EListLit (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")) (ELit (LString "i64.extend_i32_u")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EVar "instrs")) (EVar "wrap")) (EVar "box"))))))))
(DTypeSig false "isDivisionW" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isDivisionW" ((PVar "op")) (EBinOp "||" (EBinOp "==" (EVar "op") (ELit (LString "/"))) (EBinOp "==" (EVar "op") (ELit (LString "%")))))
(DTypeSig false "emitU64BinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitU64BinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EBlock (DoLet false false (PVar "li") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EVar "unboxU64W"))) (DoLet false false (PVar "ri") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r")) (EVar "unboxU64W"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EApp (EApp (EApp (EVar "wideDivGuardW") (EVar "prog")) (EVar "d")) (EVar "b"))) (EListLit (EApp (EVar "wasmU64Op") (EFieldAccess (EVar "b") "op")) (ELit (LString "struct.new $u64")))))))
(DTypeSig false "emitI64BinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitI64BinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EBlock (DoLet false false (PVar "li") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EVar "unboxI64W"))) (DoLet false false (PVar "ri") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r")) (EVar "unboxI64W"))) (DoLet false false (PVar "instr") (EIf (EBinOp "==" (EFieldAccess (EVar "b") "op") (ELit (LString "/"))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_i64_div"))) (ELit (LInt 2))) (EApp (EApp (EVar "wasmBinOp64") (EVar "prog")) (EFieldAccess (EVar "b") "op")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "li") (EVar "ri")) (EApp (EApp (EApp (EVar "wideDivGuardW") (EVar "prog")) (EVar "d")) (EVar "b"))) (EListLit (EVar "instr") (ELit (LString "struct.new $i64")))))))
(DTypeSig false "wideDivGuardW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "wideDivGuardW" ((PVar "prog") (PVar "d") (PVar "b")) (EIf (EApp (EVar "isDivisionW") (EFieldAccess (EVar "b") "op")) (EApp (EApp (EApp (EApp (EVar "emitDivZeroGuard") (EApp (EVar "progEmit") (EVar "prog"))) (EFieldAccess (EVar "b") "op")) (EApp (EApp (EVar "divrLocal") (EVar "prog")) (EVar "d"))) (EApp (EApp (EVar "siteOfW") (EVar "prog")) (EVar "b"))) (EListLit)))
(DTypeSig false "locatedOperand" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "locatedOperand" ((PVar "prog") (PVar "env") (PVar "d") (PCon "CLit" (PCon "LInt" (PLit (LInt 0)))) (PVar "value")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "value")))
(DFunDef false "locatedOperand" ((PVar "prog") (PVar "env") (PVar "d") (PVar "site") (PVar "value")) (EMatch (EApp (EVar "siteLiteralLoc") (EVar "site")) (arm (PCon "Some" (PVar "loc")) () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "value")) (EApp (EApp (EVar "siteLocInstrs") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "loc"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "trapOperands") (EVar "prog")) (EVar "d")) (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "site"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "value"))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_write_err_loc"))) (ELit (LInt 1))))))))
(DTypeSig false "emitValueCmpW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitValueCmpW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "suffix") (PVar "b")) (EBlock (DoLet false false (PVar "operands") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r")))) (DoLet false false (PVar "helper") (ELam ((PVar "name")) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "mdk_value_")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "suffix"))) (ELit (LString "")))) (ELit (LInt 2))) (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u"))))) (DoExpr (EMatch (EFieldAccess (EVar "b") "op") (arm (PLit (LString "==")) () (EBinOp "++" (EVar "operands") (EApp (EVar "helper") (ELit (LString "eq"))))) (arm (PLit (LString "/=")) () (EBinOp "++" (EBinOp "++" (EVar "operands") (EApp (EVar "helper") (ELit (LString "eq")))) (EListLit (ELit (LString "i32.eqz"))))) (arm (PVar "op") () (EBinOp "++" (EVar "operands") (EApp (EVar "helper") (EApp (EVar "valueRelName") (EVar "op")))))))))
(DTypeSig false "emitFloatBinRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "BinopW") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitFloatBinRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "b")) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "l"))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EFieldAccess (EVar "b") "r"))) (DoLet false false (PVar "instr") (EIf (EBinOp "==" (EFieldAccess (EVar "b") "op") (ELit (LString "%"))) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_float_rem"))) (ELit (LInt 2))) (EApp (EVar "wasmFloatArith") (EFieldAccess (EVar "b") "op")))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "l") (EVar "r")) (EListLit (EVar "instr") (ELit (LString "struct.new $float")))))))
(DTypeSig false "envBindGroups" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "Env") (TyCon "Env"))))
(DFunDef false "envBindGroups" () (EVar "WD.envBindGroups"))
(DTypeSig false "emitUnRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitUnRef" ((PVar "prog") (PVar "env") (PVar "d") (PLit (LString "-")) (PVar "x") (PVar "tag") (PVar "loc")) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rawProgramW") (EVar "prog"))) (EApp (EApp (EApp (EVar "cexprIsFloat") (EVar "prog")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "CUnOp") (ELit (LString "-"))) (EVar "x")) (EVar "tag")) (EVar "loc")))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EListLit (ELit (LString "f64.neg")) (ELit (LString "struct.new $float")))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EApp (EApp (EVar "intChkNegCall") (EVar "prog")) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "loc")))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EListLit) (EListLit (EApp (EVar "boxIntW") (EVar "prog")))))))
(DFunDef false "emitUnRef" ((PVar "prog") PWild PWild (PVar "op") PWild PWild PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (ELit (LString "scalar-mode")) (ELit (LString "ref-mode"))))) (ELit (LString ": unsupported unary op '"))) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString "'")))))
(DTypeSig false "emitDestructureLet" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "emitDestructureLet" ((PVar "prog") (PVar "env") (PVar "d") (PVar "pat") (PVar "e1")) (EBlock (DoLet false false (PVar "de") (EBinOp "+" (EApp (EApp (EVar "maxIndexAt") (EVar "e1")) (EVar "d")) (ELit (LInt 1)))) (DoLet false false (PVar "sv") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WScratch")) (EVar "de"))) (DoLet false false (PVar "rhs") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e1")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "sv"))))) (DoLet false false (PTuple (PVar "binds") (PVar "env2")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EVar "prog")) (EVar "env")) (EVar "pat")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "sv"))))) (DoExpr (ETuple (EBinOp "++" (EVar "rhs") (EVar "binds")) (EVar "env2")))))
(DTypeSig false "emitLetBindingW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "False") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PVar "e1")) (EBlock (DoLet false false (PVar "rhs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e1"))) (DoExpr (EApp (EApp (EApp (EVar "mintLocalW") (EVar "prog")) (EVar "x")) (EVar "bid"))) (DoLet false false (PVar "env2") (EApp (EApp (EApp (EVar "envBind") (EVar "x")) (EVar "bid")) (EVar "env"))) (DoExpr (ETuple (EBinOp "++" (EVar "rhs") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env2")) (EVar "x"))))) (EVar "env2")))))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "False") (PCon "PWild") (PVar "e1")) (ETuple (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "e1")) (EListLit (ELit (LString "drop")))) (EVar "env")))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "False") (PVar "pat") (PVar "e1")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (ETuple (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "scalar-mode: only non-recursive `let x = e` / `let _ = e`"))) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "emitDestructureLet") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "pat")) (EVar "e1"))))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") PWild (PCon "True") (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PCon "CLam" (PVar "pats") (PVar "body"))) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (ETuple (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "scalar-mode: only non-recursive `let x = e` / `let _ = e`"))) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSelfRecLocalBind") (EVar "prog")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "pats")) (EVar "body"))))
(DFunDef false "emitLetBindingW" ((PVar "prog") (PVar "env") PWild PWild PWild PWild) (ETuple (EApp (EApp (EVar "gapLP") (EVar "prog")) (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (ELit (LString "scalar-mode: only non-recursive `let x = e` / `let _ = e`")) (ELit (LString "ref-mode: recursive non-function `let` binding (value knot)")))) (EVar "env")))
(DTypeSig false "emitBlockRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyCon "WasmValue"))))))
(DFunDef false "emitBlockRef" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EApp (EVar "emitValueW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex"))) (clause ((PVar "env") (PCons (PCon "CSExpr" (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (ELit (LString "drop"))))) (DoExpr (EApp (EApp (EVar "prependValueW") (EVar "prefix")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")))))) (clause ((PVar "env") (PCons (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitBlockBindingW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "recF")) (EVar "pat")) (EVar "ex"))) (DoExpr (EApp (EApp (EVar "prependValueW") (EVar "prefix")) (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")))))) (clause ((PVar "env") (PCons (PCon "CSAssign" (PVar "x") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PVar "prefix") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env")) (EVar "x")))))) (DoExpr (EApp (EApp (EVar "prependValueW") (EVar "prefix")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")))))) (clause ((PVar "env") (PList)) (EApp (EApp (EApp (EApp (EVar "emitValueW") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EVar "CLit") (EVar "LUnit")))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitBlockBindingW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Pat") (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "emitBlockBindingW" ((PVar "prog") (PVar "env") (PVar "d") PWild (PVar "pat") (PVar "ex")) (EMatch (ETuple (EVar "pat") (EVar "ex")) (arm (PTuple (PCon "PVar" (PVar "x") PWild (PVar "bid")) (PCon "CLam" (PVar "pats") (PVar "body"))) () (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetBindingW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "False")) (EVar "pat")) (EVar "ex")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSelfRecLocalBind") (EVar "prog")) (EVar "env")) (EVar "x")) (EVar "bid")) (EVar "pats")) (EVar "body")))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetBindingW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "False")) (EVar "pat")) (EVar "ex")))))
(DTypeSig false "emitDirectRawCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitDirectRawCallW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "CVar" (PVar "f") PWild) (PVar "args") (PVar "tail")) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "f")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args")) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EIf (EVar "tail") (EVar "CallTailW") (EVar "CallValueW"))) (EApp (EVar "userFnW") (EVar "f"))) (EApp (EVar "listLen") (EVar "args"))))) (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "scalar-mode: application of non-top-level head '")) (EVar "f")) (ELit (LString "' (closures/HOFs are W4)"))))))
(DFunDef false "emitDirectRawCallW" ((PVar "prog") PWild PWild PWild PWild PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "scalar-mode: application of a non-variable head (closures/HOFs are W4)"))))
(DTypeSig false "emitAppRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitAppRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoExpr (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDirectRawCallW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "False")) (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f0") PWild) () (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "canonFn") (EVar "prog")) (EVar "f0"))) (DoExpr (EIf (EApp (EVar "isRuntimeBoundHead") (EVar "f0")) (EMatch (EApp (EVar "fileBoundW") (EVar "app")) (arm (PCon "Some" (PTuple PWild (PVar "body") (PVar "kind"))) ((GBool (EBinOp "==" (EVar "kind") (EVar "execBoundKind")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "body"))) (arm (PCon "Some" (PTuple (PVar "g") (PVar "body") (PVar "mode"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileBoundEnterW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "g")) (EVar "mode")) (EVar "True")) (EListLit (ELit (LString "drop")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "body"))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_file_bound_exit"))) (ELit (LInt 0)))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: a file bound requires a grant and a thunk"))))) (EIf (EBinOp "||" (EApp (EVar "isFallthroughSentinel") (EVar "f0")) (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "f0")) (ELit (LString "fallthrough")))) (EApp (EVar "ftSentinelInstrs") (EVar "f0")) (EIf (EApp (EApp (EVar "envHas") (EVar "f0")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "CallValueW")) (EIf (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "f")) (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "f")) (EVar "args")) (EIf (EBinOp "==" (EVar "f0") (EVar "siteSentinelName")) (EApp (EApp (EVar "emitSiteLiteralW") (EVar "prog")) (EVar "args")) (EIf (EBinOp "==" (EVar "f0") (EVar "intNumTestName")) (EApp (EApp (EApp (EVar "emitIntNumTestW") (EVar "prog")) (EVar "env")) (EVar "args")) (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "f0")) (ELit (LString "ref"))) (EBinOp "==" (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0")) (ELit (LString "Ref")))) (EApp (EApp (EApp (EApp (EVar "emitRefBoxNew") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "args")) (EIf (EApp (EApp (EVar "isRefSetW") (EVar "prog")) (EVar "f0")) (EApp (EApp (EApp (EApp (EVar "emitRefBoxSet") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "args")) (EIf (EApp (EApp (EVar "isFfiExternW") (EVar "prog")) (EVar "f")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFfiAppW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "f")) (EVar "args")) (EVar "CallValueW")) (EMatch (EApp (EApp (EVar "externFamilyW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0"))) (arm (PCon "Some" (PVar "family")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitExternCallW") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EVar "appSourceLoc") (EVar "app"))) (EVar "family")) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0"))) (EVar "args"))) (arm PWild () (EIf (EBinOp "&&" (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "f")) (EApp (EVar "isExactCall") (EVar "mode"))) (EBlock (DoLet false false (PVar "argInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EVar "argInstrs") (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EApp (EVar "userFnW") (EVar "f"))) (EApp (EVar "listLen") (EVar "args"))))))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "CallValueW"))))))))))))))))) (arm (PCon "CMethod" (PVar "name") (PVar "ev")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "ev")) (EVar "args")) (EVar "mode")) (EVar "CallValueW"))) (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRef") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "routes")) (EVar "args")) (EVar "mode")) (EVar "CallValueW"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EVar "args")) (EVar "CallValueW"))))))))
(DTypeSig false "emitIntNumTestW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitIntNumTestW" ((PVar "prog") (PVar "env") (PList (PCon "CMethod" PWild (PVar "ev")))) (EBinOp "++" (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EListLit (EFieldAccess (EVar "ev") "meDispatch"))) (EListLit (ELit (LString "ref.cast (ref $dict)")) (ELit (LString "struct.get $dict 0")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "dictTag") (EVar "intNumKey")))) (ELit (LString "i32.eq")) (ELit (LString "ref.i31")))))
(DFunDef false "emitIntNumTestW" ((PVar "prog") PWild PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: a Num Int test takes one method occurrence"))))
(DTypeSig false "emitExternCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyFun (TyCon "WasmFamily") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitExternCallW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "loc") (PVar "family") (PVar "name") (PVar "args0")) (EMatch (ETuple (EVar "name") (EVar "args0")) (arm (PTuple (PLit (LString "flushStdout")) (PList (PVar "operand"))) () (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "operand"))) (arm (PTuple (PLit (LString "indexErrorAtSite")) (PList (PVar "site") (PVar "index"))) () (EApp (EApp (EVar "indexTrapW") (EVar "prog")) (EApp (EApp (EApp (EApp (EApp (EVar "locatedOperand") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "site")) (EMethodRef "index")))) (arm (PTuple (PLit (LString "panicAt")) (PList (PVar "site") (PVar "msg"))) () (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "locatedOperand") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "site")) (EVar "msg")) (EApp (EApp (EVar "messageTrapW") (EVar "prog")) (EVar "EPanic")))) (arm (PTuple (PLit (LString "sliceError")) (PList (PVar "lo") (PVar "hi"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSliceErrorW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "loc")) (EVar "lo")) (EVar "hi"))) (arm PWild () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "externCallW") (EVar "prog")) (EVar "d")) (EVar "loc")) (EVar "family")) (EVar "name")) (arm (PCon "Some" (PCon "ExternCallW" (PVar "operands") (PVar "rest"))) () (EBlock (DoLet false false (PVar "pushed") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitOperandsW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "name")) (EVar "operands")) (EVar "args0"))) (DoExpr (EBinOp "++" (EVar "pushed") (EApp (EVar "rest") (ELit LUnit)))))) (arm (PCon "None") () (EApp (EApp (EVar "gapLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: unsupported extern '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))))
(DTypeSig false "externCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyFun (TyCon "WasmFamily") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "ExternCallW"))))))))
(DFunDef false "externCallW" ((PVar "prog") PWild (PVar "loc") (PCon "WasmStr") (PVar "name")) (EApp (EApp (EApp (EVar "stringExternW") (EVar "prog")) (EVar "loc")) (EVar "name")))
(DFunDef false "externCallW" ((PVar "prog") (PVar "d") PWild (PCon "WasmArray") (PVar "name")) (EApp (EApp (EApp (EVar "arrayExternW") (EVar "prog")) (EVar "d")) (EVar "name")))
(DFunDef false "externCallW" ((PVar "prog") (PVar "d") PWild (PCon "WasmByteBlock") (PVar "name")) (EApp (EApp (EApp (EVar "byteBlockExternW") (EVar "prog")) (EVar "d")) (EVar "name")))
(DFunDef false "externCallW" ((PVar "prog") PWild (PVar "loc") PWild (PVar "name")) (EMatch (EApp (EApp (EVar "scalarExternW") (EVar "prog")) (EVar "name")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "hostExternW") (EVar "prog")) (EVar "loc")) (EVar "name"))) (arm (PVar "call") () (EVar "call"))))
(DTypeSig false "emitOperandsW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "OperandW")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitOperandsW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name")) (ELetGroup ((lgb "go" (clause ((PCons (PCon "Constant" (PVar "instrs")) (PVar "operands")) (PVar "args")) (EBinOp "++" (EVar "instrs") (EApp (EApp (EVar "go") (EVar "operands")) (EVar "args")))) (clause ((PCons (PVar "operand") (PVar "operands")) (PCons (PVar "arg") (PVar "args"))) (EBlock (DoLet false false (PVar "pushed") (EApp (EApp (EApp (EApp (EApp (EVar "emitOperandW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "operand")) (EVar "arg"))) (DoExpr (EBinOp "++" (EVar "pushed") (EApp (EApp (EVar "go") (EVar "operands")) (EVar "args")))))) (clause ((PList) (PList)) (EListLit)) (clause (PWild PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " is given a wrong number of arguments"))))))) (EVar "go")))
(DTypeSig false "emitOperandW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "OperandW") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "Converted" (PVar "instrs")) (PVar "arg")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")) (EVar "instrs")))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsInt") (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsI32") (PVar "arg")) (EApp (EApp (EVar "i32OrW") (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_int_i32"))) (ELit (LInt 1))))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg"))))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsLowI32") (PVar "arg")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")) (EListLit (ELit (LString "i32.wrap_i64")))))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsIndex") (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "emitIndexW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "AsFloat") (PVar "arg")) (EApp (EApp (EApp (EApp (EVar "emitFloatRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")))
(DFunDef false "emitOperandW" ((PVar "prog") (PVar "env") (PVar "d") (PCon "Discarded") (PVar "arg")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "arg")) (EListLit (ELit (LString "drop")))))
(DFunDef false "emitOperandW" (PWild PWild PWild (PCon "Constant" (PVar "instrs")) PWild) (EVar "instrs"))
(DTypeSig false "emitSliceErrorW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "Loc") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitSliceErrorW" ((PVar "prog") (PVar "env") (PVar "d") (PVar "loc") (PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "emit") (EApp (EVar "progEmit") (EVar "prog"))) (DoLet false false (PVar "writeInt") (EListLit (EApp (EVar "unboxIntW") (EVar "prog")) (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "trapOperands") (EVar "prog")) (EVar "d")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hi"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "siteLocInstrs") (EVar "emit")) (EApp (EApp (EVar "sitePackedW") (EVar "emit")) (EVar "loc"))) (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (EBinOp "++" (EBinOp "++" (ELit (LString "runtime error [")) (EApp (EVar "$core.display") (EVar "ESliceOob"))) (ELit (LString "]: slice ["))))) (EVar "writeInt")) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "trapWordInstr") (EVar "emit"))) (EApp (EVar "textWords") (EApp (EVar "strBytesW") (ELit (LString ".."))))))) (EListLit (EApp (EVar "unboxIntW") (EVar "prog")))) (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.add")))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_write_err_int"))) (ELit (LInt 1))))) (EApp (EApp (EVar "trapWordInstr") (EVar "emit")) (EApp (EVar "charCode") (ELit (LChar "]"))))) (EApp (EApp (EVar "wasmTrapBytes") (EVar "emit")) (ELit (LString " out of bounds\n")))) (EListLit (ELit (LString "unreachable")))))))
(DTypeSig false "emitSiteLiteralW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "emitSiteLiteralW" ((PVar "prog") (PList (PCon "CLit" (PCon "LString" (PVar "f"))) (PCon "CLit" (PCon "LInt" (PVar "line"))) (PCon "CLit" (PCon "LInt" (PVar "col"))) (PCon "CLit" (PCon "LInt" (PVar "endLine"))) (PCon "CLit" (PCon "LInt" (PVar "endCol"))))) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LInt") (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EApp (EApp (EApp (EVar "Loc") (EVar "f")) (EVar "line")) (EVar "col")) (EVar "endLine")) (EVar "endCol"))))))
(DFunDef false "emitSiteLiteralW" ((PVar "prog") PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: a trap-site literal takes a file and four range coordinates"))))
(DTypeSig false "emitRefBoxNew" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitRefBoxNew" ((PVar "prog") (PVar "env") (PVar "d") (PList (PVar "x"))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x")) (EListLit (ELit (LString "struct.new $refbox")))))
(DFunDef false "emitRefBoxNew" ((PVar "prog") (PVar "_env") (PVar "_d") PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm Ref: Ref takes exactly one argument"))))
(DTypeSig false "emitRefBoxSet" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitRefBoxSet" ((PVar "prog") (PVar "env") (PVar "d") (PList (PVar "r") (PVar "v"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "r")) (EListLit (ELit (LString "ref.cast (ref $refbox)")))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "v"))) (EListLit (ELit (LString "struct.set $refbox 0")) (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")))))
(DFunDef false "emitRefBoxSet" ((PVar "prog") (PVar "_env") (PVar "_d") PWild) (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm Ref: setRef takes exactly two arguments"))))
(DTypeSig false "emitCtorApp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitCtorApp" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ctor") (PVar "args")) (EIf (EBinOp "==" (EApp (EVar "listLen") (EVar "args")) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitCtorConstruct") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ctor")) (EVar "args")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "emitCtorEtaClosure") (EVar "prog")) (EVar "ctor")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "CallValueW")) (EApp (EVar "listLen") (EVar "args"))))))
(DTypeSig false "emitIndirectApp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitIndirectApp" ((PVar "prog") (PVar "env") (PVar "d") (PVar "hd") (PVar "args") (PVar "end")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hd")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "x") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "applyLocalW") (EVar "prog")) (EVar "env")) (EVar "x")) (EVar "end")) (EApp (EVar "listLen") (EVar "args")))) (arm PWild () (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "end")) (EApp (EVar "listLen") (EVar "args")))))))
(DTypeSig false "emitLateHeadApp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitLateHeadApp" ((PVar "prog") (PVar "env") (PVar "d") (PVar "head") (PVar "args") (PVar "end")) (EBlock (DoLet false false (PVar "argsL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Oargs")) (EVar "d"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitArgsArray") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "args")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "argsL")))) (EVar "head")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "argsL")) (ELit (LString "ref.as_non_null")) (EApp (EApp (EApp (EVar "applyPackedW") (EVar "prog")) (EVar "end")) (EApp (EVar "listLen") (EVar "args"))))))))
(DTypeSig false "emitArgsArray" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitArgsArray" ((PVar "prog") (PVar "env") (PVar "d") (PVar "args")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "args"))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EVar "argInstrs") (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $argarr ")) (EApp (EVar "intToString") (EVar "n"))))))))
(DTypeSig true "emitRefTail" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefTail" ((PVar "prog") (PVar "env") (PVar "e")) (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "trmc") (arm (PCon "WTrmcOn" (PVar "self") (PVar "sarity") (PVar "pslots") (PVar "ctorSet") PWild (PVar "loopLbl") (PVar "exitLbl")) () (EIf (EApp (EVar "isWTrmcWrapper") (EVar "e")) (EApp (EApp (EApp (EVar "emitRefTailWrap") (EVar "prog")) (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWasmTrmcLeaf") (EVar "prog")) (EVar "env")) (EVar "self")) (EVar "sarity")) (EVar "pslots")) (EVar "ctorSet")) (EVar "loopLbl")) (EVar "exitLbl")) (EVar "e")))) (arm (PCon "WTrmcOff") () (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "disp") (arm (PCon "WDispOn" (PVar "root") (PVar "loopLbl") (PVar "rootArity") (PVar "members") (PVar "entries")) () (EIf (EApp (EVar "isWDispWrapper") (EVar "e")) (EApp (EApp (EApp (EVar "emitRefTailWrap") (EVar "prog")) (EVar "env")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispLeaf") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "loopLbl")) (EVar "rootArity")) (EVar "members")) (EVar "entries")) (EVar "e")))) (arm (PCon "WDispOff") () (EApp (EApp (EApp (EVar "emitRefTailWrap") (EVar "prog")) (EVar "env")) (EVar "e")))))))
(DTypeSig false "emitWDispLeaf" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))))
(DFunDef false "emitWDispLeaf" ((PVar "prog") (PVar "env") (PVar "root") (PVar "loopLbl") (PVar "_rootArity") (PVar "members") (PVar "entries") (PAs "e" (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild))) (EMatch (EApp (EApp (EApp (EVar "wDispSpineParts") (EVar "prog")) (ELam ((PVar "f")) (EApp (EApp (EVar "contains") (EVar "f")) (EVar "members")))) (EVar "e")) (arm (PCon "Some" (PTuple (PVar "heads") (PVar "f") (PVar "routes") (PVar "args"))) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispSpineCons") (EVar "prog")) (EVar "env")) (EVar "root")) (EApp (EApp (EApp (EApp (EVar "wDispEdgeTarget") (EVar "root")) (EVar "loopLbl")) (EVar "entries")) (EVar "f"))) (EVar "heads")) (EVar "routes")) (EVar "args"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispBase") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "members")) (EVar "e")))))
(DFunDef false "emitWDispLeaf" ((PVar "prog") (PVar "env") (PVar "root") (PVar "loopLbl") (PVar "rootArity") (PVar "members") (PVar "entries") (PVar "other")) (EMatch (EApp (EApp (EVar "flattenApp") (EVar "other")) (EListLit)) (arm (PTuple (PCon "CVar" (PVar "f0") PWild) PWild) ((GBool (EApp (EVar "isFallthroughSentinel") (EVar "f0")))) (EApp (EVar "ftSentinelInstrs") (EVar "f0"))) (arm PWild () (EMatch (EApp (EApp (EVar "dispCallee") (EApp (EVar "canonFn") (EVar "prog"))) (EVar "other")) (arm (PCon "Some" (PTuple (PVar "f") (PVar "routes") (PVar "args"))) () (EIf (EBinOp "&&" (EBinOp "==" (EVar "f") (EVar "root")) (EApp (EApp (EApp (EVar "dispSaturates") (EVar "rootArity")) (EVar "routes")) (EVar "args"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispEdge") (EVar "prog")) (EVar "env")) (EVar "loopLbl")) (EVar "routes")) (EVar "args")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispTailOrBase") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "members")) (EVar "entries")) (EVar "f")) (EVar "routes")) (EVar "args")) (EVar "other")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispBase") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "members")) (EVar "other")))))))
(DTypeSig false "emitWDispEdge" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWDispEdge" ((PVar "prog") (PVar "env") (PVar "target") (PVar "routes") (PVar "args")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "routeWitnesses") (EVar "prog")) (EVar "env")) (EVar "routes")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "a")))) (EVar "args"))) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallTailW")) (EVar "target")) (EBinOp "+" (EApp (EVar "listLen") (EVar "routes")) (EApp (EVar "listLen") (EVar "args")))))))
(DTypeSig false "emitWDispTailOrBase" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "emitWDispTailOrBase" ((PVar "prog") (PVar "env") (PVar "root") (PVar "members") (PVar "entries") (PVar "f") (PVar "routes") (PVar "args") (PVar "e")) (EMatch (EApp (EVar "appParts") (EVar "e")) (arm (PTuple PWild PWild (PVar "mode")) () (EIf (EBinOp "&&" (EApp (EApp (EVar "contains") (EVar "f")) (EVar "members")) (EApp (EVar "isExactCall") (EVar "mode"))) (EIf (EApp (EApp (EVar "contains") (EVar "f")) (EVar "entries")) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispEdge") (EVar "prog")) (EVar "env")) (EApp (EVar "wDispLoopName") (EVar "f"))) (EVar "routes")) (EVar "args")) (EApp (EApp (EApp (EVar "emitAppTail") (EVar "prog")) (EVar "env")) (EVar "e"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispBase") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "members")) (EVar "e"))))))
(DTypeSig false "emitRefTailWrap" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PCon "CIf" (PVar "c") (PVar "t") (PVar "f"))) (EBlock (DoLet false false (PVar "ci") (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "c"))) (DoLet false false (PVar "ti") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "t"))) (DoLet false false (PVar "fi") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "f"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "ci") (EListLit (ELit (LString "if")))) (EApp (EVar "indent") (EVar "ti"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "fi"))) (EListLit (ELit (LString "end")) (ELit (LString "unreachable")))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PCon "CLet" (PVar "recF") (PVar "pat") (PVar "e1") (PVar "e2"))) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetBindingW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "recF")) (EVar "pat")) (EVar "e1"))) (DoExpr (EBinOp "++" (EVar "prefix") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env2")) (EVar "e2"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PAs "node" (PCon "CLetGroup" (PVar "binds") (PVar "body")))) (EApp (EVar "valueLines") (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLetGroupWith") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (ELam ((PVar "env2") (PVar "b")) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env2")) (EVar "b")))) (EVar "binds")) (EVar "body"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PCon "CBlock" (PVar "stmts"))) (EApp (EApp (EApp (EVar "emitBlockTail") (EVar "prog")) (EVar "env")) (EVar "stmts")))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PAs "node" (PCon "CDecision" (PVar "scrut") (PVar "arms") (PVar "tree")))) (EApp (EVar "valueLines") (EApp (EApp (EApp (EVar "refOnlyValueW") (EVar "prog")) (EVar "node")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionTail") (EVar "prog")) (EVar "env")) (EVar "scrut")) (EVar "arms")) (EVar "tree"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PAs "app" (PCon "CApp" PWild PWild PWild))) (EApp (EApp (EApp (EVar "emitAppTail") (EVar "prog")) (EVar "env")) (EVar "app")))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PAs "e" (PCon "CVar" (PVar "x") PWild))) (EIf (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "rawProgramW") (EVar "prog"))) (EApp (EVar "isFallthroughSentinel") (EVar "x"))) (EApp (EVar "ftSentinelInstrs") (EVar "x")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "e")) (EListLit (ELit (LString "return"))))))
(DFunDef false "emitRefTailWrap" ((PVar "prog") (PVar "env") (PVar "other")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "other")) (EListLit (ELit (LString "return")))))
(DTypeSig false "emitWasmTrmcLeaf" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "emitWasmTrmcLeaf" ((PVar "prog") (PVar "env") (PVar "self") (PVar "arity") (PVar "pslots") (PVar "ctorSet") (PVar "loopLbl") (PVar "exitLbl") (PVar "e")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "isCtorTail") (ELam ((PVar "c")) (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "c")))) (ELam ((PVar "c")) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "c")))) (EVar "self")) (EVar "arity")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitWasmTrmcCtor") (EVar "prog")) (EVar "env")) (EVar "pslots")) (EVar "ctorSet")) (EApp (EVar "ctorTailIsCons") (EVar "e"))) (EApp (EVar "ctorTailName") (EVar "e"))) (EVar "loopLbl")) (EApp (EVar "ctorTailLeadFields") (EVar "e"))) (EApp (EVar "consTailArgs") (EVar "e"))) (EIf (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "emitWasmTrmcTailCall") (EVar "prog")) (EVar "env")) (EVar "pslots")) (EVar "loopLbl")) (EVar "e")) (EIf (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "emitWasmTrmcBase") (EVar "prog")) (EVar "env")) (EVar "exitLbl")) (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (ELit (LString "a self-call is left inside the loop that replaces it"))) (ELit (LString "0"))))))))
(DTypeSig false "emitWasmTrmcCtor" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))))))
(DFunDef false "emitWasmTrmcCtor" ((PVar "prog") (PVar "env") (PVar "pslots") (PVar "ctorSet") (PVar "isBuiltinList") (PVar "ctorName") (PVar "loopLbl") (PVar "leadFields") (PVar "args")) (EBlock (DoLet false false (PVar "cellStruct") (EApp (EApp (EVar "trmcCellStruct") (EVar "isBuiltinList")) (EVar "ctorName"))) (DoLet false false (PVar "tag") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EApp (EVar "trmcCellOrdinal") (EVar "isBuiltinList")) (EVar "prog")) (EVar "ctorName")))))) (DoLet false false (PVar "leadInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "a")))) (EVar "leadFields"))) (DoLet false false (PVar "placeholder") (EListLit (ELit (LString "i32.const 1")) (ELit (LString "ref.i31")))) (DoLet false false (PVar "buildCell") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "tag") (EVar "leadInstrs")) (EVar "placeholder")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct")))))) (DoLet false false (PVar "stashNew") (EBinOp "++" (EVar "buildCell") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0))))))) (DoLet false false (PVar "cellVal") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (ELit (LString "ref.as_non_null")))) (DoLet false false (PVar "linkSet") (EApp (EApp (EApp (EApp (EVar "wTrmcLinkParent") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorSet")) (EVar "cellVal"))) (DoLet false false (PVar "linkSeed") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcHeadL")) (ELit (LString "i32.const 0")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcFirstL")))) (DoLet false false (PVar "linkInstrs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcFirstL")) (ELit (LString "if"))) (EApp (EVar "indent") (EVar "linkSeed"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "linkSet"))) (EListLit (ELit (LString "end"))))) (DoLet false false (PVar "advance") (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcDestL"))) (EApp (EApp (EVar "wTrmcRecordDctor") (EVar "ctorSet")) (EVar "ctorName")))) (DoLet false false (PVar "argTemps") (EApp (EApp (EApp (EApp (EVar "wTrmcEmitArgsToTemps") (EVar "prog")) (EVar "env")) (EVar "args")) (ELit (LInt 1)))) (DoLet false false (PVar "storeSlots") (EApp (EApp (EApp (EVar "wTrmcStoreSlots") (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "listLen") (EVar "pslots")) (EApp (EVar "listLen") (EVar "args")))) (EVar "pslots"))) (EVar "args")) (ELit (LInt 1)))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "stashNew") (EVar "linkInstrs")) (EVar "advance")) (EVar "argTemps")) (EVar "storeSlots")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "loopLbl")))))))
(DTypeSig false "emitWasmTrmcTailCall" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWasmTrmcTailCall" ((PVar "prog") (PVar "env") (PVar "pslots") (PVar "loopLbl") (PVar "e")) (EBlock (DoLet false false (PTuple PWild (PVar "args")) (EApp (EApp (EVar "flattenApp") (EVar "e")) (EListLit))) (DoLet false false (PVar "argTemps") (EApp (EApp (EApp (EApp (EVar "wTrmcEmitArgsToTemps") (EVar "prog")) (EVar "env")) (EVar "args")) (ELit (LInt 0)))) (DoLet false false (PVar "storeSlots") (EApp (EApp (EApp (EVar "wTrmcStoreSlots") (EApp (EApp (EVar "drop") (EBinOp "-" (EApp (EVar "listLen") (EVar "pslots")) (EApp (EVar "listLen") (EVar "args")))) (EVar "pslots"))) (EVar "args")) (ELit (LInt 0)))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "argTemps") (EVar "storeSlots")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "loopLbl")))))))
(DTypeSig false "emitWasmTrmcBase" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitWasmTrmcBase" ((PVar "prog") (PVar "env") (PVar "exitLbl") (PVar "e")) (EBlock (DoLet false false (PVar "valInstrs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "e"))) (DoExpr (EMatch (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "trmc") (arm (PCon "WTrmcOn" PWild PWild PWild (PVar "ctorSet") (PVar "isBuiltinList") PWild PWild) () (EBlock (DoLet false false (PVar "storeBranch") (EApp (EApp (EApp (EApp (EVar "wTrmcLinkParent") (EVar "prog")) (EVar "isBuiltinList")) (EVar "ctorSet")) (EVar "valInstrs"))) (DoLet false false (PVar "seedBranch") (EBinOp "++" (EVar "valInstrs") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "wTrmcHeadL"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "wTrmcFirstL")) (ELit (LString "if"))) (EApp (EVar "indent") (EVar "seedBranch"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "storeBranch"))) (EListLit (ELit (LString "end")) (EBinOp "++" (ELit (LString "br ")) (EVar "exitLbl"))))))) (arm (PCon "WTrmcOff") () (EBinOp "++" (EVar "valInstrs") (EListLit (ELit (LString "return")))))))))
(DTypeSig false "wTrmcEmitArgsToTemps" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "wTrmcEmitArgsToTemps" ((PVar "prog") (PVar "env") (PVar "args") (PVar "base")) (EApp (EApp (EApp (EApp (EApp (EVar "wTrmcArgsGo") (EVar "prog")) (EVar "env")) (EVar "args")) (EVar "base")) (ELit (LInt 0))))
(DTypeSig false "wTrmcArgsGo" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "wTrmcArgsGo" ((PVar "prog") (PVar "env") (PVar "xs0") (PVar "base") (PVar "k0")) (ELetGroup ((lgb "go" (clause ((PList) PWild) (EListLit)) (clause ((PCons (PVar "a") (PVar "rest")) (PVar "k")) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "a")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "wTrmcTempL") (EBinOp "+" (EVar "base") (EVar "k")))))) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "+" (EVar "k") (ELit (LInt 1)))))))) (EApp (EApp (EVar "go") (EVar "xs0")) (EVar "k0"))))
(DTypeSig false "emitWDispSpineCons" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitWDispSpineCons" ((PVar "prog") (PVar "env") (PVar "root") (PVar "target") (PVar "heads") (PVar "routes") (PVar "args")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "h")) (EApp (EApp (EApp (EApp (EVar "emitWDispCell") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "h")))) (EVar "heads")) (EApp (EApp (EApp (EApp (EApp (EVar "emitWDispEdge") (EVar "prog")) (EVar "env")) (EVar "target")) (EVar "routes")) (EVar "args"))))
(DTypeSig false "emitWDispCell" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitWDispCell" ((PVar "prog") (PVar "env") (PVar "root") (PVar "head")) (EBlock (DoLet false false (PVar "cellStruct") (ELit (LString "C_Cons"))) (DoLet false false (PVar "tag") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "syntheticCtorOrdinal") (ELit (LString "Cons"))))))) (DoLet false false (PVar "headInstrs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "head"))) (DoLet false false (PVar "placeholder") (EListLit (ELit (LString "i32.const 1")) (ELit (LString "ref.i31")))) (DoLet false false (PVar "buildCell") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "tag") (EVar "headInstrs")) (EVar "placeholder")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct")))))) (DoLet false false (PVar "stashNew") (EBinOp "++" (EVar "buildCell") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0))))))) (DoLet false false (PVar "linkSeed") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EApp (EVar "wDispHeadL") (EVar "root"))) (ELit (LString "i32.const 0")) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EApp (EVar "wDispFirstL") (EVar "root"))))) (DoLet false false (PVar "linkSet") (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispDestL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString ")"))) (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (ELit (LString "ref.as_non_null")) (EBinOp "++" (EBinOp "++" (ELit (LString "struct.set $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString " 2"))))) (DoLet false false (PVar "linkInstrs") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispFirstL") (EVar "root"))) (ELit (LString "if"))) (EApp (EVar "indent") (EVar "linkSeed"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "linkSet"))) (EListLit (ELit (LString "end"))))) (DoLet false false (PVar "advance") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "wTrmcTempL") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EApp (EVar "wDispDestL") (EVar "root"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "stashNew") (EVar "linkInstrs")) (EVar "advance")))))
(DTypeSig false "emitWDispBase" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitWDispBase" ((PVar "prog") (PVar "env") (PVar "root") (PVar "members") (PVar "e")) (EIf (EApp (EApp (EApp (EApp (EApp (EVar "dispIsBaseLeaf") (EApp (EVar "canonFn") (EVar "prog"))) (EApp (EVar "progFnMemberW") (EVar "prog"))) (EApp (EVar "fnParamCountW") (EVar "prog"))) (EVar "members")) (EVar "e")) (EApp (EApp (EApp (EApp (EVar "closeWDispDest") (EVar "prog")) (EVar "env")) (EVar "root")) (EVar "e")) (EListLit (EApp (EApp (EApp (EVar "missOr") (EVar "prog")) (ELit (LString "a group call is left inside the loop that replaces it"))) (ELit (LString "0"))))))
(DTypeSig false "closeWDispDest" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "closeWDispDest" ((PVar "prog") (PVar "env") (PVar "root") (PVar "e")) (EBlock (DoLet false false (PVar "valInstrs") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "e"))) (DoLet false false (PVar "cellStruct") (ELit (LString "C_Cons"))) (DoLet false false (PVar "storeBranch") (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispDestL") (EVar "root"))) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString ")")))) (EVar "valInstrs")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "struct.set $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EVar "cellStruct"))) (ELit (LString " 2")))))) (DoLet false false (PVar "seedBranch") (EBinOp "++" (EVar "valInstrs") (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.set"))) (EApp (EVar "wDispHeadL") (EVar "root")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispFirstL") (EVar "root"))) (ELit (LString "if"))) (EApp (EVar "indent") (EVar "seedBranch"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EVar "storeBranch"))) (EListLit (ELit (LString "end")))) (EListLit (EApp (EApp (EApp (EVar "globalW") (EVar "prog")) (ELit (LString "global.get"))) (EApp (EVar "wDispHeadL") (EVar "root"))) (ELit (LString "ref.as_non_null")) (ELit (LString "return")))))))
(DTypeSig false "emitAppTail" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitAppTail" ((PVar "prog") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") PWild) (EApp (EVar "appParts") (EVar "app"))) (DoExpr (EIf (EApp (EVar "rawProgramW") (EVar "prog")) (EIf (EApp (EVar "isTailCall") (EVar "app")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDirectRawCallW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "args")) (EVar "True")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitAppRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "app")) (EListLit (ELit (LString "return"))))) (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f0") PWild) () (EIf (EApp (EVar "isRuntimeBoundHead") (EVar "f0")) (EMatch (EApp (EVar "fileBoundW") (EVar "app")) (arm (PCon "Some" (PTuple PWild (PVar "body") (PVar "kind"))) ((GBool (EBinOp "==" (EVar "kind") (EVar "execBoundKind")))) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "body"))) (arm (PCon "Some" (PTuple (PVar "g") (PVar "body") (PVar "mode"))) () (EBlock (DoLet false false (PVar "pushed") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "body")) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_file_bound_exit"))) (ELit (LInt 0))) (ELit (LString "return"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "fileBoundEnterW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "g")) (EVar "mode")) (EVar "False")) (EListLit (ELit (LString "if")))) (EApp (EVar "indent") (EVar "pushed"))) (EListLit (ELit (LString "else")))) (EApp (EVar "indent") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "body")))) (EListLit (ELit (LString "end")) (ELit (LString "unreachable"))))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: a file bound requires a grant and a thunk"))))) (EIf (EBinOp "||" (EApp (EVar "isFallthroughSentinel") (EVar "f0")) (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "f0")) (ELit (LString "fallthrough")))) (EApp (EVar "ftSentinelInstrs") (EVar "f0")) (EApp (EApp (EApp (EVar "emitFlaggedAppW") (EVar "prog")) (EVar "env")) (EVar "app"))))) (arm PWild () (EApp (EApp (EApp (EVar "emitFlaggedAppW") (EVar "prog")) (EVar "env")) (EVar "app"))))))))
(DTypeSig false "emitFlaggedAppW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitFlaggedAppW" ((PVar "prog") (PVar "env") (PVar "app")) (EIf (EApp (EVar "isTailCall") (EVar "app")) (EApp (EApp (EApp (EVar "emitTailCallW") (EVar "prog")) (EVar "env")) (EVar "app")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitAppRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "app")) (EListLit (ELit (LString "return"))))))
(DTypeSig false "emitTailCallW" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitTailCallW" ((PVar "prog") (PVar "env") (PVar "app")) (EBlock (DoLet false false (PTuple (PVar "hd") (PVar "args") (PVar "mode")) (EApp (EVar "appParts") (EVar "app"))) (DoExpr (EMatch (EVar "hd") (arm (PCon "CVar" (PVar "f0") PWild) () (EBlock (DoLet false false (PVar "f") (EApp (EApp (EVar "canonFn") (EVar "prog")) (EVar "f0"))) (DoExpr (EIf (EApp (EApp (EVar "envHas") (EVar "f0")) (EVar "env")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "args")) (EVar "CallTailW")) (EIf (EApp (EApp (EVar "isCtor") (EVar "prog")) (EVar "f")) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "app")) (EListLit (ELit (LString "return")))) (EIf (EApp (EApp (EVar "isFfiExternW") (EVar "prog")) (EVar "f")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitFfiAppW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "f")) (EVar "args")) (EVar "CallTailW")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "f0") (EVar "siteSentinelName")) (EBinOp "&&" (EApp (EApp (EApp (EVar "hasFamilyW") (EVar "prog")) (EVar "f0")) (ELit (LString "ref"))) (EBinOp "==" (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0")) (ELit (LString "Ref"))))) (EApp (EApp (EVar "isRefSetW") (EVar "prog")) (EVar "f0"))) (EApp (EVar "isSome") (EApp (EApp (EVar "externFamilyW") (EApp (EVar "progEmit") (EVar "prog"))) (EApp (EApp (EVar "runtimeNameW") (EVar "prog")) (EVar "f0"))))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitAppRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "app")) (EListLit (ELit (LString "return")))) (EIf (EBinOp "&&" (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "f")) (EApp (EVar "isExactCall") (EVar "mode"))) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "a")))) (EVar "args")) (EApp (EApp (EApp (EApp (EVar "callOrJumpW") (EVar "prog")) (EVar "CallTailW")) (EApp (EVar "userFnW") (EVar "f"))) (EApp (EVar "listLen") (EVar "args")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "args")) (EVar "CallTailW")))))))))) (arm (PCon "CMethod" (PVar "name") (PVar "ev")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "name")) (EVar "ev")) (EVar "args")) (EVar "mode")) (EVar "CallTailW"))) (arm (PCon "CDict" (PVar "name") (PVar "routes")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictRef") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "name")) (EVar "routes")) (EVar "args")) (EVar "mode")) (EVar "CallTailW"))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitIndirectApp") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "hd")) (EVar "args")) (EVar "CallTailW")))))))
(DTypeSig false "emitBlockTail" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "CStmt")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitBlockTail" ((PVar "prog") (PVar "env0") (PVar "ss0")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList (PCon "CSExpr" (PVar "ex")))) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EVar "ex"))) (clause ((PVar "env") (PCons (PCon "CSExpr" (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "ex")) (EListLit (ELit (LString "drop")))) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")))) (clause ((PVar "env") (PCons (PCon "CSLet" (PVar "recF") (PVar "pat") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PTuple (PVar "prefix") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitBlockBindingW") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "recF")) (EVar "pat")) (EVar "ex"))) (DoExpr (EBinOp "++" (EVar "prefix") (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest")))))) (clause ((PVar "env") (PCons (PCon "CSAssign" (PVar "x") (PVar "ex")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "ex")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EApp (EApp (EApp (EVar "localTargetW") (EVar "prog")) (EVar "env")) (EVar "x"))))) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest")))) (clause ((PVar "env") (PList)) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "env")) (EApp (EVar "CLit") (EVar "LUnit")))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "ss0"))))
(DTypeSig false "emitClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitClosure" ((PVar "prog") (PVar "env") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "freshLamId") (EApp (EVar "progEmit") (EVar "prog")))) (DoLet false false (PVar "lamName") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WLambda")) (ELit (LString ""))) (EVar "n"))))) (DoLet false false (PVar "boundVars") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "captured") (EApp (EApp (EVar "filterList") (ELam ((PVar "c")) (EApp (EApp (EVar "envHas") (EVar "c")) (EVar "env")))) (EApp (EVar "dedup") (EApp (EApp (EVar "freeVars") (EVar "boundVars")) (EVar "body"))))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLifted") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EApp (EVar "listLen") (EVar "pats")))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLamDefine") (EVar "prog")) (EVar "lamName")) (EVar "pats")) (EVar "captured")) (EApp (EApp (EVar "envRestrict") (EVar "captured")) (EVar "env"))) (EVar "body")))) (DoExpr (EMatch (EVar "captured") (arm (PList) () (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "pats"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "c"))))) (EVar "captured"))) (EApp (EApp (EApp (EApp (EVar "closNewW") (EVar "prog")) (EVar "lamName")) (EApp (EVar "listLen") (EVar "pats"))) (EApp (EVar "listLen") (EVar "captured")))))))))
(DTypeSig false "emitLamDefine" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitLamDefine" ((PVar "outer") (PVar "lamName") (PVar "pats") (PVar "captured") (PVar "capEnv") (PVar "body")) (EBlock (DoLet false false (PVar "prog") (EApp (EVar "progInFn") (EVar "outer"))) (DoLet false false (PVar "arity") (EApp (EVar "listLen") (EVar "pats"))) (DoLet false false (PVar "synthPs") (EApp (EVar "synthWParams") (EVar "arity"))) (DoLet false false (PVar "capPrologue") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "capLoadAt") (EVar "arity"))) (EApp (EVar "indexed") (EVar "captured")))) (DoLet false false (PVar "missLabel") (EApp (EApp (EVar "labelName") (EVar "WN.WClause")) (ELit (LInt 0)))) (DoLet false false (PTuple (PVar "paramTests") (PVar "paramBinds") (PVar "bodyEnv")) (EApp (EApp (EApp (EApp (EApp (EVar "clausePatCodeEnv") (EVar "prog")) (EVar "capEnv")) (EVar "pats")) (EVar "synthPs")) (EVar "missLabel"))) (DoLet false false (PVar "patBoundVars") (EApp (EApp (EDictApp "flatMap") (EVar "patBinders")) (EVar "pats"))) (DoLet false false (PVar "bodyLocals") (EApp (EApp (EVar "filterList") (EApp (EVar "notIn") (EBinOp "++" (EVar "captured") (EVar "patBoundVars")))) (EApp (EVar "dedup") (EApp (EVar "collectExprLocals") (EVar "body"))))) (DoLet false false (PTuple (PVar "selfLocal") (PVar "setup")) (EApp (EApp (EVar "selfClosureW") (EVar "arity")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "captured"))))) (DoLet false false (PVar "localLines") (EBinOp "++" (EBinOp "++" (EVar "selfLocal") (EApp (EApp (EMethodRef "map") (ELam ((PVar "l")) (EApp (EVar "localDeclRef") (EVar "l")))) (EBinOp "++" (EBinOp "++" (EVar "captured") (EVar "patBoundVars")) (EVar "bodyLocals")))) (EApp (EVar "codeParamLocalsW") (EVar "arity")))) (DoLet false false (PVar "bodyLines") (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EVar "bodyEnv")) (EVar "body"))) (DoLet false false (PVar "paramsAndBody") (EIf (EApp (EMethodRef "isEmpty") (EVar "paramTests")) (EBinOp "++" (EVar "paramBinds") (EVar "bodyLines")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "missLabel"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EVar "paramTests") (EVar "paramBinds")) (EVar "bodyLines")))) (EListLit (ELit (LString "end")))) (EApp (EApp (EVar "wasmNonexhTrap") (EApp (EVar "progEmit") (EVar "prog"))) (ELit (LInt 0)))))) (DoLet false false (PVar "scratch") (EApp (EVar "scratchLocalDecls") (EVar "prog"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EBinOp "++" (EVar "localLines") (EVar "scratch")))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "setup") (EVar "capPrologue")) (EApp (EVar "codeParamLoadsW") (EVar "arity"))) (EVar "paramsAndBody")))) (EListLit (ELit (LString "  )")))))))
(DTypeSig false "emitSelfRecLocalBind" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyFun (TyCon "BinderId") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyFun (TyCon "CExpr") (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))))
(DFunDef false "emitSelfRecLocalBind" ((PVar "prog") (PVar "env") (PVar "x") (PVar "bid") (PVar "pats") (PVar "body")) (EBlock (DoLet false false (PVar "gid") (EApp (EVar "freshLamId") (EApp (EVar "progEmit") (EVar "prog")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "bindLgFunctions") (EVar "prog")) (EVar "env")) (EVar "gid")) (EListLit (EApp (EApp (EApp (EApp (EVar "CBind") (EVar "x")) (EListLit (EApp (EApp (EVar "CClause") (EVar "pats")) (EVar "body")))) (EVar "noDeclLoc")) (EVar "bid")))))))
(DTypeSig false "emitLetGroupWith" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))) (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyFun (TyCon "CExpr") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitLetGroupWith" ((PVar "prog") (PVar "env") (PVar "d") (PVar "emitBody") (PVar "binds") (PVar "body")) (EBlock (DoLet false false (PVar "gid") (EApp (EVar "freshLamId") (EApp (EVar "progEmit") (EVar "prog")))) (DoLet false false (PTuple (PVar "valBinds") (PVar "fnBinds")) (EApp (EApp (EVar "partition") (EVar "isValue")) (EVar "binds"))) (DoLet false false (PVar "names") (EApp (EApp (EVar "omFromNames") (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EVar "fnBinds"))) (EVar "omEmpty"))) (DoExpr (EIf (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EVar "names")))) (EApp (EApp (EDictApp "flatMap") (EVar "freeVarsOfBind")) (EVar "valBinds"))) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "wasm W9: unsupported let-group — a VALUE binding's right-hand side calls a sibling FUNCTION of the same group; the value must be computed before the group's closures are built (peer of the native emitter's knot-tying restriction)"))) (EBlock (DoLet false false (PVar "valInit") (EApp (EApp (EApp (EApp (EVar "emitLgValBinds") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "valBinds"))) (DoLet false false (PTuple (PVar "fnInit") (PVar "scope")) (EApp (EApp (EApp (EApp (EVar "bindLgFunctions") (EVar "prog")) (EApp (EApp (EVar "envBindGroups") (EVar "valBinds")) (EVar "env"))) (EVar "gid")) (EVar "fnBinds"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "valInit") (EVar "fnInit")) (EApp (EApp (EVar "emitBody") (EVar "scope")) (EVar "body")))))))))
(DTypeSig false "bindLgFunctions" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env")))))))
(DFunDef false "bindLgFunctions" ((PVar "prog") (PVar "env") (PVar "gid") (PVar "binds")) (EBlock (DoLet false false (PVar "cycles") (EApp (EApp (EVar "planLgCycles") (ELam ((PVar "x")) (EApp (EApp (EVar "envHas") (EVar "x")) (EVar "env")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EVar "b") (EApp (EVar "dedup") (EApp (EVar "freeVarsOfBind") (EVar "b")))))) (EVar "binds")))) (DoLet false false (PVar "bound") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "scope") (PCon "CBind" (PVar "name") (PVar "clauses") PWild (PVar "bid"))) (EApp (EApp (EApp (EApp (EApp (EVar "WD.envBindFunction") (EVar "name")) (EVar "bid")) (EApp (EVar "symNameW") (EApp (EApp (EVar "lgSymbol") (EVar "gid")) (EVar "name")))) (EApp (EVar "clauseArityOf") (EVar "clauses"))) (EVar "scope")))) (EVar "env")) (EVar "binds"))) (DoExpr (EApp (EApp (EVar "forEachU") (ELam ((PVar "cycle")) (EApp (EApp (EVar "forEachU") (EApp (EApp (EApp (EVar "emitLgLifted") (EVar "prog")) (EVar "gid")) (EVar "bound"))) (EFieldAccess (EVar "cycle") "members")))) (EVar "cycles"))) (DoExpr (ETuple (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "installLgCycle") (EVar "prog")) (EVar "gid"))) (EVar "cycles")) (EVar "bound")))))
(DTypeSig false "installLgCycle" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "LgCycle") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "installLgCycle" ((PVar "prog") (PVar "gid") (PVar "cycle")) (EIf (EFieldAccess (EVar "cycle") "constant") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "m")) (EApp (EApp (EApp (EApp (EVar "constLgClosure") (EVar "prog")) (EVar "gid")) (EApp (EVar "bindName") (EFieldAccess (EVar "m") "bind"))) (EApp (EVar "lgArity") (EVar "m"))))) (EFieldAccess (EVar "cycle") "members")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "buildLgClosure") (EVar "prog")) (EVar "gid"))) (EFieldAccess (EVar "cycle") "members")) (EApp (EApp (EDictApp "flatMap") (EVar "fillLgSlots")) (EFieldAccess (EVar "cycle") "members")))))
(DTypeSig false "constLgClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "constLgClosure" ((PVar "prog") (PVar "gid") (PVar "name") (PVar "arity")) (EBinOp "++" (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EApp (EApp (EVar "lgSymbol") (EVar "gid")) (EVar "name"))) (EVar "arity")) (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "name"))))))
(DTypeSig false "buildLgClosure" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "LgMember") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "buildLgClosure" ((PVar "prog") (PVar "gid") (PVar "m")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "bindName") (EFieldAccess (EVar "m") "bind"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "lgArity") (EVar "m"))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EIf (EFieldAccess (EVar "c") "late") (ELit (LString "ref.null eq")) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EFieldAccess (EVar "c") "name")))))) (EFieldAccess (EVar "m") "captures"))) (EApp (EApp (EApp (EApp (EVar "closNewW") (EVar "prog")) (EApp (EApp (EVar "lgSymbol") (EVar "gid")) (EVar "name"))) (EApp (EVar "lgArity") (EVar "m"))) (EApp (EVar "listLen") (EFieldAccess (EVar "m") "captures")))) (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "name"))))))))
(DTypeSig false "fillLgSlots" (TyFun (TyCon "LgMember") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "fillLgSlots" ((PVar "m")) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "c"))) (EIf (EFieldAccess (EVar "c") "late") (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EApp (EVar "bindName") (EFieldAccess (EVar "m") "bind")))) (ELit (LString "ref.cast (ref $clos)")) (ELit (LString "struct.get $clos $env")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EFieldAccess (EVar "c") "name"))) (ELit (LString "array.set $argarr"))) (EListLit)))) (EApp (EVar "indexed") (EFieldAccess (EVar "m") "captures"))))
(DTypeSig false "lgSymbol" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lgSymbol" ((PVar "gid") (PVar "name")) (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WGroup")) (EVar "name")) (EVar "gid")))))
(DTypeSig false "emitLgValBinds" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitLgValBinds" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "xs0")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EListLit)) (clause ((PVar "env") (PCons (PCon "CBind" (PVar "name") (PList (PCon "CClause" (PList) (PVar "rhs"))) PWild (PVar "bid")) (PVar "rest"))) (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "rhs")) (EListLit (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "name"))))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "envBind") (EVar "name")) (EVar "bid")) (EVar "env"))) (EVar "rest")))) (clause ((PVar "env") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest"))))) (EApp (EApp (EVar "go") (EVar "env0")) (EVar "xs0"))))
(DTypeSig false "emitLgLifted" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "Env") (TyFun (TyCon "LgMember") (TyCon "Unit"))))))
(DFunDef false "emitLgLifted" ((PVar "prog") (PVar "gid") (PVar "groupEnv") (PVar "m")) (EBlock (DoLet false false (PCon "CBind" (PVar "name") (PVar "clauses") (PVar "bindLoc") PWild) (EFieldAccess (EVar "m") "bind")) (DoLet false false (PVar "lamName") (EApp (EApp (EVar "lgSymbol") (EVar "gid")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "noteFuncRef") (EVar "prog")) (EVar "lamName"))) (DoLet false false (PVar "arity") (EApp (EVar "lgArity") (EVar "m"))) (DoLet false false (PVar "captured") (EApp (EApp (EMethodRef "map") (ELam ((PVar "c")) (EFieldAccess (EVar "c") "name"))) (EFieldAccess (EVar "m") "captures"))) (DoLet false false (PVar "siblings") (EBinOp "++" (EIf (EFieldAccess (EVar "m") "readsSelf") (EListLit (EVar "name")) (EListLit)) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EFieldAccess (EVar "m") "constants")))) (DoLet false false (PVar "params") (EApp (EVar "synthWParams") (EVar "arity"))) (DoLet false false (PVar "memberProg") (EBinOp "|>" (EBinOp "|>" (EVar "prog") (EApp (EApp (EApp (EVar "progForBinding") (EBinOp "++" (ELit (LString "lg:")) (EVar "name"))) (EVar "bindLoc")) (EApp (EApp (EVar "sitePackedW") (EApp (EVar "progEmit") (EVar "prog"))) (EVar "bindLoc")))) (EApp (EApp (EApp (EVar "progWithSelfLoop") (EApp (EVar "symNameW") (EVar "lamName"))) (EVar "params")) (EVar "True")))) (DoLet false false (PVar "capPrologue") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "capLoadAt") (EVar "arity"))) (EApp (EVar "indexed") (EVar "captured")))) (DoLet false false (PVar "selfPrologue") (EIf (EFieldAccess (EVar "m") "readsSelf") (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "syntheticLocalName") (EVar "WN.WAbiSelf")) (ELit (LInt 0))))) (ELit (LString ""))) (EBinOp "++" (ELit (LString "local.set $")) (EApp (EVar "gname") (EVar "name")))) (EListLit))) (DoLet false false (PVar "constPrologue") (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "x") (PVar "xArity"))) (EApp (EApp (EApp (EApp (EVar "constLgClosure") (EVar "prog")) (EVar "gid")) (EVar "x")) (EVar "xArity")))) (EFieldAccess (EVar "m") "constants"))) (DoLet false false (PVar "bodyLines") (EApp (EApp (EApp (EApp (EVar "emitClausesW") (EVar "memberProg")) (EApp (EApp (EVar "envRestrict") (EBinOp "++" (EVar "captured") (EVar "siblings"))) (EVar "groupEnv"))) (EVar "params")) (EVar "clauses"))) (DoLet false false (PVar "boundLocals") (EApp (EVar "dedup") (EApp (EVar "clauseLocals") (EVar "clauses")))) (DoLet false false (PVar "bodyLocals") (EApp (EApp (EVar "filterList") (EApp (EVar "notIn") (EBinOp "++" (EVar "captured") (EVar "siblings")))) (EVar "boundLocals"))) (DoLet false false (PVar "closed") (EBinOp "++" (EBinOp "++" (EVar "capPrologue") (EVar "selfPrologue")) (EVar "constPrologue"))) (DoLet false false (PVar "rebinds") (EApp (EApp (EVar "anyList") (ELam ((PVar "x")) (EApp (EApp (EVar "contains") (EVar "x")) (EBinOp "++" (EVar "captured") (EVar "siblings"))))) (EVar "boundLocals"))) (DoLet false false (PTuple (PVar "selfLocal") (PVar "setup")) (EApp (EApp (EVar "selfClosureW") (EVar "arity")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "captured"))))) (DoLet false false (PVar "localLines") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "selfLocal") (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "(local $")) (EApp (EVar "gname") (EVar "n"))) (ELit (LString " (ref eq))"))))) (EVar "siblings"))) (EApp (EVar "codeParamLocalsW") (EVar "arity"))) (EApp (EApp (EMethodRef "map") (EVar "localDeclRef")) (EBinOp "++" (EVar "captured") (EVar "bodyLocals")))) (EApp (EVar "scratchLocalDecls") (EVar "memberProg")))) (DoLet false false (PVar "def") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EApp (EApp (EVar "codeHeadW") (EVar "lamName")) (EVar "arity"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString "  ")) (EVar "$sec$s")))) (EVar "localLines"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EVar "setup") (EApp (EVar "codeParamLoadsW") (EVar "arity"))) (EIf (EVar "rebinds") (EApp (EApp (EVar "selfLoopBodyW") (EVar "memberProg")) (EBinOp "++" (EVar "closed") (EVar "bodyLines"))) (EBinOp "++" (EVar "closed") (EApp (EApp (EVar "selfLoopBodyW") (EVar "memberProg")) (EVar "bodyLines"))))))) (EListLit (ELit (LString "  )"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "addLifted") (EVar "prog")) (EVar "lamName")) (EApp (EVar "codeShapeW") (EVar "arity"))) (EVar "def")))))
(DTypeSig false "lgArity" (TyFun (TyCon "LgMember") (TyCon "Int")))
(DFunDef false "lgArity" ((PVar "m")) (EApp (EVar "clauseArityOf") (EApp (EVar "lgClauses") (EFieldAccess (EVar "m") "bind"))))
(DTypeSig false "lgClauses" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "CClause"))))
(DFunDef false "lgClauses" ((PCon "CBind" PWild (PVar "clauses") PWild PWild)) (EVar "clauses"))
(DTypeSig false "freeVarsOfBind" (TyFun (TyCon "CBind") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "freeVarsOfBind" ((PVar "b")) (EApp (EApp (EVar "freeVarsClauses") (EVar "omEmpty")) (EApp (EVar "lgClauses") (EVar "b"))))
(DTypeSig false "emitCtorConstruct" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitCtorConstruct" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ctor") (PVar "args")) (EBlock (DoLet false false (PVar "arity") (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))) (DoExpr (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "ctor")))) (ELit (LString "ref.i31"))) (EBlock (DoLet false false (PVar "tagField") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "ctor")))))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "args"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "tagField") (EVar "argInstrs")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor"))))))))))))
(DTypeSig false "emitTupleRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitTupleRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "es")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "es"))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "es"))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 0"))) (EVar "argInstrs")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EApp (EVar "tupleCtorName") (EVar "n"))))))))))
(DTypeSig false "emitListRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitListRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "es")) (EBlock (DoLet false false (PVar "prefixes") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "x")) (EBinOp "++" (EListLit (ELit (LString "i32.const 0"))) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "x"))))) (EVar "es"))) (DoLet false false (PVar "nilTerm") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "syntheticCtorOrdinal") (ELit (LString "Nil"))))) (ELit (LString "ref.i31")))) (DoLet false false (PVar "closers") (EApp (EApp (EVar "replicate") (EApp (EVar "listLen") (EVar "es"))) (ELit (LString "struct.new $C_Cons")))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "prefixes") (EVar "nilTerm")) (EVar "closers")))))
(DTypeSig false "emitRangeListRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitRangeListRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "lo") (PVar "hi") (PVar "incl")) (EBlock (DoLet false false (PVar "loI") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo"))) (DoLet false false (PVar "hiI") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hi"))) (DoLet false false (PVar "accL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rlacc")) (EVar "d"))) (DoLet false false (PVar "iL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rli")) (EVar "d"))) (DoLet false false (PVar "loL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rllo")) (EVar "d"))) (DoLet false false (PVar "adj") (EIf (EVar "incl") (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.add"))) (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "loI") (EVar "hiI")) (EVar "adj")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "loL")))) (EListLit (ELit (LString "i32.const 1")) (ELit (LString "ref.i31")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "accL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "loL")) (ELit (LString "i64.sub")) (ELit (LString "i64.const 1")) (ELit (LString "i64.sub")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "block ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRld")) (EVar "d"))) (EBinOp "++" (ELit (LString "loop ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRll")) (EVar "d"))))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.const 0")) (ELit (LString "i64.lt_s")) (EBinOp "++" (ELit (LString "br_if ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRld")) (EVar "d"))))) (EListLit (ELit (LString "i32.const 0")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "loL")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.add")) (EApp (EVar "boxIntW") (EVar "prog")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "accL")))) (EListLit (ELit (LString "struct.new $C_Cons")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "accL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.const 1")) (ELit (LString "i64.sub")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRll")) (EVar "d"))) (ELit (LString "end")) (ELit (LString "end")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "accL")))))))
(DTypeSig false "emitArrayCreateRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitArrayCreateRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "es")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "listLen") (EVar "es"))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (EVar "newFixedMax")) (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "a")))) (EVar "es")) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $arr ")) (EApp (EVar "intToString") (EVar "n"))))) (EBlock (DoLet false false (PVar "arrL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Raarr")) (EVar "d"))) (DoLet false true (PVar "copyPart") (ELam ((PVar "at")) (ELam ((PVar "part")) (EBlock (DoLet false false (PVar "m") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "part")))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "arrL")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "at")))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EVar "a")))) (EVar "part"))) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $arr ")) (EVar "m")) (ELit (LString "i32.const 0")) (EBinOp "++" (ELit (LString "i32.const ")) (EVar "m")) (ELit (LString "array.copy $arr $arr"))))))))) (DoExpr (EBinOp "++" (EBinOp "++" (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "n"))) (ELit (LString "array.new $arr")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "arrL"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PTuple (PVar "i") (PVar "part"))) (EApp (EApp (EVar "copyPart") (EBinOp "*" (EVar "i") (EVar "newFixedMax"))) (EVar "part")))) (EApp (EVar "indexed") (EApp (EApp (EVar "chunks") (EVar "newFixedMax")) (EVar "es"))))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "arrL")) (ELit (LString "ref.as_non_null"))))))))))
(DTypeSig false "newFixedMax" (TyCon "Int"))
(DFunDef false "newFixedMax" () (ELit (LInt 10000)))
(DTypeSig false "emitRangeArrayRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyFun (TyCon "Bool") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitRangeArrayRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "lo") (PVar "hi") (PVar "incl")) (EBlock (DoLet false false (PVar "loI") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "lo"))) (DoLet false false (PVar "hiI") (EApp (EApp (EApp (EApp (EVar "emitIntRawW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "hi"))) (DoLet false false (PVar "arrL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Raarr")) (EVar "d"))) (DoLet false false (PVar "iL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rai")) (EVar "d"))) (DoLet false false (PVar "loL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Ralo")) (EVar "d"))) (DoLet false false (PVar "cntL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Racnt")) (EVar "d"))) (DoLet false false (PVar "adj") (EIf (EVar "incl") (EListLit (ELit (LString "i64.const 1")) (ELit (LString "i64.add"))) (EListLit))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "loI") (EVar "hiI")) (EVar "adj")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "cntL")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "loL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "loL")) (ELit (LString "i64.sub")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "cntL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (ELit (LString "i64.const 0")) (ELit (LString "i64.lt_s")) (ELit (LString "if")) (ELit (LString "i64.const 0")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "cntL")) (ELit (LString "end")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (ELit (LString "i64.const 2147483647")) (ELit (LString "i64.gt_s")) (ELit (LString "if")) (ELit (LString "i64.const 2147483647")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "cntL")) (ELit (LString "end")))) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (ELit (LString "i32.wrap_i64")) (ELit (LString "array.new $arr")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "arrL")))) (EListLit (ELit (LString "i32.const 0")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "block ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRad")) (EVar "d"))) (EBinOp "++" (ELit (LString "loop ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRal")) (EVar "d"))))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.extend_i32_u")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "cntL")) (ELit (LString "i64.ge_s")) (EBinOp "++" (ELit (LString "br_if ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRad")) (EVar "d"))))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "arrL")) (ELit (LString "ref.as_non_null")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "loL")) (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i64.extend_i32_u")) (ELit (LString "i64.add")) (EApp (EVar "boxIntW") (EVar "prog")))) (EListLit (ELit (LString "array.set $arr")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "iL")) (ELit (LString "i32.const 1")) (ELit (LString "i32.add")) (EBinOp "++" (ELit (LString "local.set ")) (EVar "iL")))) (EListLit (EBinOp "++" (ELit (LString "br ")) (EApp (EApp (EVar "labelName") (EVar "WN.WLabelRal")) (EVar "d"))) (ELit (LString "end")) (ELit (LString "end")))) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "arrL")) (ELit (LString "ref.as_non_null")))))))
(DTypeSig false "emitRecordRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitRecordRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "name") (PVar "fields")) (EBlock (DoLet false false (PVar "tagField") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "name")))))) (DoLet false false (PVar "argInstrs") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "f")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EApp (EVar "cFieldExpr") (EVar "f"))))) (EVar "fields"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "tagField") (EVar "argInstrs")) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "name")))))))))
(DTypeSig false "emitFieldAccessRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "emitFieldAccessRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ex") (PVar "label") (PVar "recName") (PVar "ord")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "label") (ELit (LString "value"))) (EBinOp "<" (EVar "ord") (ELit (LInt 0)))) (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (ELit (LString "ref.cast (ref $refbox)")) (ELit (LString "struct.get $refbox 0")))) (EIf (EBinOp ">=" (EVar "ord") (ELit (LInt 0))) (EBlock (DoLet false false (PVar "struct") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EApp (EApp (EVar "fieldReadStruct") (EVar "prog")) (EVar "recName")) (EVar "ord")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EVar "$core.display") (EVar "struct"))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EVar "struct"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "ord") (ELit (LInt 1)))))) (ELit (LString ""))))))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "ref-mode: CFieldAccess on unknown field '")) (EVar "label")) (ELit (LString "' (no record ctor in the field-order table)")))))))
(DTypeSig false "emitRecordUpdateRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitRecordUpdateRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "recName") (PVar "base") (PVar "fields")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUpdateCopy") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "recName")) (EVar "base")) (EVar "fields")))
(DTypeSig false "emitVariantUpdateRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitVariantUpdateRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "con") (PVar "base") (PVar "fields")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitUpdateCopy") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "con")) (EVar "base")) (EVar "fields")))
(DTypeSig false "emitUpdateCopy" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitUpdateCopy" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ctor") (PVar "base") (PVar "fields")) (EBlock (DoLet false false (PVar "bL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.W7Rub")) (EVar "d"))) (DoLet false false (PVar "baseI") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "base")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor")))) (ELit (LString ")"))) (EBinOp "++" (ELit (LString "local.set ")) (EVar "bL"))))) (DoLet false false (PVar "tagField") (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EApp (EVar "ctorOrdinal") (EVar "prog")) (EVar "ctor")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "baseI") (EVar "tagField")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "idx")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "oneUpdateField") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ctor")) (EVar "bL")) (EVar "fields")) (EVar "idx")))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EApp (EApp (EVar "ctorArity") (EVar "prog")) (EVar "ctor"))))) (EListLit (EBinOp "++" (ELit (LString "struct.new $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor")))))))))
(DTypeSig false "oneUpdateField" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "oneUpdateField" ((PVar "prog") (PVar "env") (PVar "d") (PVar "ctor") (PVar "bL") (PVar "fields") (PVar "idx")) (EMatch (EApp (EApp (EVar "findUpdateExpr") (EVar "idx")) (EVar "fields")) (arm (PCon "Some" (PVar "ex")) () (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EVar "ex"))) (arm (PCon "None") () (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "bL")) (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor")))) (ELit (LString ")"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "struct.get $")) (EApp (EVar "$core.display") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "ctorStructName") (EVar "ctor"))))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "+" (EVar "idx") (ELit (LInt 1)))))) (ELit (LString "")))))))
(DTypeSig false "findUpdateExpr" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CField")) (TyApp (TyCon "Option") (TyCon "CExpr")))))
(DFunDef false "findUpdateExpr" (PWild (PList)) (EVar "None"))
(DFunDef false "findUpdateExpr" ((PVar "idx") (PCons (PCon "CField" PWild (PVar "o") (PVar "ex")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "o") (EVar "idx")) (EApp (EVar "Some") (EVar "ex")) (EApp (EApp (EVar "findUpdateExpr") (EVar "idx")) (EVar "rest"))))
(DData Private "MatchW" () ((variant "MatchW" (ConNamed (field "prog" (TyCon "Prog")) (field "env" (TyCon "Env")) (field "root" (TyApp (TyCon "List") (TyCon "String"))) (field "arms" (TyApp (TyCon "List") (TyCon "CArm"))) (field "exit" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "emitDecisionRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitDecisionRef" ((PVar "prog") (PVar "env") (PVar "d") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "st") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "scrut"))) (DoLet false false (PVar "scrutL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WScratch")) (EVar "d"))) (DoLet false false (PVar "label") (EApp (EApp (EVar "labelName") (EVar "WN.WDecision")) (EVar "d"))) (DoLet false false (PVar "shared") (EApp (EApp (EApp (EVar "orArms") (EBinOp "++" (ELit (LString "$or")) (EApp (EVar "intToString") (EBinOp "+" (EVar "d") (ELit (LInt 1)))))) (EVar "arms")) (EVar "tree"))) (DoLet false false (PVar "m") (ERecordCreate "MatchW" ((fa "prog" (EApp (EApp (EVar "progWithOrBlocks") (EVar "shared")) (EVar "prog"))) (fa "env" (EVar "env")) (fa "root" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "scrutL")))) (fa "arms" (EVar "arms")) (fa "exit" (EApp (EVar "Some") (EVar "label")))))) (DoLet false false (PVar "treeCode") (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EListLit (EFieldAccess (EVar "m") "root"))) (EVar "tree"))) (DoLet false false (PVar "body") (EApp (EApp (EApp (EApp (EVar "withOrBodies") (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "label")))) (ELam ((PVar "a")) (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EApp (EApp (EVar "orBodyEnv") (EVar "env")) (EVar "a"))) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EFieldAccess (EVar "a") "oaBody")))) (EVar "treeCode")) (EVar "shared"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "st") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "scrutL")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "block ")) (EVar "label")) (ELit (LString " (result (ref eq))"))))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "end")))))))
(DTypeSig false "emitDecisionTail" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitDecisionTail" ((PVar "prog") (PVar "env") (PVar "scrut") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "st") (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (ELit (LInt 0))) (EVar "scrut"))) (DoLet false false (PVar "scrutL") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WScratch")) (ELit (LInt 0)))) (DoLet false false (PVar "shared") (EApp (EApp (EApp (EVar "orArms") (ELit (LString "$ort"))) (EVar "arms")) (EVar "tree"))) (DoLet false false (PVar "m") (ERecordCreate "MatchW" ((fa "prog" (EApp (EApp (EVar "progWithOrBlocks") (EVar "shared")) (EVar "prog"))) (fa "env" (EVar "env")) (fa "root" (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "scrutL")))) (fa "arms" (EVar "arms")) (fa "exit" (EVar "None"))))) (DoLet false false (PVar "treeCode") (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (ELit (LInt 1))) (EListLit (EFieldAccess (EVar "m") "root"))) (EVar "tree"))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "st") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "scrutL")))) (EApp (EApp (EApp (EApp (EVar "withOrBodies") (EListLit (ELit (LString "unreachable")))) (ELam ((PVar "a")) (EApp (EApp (EApp (EVar "emitRefTail") (EVar "prog")) (EApp (EApp (EVar "orBodyEnv") (EVar "env")) (EVar "a"))) (EFieldAccess (EVar "a") "oaBody")))) (EVar "treeCode")) (EVar "shared"))))))
(DTypeSig false "emitTreeW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "emitTreeW" ((PVar "m") (PVar "d")) (ELetGroup ((lgb "go" (clause (PWild (PCon "CTFail" (PVar "fs"))) (EApp (EApp (EVar "wasmFailTrap") (EApp (EVar "progEmit") (EFieldAccess (EVar "m") "prog"))) (EVar "fs"))) (clause (PWild (PCon "CTLeaf" (PVar "i"))) (EApp (EApp (EApp (EVar "emitLeafW") (EVar "m")) (EVar "d")) (EVar "i"))) (clause ((PVar "occs") (PCon "CTGuard" (PVar "i") (PVar "fail"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitGuardArmW") (EVar "m")) (EVar "d")) (EVar "occs")) (EVar "i")) (EVar "fail"))) (clause ((PVar "occs") (PCon "CTDrop" (PVar "sub"))) (EApp (EApp (EVar "go") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "occs"))) (EMethodRef "sub"))) (clause ((PVar "occs") (PCon "CTSwitch" (PVar "branches") (PVar "dft"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitSwitchW") (EVar "m")) (EVar "d")) (EVar "occs")) (EVar "branches")) (EVar "dft"))))) (EVar "go")))
(DTypeSig false "emitLeafW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "emitLeafW" ((PVar "m") (PVar "d") (PVar "i")) (EMatch (EApp (EApp (EApp (EVar "leafArm") (EFieldAccess (EVar "m") "prog")) (EFieldAccess (EVar "m") "arms")) (EVar "i")) (arm (PCon "Some" (PTuple (PVar "pat") PWild (PVar "body") (PVar "share"))) () (EBlock (DoLet false false (PTuple (PVar "binds") (PVar "env")) (EApp (EApp (EApp (EApp (EVar "bindPatRef") (EFieldAccess (EVar "m") "prog")) (EFieldAccess (EVar "m") "env")) (EVar "pat")) (EFieldAccess (EVar "m") "root"))) (DoExpr (EBinOp "++" (EVar "binds") (EApp (EApp (EApp (EApp (EApp (EVar "armExitW") (EVar "m")) (EVar "env")) (EVar "d")) (EVar "body")) (EVar "share")))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EFieldAccess (EVar "m") "prog")) (ELit (LString "ref-mode: decision arm index out of range"))))))
(DTypeSig false "armExitW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "Option") (TyCon "OrArm")) (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "armExitW" (PWild PWild PWild PWild (PCon "Some" (PVar "shared"))) (EApp (EVar "orBlockExit") (EVar "shared")))
(DFunDef false "armExitW" ((PVar "m") (PVar "env") (PVar "d") (PVar "body") (PCon "None")) (EMatch (EFieldAccess (EVar "m") "exit") (arm (PCon "Some" (PVar "label")) () (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EFieldAccess (EVar "m") "prog")) (EVar "env")) (EVar "d")) (EVar "body")) (EListLit (EBinOp "++" (ELit (LString "br ")) (EVar "label"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "emitRefTail") (EFieldAccess (EVar "m") "prog")) (EVar "env")) (EVar "body")))))
(DTypeSig false "emitGuardArmW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitGuardArmW" ((PVar "m") (PVar "d") (PVar "occs") (PVar "i") (PVar "fail")) (EMatch (EApp (EApp (EApp (EVar "leafArm") (EFieldAccess (EVar "m") "prog")) (EFieldAccess (EVar "m") "arms")) (EVar "i")) (arm (PCon "Some" (PTuple (PVar "pat") (PVar "guards") (PVar "body") (PVar "share"))) () (EBlock (DoLet false false (PVar "family") (EMatch (EFieldAccess (EVar "m") "exit") (arm (PCon "Some" PWild) () (EVar "WN.WGuardValue")) (arm (PCon "None") () (EVar "WN.WGuardTail")))) (DoLet false false (PVar "label") (EApp (EApp (EVar "labelName") (EVar "family")) (EVar "d"))) (DoLet false false (PTuple (PVar "tests") (PVar "binds") (PVar "patEnv")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EFieldAccess (EVar "m") "prog")) (EVar "pat")) (EFieldAccess (EVar "m") "root")) (EVar "label")) (EFieldAccess (EVar "m") "env"))) (DoLet false false (PTuple (PVar "guardCode") (PVar "env")) (EApp (EApp (EApp (EApp (EApp (EVar "emitGuardChainRef") (EFieldAccess (EVar "m") "prog")) (EVar "patEnv")) (EVar "d")) (EVar "label")) (EVar "guards"))) (DoLet false false (PVar "armCode") (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "block ")) (EVar "label"))) (EApp (EVar "indent") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "tests") (EVar "binds")) (EVar "guardCode")) (EApp (EApp (EApp (EApp (EApp (EVar "armExitW") (EVar "m")) (EVar "env")) (EVar "d")) (EVar "body")) (EVar "share"))))) (EListLit (ELit (LString "end"))))) (DoExpr (EBinOp "++" (EVar "armCode") (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "occs")) (EVar "fail")))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EFieldAccess (EVar "m") "prog")) (ELit (LString "ref-mode: guarded arm index out of range"))))))
(DTypeSig false "emitGuardChainRef" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyCon "Env"))))))))
(DFunDef false "emitGuardChainRef" ((PVar "prog") (PVar "env0") (PVar "d") (PVar "label")) (ELetGroup ((lgb "go" (clause ((PVar "env") (PList)) (ETuple (EListLit) (EVar "env"))) (clause ((PVar "env") (PCons (PCon "CGBool" (PVar "g")) (PVar "rest"))) (EBlock (DoLet false false (PVar "check") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitCondW") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "g")) (EListLit (ELit (LString "i32.eqz")) (EBinOp "++" (ELit (LString "br_if ")) (EVar "label"))))) (DoLet false false (PTuple (PVar "more") (PVar "env2")) (EApp (EApp (EVar "go") (EVar "env")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EVar "check") (EVar "more")) (EVar "env2"))))) (clause ((PVar "env") (PCons (PCon "CGBind" (PVar "p") (PVar "ex")) (PVar "rest"))) (EBlock (DoLet false false (PVar "sv") (EApp (EApp (EApp (EVar "scratchLocal") (EVar "prog")) (EVar "WN.WGuard")) (ELit (LInt 0)))) (DoLet false false (PVar "rhs") (EBinOp "++" (EApp (EApp (EApp (EApp (EVar "emitRefExpr") (EVar "prog")) (EVar "env")) (EVar "d")) (EVar "ex")) (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "sv"))))) (DoLet false false (PTuple (PVar "tests") (PVar "binds") (PVar "env2")) (EApp (EApp (EApp (EApp (EApp (EVar "patTestBind") (EVar "prog")) (EVar "p")) (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "sv")))) (EVar "label")) (EVar "env"))) (DoLet false false (PTuple (PVar "more") (PVar "env3")) (EApp (EApp (EVar "go") (EVar "env2")) (EVar "rest"))) (DoExpr (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "rhs") (EVar "tests")) (EVar "binds")) (EVar "more")) (EVar "env3"))))))) (EApp (EVar "go") (EVar "env0"))))
(DTypeSig false "emitSwitchW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PList) PWild (PVar "dft")) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EListLit)) (EVar "dft")))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PCons PWild (PVar "rest")) (PList) (PVar "dft")) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "rest")) (EVar "dft")))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PCons (PVar "foc") (PVar "rest")) (PAs "branches" (PCons (PCon "CTBranch" (PCon "HLit" PWild) PWild) PWild)) (PVar "dft")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLitSwitchW") (EVar "m")) (EVar "d")) (EVar "foc")) (EVar "rest")) (EVar "branches")) (EVar "dft")))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PCons PWild (PVar "rest")) (PCons (PCon "CTBranch" (PCon "HUnit") (PVar "sub")) PWild) PWild) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "rest")) (EMethodRef "sub")))
(DFunDef false "emitSwitchW" ((PVar "m") (PVar "d") (PCons (PVar "foc") (PVar "rest")) (PAs "branches" (PCons (PCon "CTBranch" (PVar "h") PWild) PWild)) (PVar "dft")) (EMatch (EApp (EVar "conHeadInfo") (EVar "h")) (arm (PCon "Some" PWild) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitConSwitchW") (EVar "m")) (EVar "d")) (EVar "foc")) (EVar "rest")) (EVar "branches")) (EVar "dft"))) (arm (PCon "None") () (EApp (EApp (EVar "gapLP") (EFieldAccess (EVar "m") "prog")) (ELit (LString "ref-mode: unsupported switch head (constructor / int-literal / unit only)"))))))
(DTypeSig false "emitConSwitchW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitConSwitchW" ((PVar "m") (PVar "d") (PVar "foc") (PVar "rest") (PVar "branches") (PVar "dft")) (EBlock (DoLet false false (PVar "ty") (EApp (EApp (EVar "switchTypeName") (EFieldAccess (EVar "m") "prog")) (EVar "branches"))) (DoLet false false (PVar "nOrd") (EApp (EApp (EVar "typeCtorCount") (EFieldAccess (EVar "m") "prog")) (EVar "ty"))) (DoLet false false (PVar "sv") (EApp (EApp (EApp (EVar "scratchLocal") (EFieldAccess (EVar "m") "prog")) (EVar "WN.WScratch")) (EVar "d"))) (DoLet false false (PVar "svRead") (EListLit (EBinOp "++" (ELit (LString "local.get ")) (EVar "sv")))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "conSwitchSlots") (EApp (EApp (EVar "branchOrdMapW") (EFieldAccess (EVar "m") "prog")) (EVar "branches"))) (EVar "nOrd"))) (DoLet false true (PVar "slotBody") (ELam ((PTuple PWild (PCon "CTBranch" (PVar "h") (PVar "sub")))) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EBinOp "++" (EApp (EApp (EApp (EVar "switchFieldOccs") (EFieldAccess (EVar "m") "prog")) (EVar "svRead")) (EVar "h")) (EVar "rest"))) (EMethodRef "sub")))) (DoLet false false (PVar "family") (EMatch (EFieldAccess (EVar "m") "exit") (arm (PCon "Some" PWild) () (EVar "WN.WSwitch")) (arm (PCon "None") () (EVar "WN.WSwitchTail")))) (DoLet false false (PVar "tower") (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "conSwitchOpen") (EFieldAccess (EVar "m") "prog")) (EVar "family")) (EVar "svRead")) (EVar "ty")) (EVar "d")) (EVar "nOrd")) (EVar "slots")) (arm (PCon "None") () (EApp (EApp (EDictApp "flatMap") (EVar "slotBody")) (EVar "slots"))) (arm (PCon "Some" (PVar "open")) () (EBinOp "++" (EBinOp "++" (EVar "open") (EApp (EVar "conSwitchBodies") (EApp (EApp (EMethodRef "map") (EVar "slotBody")) (EVar "slots")))) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EVar "rest")) (EVar "dft")))))) (DoExpr (EBinOp "++" (EBinOp "++" (EVar "foc") (EListLit (EBinOp "++" (ELit (LString "local.set ")) (EVar "sv")))) (EVar "tower")))))
(DTypeSig false "emitLitSwitchW" (TyFun (TyCon "MatchW") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyFun (TyCon "CTree") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "emitLitSwitchW" ((PVar "m") (PVar "d") (PVar "foc") (PVar "rest") (PVar "branches0") (PVar "dft")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "depth")) (EApp (EApp (EVar "indentBy") (EVar "depth")) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "rest")) (EVar "dft")))) (clause ((PCons (PCon "CTBranch" (PCon "HLit" (PVar "lit")) (PVar "sub")) (PVar "more")) (PVar "depth")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "indentBy") (EVar "depth")) (EBinOp "++" (EApp (EApp (EApp (EVar "litTestW") (EFieldAccess (EVar "m") "prog")) (EVar "foc")) (EVar "lit")) (EListLit (ELit (LString "if"))))) (EApp (EApp (EVar "indentBy") (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EVar "emitTreeW") (EVar "m")) (EVar "d")) (EVar "rest")) (EMethodRef "sub")))) (EApp (EApp (EVar "indentBy") (EVar "depth")) (EListLit (ELit (LString "else"))))) (EApp (EApp (EVar "go") (EVar "more")) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (EApp (EApp (EVar "indentBy") (EVar "depth")) (EListLit (ELit (LString "end")) (ELit (LString "unreachable")))))) (clause (PWild PWild) (EApp (EApp (EVar "gapLP") (EFieldAccess (EVar "m") "prog")) (ELit (LString "ref-mode: unexpected literal switch head")))))) (EApp (EApp (EVar "go") (EVar "branches0")) (ELit (LInt 0)))))
(DTypeSig false "litTestW" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "Lit") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "litTestW" ((PVar "prog") (PVar "foc") (PCon "LInt" (PVar "k"))) (EBinOp "++" (EVar "foc") (EListLit (EApp (EVar "unboxIntW") (EVar "prog")) (EBinOp "++" (ELit (LString "i64.const ")) (EApp (EVar "intToString") (EVar "k"))) (ELit (LString "i64.eq")))))
(DFunDef false "litTestW" (PWild (PVar "foc") (PCon "LChar" (PVar "c"))) (EBinOp "++" (EVar "foc") (EListLit (ELit (LString "ref.cast (ref i31)")) (ELit (LString "i31.get_u")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "c")))))) (ELit (LString "i32.eq")))))
(DFunDef false "litTestW" ((PVar "prog") (PVar "foc") (PCon "LString" (PVar "s"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "foc") (EListLit (ELit (LString "ref.cast (ref $str)")))) (EApp (EApp (EVar "emitLitRef") (EVar "prog")) (EApp (EVar "LString") (EVar "s")))) (EListLit (EApp (EApp (EApp (EVar "rtCallW") (EVar "prog")) (ELit (LString "mdk_str_eq"))) (ELit (LInt 2))))))
(DFunDef false "litTestW" (PWild (PVar "foc") (PCon "LFloat" (PVar "f"))) (EBinOp "++" (EBinOp "++" (EVar "foc") (EApp (EVar "floatLitOperands") (EVar "f"))) (EListLit (ELit (LString "f64.eq")))))
(DFunDef false "litTestW" ((PVar "prog") PWild PWild) (EApp (EApp (EVar "gapLP") (EVar "prog")) (ELit (LString "ref-mode: unexpected literal switch head"))))
