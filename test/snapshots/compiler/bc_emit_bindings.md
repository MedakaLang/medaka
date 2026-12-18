# META
source_lines=103
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{FunctionEmit, EmitFault, failure, instruction}
import backend.bc_frames.{
  FramedNode, FunctionFrame, SlotBinding, BindingSite(..), ChildRole(..)
}
import frontend.ast.{Pat(..)}
import ir.core_ir.{CBind(..), CClause(..)}
import map as M

allocateCells : FunctionEmit -> List SlotBinding -> Result EmitFault Unit
allocateCells output = go
  where
    go [] = Ok ()
    go (binding :: rest) =
      if not (binding : SlotBinding).cell then
        failure output "recursive binding has no shared cell"
      else
        instruction output 8 []
        instruction output 2 [binding.slot]
        go rest

export
emitRecursiveValue : (FramedNode -> Result EmitFault Unit) ->
  FunctionEmit ->
  Pat ->
  List SlotBinding ->
  FramedNode ->
  Result EmitFault Unit
emitRecursiveValue emitValue output pattern bindings value = match (
  pattern,
  bindings,
)
  (PVar name _ _, [binding]) if name == binding.name => do
    allocateCells output bindings
    let _ = instruction output 1 [binding.slot]
    emitValue value
    Ok (instruction output 10 [])
  _ => failure output "recursive lets require one variable binding"

-- Both alternatives are successful initializers; neither represents a failure.
-- lint-disable-next-line rule-clone-type
data GroupValue = EagerValue FramedNode | ClosureValue FunctionFrame
data GroupMember = GroupMember SlotBinding GroupValue

members : FunctionEmit ->
  FramedNode ->
  List CBind ->
  Result EmitFault (List GroupMember)
members output node binds = start ()
  where
    start () =
      let slots = fold addBinding empty node.bindings
      let values = fold addValue empty node.children
      let functions = M.fromList node.functions
      if M.size slots /= length binds
        || M.size values + M.size functions /= length binds then
        failure output "binding group frame count disagrees with its members"
      else
        collect slots values functions 0 binds
    addBinding out (GroupSite index, [binding]) = M.insert index binding out
    addBinding out _ = out
    addValue out (GroupInitializer index, value) = M.insert index value out
    addValue out _ = out
    collect _ _ _ _ [] = Ok []
    collect slots values functions index ((CBind name clauses _ _) :: rest) =
      match M.get index slots
        Some binding if (binding : SlotBinding).name == name => do
          value <- match (clauses, M.get index values, M.get index functions)
            ([CClause [] _], Some value, None) => Ok (EagerValue value)
            (_, None, Some frame) => Ok (ClosureValue frame)
            _ => failure output "binding group member has no unique initializer"
          more <- collect slots values functions (index + 1) rest
          Ok (GroupMember binding value :: more)
        _ => failure output "binding group name disagrees with its frame slot"

installMembers : (FramedNode -> Result EmitFault Unit) ->
  (FunctionFrame -> Result EmitFault Unit) ->
  FunctionEmit ->
  List GroupMember ->
  Result EmitFault Unit
installMembers emitValue emitClosure output = go
  where
    go [] = Ok ()
    go ((GroupMember binding value) :: rest) = do
      let _ = instruction output 1 [binding.slot]
      match value
        EagerValue node => emitValue node
        ClosureValue frame => emitClosure frame
      let _ = instruction output 10 []
      go rest

-- All captured cell identities exist before the first initializer executes.
-- Installation remains in Core order, including eager nullary group values.
export
emitGroupValues : (FramedNode -> Result EmitFault Unit) ->
  (FunctionFrame -> Result EmitFault Unit) ->
  FunctionEmit ->
  FramedNode ->
  List CBind ->
  Result EmitFault Unit
emitGroupValues emitValue emitClosure output node binds = do
  planned <- members output node binds
  allocateCells output (map ((GroupMember binding _) => binding) planned)
  installMembers emitValue emitClosure output planned
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "FunctionEmit" false) (mem "EmitFault" false) (mem "failure" false) (mem "instruction" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "FunctionFrame" false) (mem "SlotBinding" false) (mem "BindingSite" true) (mem "ChildRole" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true))))
(DUse false (UseAlias ("map") "M"))
(DTypeSig false "allocateCells" (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "allocateCells" ((PVar "output")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "binding") (PVar "rest"))) (EIf (EApp (EVar "not") (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "cell")) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "recursive binding has no shared cell"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 8))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EFieldAccess (EVar "binding") "slot")))) (DoExpr (EApp (EVar "go") (EVar "rest")))))))) (EVar "go")))
(DTypeSig true "emitRecursiveValue" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitRecursiveValue" ((PVar "emitValue") (PVar "output") (PVar "pattern") (PVar "bindings") (PVar "value")) (EMatch (ETuple (EVar "pattern") (EVar "bindings")) (arm (PTuple (PCon "PVar" (PVar "name") PWild PWild) (PList (PVar "binding"))) ((GBool (EBinOp "==" (EVar "name") (EFieldAccess (EVar "binding") "name")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "allocateCells") (EVar "output")) (EVar "bindings"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EFieldAccess (EVar "binding") "slot"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "emitValue") (EVar "value"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 10))) (EListLit))))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "recursive lets require one variable binding"))))))
(DData Private "GroupValue" () ((variant "EagerValue" (ConPos (TyCon "FramedNode"))) (variant "ClosureValue" (ConPos (TyCon "FunctionFrame")))) ())
(DData Private "GroupMember" () ((variant "GroupMember" (ConPos (TyCon "SlotBinding") (TyCon "GroupValue")))) ())
(DTypeSig false "members" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "GroupMember")))))))
(DFunDef false "members" ((PVar "output") (PVar "node") (PVar "binds")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EVar "fold") (EVar "addBinding")) (EVar "empty")) (EFieldAccess (EVar "node") "bindings"))) (DoLet false false (PVar "values") (EApp (EApp (EApp (EVar "fold") (EVar "addValue")) (EVar "empty")) (EFieldAccess (EVar "node") "children"))) (DoLet false false (PVar "functions") (EApp (EVar "M.fromList") (EFieldAccess (EVar "node") "functions"))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "M.size") (EVar "slots")) (EApp (EVar "length") (EVar "binds"))) (EBinOp "/=" (EBinOp "+" (EApp (EVar "M.size") (EVar "values")) (EApp (EVar "M.size") (EVar "functions"))) (EApp (EVar "length") (EVar "binds")))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "binding group frame count disagrees with its members"))) (EApp (EApp (EApp (EApp (EApp (EVar "collect") (EVar "slots")) (EVar "values")) (EVar "functions")) (ELit (LInt 0))) (EVar "binds"))))))) (lgb "addBinding" (clause ((PVar "out") (PTuple (PCon "GroupSite" (PVar "index")) (PList (PVar "binding")))) (EApp (EApp (EApp (EVar "M.insert") (EVar "index")) (EVar "binding")) (EVar "out"))) (clause ((PVar "out") PWild) (EVar "out"))) (lgb "addValue" (clause ((PVar "out") (PTuple (PCon "GroupInitializer" (PVar "index")) (PVar "value"))) (EApp (EApp (EApp (EVar "M.insert") (EVar "index")) (EVar "value")) (EVar "out"))) (clause ((PVar "out") PWild) (EVar "out"))) (lgb "collect" (clause (PWild PWild PWild PWild (PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PVar "slots") (PVar "values") (PVar "functions") (PVar "index") (PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "index")) (EVar "slots")) (arm (PCon "Some" (PVar "binding")) ((GBool (EBinOp "==" (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "name") (EVar "name")))) (EApp (EApp (EVar "$core.andThen") (EMatch (ETuple (EVar "clauses") (EApp (EApp (EVar "M.get") (EVar "index")) (EVar "values")) (EApp (EApp (EVar "M.get") (EVar "index")) (EVar "functions"))) (arm (PTuple (PList (PCon "CClause" (PList) PWild)) (PCon "Some" (PVar "value")) (PCon "None")) () (EApp (EVar "Ok") (EApp (EVar "EagerValue") (EVar "value")))) (arm (PTuple PWild (PCon "None") (PCon "Some" (PVar "frame"))) () (EApp (EVar "Ok") (EApp (EVar "ClosureValue") (EVar "frame")))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "binding group member has no unique initializer")))))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "collect") (EVar "slots")) (EVar "values")) (EVar "functions")) (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EVar "GroupMember") (EVar "binding")) (EVar "value")) (EVar "more")))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "binding group name disagrees with its frame slot")))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig false "installMembers" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyFun (TyCon "FunctionFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "GroupMember")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "installMembers" ((PVar "emitValue") (PVar "emitClosure") (PVar "output")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PCon "GroupMember" (PVar "binding") (PVar "value")) (PVar "rest"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EFieldAccess (EVar "binding") "slot"))) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "value") (arm (PCon "EagerValue" (PVar "node")) () (EApp (EVar "emitValue") (EVar "node"))) (arm (PCon "ClosureValue" (PVar "frame")) () (EApp (EVar "emitClosure") (EVar "frame"))))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 10))) (EListLit)) (EApp (EVar "go") (EVar "rest"))))))))) (EVar "go")))
(DTypeSig true "emitGroupValues" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyFun (TyCon "FunctionFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitGroupValues" ((PVar "emitValue") (PVar "emitClosure") (PVar "output") (PVar "node") (PVar "binds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "members") (EVar "output")) (EVar "node")) (EVar "binds"))) (ELam ((PVar "planned")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "allocateCells") (EVar "output")) (EApp (EApp (EVar "map") (ELam ((PCon "GroupMember" (PVar "binding") PWild)) (EVar "binding"))) (EVar "planned")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "installMembers") (EVar "emitValue")) (EVar "emitClosure")) (EVar "output")) (EVar "planned")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "FunctionEmit" false) (mem "EmitFault" false) (mem "failure" false) (mem "instruction" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "FunctionFrame" false) (mem "SlotBinding" false) (mem "BindingSite" true) (mem "ChildRole" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CBind" true) (mem "CClause" true))))
(DUse false (UseAlias ("map") "M"))
(DTypeSig false "allocateCells" (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "allocateCells" ((PVar "output")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PVar "binding") (PVar "rest"))) (EIf (EApp (EVar "not") (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "cell")) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "recursive binding has no shared cell"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 8))) (EListLit))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EFieldAccess (EVar "binding") "slot")))) (DoExpr (EApp (EVar "go") (EVar "rest")))))))) (EVar "go")))
(DTypeSig true "emitRecursiveValue" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitRecursiveValue" ((PVar "emitValue") (PVar "output") (PVar "pattern") (PVar "bindings") (PVar "value")) (EMatch (ETuple (EVar "pattern") (EVar "bindings")) (arm (PTuple (PCon "PVar" (PVar "name") PWild PWild) (PList (PVar "binding"))) ((GBool (EBinOp "==" (EVar "name") (EFieldAccess (EVar "binding") "name")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "allocateCells") (EVar "output")) (EVar "bindings"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EFieldAccess (EVar "binding") "slot"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "emitValue") (EVar "value"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 10))) (EListLit))))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "recursive lets require one variable binding"))))))
(DData Private "GroupValue" () ((variant "EagerValue" (ConPos (TyCon "FramedNode"))) (variant "ClosureValue" (ConPos (TyCon "FunctionFrame")))) ())
(DData Private "GroupMember" () ((variant "GroupMember" (ConPos (TyCon "SlotBinding") (TyCon "GroupValue")))) ())
(DTypeSig false "members" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "GroupMember")))))))
(DFunDef false "members" ((PVar "output") (PVar "node") (PVar "binds")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "slots") (EApp (EApp (EApp (EMethodRef "fold") (EVar "addBinding")) (EMethodRef "empty")) (EFieldAccess (EVar "node") "bindings"))) (DoLet false false (PVar "values") (EApp (EApp (EApp (EMethodRef "fold") (EVar "addValue")) (EMethodRef "empty")) (EFieldAccess (EVar "node") "children"))) (DoLet false false (PVar "functions") (EApp (EVar "M.fromList") (EFieldAccess (EVar "node") "functions"))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "M.size") (EVar "slots")) (EApp (EMethodRef "length") (EVar "binds"))) (EBinOp "/=" (EBinOp "+" (EApp (EVar "M.size") (EVar "values")) (EApp (EVar "M.size") (EVar "functions"))) (EApp (EMethodRef "length") (EVar "binds")))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "binding group frame count disagrees with its members"))) (EApp (EApp (EApp (EApp (EApp (EVar "collect") (EVar "slots")) (EVar "values")) (EVar "functions")) (ELit (LInt 0))) (EVar "binds"))))))) (lgb "addBinding" (clause ((PVar "out") (PTuple (PCon "GroupSite" (PVar "index")) (PList (PVar "binding")))) (EApp (EApp (EApp (EVar "M.insert") (EMethodRef "index")) (EVar "binding")) (EVar "out"))) (clause ((PVar "out") PWild) (EVar "out"))) (lgb "addValue" (clause ((PVar "out") (PTuple (PCon "GroupInitializer" (PVar "index")) (PVar "value"))) (EApp (EApp (EApp (EVar "M.insert") (EMethodRef "index")) (EVar "value")) (EVar "out"))) (clause ((PVar "out") PWild) (EVar "out"))) (lgb "collect" (clause (PWild PWild PWild PWild (PList)) (EApp (EVar "Ok") (EListLit))) (clause ((PVar "slots") (PVar "values") (PVar "functions") (PVar "index") (PCons (PCon "CBind" (PVar "name") (PVar "clauses") PWild PWild) (PVar "rest"))) (EMatch (EApp (EApp (EVar "M.get") (EMethodRef "index")) (EVar "slots")) (arm (PCon "Some" (PVar "binding")) ((GBool (EBinOp "==" (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "name") (EVar "name")))) (EApp (EApp (EVar "$core.andThen") (EMatch (ETuple (EVar "clauses") (EApp (EApp (EVar "M.get") (EMethodRef "index")) (EVar "values")) (EApp (EApp (EVar "M.get") (EMethodRef "index")) (EVar "functions"))) (arm (PTuple (PList (PCon "CClause" (PList) PWild)) (PCon "Some" (PVar "value")) (PCon "None")) () (EApp (EVar "Ok") (EApp (EVar "EagerValue") (EVar "value")))) (arm (PTuple PWild (PCon "None") (PCon "Some" (PVar "frame"))) () (EApp (EVar "Ok") (EApp (EVar "ClosureValue") (EVar "frame")))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "binding group member has no unique initializer")))))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "collect") (EVar "slots")) (EVar "values")) (EVar "functions")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest"))) (ELam ((PVar "more")) (EApp (EVar "Ok") (EBinOp "::" (EApp (EApp (EVar "GroupMember") (EVar "binding")) (EVar "value")) (EVar "more")))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "binding group name disagrees with its frame slot")))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig false "installMembers" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyFun (TyCon "FunctionFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "FunctionEmit") (TyFun (TyApp (TyCon "List") (TyCon "GroupMember")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "installMembers" ((PVar "emitValue") (PVar "emitClosure") (PVar "output")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PCon "GroupMember" (PVar "binding") (PVar "value")) (PVar "rest"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EFieldAccess (EVar "binding") "slot"))) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "value") (arm (PCon "EagerValue" (PVar "node")) () (EApp (EVar "emitValue") (EVar "node"))) (arm (PCon "ClosureValue" (PVar "frame")) () (EApp (EVar "emitClosure") (EVar "frame"))))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 10))) (EListLit)) (EApp (EVar "go") (EVar "rest"))))))))) (EVar "go")))
(DTypeSig true "emitGroupValues" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyFun (TyCon "FunctionFrame") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CBind")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitGroupValues" ((PVar "emitValue") (PVar "emitClosure") (PVar "output") (PVar "node") (PVar "binds")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "members") (EVar "output")) (EVar "node")) (EVar "binds"))) (ELam ((PVar "planned")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "allocateCells") (EVar "output")) (EApp (EApp (EMethodRef "map") (ELam ((PCon "GroupMember" (PVar "binding") PWild)) (EVar "binding"))) (EVar "planned")))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "installMembers") (EVar "emitValue")) (EVar "emitClosure")) (EVar "output")) (EVar "planned")))))))
