# META
source_lines=362
stages=DESUGAR,MARK
# SOURCE
-- Method slots: the table an instance's dictionary points at, the closure and the
-- wrapper each slot holds, and loading one from a dictionary.

import backend.emit_plan.{MethodSlot(..), SlotCallee, interfaceSlots}
import backend.llvm_emit_apply.{emitArityCall}
import backend.llvm_emit_arrays.{loadFieldDyn}
import backend.llvm_emit_calls.{
  wordProto, directCallWith, rtLine, i64Ops, symRef
}
import backend.llvm_emit_cells.{loadField}
import backend.llvm_emit_closures.{vectorCallPtr, argNames, wordNames}
import backend.llvm_emit_globals.{emitGlobal, registerGlobal}
import backend.llvm_emit_impls.{
  implPats, groupFnName, groupInherits, groupMethodOf, groupKey, groupClauses,
  groupArity
}
import backend.llvm_emit_literals.{noteStaticCell}
import backend.llvm_emit_params.{closParam}
import backend.llvm_emit_shapes.{maxInt, firstClausePats}
import backend.llvm_emit_state.{gapStr, Emit, emitHalfPrelude, ImplGroup}
import backend.llvm_emit_text.{
  withProgramScope, freshLocal, freshReg, liftDefine, emit, DefineSite(..),
  defineHeaderAs
}
import backend.llvm_emit_types.{LTy(..)}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{LlvmParam(..), LlvmSymbol(..)}
import backend.llvm_text_coverage.{CallModifier(..)}
import backend.trmc_analysis.{lengthS}
import frontend.ast.{Pat(..), Route}
import ir.core_ir.{CImplEntry, leadingDictParams, ifaceWordOfKey}
import list.{drop}
import support.ordmap.{omInsert, omLookup, omHasKey}
import support.util.{listLen, lenKey, isEmptyL}

-- The field of dictionary [iface]'s slot [i]: a constant past the supers, or in
-- the prelude half of a prelude-object build, the slot index added to the
-- `@mdk.supers.*` constant (see `loadSlot`).
export
slotFieldWord : Emit -> String -> Int -> String
slotFieldWord e iface i =
  if e.input.emitHalf == emitHalfPrelude then
    let supers = freshReg e
    emit e "  \{supers} = load i64, ptr @\{symRef e (superCountGlobal e iface)}"
    let field = freshReg e
    emit e "  \{field} = add i64 \{supers}, \{intToString i}"
    field
  else
    intToString (staticSlotField e iface i)

-- the field of [iface]'s slot [i] where the super count is known
staticSlotField : Emit -> String -> Int -> Int
staticSlotField e iface i =
  if isSome !e.hiddenDefines then
    let _ = superCountGlobal e iface
    ()
  superCountOf e iface + i

-- the index of [name]'s slot among [slots], and the slot
export
slotOf : String -> List MethodSlot -> Int -> Option (Int, MethodSlot)
slotOf _ [] _ = None
slotOf name (slot :: rest) i =
  if (slot : MethodSlot).method == name then
    Some (i, slot)
  else
    slotOf name rest (i + 1)

-- the super count of interface [iface]; a word absent from the facts has none
superCountOf : Emit -> String -> Int
superCountOf e iface = optionOr 0 (omLookup iface e.superCounts)

-- The closure in slot [i] of dictionary [dictPtr] of interface [iface], the
-- field after the interface's supers.  A null dictionary traps through
-- `mdk_dispatch_no_impl` instead of being read.  The test carries a comment naming
-- the slot's method, which no symbol in the call names.
--
-- The prelude half of a prelude-object build knows the super count only of an
-- interface that has an instance in the prelude (`DeclFacts.factSupers`), so it
-- reads the count from the interface's `@mdk.supers.*` constant, which the
-- program half defines for every interface a prelude body loads a slot of.
export
loadSlot : Emit -> String -> String -> String -> Int -> String
loadSlot e iface method dictPtr i =
  dictNullTrap e iface method dictPtr
  if e.input.emitHalf == emitHalfPrelude then
    loadFieldDyn e dictPtr (slotFieldWord e iface i)
  else
    loadField e dictPtr (staticSlotField e iface i)

export
dictNullTrap : Emit -> String -> String -> String -> Unit
dictNullTrap e iface method dictPtr =
  let isNull = freshReg e
  emit e "  \{isNull} = icmp eq i64 \{dictPtr}, 0 ; slot \{iface}.\{method}"
  let n = intToString (freshLocal e)
  let trapL = "slotnull" ++ n
  let okL = "slotok" ++ n
  emit e "  br i1 \{isNull}, label %\{trapL}, label %\{okL}"
  emit e (trapL ++ ":")
  emit e (rtLine e "" "void" "mdk_dispatch_no_impl" [])
  emit e "  unreachable"
  emit e (okL ++ ":")

-- The `@mdk.supers.*` constant of interface [iface]: declared by the prelude
-- half, defined by the program half.
superCountGlobal : Emit -> String -> String
superCountGlobal e iface =
  let sym = LN.llvmName (LN.LSuperCount iface)
  if omHasKey sym !e.superCountGlobals then
    sym
  else
    e.superCountGlobals := omInsert sym () !e.superCountGlobals
    let external = e.input.emitHalf == emitHalfPrelude
    withProgramScope e (_ =>
      registerGlobal e external sym "i64"
      emitGlobal e (if external then
        "@\{sym} = external constant i64"
      else
        "@\{sym} = constant i64 \{intToString (superCountOf e iface)}"))
    sym

-- the slot closure words of instance [key]'s dictionary, in slot order
export
slotWords : Emit -> String -> List String
slotWords e key = match omLookup key e.methodTables.instances
  Some table =>
    slotWordsGo
      e
      key
      table.iface
      (interfaceSlots e.methodTables table.iface)
      table.fills
      0
  None =>
    if isEmptyL (interfaceSlots e.methodTables (ifaceWordOfKey key)) then
      []
    else
      [gapStr e "no method table for instance '\{key}'"]

slotWordsGo : Emit ->
  String ->
  String ->
  List MethodSlot ->
  List (List SlotCallee) ->
  Int ->
  List String
slotWordsGo e key iface slots0 fills0 i0 = go slots0 fills0 i0
  where
    go (slot :: slots) (fill :: fills) i =
      slotClosureWord e key iface slot fill i :: go slots fills (i + 1)
    go _ _ _ = []

-- the word of slot [i] of instance [key]: its constant closure, emitted on first
-- use
slotClosureWord : Emit ->
  String ->
  String ->
  MethodSlot ->
  List SlotCallee ->
  Int ->
  String
slotClosureWord e key iface slot fill i =
  let cacheKey = lenKey key ++ intToString i
  match omLookup cacheKey !e.slotCache
    Some closName => "ptrtoint (ptr @" ++ symRef e closName ++ " to i64)"
    None => match fill
      [callee] =>
        let closName = LN.llvmName (LN.LSlotClosure key slot.method)
        e.slotCache := omInsert cacheKey closName !e.slotCache
        emitSlotWrapper e key iface slot callee closName
        "ptrtoint (ptr @" ++ symRef e closName ++ " to i64)"
      _ =>
        gapStr
          e
          "slot '\{slot.method}' of instance '\{key}' has no single callee"

-- Emit slot [slot]'s wrapper for instance [key] and its constant closure
-- [closName].  Both are internal: each half of a prelude-object build emits its
-- own for a prelude instance.
emitSlotWrapper : Emit ->
  String ->
  String ->
  MethodSlot ->
  SlotCallee ->
  String ->
  Unit
emitSlotWrapper e key iface slot callee closName = withProgramScope e (_ =>
  let g =
    optionOrPanic
      "llvm: a method table names no impl group"
      (omLookup (intToString callee.group) !e.implGroupAt)
  let cells = if callee.inherited then 1 else slotReqCount slot g
  let values = maxInt 0 (groupArity g - slot.contextDicts - cells)
  let arity = 1 + slot.contextDicts + values
  let fname = LN.llvmName (LN.LSlotFunction key slot.method)
  liftDefine e (_ =>
    defineHeaderAs
      e
      "define internal"
      LiftedDefine
      fname
      (wordProto (closParam :: slotParamDecls slot.contextDicts values))
    emit e "entry:"
    let (r, _) = emitSlotBody e iface slot callee g values
    emit e ("  ret i64 " ++ r))
  let vectorPtr = vectorCallPtr e arity
  registerGlobal e False closName "[3 x i64]"
  noteStaticCell e closName 3
  emitGlobal
    e
    "@\{closName} = internal constant [3 x i64] [i64 \{intToString arity}, i64 ptrtoint (ptr @\{symRef e fname} to i64), i64 \{vectorPtr}]")

-- the `requires` dictionaries group [g]'s define takes after the method-level ones
export
slotReqCount : MethodSlot -> ImplGroup -> Int
slotReqCount slot g =
  maxInt
    0
    (leadingDictParams (firstClausePats (groupClauses g)) - slot.contextDicts)

slotParamDecls : Int -> Int -> List LlvmParam
slotParamDecls dicts values =
  map (r => LlvmParam "i64" r) (slotParamNames dicts values)

export
slotParamNames : Int -> Int -> List String
slotParamNames dicts values =
  "%dict" :: wordNames "%mw" dicts 0 ++ argNames values

-- The wrapper's body: call group [g]'s define with the method-level dictionaries,
-- the instance's `requires` (stored after the supers and slots) or, for an
-- inherited default, the dictionary itself, then its [values] value parameters.
emitSlotBody : Emit ->
  String ->
  MethodSlot ->
  SlotCallee ->
  ImplGroup ->
  Int ->
  (String, LTy)
emitSlotBody e iface slot callee g values =
  let args = slotGroupArguments e iface slot callee g values
  if lengthS args == groupArity g then
    let r = freshReg e
    let call =
      directCallWith
        e
        MustTailCall
        (Generated (groupFnName g))
        "i64"
        (i64Ops args)
    emit e "  \{r} = \{call}"
    (r, LTInt)
  else
    emitArityCall e (groupFnName g) args (groupArity g) LTInt

export
slotGroupArguments : Emit ->
  String ->
  MethodSlot ->
  SlotCallee ->
  ImplGroup ->
  Int ->
  List String
slotGroupArguments e iface slot callee g values =
  let base =
    superCountOf e iface + listLen (interfaceSlots e.methodTables iface)
  let cellDicts =
    if callee.inherited then
      ["%dict"]
    else
      loadReqDicts e "%dict" (base + slotReqCount slot g) base
  wordNames "%mw" slot.contextDicts 0 ++ cellDicts ++ argNames values

-- the count of leading element-dict params a matched impl's lifted fn expects:
-- `leadingDictParams` applied to THIS entry's own clause — a DIRECT count of the
-- `$dict_*`-named patterns dict_pass prepended, never a subtraction.  Those
-- patterns are the define's own leading parameters, so caller and callee agree by
-- construction rather than by coincidence.  Exact peer of wasm_emit's
-- `implLeadingDictCountOfEntryW`, which made this same choice for #717.
--
-- The result is also the number of per-instance `requires` dicts stored in the boxed
-- dict cell (fields 1..count), so the runtime chain loads exactly that many and
-- prepends them.  Never negative.
implReqCount : Emit -> String -> CImplEntry -> Int
implReqCount _e _name ent = leadingDictParams (implPats ent)

-- #1648: the impl-`requires` dict words a DIRECT (RKey) call to [ent]'s lifted fn is
-- allowed to push — never more than that define actually BINDS.  dict_pass prepends an
-- impl method's `$dict_<method>_<slot>` params only when the body READS one
-- (typecheck.mdk's `usesImplDict` gate), while the CALL site stamps one route per
-- DECLARED `requires` unconditionally.  The two disagree exactly when the body ignores
-- its element dict: `impl Same (Box a) requires Eq a where bar (Box n) = n` is DEFINED
-- `@mdk_impl_Box_bar(i64 %arg0)` and was CALLED `@mdk_impl_Box_bar(i64 0, i64 %t3)`, so
-- the one surviving parameter bound positionally to the (null) DICT slot and the body
-- read a dictionary pointer where its value belonged — SIGSEGV, or a silent wrong
-- answer when nothing reads the mis-bound word.
-- This is the SAME skew, from the SAME cause, that eval already closes in
-- `implDictRoutes` (eval/eval.mdk, #413) and that the RUNTIME slot wrapper already
-- closes in `emitSlotWrapper`'s call (`emitArityCall`) — both by sizing the call from the
-- DEFINITION.  #413's comment claims "emit never had this bug"; that is true of the
-- slot wrapper and false of this static RKey path, which is #1648.  Same formula, so
-- the three now agree by construction: `implReqCount` counts the entry's own leading
-- `$dict_*` patterns DIRECTLY (`leadingDictParams (implPats ent)`) — the define's own
-- leading parameters — of which the first `lengthS methRoutes` are the METHOD-level dicts,
-- leaving this impl's own share.  (It was briefly a SUBTRACTION — clause pattern count
-- less value arity — which is a DIFFERENT quantity for a POINT-FREE clause and reopened
-- #1648 for exactly that shape; see `implReqCount`'s own comment.)  The `maxInt 0`
-- below is vacuous for the count itself (a direct dict count is never negative) and
-- now only guards the `- lengthS methRoutes` subtraction.
-- An impl method that DOES read its
-- dict declares the param, so `implReqCount` covers every stamped route and the list is
-- returned whole: byte-identical for every impl outside this exact skew.
export
implRoutesForDefine : Emit ->
  String ->
  CImplEntry ->
  List Route ->
  List Route ->
  List Route
implRoutesForDefine e name ent methRoutes implRoutes =
  takeRoutes
    (maxInt 0 (implReqCount e name ent - lengthS methRoutes))
    implRoutes

-- the first [n] routes ([] for n <= 0 or a shorter list) — the local `takeN` this
-- module's truncating callers need, with no new import.  Exact peer of wasm_emit's
-- `takeRoutesW`, which the wasm arm has used for the SAME truncation since #717
-- (`emitMethodRef`'s RKey arm).  That arm's comment reads "Native gets away with it
-- (LLVM cdecl silently ignores extra args)"; #1648 is the measurement that it does
-- not — the surplus word shifts the value into the dict slot and the binary faults.
takeRoutes : Int -> List Route -> List Route
takeRoutes n (r :: rest)
  | n > 0 = r :: takeRoutes (n - 1) rest
takeRoutes _ _ = []

-- load dict words [i, n) from the boxed dict cell `dictPtr`.  The head tag is the
-- cell header (offset 0); field i is loaded by `loadField i` (offset 8*(i+1)), stored
-- by emitDictCell via storeFields at the same field indices.
loadReqDicts : Emit -> String -> Int -> Int -> List String
loadReqDicts e dictPtr n i0 = go i0
  where
    go i
      | i >= n = []
      | otherwise = loadField e dictPtr i :: go (i + 1)

-- An inherited default's receiver parameter (it follows the method-level
-- dictionaries), with its interface's super and slot counts.
export
defaultReceiverOf : Emit -> ImplGroup -> Option (String, Int, Int)
defaultReceiverOf e g =
  if groupInherits g then
    let iface = ifaceWordOfKey (groupKey g)
    let slots = interfaceSlots e.methodTables iface
    let nmw = match slotOf (groupMethodOf g) slots 0
      Some (_, slot) => slot.contextDicts
      None => 0
    match drop nmw (firstClausePats (groupClauses g))
      (PVar recv _ _) :: _ => Some (recv, superCountOf e iface, listLen slots)
      _ => None
  else
    None
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "MethodSlot" true) (mem "SlotCallee" false) (mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitArityCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arrays") ((mem "loadFieldDyn" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "rtLine" false) (mem "i64Ops" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "loadField" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "vectorCallPtr" false) (mem "argNames" false) (mem "wordNames" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "implPats" false) (mem "groupFnName" false) (mem "groupInherits" false) (mem "groupMethodOf" false) (mem "groupKey" false) (mem "groupClauses" false) (mem "groupArity" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "noteStaticCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "closParam" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "maxInt" false) (mem "firstClausePats" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapStr" false) (mem "Emit" false) (mem "emitHalfPrelude" false) (mem "ImplGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "withProgramScope" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeaderAs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmParam" true) (mem "LlvmSymbol" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CImplEntry" false) (mem "leadingDictParams" false) (mem "ifaceWordOfKey" false))))
(DUse false (UseGroup ("list") ((mem "drop" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "lenKey" false) (mem "isEmptyL" false))))
(DTypeSig true "slotFieldWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "slotFieldWord" ((PVar "e") (PVar "iface") (PVar "i")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude")) (EBlock (DoLet false false (PVar "supers") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "supers"))) (ELit (LString " = load i64, ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EApp (EVar "superCountGlobal") (EVar "e")) (EVar "iface"))))) (ELit (LString ""))))) (DoLet false false (PVar "field") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "supers"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (DoExpr (EVar "field"))) (EApp (EVar "intToString") (EApp (EApp (EApp (EVar "staticSlotField") (EVar "e")) (EVar "iface")) (EVar "i")))))
(DTypeSig false "staticSlotField" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "staticSlotField" ((PVar "e") (PVar "iface") (PVar "i")) (EBlock (DoExpr (EIf (EApp (EVar "isSome") (EUnOp "!" (EFieldAccess (EVar "e") "hiddenDefines"))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "superCountGlobal") (EVar "e")) (EVar "iface"))) (DoExpr (ELit LUnit))) (ELit LUnit))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "superCountOf") (EVar "e")) (EVar "iface")) (EVar "i")))))
(DTypeSig true "slotOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "MethodSlot")))))))
(DFunDef false "slotOf" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "slotOf" ((PVar "name") (PCons (PVar "slot") (PVar "rest")) (PVar "i")) (EIf (EBinOp "==" (EFieldAccess (EAnnot (EVar "slot") (TyCon "MethodSlot")) "method") (EVar "name")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "slot"))) (EApp (EApp (EApp (EVar "slotOf") (EVar "name")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "superCountOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "superCountOf" ((PVar "e") (PVar "iface")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EFieldAccess (EVar "e") "superCounts"))))
(DTypeSig true "loadSlot" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))))
(DFunDef false "loadSlot" ((PVar "e") (PVar "iface") (PVar "method") (PVar "dictPtr") (PVar "i")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "dictNullTrap") (EVar "e")) (EVar "iface")) (EVar "method")) (EVar "dictPtr"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude")) (EApp (EApp (EApp (EVar "loadFieldDyn") (EVar "e")) (EVar "dictPtr")) (EApp (EApp (EApp (EVar "slotFieldWord") (EVar "e")) (EVar "iface")) (EVar "i"))) (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "dictPtr")) (EApp (EApp (EApp (EVar "staticSlotField") (EVar "e")) (EVar "iface")) (EVar "i")))))))
(DTypeSig true "dictNullTrap" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "dictNullTrap" ((PVar "e") (PVar "iface") (PVar "method") (PVar "dictPtr")) (EBlock (DoLet false false (PVar "isNull") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "isNull"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "dictPtr"))) (ELit (LString ", 0 ; slot "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "trapL") (EBinOp "++" (ELit (LString "slotnull")) (EVar "n"))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "slotok")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "isNull"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "trapL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "trapL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_dispatch_no_impl"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":")))))))
(DTypeSig false "superCountGlobal" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "superCountGlobal" ((PVar "e") (PVar "iface")) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LSuperCount") (EVar "iface")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "superCountGlobals"))) (EVar "sym") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "superCountGlobals")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "superCountGlobals"))))) (DoLet false false (PVar "external") (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude"))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "external")) (EVar "sym")) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EIf (EVar "external") (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString " = external constant i64"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString " = constant i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "superCountOf") (EVar "e")) (EVar "iface"))))) (ELit (LString "")))))))))) (DoExpr (EVar "sym")))))))
(DTypeSig true "slotWords" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "slotWords" ((PVar "e") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "e") "methodTables") "instances")) (arm (PCon "Some" (PVar "table")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotWordsGo") (EVar "e")) (EVar "key")) (EFieldAccess (EVar "table") "iface")) (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EFieldAccess (EVar "table") "iface"))) (EFieldAccess (EVar "table") "fills")) (ELit (LInt 0)))) (arm (PCon "None") () (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EApp (EVar "ifaceWordOfKey") (EVar "key")))) (EListLit) (EListLit (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "no method table for instance '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "'")))))))))
(DTypeSig false "slotWordsGo" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "SlotCallee"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "slotWordsGo" ((PVar "e") (PVar "key") (PVar "iface") (PVar "slots0") (PVar "fills0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "slot") (PVar "slots")) (PCons (PVar "fill") (PVar "fills")) (PVar "i")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotClosureWord") (EVar "e")) (EVar "key")) (EVar "iface")) (EVar "slot")) (EVar "fill")) (EVar "i")) (EApp (EApp (EApp (EVar "go") (EVar "slots")) (EVar "fills")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (clause (PWild PWild PWild) (EListLit)))) (EApp (EApp (EApp (EVar "go") (EVar "slots0")) (EVar "fills0")) (EVar "i0"))))
(DTypeSig false "slotClosureWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyApp (TyCon "List") (TyCon "SlotCallee")) (TyFun (TyCon "Int") (TyCon "String"))))))))
(DFunDef false "slotClosureWord" ((PVar "e") (PVar "key") (PVar "iface") (PVar "slot") (PVar "fill") (PVar "i")) (EBlock (DoLet false false (PVar "cacheKey") (EBinOp "++" (EApp (EVar "lenKey") (EVar "key")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "cacheKey")) (EUnOp "!" (EFieldAccess (EVar "e") "slotCache"))) (arm (PCon "Some" (PVar "closName")) () (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "closName"))) (ELit (LString " to i64)")))) (arm (PCon "None") () (EMatch (EVar "fill") (arm (PList (PVar "callee")) () (EBlock (DoLet false false (PVar "closName") (EApp (EVar "LN.llvmName") (EApp (EApp (EVar "LN.LSlotClosure") (EVar "key")) (EFieldAccess (EVar "slot") "method")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "slotCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "cacheKey")) (EVar "closName")) (EUnOp "!" (EFieldAccess (EVar "e") "slotCache"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSlotWrapper") (EVar "e")) (EVar "key")) (EVar "iface")) (EVar "slot")) (EVar "callee")) (EVar "closName"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "closName"))) (ELit (LString " to i64)")))))) (arm PWild () (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "slot '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "slot") "method"))) (ELit (LString "' of instance '"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' has no single callee")))))))))))
(DTypeSig false "emitSlotWrapper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "emitSlotWrapper" ((PVar "e") (PVar "key") (PVar "iface") (PVar "slot") (PVar "callee") (PVar "closName")) (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "llvm: a method table names no impl group"))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EFieldAccess (EVar "callee") "group"))) (EUnOp "!" (EFieldAccess (EVar "e") "implGroupAt"))))) (DoLet false false (PVar "cells") (EIf (EFieldAccess (EVar "callee") "inherited") (ELit (LInt 1)) (EApp (EApp (EVar "slotReqCount") (EVar "slot")) (EVar "g")))) (DoLet false false (PVar "values") (EApp (EApp (EVar "maxInt") (ELit (LInt 0))) (EBinOp "-" (EBinOp "-" (EApp (EVar "groupArity") (EVar "g")) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cells")))) (DoLet false false (PVar "arity") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "values"))) (DoLet false false (PVar "fname") (EApp (EVar "LN.llvmName") (EApp (EApp (EVar "LN.LSlotFunction") (EVar "key")) (EFieldAccess (EVar "slot") "method")))) (DoExpr (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "fname")) (EApp (EVar "wordProto") (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "slotParamDecls") (EFieldAccess (EVar "slot") "contextDicts")) (EVar "values")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSlotBody") (EVar "e")) (EVar "iface")) (EVar "slot")) (EVar "callee")) (EVar "g")) (EVar "values"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r")))))))) (DoLet false false (PVar "vectorPtr") (EApp (EApp (EVar "vectorCallPtr") (EVar "e")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "closName")) (ELit (LString "[3 x i64]")))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "closName")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "closName"))) (ELit (LString " = internal constant [3 x i64] [i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ", i64 ptrtoint (ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "fname")))) (ELit (LString " to i64), i64 "))) (EApp (EVar "$core.display") (EVar "vectorPtr"))) (ELit (LString "]")))))))))
(DTypeSig true "slotReqCount" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "ImplGroup") (TyCon "Int"))))
(DFunDef false "slotReqCount" ((PVar "slot") (PVar "g")) (EApp (EApp (EVar "maxInt") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "leadingDictParams") (EApp (EVar "firstClausePats") (EApp (EVar "groupClauses") (EVar "g")))) (EFieldAccess (EVar "slot") "contextDicts"))))
(DTypeSig false "slotParamDecls" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam")))))
(DFunDef false "slotParamDecls" ((PVar "dicts") (PVar "values")) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EVar "r")))) (EApp (EApp (EVar "slotParamNames") (EVar "dicts")) (EVar "values"))))
(DTypeSig true "slotParamNames" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "slotParamNames" ((PVar "dicts") (PVar "values")) (EBinOp "::" (ELit (LString "%dict")) (EBinOp "++" (EApp (EApp (EApp (EVar "wordNames") (ELit (LString "%mw"))) (EVar "dicts")) (ELit (LInt 0))) (EApp (EVar "argNames") (EVar "values")))))
(DTypeSig false "emitSlotBody" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplGroup") (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitSlotBody" ((PVar "e") (PVar "iface") (PVar "slot") (PVar "callee") (PVar "g") (PVar "values")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotGroupArguments") (EVar "e")) (EVar "iface")) (EVar "slot")) (EVar "callee")) (EVar "g")) (EVar "values"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "lengthS") (EVar "args")) (EApp (EVar "groupArity") (EVar "g"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EApp (EVar "groupFnName") (EVar "g")))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "args")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTInt")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitArityCall") (EVar "e")) (EApp (EVar "groupFnName") (EVar "g"))) (EVar "args")) (EApp (EVar "groupArity") (EVar "g"))) (EVar "LTInt"))))))
(DTypeSig true "slotGroupArguments" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplGroup") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "slotGroupArguments" ((PVar "e") (PVar "iface") (PVar "slot") (PVar "callee") (PVar "g") (PVar "values")) (EBlock (DoLet false false (PVar "base") (EBinOp "+" (EApp (EApp (EVar "superCountOf") (EVar "e")) (EVar "iface")) (EApp (EVar "listLen") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EVar "iface"))))) (DoLet false false (PVar "cellDicts") (EIf (EFieldAccess (EVar "callee") "inherited") (EListLit (ELit (LString "%dict"))) (EApp (EApp (EApp (EApp (EVar "loadReqDicts") (EVar "e")) (ELit (LString "%dict"))) (EBinOp "+" (EVar "base") (EApp (EApp (EVar "slotReqCount") (EVar "slot")) (EVar "g")))) (EVar "base")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "wordNames") (ELit (LString "%mw"))) (EFieldAccess (EVar "slot") "contextDicts")) (ELit (LInt 0))) (EVar "cellDicts")) (EApp (EVar "argNames") (EVar "values"))))))
(DTypeSig false "implReqCount" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyCon "Int")))))
(DFunDef false "implReqCount" ((PVar "_e") (PVar "_name") (PVar "ent")) (EApp (EVar "leadingDictParams") (EApp (EVar "implPats") (EVar "ent"))))
(DTypeSig true "implRoutesForDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route"))))))))
(DFunDef false "implRoutesForDefine" ((PVar "e") (PVar "name") (PVar "ent") (PVar "methRoutes") (PVar "implRoutes")) (EApp (EApp (EVar "takeRoutes") (EApp (EApp (EVar "maxInt") (ELit (LInt 0))) (EBinOp "-" (EApp (EApp (EApp (EVar "implReqCount") (EVar "e")) (EVar "name")) (EVar "ent")) (EApp (EVar "lengthS") (EVar "methRoutes"))))) (EVar "implRoutes")))
(DTypeSig false "takeRoutes" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "takeRoutes" ((PVar "n") (PCons (PVar "r") (PVar "rest"))) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "takeRoutes") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "takeRoutes" (PWild PWild) (EListLit))
(DTypeSig false "loadReqDicts" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "loadReqDicts" ((PVar "e") (PVar "dictPtr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "dictPtr")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "defaultReceiverOf" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "defaultReceiverOf" ((PVar "e") (PVar "g")) (EIf (EApp (EVar "groupInherits") (EVar "g")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "ifaceWordOfKey") (EApp (EVar "groupKey") (EVar "g")))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EVar "iface"))) (DoLet false false (PVar "nmw") (EMatch (EApp (EApp (EApp (EVar "slotOf") (EApp (EVar "groupMethodOf") (EVar "g"))) (EVar "slots")) (ELit (LInt 0))) (arm (PCon "Some" (PTuple PWild (PVar "slot"))) () (EFieldAccess (EVar "slot") "contextDicts")) (arm (PCon "None") () (ELit (LInt 0))))) (DoExpr (EMatch (EApp (EApp (EVar "drop") (EVar "nmw")) (EApp (EVar "firstClausePats") (EApp (EVar "groupClauses") (EVar "g")))) (arm (PCons (PCon "PVar" (PVar "recv") PWild PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "recv") (EApp (EApp (EVar "superCountOf") (EVar "e")) (EVar "iface")) (EApp (EVar "listLen") (EVar "slots"))))) (arm PWild () (EVar "None"))))) (EVar "None")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "MethodSlot" true) (mem "SlotCallee" false) (mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitArityCall" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arrays") ((mem "loadFieldDyn" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "rtLine" false) (mem "i64Ops" false) (mem "symRef" false))))
(DUse false (UseGroup ("backend" "llvm_emit_cells") ((mem "loadField" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "vectorCallPtr" false) (mem "argNames" false) (mem "wordNames" false))))
(DUse false (UseGroup ("backend" "llvm_emit_globals") ((mem "emitGlobal" false) (mem "registerGlobal" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "implPats" false) (mem "groupFnName" false) (mem "groupInherits" false) (mem "groupMethodOf" false) (mem "groupKey" false) (mem "groupClauses" false) (mem "groupArity" false))))
(DUse false (UseGroup ("backend" "llvm_emit_literals") ((mem "noteStaticCell" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "closParam" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "maxInt" false) (mem "firstClausePats" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "gapStr" false) (mem "Emit" false) (mem "emitHalfPrelude" false) (mem "ImplGroup" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "withProgramScope" false) (mem "freshLocal" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeaderAs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "LlvmParam" true) (mem "LlvmSymbol" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Route" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CImplEntry" false) (mem "leadingDictParams" false) (mem "ifaceWordOfKey" false))))
(DUse false (UseGroup ("list") ((mem "drop" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omInsert" false) (mem "omLookup" false) (mem "omHasKey" false))))
(DUse false (UseGroup ("support" "util") ((mem "listLen" false) (mem "lenKey" false) (mem "isEmptyL" false))))
(DTypeSig true "slotFieldWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "slotFieldWord" ((PVar "e") (PVar "iface") (PVar "i")) (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude")) (EBlock (DoLet false false (PVar "supers") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "supers"))) (ELit (LString " = load i64, ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EApp (EApp (EVar "superCountGlobal") (EVar "e")) (EVar "iface"))))) (ELit (LString ""))))) (DoLet false false (PVar "field") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "field"))) (ELit (LString " = add i64 "))) (EApp (EVar "$core.display") (EVar "supers"))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString ""))))) (DoExpr (EVar "field"))) (EApp (EVar "intToString") (EApp (EApp (EApp (EVar "staticSlotField") (EVar "e")) (EVar "iface")) (EVar "i")))))
(DTypeSig false "staticSlotField" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "staticSlotField" ((PVar "e") (PVar "iface") (PVar "i")) (EBlock (DoExpr (EIf (EApp (EVar "isSome") (EUnOp "!" (EFieldAccess (EVar "e") "hiddenDefines"))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "superCountGlobal") (EVar "e")) (EVar "iface"))) (DoExpr (ELit LUnit))) (ELit LUnit))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "superCountOf") (EVar "e")) (EVar "iface")) (EVar "i")))))
(DTypeSig true "slotOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "MethodSlot")))))))
(DFunDef false "slotOf" (PWild (PList) PWild) (EVar "None"))
(DFunDef false "slotOf" ((PVar "name") (PCons (PVar "slot") (PVar "rest")) (PVar "i")) (EIf (EBinOp "==" (EFieldAccess (EAnnot (EVar "slot") (TyCon "MethodSlot")) "method") (EVar "name")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "slot"))) (EApp (EApp (EApp (EVar "slotOf") (EVar "name")) (EVar "rest")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))
(DTypeSig false "superCountOf" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "superCountOf" ((PVar "e") (PVar "iface")) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EFieldAccess (EVar "e") "superCounts"))))
(DTypeSig true "loadSlot" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "String")))))))
(DFunDef false "loadSlot" ((PVar "e") (PVar "iface") (PVar "method") (PVar "dictPtr") (PVar "i")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "dictNullTrap") (EVar "e")) (EVar "iface")) (EVar "method")) (EVar "dictPtr"))) (DoExpr (EIf (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude")) (EApp (EApp (EApp (EVar "loadFieldDyn") (EVar "e")) (EVar "dictPtr")) (EApp (EApp (EApp (EVar "slotFieldWord") (EVar "e")) (EVar "iface")) (EVar "i"))) (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "dictPtr")) (EApp (EApp (EApp (EVar "staticSlotField") (EVar "e")) (EVar "iface")) (EVar "i")))))))
(DTypeSig true "dictNullTrap" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Unit"))))))
(DFunDef false "dictNullTrap" ((PVar "e") (PVar "iface") (PVar "method") (PVar "dictPtr")) (EBlock (DoLet false false (PVar "isNull") (EApp (EVar "freshReg") (EVar "e"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "isNull"))) (ELit (LString " = icmp eq i64 "))) (EApp (EVar "$core.display") (EVar "dictPtr"))) (ELit (LString ", 0 ; slot "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))) (DoLet false false (PVar "n") (EApp (EVar "intToString") (EApp (EVar "freshLocal") (EVar "e")))) (DoLet false false (PVar "trapL") (EBinOp "++" (ELit (LString "slotnull")) (EVar "n"))) (DoLet false false (PVar "okL") (EBinOp "++" (ELit (LString "slotok")) (EVar "n"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  br i1 ")) (EApp (EVar "$core.display") (EVar "isNull"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "trapL"))) (ELit (LString ", label %"))) (EApp (EVar "$core.display") (EVar "okL"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "trapL") (ELit (LString ":"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_dispatch_no_impl"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EVar "okL") (ELit (LString ":")))))))
(DTypeSig false "superCountGlobal" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "superCountGlobal" ((PVar "e") (PVar "iface")) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LSuperCount") (EVar "iface")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "superCountGlobals"))) (EVar "sym") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "superCountGlobals")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "superCountGlobals"))))) (DoLet false false (PVar "external") (EBinOp "==" (EFieldAccess (EFieldAccess (EVar "e") "input") "emitHalf") (EVar "emitHalfPrelude"))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "external")) (EVar "sym")) (ELit (LString "i64")))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EIf (EVar "external") (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString " = external constant i64"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "sym"))) (ELit (LString " = constant i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EApp (EVar "superCountOf") (EVar "e")) (EVar "iface"))))) (ELit (LString "")))))))))) (DoExpr (EVar "sym")))))))
(DTypeSig true "slotWords" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "slotWords" ((PVar "e") (PVar "key")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EFieldAccess (EVar "e") "methodTables") "instances")) (arm (PCon "Some" (PVar "table")) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotWordsGo") (EVar "e")) (EVar "key")) (EFieldAccess (EVar "table") "iface")) (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EFieldAccess (EVar "table") "iface"))) (EFieldAccess (EVar "table") "fills")) (ELit (LInt 0)))) (arm (PCon "None") () (EIf (EApp (EVar "isEmptyL") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EApp (EVar "ifaceWordOfKey") (EVar "key")))) (EListLit) (EListLit (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "no method table for instance '")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "'")))))))))
(DTypeSig false "slotWordsGo" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "SlotCallee"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "slotWordsGo" ((PVar "e") (PVar "key") (PVar "iface") (PVar "slots0") (PVar "fills0") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PCons (PVar "slot") (PVar "slots")) (PCons (PVar "fill") (PVar "fills")) (PVar "i")) (EBinOp "::" (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotClosureWord") (EVar "e")) (EVar "key")) (EVar "iface")) (EVar "slot")) (EVar "fill")) (EVar "i")) (EApp (EApp (EApp (EVar "go") (EVar "slots")) (EVar "fills")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (clause (PWild PWild PWild) (EListLit)))) (EApp (EApp (EApp (EVar "go") (EVar "slots0")) (EVar "fills0")) (EVar "i0"))))
(DTypeSig false "slotClosureWord" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyApp (TyCon "List") (TyCon "SlotCallee")) (TyFun (TyCon "Int") (TyCon "String"))))))))
(DFunDef false "slotClosureWord" ((PVar "e") (PVar "key") (PVar "iface") (PVar "slot") (PVar "fill") (PVar "i")) (EBlock (DoLet false false (PVar "cacheKey") (EBinOp "++" (EApp (EVar "lenKey") (EVar "key")) (EApp (EVar "intToString") (EVar "i")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "cacheKey")) (EUnOp "!" (EFieldAccess (EVar "e") "slotCache"))) (arm (PCon "Some" (PVar "closName")) () (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "closName"))) (ELit (LString " to i64)")))) (arm (PCon "None") () (EMatch (EVar "fill") (arm (PList (PVar "callee")) () (EBlock (DoLet false false (PVar "closName") (EApp (EVar "LN.llvmName") (EApp (EApp (EVar "LN.LSlotClosure") (EVar "key")) (EFieldAccess (EVar "slot") "method")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "slotCache")) (EApp (EApp (EApp (EVar "omInsert") (EVar "cacheKey")) (EVar "closName")) (EUnOp "!" (EFieldAccess (EVar "e") "slotCache"))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSlotWrapper") (EVar "e")) (EVar "key")) (EVar "iface")) (EVar "slot")) (EVar "callee")) (EVar "closName"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "ptrtoint (ptr @")) (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "closName"))) (ELit (LString " to i64)")))))) (arm PWild () (EApp (EApp (EVar "gapStr") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "slot '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "slot") "method"))) (ELit (LString "' of instance '"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' has no single callee")))))))))))
(DTypeSig false "emitSlotWrapper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "String") (TyCon "Unit"))))))))
(DFunDef false "emitSlotWrapper" ((PVar "e") (PVar "key") (PVar "iface") (PVar "slot") (PVar "callee") (PVar "closName")) (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "optionOrPanic") (ELit (LString "llvm: a method table names no impl group"))) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EFieldAccess (EVar "callee") "group"))) (EUnOp "!" (EFieldAccess (EVar "e") "implGroupAt"))))) (DoLet false false (PVar "cells") (EIf (EFieldAccess (EVar "callee") "inherited") (ELit (LInt 1)) (EApp (EApp (EVar "slotReqCount") (EVar "slot")) (EVar "g")))) (DoLet false false (PVar "values") (EApp (EApp (EVar "maxInt") (ELit (LInt 0))) (EBinOp "-" (EBinOp "-" (EApp (EVar "groupArity") (EVar "g")) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "cells")))) (DoLet false false (PVar "arity") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "values"))) (DoLet false false (PVar "fname") (EApp (EVar "LN.llvmName") (EApp (EApp (EVar "LN.LSlotFunction") (EVar "key")) (EFieldAccess (EVar "slot") "method")))) (DoExpr (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "fname")) (EApp (EVar "wordProto") (EBinOp "::" (EVar "closParam") (EApp (EApp (EVar "slotParamDecls") (EFieldAccess (EVar "slot") "contextDicts")) (EVar "values")))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSlotBody") (EVar "e")) (EVar "iface")) (EVar "slot")) (EVar "callee")) (EVar "g")) (EVar "values"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r")))))))) (DoLet false false (PVar "vectorPtr") (EApp (EApp (EVar "vectorCallPtr") (EVar "e")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "registerGlobal") (EVar "e")) (EVar "False")) (EVar "closName")) (ELit (LString "[3 x i64]")))) (DoExpr (EApp (EApp (EApp (EVar "noteStaticCell") (EVar "e")) (EVar "closName")) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EVar "emitGlobal") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "@")) (EApp (EVar "$core.display") (EVar "closName"))) (ELit (LString " = internal constant [3 x i64] [i64 "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "arity")))) (ELit (LString ", i64 ptrtoint (ptr @"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "symRef") (EVar "e")) (EVar "fname")))) (ELit (LString " to i64), i64 "))) (EApp (EVar "$core.display") (EVar "vectorPtr"))) (ELit (LString "]")))))))))
(DTypeSig true "slotReqCount" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "ImplGroup") (TyCon "Int"))))
(DFunDef false "slotReqCount" ((PVar "slot") (PVar "g")) (EApp (EApp (EVar "maxInt") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "leadingDictParams") (EApp (EVar "firstClausePats") (EApp (EVar "groupClauses") (EVar "g")))) (EFieldAccess (EVar "slot") "contextDicts"))))
(DTypeSig false "slotParamDecls" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "LlvmParam")))))
(DFunDef false "slotParamDecls" ((PVar "dicts") (PVar "values")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EVar "r")))) (EApp (EApp (EVar "slotParamNames") (EVar "dicts")) (EVar "values"))))
(DTypeSig true "slotParamNames" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "slotParamNames" ((PVar "dicts") (PVar "values")) (EBinOp "::" (ELit (LString "%dict")) (EBinOp "++" (EApp (EApp (EApp (EVar "wordNames") (ELit (LString "%mw"))) (EVar "dicts")) (ELit (LInt 0))) (EApp (EVar "argNames") (EVar "values")))))
(DTypeSig false "emitSlotBody" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplGroup") (TyFun (TyCon "Int") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitSlotBody" ((PVar "e") (PVar "iface") (PVar "slot") (PVar "callee") (PVar "g") (PVar "values")) (EBlock (DoLet false false (PVar "args") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotGroupArguments") (EVar "e")) (EVar "iface")) (EVar "slot")) (EVar "callee")) (EVar "g")) (EVar "values"))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "lengthS") (EVar "args")) (EApp (EVar "groupArity") (EVar "g"))) (EBlock (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EApp (EVar "groupFnName") (EVar "g")))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "args")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (ETuple (EVar "r") (EVar "LTInt")))) (EApp (EApp (EApp (EApp (EApp (EVar "emitArityCall") (EVar "e")) (EApp (EVar "groupFnName") (EVar "g"))) (EVar "args")) (EApp (EVar "groupArity") (EVar "g"))) (EVar "LTInt"))))))
(DTypeSig true "slotGroupArguments" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplGroup") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))))
(DFunDef false "slotGroupArguments" ((PVar "e") (PVar "iface") (PVar "slot") (PVar "callee") (PVar "g") (PVar "values")) (EBlock (DoLet false false (PVar "base") (EBinOp "+" (EApp (EApp (EVar "superCountOf") (EVar "e")) (EVar "iface")) (EApp (EVar "listLen") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EVar "iface"))))) (DoLet false false (PVar "cellDicts") (EIf (EFieldAccess (EVar "callee") "inherited") (EListLit (ELit (LString "%dict"))) (EApp (EApp (EApp (EApp (EVar "loadReqDicts") (EVar "e")) (ELit (LString "%dict"))) (EBinOp "+" (EVar "base") (EApp (EApp (EVar "slotReqCount") (EVar "slot")) (EVar "g")))) (EVar "base")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "wordNames") (ELit (LString "%mw"))) (EFieldAccess (EVar "slot") "contextDicts")) (ELit (LInt 0))) (EVar "cellDicts")) (EApp (EVar "argNames") (EVar "values"))))))
(DTypeSig false "implReqCount" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyCon "Int")))))
(DFunDef false "implReqCount" ((PVar "_e") (PVar "_name") (PVar "ent")) (EApp (EVar "leadingDictParams") (EApp (EVar "implPats") (EVar "ent"))))
(DTypeSig true "implRoutesForDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route"))))))))
(DFunDef false "implRoutesForDefine" ((PVar "e") (PVar "name") (PVar "ent") (PVar "methRoutes") (PVar "implRoutes")) (EApp (EApp (EVar "takeRoutes") (EApp (EApp (EVar "maxInt") (ELit (LInt 0))) (EBinOp "-" (EApp (EApp (EApp (EVar "implReqCount") (EVar "e")) (EVar "name")) (EVar "ent")) (EApp (EVar "lengthS") (EVar "methRoutes"))))) (EVar "implRoutes")))
(DTypeSig false "takeRoutes" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "Route")))))
(DFunDef false "takeRoutes" ((PVar "n") (PCons (PVar "r") (PVar "rest"))) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "::" (EVar "r") (EApp (EApp (EVar "takeRoutes") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "takeRoutes" (PWild PWild) (EListLit))
(DTypeSig false "loadReqDicts" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "loadReqDicts" ((PVar "e") (PVar "dictPtr") (PVar "n") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EApp (EVar "loadField") (EVar "e")) (EVar "dictPtr")) (EVar "i")) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig true "defaultReceiverOf" (TyFun (TyCon "Emit") (TyFun (TyCon "ImplGroup") (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "defaultReceiverOf" ((PVar "e") (PVar "g")) (EIf (EApp (EVar "groupInherits") (EVar "g")) (EBlock (DoLet false false (PVar "iface") (EApp (EVar "ifaceWordOfKey") (EApp (EVar "groupKey") (EVar "g")))) (DoLet false false (PVar "slots") (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EVar "iface"))) (DoLet false false (PVar "nmw") (EMatch (EApp (EApp (EApp (EVar "slotOf") (EApp (EVar "groupMethodOf") (EVar "g"))) (EVar "slots")) (ELit (LInt 0))) (arm (PCon "Some" (PTuple PWild (PVar "slot"))) () (EFieldAccess (EVar "slot") "contextDicts")) (arm (PCon "None") () (ELit (LInt 0))))) (DoExpr (EMatch (EApp (EApp (EVar "drop") (EVar "nmw")) (EApp (EVar "firstClausePats") (EApp (EVar "groupClauses") (EVar "g")))) (arm (PCons (PCon "PVar" (PVar "recv") PWild PWild) PWild) () (EApp (EVar "Some") (ETuple (EVar "recv") (EApp (EApp (EVar "superCountOf") (EVar "e")) (EVar "iface")) (EApp (EVar "listLen") (EVar "slots"))))) (arm PWild () (EVar "None"))))) (EVar "None")))
