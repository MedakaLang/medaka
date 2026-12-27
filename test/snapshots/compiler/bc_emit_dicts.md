# META
source_lines=303
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.*
import frontend.route.{
  instanceRoute, routeMemo, RouteMemo, routeAnswer, noteRoute, sharedRoutes
}
import backend.bc_frames.{FrameAccess(..), FrameRead, FramedNode}
import frontend.ast.{Route(..)}
import ir.core_ir.{MethodEvidence, receiverEvidence}
import map as M
import list.{take}

-- What a site's dictionaries are built from: the frame reads of its givens, the
-- dictionaries it holds more than once, and the slot of each of those it has built.
data Witnesses = Witnesses {
  reads : M.Map String FrameRead,
  emitRead : FrameRead -> Result EmitFault Unit,
  shared : RouteMemo Unit,
  slots : RouteMemo Int,
}

-- The witnesses of the site that builds [routes].
witnesses : (FrameRead -> Result EmitFault Unit) ->
  List FrameRead ->
  List Route ->
  Witnesses
witnesses read reads routes =
  Witnesses
    (fold
      (table entry => M.insert (entry : FrameRead).name entry table)
      empty
      reads)
    read
    (sharedRoutes routes)
    (routeMemo ())

given : FunctionEmit -> Witnesses -> String -> Result EmitFault Unit
given output inputs name = match M.get name inputs.reads
  Some read => inputs.emitRead read
  None => failure output ("dictionary has no framed read: " ++ name)

project : FunctionEmit -> List Int -> Result EmitFault Unit
project _ [] = Ok ()
project output (index :: rest) =
  if index < 0 || index > 4294967295 then
    failure output "invalid dictionary projection index"
  else
    instruction output 16 [index]
    project output rest

receiverPath : EmitState -> FunctionEmit -> Route -> List Int -> List Int
receiverPath state output route path = match (route, path)
  (RDict name | RDictFwd name, index :: rest) =>
    match M.get output.unit.owner !state.receivers
      Some (receiver, supers, slots) if name == receiver && index >= supers =>
        index + slots :: rest
      _ => path
  _ => path

emitRoute : EmitState ->
  FunctionEmit ->
  Witnesses ->
  Route ->
  Result EmitFault Unit
emitRoute state output inputs route = match routeAnswer inputs.slots route
  Some slot => Ok (instruction output 1 [slot])
  None => do
    buildRoute state output inputs route
    Ok (keepShared output inputs route)

-- Keep the dictionary on the stack for [route]'s later occurrences, if any.
keepShared : FunctionEmit -> Witnesses -> Route -> Unit
keepShared output inputs route =
  if isSome (routeAnswer inputs.shared route) then
    let slot = freshSlot output
    instruction output 2 [slot]
    instruction output 1 [slot]
    noteRoute inputs.slots route slot

buildRoute : EmitState ->
  FunctionEmit ->
  Witnesses ->
  Route ->
  Result EmitFault Unit
buildRoute state output inputs route = go route
  where
    go RNone = Ok (instruction output 98 [])
    go (RScalar _) =
      failure output "scalar representation is not a dictionary witness"
    go (RDict name | RDictFwd name) = given output inputs name
    go (RProj parent path) = do
      emitRoute state output inputs parent
      project output (receiverPath state output parent path)
    go (RKey _ key requirements supers) = match M.get key !state.dictionaries
      None => failure output ("dictionary template is missing: " ++ key)
      Some layout =>
        if length requirements /= layout.requirements
          || length supers /= layout.supers then
          failure
            output
            "dictionary route disagrees with template witness counts"
        else do
          emitRoutes state output inputs supers
          emitRoutes state output inputs requirements
          Ok
            (instruction output 97 [
              layout.templateRef,
              layout.supers + layout.requirements,
            ])

emitRoutes : EmitState ->
  FunctionEmit ->
  Witnesses ->
  List Route ->
  Result EmitFault Unit
emitRoutes state output inputs = go
  where
    go [] = Ok ()
    go (route :: rest) = do
      emitRoute state output inputs route
      go rest

-- How a call leaves once its operands are pushed.  `dynamic count` applies the
-- callee value lying under [count] operands.  `exact reference count`, where a
-- call site offers it, calls the function [reference] names with exactly its
-- [count] parameters and no callee value; the loader refuses an exact call whose
-- count is not the function's.
public export data Apply = Apply {
  dynamic : Int -> Unit,
  exact : Option (Int -> Int -> Unit),
}

-- A call's written arguments. `push beneath` emits them in order onto the
-- [beneath] operands the call has pushed already: dictionaries come before them,
-- and building one neither stops the program nor is seen by an argument.
public export data Operands = Operands {
  count : Int,
  push : Int -> Result EmitFault Unit,
}

export
noOperands : Operands
noOperands = Operands { count = 0, push = _ => Ok () }

-- The reference an exact call of [callee] under [count] operands names: a
-- top-level function of exactly that many parameters, dictionaries included.
exactTarget : EmitState -> FrameRead -> Int -> Option Int
exactTarget state callee count = match callee.access
  GlobalName name if not (M.has name !state.runtimeConstants)
    && not (M.has name !state.globalValues) => match M.get name !state.globals
    Some (reference, parameters) if parameters == count && count > 0 =>
      Some reference
    _ => None
  _ => None

export
emitConstrained : (FrameRead -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  List Route ->
  Operands ->
  Apply ->
  Result EmitFault Unit
emitConstrained read state output node routes arguments apply = match node.reads
  [] => failure output "constrained function has no framed callee"
  callee :: rest =>
    let dictionaries = length routes
    let count = dictionaries + arguments.count
    match (apply.exact, exactTarget state callee count)
      (Some call, Some reference) => do
        emitRoutes state output (witnesses read rest routes) routes
        arguments.push dictionaries
        Ok (call reference count)
      _ => do
        read callee
        emitRoutes state output (witnesses read rest routes) routes
        arguments.push (1 + dictionaries)
        Ok (apply.dynamic count)

export
emitMethod : (FrameRead -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  String ->
  MethodEvidence ->
  Operands ->
  Apply ->
  Result EmitFault Unit
emitMethod read state output node name evidence arguments apply =
  match evidence.meDispatch
    RKey _ key _ _ => match M.get (key, name) !state.staticMethods
      Some target =>
        emitStaticMethod read state output node target evidence arguments apply
      None =>
        emitDictionaryMethod
          read
          state
          output
          node
          name
          evidence
          arguments
          apply
    _ =>
      emitDictionaryMethod read state output node name evidence arguments apply

emitStaticMethod : (FrameRead -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  StaticMethod ->
  MethodEvidence ->
  Operands ->
  Apply ->
  Result EmitFault Unit
emitStaticMethod read state output node target evidence arguments apply =
  if target.iface /= evidence.meIface
    || target.arity /= evidence.meArity
    || target.contexts /= length evidence.meContext
    || target.requirements > length evidence.mePrereqs then
    failure output "static method evidence disagrees with implementation"
  else do
    let routes =
      evidence.meContext ++ take target.requirements evidence.mePrereqs
    let inputs = witnesses read node.reads routes
    let dictionaries = length routes
    let count = dictionaries + arguments.count
    match apply.exact
      Some call if count == target.parameters && count > 0 => do
        emitRoutes state output inputs routes
        arguments.push dictionaries
        Ok (call target.target count)
      _ => do
        let _ = instruction output 7 [target.target, 0]
        emitRoutes state output inputs routes
        arguments.push (1 + dictionaries)
        Ok (apply.dynamic count)

-- A call the lowering resolved statically carries no super witnesses in its
-- dispatch route. When the instance is imported, the call
-- reads its slot from a dictionary built here, whose super fields no slot of a
-- statically selected method reads: they are null.
withOmittedSupers : EmitState -> Route -> Route
withOmittedSupers state (RKey _ key requirements []) =
  match M.get key !state.dictionaries
    Some layout if layout.imported =>
      instanceRoute key requirements (map (_ => RNone) [0..layout.supers])
    _ => instanceRoute key requirements []
withOmittedSupers _ route = route

emitDictionaryMethod : (FrameRead -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  String ->
  MethodEvidence ->
  Operands ->
  Apply ->
  Result EmitFault Unit
emitDictionaryMethod read state output node name evidence arguments apply =
  match evidence.meDispatch
    RNone | RScalar _ =>
      failure
        output
        "method receiver dispatch is not supported yet: core_validate rejects a scalar route (routeShapeFaults) and an interface-bearing RNone (methodNoRouteFault) before emission"
    _ => match M.get (evidence.meIface, name) !state.methods
      None => failure output "method has no canonical dictionary slot"
      Some layout =>
        if length evidence.meContext /= layout.contexts then
          failure output "method context count disagrees with its slot"
        else do
          let receiver = withOmittedSupers state (receiverEvidence evidence)
          let inputs =
            witnesses read node.reads (receiver :: evidence.meContext)
          emitReceiver state output inputs receiver layout.field
          emitRoutes state output inputs evidence.meContext
          arguments.push (2 + layout.contexts)
          Ok (apply.dynamic (1 + layout.contexts + arguments.count))

-- The method at [field] of the dictionary [receiver], and the dictionary over
-- it. One read costs what a load of a kept dictionary costs, so a receiver that
-- is one read is read twice and takes no slot.
emitReceiver : EmitState ->
  FunctionEmit ->
  Witnesses ->
  Route ->
  Int ->
  Result EmitFault Unit
emitReceiver state output inputs receiver field = do
  emitRoute state output inputs receiver
  if isOneRead receiver then
    instruction output 99 [field]
    emitRoute state output inputs receiver
  else
    let slot = freshSlot output
    instruction output 2 [slot]
    instruction output 1 [slot]
    instruction output 99 [field]
    Ok (instruction output 1 [slot])

isOneRead : Route -> Bool
isOneRead (RDict _ | RDictFwd _ | RKey _ _ [] []) = True
isOneRead _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "routeMemo" false) (mem "RouteMemo" false) (mem "routeAnswer" false) (mem "noteRoute" false) (mem "sharedRoutes" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FrameAccess" true) (mem "FrameRead" false) (mem "FramedNode" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "MethodEvidence" false) (mem "receiverEvidence" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DData Private "Witnesses" () ((variant "Witnesses" (ConNamed (field "reads" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "FrameRead"))) (field "emitRead" (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (field "shared" (TyApp (TyCon "RouteMemo") (TyCon "Unit"))) (field "slots" (TyApp (TyCon "RouteMemo") (TyCon "Int")))))) ())
(DTypeSig false "witnesses" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "FrameRead")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Witnesses")))))
(DFunDef false "witnesses" ((PVar "read") (PVar "reads") (PVar "routes")) (EApp (EApp (EApp (EApp (EVar "Witnesses") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PVar "entry")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FrameRead")) "name")) (EVar "entry")) (EVar "table")))) (EVar "empty")) (EVar "reads"))) (EVar "read")) (EApp (EVar "sharedRoutes") (EVar "routes"))) (EApp (EVar "routeMemo") (ELit LUnit))))
(DTypeSig false "given" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "given" ((PVar "output") (PVar "inputs") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "inputs") "reads")) (arm (PCon "Some" (PVar "read")) () (EApp (EFieldAccess (EVar "inputs") "emitRead") (EVar "read"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "dictionary has no framed read: ")) (EVar "name"))))))
(DTypeSig false "project" (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "project" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "project" ((PVar "output") (PCons (PVar "index") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "index") (ELit (LInt 0))) (EBinOp ">" (EVar "index") (ELit (LInt 4294967295)))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "invalid dictionary projection index"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 16))) (EListLit (EVar "index")))) (DoExpr (EApp (EApp (EVar "project") (EVar "output")) (EVar "rest"))))))
(DTypeSig false "receiverPath" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "receiverPath" ((PVar "state") (PVar "output") (PVar "route") (PVar "path")) (EMatch (ETuple (EVar "route") (EVar "path")) (arm (PTuple (POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name"))) (PCons (PVar "index") (PVar "rest"))) () (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EFieldAccess (EVar "output") "unit") "owner")) (EUnOp "!" (EFieldAccess (EVar "state") "receivers"))) (arm (PCon "Some" (PTuple (PVar "receiver") (PVar "supers") (PVar "slots"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "name") (EVar "receiver")) (EBinOp ">=" (EVar "index") (EVar "supers"))))) (EBinOp "::" (EBinOp "+" (EVar "index") (EVar "slots")) (EVar "rest"))) (arm PWild () (EVar "path")))) (arm PWild () (EVar "path"))))
(DTypeSig false "emitRoute" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitRoute" ((PVar "state") (PVar "output") (PVar "inputs") (PVar "route")) (EMatch (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "inputs") "slots")) (EVar "route")) (arm (PCon "Some" (PVar "slot")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "buildRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "route"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "keepShared") (EVar "output")) (EVar "inputs")) (EVar "route"))))))))
(DTypeSig false "keepShared" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyCon "Unit")))))
(DFunDef false "keepShared" ((PVar "output") (PVar "inputs") (PVar "route")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "inputs") "shared")) (EVar "route"))) (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EFieldAccess (EVar "inputs") "slots")) (EVar "route")) (EVar "slot")))) (ELit LUnit)))
(DTypeSig false "buildRoute" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "buildRoute" ((PVar "state") (PVar "output") (PVar "inputs") (PVar "route")) (ELetGroup ((lgb "go" (clause ((PCon "RNone")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 98))) (EListLit)))) (clause ((PCon "RScalar" PWild)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "scalar representation is not a dictionary witness")))) (clause ((POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name")))) (EApp (EApp (EApp (EVar "given") (EVar "output")) (EVar "inputs")) (EVar "name"))) (clause ((PCon "RProj" (PVar "parent") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "parent"))) (ELam (PWild) (EApp (EApp (EVar "project") (EVar "output")) (EApp (EApp (EApp (EApp (EVar "receiverPath") (EVar "state")) (EVar "output")) (EVar "parent")) (EVar "path")))))) (clause ((PCon "RKey" PWild (PVar "key") (PVar "requirements") (PVar "supers"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "dictionary template is missing: ")) (EVar "key")))) (arm (PCon "Some" (PVar "layout")) () (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "length") (EVar "requirements")) (EFieldAccess (EVar "layout") "requirements")) (EBinOp "/=" (EApp (EVar "length") (EVar "supers")) (EFieldAccess (EVar "layout") "supers"))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "dictionary route disagrees with template witness counts"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "requirements"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 97))) (EListLit (EFieldAccess (EVar "layout") "templateRef") (EBinOp "+" (EFieldAccess (EVar "layout") "supers") (EFieldAccess (EVar "layout") "requirements"))))))))))))))) (EApp (EVar "go") (EVar "route"))))
(DTypeSig false "emitRoutes" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitRoutes" ((PVar "state") (PVar "output") (PVar "inputs")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "route") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "route"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DData Public "Apply" () ((variant "Apply" (ConNamed (field "dynamic" (TyFun (TyCon "Int") (TyCon "Unit"))) (field "exact" (TyApp (TyCon "Option") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))) ())
(DData Public "Operands" () ((variant "Operands" (ConNamed (field "count" (TyCon "Int")) (field "push" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))) ())
(DTypeSig true "noOperands" (TyCon "Operands"))
(DFunDef false "noOperands" () (ERecordCreate "Operands" ((fa "count" (ELit (LInt 0))) (fa "push" (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "exactTarget" (TyFun (TyCon "EmitState") (TyFun (TyCon "FrameRead") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "exactTarget" ((PVar "state") (PVar "callee") (PVar "count")) (EMatch (EFieldAccess (EVar "callee") "access") (arm (PCon "GlobalName" (PVar "name")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants")))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))))) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (arm (PCon "Some" (PTuple (PVar "reference") (PVar "parameters"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "parameters") (EVar "count")) (EBinOp ">" (EVar "count") (ELit (LInt 0)))))) (EApp (EVar "Some") (EVar "reference"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig true "emitConstrained" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "Operands") (TyFun (TyCon "Apply") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitConstrained" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "routes") (PVar "arguments") (PVar "apply")) (EMatch (EFieldAccess (EVar "node") "reads") (arm (PList) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "constrained function has no framed callee")))) (arm (PCons (PVar "callee") (PVar "rest")) () (EBlock (DoLet false false (PVar "dictionaries") (EApp (EVar "length") (EVar "routes"))) (DoLet false false (PVar "count") (EBinOp "+" (EVar "dictionaries") (EFieldAccess (EVar "arguments") "count"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "apply") "exact") (EApp (EApp (EApp (EVar "exactTarget") (EVar "state")) (EVar "callee")) (EVar "count"))) (arm (PTuple (PCon "Some" (PVar "call")) (PCon "Some" (PVar "reference"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EApp (EApp (EApp (EVar "witnesses") (EVar "read")) (EVar "rest")) (EVar "routes"))) (EVar "routes"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EVar "dictionaries"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "call") (EVar "reference")) (EVar "count")))))))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "read") (EVar "callee"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EApp (EApp (EApp (EVar "witnesses") (EVar "read")) (EVar "rest")) (EVar "routes"))) (EVar "routes"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EBinOp "+" (ELit (LInt 1)) (EVar "dictionaries")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EFieldAccess (EVar "apply") "dynamic") (EVar "count"))))))))))))))))
(DTypeSig true "emitMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyCon "Operands") (TyFun (TyCon "Apply") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "evidence") (PVar "arguments") (PVar "apply")) (EMatch (EFieldAccess (EVar "evidence") "meDispatch") (arm (PCon "RKey" PWild (PVar "key") PWild PWild) () (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "key") (EVar "name"))) (EUnOp "!" (EFieldAccess (EVar "state") "staticMethods"))) (arm (PCon "Some" (PVar "target")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitStaticMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "target")) (EVar "evidence")) (EVar "arguments")) (EVar "apply"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictionaryMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "arguments")) (EVar "apply"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictionaryMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "arguments")) (EVar "apply")))))
(DTypeSig false "emitStaticMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "StaticMethod") (TyFun (TyCon "MethodEvidence") (TyFun (TyCon "Operands") (TyFun (TyCon "Apply") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitStaticMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "target") (PVar "evidence") (PVar "arguments") (PVar "apply")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "target") "iface") (EFieldAccess (EVar "evidence") "meIface")) (EBinOp "/=" (EFieldAccess (EVar "target") "arity") (EFieldAccess (EVar "evidence") "meArity"))) (EBinOp "/=" (EFieldAccess (EVar "target") "contexts") (EApp (EVar "length") (EFieldAccess (EVar "evidence") "meContext")))) (EBinOp ">" (EFieldAccess (EVar "target") "requirements") (EApp (EVar "length") (EFieldAccess (EVar "evidence") "mePrereqs")))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "static method evidence disagrees with implementation"))) (ELet false (PVar "routes") (EBinOp "++" (EFieldAccess (EVar "evidence") "meContext") (EApp (EApp (EVar "take") (EFieldAccess (EVar "target") "requirements")) (EFieldAccess (EVar "evidence") "mePrereqs"))) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "witnesses") (EVar "read")) (EFieldAccess (EVar "node") "reads")) (EVar "routes")) (ELet false (PVar "dictionaries") (EApp (EVar "length") (EVar "routes")) (ELet false (PVar "count") (EBinOp "+" (EVar "dictionaries") (EFieldAccess (EVar "arguments") "count")) (EMatch (EFieldAccess (EVar "apply") "exact") (arm (PCon "Some" (PVar "call")) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "count") (EFieldAccess (EVar "target") "parameters")) (EBinOp ">" (EVar "count") (ELit (LInt 0)))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "routes"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EVar "dictionaries"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "call") (EFieldAccess (EVar "target") "target")) (EVar "count")))))))) (arm PWild () (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EFieldAccess (EVar "target") "target") (ELit (LInt 0)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "routes"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EBinOp "+" (ELit (LInt 1)) (EVar "dictionaries")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EFieldAccess (EVar "apply") "dynamic") (EVar "count"))))))))))))))))
(DTypeSig false "withOmittedSupers" (TyFun (TyCon "EmitState") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "withOmittedSupers" ((PVar "state") (PCon "RKey" PWild (PVar "key") (PVar "requirements") (PList))) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))) (arm (PCon "Some" (PVar "layout")) ((GBool (EFieldAccess (EVar "layout") "imported"))) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "requirements")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "RNone"))) (ERangeList (ELit (LInt 0)) (EFieldAccess (EVar "layout") "supers") false)))) (arm PWild () (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "requirements")) (EListLit)))))
(DFunDef false "withOmittedSupers" (PWild (PVar "route")) (EVar "route"))
(DTypeSig false "emitDictionaryMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyCon "Operands") (TyFun (TyCon "Apply") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitDictionaryMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "evidence") (PVar "arguments") (PVar "apply")) (EMatch (EFieldAccess (EVar "evidence") "meDispatch") (arm (POr (PCon "RNone") (PCon "RScalar" PWild)) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method receiver dispatch is not supported yet: core_validate rejects a scalar route (routeShapeFaults) and an interface-bearing RNone (methodNoRouteFault) before emission")))) (arm PWild () (EMatch (EApp (EApp (EVar "M.get") (ETuple (EFieldAccess (EVar "evidence") "meIface") (EVar "name"))) (EUnOp "!" (EFieldAccess (EVar "state") "methods"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method has no canonical dictionary slot")))) (arm (PCon "Some" (PVar "layout")) () (EIf (EBinOp "/=" (EApp (EVar "length") (EFieldAccess (EVar "evidence") "meContext")) (EFieldAccess (EVar "layout") "contexts")) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method context count disagrees with its slot"))) (ELet false (PVar "receiver") (EApp (EApp (EVar "withOmittedSupers") (EVar "state")) (EApp (EVar "receiverEvidence") (EVar "evidence"))) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "witnesses") (EVar "read")) (EFieldAccess (EVar "node") "reads")) (EBinOp "::" (EVar "receiver") (EFieldAccess (EVar "evidence") "meContext"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitReceiver") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "receiver")) (EFieldAccess (EVar "layout") "field"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EFieldAccess (EVar "evidence") "meContext"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EBinOp "+" (ELit (LInt 2)) (EFieldAccess (EVar "layout") "contexts")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EFieldAccess (EVar "apply") "dynamic") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "layout") "contexts")) (EFieldAccess (EVar "arguments") "count"))))))))))))))))))
(DTypeSig false "emitReceiver" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitReceiver" ((PVar "state") (PVar "output") (PVar "inputs") (PVar "receiver") (PVar "field")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "receiver"))) (ELam (PWild) (EIf (EApp (EVar "isOneRead") (EVar "receiver")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 99))) (EListLit (EVar "field")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "receiver")))) (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 99))) (EListLit (EVar "field")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))))))))
(DTypeSig false "isOneRead" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isOneRead" ((POr (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RKey" PWild PWild (PList) (PList)))) (EVar "True"))
(DFunDef false "isOneRead" (PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("frontend" "route") ((mem "instanceRoute" false) (mem "routeMemo" false) (mem "RouteMemo" false) (mem "routeAnswer" false) (mem "noteRoute" false) (mem "sharedRoutes" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FrameAccess" true) (mem "FrameRead" false) (mem "FramedNode" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "MethodEvidence" false) (mem "receiverEvidence" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DData Private "Witnesses" () ((variant "Witnesses" (ConNamed (field "reads" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "FrameRead"))) (field "emitRead" (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (field "shared" (TyApp (TyCon "RouteMemo") (TyCon "Unit"))) (field "slots" (TyApp (TyCon "RouteMemo") (TyCon "Int")))))) ())
(DTypeSig false "witnesses" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "FrameRead")) (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyCon "Witnesses")))))
(DFunDef false "witnesses" ((PVar "read") (PVar "reads") (PVar "routes")) (EApp (EApp (EApp (EApp (EVar "Witnesses") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PVar "entry")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FrameRead")) "name")) (EVar "entry")) (EVar "table")))) (EMethodRef "empty")) (EVar "reads"))) (EVar "read")) (EApp (EVar "sharedRoutes") (EVar "routes"))) (EApp (EVar "routeMemo") (ELit LUnit))))
(DTypeSig false "given" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "given" ((PVar "output") (PVar "inputs") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "inputs") "reads")) (arm (PCon "Some" (PVar "read")) () (EApp (EFieldAccess (EVar "inputs") "emitRead") (EVar "read"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "dictionary has no framed read: ")) (EVar "name"))))))
(DTypeSig false "project" (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "project" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "project" ((PVar "output") (PCons (PVar "index") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "<" (EMethodRef "index") (ELit (LInt 0))) (EBinOp ">" (EMethodRef "index") (ELit (LInt 4294967295)))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "invalid dictionary projection index"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 16))) (EListLit (EMethodRef "index")))) (DoExpr (EApp (EApp (EVar "project") (EVar "output")) (EVar "rest"))))))
(DTypeSig false "receiverPath" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "receiverPath" ((PVar "state") (PVar "output") (PVar "route") (PVar "path")) (EMatch (ETuple (EVar "route") (EVar "path")) (arm (PTuple (POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name"))) (PCons (PVar "index") (PVar "rest"))) () (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EFieldAccess (EVar "output") "unit") "owner")) (EUnOp "!" (EFieldAccess (EVar "state") "receivers"))) (arm (PCon "Some" (PTuple (PVar "receiver") (PVar "supers") (PVar "slots"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "name") (EVar "receiver")) (EBinOp ">=" (EMethodRef "index") (EVar "supers"))))) (EBinOp "::" (EBinOp "+" (EMethodRef "index") (EVar "slots")) (EVar "rest"))) (arm PWild () (EVar "path")))) (arm PWild () (EVar "path"))))
(DTypeSig false "emitRoute" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitRoute" ((PVar "state") (PVar "output") (PVar "inputs") (PVar "route")) (EMatch (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "inputs") "slots")) (EVar "route")) (arm (PCon "Some" (PVar "slot")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))) (arm (PCon "None") () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "buildRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "route"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "keepShared") (EVar "output")) (EVar "inputs")) (EVar "route"))))))))
(DTypeSig false "keepShared" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyCon "Unit")))))
(DFunDef false "keepShared" ((PVar "output") (PVar "inputs") (PVar "route")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "routeAnswer") (EFieldAccess (EVar "inputs") "shared")) (EVar "route"))) (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "noteRoute") (EFieldAccess (EVar "inputs") "slots")) (EVar "route")) (EVar "slot")))) (ELit LUnit)))
(DTypeSig false "buildRoute" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "buildRoute" ((PVar "state") (PVar "output") (PVar "inputs") (PVar "route")) (ELetGroup ((lgb "go" (clause ((PCon "RNone")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 98))) (EListLit)))) (clause ((PCon "RScalar" PWild)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "scalar representation is not a dictionary witness")))) (clause ((POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name")))) (EApp (EApp (EApp (EVar "given") (EVar "output")) (EVar "inputs")) (EVar "name"))) (clause ((PCon "RProj" (PVar "parent") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "parent"))) (ELam (PWild) (EApp (EApp (EVar "project") (EVar "output")) (EApp (EApp (EApp (EApp (EVar "receiverPath") (EVar "state")) (EVar "output")) (EVar "parent")) (EVar "path")))))) (clause ((PCon "RKey" PWild (PVar "key") (PVar "requirements") (PVar "supers"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "dictionary template is missing: ")) (EVar "key")))) (arm (PCon "Some" (PVar "layout")) () (EIf (EBinOp "||" (EBinOp "/=" (EApp (EMethodRef "length") (EVar "requirements")) (EFieldAccess (EVar "layout") "requirements")) (EBinOp "/=" (EApp (EMethodRef "length") (EVar "supers")) (EFieldAccess (EVar "layout") "supers"))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "dictionary route disagrees with template witness counts"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "requirements"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 97))) (EListLit (EFieldAccess (EVar "layout") "templateRef") (EBinOp "+" (EFieldAccess (EVar "layout") "supers") (EFieldAccess (EVar "layout") "requirements"))))))))))))))) (EApp (EVar "go") (EVar "route"))))
(DTypeSig false "emitRoutes" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitRoutes" ((PVar "state") (PVar "output") (PVar "inputs")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "route") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "route"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DData Public "Apply" () ((variant "Apply" (ConNamed (field "dynamic" (TyFun (TyCon "Int") (TyCon "Unit"))) (field "exact" (TyApp (TyCon "Option") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))) ())
(DData Public "Operands" () ((variant "Operands" (ConNamed (field "count" (TyCon "Int")) (field "push" (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))) ())
(DTypeSig true "noOperands" (TyCon "Operands"))
(DFunDef false "noOperands" () (ERecordCreate "Operands" ((fa "count" (ELit (LInt 0))) (fa "push" (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))
(DTypeSig false "exactTarget" (TyFun (TyCon "EmitState") (TyFun (TyCon "FrameRead") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "exactTarget" ((PVar "state") (PVar "callee") (PVar "count")) (EMatch (EFieldAccess (EVar "callee") "access") (arm (PCon "GlobalName" (PVar "name")) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants")))) (EApp (EVar "not") (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))))) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (arm (PCon "Some" (PTuple (PVar "reference") (PVar "parameters"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "parameters") (EDictApp "count")) (EBinOp ">" (EDictApp "count") (ELit (LInt 0)))))) (EApp (EVar "Some") (EVar "reference"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None"))))
(DTypeSig true "emitConstrained" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyCon "Operands") (TyFun (TyCon "Apply") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitConstrained" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "routes") (PVar "arguments") (PVar "apply")) (EMatch (EFieldAccess (EVar "node") "reads") (arm (PList) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "constrained function has no framed callee")))) (arm (PCons (PVar "callee") (PVar "rest")) () (EBlock (DoLet false false (PVar "dictionaries") (EApp (EMethodRef "length") (EVar "routes"))) (DoLet false false (PVar "count") (EBinOp "+" (EVar "dictionaries") (EFieldAccess (EVar "arguments") "count"))) (DoExpr (EMatch (ETuple (EFieldAccess (EVar "apply") "exact") (EApp (EApp (EApp (EVar "exactTarget") (EVar "state")) (EVar "callee")) (EDictApp "count"))) (arm (PTuple (PCon "Some" (PVar "call")) (PCon "Some" (PVar "reference"))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EApp (EApp (EApp (EVar "witnesses") (EVar "read")) (EVar "rest")) (EVar "routes"))) (EVar "routes"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EVar "dictionaries"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "call") (EVar "reference")) (EDictApp "count")))))))) (arm PWild () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "read") (EVar "callee"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EApp (EApp (EApp (EVar "witnesses") (EVar "read")) (EVar "rest")) (EVar "routes"))) (EVar "routes"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EBinOp "+" (ELit (LInt 1)) (EVar "dictionaries")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EFieldAccess (EVar "apply") "dynamic") (EDictApp "count"))))))))))))))))
(DTypeSig true "emitMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyCon "Operands") (TyFun (TyCon "Apply") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "evidence") (PVar "arguments") (PVar "apply")) (EMatch (EFieldAccess (EVar "evidence") "meDispatch") (arm (PCon "RKey" PWild (PVar "key") PWild PWild) () (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "key") (EVar "name"))) (EUnOp "!" (EFieldAccess (EVar "state") "staticMethods"))) (arm (PCon "Some" (PVar "target")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitStaticMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "target")) (EVar "evidence")) (EVar "arguments")) (EVar "apply"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictionaryMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "arguments")) (EVar "apply"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictionaryMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "arguments")) (EVar "apply")))))
(DTypeSig false "emitStaticMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "StaticMethod") (TyFun (TyCon "MethodEvidence") (TyFun (TyCon "Operands") (TyFun (TyCon "Apply") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitStaticMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "target") (PVar "evidence") (PVar "arguments") (PVar "apply")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "target") "iface") (EFieldAccess (EVar "evidence") "meIface")) (EBinOp "/=" (EFieldAccess (EVar "target") "arity") (EFieldAccess (EVar "evidence") "meArity"))) (EBinOp "/=" (EFieldAccess (EVar "target") "contexts") (EApp (EMethodRef "length") (EFieldAccess (EVar "evidence") "meContext")))) (EBinOp ">" (EFieldAccess (EVar "target") "requirements") (EApp (EMethodRef "length") (EFieldAccess (EVar "evidence") "mePrereqs")))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "static method evidence disagrees with implementation"))) (ELet false (PVar "routes") (EBinOp "++" (EFieldAccess (EVar "evidence") "meContext") (EApp (EApp (EVar "take") (EFieldAccess (EVar "target") "requirements")) (EFieldAccess (EVar "evidence") "mePrereqs"))) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "witnesses") (EVar "read")) (EFieldAccess (EVar "node") "reads")) (EVar "routes")) (ELet false (PVar "dictionaries") (EApp (EMethodRef "length") (EVar "routes")) (ELet false (PVar "count") (EBinOp "+" (EVar "dictionaries") (EFieldAccess (EVar "arguments") "count")) (EMatch (EFieldAccess (EVar "apply") "exact") (arm (PCon "Some" (PVar "call")) ((GBool (EBinOp "&&" (EBinOp "==" (EDictApp "count") (EFieldAccess (EVar "target") "parameters")) (EBinOp ">" (EDictApp "count") (ELit (LInt 0)))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "routes"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EVar "dictionaries"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "call") (EFieldAccess (EVar "target") "target")) (EDictApp "count")))))))) (arm PWild () (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EFieldAccess (EVar "target") "target") (ELit (LInt 0)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "routes"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EBinOp "+" (ELit (LInt 1)) (EVar "dictionaries")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EFieldAccess (EVar "apply") "dynamic") (EDictApp "count"))))))))))))))))
(DTypeSig false "withOmittedSupers" (TyFun (TyCon "EmitState") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "withOmittedSupers" ((PVar "state") (PCon "RKey" PWild (PVar "key") (PVar "requirements") (PList))) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))) (arm (PCon "Some" (PVar "layout")) ((GBool (EFieldAccess (EVar "layout") "imported"))) (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "requirements")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "RNone"))) (ERangeList (ELit (LInt 0)) (EFieldAccess (EVar "layout") "supers") false)))) (arm PWild () (EApp (EApp (EApp (EVar "instanceRoute") (EVar "key")) (EVar "requirements")) (EListLit)))))
(DFunDef false "withOmittedSupers" (PWild (PVar "route")) (EVar "route"))
(DTypeSig false "emitDictionaryMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyCon "Operands") (TyFun (TyCon "Apply") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitDictionaryMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "evidence") (PVar "arguments") (PVar "apply")) (EMatch (EFieldAccess (EVar "evidence") "meDispatch") (arm (POr (PCon "RNone") (PCon "RScalar" PWild)) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method receiver dispatch is not supported yet: core_validate rejects a scalar route (routeShapeFaults) and an interface-bearing RNone (methodNoRouteFault) before emission")))) (arm PWild () (EMatch (EApp (EApp (EVar "M.get") (ETuple (EFieldAccess (EVar "evidence") "meIface") (EVar "name"))) (EUnOp "!" (EFieldAccess (EVar "state") "methods"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method has no canonical dictionary slot")))) (arm (PCon "Some" (PVar "layout")) () (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EFieldAccess (EVar "evidence") "meContext")) (EFieldAccess (EVar "layout") "contexts")) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method context count disagrees with its slot"))) (ELet false (PVar "receiver") (EApp (EApp (EVar "withOmittedSupers") (EVar "state")) (EApp (EVar "receiverEvidence") (EVar "evidence"))) (ELet false (PVar "inputs") (EApp (EApp (EApp (EVar "witnesses") (EVar "read")) (EFieldAccess (EVar "node") "reads")) (EBinOp "::" (EVar "receiver") (EFieldAccess (EVar "evidence") "meContext"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitReceiver") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "receiver")) (EFieldAccess (EVar "layout") "field"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EFieldAccess (EVar "evidence") "meContext"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EFieldAccess (EVar "arguments") "push") (EBinOp "+" (ELit (LInt 2)) (EFieldAccess (EVar "layout") "contexts")))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EFieldAccess (EVar "apply") "dynamic") (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "layout") "contexts")) (EFieldAccess (EVar "arguments") "count"))))))))))))))))))
(DTypeSig false "emitReceiver" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitReceiver" ((PVar "state") (PVar "output") (PVar "inputs") (PVar "receiver") (PVar "field")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "receiver"))) (ELam (PWild) (EIf (EApp (EVar "isOneRead") (EVar "receiver")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 99))) (EListLit (EVar "field")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "receiver")))) (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 99))) (EListLit (EVar "field")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))))))))
(DTypeSig false "isOneRead" (TyFun (TyCon "Route") (TyCon "Bool")))
(DFunDef false "isOneRead" ((POr (PCon "RDict" PWild) (PCon "RDictFwd" PWild) (PCon "RKey" PWild PWild (PList) (PList)))) (EVar "True"))
(DFunDef false "isOneRead" (PWild) (EVar "False"))
