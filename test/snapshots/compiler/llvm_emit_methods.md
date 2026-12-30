# META
source_lines=340
stages=DESUGAR,MARK
# SOURCE
-- A method occurrence: the call its route selects, and the closure of a method or a
-- constrained function used as a value.

import backend.emit_plan.{interfaceSlots}
import backend.llvm_emit_apply.{emitCallMode, emitApplyAny}
import backend.llvm_emit_arg_dispatch.{emitMethodArgDispatch}
import backend.llvm_emit_arrays.{loadFieldDyn}
import backend.llvm_emit_calls.{
  wordProto, directCallWith, wordCall, rtLine, i64Ops
}
import backend.llvm_emit_closures.{
  loadPapCaptures, argNames, emitClosureAlloc, emitConstClosure, etaParamDecls,
  loadCaptures
}
import backend.llvm_emit_dicts.{
  emitDictApp, emitLocalDictApp, dictWordsOf, dictWordOfRoute, dictOperand
}
import backend.llvm_emit_impls.{
  bareMethodDeclaredArity, implEntryIfaceWord, implForSite, implEntryFnName,
  implGroupsForMethodArity, groupPositionsOf, headGroup, headPos
}
import backend.llvm_emit_params.{tagToLTy}
import backend.llvm_emit_shapes.{maxInt}
import backend.llvm_emit_sigs.{definedArity, isKnownFn}
import backend.llvm_emit_slots.{slotFieldWord, slotOf, implRoutesForDefine}
import backend.llvm_emit_state.{methodReturnsSelf, gapE, Emit}
import backend.llvm_emit_text.{
  generatedName, withProgramScope, freshReg, liftDefine, emit, DefineSite(..),
  defineHeader, defineHeaderAs
}
import backend.llvm_emit_types.{LTy(..), isLocal, dedupS}
import backend.llvm_symbol_names as LN
import backend.llvm_symbols.{
  CallConvention(..), LlvmParam(..), LlvmSymbol(..), Prototype(..)
}
import backend.llvm_text_coverage.{CallModifier(..)}
import backend.trmc_analysis.{lengthS}
import frontend.ast.{Route(..)}
import ir.core_ir.{
  CExpr(..), MethodEvidence(..), givenNames, isGivenRooted, receiverEvidence,
  entryTag, CImplEntry(..), CImplBody(..), CallMode(..)
}
import ir.call_modes.{callModeFor}
import support.ordmap.{OrdMap, omInsert, omHasKey}

-- A `CMethod` carries the route the typechecker resolved.  `RKey` names an impl, so
-- the site is a direct call of that impl's define.  `RDict`, `RDictFwd` and `RProj`
-- name a dictionary of the enclosing function, so the site calls through that
-- dictionary's slot (`emitSlotCall`).  `RNone` is a site the front end left
-- unstamped, dispatched on an argument's constructor tag (`emitMethodArgDispatch`).

-- a method occurrence.  `argOps` are the already-emitted real-argument words (empty
-- for a bare nullary method like `def`).  methRoutes/implRoutes apply method-/
-- instance-level constraint dicts as leading args (D3b-1): on an RKey call into a
-- parametric `requires` impl, each materializes a one-word dict witness prepended
-- ahead of the real args, matching dict_pass's leading `$dict_<method>_<slot>`
-- params.  Both empty for an unconstrained impl ⇒ the plain direct call.
--
-- [iface] is the `ifaceWordOf` word of the interface the occurrence resolved to:
-- every lookup below narrows the method's entries to that interface's before it
-- matches a tag (`narrowImplsByIface`), so two interfaces' same-spelled methods are
-- never candidates for one another.
export
emitMethod : Emit ->
  OrdMap (String, LTy) ->
  String ->
  MethodEvidence ->
  List String ->
  CallMode ->
  (String, LTy)
emitMethod e env name ev argOps mode = match ev.meDispatch
  RKey _ tag _ _ => match implForSite e name ev.meIface tag ev.meArity
    Some entry =>
      let dictWords = dictWordsOf e env (staticEntryDictRoutes e name entry ev)
      -- [tag] is the selected instance's canonical key.  For tagToLTy/returns-self
      -- use the matched entry's head tag; the lifted-fn symbol is the entry's stamp, so
      -- it matches emitGroup's name.
      let headTag = entryTag entry
      let resTy =
        if methodReturnsSelf e (implEntryIfaceWord entry) name then
          tagToLTy headTag
        else
          LTInt
      -- the dictionary words count on both sides of the mode, so it holds for the
      -- call that passes them too
      emitCallMode
        e
        (implEntryFnName e name entry)
        (dictWords ++ argOps)
        mode
        resTy
    None => gapE e "no impl of method '\{name}' for instance '\{tag}'"
  RDict _ | RDictFwd _ | RProj _ _ => emitSlotCall e env name ev argOps
  RNone => emitMethodArgDispatch e name ev.meIface ev.meArity argOps
  RScalar tag => gapE e "scalar route \{tag} for method '\{name}'"

-- A method used as a value (`applyOp max 3 7`): a closure whose body calls the method
-- with the closure's own arguments, under the occurrence's own route.  A method of no
-- arguments is a value already, and a dictionary route calls at once with none.  The
-- closure's arity is the route's (`methodValueArity`) and not the interface method's
-- declared one: a standalone function that shadows the method (`map size xs`) may take
-- another number of values, and a closure whose arity word disagrees with its body
-- over-applies the result (#410).
export
emitMethodValue : Emit ->
  OrdMap (String, LTy) ->
  String ->
  MethodEvidence ->
  (String, LTy)
emitMethodValue e env name ev =
  let node = CMethod name ev
  let arity = methodValueArity e node
  if isGivenRooted ev.meDispatch || arity <= 0 then
    emitMethod e env name ev [] (callModeFor (definedArity e node) 0)
  else
    -- the lifted body re-dispatches the occurrence and builds its dictionaries,
    -- so it reads every given dictionary the evidence names
    let capNames =
      dedupS (givenNames (ev.meDispatch :: ev.mePrereqs ++ ev.meContext))
    let capWords = capDictWords e env capNames
    let lamName = generatedName e LN.GenMethodValue name
    liftDefine e (_ =>
      defineHeader e LiftedDefine lamName (wordProto (etaParamDecls arity))
      emit e "entry:"
      let cenv = loadCaptures e env capNames 0
      let mode = callModeFor (definedArity e node) arity
      let (r, _) = emitMethod e cenv name ev (argNames arity) mode
      emit e ("  ret i64 " ++ r))
    emitClosureAlloc e lamName arity capWords

-- the VALUE arity the lifted method-value closure must advertise to a HOF — i.e. the
-- number of value args the body it wraps actually consumes, which is a property of the
-- ROUTE, not of the method name (#410): the occurrence's defined arity (the selected
-- entry's parameters for RKey).  RNone accepts only enough args to expose its runtime receiver before
-- per-group saturation.  RDict/RDictFwd are dispatched immediately by emitMethodValue
-- and do not allocate this closure.
methodValueArity : Emit -> CExpr -> Int
methodValueArity e (CMethod name (MethodEvidence iface siteArity RNone _ _)) =
  methodArgDispatchArity e name iface siteArity
methodValueArity e (node@(CMethod _ (MethodEvidence _ siteArity _ _ _))) =
  match definedArity e node
    Some n => maxInt 0 n
    None => siteArity
methodValueArity _ _ = 0

-- An RNone value must accept enough arguments to expose the runtime receiver, then
-- let the selected group decide saturation against its own callable arity.  Using
-- the interface declaration arity here defers a strict-prefix implementation whose
-- source clause returns a function (declared arity 2, callable arity 1).
methodArgDispatchArity : Emit -> String -> String -> Int -> Int
methodArgDispatchArity e name iface siteArity =
  match implGroupsForMethodArity e name iface siteArity
    [] => siteArity
    groups => headPos (groupPositionsOf (headGroup groups)) + 1

-- the operand words for each captured dict name, looked up in the current emit env.
capDictWords : Emit -> OrdMap (String, LTy) -> List String -> List String
capDictWords e env ds = map (dictOperand e env) ds

-- A constrained function used as a value (`filter myParity xs`): a closure that
-- captures the dictionary words built here and whose body passes them, then its own
-- arguments, to the function.  One that takes no value argument is called at once.
export
emitDictValue : Emit ->
  OrdMap (String, LTy) ->
  String ->
  List Route ->
  (String, LTy)
emitDictValue e env name routes =
  if isLocal env name then
    emitLocalDictApp e env name routes [] CallDynamic
  else if isKnownFn e name then
    let valArity = optionOr 0 (definedArity e (CDict name routes))
    if valArity <= 0 then
      emitDictApp e env name routes [] CallExact
    else
      let dictWords = dictWordsOf e env routes
      let lamName = generatedName e LN.GenDictValue name
      emitDictValDefine e lamName name (lengthS dictWords) valArity
      emitClosureAlloc e lamName valArity dictWords
  else
    gapE e ("CDict head '" ++ name ++ "' is not a known top-level function")

-- emit the lifted constrained-fn value forwarder.  Closure cell layout: field 0 =
-- code_ptr, fields 1..nDicts = captured dict words.  The forwarder takes `valArity`
-- fresh `%argK` params, reloads the dict words from %clos fields 1..nDicts, and
-- calls `@mdk_<name>(dicts.., %arg0.., %arg(valArity-1))` — the same leading-dict-then-
-- value-arg order emitDictApp / dict_pass use at every direct call site.  valArity
-- is the define's own parameter count less its dictionaries, so a wrapper is neither
-- overcalled nor advertised at a larger signature arity.
emitDictValDefine : Emit -> String -> String -> Int -> Int -> Unit
emitDictValDefine e lamName name nDicts valArity = liftDefine e (_ =>
  defineHeader e LiftedDefine lamName (wordProto (etaParamDecls valArity))
  emit e "entry:"
  let dictOps = loadPapCaptures e nDicts 0
  let synArgs = dictOps ++ argNames valArity
  let r = freshReg e
  let call =
    directCallWith
      e
      MustTailCall
      (Generated (LN.llvmName (LN.LUserFunction name)))
      "i64"
      (i64Ops synArgs)
  emit e "  \{r} = \{call}"
  emit e ("  ret i64 " ++ r))

-- The leading dictionaries a static call to [ent] passes after its method-level
-- ones.  A supplied method takes the instance's `requires` (#1648: no more than its
-- define binds); an inherited default takes its RECEIVER, the dictionary of the
-- selected instance -- built here from the site's word, its `requires` routes and
-- the supers the typechecker put on the route for exactly this case.
export
staticEntryDictRoutes : Emit ->
  String ->
  CImplEntry ->
  MethodEvidence ->
  List Route
staticEntryDictRoutes e name ent ev =
  if isInheritedEntry ent then
    ev.meContext ++ [receiverEvidence ev]
  else
    ev.meContext ++ implRoutesForDefine e name ent ev.meContext ev.mePrereqs

-- an inherited default's per-instance entry
isInheritedEntry : CImplEntry -> Bool
isInheritedEntry (CImplEntry _ _ _ (CImplDefault _ _ _ _ _ _ _)) = True
isInheritedEntry _ = False

-- A dictionary is `[hdr | super_0 .. | slot_0 .. | req_0 ..]` (`EmitPlan.
-- methodTables`).  Slot i of an interface is a constant closure over a
-- per-(instance, method) wrapper, called as `code(clos, dict, mw.., args..)`.  The
-- wrapper calls the instance's impl define, reading the instance's `requires` out
-- of `%dict`, or passing `%dict` itself to an inherited default as its receiver.
-- It takes as many values as that define does, which is fewer than the method
-- declares for an eta-short clause, so the define runs as soon as the source
-- application supplies them.  A dictionary-routed call loads the slot and applies
-- it, so it names no impl and reaches one the program adds.

-- A dictionary-routed call of [name]: load its slot from the dictionary and call the
-- slot with the dictionary, the method-level dictionaries and the values.  The
-- dictionary is a parameter of the enclosing function or a super projected from one.
emitSlotCall : Emit ->
  OrdMap (String, LTy) ->
  String ->
  MethodEvidence ->
  List String ->
  (String, LTy)
emitSlotCall e env name ev argOps =
  let iface = ev.meIface
  let dictPtr = dictWordOfRoute e env ev.meDispatch
  let methWords = dictWordsOf e env ev.meContext
  match slotOf name (interfaceSlots e.methodTables iface) 0
    Some (i, _) =>
      (emitSharedSlotCall e iface name dictPtr i (methWords ++ argOps), LTInt)
    None => gapE e "method '\{name}' is not a slot of interface '\{iface}'"

-- The call of slot [i] of dictionary [dictPtr] through the shared helper for its
-- argument count (`slotCallHelper`), passing the slot's field index; the call line
-- carries the comment naming the slot's method, as `loadSlot`'s null test does.
emitSharedSlotCall : Emit ->
  String ->
  String ->
  String ->
  Int ->
  List String ->
  String
emitSharedSlotCall e iface method dictPtr i rest =
  let field = slotFieldWord e iface i
  let helper = slotCallHelper e (1 + lengthS rest)
  let r = freshReg e
  let call = wordCall e helper (dictPtr :: field :: rest)
  emit e "  \{r} = \{call} ; slot \{iface}.\{method}"
  r

-- The helper `@mdk.slotcall.<arity>(dict, field, args..)`: the null-dictionary
-- trap, the load of the slot closure at [field] and its application to the
-- dictionary and the [arity] - 1 arguments, emitted once per arity so a call site
-- is one line.  `alwaysinline` puts that code back at every site, where the field
-- is a constant and the result and argument allocas join the caller's entry block,
-- so the optimized code is the inline sequence's.
slotCallHelper : Emit -> Int -> String
slotCallHelper e arity =
  let sym = LN.llvmName (LN.LSlotCall arity)
  if omHasKey sym !e.sharedCallHelpers then
    sym
  else
    e.sharedCallHelpers := omInsert sym () !e.sharedCallHelpers
    withProgramScope e (_ => emitSlotCallHelper e sym arity)
    sym

emitSlotCallHelper : Emit -> String -> Int -> Unit
emitSlotCallHelper e sym arity = liftDefine e (_ =>
  let args = argNames (arity - 1)
  defineHeaderAs
    e
    "define internal"
    LiftedDefine
    sym
    (FuncProto
      TailCC
      "i64"
      (map (r => LlvmParam "i64" r) ("%dict" :: "%field" :: args))
      " alwaysinline")
  emit e "entry:"
  emit e "  %isnull = icmp eq i64 %dict, 0"
  emit e "  br i1 %isnull, label %slotnull, label %slotok"
  emit e "slotnull:"
  emit e (rtLine e "" "void" "mdk_dispatch_no_impl" [])
  emit e "  unreachable"
  emit e "slotok:"
  let clos = loadFieldDyn e "%dict" "%field"
  let r = emitApplyAny e clos ("%dict" :: args)
  emit e ("  ret i64 " ++ r))

-- Gap #50 (value position) — an interface METHOD name reaching emitVar as a bare
-- first-class value (passed to a HOF, e.g. `apply2 max 3 8`).  At a value site the
-- receiver type is monomorphic but NO route accompanies the bare CVar (routes live
-- on CMethod, not CVar), so dispatch must fall to the runtime arg-tag path.  Eta-
-- wrap into a captureless closure whose lifted body REPLAYS emitMethodArgDispatch's
-- applied-form codegen on the incoming `%argK` operands — byte-consistent with the
-- saturated `isImplMethod` call site (emitApp).  Arity = the method's declared
-- arity (`bareMethodDeclaredArity`).
export
emitMethodEtaClosure : Emit -> String -> (String, LTy)
emitMethodEtaClosure e name =
  let lamName = generatedName e LN.GenEta name
  let arity = bareMethodDeclaredArity e name
  emitMethodEtaDefine e lamName name arity
  emitConstClosure e lamName arity

-- the captureless method-eta forwarder `@mdk_etaN(i64 %clos, %arg…) { <inline
-- arg-tag dispatch over %arg0..%arg(N-1)>; ret }` (mirror of emitExternEtaDefine).
emitMethodEtaDefine : Emit -> String -> String -> Int -> Unit
emitMethodEtaDefine e lamName name arity = liftDefine e (_ =>
  defineHeader e LiftedDefine lamName (wordProto (etaParamDecls arity))
  emit e "entry:"
  let synArgs = argNames arity
  let (r, _) = emitMethodArgDispatch e name "" arity synArgs
  emit e ("  ret i64 " ++ r))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitCallMode" false) (mem "emitApplyAny" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arg_dispatch") ((mem "emitMethodArgDispatch" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arrays") ((mem "loadFieldDyn" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "wordCall" false) (mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "loadPapCaptures" false) (mem "argNames" false) (mem "emitClosureAlloc" false) (mem "emitConstClosure" false) (mem "etaParamDecls" false) (mem "loadCaptures" false))))
(DUse false (UseGroup ("backend" "llvm_emit_dicts") ((mem "emitDictApp" false) (mem "emitLocalDictApp" false) (mem "dictWordsOf" false) (mem "dictWordOfRoute" false) (mem "dictOperand" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "bareMethodDeclaredArity" false) (mem "implEntryIfaceWord" false) (mem "implForSite" false) (mem "implEntryFnName" false) (mem "implGroupsForMethodArity" false) (mem "groupPositionsOf" false) (mem "headGroup" false) (mem "headPos" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "tagToLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "maxInt" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "definedArity" false) (mem "isKnownFn" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "slotFieldWord" false) (mem "slotOf" false) (mem "implRoutesForDefine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "methodReturnsSelf" false) (mem "gapE" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "withProgramScope" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "isLocal" false) (mem "dedupS" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "givenNames" false) (mem "isGivenRooted" false) (mem "receiverEvidence" false) (mem "entryTag" false) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CallMode" true))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "callModeFor" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omHasKey" false))))
(DTypeSig true "emitMethod" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitMethod" ((PVar "e") (PVar "env") (PVar "name") (PVar "ev") (PVar "argOps") (PVar "mode")) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" PWild (PVar "tag") PWild PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "implForSite") (EVar "e")) (EVar "name")) (EFieldAccess (EVar "ev") "meIface")) (EVar "tag")) (EFieldAccess (EVar "ev") "meArity")) (arm (PCon "Some" (PVar "entry")) () (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "staticEntryDictRoutes") (EVar "e")) (EVar "name")) (EVar "entry")) (EVar "ev")))) (DoLet false false (PVar "headTag") (EApp (EVar "entryTag") (EVar "entry"))) (DoLet false false (PVar "resTy") (EIf (EApp (EApp (EApp (EVar "methodReturnsSelf") (EVar "e")) (EApp (EVar "implEntryIfaceWord") (EVar "entry"))) (EVar "name")) (EApp (EVar "tagToLTy") (EVar "headTag")) (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitCallMode") (EVar "e")) (EApp (EApp (EApp (EVar "implEntryFnName") (EVar "e")) (EVar "name")) (EVar "entry"))) (EBinOp "++" (EVar "dictWords") (EVar "argOps"))) (EVar "mode")) (EVar "resTy"))))) (arm (PCon "None") () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of method '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' for instance '"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "'"))))))) (arm (POr (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RProj" PWild PWild)) () (EApp (EApp (EApp (EApp (EApp (EVar "emitSlotCall") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "ev")) (EVar "argOps"))) (arm (PCon "RNone") () (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodArgDispatch") (EVar "e")) (EVar "name")) (EFieldAccess (EVar "ev") "meIface")) (EFieldAccess (EVar "ev") "meArity")) (EVar "argOps"))) (arm (PCon "RScalar" (PVar "tag")) () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "scalar route ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString " for method '"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))
(DTypeSig true "emitMethodValue" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitMethodValue" ((PVar "e") (PVar "env") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "node") (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (DoLet false false (PVar "arity") (EApp (EApp (EVar "methodValueArity") (EVar "e")) (EVar "node"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isGivenRooted") (EFieldAccess (EVar "ev") "meDispatch")) (EBinOp "<=" (EVar "arity") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "ev")) (EListLit)) (EApp (EApp (EVar "callModeFor") (EApp (EApp (EVar "definedArity") (EVar "e")) (EVar "node"))) (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "capNames") (EApp (EVar "dedupS") (EApp (EVar "givenNames") (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))))) (DoLet false false (PVar "capWords") (EApp (EApp (EApp (EVar "capDictWords") (EVar "e")) (EVar "env")) (EVar "capNames"))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenMethodValue")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "capNames")) (ELit (LInt 0)))) (DoLet false false (PVar "mode") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EVar "definedArity") (EVar "e")) (EVar "node"))) (EVar "arity"))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EVar "e")) (EVar "cenv")) (EVar "name")) (EVar "ev")) (EApp (EVar "argNames") (EVar "arity"))) (EVar "mode"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r")))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EVar "capWords"))))))))
(DTypeSig false "methodValueArity" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "methodValueArity" ((PVar "e") (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "siteArity") (PCon "RNone") PWild PWild))) (EApp (EApp (EApp (EApp (EVar "methodArgDispatchArity") (EVar "e")) (EVar "name")) (EVar "iface")) (EVar "siteArity")))
(DFunDef false "methodValueArity" ((PVar "e") (PAs "node" (PCon "CMethod" PWild (PCon "MethodEvidence" PWild (PVar "siteArity") PWild PWild PWild)))) (EMatch (EApp (EApp (EVar "definedArity") (EVar "e")) (EVar "node")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "maxInt") (ELit (LInt 0))) (EVar "n"))) (arm (PCon "None") () (EVar "siteArity"))))
(DFunDef false "methodValueArity" (PWild PWild) (ELit (LInt 0)))
(DTypeSig false "methodArgDispatchArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "methodArgDispatchArity" ((PVar "e") (PVar "name") (PVar "iface") (PVar "siteArity")) (EMatch (EApp (EApp (EApp (EApp (EVar "implGroupsForMethodArity") (EVar "e")) (EVar "name")) (EVar "iface")) (EVar "siteArity")) (arm (PList) () (EVar "siteArity")) (arm (PVar "groups") () (EBinOp "+" (EApp (EVar "headPos") (EApp (EVar "groupPositionsOf") (EApp (EVar "headGroup") (EVar "groups")))) (ELit (LInt 1))))))
(DTypeSig false "capDictWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "capDictWords" ((PVar "e") (PVar "env") (PVar "ds")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "dictOperand") (EVar "e")) (EVar "env"))) (EVar "ds")))
(DTypeSig true "emitDictValue" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitDictValue" ((PVar "e") (PVar "env") (PVar "name") (PVar "routes")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLocalDictApp") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")) (EListLit)) (EVar "CallDynamic")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "name")) (EBlock (DoLet false false (PVar "valArity") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "definedArity") (EVar "e")) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes"))))) (DoExpr (EIf (EBinOp "<=" (EVar "valArity") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictApp") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")) (EListLit)) (EVar "CallExact")) (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictValue")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitDictValDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EApp (EVar "lengthS") (EVar "dictWords"))) (EVar "valArity"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EVar "valArity")) (EVar "dictWords"))))))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "CDict head '")) (EVar "name")) (ELit (LString "' is not a known top-level function")))))))
(DTypeSig false "emitDictValDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitDictValDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "nDicts") (PVar "valArity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "valArity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "dictOps") (EApp (EApp (EApp (EVar "loadPapCaptures") (EVar "e")) (EVar "nDicts")) (ELit (LInt 0)))) (DoLet false false (PVar "synArgs") (EBinOp "++" (EVar "dictOps") (EApp (EVar "argNames") (EVar "valArity")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name"))))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "synArgs")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig true "staticEntryDictRoutes" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "List") (TyCon "Route")))))))
(DFunDef false "staticEntryDictRoutes" ((PVar "e") (PVar "name") (PVar "ent") (PVar "ev")) (EIf (EApp (EVar "isInheritedEntry") (EVar "ent")) (EBinOp "++" (EFieldAccess (EVar "ev") "meContext") (EListLit (EApp (EVar "receiverEvidence") (EVar "ev")))) (EBinOp "++" (EFieldAccess (EVar "ev") "meContext") (EApp (EApp (EApp (EApp (EApp (EVar "implRoutesForDefine") (EVar "e")) (EVar "name")) (EVar "ent")) (EFieldAccess (EVar "ev") "meContext")) (EFieldAccess (EVar "ev") "mePrereqs")))))
(DTypeSig false "isInheritedEntry" (TyFun (TyCon "CImplEntry") (TyCon "Bool")))
(DFunDef false "isInheritedEntry" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "isInheritedEntry" (PWild) (EVar "False"))
(DTypeSig false "emitSlotCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitSlotCall" ((PVar "e") (PVar "env") (PVar "name") (PVar "ev") (PVar "argOps")) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EVar "ev") "meIface")) (DoLet false false (PVar "dictPtr") (EApp (EApp (EApp (EVar "dictWordOfRoute") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "ev") "meDispatch"))) (DoLet false false (PVar "methWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "ev") "meContext"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "slotOf") (EVar "name")) (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EVar "iface"))) (ELit (LInt 0))) (arm (PCon "Some" (PTuple (PVar "i") PWild)) () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSharedSlotCall") (EVar "e")) (EVar "iface")) (EVar "name")) (EVar "dictPtr")) (EVar "i")) (EBinOp "++" (EVar "methWords") (EVar "argOps"))) (EVar "LTInt"))) (arm (PCon "None") () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is not a slot of interface '"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "'")))))))))
(DTypeSig false "emitSharedSlotCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "emitSharedSlotCall" ((PVar "e") (PVar "iface") (PVar "method") (PVar "dictPtr") (PVar "i") (PVar "rest")) (EBlock (DoLet false false (PVar "field") (EApp (EApp (EApp (EVar "slotFieldWord") (EVar "e")) (EVar "iface")) (EVar "i"))) (DoLet false false (PVar "helper") (EApp (EApp (EVar "slotCallHelper") (EVar "e")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "lengthS") (EVar "rest"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "wordCall") (EVar "e")) (EVar "helper")) (EBinOp "::" (EVar "dictPtr") (EBinOp "::" (EVar "field") (EVar "rest"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString " ; slot "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "slotCallHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "slotCallHelper" ((PVar "e") (PVar "arity")) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LSlotCall") (EVar "arity")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))) (EVar "sym") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sharedCallHelpers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EApp (EApp (EApp (EVar "emitSlotCallHelper") (EVar "e")) (EVar "sym")) (EVar "arity"))))) (DoExpr (EVar "sym")))))))
(DTypeSig false "emitSlotCallHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "emitSlotCallHelper" ((PVar "e") (PVar "sym") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "args") (EApp (EVar "argNames") (EBinOp "-" (EVar "arity") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EVar "r")))) (EBinOp "::" (ELit (LString "%dict")) (EBinOp "::" (ELit (LString "%field")) (EVar "args"))))) (ELit (LString " alwaysinline"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %isnull = icmp eq i64 %dict, 0")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  br i1 %isnull, label %slotnull, label %slotok")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "slotnull:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_dispatch_no_impl"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "slotok:")))) (DoLet false false (PVar "clos") (EApp (EApp (EApp (EVar "loadFieldDyn") (EVar "e")) (ELit (LString "%dict"))) (ELit (LString "%field")))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "emitApplyAny") (EVar "e")) (EVar "clos")) (EBinOp "::" (ELit (LString "%dict")) (EVar "args")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig true "emitMethodEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitMethodEtaClosure" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenEta")) (EVar "name"))) (DoLet false false (PVar "arity") (EApp (EApp (EVar "bareMethodDeclaredArity") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitMethodEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "emitMethodEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitMethodEtaDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "synArgs") (EApp (EVar "argNames") (EVar "arity"))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodArgDispatch") (EVar "e")) (EVar "name")) (ELit (LString ""))) (EVar "arity")) (EVar "synArgs"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "llvm_emit_apply") ((mem "emitCallMode" false) (mem "emitApplyAny" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arg_dispatch") ((mem "emitMethodArgDispatch" false))))
(DUse false (UseGroup ("backend" "llvm_emit_arrays") ((mem "loadFieldDyn" false))))
(DUse false (UseGroup ("backend" "llvm_emit_calls") ((mem "wordProto" false) (mem "directCallWith" false) (mem "wordCall" false) (mem "rtLine" false) (mem "i64Ops" false))))
(DUse false (UseGroup ("backend" "llvm_emit_closures") ((mem "loadPapCaptures" false) (mem "argNames" false) (mem "emitClosureAlloc" false) (mem "emitConstClosure" false) (mem "etaParamDecls" false) (mem "loadCaptures" false))))
(DUse false (UseGroup ("backend" "llvm_emit_dicts") ((mem "emitDictApp" false) (mem "emitLocalDictApp" false) (mem "dictWordsOf" false) (mem "dictWordOfRoute" false) (mem "dictOperand" false))))
(DUse false (UseGroup ("backend" "llvm_emit_impls") ((mem "bareMethodDeclaredArity" false) (mem "implEntryIfaceWord" false) (mem "implForSite" false) (mem "implEntryFnName" false) (mem "implGroupsForMethodArity" false) (mem "groupPositionsOf" false) (mem "headGroup" false) (mem "headPos" false))))
(DUse false (UseGroup ("backend" "llvm_emit_params") ((mem "tagToLTy" false))))
(DUse false (UseGroup ("backend" "llvm_emit_shapes") ((mem "maxInt" false))))
(DUse false (UseGroup ("backend" "llvm_emit_sigs") ((mem "definedArity" false) (mem "isKnownFn" false))))
(DUse false (UseGroup ("backend" "llvm_emit_slots") ((mem "slotFieldWord" false) (mem "slotOf" false) (mem "implRoutesForDefine" false))))
(DUse false (UseGroup ("backend" "llvm_emit_state") ((mem "methodReturnsSelf" false) (mem "gapE" false) (mem "Emit" false))))
(DUse false (UseGroup ("backend" "llvm_emit_text") ((mem "generatedName" false) (mem "withProgramScope" false) (mem "freshReg" false) (mem "liftDefine" false) (mem "emit" false) (mem "DefineSite" true) (mem "defineHeader" false) (mem "defineHeaderAs" false))))
(DUse false (UseGroup ("backend" "llvm_emit_types") ((mem "LTy" true) (mem "isLocal" false) (mem "dedupS" false))))
(DUse false (UseAlias ("backend" "llvm_symbol_names") "LN"))
(DUse false (UseGroup ("backend" "llvm_symbols") ((mem "CallConvention" true) (mem "LlvmParam" true) (mem "LlvmSymbol" true) (mem "Prototype" true))))
(DUse false (UseGroup ("backend" "llvm_text_coverage") ((mem "CallModifier" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "lengthS" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "MethodEvidence" true) (mem "givenNames" false) (mem "isGivenRooted" false) (mem "receiverEvidence" false) (mem "entryTag" false) (mem "CImplEntry" true) (mem "CImplBody" true) (mem "CallMode" true))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "callModeFor" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omInsert" false) (mem "omHasKey" false))))
(DTypeSig true "emitMethod" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "CallMode") (TyTuple (TyCon "String") (TyCon "LTy")))))))))
(DFunDef false "emitMethod" ((PVar "e") (PVar "env") (PVar "name") (PVar "ev") (PVar "argOps") (PVar "mode")) (EMatch (EFieldAccess (EVar "ev") "meDispatch") (arm (PCon "RKey" PWild (PVar "tag") PWild PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EVar "implForSite") (EVar "e")) (EVar "name")) (EFieldAccess (EVar "ev") "meIface")) (EVar "tag")) (EFieldAccess (EVar "ev") "meArity")) (arm (PCon "Some" (PVar "entry")) () (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EApp (EApp (EApp (EApp (EVar "staticEntryDictRoutes") (EVar "e")) (EVar "name")) (EVar "entry")) (EVar "ev")))) (DoLet false false (PVar "headTag") (EApp (EVar "entryTag") (EVar "entry"))) (DoLet false false (PVar "resTy") (EIf (EApp (EApp (EApp (EVar "methodReturnsSelf") (EVar "e")) (EApp (EVar "implEntryIfaceWord") (EVar "entry"))) (EVar "name")) (EApp (EVar "tagToLTy") (EVar "headTag")) (EVar "LTInt"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitCallMode") (EVar "e")) (EApp (EApp (EApp (EVar "implEntryFnName") (EVar "e")) (EVar "name")) (EVar "entry"))) (EBinOp "++" (EVar "dictWords") (EVar "argOps"))) (EVar "mode")) (EVar "resTy"))))) (arm (PCon "None") () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "no impl of method '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' for instance '"))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString "'"))))))) (arm (POr (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RProj" PWild PWild)) () (EApp (EApp (EApp (EApp (EApp (EVar "emitSlotCall") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "ev")) (EVar "argOps"))) (arm (PCon "RNone") () (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodArgDispatch") (EVar "e")) (EVar "name")) (EFieldAccess (EVar "ev") "meIface")) (EFieldAccess (EVar "ev") "meArity")) (EVar "argOps"))) (arm (PCon "RScalar" (PVar "tag")) () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "scalar route ")) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString " for method '"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "'")))))))
(DTypeSig true "emitMethodValue" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitMethodValue" ((PVar "e") (PVar "env") (PVar "name") (PVar "ev")) (EBlock (DoLet false false (PVar "node") (EApp (EApp (EVar "CMethod") (EVar "name")) (EVar "ev"))) (DoLet false false (PVar "arity") (EApp (EApp (EVar "methodValueArity") (EVar "e")) (EVar "node"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isGivenRooted") (EFieldAccess (EVar "ev") "meDispatch")) (EBinOp "<=" (EVar "arity") (ELit (LInt 0)))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "ev")) (EListLit)) (EApp (EApp (EVar "callModeFor") (EApp (EApp (EVar "definedArity") (EVar "e")) (EVar "node"))) (ELit (LInt 0)))) (EBlock (DoLet false false (PVar "capNames") (EApp (EVar "dedupS") (EApp (EVar "givenNames") (EBinOp "::" (EFieldAccess (EVar "ev") "meDispatch") (EBinOp "++" (EFieldAccess (EVar "ev") "mePrereqs") (EFieldAccess (EVar "ev") "meContext")))))) (DoLet false false (PVar "capWords") (EApp (EApp (EApp (EVar "capDictWords") (EVar "e")) (EVar "env")) (EVar "capNames"))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenMethodValue")) (EVar "name"))) (DoExpr (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "cenv") (EApp (EApp (EApp (EApp (EVar "loadCaptures") (EVar "e")) (EVar "env")) (EVar "capNames")) (ELit (LInt 0)))) (DoLet false false (PVar "mode") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EVar "definedArity") (EVar "e")) (EVar "node"))) (EVar "arity"))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitMethod") (EVar "e")) (EVar "cenv")) (EVar "name")) (EVar "ev")) (EApp (EVar "argNames") (EVar "arity"))) (EVar "mode"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r")))))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EVar "arity")) (EVar "capWords"))))))))
(DTypeSig false "methodValueArity" (TyFun (TyCon "Emit") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "methodValueArity" ((PVar "e") (PCon "CMethod" (PVar "name") (PCon "MethodEvidence" (PVar "iface") (PVar "siteArity") (PCon "RNone") PWild PWild))) (EApp (EApp (EApp (EApp (EVar "methodArgDispatchArity") (EVar "e")) (EVar "name")) (EVar "iface")) (EVar "siteArity")))
(DFunDef false "methodValueArity" ((PVar "e") (PAs "node" (PCon "CMethod" PWild (PCon "MethodEvidence" PWild (PVar "siteArity") PWild PWild PWild)))) (EMatch (EApp (EApp (EVar "definedArity") (EVar "e")) (EVar "node")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "maxInt") (ELit (LInt 0))) (EVar "n"))) (arm (PCon "None") () (EVar "siteArity"))))
(DFunDef false "methodValueArity" (PWild PWild) (ELit (LInt 0)))
(DTypeSig false "methodArgDispatchArity" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "methodArgDispatchArity" ((PVar "e") (PVar "name") (PVar "iface") (PVar "siteArity")) (EMatch (EApp (EApp (EApp (EApp (EVar "implGroupsForMethodArity") (EVar "e")) (EVar "name")) (EVar "iface")) (EVar "siteArity")) (arm (PList) () (EVar "siteArity")) (arm (PVar "groups") () (EBinOp "+" (EApp (EVar "headPos") (EApp (EVar "groupPositionsOf") (EApp (EVar "headGroup") (EVar "groups")))) (ELit (LInt 1))))))
(DTypeSig false "capDictWords" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "capDictWords" ((PVar "e") (PVar "env") (PVar "ds")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "dictOperand") (EVar "e")) (EVar "env"))) (EVar "ds")))
(DTypeSig true "emitDictValue" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyTuple (TyCon "String") (TyCon "LTy")))))))
(DFunDef false "emitDictValue" ((PVar "e") (PVar "env") (PVar "name") (PVar "routes")) (EIf (EApp (EApp (EVar "isLocal") (EVar "env")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitLocalDictApp") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")) (EListLit)) (EVar "CallDynamic")) (EIf (EApp (EApp (EVar "isKnownFn") (EVar "e")) (EVar "name")) (EBlock (DoLet false false (PVar "valArity") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "definedArity") (EVar "e")) (EApp (EApp (EVar "CDict") (EVar "name")) (EVar "routes"))))) (DoExpr (EIf (EBinOp "<=" (EVar "valArity") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictApp") (EVar "e")) (EVar "env")) (EVar "name")) (EVar "routes")) (EListLit)) (EVar "CallExact")) (EBlock (DoLet false false (PVar "dictWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EVar "routes"))) (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenDictValue")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "emitDictValDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EApp (EVar "lengthS") (EVar "dictWords"))) (EVar "valArity"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitClosureAlloc") (EVar "e")) (EVar "lamName")) (EVar "valArity")) (EVar "dictWords"))))))) (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (ELit (LString "CDict head '")) (EVar "name")) (ELit (LString "' is not a known top-level function")))))))
(DTypeSig false "emitDictValDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "emitDictValDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "nDicts") (PVar "valArity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "valArity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "dictOps") (EApp (EApp (EApp (EVar "loadPapCaptures") (EVar "e")) (EVar "nDicts")) (ELit (LInt 0)))) (DoLet false false (PVar "synArgs") (EBinOp "++" (EVar "dictOps") (EApp (EVar "argNames") (EVar "valArity")))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EApp (EApp (EVar "directCallWith") (EVar "e")) (EVar "MustTailCall")) (EApp (EVar "Generated") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LUserFunction") (EVar "name"))))) (ELit (LString "i64"))) (EApp (EVar "i64Ops") (EVar "synArgs")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString ""))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig true "staticEntryDictRoutes" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "CImplEntry") (TyFun (TyCon "MethodEvidence") (TyApp (TyCon "List") (TyCon "Route")))))))
(DFunDef false "staticEntryDictRoutes" ((PVar "e") (PVar "name") (PVar "ent") (PVar "ev")) (EIf (EApp (EVar "isInheritedEntry") (EVar "ent")) (EBinOp "++" (EFieldAccess (EVar "ev") "meContext") (EListLit (EApp (EVar "receiverEvidence") (EVar "ev")))) (EBinOp "++" (EFieldAccess (EVar "ev") "meContext") (EApp (EApp (EApp (EApp (EApp (EVar "implRoutesForDefine") (EVar "e")) (EVar "name")) (EVar "ent")) (EFieldAccess (EVar "ev") "meContext")) (EFieldAccess (EVar "ev") "mePrereqs")))))
(DTypeSig false "isInheritedEntry" (TyFun (TyCon "CImplEntry") (TyCon "Bool")))
(DFunDef false "isInheritedEntry" ((PCon "CImplEntry" PWild PWild PWild (PCon "CImplDefault" PWild PWild PWild PWild PWild PWild PWild))) (EVar "True"))
(DFunDef false "isInheritedEntry" (PWild) (EVar "False"))
(DTypeSig false "emitSlotCall" (TyFun (TyCon "Emit") (TyFun (TyApp (TyCon "OrdMap") (TyTuple (TyCon "String") (TyCon "LTy"))) (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyTuple (TyCon "String") (TyCon "LTy"))))))))
(DFunDef false "emitSlotCall" ((PVar "e") (PVar "env") (PVar "name") (PVar "ev") (PVar "argOps")) (EBlock (DoLet false false (PVar "iface") (EFieldAccess (EVar "ev") "meIface")) (DoLet false false (PVar "dictPtr") (EApp (EApp (EApp (EVar "dictWordOfRoute") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "ev") "meDispatch"))) (DoLet false false (PVar "methWords") (EApp (EApp (EApp (EVar "dictWordsOf") (EVar "e")) (EVar "env")) (EFieldAccess (EVar "ev") "meContext"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "slotOf") (EVar "name")) (EApp (EApp (EVar "interfaceSlots") (EFieldAccess (EVar "e") "methodTables")) (EVar "iface"))) (ELit (LInt 0))) (arm (PCon "Some" (PTuple (PVar "i") PWild)) () (ETuple (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitSharedSlotCall") (EVar "e")) (EVar "iface")) (EVar "name")) (EVar "dictPtr")) (EVar "i")) (EBinOp "++" (EVar "methWords") (EVar "argOps"))) (EVar "LTInt"))) (arm (PCon "None") () (EApp (EApp (EVar "gapE") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "method '")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "' is not a slot of interface '"))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "'")))))))))
(DTypeSig false "emitSharedSlotCall" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))))))
(DFunDef false "emitSharedSlotCall" ((PVar "e") (PVar "iface") (PVar "method") (PVar "dictPtr") (PVar "i") (PVar "rest")) (EBlock (DoLet false false (PVar "field") (EApp (EApp (EApp (EVar "slotFieldWord") (EVar "e")) (EVar "iface")) (EVar "i"))) (DoLet false false (PVar "helper") (EApp (EApp (EVar "slotCallHelper") (EVar "e")) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "lengthS") (EVar "rest"))))) (DoLet false false (PVar "r") (EApp (EVar "freshReg") (EVar "e"))) (DoLet false false (PVar "call") (EApp (EApp (EApp (EVar "wordCall") (EVar "e")) (EVar "helper")) (EBinOp "::" (EVar "dictPtr") (EBinOp "::" (EVar "field") (EVar "rest"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString " = "))) (EApp (EVar "$core.display") (EVar "call"))) (ELit (LString " ; slot "))) (EApp (EVar "$core.display") (EVar "iface"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EVar "method"))) (ELit (LString ""))))) (DoExpr (EVar "r"))))
(DTypeSig false "slotCallHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "slotCallHelper" ((PVar "e") (PVar "arity")) (EBlock (DoLet false false (PVar "sym") (EApp (EVar "LN.llvmName") (EApp (EVar "LN.LSlotCall") (EVar "arity")))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "sym")) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))) (EVar "sym") (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "e") "sharedCallHelpers")) (EApp (EApp (EApp (EVar "omInsert") (EVar "sym")) (ELit LUnit)) (EUnOp "!" (EFieldAccess (EVar "e") "sharedCallHelpers"))))) (DoExpr (EApp (EApp (EVar "withProgramScope") (EVar "e")) (ELam (PWild) (EApp (EApp (EApp (EVar "emitSlotCallHelper") (EVar "e")) (EVar "sym")) (EVar "arity"))))) (DoExpr (EVar "sym")))))))
(DTypeSig false "emitSlotCallHelper" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "emitSlotCallHelper" ((PVar "e") (PVar "sym") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoLet false false (PVar "args") (EApp (EVar "argNames") (EBinOp "-" (EVar "arity") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "defineHeaderAs") (EVar "e")) (ELit (LString "define internal"))) (EVar "LiftedDefine")) (EVar "sym")) (EApp (EApp (EApp (EApp (EVar "FuncProto") (EVar "TailCC")) (ELit (LString "i64"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EApp (EApp (EVar "LlvmParam") (ELit (LString "i64"))) (EVar "r")))) (EBinOp "::" (ELit (LString "%dict")) (EBinOp "::" (ELit (LString "%field")) (EVar "args"))))) (ELit (LString " alwaysinline"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  %isnull = icmp eq i64 %dict, 0")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  br i1 %isnull, label %slotnull, label %slotok")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "slotnull:")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EApp (EApp (EApp (EApp (EApp (EVar "rtLine") (EVar "e")) (ELit (LString ""))) (ELit (LString "void"))) (ELit (LString "mdk_dispatch_no_impl"))) (EListLit)))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "  unreachable")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "slotok:")))) (DoLet false false (PVar "clos") (EApp (EApp (EApp (EVar "loadFieldDyn") (EVar "e")) (ELit (LString "%dict"))) (ELit (LString "%field")))) (DoLet false false (PVar "r") (EApp (EApp (EApp (EVar "emitApplyAny") (EVar "e")) (EVar "clos")) (EBinOp "::" (ELit (LString "%dict")) (EVar "args")))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
(DTypeSig true "emitMethodEtaClosure" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyCon "LTy")))))
(DFunDef false "emitMethodEtaClosure" ((PVar "e") (PVar "name")) (EBlock (DoLet false false (PVar "lamName") (EApp (EApp (EApp (EVar "generatedName") (EVar "e")) (EVar "LN.GenEta")) (EVar "name"))) (DoLet false false (PVar "arity") (EApp (EApp (EVar "bareMethodDeclaredArity") (EVar "e")) (EVar "name"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitMethodEtaDefine") (EVar "e")) (EVar "lamName")) (EVar "name")) (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EVar "emitConstClosure") (EVar "e")) (EVar "lamName")) (EVar "arity")))))
(DTypeSig false "emitMethodEtaDefine" (TyFun (TyCon "Emit") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "emitMethodEtaDefine" ((PVar "e") (PVar "lamName") (PVar "name") (PVar "arity")) (EApp (EApp (EVar "liftDefine") (EVar "e")) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "defineHeader") (EVar "e")) (EVar "LiftedDefine")) (EVar "lamName")) (EApp (EVar "wordProto") (EApp (EVar "etaParamDecls") (EVar "arity"))))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (ELit (LString "entry:")))) (DoLet false false (PVar "synArgs") (EApp (EVar "argNames") (EVar "arity"))) (DoLet false false (PTuple (PVar "r") PWild) (EApp (EApp (EApp (EApp (EApp (EVar "emitMethodArgDispatch") (EVar "e")) (EVar "name")) (ELit (LString ""))) (EVar "arity")) (EVar "synArgs"))) (DoExpr (EApp (EApp (EVar "emit") (EVar "e")) (EBinOp "++" (ELit (LString "  ret i64 ")) (EVar "r"))))))))
