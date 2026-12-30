# META
source_lines=383
stages=DESUGAR,MARK
# SOURCE
-- Dictionaries: the witnesses a route names, and the slot functions and closures a
-- constant dictionary holds.

import frontend.route.{
  RouteMemo, noteRoute, routeAnswer, routeMemo, routeOnce, sharedRoutes
}
import backend.wasm_symbol_names as WN
import backend.wasm_demand.{Env, envHas}
import backend.wasm_closures as WC
import frontend.ast.{Route(..)}
import ir.core_ir.{CallMode(..), ifaceWordOfKey}
import list.{get, range}
import support.ordmap.{omLookup}
import support.util.{joinWith, listLen}
import types.private_mangle.{dictTag}
import backend.emit_plan.{MethodSlot(..), SlotCallee(..)}
import backend.wasm_symbols.{WasmShape(..)}
import backend.wasm_emit_lines.{gname, indent}
import backend.wasm_emit_impl_entries.{ImplG(..), leadingDictsW, ownValuesW}
import backend.wasm_emit_params.{closArgW, codeFuncLines}
import backend.wasm_emit_prog.{
  Prog(..), WasmProgramIndex(..), instanceFillsW, progImplGroups, progIndex
}
import backend.wasm_emit_gaps.{missLP}
import backend.wasm_emit_registry.{refFuncW, typeNameW}
import backend.wasm_emit_calls.{CallEndW(..), applyW, callFnW}
import backend.wasm_emit_constants.{wConstClos, wConstDict}
import backend.wasm_emit_lifted.{defineClosureW, liftCodeW, liftOnceW}
import backend.wasm_emit_locals.{dictLocalName}

-- a partial or an over application: its arguments do not fill a known arity
export
missesArity : CallMode -> Bool
missesArity (CallPartial _) = True
missesArity (CallOver _) = True
missesArity _ = False

-- the index of [name]'s slot among [slots], and the slot
export
slotIndexW : String -> Int -> List MethodSlot -> Option (Int, MethodSlot)
slotIndexW _ _ [] = None
slotIndexW name i (slot :: rest) =
  if (slot : MethodSlot).method == name then
    Some (i, slot)
  else
    slotIndexW name (i + 1) rest

-- the operand count of a call of [slot]
export
slotArityW : MethodSlot -> Int
slotArityW slot = 1 + slot.contextDicts + slot.valueArity

-- element [i] of the array in field [field] (of array type [arr]) of the $dict in
-- local [dpar]: a slot's function (field 2) or its closure (field 3)
export
slotFieldW : String -> Int -> String -> Int -> List String
slotFieldW dpar field arr i = [
  "local.get $" ++ gname dpar,
  "ref.cast (ref $dict)",
  "struct.get $dict " ++ intToString field,
  "i32.const " ++ intToString i,
  "array.get " ++ arr,
]

-- the call of the funcref on top of the stack as a slot of [arity] operands
export
callSlotW : Prog -> Int -> CallEndW -> List String
callSlotW prog arity end =
  let t = typeNameW prog (WC.slotTypeName arity)
  ["ref.cast (ref $\{t})"]
    ++ (match end
      CallValueW => ["call_ref $\{t}"]
      CallTailW => ["return_call_ref $\{t}"])

-- The dictionaries of one site.  It builds each once: a closed one that occurs again
-- is a global every occurrence names, an open one a local the later occurrences read.
data DictSite = DictSite {
  -- the dictionaries the site holds more than once
  dsShared : RouteMemo Unit,
  -- each one's constant expression as a field of another, `None` for an open one
  dsClosed : RouteMemo (Option String),
  -- the local of each open one already built, and how many there are
  dsLocals : RouteMemo String,
  dsCount : Ref Int,
}

-- The witnesses of the dictionaries [routes], in order: a concrete RKey
-- builds the instance's method table (`[hdr | supers ++ requires | slots]`, the
-- $dict type); a forwarded RDict/RDictFwd re-pushes the in-scope dict param.
export
routeWitnesses : Prog -> Env -> List Route -> List String
routeWitnesses prog env routes =
  let site = DictSite {
    dsShared = sharedRoutes routes,
    dsClosed = routeMemo (),
    dsLocals = routeMemo (),
    dsCount = Ref 0,
  }
  flatMap (routeWitness prog env site) routes

routeWitness : Prog -> Env -> DictSite -> Route -> List String
-- The array holds the dictionary's direct supers first, then its requires (the
-- LLVM cell's order), so a projection indexes the same field whichever instance
-- the dictionary is.
routeWitness prog env site = witness
  where
    witness route = match routeAnswer site.dsLocals route
      Some local => ["local.get $" ++ gname local]
      None => go route
    go (route@(RKey _ tag reqs sups)) = match closedInitW prog site route
      Some initBody => wConstDict prog initBody
      None =>
        let fieldWitnesses = flatMap witness (sups ++ reqs)
        ["i32.const " ++ intToString (dictTag tag)]
          ++ fieldWitnesses
          ++ [
            "array.new_fixed $dictarr "
              ++ intToString (listLen sups + listLen reqs),
          ]
          ++ slotArraysW prog tag
          ++ ["struct.new $dict"]
          ++ keptDictW site route
    -- a super projected out of a dictionary: a dictionary with supers is always a table
    go (RProj r path) = witness r ++ flatMap superFieldW path
    go (RDict dpar) =
      if envHas dpar env then
        ["local.get $" ++ gname dpar]
      else
        missLP prog ("wasm W5: forwarded dict '" ++ dpar ++ "' not in scope")
    go (RDictFwd dpar) =
      if envHas dpar env then
        ["local.get $" ++ gname dpar]
      else
        missLP prog ("wasm W5: forwarded dict '" ++ dpar ++ "' not in scope")
    -- `RNone` witnesses a type variable that nothing constrains (the element of
    -- `None : Option a`).  No value of that type exists for a method to take, so it is
    -- never called through.
    go RNone = ["i32.const 0", "ref.i31"]
    go (RScalar _) = ["i32.const 0", "ref.i31"]

-- Keep the open dictionary on the stack for [route]'s later occurrences, if any.
keptDictW : DictSite -> Route -> List String
keptDictW site route = match routeAnswer site.dsShared route
  Some () =>
    let local = dictLocalName !site.dsCount
    site.dsCount := !site.dsCount + 1
    noteRoute site.dsLocals route local
    ["local.tee $" ++ gname local]
  None => []

superFieldW : Int -> List String
superFieldW i = [
  "ref.cast (ref $dict)",
  "struct.get $dict 1",
  "i32.const " ++ intToString i,
  "array.get $dictarr",
  "ref.as_non_null",
]

-- A dictionary is a method table (`EmitPlan.methodTables`): its $dictarr holds the
-- supers then the `requires` dictionaries, and its $slotarr holds, per slot of the
-- interface in declaration order, a function of `1 + contextDicts + valueArity`
-- operands called as `(dict, mw.., args..)`.  The function is a per-(instance,
-- method) wrapper that reads the instance's `requires` out of the dictionary and
-- calls the impl's define.  The fourth field holds, per slot, a `$clos` taking
-- `1 + contextDicts + own` operands, own being the number of values the impl's
-- define takes: a site whose argument count is not the declared one applies it,
-- so the impl runs at its own count of values, as llvm_emit's slot closure does.

-- The `$slotarr` and the closure `$dictarr` of instance [key], built at run time.
slotArraysW : Prog -> String -> List String
slotArraysW prog key =
  let fills = instanceFillsW prog key
  let functions = flatMap (slotFunctionW prog key) fills
  let closures = flatMap (slotClosureW prog key) fills
  functions
    ++ ["array.new_fixed $slotarr " ++ intToString (listLen functions)]
    ++ closures
    ++ ["array.new_fixed $dictarr " ++ intToString (listLen closures)]

-- The constant expression of a dictionary built from known instances only: a
-- concrete route, its supers and `requires` likewise, and the null word of an
-- unconstrained witness.
closedInitW : Prog -> DictSite -> Route -> Option String
closedInitW prog site (RKey _ tag reqs sups) = do
  fields <- allSomeW (map (closedFieldW prog site) (sups ++ reqs))
  let fills = instanceFillsW prog tag
  let functions = flatMap (slotFunctionW prog tag) fills
  let closures = flatMap (slotClosureW prog tag) fills
  let tag32 = intToString (dictTag tag)
  let slotText = constArrayW "$slotarr" (map foldedW functions)
  let closureText = constArrayW "$dictarr" (map foldedW closures)
  Some
    "(struct.new $dict (i32.const \{tag32}) \{constArrayW "$dictarr" fields} \{slotText} \{closureText})"
closedInitW _ _ RNone = Some "(ref.i31 (i32.const 0))"
closedInitW _ _ (RScalar _) = Some "(ref.i31 (i32.const 0))"
closedInitW _ _ (RDict _ | RDictFwd _ | RProj _ _) = None

-- The same as a field of another's: one the site holds again is named by its global.
closedFieldW : Prog -> DictSite -> Route -> Option String
closedFieldW prog site = routeOnce site.dsClosed (route =>
  map
    (initBody =>
      if isSome (routeAnswer site.dsShared route) then
        joinWith "" (map foldedW (wConstDict prog initBody))
      else
        initBody)
    (closedInitW prog site route))

-- the constant array of type [ty] holding [elements], each a folded expression
constArrayW : String -> List String -> String
constArrayW ty elements =
  let elementText = joinWith "" (map (" " ++ _) elements)
  "(array.new_fixed \{ty} \{intToString (listLen elements)}\{elementText})"

-- the instruction [i] as a folded expression
foldedW : String -> String
foldedW i = "(" ++ i ++ ")"

allSomeW : List (Option a) -> Option (List a)
allSomeW [] = Some []
allSomeW (None :: _) = None
allSomeW ((Some x) :: rest) = map (x :: _) (allSomeW rest)

-- The `ref.func` of the function in [slot] of instance [key].  No group fills a
-- slot of a method no reachable body names (the reach filter dropped every impl
-- of it), so no site loads that slot and it holds a trap.
slotFunctionW : Prog -> String -> (MethodSlot, List SlotCallee) -> List String
slotFunctionW prog _ (slot, []) =
  let name = "$" ++ WN.wasmName (WN.WGenerated WN.WSlot "" (slotArityW slot))
  liftSlotW prog name slot (() => slotFuncLines slot name ["unreachable"])
slotFunctionW prog key (slot, [callee]) =
  let name =
    "$" ++ WN.wasmName (WN.WGenerated WN.WSlot "\{key}.\{slot.method}" 0)
  match get callee.group (progImplGroups prog)
    Some g => liftSlotW prog name slot (() =>
      slotFuncLines
        slot
        name
        (slotBodyW
          prog
          (ifaceWordOfKey key)
          slot
          callee
          g
          (slotOperandW slot)
          slot.valueArity))
    None => missLP prog "wasm: invalid impl group ordinal"
slotFunctionW prog key (slot, _) = slotCalleesGapW prog key slot

-- The global holding the closure of [slot] of instance [key]: it takes the
-- dictionary, the method-level dictionaries and as many values as the impl's
-- define takes.  An empty slot's closure traps, as its function does.
slotClosureW : Prog -> String -> (MethodSlot, List SlotCallee) -> List String
slotClosureW prog _ (slot, []) =
  let arity = slotArityW slot
  let name = "$" ++ WN.wasmName (WN.WGenerated WN.WSlotClosure "" arity)
  liftCodeW prog name arity (() => codeFuncLines name arity ["unreachable"])
  wConstClos prog name arity
slotClosureW prog key (slot, [callee]) =
  let name =
    "$" ++ WN.wasmName (WN.WGenerated WN.WSlotClosure "\{key}.\{slot.method}" 0)
  match get callee.group (progImplGroups prog)
    Some g =>
      let own = ownValuesW slot callee g
      let arity = 1 + slot.contextDicts + own
      let operand = closArgW arity
      liftCodeW prog name arity (() =>
        codeFuncLines
          name
          arity
          (slotBodyW prog (ifaceWordOfKey key) slot callee g operand own))
      wConstClos prog name arity
    None => missLP prog "wasm: invalid impl group ordinal"
slotClosureW prog key (slot, _) = slotCalleesGapW prog key slot

slotCalleesGapW : Prog -> String -> MethodSlot -> List String
slotCalleesGapW prog key slot =
  missLP
    prog
    "wasm: slot '\{slot.method}' of instance '\{key}' has more than one callee"

-- Lift the function [name] of [slot]'s type once, and push a reference to it.
liftSlotW : Prog -> String -> MethodSlot -> (Unit -> List String) -> List String
liftSlotW prog name slot lines =
  liftOnceW
    prog
    name
    (FuncOfType
      (typeNameW prog (WC.slotTypeName (slotArityW slot)))
      (slotArityW slot))
    lines
  [refFuncW prog name]

-- the slot function [name] of [slot]'s type with [body]
slotFuncLines : MethodSlot -> String -> List String -> List String
slotFuncLines slot name body =
  [
      "  (func \{name} (type $\{WC.slotTypeName (slotArityW slot)}) \{slotParamsW slot} (result (ref eq))",
    ]
    ++ indent body
    ++ ["  )"]

-- the parameters of a slot function: the dictionary, the method-level
-- dictionaries, the values
slotParamsW : MethodSlot -> String
slotParamsW slot =
  let methodDicts =
    joinWith
      ""
      (map
        (i => " (param $sm\{intToString i} (ref eq))")
        (range 0 slot.contextDicts))
  let values =
    joinWith
      ""
      (map
        (i => " (param $sa\{intToString i} (ref eq))")
        (range 0 slot.valueArity))
  "(param $sd (ref eq))\{methodDicts}\{values}"

-- operand [i] of a slot function of [slot]: the dictionary, then the
-- method-level dictionaries, then the values
slotOperandW : MethodSlot -> Int -> List String
slotOperandW slot i =
  if i == 0 then
    ["local.get $sd"]
  else if i <= slot.contextDicts then
    ["local.get $sm\{intToString (i - 1)}"]
  else
    ["local.get $sa\{intToString (i - 1 - slot.contextDicts)}"]

-- The body applying impl group [g]'s define, of interface [iface], to what
-- [operand] reads: operand 0 is the dictionary, then come the method-level
-- dictionaries, then [values] values.  A define taking fewer values (an eta-short
-- clause) runs on its own values at once and its result is applied to the rest,
-- so its effects keep their order; a define taking more is applied through
-- `$__mdk_apply`, which makes the residual PAP.
slotBodyW : Prog ->
  String ->
  MethodSlot ->
  SlotCallee ->
  ImplG ->
  (Int -> List String) ->
  Int ->
  List String
slotBodyW prog iface slot callee (g@(ImplG _method _ _ total _ fnName)) operand values =
  let ctx = slot.contextDicts
  let supers = optionOr 0 (omLookup iface (progIndex prog).superCounts)
  let dicts = leadingDictsW slot callee g
  let own = total - dicts
  let dictLoads =
    flatMap operand (range 1 (ctx + 1))
      ++ (if callee.inherited then
        operand 0
      else
        flatMap
          (i => operand 0 ++ superFieldW (supers + i))
          (range 0 (dicts - ctx)))
  let value = i => operand (1 + ctx + i)
  if own == values then
    dictLoads
      ++ flatMap value (range 0 values)
      ++ [callFnW prog CallTailW fnName (dicts + values)]
  else if own >= 0 && own < values then
    dictLoads
      ++ flatMap value (range 0 own)
      ++ [callFnW prog CallValueW fnName (dicts + own)]
      ++ flatMap value (range own values)
      ++ applyW prog CallTailW (values - own)
  else
    defineClosureW prog fnName total
      ++ dictLoads
      ++ flatMap value (range 0 values)
      ++ applyW prog CallTailW (dicts + values)

-- a route whose dictionary is a run-time value
export
isDictRouteW : Route -> Bool
isDictRouteW (RDict _) = True
isDictRouteW (RDictFwd _) = True
isDictRouteW (RProj _ _) = True
isDictRouteW _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "RouteMemo" false) (mem "noteRoute" false) (mem "routeAnswer" false) (mem "routeMemo" false) (mem "routeOnce" false) (mem "sharedRoutes" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "envHas" false))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CallMode" true) (mem "ifaceWordOfKey" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "dictTag" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "MethodSlot" true) (mem "SlotCallee" true))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "indent" false))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "ImplG" true) (mem "leadingDictsW" false) (mem "ownValuesW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "closArgW" false) (mem "codeFuncLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "instanceFillsW" false) (mem "progImplGroups" false) (mem "progIndex" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "missLP" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "refFuncW" false) (mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "applyW" false) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "wConstClos" false) (mem "wConstDict" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lifted") ((mem "defineClosureW" false) (mem "liftCodeW" false) (mem "liftOnceW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "dictLocalName" false))))
(DTypeSig true "missesArity" (TyFun (TyCon "CallMode") (TyCon "Bool")))
(DFunDef false "missesArity" ((PCon "CallPartial" PWild)) (EVar "True"))
(DFunDef false "missesArity" ((PCon "CallOver" PWild)) (EVar "True"))
(DFunDef false "missesArity" (PWild) (EVar "False"))
(DTypeSig true "slotIndexW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "MethodSlot")))))))
(DFunDef false "slotIndexW" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "slotIndexW" ((PVar "name") (PVar "i") (PCons (PVar "slot") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EAnnot (EVar "slot") (TyCon "MethodSlot")) "method") (EVar "name")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "slot"))) (EApp (EApp (EApp (EVar "slotIndexW") (EVar "name")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "slotArityW" (TyFun (TyCon "MethodSlot") (TyCon "Int")))
(DFunDef false "slotArityW" ((PVar "slot")) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts")) (EFieldAccess (EVar "slot") "valueArity")))
(DTypeSig true "slotFieldW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "slotFieldW" ((PVar "dpar") (PVar "field") (PVar "arr") (PVar "i")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "dpar"))) (ELit (LString "ref.cast (ref $dict)")) (EBinOp "++" (ELit (LString "struct.get $dict ")) (EApp (EVar "intToString") (EVar "field"))) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (EBinOp "++" (ELit (LString "array.get ")) (EVar "arr"))))
(DTypeSig true "callSlotW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "callSlotW" ((PVar "prog") (PVar "arity") (PVar "end")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "WC.slotTypeName") (EVar "arity")))) (DoExpr (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ")")))) (EMatch (EVar "end") (arm (PCon "CallValueW") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "call_ref $")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))) (arm (PCon "CallTailW") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "return_call_ref $")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))))))))
(DData Private "DictSite" () ((variant "DictSite" (ConNamed (field "dsShared" (TyApp (TyCon "RouteMemo") (TyCon "Unit"))) (field "dsClosed" (TyApp (TyCon "RouteMemo") (TyApp (TyCon "Option") (TyCon "String")))) (field "dsLocals" (TyApp (TyCon "RouteMemo") (TyCon "String"))) (field "dsCount" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig true "routeWitnesses" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "routeWitnesses" ((PVar "prog") (PVar "env") (PVar "routes")) (EBlock (DoLet false false (PVar "site") (ERecordCreate "DictSite" ((fa "dsShared" (EApp (EVar "sharedRoutes") (EVar "routes"))) (fa "dsClosed" (EApp (EVar "routeMemo") (ELit LUnit))) (fa "dsLocals" (EApp (EVar "routeMemo") (ELit LUnit))) (fa "dsCount" (EApp (EVar "Ref") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "routeWitness") (EVar "prog")) (EVar "env")) (EVar "site"))) (EVar "routes")))))
(DTypeSig false "routeWitness" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "DictSite") (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "routeWitness" ((PVar "prog") (PVar "env") (PVar "site")) (ELetGroup ((lgb "witness" (clause ((PVar "route")) (EMatch (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "site") "dsLocals")) (EVar "route")) (arm (PCon "Some" (PVar "local")) () (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "local"))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "route")))))) (lgb "go" (clause ((PAs "route" (PCon "RKey" PWild (PVar "tag") (PVar "reqs") (PVar "sups")))) (EMatch (EApp (EApp (EApp (EVar "closedInitW") (EVar "prog")) (EVar "site")) (EVar "route")) (arm (PCon "Some" (PVar "initBody")) () (EApp (EApp (EVar "wConstDict") (EVar "prog")) (EVar "initBody"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "fieldWitnesses") (EApp (EApp (EVar "flatMap") (EVar "witness")) (EBinOp "++" (EVar "sups") (EVar "reqs")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "dictTag") (EVar "tag"))))) (EVar "fieldWitnesses")) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $dictarr ")) (EApp (EVar "intToString") (EBinOp "+" (EApp (EVar "listLen") (EVar "sups")) (EApp (EVar "listLen") (EVar "reqs"))))))) (EApp (EApp (EVar "slotArraysW") (EVar "prog")) (EVar "tag"))) (EListLit (ELit (LString "struct.new $dict")))) (EApp (EApp (EVar "keptDictW") (EVar "site")) (EVar "route")))))))) (clause ((PCon "RProj" (PVar "r") (PVar "path"))) (EBinOp "++" (EApp (EVar "witness") (EVar "r")) (EApp (EApp (EVar "flatMap") (EVar "superFieldW")) (EVar "path")))) (clause ((PCon "RDict" (PVar "dpar"))) (EIf (EApp (EApp (EVar "envHas") (EVar "dpar")) (EVar "env")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "dpar")))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: forwarded dict '")) (EVar "dpar")) (ELit (LString "' not in scope")))))) (clause ((PCon "RDictFwd" (PVar "dpar"))) (EIf (EApp (EApp (EVar "envHas") (EVar "dpar")) (EVar "env")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "dpar")))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: forwarded dict '")) (EVar "dpar")) (ELit (LString "' not in scope")))))) (clause ((PCon "RNone")) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")))) (clause ((PCon "RScalar" PWild)) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")))))) (EVar "witness")))
(DTypeSig false "keptDictW" (TyFun (TyCon "DictSite") (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keptDictW" ((PVar "site") (PVar "route")) (EMatch (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "site") "dsShared")) (EVar "route")) (arm (PCon "Some" (PLit LUnit)) () (EBlock (DoLet false false (PVar "local") (EApp (EVar "dictLocalName") (EUnOp "!" (EFieldAccess (EVar "site") "dsCount")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "site") "dsCount")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "site") "dsCount")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EFieldAccess (EVar "site") "dsLocals")) (EVar "route")) (EVar "local"))) (DoExpr (EListLit (EBinOp "++" (ELit (LString "local.tee $")) (EApp (EVar "gname") (EVar "local"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "superFieldW" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "superFieldW" ((PVar "i")) (EListLit (ELit (LString "ref.cast (ref $dict)")) (ELit (LString "struct.get $dict 1")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "array.get $dictarr")) (ELit (LString "ref.as_non_null"))))
(DTypeSig false "slotArraysW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "slotArraysW" ((PVar "prog") (PVar "key")) (EBlock (DoLet false false (PVar "fills") (EApp (EApp (EVar "instanceFillsW") (EVar "prog")) (EVar "key"))) (DoLet false false (PVar "functions") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "slotFunctionW") (EVar "prog")) (EVar "key"))) (EVar "fills"))) (DoLet false false (PVar "closures") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "slotClosureW") (EVar "prog")) (EVar "key"))) (EVar "fills"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "functions") (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $slotarr ")) (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "functions")))))) (EVar "closures")) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $dictarr ")) (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "closures")))))))))
(DTypeSig false "closedInitW" (TyFun (TyCon "Prog") (TyFun (TyCon "DictSite") (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "closedInitW" ((PVar "prog") (PVar "site") (PCon "RKey" PWild (PVar "tag") (PVar "reqs") (PVar "sups"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "allSomeW") (EApp (EApp (EVar "map") (EApp (EApp (EVar "closedFieldW") (EVar "prog")) (EVar "site"))) (EBinOp "++" (EVar "sups") (EVar "reqs"))))) (ELam ((PVar "fields")) (ELet false (PVar "fills") (EApp (EApp (EVar "instanceFillsW") (EVar "prog")) (EVar "tag")) (ELet false (PVar "functions") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "slotFunctionW") (EVar "prog")) (EVar "tag"))) (EVar "fills")) (ELet false (PVar "closures") (EApp (EApp (EVar "flatMap") (EApp (EApp (EVar "slotClosureW") (EVar "prog")) (EVar "tag"))) (EVar "fills")) (ELet false (PVar "tag32") (EApp (EVar "intToString") (EApp (EVar "dictTag") (EVar "tag"))) (ELet false (PVar "slotText") (EApp (EApp (EVar "constArrayW") (ELit (LString "$slotarr"))) (EApp (EApp (EVar "map") (EVar "foldedW")) (EVar "functions"))) (ELet false (PVar "closureText") (EApp (EApp (EVar "constArrayW") (ELit (LString "$dictarr"))) (EApp (EApp (EVar "map") (EVar "foldedW")) (EVar "closures"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(struct.new $dict (i32.const ")) (EApp (EVar "$core.display") (EVar "tag32"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "constArrayW") (ELit (LString "$dictarr"))) (EVar "fields")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "slotText"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "closureText"))) (ELit (LString ")")))))))))))))
(DFunDef false "closedInitW" (PWild PWild (PCon "RNone")) (EApp (EVar "Some") (ELit (LString "(ref.i31 (i32.const 0))"))))
(DFunDef false "closedInitW" (PWild PWild (PCon "RScalar" PWild)) (EApp (EVar "Some") (ELit (LString "(ref.i31 (i32.const 0))"))))
(DFunDef false "closedInitW" (PWild PWild (POr (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RProj" PWild PWild))) (EVar "None"))
(DTypeSig false "closedFieldW" (TyFun (TyCon "Prog") (TyFun (TyCon "DictSite") (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "closedFieldW" ((PVar "prog") (PVar "site")) (EApp (EApp (EVar "routeOnce") (EFieldAccess (EVar "site") "dsClosed")) (ELam ((PVar "route")) (EApp (EApp (EVar "map") (ELam ((PVar "initBody")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "site") "dsShared")) (EVar "route"))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (EVar "foldedW")) (EApp (EApp (EVar "wConstDict") (EVar "prog")) (EVar "initBody")))) (EVar "initBody")))) (EApp (EApp (EApp (EVar "closedInitW") (EVar "prog")) (EVar "site")) (EVar "route"))))))
(DTypeSig false "constArrayW" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "constArrayW" ((PVar "ty") (PVar "elements")) (EBlock (DoLet false false (PVar "elementText") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString " ")) (EVar "$sec$s")))) (EVar "elements")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(array.new_fixed ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "elements"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "elementText"))) (ELit (LString ")"))))))
(DTypeSig false "foldedW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "foldedW" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "i")) (ELit (LString ")"))))
(DTypeSig false "allSomeW" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "allSomeW" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "allSomeW" ((PCons (PCon "None") PWild)) (EVar "None"))
(DFunDef false "allSomeW" ((PCons (PCon "Some" (PVar "x")) (PVar "rest"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "allSomeW") (EVar "rest"))))
(DTypeSig false "slotFunctionW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "MethodSlot") (TyApp (TyCon "List") (TyCon "SlotCallee"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotFunctionW" ((PVar "prog") PWild (PTuple (PVar "slot") (PList))) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WSlot")) (ELit (LString ""))) (EApp (EVar "slotArityW") (EVar "slot")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "liftSlotW") (EVar "prog")) (EVar "name")) (EVar "slot")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "slotFuncLines") (EVar "slot")) (EVar "name")) (EListLit (ELit (LString "unreachable")))))))))
(DFunDef false "slotFunctionW" ((PVar "prog") (PVar "key") (PTuple (PVar "slot") (PList (PVar "callee")))) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WSlot")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "slot") "method"))) (ELit (LString "")))) (ELit (LInt 0)))))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EFieldAccess (EVar "callee") "group")) (EApp (EVar "progImplGroups") (EVar "prog"))) (arm (PCon "Some" (PVar "g")) () (EApp (EApp (EApp (EApp (EVar "liftSlotW") (EVar "prog")) (EVar "name")) (EVar "slot")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "slotFuncLines") (EVar "slot")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotBodyW") (EVar "prog")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "slot")) (EVar "callee")) (EVar "g")) (EApp (EVar "slotOperandW") (EVar "slot"))) (EFieldAccess (EVar "slot") "valueArity")))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: invalid impl group ordinal"))))))))
(DFunDef false "slotFunctionW" ((PVar "prog") (PVar "key") (PTuple (PVar "slot") PWild)) (EApp (EApp (EApp (EVar "slotCalleesGapW") (EVar "prog")) (EVar "key")) (EVar "slot")))
(DTypeSig false "slotClosureW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "MethodSlot") (TyApp (TyCon "List") (TyCon "SlotCallee"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotClosureW" ((PVar "prog") PWild (PTuple (PVar "slot") (PList))) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "slotArityW") (EVar "slot"))) (DoLet false false (PVar "name") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WSlotClosure")) (ELit (LString ""))) (EVar "arity"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "liftCodeW") (EVar "prog")) (EVar "name")) (EVar "arity")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "codeFuncLines") (EVar "name")) (EVar "arity")) (EListLit (ELit (LString "unreachable"))))))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "name")) (EVar "arity")))))
(DFunDef false "slotClosureW" ((PVar "prog") (PVar "key") (PTuple (PVar "slot") (PList (PVar "callee")))) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WSlotClosure")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "slot") "method"))) (ELit (LString "")))) (ELit (LInt 0)))))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EFieldAccess (EVar "callee") "group")) (EApp (EVar "progImplGroups") (EVar "prog"))) (arm (PCon "Some" (PVar "g")) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "ownValuesW") (EVar "slot")) (EVar "callee")) (EVar "g"))) (DoLet false false (PVar "arity") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "own"))) (DoLet false false (PVar "operand") (EApp (EVar "closArgW") (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "liftCodeW") (EVar "prog")) (EVar "name")) (EVar "arity")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "codeFuncLines") (EVar "name")) (EVar "arity")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotBodyW") (EVar "prog")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "slot")) (EVar "callee")) (EVar "g")) (EVar "operand")) (EVar "own")))))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "name")) (EVar "arity"))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: invalid impl group ordinal"))))))))
(DFunDef false "slotClosureW" ((PVar "prog") (PVar "key") (PTuple (PVar "slot") PWild)) (EApp (EApp (EApp (EVar "slotCalleesGapW") (EVar "prog")) (EVar "key")) (EVar "slot")))
(DTypeSig false "slotCalleesGapW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotCalleesGapW" ((PVar "prog") (PVar "key") (PVar "slot")) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: slot '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "slot") "method"))) (ELit (LString "' of instance '"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' has more than one callee")))))
(DTypeSig false "liftSlotW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "liftSlotW" ((PVar "prog") (PVar "name") (PVar "slot") (PVar "lines")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "liftOnceW") (EVar "prog")) (EVar "name")) (EApp (EApp (EVar "FuncOfType") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "WC.slotTypeName") (EApp (EVar "slotArityW") (EVar "slot"))))) (EApp (EVar "slotArityW") (EVar "slot")))) (EVar "lines"))) (DoExpr (EListLit (EApp (EApp (EVar "refFuncW") (EVar "prog")) (EVar "name"))))))
(DTypeSig false "slotFuncLines" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotFuncLines" ((PVar "slot") (PVar "name") (PVar "body")) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " (type $"))) (EApp (EVar "$core.display") (EApp (EVar "WC.slotTypeName") (EApp (EVar "slotArityW") (EVar "slot"))))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EVar "slotParamsW") (EVar "slot")))) (ELit (LString " (result (ref eq))")))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))
(DTypeSig false "slotParamsW" (TyFun (TyCon "MethodSlot") (TyCon "String")))
(DFunDef false "slotParamsW" ((PVar "slot")) (EBlock (DoLet false false (PVar "methodDicts") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $sm")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " (ref eq))"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EFieldAccess (EVar "slot") "contextDicts"))))) (DoLet false false (PVar "values") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EVar "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $sa")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " (ref eq))"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EFieldAccess (EVar "slot") "valueArity"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(param $sd (ref eq))")) (EApp (EVar "$core.display") (EVar "methodDicts"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "values"))) (ELit (LString ""))))))
(DTypeSig false "slotOperandW" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "slotOperandW" ((PVar "slot") (PVar "i")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EListLit (ELit (LString "local.get $sd"))) (EIf (EBinOp "<=" (EVar "i") (EFieldAccess (EVar "slot") "contextDicts")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get $sm")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get $sa")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EBinOp "-" (EVar "i") (ELit (LInt 1))) (EFieldAccess (EVar "slot") "contextDicts"))))) (ELit (LString "")))))))
(DTypeSig false "slotBodyW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplG") (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "slotBodyW" ((PVar "prog") (PVar "iface") (PVar "slot") (PVar "callee") (PAs "g" (PCon "ImplG" (PVar "_method") PWild PWild (PVar "total") PWild (PVar "fnName"))) (PVar "operand") (PVar "values")) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "slot") "contextDicts")) (DoLet false false (PVar "supers") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "superCounts")))) (DoLet false false (PVar "dicts") (EApp (EApp (EApp (EVar "leadingDictsW") (EVar "slot")) (EVar "callee")) (EVar "g"))) (DoLet false false (PVar "own") (EBinOp "-" (EVar "total") (EVar "dicts"))) (DoLet false false (PVar "dictLoads") (EBinOp "++" (EApp (EApp (EVar "flatMap") (EVar "operand")) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EBinOp "+" (EVar "ctx") (ELit (LInt 1))))) (EIf (EFieldAccess (EVar "callee") "inherited") (EApp (EVar "operand") (ELit (LInt 0))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "i")) (EBinOp "++" (EApp (EVar "operand") (ELit (LInt 0))) (EApp (EVar "superFieldW") (EBinOp "+" (EVar "supers") (EVar "i")))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EBinOp "-" (EVar "dicts") (EVar "ctx"))))))) (DoLet false false (PVar "value") (ELam ((PVar "i")) (EApp (EVar "operand") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EVar "ctx")) (EVar "i"))))) (DoExpr (EIf (EBinOp "==" (EVar "own") (EVar "values")) (EBinOp "++" (EBinOp "++" (EVar "dictLoads") (EApp (EApp (EVar "flatMap") (EVar "value")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "values")))) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallTailW")) (EVar "fnName")) (EBinOp "+" (EVar "dicts") (EVar "values"))))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "own") (ELit (LInt 0))) (EBinOp "<" (EVar "own") (EVar "values"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "dictLoads") (EApp (EApp (EVar "flatMap") (EVar "value")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "own")))) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EVar "fnName")) (EBinOp "+" (EVar "dicts") (EVar "own"))))) (EApp (EApp (EVar "flatMap") (EVar "value")) (EApp (EApp (EVar "range") (EVar "own")) (EVar "values")))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "CallTailW")) (EBinOp "-" (EVar "values") (EVar "own")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "defineClosureW") (EVar "prog")) (EVar "fnName")) (EVar "total")) (EVar "dictLoads")) (EApp (EApp (EVar "flatMap") (EVar "value")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "values")))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "CallTailW")) (EBinOp "+" (EVar "dicts") (EVar "values")))))))))
(DTypeSig true "isDictRouteW" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isDictRouteW" ((PCon "RDict" PWild)) (EVar "True"))
(DFunDef false "isDictRouteW" ((PCon "RDictFwd" PWild)) (EVar "True"))
(DFunDef false "isDictRouteW" ((PCon "RProj" PWild PWild)) (EVar "True"))
(DFunDef false "isDictRouteW" (PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "route") ((mem "RouteMemo" false) (mem "noteRoute" false) (mem "routeAnswer" false) (mem "routeMemo" false) (mem "routeOnce" false) (mem "sharedRoutes" false))))
(DUse false (UseAlias ("backend" "wasm_symbol_names") "WN"))
(DUse false (UseGroup ("backend" "wasm_demand") ((mem "Env" false) (mem "envHas" false))))
(DUse false (UseAlias ("backend" "wasm_closures") "WC"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CallMode" true) (mem "ifaceWordOfKey" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "range" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "joinWith" false) (mem "listLen" false))))
(DUse false (UseGroup ("types" "private_mangle") ((mem "dictTag" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "MethodSlot" true) (mem "SlotCallee" true))))
(DUse false (UseGroup ("backend" "wasm_symbols") ((mem "WasmShape" true))))
(DUse false (UseGroup ("backend" "wasm_emit_lines") ((mem "gname" false) (mem "indent" false))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "ImplG" true) (mem "leadingDictsW" false) (mem "ownValuesW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "closArgW" false) (mem "codeFuncLines" false))))
(DUse false (UseGroup ("backend" "wasm_emit_prog") ((mem "Prog" true) (mem "WasmProgramIndex" true) (mem "instanceFillsW" false) (mem "progImplGroups" false) (mem "progIndex" false))))
(DUse false (UseGroup ("backend" "wasm_emit_gaps") ((mem "missLP" false))))
(DUse false (UseGroup ("backend" "wasm_emit_registry") ((mem "refFuncW" false) (mem "typeNameW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_calls") ((mem "CallEndW" true) (mem "applyW" false) (mem "callFnW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_constants") ((mem "wConstClos" false) (mem "wConstDict" false))))
(DUse false (UseGroup ("backend" "wasm_emit_lifted") ((mem "defineClosureW" false) (mem "liftCodeW" false) (mem "liftOnceW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_locals") ((mem "dictLocalName" false))))
(DTypeSig true "missesArity" (TyFun (TyCon "CallMode") (TyCon "Bool")))
(DFunDef false "missesArity" ((PCon "CallPartial" PWild)) (EVar "True"))
(DFunDef false "missesArity" ((PCon "CallOver" PWild)) (EVar "True"))
(DFunDef false "missesArity" (PWild) (EVar "False"))
(DTypeSig true "slotIndexW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "MethodSlot")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "MethodSlot")))))))
(DFunDef false "slotIndexW" (PWild PWild (PList)) (EVar "None"))
(DFunDef false "slotIndexW" ((PVar "name") (PVar "i") (PCons (PVar "slot") (PVar "rest"))) (EIf (EBinOp "==" (EFieldAccess (EAnnot (EVar "slot") (TyCon "MethodSlot")) "method") (EVar "name")) (EApp (EVar "Some") (ETuple (EVar "i") (EVar "slot"))) (EApp (EApp (EApp (EVar "slotIndexW") (EVar "name")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "rest"))))
(DTypeSig true "slotArityW" (TyFun (TyCon "MethodSlot") (TyCon "Int")))
(DFunDef false "slotArityW" ((PVar "slot")) (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts")) (EFieldAccess (EVar "slot") "valueArity")))
(DTypeSig true "slotFieldW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "slotFieldW" ((PVar "dpar") (PVar "field") (PVar "arr") (PVar "i")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "dpar"))) (ELit (LString "ref.cast (ref $dict)")) (EBinOp "++" (ELit (LString "struct.get $dict ")) (EApp (EVar "intToString") (EVar "field"))) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (EBinOp "++" (ELit (LString "array.get ")) (EVar "arr"))))
(DTypeSig true "callSlotW" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyFun (TyCon "CallEndW") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "callSlotW" ((PVar "prog") (PVar "arity") (PVar "end")) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "WC.slotTypeName") (EVar "arity")))) (DoExpr (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "ref.cast (ref $")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ")")))) (EMatch (EVar "end") (arm (PCon "CallValueW") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "call_ref $")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))) (arm (PCon "CallTailW") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "return_call_ref $")) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString ""))))))))))
(DData Private "DictSite" () ((variant "DictSite" (ConNamed (field "dsShared" (TyApp (TyCon "RouteMemo") (TyCon "Unit"))) (field "dsClosed" (TyApp (TyCon "RouteMemo") (TyApp (TyCon "Option") (TyCon "String")))) (field "dsLocals" (TyApp (TyCon "RouteMemo") (TyCon "String"))) (field "dsCount" (TyApp (TyCon "Ref") (TyCon "Int")))))) ())
(DTypeSig true "routeWitnesses" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "routeWitnesses" ((PVar "prog") (PVar "env") (PVar "routes")) (EBlock (DoLet false false (PVar "site") (ERecordCreate "DictSite" ((fa "dsShared" (EApp (EVar "sharedRoutes") (EVar "routes"))) (fa "dsClosed" (EApp (EVar "routeMemo") (ELit LUnit))) (fa "dsLocals" (EApp (EVar "routeMemo") (ELit LUnit))) (fa "dsCount" (EApp (EVar "Ref") (ELit (LInt 0))))))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "routeWitness") (EVar "prog")) (EVar "env")) (EVar "site"))) (EVar "routes")))))
(DTypeSig false "routeWitness" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "DictSite") (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "routeWitness" ((PVar "prog") (PVar "env") (PVar "site")) (ELetGroup ((lgb "witness" (clause ((PVar "route")) (EMatch (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "site") "dsLocals")) (EVar "route")) (arm (PCon "Some" (PVar "local")) () (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "local"))))) (arm (PCon "None") () (EApp (EVar "go") (EVar "route")))))) (lgb "go" (clause ((PAs "route" (PCon "RKey" PWild (PVar "tag") (PVar "reqs") (PVar "sups")))) (EMatch (EApp (EApp (EApp (EVar "closedInitW") (EVar "prog")) (EVar "site")) (EVar "route")) (arm (PCon "Some" (PVar "initBody")) () (EApp (EApp (EVar "wConstDict") (EVar "prog")) (EVar "initBody"))) (arm (PCon "None") () (EBlock (DoLet false false (PVar "fieldWitnesses") (EApp (EApp (EDictApp "flatMap") (EVar "witness")) (EBinOp "++" (EVar "sups") (EVar "reqs")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EApp (EVar "dictTag") (EVar "tag"))))) (EVar "fieldWitnesses")) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $dictarr ")) (EApp (EVar "intToString") (EBinOp "+" (EApp (EVar "listLen") (EVar "sups")) (EApp (EVar "listLen") (EVar "reqs"))))))) (EApp (EApp (EVar "slotArraysW") (EVar "prog")) (EVar "tag"))) (EListLit (ELit (LString "struct.new $dict")))) (EApp (EApp (EVar "keptDictW") (EVar "site")) (EVar "route")))))))) (clause ((PCon "RProj" (PVar "r") (PVar "path"))) (EBinOp "++" (EApp (EVar "witness") (EVar "r")) (EApp (EApp (EDictApp "flatMap") (EVar "superFieldW")) (EVar "path")))) (clause ((PCon "RDict" (PVar "dpar"))) (EIf (EApp (EApp (EVar "envHas") (EVar "dpar")) (EVar "env")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "dpar")))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: forwarded dict '")) (EVar "dpar")) (ELit (LString "' not in scope")))))) (clause ((PCon "RDictFwd" (PVar "dpar"))) (EIf (EApp (EApp (EVar "envHas") (EVar "dpar")) (EVar "env")) (EListLit (EBinOp "++" (ELit (LString "local.get $")) (EApp (EVar "gname") (EVar "dpar")))) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (ELit (LString "wasm W5: forwarded dict '")) (EVar "dpar")) (ELit (LString "' not in scope")))))) (clause ((PCon "RNone")) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")))) (clause ((PCon "RScalar" PWild)) (EListLit (ELit (LString "i32.const 0")) (ELit (LString "ref.i31")))))) (EVar "witness")))
(DTypeSig false "keptDictW" (TyFun (TyCon "DictSite") (TyFun (TyCon "Route") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "keptDictW" ((PVar "site") (PVar "route")) (EMatch (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "site") "dsShared")) (EVar "route")) (arm (PCon "Some" (PLit LUnit)) () (EBlock (DoLet false false (PVar "local") (EApp (EVar "dictLocalName") (EUnOp "!" (EFieldAccess (EVar "site") "dsCount")))) (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "site") "dsCount")) (EBinOp "+" (EUnOp "!" (EFieldAccess (EVar "site") "dsCount")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EFieldAccess (EVar "site") "dsLocals")) (EVar "route")) (EVar "local"))) (DoExpr (EListLit (EBinOp "++" (ELit (LString "local.tee $")) (EApp (EVar "gname") (EVar "local"))))))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "superFieldW" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "superFieldW" ((PVar "i")) (EListLit (ELit (LString "ref.cast (ref $dict)")) (ELit (LString "struct.get $dict 1")) (EBinOp "++" (ELit (LString "i32.const ")) (EApp (EVar "intToString") (EVar "i"))) (ELit (LString "array.get $dictarr")) (ELit (LString "ref.as_non_null"))))
(DTypeSig false "slotArraysW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "slotArraysW" ((PVar "prog") (PVar "key")) (EBlock (DoLet false false (PVar "fills") (EApp (EApp (EVar "instanceFillsW") (EVar "prog")) (EVar "key"))) (DoLet false false (PVar "functions") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "slotFunctionW") (EVar "prog")) (EVar "key"))) (EVar "fills"))) (DoLet false false (PVar "closures") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "slotClosureW") (EVar "prog")) (EVar "key"))) (EVar "fills"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "functions") (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $slotarr ")) (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "functions")))))) (EVar "closures")) (EListLit (EBinOp "++" (ELit (LString "array.new_fixed $dictarr ")) (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "closures")))))))))
(DTypeSig false "closedInitW" (TyFun (TyCon "Prog") (TyFun (TyCon "DictSite") (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "closedInitW" ((PVar "prog") (PVar "site") (PCon "RKey" PWild (PVar "tag") (PVar "reqs") (PVar "sups"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "allSomeW") (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "closedFieldW") (EVar "prog")) (EVar "site"))) (EBinOp "++" (EVar "sups") (EVar "reqs"))))) (ELam ((PVar "fields")) (ELet false (PVar "fills") (EApp (EApp (EVar "instanceFillsW") (EVar "prog")) (EVar "tag")) (ELet false (PVar "functions") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "slotFunctionW") (EVar "prog")) (EVar "tag"))) (EVar "fills")) (ELet false (PVar "closures") (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EVar "slotClosureW") (EVar "prog")) (EVar "tag"))) (EVar "fills")) (ELet false (PVar "tag32") (EApp (EVar "intToString") (EApp (EVar "dictTag") (EVar "tag"))) (ELet false (PVar "slotText") (EApp (EApp (EVar "constArrayW") (ELit (LString "$slotarr"))) (EApp (EApp (EMethodRef "map") (EVar "foldedW")) (EVar "functions"))) (ELet false (PVar "closureText") (EApp (EApp (EVar "constArrayW") (ELit (LString "$dictarr"))) (EApp (EApp (EMethodRef "map") (EVar "foldedW")) (EVar "closures"))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(struct.new $dict (i32.const ")) (EApp (EVar "$core.display") (EVar "tag32"))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "constArrayW") (ELit (LString "$dictarr"))) (EVar "fields")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "slotText"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "closureText"))) (ELit (LString ")")))))))))))))
(DFunDef false "closedInitW" (PWild PWild (PCon "RNone")) (EApp (EVar "Some") (ELit (LString "(ref.i31 (i32.const 0))"))))
(DFunDef false "closedInitW" (PWild PWild (PCon "RScalar" PWild)) (EApp (EVar "Some") (ELit (LString "(ref.i31 (i32.const 0))"))))
(DFunDef false "closedInitW" (PWild PWild (POr (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RProj" PWild PWild))) (EVar "None"))
(DTypeSig false "closedFieldW" (TyFun (TyCon "Prog") (TyFun (TyCon "DictSite") (TyFun (TyCon "Route") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "closedFieldW" ((PVar "prog") (PVar "site")) (EApp (EApp (EVar "routeOnce") (EFieldAccess (EVar "site") "dsClosed")) (ELam ((PVar "route")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "initBody")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "site") "dsShared")) (EVar "route"))) (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (EVar "foldedW")) (EApp (EApp (EVar "wConstDict") (EVar "prog")) (EVar "initBody")))) (EVar "initBody")))) (EApp (EApp (EApp (EVar "closedInitW") (EVar "prog")) (EVar "site")) (EVar "route"))))))
(DTypeSig false "constArrayW" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String"))))
(DFunDef false "constArrayW" ((PVar "ty") (PVar "elements")) (EBlock (DoLet false false (PVar "elementText") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "++" (ELit (LString " ")) (EVar "$sec$s")))) (EVar "elements")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(array.new_fixed ")) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "listLen") (EVar "elements"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "elementText"))) (ELit (LString ")"))))))
(DTypeSig false "foldedW" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "foldedW" ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EVar "i")) (ELit (LString ")"))))
(DTypeSig false "allSomeW" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Option") (TyVar "a"))) (TyApp (TyCon "Option") (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "allSomeW" ((PList)) (EApp (EVar "Some") (EListLit)))
(DFunDef false "allSomeW" ((PCons (PCon "None") PWild)) (EVar "None"))
(DFunDef false "allSomeW" ((PCons (PCon "Some" (PVar "x")) (PVar "rest"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "::" (EVar "x") (EVar "$sec$s")))) (EApp (EVar "allSomeW") (EVar "rest"))))
(DTypeSig false "slotFunctionW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "MethodSlot") (TyApp (TyCon "List") (TyCon "SlotCallee"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotFunctionW" ((PVar "prog") PWild (PTuple (PVar "slot") (PList))) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WSlot")) (ELit (LString ""))) (EApp (EVar "slotArityW") (EVar "slot")))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "liftSlotW") (EVar "prog")) (EVar "name")) (EVar "slot")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "slotFuncLines") (EVar "slot")) (EVar "name")) (EListLit (ELit (LString "unreachable")))))))))
(DFunDef false "slotFunctionW" ((PVar "prog") (PVar "key") (PTuple (PVar "slot") (PList (PVar "callee")))) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WSlot")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "slot") "method"))) (ELit (LString "")))) (ELit (LInt 0)))))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EFieldAccess (EVar "callee") "group")) (EApp (EVar "progImplGroups") (EVar "prog"))) (arm (PCon "Some" (PVar "g")) () (EApp (EApp (EApp (EApp (EVar "liftSlotW") (EVar "prog")) (EVar "name")) (EVar "slot")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "slotFuncLines") (EVar "slot")) (EVar "name")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotBodyW") (EVar "prog")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "slot")) (EVar "callee")) (EVar "g")) (EApp (EVar "slotOperandW") (EVar "slot"))) (EFieldAccess (EVar "slot") "valueArity")))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: invalid impl group ordinal"))))))))
(DFunDef false "slotFunctionW" ((PVar "prog") (PVar "key") (PTuple (PVar "slot") PWild)) (EApp (EApp (EApp (EVar "slotCalleesGapW") (EVar "prog")) (EVar "key")) (EVar "slot")))
(DTypeSig false "slotClosureW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "MethodSlot") (TyApp (TyCon "List") (TyCon "SlotCallee"))) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotClosureW" ((PVar "prog") PWild (PTuple (PVar "slot") (PList))) (EBlock (DoLet false false (PVar "arity") (EApp (EVar "slotArityW") (EVar "slot"))) (DoLet false false (PVar "name") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WSlotClosure")) (ELit (LString ""))) (EVar "arity"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "liftCodeW") (EVar "prog")) (EVar "name")) (EVar "arity")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "codeFuncLines") (EVar "name")) (EVar "arity")) (EListLit (ELit (LString "unreachable"))))))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "name")) (EVar "arity")))))
(DFunDef false "slotClosureW" ((PVar "prog") (PVar "key") (PTuple (PVar "slot") (PList (PVar "callee")))) (EBlock (DoLet false false (PVar "name") (EBinOp "++" (ELit (LString "$")) (EApp (EVar "WN.wasmName") (EApp (EApp (EApp (EVar "WN.WGenerated") (EVar "WN.WSlotClosure")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EFieldAccess (EVar "slot") "method"))) (ELit (LString "")))) (ELit (LInt 0)))))) (DoExpr (EMatch (EApp (EApp (EVar "get") (EFieldAccess (EVar "callee") "group")) (EApp (EVar "progImplGroups") (EVar "prog"))) (arm (PCon "Some" (PVar "g")) () (EBlock (DoLet false false (PVar "own") (EApp (EApp (EApp (EVar "ownValuesW") (EVar "slot")) (EVar "callee")) (EVar "g"))) (DoLet false false (PVar "arity") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "slot") "contextDicts")) (EVar "own"))) (DoLet false false (PVar "operand") (EApp (EVar "closArgW") (EVar "arity"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "liftCodeW") (EVar "prog")) (EVar "name")) (EVar "arity")) (ELam ((PLit LUnit)) (EApp (EApp (EApp (EVar "codeFuncLines") (EVar "name")) (EVar "arity")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "slotBodyW") (EVar "prog")) (EApp (EVar "ifaceWordOfKey") (EVar "key"))) (EVar "slot")) (EVar "callee")) (EVar "g")) (EVar "operand")) (EVar "own")))))) (DoExpr (EApp (EApp (EApp (EVar "wConstClos") (EVar "prog")) (EVar "name")) (EVar "arity"))))) (arm (PCon "None") () (EApp (EApp (EVar "missLP") (EVar "prog")) (ELit (LString "wasm: invalid impl group ordinal"))))))))
(DFunDef false "slotClosureW" ((PVar "prog") (PVar "key") (PTuple (PVar "slot") PWild)) (EApp (EApp (EApp (EVar "slotCalleesGapW") (EVar "prog")) (EVar "key")) (EVar "slot")))
(DTypeSig false "slotCalleesGapW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotCalleesGapW" ((PVar "prog") (PVar "key") (PVar "slot")) (EApp (EApp (EVar "missLP") (EVar "prog")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "wasm: slot '")) (EApp (EVar "$core.display") (EFieldAccess (EVar "slot") "method"))) (ELit (LString "' of instance '"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "' has more than one callee")))))
(DTypeSig false "liftSlotW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "List") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "liftSlotW" ((PVar "prog") (PVar "name") (PVar "slot") (PVar "lines")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "liftOnceW") (EVar "prog")) (EVar "name")) (EApp (EApp (EVar "FuncOfType") (EApp (EApp (EVar "typeNameW") (EVar "prog")) (EApp (EVar "WC.slotTypeName") (EApp (EVar "slotArityW") (EVar "slot"))))) (EApp (EVar "slotArityW") (EVar "slot")))) (EVar "lines"))) (DoExpr (EListLit (EApp (EApp (EVar "refFuncW") (EVar "prog")) (EVar "name"))))))
(DTypeSig false "slotFuncLines" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "slotFuncLines" ((PVar "slot") (PVar "name") (PVar "body")) (EBinOp "++" (EBinOp "++" (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  (func ")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " (type $"))) (EApp (EVar "$core.display") (EApp (EVar "WC.slotTypeName") (EApp (EVar "slotArityW") (EVar "slot"))))) (ELit (LString ") "))) (EApp (EVar "$core.display") (EApp (EVar "slotParamsW") (EVar "slot")))) (ELit (LString " (result (ref eq))")))) (EApp (EVar "indent") (EVar "body"))) (EListLit (ELit (LString "  )")))))
(DTypeSig false "slotParamsW" (TyFun (TyCon "MethodSlot") (TyCon "String")))
(DFunDef false "slotParamsW" ((PVar "slot")) (EBlock (DoLet false false (PVar "methodDicts") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $sm")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " (ref eq))"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EFieldAccess (EVar "slot") "contextDicts"))))) (DoLet false false (PVar "values") (EApp (EApp (EVar "joinWith") (ELit (LString ""))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (EBinOp "++" (EBinOp "++" (ELit (LString " (param $sa")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "i")))) (ELit (LString " (ref eq))"))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EFieldAccess (EVar "slot") "valueArity"))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "(param $sd (ref eq))")) (EApp (EVar "$core.display") (EVar "methodDicts"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "values"))) (ELit (LString ""))))))
(DTypeSig false "slotOperandW" (TyFun (TyCon "MethodSlot") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "slotOperandW" ((PVar "slot") (PVar "i")) (EIf (EBinOp "==" (EVar "i") (ELit (LInt 0))) (EListLit (ELit (LString "local.get $sd"))) (EIf (EBinOp "<=" (EVar "i") (EFieldAccess (EVar "slot") "contextDicts")) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get $sm")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EVar "i") (ELit (LInt 1)))))) (ELit (LString "")))) (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "local.get $sa")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EBinOp "-" (EBinOp "-" (EVar "i") (ELit (LInt 1))) (EFieldAccess (EVar "slot") "contextDicts"))))) (ELit (LString "")))))))
(DTypeSig false "slotBodyW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "MethodSlot") (TyFun (TyCon "SlotCallee") (TyFun (TyCon "ImplG") (TyFun (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "slotBodyW" ((PVar "prog") (PVar "iface") (PVar "slot") (PVar "callee") (PAs "g" (PCon "ImplG" (PVar "_method") PWild PWild (PVar "total") PWild (PVar "fnName"))) (PVar "operand") (PVar "values")) (EBlock (DoLet false false (PVar "ctx") (EFieldAccess (EVar "slot") "contextDicts")) (DoLet false false (PVar "supers") (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EApp (EVar "omLookup") (EVar "iface")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "superCounts")))) (DoLet false false (PVar "dicts") (EApp (EApp (EApp (EVar "leadingDictsW") (EVar "slot")) (EVar "callee")) (EVar "g"))) (DoLet false false (PVar "own") (EBinOp "-" (EVar "total") (EVar "dicts"))) (DoLet false false (PVar "dictLoads") (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (EVar "operand")) (EApp (EApp (EVar "range") (ELit (LInt 1))) (EBinOp "+" (EVar "ctx") (ELit (LInt 1))))) (EIf (EFieldAccess (EVar "callee") "inherited") (EApp (EVar "operand") (ELit (LInt 0))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "i")) (EBinOp "++" (EApp (EVar "operand") (ELit (LInt 0))) (EApp (EVar "superFieldW") (EBinOp "+" (EVar "supers") (EVar "i")))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EBinOp "-" (EVar "dicts") (EVar "ctx"))))))) (DoLet false false (PVar "value") (ELam ((PVar "i")) (EApp (EVar "operand") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EVar "ctx")) (EVar "i"))))) (DoExpr (EIf (EBinOp "==" (EVar "own") (EVar "values")) (EBinOp "++" (EBinOp "++" (EVar "dictLoads") (EApp (EApp (EDictApp "flatMap") (EVar "value")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "values")))) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallTailW")) (EVar "fnName")) (EBinOp "+" (EVar "dicts") (EVar "values"))))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "own") (ELit (LInt 0))) (EBinOp "<" (EVar "own") (EVar "values"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "dictLoads") (EApp (EApp (EDictApp "flatMap") (EVar "value")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "own")))) (EListLit (EApp (EApp (EApp (EApp (EVar "callFnW") (EVar "prog")) (EVar "CallValueW")) (EVar "fnName")) (EBinOp "+" (EVar "dicts") (EVar "own"))))) (EApp (EApp (EDictApp "flatMap") (EVar "value")) (EApp (EApp (EVar "range") (EVar "own")) (EVar "values")))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "CallTailW")) (EBinOp "-" (EVar "values") (EVar "own")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "defineClosureW") (EVar "prog")) (EVar "fnName")) (EVar "total")) (EVar "dictLoads")) (EApp (EApp (EDictApp "flatMap") (EVar "value")) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EVar "values")))) (EApp (EApp (EApp (EVar "applyW") (EVar "prog")) (EVar "CallTailW")) (EBinOp "+" (EVar "dicts") (EVar "values")))))))))
(DTypeSig true "isDictRouteW" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isDictRouteW" ((PCon "RDict" PWild)) (EVar "True"))
(DFunDef false "isDictRouteW" ((PCon "RDictFwd" PWild)) (EVar "True"))
(DFunDef false "isDictRouteW" ((PCon "RProj" PWild PWild)) (EVar "True"))
(DFunDef false "isDictRouteW" (PWild) (EVar "False"))
