# META
source_lines=207
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.*
import backend.bc_frames.{FrameRead, FramedNode}
import frontend.ast.{Route(..)}
import ir.core_ir.{MethodEvidence, receiverEvidence}
import map as M
import list.{take}

data Witnesses = Witnesses {
  reads : M.Map String FrameRead,
  emitRead : FrameRead -> Result EmitFault Unit,
}

witnesses : (FrameRead -> Result EmitFault Unit) -> List FrameRead -> Witnesses
witnesses read reads =
  Witnesses
    (fold
      (table entry => M.set (entry : FrameRead).name entry table)
      empty
      reads)
    read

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
emitRoute state output inputs route = go route
  where
    go RNone = Ok (instruction output 98 [])
    go (RScalar _) =
      failure output "scalar representation is not a dictionary witness"
    go (RDict name | RDictFwd name) = given output inputs name
    go (RProj parent path) = do
      go parent
      project output (receiverPath state output parent path)
    go (RKey key requirements supers) = match M.get key !state.dictionaries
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

export
emitConstrained : (FrameRead -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  List Route ->
  List Int ->
  Bool ->
  Result EmitFault Unit
emitConstrained read state output node routes arguments tail = match node.reads
  [] => failure output "constrained function has no framed callee"
  callee :: rest => do
    read callee
    emitRoutes state output (witnesses read rest) routes
    let _ = map (slot => instruction output 1 [slot]) arguments
    Ok
      (instruction
        output
        (if tail then 34 else 32)
        [length routes + length arguments])

export
emitMethod : (FrameRead -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  String ->
  MethodEvidence ->
  List Int ->
  Bool ->
  Result EmitFault Unit
emitMethod read state output node name evidence arguments tail =
  match evidence.meDispatch
    RKey key _ _ => match M.get (key, name) !state.staticMethods
      Some target =>
        emitStaticMethod read state output node target evidence arguments tail
      None =>
        emitDictionaryMethod read state output node name evidence arguments tail
    _ =>
      emitDictionaryMethod read state output node name evidence arguments tail

emitStaticMethod : (FrameRead -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  StaticMethod ->
  MethodEvidence ->
  List Int ->
  Bool ->
  Result EmitFault Unit
emitStaticMethod read state output node target evidence arguments tail =
  if target.iface /= evidence.meIface
    || target.arity /= evidence.meArity
    || target.contexts /= length evidence.meContext
    || target.requirements > length evidence.mePrereqs then
    failure output "static method evidence disagrees with implementation"
  else do
    let inputs = witnesses read node.reads
    let routes =
      evidence.meContext ++ take target.requirements evidence.mePrereqs
    let _ = instruction output 7 [target.target, 0]
    emitRoutes state output inputs routes
    let _ = map (slot => instruction output 1 [slot]) arguments
    Ok
      (instruction
        output
        (if tail then 34 else 32)
        [length routes + length arguments])

-- A call the lowering resolved statically carries no super witnesses in its
-- dispatch route. When the instance is imported, the call
-- reads its slot from a dictionary built here, whose super fields no slot of a
-- statically selected method reads: they are null.
withOmittedSupers : EmitState -> Route -> Route
withOmittedSupers state (RKey key requirements []) =
  match M.get key !state.dictionaries
    Some layout if layout.imported =>
      RKey key requirements (map (_ => RNone) [0..layout.supers])
    _ => RKey key requirements []
withOmittedSupers _ route = route

emitDictionaryMethod : (FrameRead -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  String ->
  MethodEvidence ->
  List Int ->
  Bool ->
  Result EmitFault Unit
emitDictionaryMethod read state output node name evidence arguments tail =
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
          let inputs = witnesses read node.reads
          emitRoute
            state
            output
            inputs
            (withOmittedSupers state (receiverEvidence evidence))
          let slot = freshSlot output
          let _ = instruction output 2 [slot]
          let _ = instruction output 1 [slot]
          let _ = instruction output 99 [layout.field]
          let _ = instruction output 1 [slot]
          emitRoutes state output inputs evidence.meContext
          let _ = map (slot => instruction output 1 [slot]) arguments
          Ok
            (instruction
              output
              (if tail then 34 else 32)
              [1 + layout.contexts + length arguments])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FrameRead" false) (mem "FramedNode" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "MethodEvidence" false) (mem "receiverEvidence" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DData Private "Witnesses" () ((variant "Witnesses" (ConNamed (field "reads" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "FrameRead"))) (field "emitRead" (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))) ())
(DTypeSig false "witnesses" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "FrameRead")) (TyCon "Witnesses"))))
(DFunDef false "witnesses" ((PVar "read") (PVar "reads")) (EApp (EApp (EVar "Witnesses") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PVar "entry")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FrameRead")) "name")) (EVar "entry")) (EVar "table")))) (EVar "empty")) (EVar "reads"))) (EVar "read")))
(DTypeSig false "given" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "given" ((PVar "output") (PVar "inputs") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "inputs") "reads")) (arm (PCon "Some" (PVar "read")) () (EApp (EFieldAccess (EVar "inputs") "emitRead") (EVar "read"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "dictionary has no framed read: ")) (EVar "name"))))))
(DTypeSig false "project" (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "project" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "project" ((PVar "output") (PCons (PVar "index") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "index") (ELit (LInt 0))) (EBinOp ">" (EVar "index") (ELit (LInt 4294967295)))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "invalid dictionary projection index"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 16))) (EListLit (EVar "index")))) (DoExpr (EApp (EApp (EVar "project") (EVar "output")) (EVar "rest"))))))
(DTypeSig false "receiverPath" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "receiverPath" ((PVar "state") (PVar "output") (PVar "route") (PVar "path")) (EMatch (ETuple (EVar "route") (EVar "path")) (arm (PTuple (POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name"))) (PCons (PVar "index") (PVar "rest"))) () (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EFieldAccess (EVar "output") "unit") "owner")) (EUnOp "!" (EFieldAccess (EVar "state") "receivers"))) (arm (PCon "Some" (PTuple (PVar "receiver") (PVar "supers") (PVar "slots"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "name") (EVar "receiver")) (EBinOp ">=" (EVar "index") (EVar "supers"))))) (EBinOp "::" (EBinOp "+" (EVar "index") (EVar "slots")) (EVar "rest"))) (arm PWild () (EVar "path")))) (arm PWild () (EVar "path"))))
(DTypeSig false "emitRoute" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitRoute" ((PVar "state") (PVar "output") (PVar "inputs") (PVar "route")) (ELetGroup ((lgb "go" (clause ((PCon "RNone")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 98))) (EListLit)))) (clause ((PCon "RScalar" PWild)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "scalar representation is not a dictionary witness")))) (clause ((POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name")))) (EApp (EApp (EApp (EVar "given") (EVar "output")) (EVar "inputs")) (EVar "name"))) (clause ((PCon "RProj" (PVar "parent") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "parent"))) (ELam (PWild) (EApp (EApp (EVar "project") (EVar "output")) (EApp (EApp (EApp (EApp (EVar "receiverPath") (EVar "state")) (EVar "output")) (EVar "parent")) (EVar "path")))))) (clause ((PCon "RKey" (PVar "key") (PVar "requirements") (PVar "supers"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "dictionary template is missing: ")) (EVar "key")))) (arm (PCon "Some" (PVar "layout")) () (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "length") (EVar "requirements")) (EFieldAccess (EVar "layout") "requirements")) (EBinOp "/=" (EApp (EVar "length") (EVar "supers")) (EFieldAccess (EVar "layout") "supers"))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "dictionary route disagrees with template witness counts"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "requirements"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 97))) (EListLit (EFieldAccess (EVar "layout") "templateRef") (EBinOp "+" (EFieldAccess (EVar "layout") "supers") (EFieldAccess (EVar "layout") "requirements"))))))))))))))) (EApp (EVar "go") (EVar "route"))))
(DTypeSig false "emitRoutes" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitRoutes" ((PVar "state") (PVar "output") (PVar "inputs")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "route") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "route"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig true "emitConstrained" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitConstrained" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "routes") (PVar "arguments") (PVar "tail")) (EMatch (EFieldAccess (EVar "node") "reads") (arm (PList) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "constrained function has no framed callee")))) (arm (PCons (PVar "callee") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "read") (EVar "callee"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EApp (EApp (EVar "witnesses") (EVar "read")) (EVar "rest"))) (EVar "routes"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))) (EVar "arguments")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 34)) (ELit (LInt 32)))) (EListLit (EBinOp "+" (EApp (EVar "length") (EVar "routes")) (EApp (EVar "length") (EVar "arguments"))))))))))))))
(DTypeSig true "emitMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "evidence") (PVar "arguments") (PVar "tail")) (EMatch (EFieldAccess (EVar "evidence") "meDispatch") (arm (PCon "RKey" (PVar "key") PWild PWild) () (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "key") (EVar "name"))) (EUnOp "!" (EFieldAccess (EVar "state") "staticMethods"))) (arm (PCon "Some" (PVar "target")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitStaticMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "target")) (EVar "evidence")) (EVar "arguments")) (EVar "tail"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictionaryMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "arguments")) (EVar "tail"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictionaryMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "arguments")) (EVar "tail")))))
(DTypeSig false "emitStaticMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "StaticMethod") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitStaticMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "target") (PVar "evidence") (PVar "arguments") (PVar "tail")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "target") "iface") (EFieldAccess (EVar "evidence") "meIface")) (EBinOp "/=" (EFieldAccess (EVar "target") "arity") (EFieldAccess (EVar "evidence") "meArity"))) (EBinOp "/=" (EFieldAccess (EVar "target") "contexts") (EApp (EVar "length") (EFieldAccess (EVar "evidence") "meContext")))) (EBinOp ">" (EFieldAccess (EVar "target") "requirements") (EApp (EVar "length") (EFieldAccess (EVar "evidence") "mePrereqs")))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "static method evidence disagrees with implementation"))) (ELet false (PVar "inputs") (EApp (EApp (EVar "witnesses") (EVar "read")) (EFieldAccess (EVar "node") "reads")) (ELet false (PVar "routes") (EBinOp "++" (EFieldAccess (EVar "evidence") "meContext") (EApp (EApp (EVar "take") (EFieldAccess (EVar "target") "requirements")) (EFieldAccess (EVar "evidence") "mePrereqs"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EFieldAccess (EVar "target") "target") (ELit (LInt 0)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "routes"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))) (EVar "arguments")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 34)) (ELit (LInt 32)))) (EListLit (EBinOp "+" (EApp (EVar "length") (EVar "routes")) (EApp (EVar "length") (EVar "arguments"))))))))))))))
(DTypeSig false "withOmittedSupers" (TyFun (TyCon "EmitState") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "withOmittedSupers" ((PVar "state") (PCon "RKey" (PVar "key") (PVar "requirements") (PList))) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))) (arm (PCon "Some" (PVar "layout")) ((GBool (EFieldAccess (EVar "layout") "imported"))) (EApp (EApp (EApp (EVar "RKey") (EVar "key")) (EVar "requirements")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "RNone"))) (ERangeList (ELit (LInt 0)) (EFieldAccess (EVar "layout") "supers") false)))) (arm PWild () (EApp (EApp (EApp (EVar "RKey") (EVar "key")) (EVar "requirements")) (EListLit)))))
(DFunDef false "withOmittedSupers" (PWild (PVar "route")) (EVar "route"))
(DTypeSig false "emitDictionaryMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitDictionaryMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "evidence") (PVar "arguments") (PVar "tail")) (EMatch (EFieldAccess (EVar "evidence") "meDispatch") (arm (POr (PCon "RNone") (PCon "RScalar" PWild)) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method receiver dispatch is not supported yet: core_validate rejects a scalar route (routeShapeFaults) and an interface-bearing RNone (methodNoRouteFault) before emission")))) (arm PWild () (EMatch (EApp (EApp (EVar "M.get") (ETuple (EFieldAccess (EVar "evidence") "meIface") (EVar "name"))) (EUnOp "!" (EFieldAccess (EVar "state") "methods"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method has no canonical dictionary slot")))) (arm (PCon "Some" (PVar "layout")) () (EIf (EBinOp "/=" (EApp (EVar "length") (EFieldAccess (EVar "evidence") "meContext")) (EFieldAccess (EVar "layout") "contexts")) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method context count disagrees with its slot"))) (ELet false (PVar "inputs") (EApp (EApp (EVar "witnesses") (EVar "read")) (EFieldAccess (EVar "node") "reads")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EApp (EApp (EVar "withOmittedSupers") (EVar "state")) (EApp (EVar "receiverEvidence") (EVar "evidence"))))) (ELam (PWild) (ELet false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 99))) (EListLit (EFieldAccess (EVar "layout") "field"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EFieldAccess (EVar "evidence") "meContext"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))) (EVar "arguments")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 34)) (ELit (LInt 32)))) (EListLit (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "layout") "contexts")) (EApp (EVar "length") (EVar "arguments")))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FrameRead" false) (mem "FramedNode" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Route" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "MethodEvidence" false) (mem "receiverEvidence" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DData Private "Witnesses" () ((variant "Witnesses" (ConNamed (field "reads" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "FrameRead"))) (field "emitRead" (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))) ())
(DTypeSig false "witnesses" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyCon "FrameRead")) (TyCon "Witnesses"))))
(DFunDef false "witnesses" ((PVar "read") (PVar "reads")) (EApp (EApp (EVar "Witnesses") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PVar "entry")) (EApp (EApp (EApp (EVar "M.set") (EFieldAccess (EAnnot (EVar "entry") (TyCon "FrameRead")) "name")) (EVar "entry")) (EVar "table")))) (EMethodRef "empty")) (EVar "reads"))) (EVar "read")))
(DTypeSig false "given" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "given" ((PVar "output") (PVar "inputs") (PVar "name")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "inputs") "reads")) (arm (PCon "Some" (PVar "read")) () (EApp (EFieldAccess (EVar "inputs") "emitRead") (EVar "read"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "dictionary has no framed read: ")) (EVar "name"))))))
(DTypeSig false "project" (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "project" (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "project" ((PVar "output") (PCons (PVar "index") (PVar "rest"))) (EIf (EBinOp "||" (EBinOp "<" (EMethodRef "index") (ELit (LInt 0))) (EBinOp ">" (EMethodRef "index") (ELit (LInt 4294967295)))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "invalid dictionary projection index"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 16))) (EListLit (EMethodRef "index")))) (DoExpr (EApp (EApp (EVar "project") (EVar "output")) (EVar "rest"))))))
(DTypeSig false "receiverPath" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Route") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "receiverPath" ((PVar "state") (PVar "output") (PVar "route") (PVar "path")) (EMatch (ETuple (EVar "route") (EVar "path")) (arm (PTuple (POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name"))) (PCons (PVar "index") (PVar "rest"))) () (EMatch (EApp (EApp (EVar "M.get") (EFieldAccess (EFieldAccess (EVar "output") "unit") "owner")) (EUnOp "!" (EFieldAccess (EVar "state") "receivers"))) (arm (PCon "Some" (PTuple (PVar "receiver") (PVar "supers") (PVar "slots"))) ((GBool (EBinOp "&&" (EBinOp "==" (EVar "name") (EVar "receiver")) (EBinOp ">=" (EMethodRef "index") (EVar "supers"))))) (EBinOp "::" (EBinOp "+" (EMethodRef "index") (EVar "slots")) (EVar "rest"))) (arm PWild () (EVar "path")))) (arm PWild () (EVar "path"))))
(DTypeSig false "emitRoute" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyCon "Route") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitRoute" ((PVar "state") (PVar "output") (PVar "inputs") (PVar "route")) (ELetGroup ((lgb "go" (clause ((PCon "RNone")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 98))) (EListLit)))) (clause ((PCon "RScalar" PWild)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "scalar representation is not a dictionary witness")))) (clause ((POr (PCon "RDict" (PVar "name")) (PCon "RDictFwd" (PVar "name")))) (EApp (EApp (EApp (EVar "given") (EVar "output")) (EVar "inputs")) (EVar "name"))) (clause ((PCon "RProj" (PVar "parent") (PVar "path"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "go") (EVar "parent"))) (ELam (PWild) (EApp (EApp (EVar "project") (EVar "output")) (EApp (EApp (EApp (EApp (EVar "receiverPath") (EVar "state")) (EVar "output")) (EVar "parent")) (EVar "path")))))) (clause ((PCon "RKey" (PVar "key") (PVar "requirements") (PVar "supers"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "dictionary template is missing: ")) (EVar "key")))) (arm (PCon "Some" (PVar "layout")) () (EIf (EBinOp "||" (EBinOp "/=" (EApp (EMethodRef "length") (EVar "requirements")) (EFieldAccess (EVar "layout") "requirements")) (EBinOp "/=" (EApp (EMethodRef "length") (EVar "supers")) (EFieldAccess (EVar "layout") "supers"))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "dictionary route disagrees with template witness counts"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "supers"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "requirements"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 97))) (EListLit (EFieldAccess (EVar "layout") "templateRef") (EBinOp "+" (EFieldAccess (EVar "layout") "supers") (EFieldAccess (EVar "layout") "requirements"))))))))))))))) (EApp (EVar "go") (EVar "route"))))
(DTypeSig false "emitRoutes" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Witnesses") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitRoutes" ((PVar "state") (PVar "output") (PVar "inputs")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "route") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "route"))) (ELam (PWild) (EApp (EVar "go") (EVar "rest"))))))) (EVar "go")))
(DTypeSig true "emitConstrained" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "Route")) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitConstrained" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "routes") (PVar "arguments") (PVar "tail")) (EMatch (EFieldAccess (EVar "node") "reads") (arm (PList) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "constrained function has no framed callee")))) (arm (PCons (PVar "callee") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "read") (EVar "callee"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EApp (EApp (EVar "witnesses") (EVar "read")) (EVar "rest"))) (EVar "routes"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))) (EVar "arguments")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 34)) (ELit (LInt 32)))) (EListLit (EBinOp "+" (EApp (EMethodRef "length") (EVar "routes")) (EApp (EMethodRef "length") (EVar "arguments"))))))))))))))
(DTypeSig true "emitMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "evidence") (PVar "arguments") (PVar "tail")) (EMatch (EFieldAccess (EVar "evidence") "meDispatch") (arm (PCon "RKey" (PVar "key") PWild PWild) () (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "key") (EVar "name"))) (EUnOp "!" (EFieldAccess (EVar "state") "staticMethods"))) (arm (PCon "Some" (PVar "target")) () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitStaticMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "target")) (EVar "evidence")) (EVar "arguments")) (EVar "tail"))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictionaryMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "arguments")) (EVar "tail"))))) (arm PWild () (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDictionaryMethod") (EVar "read")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "name")) (EVar "evidence")) (EVar "arguments")) (EVar "tail")))))
(DTypeSig false "emitStaticMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "StaticMethod") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitStaticMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "target") (PVar "evidence") (PVar "arguments") (PVar "tail")) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "/=" (EFieldAccess (EVar "target") "iface") (EFieldAccess (EVar "evidence") "meIface")) (EBinOp "/=" (EFieldAccess (EVar "target") "arity") (EFieldAccess (EVar "evidence") "meArity"))) (EBinOp "/=" (EFieldAccess (EVar "target") "contexts") (EApp (EMethodRef "length") (EFieldAccess (EVar "evidence") "meContext")))) (EBinOp ">" (EFieldAccess (EVar "target") "requirements") (EApp (EMethodRef "length") (EFieldAccess (EVar "evidence") "mePrereqs")))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "static method evidence disagrees with implementation"))) (ELet false (PVar "inputs") (EApp (EApp (EVar "witnesses") (EVar "read")) (EFieldAccess (EVar "node") "reads")) (ELet false (PVar "routes") (EBinOp "++" (EFieldAccess (EVar "evidence") "meContext") (EApp (EApp (EVar "take") (EFieldAccess (EVar "target") "requirements")) (EFieldAccess (EVar "evidence") "mePrereqs"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 7))) (EListLit (EFieldAccess (EVar "target") "target") (ELit (LInt 0)))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EVar "routes"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))) (EVar "arguments")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 34)) (ELit (LInt 32)))) (EListLit (EBinOp "+" (EApp (EMethodRef "length") (EVar "routes")) (EApp (EMethodRef "length") (EVar "arguments"))))))))))))))
(DTypeSig false "withOmittedSupers" (TyFun (TyCon "EmitState") (TyFun (TyCon "Route") (TyCon "Route"))))
(DFunDef false "withOmittedSupers" ((PVar "state") (PCon "RKey" (PVar "key") (PVar "requirements") (PList))) (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EUnOp "!" (EFieldAccess (EVar "state") "dictionaries"))) (arm (PCon "Some" (PVar "layout")) ((GBool (EFieldAccess (EVar "layout") "imported"))) (EApp (EApp (EApp (EVar "RKey") (EVar "key")) (EVar "requirements")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "RNone"))) (ERangeList (ELit (LInt 0)) (EFieldAccess (EVar "layout") "supers") false)))) (arm PWild () (EApp (EApp (EApp (EVar "RKey") (EVar "key")) (EVar "requirements")) (EListLit)))))
(DFunDef false "withOmittedSupers" (PWild (PVar "route")) (EVar "route"))
(DTypeSig false "emitDictionaryMethod" (TyFun (TyFun (TyCon "FrameRead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "String") (TyFun (TyCon "MethodEvidence") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))))
(DFunDef false "emitDictionaryMethod" ((PVar "read") (PVar "state") (PVar "output") (PVar "node") (PVar "name") (PVar "evidence") (PVar "arguments") (PVar "tail")) (EMatch (EFieldAccess (EVar "evidence") "meDispatch") (arm (POr (PCon "RNone") (PCon "RScalar" PWild)) () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method receiver dispatch is not supported yet: core_validate rejects a scalar route (routeShapeFaults) and an interface-bearing RNone (methodNoRouteFault) before emission")))) (arm PWild () (EMatch (EApp (EApp (EVar "M.get") (ETuple (EFieldAccess (EVar "evidence") "meIface") (EVar "name"))) (EUnOp "!" (EFieldAccess (EVar "state") "methods"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method has no canonical dictionary slot")))) (arm (PCon "Some" (PVar "layout")) () (EIf (EBinOp "/=" (EApp (EMethodRef "length") (EFieldAccess (EVar "evidence") "meContext")) (EFieldAccess (EVar "layout") "contexts")) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "method context count disagrees with its slot"))) (ELet false (PVar "inputs") (EApp (EApp (EVar "witnesses") (EVar "read")) (EFieldAccess (EVar "node") "reads")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoute") (EVar "state")) (EVar "output")) (EVar "inputs")) (EApp (EApp (EVar "withOmittedSupers") (EVar "state")) (EApp (EVar "receiverEvidence") (EVar "evidence"))))) (ELam (PWild) (ELet false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 99))) (EListLit (EFieldAccess (EVar "layout") "field"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitRoutes") (EVar "state")) (EVar "output")) (EVar "inputs")) (EFieldAccess (EVar "evidence") "meContext"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot"))))) (EVar "arguments")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EIf (EVar "tail") (ELit (LInt 34)) (ELit (LInt 32)))) (EListLit (EBinOp "+" (EBinOp "+" (ELit (LInt 1)) (EFieldAccess (EVar "layout") "contexts")) (EApp (EMethodRef "length") (EVar "arguments")))))))))))))))))))))))
