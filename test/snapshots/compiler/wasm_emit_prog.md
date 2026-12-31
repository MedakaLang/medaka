# META
source_lines=421
stages=DESUGAR,MARK
# SOURCE
-- The program being emitted (`Prog`): its lookup tables, and what is true of the
-- function whose body is being written (`FnCtx`).

import ir.constructor_facts.{ConstructorFacts}
import support.symbol_encoding.{encodePair}
import backend.wasm_repr.{LocalSlot(..), WasmRepr(..)}
import backend.wasm_core_shapes.{isValBind}
import backend.wasm_scope.{Env}
import backend.wasm_static_types.{WasmTypeContext, wasmTypeContext}
import backend.wasm_static_types as StaticTypes
import backend.trmc_analysis.{SelfRef(..), TrmcVerdicts}
import ir.core_walk.{bindName}
import frontend.ast.{Addr(..), Loc(..), Pat(..), noDeclLoc}
import ir.core_ir.{
  CArm(..), CBind(..), CExpr(..), CGuard(..), CImplEntry(..), CProgram(..),
  CallSite(..), MethodEvidence(..), ifaceWordOfKey, noDeclFacts
}
import list.{get, zip}
import types.runtime_types.{RuntimeType(..)}
import support.ordmap.{
  OrdMap, omEmpty, omFromNames, omFromPairs, omHasKey, omLookup
}
import support.util.{filterList, listLen, maxI}
import ir.call_modes.{
  ArityEnv, callModeFor, definedArityOf, isPartialMode, programArities
}
import backend.emit_plan.{
  narrowByIface, EmitPlan(..), MethodSlot(..), MethodTables(..), SlotCallee(..),
  interfaceSlots
}
import backend.emit_support.{bindingOrigin, implEntryDeclaredArity}
import support.symbol_origin.{SymbolOrigin(..)}
import backend.wasm_emit_impl_entries.{
  ImplG(..), groupImplsBySiteW, implEntryAnswersW, implSiteKeyW,
  orEmptyEntriesW, resolveImplGroupsW
}
import backend.wasm_emit_params.{WParam(..), wParamId}
import backend.wasm_emit_state.{WasmEmit(..), emitDemandW, physicalPlanW}
import backend.wasm_emit_or_arms.{OrArm(..)}

-- Destination-passing TMC context. It is owned by a fresh WasmEmit so nested
-- and independent emission routes cannot leak loop-local authority.
public export data WTrmcCtx =
  | WTrmcOff
  | WTrmcOn SelfRef Int (List String) (List (String, Int)) Bool String String

-- A dispatch group's member while its body is emitted: the root, the label of its loop,
-- its arity, the members and the entries.  Its spine conses are then linked into the
-- group's destination and its base leaves close it (`wasm_emit_tmc.mdk`).
public export data WDispCtx =
  | WDispOff
  | WDispOn String String Int (List String) (List String)

-- The lookup tables of the program, each built once for the emission.
public export data WasmProgramIndex = WasmProgramIndex {
  fnNames : OrdMap Unit,
  valNames : OrdMap Unit,
  -- the defined arity of every top-level binding, constructor and impl entry
  -- (`call_modes.programArities`)
  arities : ArityEnv,
  implBuckets : OrdMap (List CImplEntry),
  -- the super count of each interface word (`DeclFacts.factSupers`); a word
  -- absent from it has no supers
  superCounts : OrdMap Int,
  -- the plan's method tables: each interface's slots and each instance's fills
  methodTables : MethodTables,
  -- the plan's self-recursive TRMC verdict (`EmitPlan.trmc`)
  trmc : TrmcVerdicts,
  -- the functions used as values, which need a closure wrapper
  fnValues : OrdMap Unit,
  ctor : ConstructorFacts,
  typeContext : WasmTypeContext,
}

public export data Prog = Prog {
  index : WasmProgramIndex,
  -- the user's types, in declaration order
  typeNames : List String,
  -- whether the module makes or applies closures
  useClos : Bool,
  implGroups : List ImplG,
  emit : WasmEmit,
  fn : FnCtx,
}

-- What is true of the ONE function whose body is being emitted: the TMC loop
-- or dispatch-group context its tail leaves redirect to, its first-clause site
-- (packed by `sitePackedW`, 0 for none), and the binding name its gap messages
-- cite.  It is a value of the `Prog` the body is emitted with, never a cell: a
-- function that needs a different context emits its body with a derived `Prog`
-- (`progInFn`, `progForBinding`, `progWithTrmc`, `progWithDisp`), so there is no
-- state to restore, and a lifted lambda or let-group member starts without its
-- encloser's TMC loop, dispatch group or clause site however it was reached.  A
-- lifted lambda keeps citing its encloser's binding name, and its gaps count
-- against its encloser's census binding.  `localSlots`, `localTypes`, `nextLocal`
-- and `scratchUsed` accumulate over that one body, so each function's `Prog` starts
-- them empty.
public export data FnCtx = FnCtx {
  trmc : WTrmcCtx,
  disp : WDispCtx,
  site : Int,
  binding : String,
  origin : SymbolOrigin,
  localSlots : Ref (OrdMap LocalSlot),
  localTypes : Ref (List WasmRepr),
  nextLocal : Ref Int,
  -- the scratch locals the body names, each with its depth (`scratchLocal`)
  scratchUsed : Ref (OrdMap Int),
  -- the binding the gap census attributes an event to (`fn f`, `impl m@T`, `val v`)
  censusBinding : String,
  -- arms whose body an or-pattern candidate shares, by index
  orBlocks : OrdMap OrArm,
  selfLoop : Option SelfLoopW,
}

-- The function being emitted, when a call of itself in tail position is a jump to the
-- start of its body.
public export data SelfLoopW = SelfLoopW {
  symbol : String,
  -- the locals of its parameters, in order
  params : List String,
  -- whether a call supplies the closure under the parameters
  takesClosure : Bool,
  -- whether such a call was emitted, so the body needs its loop
  jumped : Ref Bool,
}

freshFnCtx : Unit -> FnCtx
freshFnCtx () = FnCtx {
  trmc = WTrmcOff,
  disp = WDispOff,
  site = 0,
  binding = "?",
  origin = SymbolOrigin "?" "" 0 0,
  localSlots = Ref omEmpty,
  localTypes = Ref [],
  nextLocal = Ref 0,
  scratchUsed = Ref omEmpty,
  censusBinding = "?",
  orBlocks = omEmpty,
  selfLoop = None,
}

export
progUseClos : Prog -> Bool
progUseClos prog = prog.useClos

export
progIndex : Prog -> WasmProgramIndex
progIndex prog = prog.index

export
progEmit : Prog -> WasmEmit
progEmit prog = prog.emit

export
progFnCtx : Prog -> FnCtx
progFnCtx prog = prog.fn

-- [prog] for emitting the body of another function: no TMC loop, no dispatch
-- group, no clause site; the binding name is inherited.
export
progInFn : Prog -> Prog
progInFn prog = progWithFnCtx prog { freshFnCtx () |
  binding = (progFnCtx prog).binding,
  origin = (progFnCtx prog).origin,
  censusBinding = (progFnCtx prog).censusBinding,
}

-- [progInFn prog] for the binding [name] at [loc], whose first clause is at [site].
export
progForBinding : String -> Loc -> Int -> Prog -> Prog
progForBinding name loc site prog = progWithFnCtx prog { freshFnCtx () |
  site = site,
  binding = name,
  origin = bindingOrigin name loc,
  censusBinding = (progFnCtx prog).censusBinding,
}

-- [prog] with its physical definitions and uses attributed to [label], for a
-- body that has no source binding of its own (an impl method, `main`, a value).
export
progWithOrigin : String -> Prog -> Prog
progWithOrigin label prog =
  progWithFnCtx prog { progFnCtx prog | origin = SymbolOrigin label "" 0 0 }

-- [prog] with its gap census events attributed to [name].
export
progWithCensus : String -> Prog -> Prog
progWithCensus name prog =
  progWithFnCtx prog { progFnCtx prog | censusBinding = name }

-- The binding name the body being emitted with [prog] cites in a gap message.
export
progBinding : Prog -> String
progBinding prog = (progFnCtx prog).binding

-- [prog] for the body of the function [symbol], whose parameters are in [params].
export
progWithSelfLoop : String -> List WParam -> Bool -> Prog -> Prog
progWithSelfLoop symbol params takesClosure prog = progWithFnCtx
  prog
  { progFnCtx prog |
    selfLoop = Some SelfLoopW {
      symbol = symbol,
      params = map wParamId params,
      takesClosure = takesClosure,
      jumped = Ref False,
    },
  }

-- [prog] with [ctx] as the loop its tail leaves are emitted for
export
progWithTrmc : WTrmcCtx -> Prog -> Prog
progWithTrmc ctx prog =
  progWithFnCtx prog { progFnCtx prog | trmc = ctx, selfLoop = None }

-- [prog] with [ctx] as the dispatch-group context of the body about to be emitted.
export
progWithDisp : WDispCtx -> Prog -> Prog
progWithDisp ctx prog =
  progWithFnCtx prog { progFnCtx prog | disp = ctx, selfLoop = None }

export
progWithFnCtx : Prog -> FnCtx -> Prog
progWithFnCtx prog fn = { prog | fn = fn }

export
progTrmcW : Prog -> TrmcVerdicts
progTrmcW prog = (progIndex prog).trmc

export
progFnMemberW : Prog -> String -> Bool
progFnMemberW prog n = omHasKey n (progIndex prog).fnNames

export
progValMemberW : Prog -> String -> Bool
progValMemberW prog x = omHasKey x (progIndex prog).valNames

-- The program [cp] planned by [plan], for the emission [emit].
export
makeProg : WasmEmit -> EmitPlan -> CProgram -> Prog
makeProg emit plan (cp@(CProgram _ _ _ impls _ _)) = Prog {
  index = makeWasmProgramIndex plan cp,
  typeNames = plan.constructorFacts.typeOrder,
  useClos = (physicalPlanW plan).useClos,
  implGroups = resolveImplGroupsW impls plan.implGroups,
  emit = emit,
  fn = freshFnCtx (),
}

makeWasmProgramIndex : EmitPlan -> CProgram -> WasmProgramIndex
makeWasmProgramIndex plan (cp@(CProgram groups _ _ impls _ facts)) =
  let (CProgram _ ctorArs ctorTypes _ mctx _) = cp
  WasmProgramIndex {
    fnNames = omFromNames (collectFnNames groups) omEmpty,
    valNames = omFromNames (collectValNames groups) omEmpty,
    arities =
      programArities (CProgram groups ctorArs ctorTypes impls mctx noDeclFacts),
    implBuckets = groupImplsBySiteW impls,
    superCounts = omFromPairs facts.factSupers omEmpty,
    methodTables = plan.methodTables,
    trmc = plan.trmc,
    fnValues = (physicalPlanW plan).fnValues,
    ctor = plan.constructorFacts,
    typeContext = wasmTypeContext plan.wasmInputs.ctorFloatFields cp,
  }

-- The impl entries of [method] in the instance [tag], in original order.
siteEntriesW : Prog -> String -> String -> List CImplEntry
siteEntriesW prog method tag =
  let bucket = implSiteKeyW method tag
  orEmptyEntriesW (omLookup bucket (progIndex prog).implBuckets)

-- The defined arity of a callee reached outside an application (a value-position
-- occurrence, a dispatch-group member), read from the program as
-- `call_modes.stampCallModes` reads it for an application.
export
definedArityW : Prog -> CExpr -> Option Int
definedArityW prog hd = definedArityOf (progIndex prog).arities omEmpty hd

-- a top-level function's parameter count, or -1 when [n] names no function (the
-- contract the shared dispatch-group detection takes)
export
fnParamCountW : Prog -> String -> Int
fnParamCountW prog n =
  if progFnMemberW prog n then
    optionOr (-1) (definedArityW prog (CVar n AGlobal))
  else
    -1

-- The defined function a name refers to: itself, or its `core__` form where a bare
-- prelude name was synthesized (`compiler/TYPECHECK-TARGET-ARCHITECTURE.md`, SA-10a
-- item 20, accommodation 12).
export
canonFn : Prog -> String -> String
canonFn prog n =
  if progFnMemberW prog n then
    n
  else if progFnMemberW prog (encodePair "core" n) then
    encodePair "core" n
  else
    n

export
rawProgramW : Prog -> Bool
rawProgramW prog = not (emitDemandW (progEmit prog)).useRef

-- Each slot of instance [key] with its callees.  An instance the plan has no
-- groups for had every impl dropped by the reach filter, so none of its slots
-- has a callee.
export
instanceFillsW : Prog -> String -> List (MethodSlot, List SlotCallee)
instanceFillsW prog key =
  let tables = (progIndex prog).methodTables
  let slots = interfaceSlots tables (ifaceWordOfKey key)
  match omLookup key tables.instances
    Some table => zip slots table.fills
    None => map (slot => (slot, [])) slots

-- the method's USER arity for an eta-value closure: the occurrence's defined arity
-- (an RKey route the selected entry's parameters).  A route with no static arity (a runtime
-- dictionary) exposes the occurrence's declared arity.
export
methodValueArityW : Prog -> CExpr -> Int
methodValueArityW prog (node@(CMethod _ (MethodEvidence _ siteArity _ _ _))) =
  match definedArityW prog node
    Some n => maxI 0 n
    None => siteArity
methodValueArityW _ _ = 0

-- [hd] applied to [args], stamped with the mode `call_modes.stampCallModes` would
-- give it: the application an eta-value closure's body makes.  It is that body's
-- tail call, so it is flagged as one unless it is a partial application.
export
stampedAppW : Prog -> CExpr -> List CExpr -> CExpr
stampedAppW prog hd args =
  let mode = callModeFor (definedArityW prog hd) (listLen args)
  CApp hd args (CallSite mode (not (isPartialMode mode)) noDeclLoc)

export
progImplGroups : Prog -> List ImplG
progImplGroups prog = prog.implGroups

-- the entry of the occurrence's interface [iface] for (method, tag) at the site's
-- arity: a supplied method, or an inherited default's per-instance body
export
implForWSite : Prog -> String -> String -> String -> Int -> Option CImplEntry
implForWSite prog method iface tag siteArity =
  findByKeyArityW
    tag
    siteArity
    (narrowByIface iface (siteEntriesW prog method tag))

findByKeyArityW : String -> Int -> List CImplEntry -> Option CImplEntry
findByKeyArityW tag siteArity xs0 = go xs0
  where
    go [] = None
    go (entry :: rest) =
      if implEntryAnswersW tag entry
        && implEntryDeclaredArity entry == siteArity then
        Some entry
      else
        go rest

export
varStamp : Prog -> Env -> String -> RuntimeType
varStamp prog = StaticTypes.varStamp (progIndex prog).typeContext

export
returnStamp : Prog -> Env -> String -> RuntimeType
returnStamp prog = StaticTypes.returnStamp (progIndex prog).typeContext

export
cexprStamp : Prog -> Env -> CExpr -> RuntimeType
cexprStamp prog = StaticTypes.cexprStamp (progIndex prog).typeContext

-- is [e] statically a Float?
export
cexprIsFloat : Prog -> Env -> CExpr -> Bool
cexprIsFloat prog env e = cexprStamp prog env e == RTFloat

-- [prog] for emitting a tree whose shared arms are [shared].
export
progWithOrBlocks : List OrArm -> Prog -> Prog
progWithOrBlocks shared prog =
  let blocks =
    omFromPairs (map (a => (intToString a.oaIndex, a)) shared) omEmpty
  progWithFnCtx prog { progFnCtx prog | orBlocks = blocks }

-- Arm [i]'s pattern, guards and body, and the shared arm its leaves branch to
-- when the body is shared.  A `CArmAlt`'s body is its owner's.
export
leafArm : Prog ->
  List CArm ->
  Int ->
  Option (Pat, List CGuard, CExpr, Option OrArm)
leafArm prog arms i = match get i arms
  Some (CArm pat guards body) => Some (pat, guards, body, orBlockOf prog i)
  Some (CArmAlt pat guards owner) => match get owner arms
    Some (CArm _ _ body) => Some (pat, guards, body, orBlockOf prog owner)
    _ => None
  None => None

orBlockOf : Prog -> Int -> Option OrArm
orBlockOf prog i = omLookup (intToString i) (progFnCtx prog).orBlocks

isFnBind : CBind -> Bool
isFnBind (CBind "main" _ _ _) = False
isFnBind b = not (isValBind b)

export
userFnBinds : List CBind -> List CBind
userFnBinds groups = filterList isFnBind groups

collectFnNames : List CBind -> List String
collectFnNames groups = map bindName (filterList isFnBind groups)

export
collectValNames : List CBind -> List String
collectValNames groups = map bindName (filterList isValBind groups)
# DESUGAR
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "LocalSlot" true) (mem "WasmRepr" true))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "isValBind" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "WasmTypeContext" false) (mem "wasmTypeContext" false))))
(DUse false (UseAlias ("backend" "wasm_static_types") "StaticTypes"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" true) (mem "TrmcVerdicts" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Loc" true) (mem "Pat" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CallSite" true) (mem "MethodEvidence" true) (mem "ifaceWordOfKey" false) (mem "noDeclFacts" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "zip" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false) (mem "maxI" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "ArityEnv" false) (mem "callModeFor" false) (mem "definedArityOf" false) (mem "isPartialMode" false) (mem "programArities" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "narrowByIface" false) (mem "EmitPlan" true) (mem "MethodSlot" true) (mem "MethodTables" true) (mem "SlotCallee" true) (mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindingOrigin" false) (mem "implEntryDeclaredArity" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "ImplG" true) (mem "groupImplsBySiteW" false) (mem "implEntryAnswersW" false) (mem "implSiteKeyW" false) (mem "orEmptyEntriesW" false) (mem "resolveImplGroupsW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "emitDemandW" false) (mem "physicalPlanW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_or_arms") ((mem "OrArm" true))))
(DData Public "WTrmcCtx" () ((variant "WTrmcOff" (ConPos)) (variant "WTrmcOn" (ConPos (TyCon "SelfRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Bool") (TyCon "String") (TyCon "String")))) ())
(DData Public "WDispCtx" () ((variant "WDispOff" (ConPos)) (variant "WDispOn" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Public "WasmProgramIndex" () ((variant "WasmProgramIndex" (ConNamed (field "fnNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "valNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "arities" (TyCon "ArityEnv")) (field "implBuckets" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))) (field "superCounts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "methodTables" (TyCon "MethodTables")) (field "trmc" (TyCon "TrmcVerdicts")) (field "fnValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ctor" (TyCon "ConstructorFacts")) (field "typeContext" (TyCon "WasmTypeContext"))))) ())
(DData Public "Prog" () ((variant "Prog" (ConNamed (field "index" (TyCon "WasmProgramIndex")) (field "typeNames" (TyApp (TyCon "List") (TyCon "String"))) (field "useClos" (TyCon "Bool")) (field "implGroups" (TyApp (TyCon "List") (TyCon "ImplG"))) (field "emit" (TyCon "WasmEmit")) (field "fn" (TyCon "FnCtx"))))) ())
(DData Public "FnCtx" () ((variant "FnCtx" (ConNamed (field "trmc" (TyCon "WTrmcCtx")) (field "disp" (TyCon "WDispCtx")) (field "site" (TyCon "Int")) (field "binding" (TyCon "String")) (field "origin" (TyCon "SymbolOrigin")) (field "localSlots" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "LocalSlot")))) (field "localTypes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "WasmRepr")))) (field "nextLocal" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "scratchUsed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "censusBinding" (TyCon "String")) (field "orBlocks" (TyApp (TyCon "OrdMap") (TyCon "OrArm"))) (field "selfLoop" (TyApp (TyCon "Option") (TyCon "SelfLoopW")))))) ())
(DData Public "SelfLoopW" () ((variant "SelfLoopW" (ConNamed (field "symbol" (TyCon "String")) (field "params" (TyApp (TyCon "List") (TyCon "String"))) (field "takesClosure" (TyCon "Bool")) (field "jumped" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig false "freshFnCtx" (TyFun (TyCon "Unit") (TyCon "FnCtx")))
(DFunDef false "freshFnCtx" ((PLit LUnit)) (ERecordCreate "FnCtx" ((fa "trmc" (EVar "WTrmcOff")) (fa "disp" (EVar "WDispOff")) (fa "site" (ELit (LInt 0))) (fa "binding" (ELit (LString "?"))) (fa "origin" (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "?"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (fa "localSlots" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "localTypes" (EApp (EVar "Ref") (EListLit))) (fa "nextLocal" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scratchUsed" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "censusBinding" (ELit (LString "?"))) (fa "orBlocks" (EVar "omEmpty")) (fa "selfLoop" (EVar "None")))))
(DTypeSig true "progUseClos" (TyFun (TyCon "Prog") (TyCon "Bool")))
(DFunDef false "progUseClos" ((PVar "prog")) (EFieldAccess (EVar "prog") "useClos"))
(DTypeSig true "progIndex" (TyFun (TyCon "Prog") (TyCon "WasmProgramIndex")))
(DFunDef false "progIndex" ((PVar "prog")) (EFieldAccess (EVar "prog") "index"))
(DTypeSig true "progEmit" (TyFun (TyCon "Prog") (TyCon "WasmEmit")))
(DFunDef false "progEmit" ((PVar "prog")) (EFieldAccess (EVar "prog") "emit"))
(DTypeSig true "progFnCtx" (TyFun (TyCon "Prog") (TyCon "FnCtx")))
(DFunDef false "progFnCtx" ((PVar "prog")) (EFieldAccess (EVar "prog") "fn"))
(DTypeSig true "progInFn" (TyFun (TyCon "Prog") (TyCon "Prog")))
(DFunDef false "progInFn" ((PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "freshFnCtx") (ELit LUnit)) ((fa "binding" (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "binding")) (fa "origin" (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (fa "censusBinding" (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "censusBinding"))))))
(DTypeSig true "progForBinding" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Int") (TyFun (TyCon "Prog") (TyCon "Prog"))))))
(DFunDef false "progForBinding" ((PVar "name") (PVar "loc") (PVar "site") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "freshFnCtx") (ELit LUnit)) ((fa "site" (EVar "site")) (fa "binding" (EVar "name")) (fa "origin" (EApp (EApp (EVar "bindingOrigin") (EVar "name")) (EVar "loc"))) (fa "censusBinding" (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "censusBinding"))))))
(DTypeSig true "progWithOrigin" (TyFun (TyCon "String") (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithOrigin" ((PVar "label") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "origin" (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EVar "label")) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DTypeSig true "progWithCensus" (TyFun (TyCon "String") (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithCensus" ((PVar "name") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "censusBinding" (EVar "name"))))))
(DTypeSig true "progBinding" (TyFun (TyCon "Prog") (TyCon "String")))
(DFunDef false "progBinding" ((PVar "prog")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "binding"))
(DTypeSig true "progWithSelfLoop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyCon "Bool") (TyFun (TyCon "Prog") (TyCon "Prog"))))))
(DFunDef false "progWithSelfLoop" ((PVar "symbol") (PVar "params") (PVar "takesClosure") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "selfLoop" (EApp (EVar "Some") (ERecordCreate "SelfLoopW" ((fa "symbol" (EVar "symbol")) (fa "params" (EApp (EApp (EVar "map") (EVar "wParamId")) (EVar "params"))) (fa "takesClosure" (EVar "takesClosure")) (fa "jumped" (EApp (EVar "Ref") (EVar "False")))))))))))
(DTypeSig true "progWithTrmc" (TyFun (TyCon "WTrmcCtx") (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithTrmc" ((PVar "ctx") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "trmc" (EVar "ctx")) (fa "selfLoop" (EVar "None"))))))
(DTypeSig true "progWithDisp" (TyFun (TyCon "WDispCtx") (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithDisp" ((PVar "ctx") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "disp" (EVar "ctx")) (fa "selfLoop" (EVar "None"))))))
(DTypeSig true "progWithFnCtx" (TyFun (TyCon "Prog") (TyFun (TyCon "FnCtx") (TyCon "Prog"))))
(DFunDef false "progWithFnCtx" ((PVar "prog") (PVar "fn")) (ERecordUpdate (EVar "prog") ((fa "fn" (EVar "fn")))))
(DTypeSig true "progTrmcW" (TyFun (TyCon "Prog") (TyCon "TrmcVerdicts")))
(DFunDef false "progTrmcW" ((PVar "prog")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "trmc"))
(DTypeSig true "progFnMemberW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "progFnMemberW" ((PVar "prog") (PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "fnNames")))
(DTypeSig true "progValMemberW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "progValMemberW" ((PVar "prog") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "valNames")))
(DTypeSig true "makeProg" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyCon "Prog")))))
(DFunDef false "makeProg" ((PVar "emit") (PVar "plan") (PAs "cp" (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild PWild))) (ERecordCreate "Prog" ((fa "index" (EApp (EApp (EVar "makeWasmProgramIndex") (EVar "plan")) (EVar "cp"))) (fa "typeNames" (EFieldAccess (EFieldAccess (EVar "plan") "constructorFacts") "typeOrder")) (fa "useClos" (EFieldAccess (EApp (EVar "physicalPlanW") (EVar "plan")) "useClos")) (fa "implGroups" (EApp (EApp (EVar "resolveImplGroupsW") (EVar "impls")) (EFieldAccess (EVar "plan") "implGroups"))) (fa "emit" (EVar "emit")) (fa "fn" (EApp (EVar "freshFnCtx") (ELit LUnit))))))
(DTypeSig false "makeWasmProgramIndex" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyCon "WasmProgramIndex"))))
(DFunDef false "makeWasmProgramIndex" ((PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") PWild PWild (PVar "impls") PWild (PVar "facts")))) (EBlock (DoLet false false (PCon "CProgram" PWild (PVar "ctorArs") (PVar "ctorTypes") PWild (PVar "mctx") PWild) (EVar "cp")) (DoExpr (ERecordCreate "WasmProgramIndex" ((fa "fnNames" (EApp (EApp (EVar "omFromNames") (EApp (EVar "collectFnNames") (EVar "groups"))) (EVar "omEmpty"))) (fa "valNames" (EApp (EApp (EVar "omFromNames") (EApp (EVar "collectValNames") (EVar "groups"))) (EVar "omEmpty"))) (fa "arities" (EApp (EVar "programArities") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "noDeclFacts")))) (fa "implBuckets" (EApp (EVar "groupImplsBySiteW") (EVar "impls"))) (fa "superCounts" (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "facts") "factSupers")) (EVar "omEmpty"))) (fa "methodTables" (EFieldAccess (EVar "plan") "methodTables")) (fa "trmc" (EFieldAccess (EVar "plan") "trmc")) (fa "fnValues" (EFieldAccess (EApp (EVar "physicalPlanW") (EVar "plan")) "fnValues")) (fa "ctor" (EFieldAccess (EVar "plan") "constructorFacts")) (fa "typeContext" (EApp (EApp (EVar "wasmTypeContext") (EFieldAccess (EFieldAccess (EVar "plan") "wasmInputs") "ctorFloatFields")) (EVar "cp"))))))))
(DTypeSig false "siteEntriesW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "siteEntriesW" ((PVar "prog") (PVar "method") (PVar "tag")) (EBlock (DoLet false false (PVar "bucket") (EApp (EApp (EVar "implSiteKeyW") (EVar "method")) (EVar "tag"))) (DoExpr (EApp (EVar "orEmptyEntriesW") (EApp (EApp (EVar "omLookup") (EVar "bucket")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "implBuckets"))))))
(DTypeSig true "definedArityW" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "definedArityW" ((PVar "prog") (PVar "hd")) (EApp (EApp (EApp (EVar "definedArityOf") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "arities")) (EVar "omEmpty")) (EVar "hd")))
(DTypeSig true "fnParamCountW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "fnParamCountW" ((PVar "prog") (PVar "n")) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "n")) (EApp (EApp (EVar "optionOr") (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EApp (EApp (EVar "CVar") (EVar "n")) (EVar "AGlobal")))) (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig true "canonFn" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonFn" ((PVar "prog") (PVar "n")) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "n")) (EVar "n") (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n")) (EVar "n"))))
(DTypeSig true "rawProgramW" (TyFun (TyCon "Prog") (TyCon "Bool")))
(DFunDef false "rawProgramW" ((PVar "prog")) (EApp (EVar "not") (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "useRef")))
(DTypeSig true "instanceFillsW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "MethodSlot") (TyApp (TyCon "List") (TyCon "SlotCallee")))))))
(DFunDef false "instanceFillsW" ((PVar "prog") (PVar "key")) (EBlock (DoLet false false (PVar "tables") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "methodTables")) (DoLet false false (PVar "slots") (EApp (EApp (EVar "interfaceSlots") (EVar "tables")) (EApp (EVar "ifaceWordOfKey") (EVar "key")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "tables") "instances")) (arm (PCon "Some" (PVar "table")) () (EApp (EApp (EVar "zip") (EVar "slots")) (EFieldAccess (EVar "table") "fills"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (ETuple (EVar "slot") (EListLit)))) (EVar "slots")))))))
(DTypeSig true "methodValueArityW" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "methodValueArityW" ((PVar "prog") (PAs "node" (PCon "CMethod" PWild (PCon "MethodEvidence" PWild (PVar "siteArity") PWild PWild PWild)))) (EMatch (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EVar "node")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "maxI") (ELit (LInt 0))) (EVar "n"))) (arm (PCon "None") () (EVar "siteArity"))))
(DFunDef false "methodValueArityW" (PWild PWild) (ELit (LInt 0)))
(DTypeSig true "stampedAppW" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "stampedAppW" ((PVar "prog") (PVar "hd") (PVar "args")) (EBlock (DoLet false false (PVar "mode") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EVar "hd"))) (EApp (EVar "listLen") (EVar "args")))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EVar "hd")) (EVar "args")) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EApp (EVar "not") (EApp (EVar "isPartialMode") (EVar "mode")))) (EVar "noDeclLoc"))))))
(DTypeSig true "progImplGroups" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "ImplG"))))
(DFunDef false "progImplGroups" ((PVar "prog")) (EFieldAccess (EVar "prog") "implGroups"))
(DTypeSig true "implForWSite" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CImplEntry"))))))))
(DFunDef false "implForWSite" ((PVar "prog") (PVar "method") (PVar "iface") (PVar "tag") (PVar "siteArity")) (EApp (EApp (EApp (EVar "findByKeyArityW") (EVar "tag")) (EVar "siteArity")) (EApp (EApp (EVar "narrowByIface") (EVar "iface")) (EApp (EApp (EApp (EVar "siteEntriesW") (EVar "prog")) (EVar "method")) (EVar "tag")))))
(DTypeSig false "findByKeyArityW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "Option") (TyCon "CImplEntry"))))))
(DFunDef false "findByKeyArityW" ((PVar "tag") (PVar "siteArity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "entry") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "implEntryAnswersW") (EVar "tag")) (EVar "entry")) (EBinOp "==" (EApp (EVar "implEntryDeclaredArity") (EVar "entry")) (EVar "siteArity"))) (EApp (EVar "Some") (EVar "entry")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "varStamp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "varStamp" ((PVar "prog")) (EApp (EVar "StaticTypes.varStamp") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "typeContext")))
(DTypeSig true "returnStamp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "returnStamp" ((PVar "prog")) (EApp (EVar "StaticTypes.returnStamp") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "typeContext")))
(DTypeSig true "cexprStamp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))
(DFunDef false "cexprStamp" ((PVar "prog")) (EApp (EVar "StaticTypes.cexprStamp") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "typeContext")))
(DTypeSig true "cexprIsFloat" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "cexprIsFloat" ((PVar "prog") (PVar "env") (PVar "e")) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")) (EVar "RTFloat")))
(DTypeSig true "progWithOrBlocks" (TyFun (TyApp (TyCon "List") (TyCon "OrArm")) (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithOrBlocks" ((PVar "shared") (PVar "prog")) (EBlock (DoLet false false (PVar "blocks") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "intToString") (EFieldAccess (EVar "a") "oaIndex")) (EVar "a")))) (EVar "shared"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "orBlocks" (EVar "blocks"))))))))
(DTypeSig true "leafArm" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "OrArm"))))))))
(DFunDef false "leafArm" ((PVar "prog") (PVar "arms") (PVar "i")) (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms")) (arm (PCon "Some" (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) () (EApp (EVar "Some") (ETuple (EVar "pat") (EVar "guards") (EVar "body") (EApp (EApp (EVar "orBlockOf") (EVar "prog")) (EVar "i"))))) (arm (PCon "Some" (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) () (EMatch (EApp (EApp (EVar "get") (EVar "owner")) (EVar "arms")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EApp (EVar "Some") (ETuple (EVar "pat") (EVar "guards") (EVar "body") (EApp (EApp (EVar "orBlockOf") (EVar "prog")) (EVar "owner"))))) (arm PWild () (EVar "None")))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "orBlockOf" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "OrArm")))))
(DFunDef false "orBlockOf" ((PVar "prog") (PVar "i")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "orBlocks")))
(DTypeSig false "isFnBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isFnBind" ((PCon "CBind" (PLit (LString "main")) PWild PWild PWild)) (EVar "False"))
(DFunDef false "isFnBind" ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b"))))
(DTypeSig true "userFnBinds" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "userFnBinds" ((PVar "groups")) (EApp (EApp (EVar "filterList") (EVar "isFnBind")) (EVar "groups")))
(DTypeSig false "collectFnNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectFnNames" ((PVar "groups")) (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (EVar "isFnBind")) (EVar "groups"))))
(DTypeSig true "collectValNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectValNames" ((PVar "groups")) (EApp (EApp (EVar "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (EVar "isValBind")) (EVar "groups"))))
# MARK
(DUse false (UseGroup ("ir" "constructor_facts") ((mem "ConstructorFacts" false))))
(DUse false (UseGroup ("support" "symbol_encoding") ((mem "encodePair" false))))
(DUse false (UseGroup ("backend" "wasm_repr") ((mem "LocalSlot" true) (mem "WasmRepr" true))))
(DUse false (UseGroup ("backend" "wasm_core_shapes") ((mem "isValBind" false))))
(DUse false (UseGroup ("backend" "wasm_scope") ((mem "Env" false))))
(DUse false (UseGroup ("backend" "wasm_static_types") ((mem "WasmTypeContext" false) (mem "wasmTypeContext" false))))
(DUse false (UseAlias ("backend" "wasm_static_types") "StaticTypes"))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" true) (mem "TrmcVerdicts" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "bindName" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Addr" true) (mem "Loc" true) (mem "Pat" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CBind" true) (mem "CExpr" true) (mem "CGuard" true) (mem "CImplEntry" true) (mem "CProgram" true) (mem "CallSite" true) (mem "MethodEvidence" true) (mem "ifaceWordOfKey" false) (mem "noDeclFacts" false))))
(DUse false (UseGroup ("list") ((mem "get" false) (mem "zip" false))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omFromPairs" false) (mem "omHasKey" false) (mem "omLookup" false))))
(DUse false (UseGroup ("support" "util") ((mem "filterList" false) (mem "listLen" false) (mem "maxI" false))))
(DUse false (UseGroup ("ir" "call_modes") ((mem "ArityEnv" false) (mem "callModeFor" false) (mem "definedArityOf" false) (mem "isPartialMode" false) (mem "programArities" false))))
(DUse false (UseGroup ("backend" "emit_plan") ((mem "narrowByIface" false) (mem "EmitPlan" true) (mem "MethodSlot" true) (mem "MethodTables" true) (mem "SlotCallee" true) (mem "interfaceSlots" false))))
(DUse false (UseGroup ("backend" "emit_support") ((mem "bindingOrigin" false) (mem "implEntryDeclaredArity" false))))
(DUse false (UseGroup ("support" "symbol_origin") ((mem "SymbolOrigin" true))))
(DUse false (UseGroup ("backend" "wasm_emit_impl_entries") ((mem "ImplG" true) (mem "groupImplsBySiteW" false) (mem "implEntryAnswersW" false) (mem "implSiteKeyW" false) (mem "orEmptyEntriesW" false) (mem "resolveImplGroupsW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_params") ((mem "WParam" true) (mem "wParamId" false))))
(DUse false (UseGroup ("backend" "wasm_emit_state") ((mem "WasmEmit" true) (mem "emitDemandW" false) (mem "physicalPlanW" false))))
(DUse false (UseGroup ("backend" "wasm_emit_or_arms") ((mem "OrArm" true))))
(DData Public "WTrmcCtx" () ((variant "WTrmcOff" (ConPos)) (variant "WTrmcOn" (ConPos (TyCon "SelfRef") (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int"))) (TyCon "Bool") (TyCon "String") (TyCon "String")))) ())
(DData Public "WDispCtx" () ((variant "WDispOff" (ConPos)) (variant "WDispOn" (ConPos (TyCon "String") (TyCon "String") (TyCon "Int") (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))) ())
(DData Public "WasmProgramIndex" () ((variant "WasmProgramIndex" (ConNamed (field "fnNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "valNames" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "arities" (TyCon "ArityEnv")) (field "implBuckets" (TyApp (TyCon "OrdMap") (TyApp (TyCon "List") (TyCon "CImplEntry")))) (field "superCounts" (TyApp (TyCon "OrdMap") (TyCon "Int"))) (field "methodTables" (TyCon "MethodTables")) (field "trmc" (TyCon "TrmcVerdicts")) (field "fnValues" (TyApp (TyCon "OrdMap") (TyCon "Unit"))) (field "ctor" (TyCon "ConstructorFacts")) (field "typeContext" (TyCon "WasmTypeContext"))))) ())
(DData Public "Prog" () ((variant "Prog" (ConNamed (field "index" (TyCon "WasmProgramIndex")) (field "typeNames" (TyApp (TyCon "List") (TyCon "String"))) (field "useClos" (TyCon "Bool")) (field "implGroups" (TyApp (TyCon "List") (TyCon "ImplG"))) (field "emit" (TyCon "WasmEmit")) (field "fn" (TyCon "FnCtx"))))) ())
(DData Public "FnCtx" () ((variant "FnCtx" (ConNamed (field "trmc" (TyCon "WTrmcCtx")) (field "disp" (TyCon "WDispCtx")) (field "site" (TyCon "Int")) (field "binding" (TyCon "String")) (field "origin" (TyCon "SymbolOrigin")) (field "localSlots" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "LocalSlot")))) (field "localTypes" (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "WasmRepr")))) (field "nextLocal" (TyApp (TyCon "Ref") (TyCon "Int"))) (field "scratchUsed" (TyApp (TyCon "Ref") (TyApp (TyCon "OrdMap") (TyCon "Int")))) (field "censusBinding" (TyCon "String")) (field "orBlocks" (TyApp (TyCon "OrdMap") (TyCon "OrArm"))) (field "selfLoop" (TyApp (TyCon "Option") (TyCon "SelfLoopW")))))) ())
(DData Public "SelfLoopW" () ((variant "SelfLoopW" (ConNamed (field "symbol" (TyCon "String")) (field "params" (TyApp (TyCon "List") (TyCon "String"))) (field "takesClosure" (TyCon "Bool")) (field "jumped" (TyApp (TyCon "Ref") (TyCon "Bool")))))) ())
(DTypeSig false "freshFnCtx" (TyFun (TyCon "Unit") (TyCon "FnCtx")))
(DFunDef false "freshFnCtx" ((PLit LUnit)) (ERecordCreate "FnCtx" ((fa "trmc" (EVar "WTrmcOff")) (fa "disp" (EVar "WDispOff")) (fa "site" (ELit (LInt 0))) (fa "binding" (ELit (LString "?"))) (fa "origin" (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (ELit (LString "?"))) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0)))) (fa "localSlots" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "localTypes" (EApp (EVar "Ref") (EListLit))) (fa "nextLocal" (EApp (EVar "Ref") (ELit (LInt 0)))) (fa "scratchUsed" (EApp (EVar "Ref") (EVar "omEmpty"))) (fa "censusBinding" (ELit (LString "?"))) (fa "orBlocks" (EVar "omEmpty")) (fa "selfLoop" (EVar "None")))))
(DTypeSig true "progUseClos" (TyFun (TyCon "Prog") (TyCon "Bool")))
(DFunDef false "progUseClos" ((PVar "prog")) (EFieldAccess (EVar "prog") "useClos"))
(DTypeSig true "progIndex" (TyFun (TyCon "Prog") (TyCon "WasmProgramIndex")))
(DFunDef false "progIndex" ((PVar "prog")) (EFieldAccess (EVar "prog") "index"))
(DTypeSig true "progEmit" (TyFun (TyCon "Prog") (TyCon "WasmEmit")))
(DFunDef false "progEmit" ((PVar "prog")) (EFieldAccess (EVar "prog") "emit"))
(DTypeSig true "progFnCtx" (TyFun (TyCon "Prog") (TyCon "FnCtx")))
(DFunDef false "progFnCtx" ((PVar "prog")) (EFieldAccess (EVar "prog") "fn"))
(DTypeSig true "progInFn" (TyFun (TyCon "Prog") (TyCon "Prog")))
(DFunDef false "progInFn" ((PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "freshFnCtx") (ELit LUnit)) ((fa "binding" (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "binding")) (fa "origin" (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "origin")) (fa "censusBinding" (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "censusBinding"))))))
(DTypeSig true "progForBinding" (TyFun (TyCon "String") (TyFun (TyCon "Loc") (TyFun (TyCon "Int") (TyFun (TyCon "Prog") (TyCon "Prog"))))))
(DFunDef false "progForBinding" ((PVar "name") (PVar "loc") (PVar "site") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "freshFnCtx") (ELit LUnit)) ((fa "site" (EVar "site")) (fa "binding" (EVar "name")) (fa "origin" (EApp (EApp (EVar "bindingOrigin") (EVar "name")) (EVar "loc"))) (fa "censusBinding" (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "censusBinding"))))))
(DTypeSig true "progWithOrigin" (TyFun (TyCon "String") (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithOrigin" ((PVar "label") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "origin" (EApp (EApp (EApp (EApp (EVar "SymbolOrigin") (EVar "label")) (ELit (LString ""))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DTypeSig true "progWithCensus" (TyFun (TyCon "String") (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithCensus" ((PVar "name") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "censusBinding" (EVar "name"))))))
(DTypeSig true "progBinding" (TyFun (TyCon "Prog") (TyCon "String")))
(DFunDef false "progBinding" ((PVar "prog")) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "binding"))
(DTypeSig true "progWithSelfLoop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "WParam")) (TyFun (TyCon "Bool") (TyFun (TyCon "Prog") (TyCon "Prog"))))))
(DFunDef false "progWithSelfLoop" ((PVar "symbol") (PVar "params") (PVar "takesClosure") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "selfLoop" (EApp (EVar "Some") (ERecordCreate "SelfLoopW" ((fa "symbol" (EVar "symbol")) (fa "params" (EApp (EApp (EMethodRef "map") (EVar "wParamId")) (EVar "params"))) (fa "takesClosure" (EVar "takesClosure")) (fa "jumped" (EApp (EVar "Ref") (EVar "False")))))))))))
(DTypeSig true "progWithTrmc" (TyFun (TyCon "WTrmcCtx") (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithTrmc" ((PVar "ctx") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "trmc" (EVar "ctx")) (fa "selfLoop" (EVar "None"))))))
(DTypeSig true "progWithDisp" (TyFun (TyCon "WDispCtx") (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithDisp" ((PVar "ctx") (PVar "prog")) (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "disp" (EVar "ctx")) (fa "selfLoop" (EVar "None"))))))
(DTypeSig true "progWithFnCtx" (TyFun (TyCon "Prog") (TyFun (TyCon "FnCtx") (TyCon "Prog"))))
(DFunDef false "progWithFnCtx" ((PVar "prog") (PVar "fn")) (ERecordUpdate (EVar "prog") ((fa "fn" (EVar "fn")))))
(DTypeSig true "progTrmcW" (TyFun (TyCon "Prog") (TyCon "TrmcVerdicts")))
(DFunDef false "progTrmcW" ((PVar "prog")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "trmc"))
(DTypeSig true "progFnMemberW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "progFnMemberW" ((PVar "prog") (PVar "n")) (EApp (EApp (EVar "omHasKey") (EVar "n")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "fnNames")))
(DTypeSig true "progValMemberW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "progValMemberW" ((PVar "prog") (PVar "x")) (EApp (EApp (EVar "omHasKey") (EVar "x")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "valNames")))
(DTypeSig true "makeProg" (TyFun (TyCon "WasmEmit") (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyCon "Prog")))))
(DFunDef false "makeProg" ((PVar "emit") (PVar "plan") (PAs "cp" (PCon "CProgram" PWild PWild PWild (PVar "impls") PWild PWild))) (ERecordCreate "Prog" ((fa "index" (EApp (EApp (EVar "makeWasmProgramIndex") (EVar "plan")) (EVar "cp"))) (fa "typeNames" (EFieldAccess (EFieldAccess (EVar "plan") "constructorFacts") "typeOrder")) (fa "useClos" (EFieldAccess (EApp (EVar "physicalPlanW") (EVar "plan")) "useClos")) (fa "implGroups" (EApp (EApp (EVar "resolveImplGroupsW") (EVar "impls")) (EFieldAccess (EVar "plan") "implGroups"))) (fa "emit" (EVar "emit")) (fa "fn" (EApp (EVar "freshFnCtx") (ELit LUnit))))))
(DTypeSig false "makeWasmProgramIndex" (TyFun (TyCon "EmitPlan") (TyFun (TyCon "CProgram") (TyCon "WasmProgramIndex"))))
(DFunDef false "makeWasmProgramIndex" ((PVar "plan") (PAs "cp" (PCon "CProgram" (PVar "groups") PWild PWild (PVar "impls") PWild (PVar "facts")))) (EBlock (DoLet false false (PCon "CProgram" PWild (PVar "ctorArs") (PVar "ctorTypes") PWild (PVar "mctx") PWild) (EVar "cp")) (DoExpr (ERecordCreate "WasmProgramIndex" ((fa "fnNames" (EApp (EApp (EVar "omFromNames") (EApp (EVar "collectFnNames") (EVar "groups"))) (EVar "omEmpty"))) (fa "valNames" (EApp (EApp (EVar "omFromNames") (EApp (EVar "collectValNames") (EVar "groups"))) (EVar "omEmpty"))) (fa "arities" (EApp (EVar "programArities") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "CProgram") (EVar "groups")) (EVar "ctorArs")) (EVar "ctorTypes")) (EVar "impls")) (EVar "mctx")) (EVar "noDeclFacts")))) (fa "implBuckets" (EApp (EVar "groupImplsBySiteW") (EVar "impls"))) (fa "superCounts" (EApp (EApp (EVar "omFromPairs") (EFieldAccess (EVar "facts") "factSupers")) (EVar "omEmpty"))) (fa "methodTables" (EFieldAccess (EVar "plan") "methodTables")) (fa "trmc" (EFieldAccess (EVar "plan") "trmc")) (fa "fnValues" (EFieldAccess (EApp (EVar "physicalPlanW") (EVar "plan")) "fnValues")) (fa "ctor" (EFieldAccess (EVar "plan") "constructorFacts")) (fa "typeContext" (EApp (EApp (EVar "wasmTypeContext") (EFieldAccess (EFieldAccess (EVar "plan") "wasmInputs") "ctorFloatFields")) (EVar "cp"))))))))
(DTypeSig false "siteEntriesW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "CImplEntry"))))))
(DFunDef false "siteEntriesW" ((PVar "prog") (PVar "method") (PVar "tag")) (EBlock (DoLet false false (PVar "bucket") (EApp (EApp (EVar "implSiteKeyW") (EVar "method")) (EVar "tag"))) (DoExpr (EApp (EVar "orEmptyEntriesW") (EApp (EApp (EVar "omLookup") (EVar "bucket")) (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "implBuckets"))))))
(DTypeSig true "definedArityW" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "definedArityW" ((PVar "prog") (PVar "hd")) (EApp (EApp (EApp (EVar "definedArityOf") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "arities")) (EVar "omEmpty")) (EVar "hd")))
(DTypeSig true "fnParamCountW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "Int"))))
(DFunDef false "fnParamCountW" ((PVar "prog") (PVar "n")) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "n")) (EApp (EApp (EVar "optionOr") (EUnOp "-" (ELit (LInt 1)))) (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EApp (EApp (EVar "CVar") (EVar "n")) (EVar "AGlobal")))) (EUnOp "-" (ELit (LInt 1)))))
(DTypeSig true "canonFn" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "canonFn" ((PVar "prog") (PVar "n")) (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EVar "n")) (EVar "n") (EIf (EApp (EApp (EVar "progFnMemberW") (EVar "prog")) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n"))) (EApp (EApp (EVar "encodePair") (ELit (LString "core"))) (EVar "n")) (EVar "n"))))
(DTypeSig true "rawProgramW" (TyFun (TyCon "Prog") (TyCon "Bool")))
(DFunDef false "rawProgramW" ((PVar "prog")) (EApp (EVar "not") (EFieldAccess (EApp (EVar "emitDemandW") (EApp (EVar "progEmit") (EVar "prog"))) "useRef")))
(DTypeSig true "instanceFillsW" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "MethodSlot") (TyApp (TyCon "List") (TyCon "SlotCallee")))))))
(DFunDef false "instanceFillsW" ((PVar "prog") (PVar "key")) (EBlock (DoLet false false (PVar "tables") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "methodTables")) (DoLet false false (PVar "slots") (EApp (EApp (EVar "interfaceSlots") (EVar "tables")) (EApp (EVar "ifaceWordOfKey") (EVar "key")))) (DoExpr (EMatch (EApp (EApp (EVar "omLookup") (EVar "key")) (EFieldAccess (EVar "tables") "instances")) (arm (PCon "Some" (PVar "table")) () (EApp (EApp (EVar "zip") (EVar "slots")) (EFieldAccess (EVar "table") "fills"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (ETuple (EVar "slot") (EListLit)))) (EVar "slots")))))))
(DTypeSig true "methodValueArityW" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyCon "Int"))))
(DFunDef false "methodValueArityW" ((PVar "prog") (PAs "node" (PCon "CMethod" PWild (PCon "MethodEvidence" PWild (PVar "siteArity") PWild PWild PWild)))) (EMatch (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EVar "node")) (arm (PCon "Some" (PVar "n")) () (EApp (EApp (EVar "maxI") (ELit (LInt 0))) (EVar "n"))) (arm (PCon "None") () (EVar "siteArity"))))
(DFunDef false "methodValueArityW" (PWild PWild) (ELit (LInt 0)))
(DTypeSig true "stampedAppW" (TyFun (TyCon "Prog") (TyFun (TyCon "CExpr") (TyFun (TyApp (TyCon "List") (TyCon "CExpr")) (TyCon "CExpr")))))
(DFunDef false "stampedAppW" ((PVar "prog") (PVar "hd") (PVar "args")) (EBlock (DoLet false false (PVar "mode") (EApp (EApp (EVar "callModeFor") (EApp (EApp (EVar "definedArityW") (EVar "prog")) (EVar "hd"))) (EApp (EVar "listLen") (EVar "args")))) (DoExpr (EApp (EApp (EApp (EVar "CApp") (EVar "hd")) (EVar "args")) (EApp (EApp (EApp (EVar "CallSite") (EVar "mode")) (EApp (EVar "not") (EApp (EVar "isPartialMode") (EVar "mode")))) (EVar "noDeclLoc"))))))
(DTypeSig true "progImplGroups" (TyFun (TyCon "Prog") (TyApp (TyCon "List") (TyCon "ImplG"))))
(DFunDef false "progImplGroups" ((PVar "prog")) (EFieldAccess (EVar "prog") "implGroups"))
(DTypeSig true "implForWSite" (TyFun (TyCon "Prog") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "CImplEntry"))))))))
(DFunDef false "implForWSite" ((PVar "prog") (PVar "method") (PVar "iface") (PVar "tag") (PVar "siteArity")) (EApp (EApp (EApp (EVar "findByKeyArityW") (EVar "tag")) (EVar "siteArity")) (EApp (EApp (EVar "narrowByIface") (EVar "iface")) (EApp (EApp (EApp (EVar "siteEntriesW") (EVar "prog")) (EVar "method")) (EVar "tag")))))
(DTypeSig false "findByKeyArityW" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CImplEntry")) (TyApp (TyCon "Option") (TyCon "CImplEntry"))))))
(DFunDef false "findByKeyArityW" ((PVar "tag") (PVar "siteArity") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PVar "entry") (PVar "rest"))) (EIf (EBinOp "&&" (EApp (EApp (EVar "implEntryAnswersW") (EVar "tag")) (EVar "entry")) (EBinOp "==" (EApp (EVar "implEntryDeclaredArity") (EVar "entry")) (EVar "siteArity"))) (EApp (EVar "Some") (EVar "entry")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig true "varStamp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "varStamp" ((PVar "prog")) (EApp (EVar "StaticTypes.varStamp") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "typeContext")))
(DTypeSig true "returnStamp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "String") (TyCon "RuntimeType")))))
(DFunDef false "returnStamp" ((PVar "prog")) (EApp (EVar "StaticTypes.returnStamp") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "typeContext")))
(DTypeSig true "cexprStamp" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "RuntimeType")))))
(DFunDef false "cexprStamp" ((PVar "prog")) (EApp (EVar "StaticTypes.cexprStamp") (EFieldAccess (EApp (EVar "progIndex") (EVar "prog")) "typeContext")))
(DTypeSig true "cexprIsFloat" (TyFun (TyCon "Prog") (TyFun (TyCon "Env") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "cexprIsFloat" ((PVar "prog") (PVar "env") (PVar "e")) (EBinOp "==" (EApp (EApp (EApp (EVar "cexprStamp") (EVar "prog")) (EVar "env")) (EVar "e")) (EVar "RTFloat")))
(DTypeSig true "progWithOrBlocks" (TyFun (TyApp (TyCon "List") (TyCon "OrArm")) (TyFun (TyCon "Prog") (TyCon "Prog"))))
(DFunDef false "progWithOrBlocks" ((PVar "shared") (PVar "prog")) (EBlock (DoLet false false (PVar "blocks") (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EMethodRef "map") (ELam ((PVar "a")) (ETuple (EApp (EVar "intToString") (EFieldAccess (EVar "a") "oaIndex")) (EVar "a")))) (EVar "shared"))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "progWithFnCtx") (EVar "prog")) (ERecordUpdate (EApp (EVar "progFnCtx") (EVar "prog")) ((fa "orBlocks" (EVar "blocks"))))))))
(DTypeSig true "leafArm" (TyFun (TyCon "Prog") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Pat") (TyApp (TyCon "List") (TyCon "CGuard")) (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "OrArm"))))))))
(DFunDef false "leafArm" ((PVar "prog") (PVar "arms") (PVar "i")) (EMatch (EApp (EApp (EVar "get") (EVar "i")) (EVar "arms")) (arm (PCon "Some" (PCon "CArm" (PVar "pat") (PVar "guards") (PVar "body"))) () (EApp (EVar "Some") (ETuple (EVar "pat") (EVar "guards") (EVar "body") (EApp (EApp (EVar "orBlockOf") (EVar "prog")) (EVar "i"))))) (arm (PCon "Some" (PCon "CArmAlt" (PVar "pat") (PVar "guards") (PVar "owner"))) () (EMatch (EApp (EApp (EVar "get") (EVar "owner")) (EVar "arms")) (arm (PCon "Some" (PCon "CArm" PWild PWild (PVar "body"))) () (EApp (EVar "Some") (ETuple (EVar "pat") (EVar "guards") (EVar "body") (EApp (EApp (EVar "orBlockOf") (EVar "prog")) (EVar "owner"))))) (arm PWild () (EVar "None")))) (arm (PCon "None") () (EVar "None"))))
(DTypeSig false "orBlockOf" (TyFun (TyCon "Prog") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "OrArm")))))
(DFunDef false "orBlockOf" ((PVar "prog") (PVar "i")) (EApp (EApp (EVar "omLookup") (EApp (EVar "intToString") (EVar "i"))) (EFieldAccess (EApp (EVar "progFnCtx") (EVar "prog")) "orBlocks")))
(DTypeSig false "isFnBind" (TyFun (TyCon "CBind") (TyCon "Bool")))
(DFunDef false "isFnBind" ((PCon "CBind" (PLit (LString "main")) PWild PWild PWild)) (EVar "False"))
(DFunDef false "isFnBind" ((PVar "b")) (EApp (EVar "not") (EApp (EVar "isValBind") (EVar "b"))))
(DTypeSig true "userFnBinds" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "CBind"))))
(DFunDef false "userFnBinds" ((PVar "groups")) (EApp (EApp (EVar "filterList") (EVar "isFnBind")) (EVar "groups")))
(DTypeSig false "collectFnNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectFnNames" ((PVar "groups")) (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (EVar "isFnBind")) (EVar "groups"))))
(DTypeSig true "collectValNames" (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "collectValNames" ((PVar "groups")) (EApp (EApp (EMethodRef "map") (EVar "bindName")) (EApp (EApp (EVar "filterList") (EVar "isValBind")) (EVar "groups"))))
