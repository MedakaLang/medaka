# META
source_lines=309
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{
  EmitState, FunctionEmit, EmitFault, failure, instruction, write, freshSlot,
  freshLabel, literal, sourceSite
}
import backend.bc_emit_pattern.{emitParameter, emitPattern, emitProven}
import backend.bc_emit_data.{constructorInfo, fieldRead}
import backend.bc_frames.{
  FramedNode, SlotBinding, ChildRole(..), BindingSite(..)
}
import backend.bc_asm.{AsmItem(..), AsmOperand(..)}
import frontend.ast.{Pat, Lit(..), noDeclLoc}
import frontend.runtime_constructors.{RuntimeCtorId(..), namedRuntimeCtor}
import ir.core_ir.{
  CArm(..), CGuard(..), CTree(..), CTBranch(..), CHead(..), FailSite(..)
}
import map as M

-- Decision-tree columns are immutable frame slots. Guard failure resumes with
-- the same columns; arm bodies are emitted once even when several leaves share them.
data MatchEmit = MatchEmit {
  state : EmitState,
  output : FunctionEmit,
  subject : Int,
  arms : M.Map Int CArm,
  bindings : M.Map (Int, Int) (List SlotBinding),
  guards : M.Map (Int, Int) FramedNode,
  bodies : M.Map Int (Int, FramedNode),
  done : Int,
  invalid : Int,
}

jump : MatchEmit -> Int -> Unit
jump env label = write env.output (Emit 19 [LabelTarget label])

label : MatchEmit -> Int -> Unit
label env target = write env.output (Label target)

-- The instruction that tests a head, and how many fields the head has.
data HeadTest = HeadTest { opcode : Int, operands : List Int, arity : Int }

literalHead : MatchEmit -> Lit -> Result EmitFault HeadTest
literalHead _ LUnit = Ok (HeadTest 26 [] 0)
literalHead env value = do
  index <- literal env.state value
  Ok (HeadTest 22 [index] 0)

headTest : MatchEmit -> CHead -> Result EmitFault HeadTest
headTest env (HLit value) = literalHead env value
headTest _ HUnit = Ok (HeadTest 26 [] 0)
headTest _ HNil = Ok (HeadTest 25 [] 0)
headTest _ HCons = Ok (HeadTest 24 [] 2)
headTest env (HTuple arity) =
  if arity < 0 then
    failure env.output "negative tuple head arity"
  else
    Ok (HeadTest 23 [arity] arity)
headTest env (HCon name arity) = match constructorInfo env.state name
  Some (constant, expected) if arity == expected =>
    Ok (HeadTest 21 [constant] arity)
  Some _ =>
    failure
      env.output
      "decision constructor arity disagrees with its declaration"
  None => match (namedRuntimeCtor name, arity)
    (Some RuntimeTrue, 0) => literalHead env (LBool True)
    (Some RuntimeFalse, 0) => literalHead env (LBool False)
    (Some RuntimeNil, 0) => Ok (HeadTest 25 [] 0)
    (Some RuntimeCons, 2) => Ok (HeadTest 24 [] 2)
    _ => failure env.output "decision constructor has no supported identity"

headOwner : CHead -> String
headOwner (HCon name _) = name
headOwner _ = ""

fields : MatchEmit -> Int -> CHead -> Int -> Int -> List Int
fields env input head arity = go
  where
    go ordinal =
      if ordinal >= arity then
        []
      else
        let slot = freshSlot env.output
        let (opcode, operands) = fieldRead (headOwner head) ordinal
        instruction env.output 1 [input]
        instruction env.output opcode operands
        instruction env.output 2 [slot]
        slot :: go (ordinal + 1)

bindPattern : MatchEmit -> Int -> Int -> Pat -> Int -> Result EmitFault Unit
bindPattern env arm guard pattern failed = match M.get (arm, guard) env.bindings
  None => failure env.output "missing match binder frame"
  Some bindings => emitPattern env.state env.output pattern bindings failed

-- An arm's own pattern reads the saved subject in place.  The arm of a
-- `CTLeaf` is one the tree has proven (`leafOrGuard` in `ir/core_ir_lower.mdk`
-- makes every arm that can still miss a `CTGuard`), so it binds and tests nothing.
armPattern : MatchEmit -> Int -> Pat -> Int -> Bool -> Result EmitFault Unit
armPattern env arm pattern failed proven = match M.get (arm, -1) env.bindings
  None => failure env.output "missing match binder frame"
  Some bindings =>
    if proven then
      emitProven env.state env.output env.subject pattern bindings failed
    else
      emitParameter env.state env.output env.subject pattern bindings failed

emitGuards : (FramedNode -> Result EmitFault Unit) ->
  MatchEmit ->
  Int ->
  Int ->
  List CGuard ->
  Result EmitFault Unit
emitGuards emitValue env arm failed = go 0
  where
    go _ [] = Ok ()
    go index (guard :: rest) = match M.get (arm, index) env.guards
      None => failure env.output "missing guard frame"
      Some node => do
        emitValue node
        match guard
          CGBool _ => Ok (write env.output (Emit 20 [LabelTarget failed]))
          CGBind pattern _ => bindPattern env arm index pattern failed
        go (index + 1) rest

emitArm : (FramedNode -> Result EmitFault Unit) ->
  MatchEmit ->
  Int ->
  Int ->
  Bool ->
  Result EmitFault Unit
emitArm emitValue env index failed guarded = match M.get index env.arms
  None => failure env.output "decision arm index is out of range"
  Some arm =>
    let (pattern, guards, owner) = match arm
      CArm pattern guards _ => (pattern, guards, index)
      CArmAlt pattern guards owner => (pattern, guards, owner)
    if not guarded && not (isEmpty guards) then
      failure env.output "unguarded decision leaf selects guarded arm"
    else match M.get owner env.bodies
      None => failure env.output "decision arm has no body owner"
      Some (target, _) => do
        armPattern env index pattern failed (not guarded)
        emitGuards emitValue env index failed guards
        Ok (jump env target)

emitTree : (FramedNode -> Result EmitFault Unit) ->
  MatchEmit ->
  List Int ->
  CTree ->
  Result EmitFault Unit
emitTree emitValue env columns = go
  where
    trap opcode location =
      instruction env.output opcode [sourceSite env.state location]
    go (CTFail (NoArm location)) = Ok (trap 27 location)
    go (CTFail (LetRefuted location)) = Ok (trap 28 location)
    go (CTFail (VariantMiss location constructor)) = do
      index <- literal env.state (LString constructor)
      let _ = instruction env.output 0 [index]
      Ok (trap 108 location)
    go (CTLeaf index) = emitArm emitValue env index env.invalid False
    go (CTGuard index fallback) = do
      let failed = freshLabel env.output
      emitArm emitValue env index failed True
      let _ = label env failed
      emitTree emitValue env columns fallback
    go (CTDrop subtree) = match columns
      [] => failure env.output "decision drop has no focus column"
      _ :: rest => emitTree emitValue env rest subtree
    go (CTSwitch branches fallback) = match columns
      [] => failure env.output "decision switch has no focus column"
      input :: rest => do
        emitBranches emitValue env input rest branches
        emitTree emitValue env rest fallback

emitBranches : (FramedNode -> Result EmitFault Unit) ->
  MatchEmit ->
  Int ->
  List Int ->
  List CTBranch ->
  Result EmitFault Unit
emitBranches emitValue env input rest = go
  where
    go [] = Ok ()
    go ((CTBranch head subtree) :: branches) = do
      (HeadTest opcode operands arity) <- headTest env head
      let next = freshLabel env.output
      let _ = instruction env.output 1 [input]
      let _ = instruction env.output opcode operands
      let _ = write env.output (Emit 20 [LabelTarget next])
      enterFields head 0 arity subtree
      let _ = label env next
      go branches
    -- A leaf binds from the saved subject. Only a later test needs the
    -- columns introduced by this head.
    enterFields _ ordinal arity tree
      | ordinal >= arity = emitTree emitValue env rest tree
    enterFields head ordinal arity (CTDrop subtree) =
      enterFields head (ordinal + 1) arity subtree
    enterFields _ _ _ (tree@(CTFail _ | CTLeaf _)) =
      emitTree emitValue env [] tree
    enterFields head ordinal arity tree =
      emitTree emitValue env (fields env input head arity ordinal ++ rest) tree

indexBindings : FramedNode -> M.Map (Int, Int) (List SlotBinding)
indexBindings node = fold add empty node.bindings
  where
    add out (ArmPattern arm, bindings) = M.insert (arm, -1) bindings out
    add out (GuardSite arm guard, bindings) = M.insert (arm, guard) bindings out
    add out _ = out

indexChildren : FunctionEmit ->
  FramedNode ->
  (M.Map (Int, Int) FramedNode, M.Map Int (Int, FramedNode))
indexChildren output node = fold add (empty, empty) node.children
  where
    add (guards, bodies) (ArmGuard arm guard, node) =
      (M.insert (arm, guard) node guards, bodies)
    add (guards, bodies) (ArmBody arm, node) =
      (guards, M.insert arm (freshLabel output, node) bodies)
    add out _ = out

indexArms : List CArm -> M.Map Int CArm
indexArms arms = go 0 empty arms
  where
    go _ out [] = out
    go index out (arm :: rest) = go (index + 1) (M.insert index arm out) rest

emitBodies : (FramedNode -> Result EmitFault Unit) ->
  MatchEmit ->
  List (Int, FramedNode) ->
  Result EmitFault Unit
emitBodies emitValue env = go
  where
    go [] = Ok ()
    go ((target, node) :: rest) = do
      let _ = label env target
      emitValue node
      let _ = jump env env.done
      go rest

export
emitDecision : (FramedNode -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  List CArm ->
  CTree ->
  Result EmitFault Unit
emitDecision emitValue state output node arms tree =
  emitDecisionWith emitValue emitValue state output node arms tree

export
emitDecisionWith : (FramedNode -> Result EmitFault Unit) ->
  (FramedNode -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  List CArm ->
  CTree ->
  Result EmitFault Unit
emitDecisionWith emitValue emitBody state output node arms tree =
  let subject = subjectSlot output
  let (guards, bodies) = indexChildren output node
  let env =
    MatchEmit
      state
      output
      subject
      (indexArms arms)
      (indexBindings node)
      guards
      bodies
      (freshLabel output)
      (freshLabel output)
  do
    emitTree emitValue env [subject] tree
    emitBodies emitBody env (M.values bodies)
    let _ = label env env.invalid
    let _ = instruction output 27 [0]
    Ok (label env env.done)

-- The slot the decision reads its scrutinee from.  The caller has just emitted
-- the scrutinee's value.  A local is already in a frame slot, and no
-- instruction of the decision or of a guard writes a slot that holds a local,
-- so its load is taken back and that slot is the subject; any other value is
-- stored in a slot of its own.
subjectSlot : FunctionEmit -> Int
subjectSlot output = match !output.code
  (Emit 1 [Immediate local]) :: before =>
    output.code := before
    local
  _ =>
    let subject = freshSlot output
    instruction output 2 [subject]
    subject

-- Ordered Core arms share the decision emitter's bindings and body labels.
export
emitOrdered : (FramedNode -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  FramedNode ->
  List CArm ->
  Result EmitFault Unit
emitOrdered emitValue state output node arms = start ()
  where
    start () = emitDecision emitValue state output node arms (chain 0 arms)
    chain _ [] = CTFail (NoArm noDeclLoc)
    chain index (_ :: rest) = CTGuard index (chain (index + 1) rest)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "FunctionEmit" false) (mem "EmitFault" false) (mem "failure" false) (mem "instruction" false) (mem "write" false) (mem "freshSlot" false) (mem "freshLabel" false) (mem "literal" false) (mem "sourceSite" false))))
(DUse false (UseGroup ("backend" "bc_emit_pattern") ((mem "emitParameter" false) (mem "emitPattern" false) (mem "emitProven" false))))
(DUse false (UseGroup ("backend" "bc_emit_data") ((mem "constructorInfo" false) (mem "fieldRead" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "SlotBinding" false) (mem "ChildRole" true) (mem "BindingSite" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false) (mem "Lit" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeCtorId" true) (mem "namedRuntimeCtor" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CGuard" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true))))
(DUse false (UseAlias ("map") "M"))
(DData Private "MatchEmit" () ((variant "MatchEmit" (ConNamed (field "state" (TyCon "EmitState")) (field "output" (TyCon "FunctionEmit")) (field "subject" (TyCon "Int")) (field "arms" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CArm"))) (field "bindings" (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "SlotBinding")))) (field "guards" (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "FramedNode"))) (field "bodies" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "FramedNode")))) (field "done" (TyCon "Int")) (field "invalid" (TyCon "Int"))))) ())
(DTypeSig false "jump" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "jump" ((PVar "env") (PVar "label")) (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "label"))))))
(DTypeSig false "label" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "label" ((PVar "env") (PVar "target")) (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EVar "Label") (EVar "target"))))
(DData Private "HeadTest" () ((variant "HeadTest" (ConNamed (field "opcode" (TyCon "Int")) (field "operands" (TyApp (TyCon "List") (TyCon "Int"))) (field "arity" (TyCon "Int"))))) ())
(DTypeSig false "literalHead" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Lit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "HeadTest")))))
(DFunDef false "literalHead" (PWild (PCon "LUnit")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 26))) (EListLit)) (ELit (LInt 0)))))
(DFunDef false "literalHead" ((PVar "env") (PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EVar "value"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 22))) (EListLit (EVar "index"))) (ELit (LInt 0)))))))
(DTypeSig false "headTest" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "CHead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "HeadTest")))))
(DFunDef false "headTest" ((PVar "env") (PCon "HLit" (PVar "value"))) (EApp (EApp (EVar "literalHead") (EVar "env")) (EVar "value")))
(DFunDef false "headTest" (PWild (PCon "HUnit")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 26))) (EListLit)) (ELit (LInt 0)))))
(DFunDef false "headTest" (PWild (PCon "HNil")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 25))) (EListLit)) (ELit (LInt 0)))))
(DFunDef false "headTest" (PWild (PCon "HCons")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 24))) (EListLit)) (ELit (LInt 2)))))
(DFunDef false "headTest" ((PVar "env") (PCon "HTuple" (PVar "arity"))) (EIf (EBinOp "<" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "negative tuple head arity"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 23))) (EListLit (EVar "arity"))) (EVar "arity")))))
(DFunDef false "headTest" ((PVar "env") (PCon "HCon" (PVar "name") (PVar "arity"))) (EMatch (EApp (EApp (EVar "constructorInfo") (EFieldAccess (EVar "env") "state")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "expected"))) ((GBool (EBinOp "==" (EVar "arity") (EVar "expected")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 21))) (EListLit (EVar "constant"))) (EVar "arity")))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision constructor arity disagrees with its declaration")))) (arm (PCon "None") () (EMatch (ETuple (EApp (EVar "namedRuntimeCtor") (EVar "name")) (EVar "arity")) (arm (PTuple (PCon "Some" (PCon "RuntimeTrue")) (PLit (LInt 0))) () (EApp (EApp (EVar "literalHead") (EVar "env")) (EApp (EVar "LBool") (EVar "True")))) (arm (PTuple (PCon "Some" (PCon "RuntimeFalse")) (PLit (LInt 0))) () (EApp (EApp (EVar "literalHead") (EVar "env")) (EApp (EVar "LBool") (EVar "False")))) (arm (PTuple (PCon "Some" (PCon "RuntimeNil")) (PLit (LInt 0))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 25))) (EListLit)) (ELit (LInt 0))))) (arm (PTuple (PCon "Some" (PCon "RuntimeCons")) (PLit (LInt 2))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 24))) (EListLit)) (ELit (LInt 2))))) (arm PWild () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision constructor has no supported identity"))))))))
(DTypeSig false "headOwner" (TyFun (TyCon "CHead") (TyCon "String")))
(DFunDef false "headOwner" ((PCon "HCon" (PVar "name") PWild)) (EVar "name"))
(DFunDef false "headOwner" (PWild) (ELit (LString "")))
(DTypeSig false "fields" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "CHead") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "fields" ((PVar "env") (PVar "input") (PVar "head") (PVar "arity")) (ELetGroup ((lgb "go" (clause ((PVar "ordinal")) (EIf (EBinOp ">=" (EVar "ordinal") (EVar "arity")) (EListLit) (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshSlot") (EFieldAccess (EVar "env") "output"))) (DoLet false false (PTuple (PVar "opcode") (PVar "operands")) (EApp (EApp (EVar "fieldRead") (EApp (EVar "headOwner") (EVar "head"))) (EVar "ordinal"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EVar "operands"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 2))) (EListLit (EVar "slot")))) (DoExpr (EBinOp "::" (EVar "slot") (EApp (EVar "go") (EBinOp "+" (EVar "ordinal") (ELit (LInt 1))))))))))) (EVar "go")))
(DTypeSig false "bindPattern" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "bindPattern" ((PVar "env") (PVar "arm") (PVar "guard") (PVar "pattern") (PVar "failed")) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "arm") (EVar "guard"))) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "missing match binder frame")))) (arm (PCon "Some" (PVar "bindings")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitPattern") (EFieldAccess (EVar "env") "state")) (EFieldAccess (EVar "env") "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed")))))
(DTypeSig false "armPattern" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "armPattern" ((PVar "env") (PVar "arm") (PVar "pattern") (PVar "failed") (PVar "proven")) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "arm") (EUnOp "-" (ELit (LInt 1))))) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "missing match binder frame")))) (arm (PCon "Some" (PVar "bindings")) () (EIf (EVar "proven") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProven") (EFieldAccess (EVar "env") "state")) (EFieldAccess (EVar "env") "output")) (EFieldAccess (EVar "env") "subject")) (EVar "pattern")) (EVar "bindings")) (EVar "failed")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitParameter") (EFieldAccess (EVar "env") "state")) (EFieldAccess (EVar "env") "output")) (EFieldAccess (EVar "env") "subject")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))))))
(DTypeSig false "emitGuards" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitGuards" ((PVar "emitValue") (PVar "env") (PVar "arm") (PVar "failed")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "index") (PCons (PVar "guard") (PVar "rest"))) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "arm") (EVar "index"))) (EFieldAccess (EVar "env") "guards")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "missing guard frame")))) (arm (PCon "Some" (PVar "node")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "emitValue") (EVar "node"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "guard") (arm (PCon "CGBool" PWild) () (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "failed"))))))) (arm (PCon "CGBind" (PVar "pattern") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "bindPattern") (EVar "env")) (EVar "arm")) (EVar "index")) (EVar "pattern")) (EVar "failed"))))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest"))))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "emitArm" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitArm" ((PVar "emitValue") (PVar "env") (PVar "index") (PVar "failed") (PVar "guarded")) (EMatch (EApp (EApp (EVar "M.get") (EVar "index")) (EFieldAccess (EVar "env") "arms")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision arm index is out of range")))) (arm (PCon "Some" (PVar "arm")) () (EBlock (DoLet false false (PTuple (PVar "pattern") (PVar "guards") (PVar "owner")) (EMatch (EVar "arm") (arm (PCon "CArm" (PVar "pattern") (PVar "guards") PWild) () (ETuple (EVar "pattern") (EVar "guards") (EVar "index"))) (arm (PCon "CArmAlt" (PVar "pattern") (PVar "guards") (PVar "owner")) () (ETuple (EVar "pattern") (EVar "guards") (EVar "owner"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "guarded")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "guards")))) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "unguarded decision leaf selects guarded arm"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "owner")) (EFieldAccess (EVar "env") "bodies")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision arm has no body owner")))) (arm (PCon "Some" (PTuple (PVar "target") PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "armPattern") (EVar "env")) (EVar "index")) (EVar "pattern")) (EVar "failed")) (EApp (EVar "not") (EVar "guarded")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitGuards") (EVar "emitValue")) (EVar "env")) (EVar "index")) (EVar "failed")) (EVar "guards"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "jump") (EVar "env")) (EVar "target")))))))))))))))
(DTypeSig false "emitTree" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "CTree") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitTree" ((PVar "emitValue") (PVar "env") (PVar "columns")) (ELetGroup ((lgb "trap" (clause ((PVar "opcode") (PVar "location")) (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EListLit (EApp (EApp (EVar "sourceSite") (EFieldAccess (EVar "env") "state")) (EVar "location")))))) (lgb "go" (clause ((PCon "CTFail" (PCon "NoArm" (PVar "location")))) (EApp (EVar "Ok") (EApp (EApp (EVar "trap") (ELit (LInt 27))) (EVar "location")))) (clause ((PCon "CTFail" (PCon "LetRefuted" (PVar "location")))) (EApp (EVar "Ok") (EApp (EApp (EVar "trap") (ELit (LInt 28))) (EVar "location")))) (clause ((PCon "CTFail" (PCon "VariantMiss" (PVar "location") (PVar "constructor")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EApp (EVar "LString") (EVar "constructor")))) (ELam ((PVar "index")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 0))) (EListLit (EVar "index"))) (EApp (EVar "Ok") (EApp (EApp (EVar "trap") (ELit (LInt 108))) (EVar "location"))))))) (clause ((PCon "CTLeaf" (PVar "index"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitArm") (EVar "emitValue")) (EVar "env")) (EVar "index")) (EFieldAccess (EVar "env") "invalid")) (EVar "False"))) (clause ((PCon "CTGuard" (PVar "index") (PVar "fallback"))) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitArm") (EVar "emitValue")) (EVar "env")) (EVar "index")) (EVar "failed")) (EVar "True"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "label") (EVar "env")) (EVar "failed")) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EVar "columns")) (EVar "fallback"))))))) (clause ((PCon "CTDrop" (PVar "subtree"))) (EMatch (EVar "columns") (arm (PList) () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision drop has no focus column")))) (arm (PCons PWild (PVar "rest")) () (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EVar "rest")) (EVar "subtree"))))) (clause ((PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EMatch (EVar "columns") (arm (PList) () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision switch has no focus column")))) (arm (PCons (PVar "input") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitBranches") (EVar "emitValue")) (EVar "env")) (EVar "input")) (EVar "rest")) (EVar "branches"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EVar "rest")) (EVar "fallback"))))))))) (EVar "go")))
(DTypeSig false "emitBranches" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitBranches" ((PVar "emitValue") (PVar "env") (PVar "input") (PVar "rest")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PCon "CTBranch" (PVar "head") (PVar "subtree")) (PVar "branches"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "headTest") (EVar "env")) (EVar "head"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "HeadTest" (PVar "opcode") (PVar "operands") (PVar "arity")) () (ELet false (PVar "next") (EApp (EVar "freshLabel") (EFieldAccess (EVar "env") "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EVar "operands")) (ELet false PWild (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "next"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "enterFields") (EVar "head")) (ELit (LInt 0))) (EVar "arity")) (EVar "subtree"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "label") (EVar "env")) (EVar "next")) (EApp (EVar "go") (EVar "branches"))))))))))))))) (lgb "enterFields" (clause (PWild (PVar "ordinal") (PVar "arity") (PVar "tree")) (EIf (EBinOp ">=" (EVar "ordinal") (EVar "arity")) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EVar "rest")) (EVar "tree")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "head") (PVar "ordinal") (PVar "arity") (PCon "CTDrop" (PVar "subtree"))) (EApp (EApp (EApp (EApp (EVar "enterFields") (EVar "head")) (EBinOp "+" (EVar "ordinal") (ELit (LInt 1)))) (EVar "arity")) (EVar "subtree"))) (clause (PWild PWild PWild (PAs "tree" (POr (PCon "CTFail" PWild) (PCon "CTLeaf" PWild)))) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EListLit)) (EVar "tree"))) (clause ((PVar "head") (PVar "ordinal") (PVar "arity") (PVar "tree")) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "fields") (EVar "env")) (EVar "input")) (EVar "head")) (EVar "arity")) (EVar "ordinal")) (EVar "rest"))) (EVar "tree"))))) (EVar "go")))
(DTypeSig false "indexBindings" (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "SlotBinding")))))
(DFunDef false "indexBindings" ((PVar "node")) (ELetGroup ((lgb "add" (clause ((PVar "out") (PTuple (PCon "ArmPattern" (PVar "arm")) (PVar "bindings"))) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "arm") (EUnOp "-" (ELit (LInt 1))))) (EVar "bindings")) (EVar "out"))) (clause ((PVar "out") (PTuple (PCon "GuardSite" (PVar "arm") (PVar "guard")) (PVar "bindings"))) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "arm") (EVar "guard"))) (EVar "bindings")) (EVar "out"))) (clause ((PVar "out") PWild) (EVar "out")))) (EApp (EApp (EApp (EVar "fold") (EVar "add")) (EVar "empty")) (EFieldAccess (EVar "node") "bindings"))))
(DTypeSig false "indexChildren" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyTuple (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "FramedNode")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "FramedNode")))))))
(DFunDef false "indexChildren" ((PVar "output") (PVar "node")) (ELetGroup ((lgb "add" (clause ((PTuple (PVar "guards") (PVar "bodies")) (PTuple (PCon "ArmGuard" (PVar "arm") (PVar "guard")) (PVar "node"))) (ETuple (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "arm") (EVar "guard"))) (EVar "node")) (EVar "guards")) (EVar "bodies"))) (clause ((PTuple (PVar "guards") (PVar "bodies")) (PTuple (PCon "ArmBody" (PVar "arm")) (PVar "node"))) (ETuple (EVar "guards") (EApp (EApp (EApp (EVar "M.insert") (EVar "arm")) (ETuple (EApp (EVar "freshLabel") (EVar "output")) (EVar "node"))) (EVar "bodies")))) (clause ((PVar "out") PWild) (EVar "out")))) (EApp (EApp (EApp (EVar "fold") (EVar "add")) (ETuple (EVar "empty") (EVar "empty"))) (EFieldAccess (EVar "node") "children"))))
(DTypeSig false "indexArms" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CArm"))))
(DFunDef false "indexArms" ((PVar "arms")) (ELetGroup ((lgb "go" (clause (PWild (PVar "out") (PList)) (EVar "out")) (clause ((PVar "index") (PVar "out") (PCons (PVar "arm") (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "M.insert") (EVar "index")) (EVar "arm")) (EVar "out"))) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "empty")) (EVar "arms"))))
(DTypeSig false "emitBodies" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitBodies" ((PVar "emitValue") (PVar "env")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple (PVar "target") (PVar "node")) (PVar "rest"))) (ELet false PWild (EApp (EApp (EVar "label") (EVar "env")) (EVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "emitValue") (EVar "node"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "jump") (EVar "env")) (EFieldAccess (EVar "env") "done")) (EApp (EVar "go") (EVar "rest"))))))))) (EVar "go")))
(DTypeSig true "emitDecision" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "emitDecision" ((PVar "emitValue") (PVar "state") (PVar "output") (PVar "node") (PVar "arms") (PVar "tree")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionWith") (EVar "emitValue")) (EVar "emitValue")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms")) (EVar "tree")))
(DTypeSig true "emitDecisionWith" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitDecisionWith" ((PVar "emitValue") (PVar "emitBody") (PVar "state") (PVar "output") (PVar "node") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "subject") (EApp (EVar "subjectSlot") (EVar "output"))) (DoLet false false (PTuple (PVar "guards") (PVar "bodies")) (EApp (EApp (EVar "indexChildren") (EVar "output")) (EVar "node"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "MatchEmit") (EVar "state")) (EVar "output")) (EVar "subject")) (EApp (EVar "indexArms") (EVar "arms"))) (EApp (EVar "indexBindings") (EVar "node"))) (EVar "guards")) (EVar "bodies")) (EApp (EVar "freshLabel") (EVar "output"))) (EApp (EVar "freshLabel") (EVar "output")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EListLit (EVar "subject"))) (EVar "tree"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitBodies") (EVar "emitBody")) (EVar "env")) (EApp (EVar "M.values") (EVar "bodies")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "label") (EVar "env")) (EFieldAccess (EVar "env") "invalid")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 27))) (EListLit (ELit (LInt 0)))) (EApp (EVar "Ok") (EApp (EApp (EVar "label") (EVar "env")) (EFieldAccess (EVar "env") "done"))))))))))))
(DTypeSig false "subjectSlot" (TyFun (TyCon "FunctionEmit") (TyCon "Int")))
(DFunDef false "subjectSlot" ((PVar "output")) (EMatch (EUnOp "!" (EFieldAccess (EVar "output") "code")) (arm (PCons (PCon "Emit" (PLit (LInt 1)) (PList (PCon "Immediate" (PVar "local")))) (PVar "before")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "output") "code")) (EVar "before"))) (DoExpr (EVar "local")))) (arm PWild () (EBlock (DoLet false false (PVar "subject") (EApp (EVar "freshSlot") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "subject")))) (DoExpr (EVar "subject"))))))
(DTypeSig true "emitOrdered" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitOrdered" ((PVar "emitValue") (PVar "state") (PVar "output") (PVar "node") (PVar "arms")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecision") (EVar "emitValue")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms")) (EApp (EApp (EVar "chain") (ELit (LInt 0))) (EVar "arms"))))) (lgb "chain" (clause (PWild (PList)) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc")))) (clause ((PVar "index") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "CTGuard") (EVar "index")) (EApp (EApp (EVar "chain") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EVar "start") (ELit LUnit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "FunctionEmit" false) (mem "EmitFault" false) (mem "failure" false) (mem "instruction" false) (mem "write" false) (mem "freshSlot" false) (mem "freshLabel" false) (mem "literal" false) (mem "sourceSite" false))))
(DUse false (UseGroup ("backend" "bc_emit_pattern") ((mem "emitParameter" false) (mem "emitPattern" false) (mem "emitProven" false))))
(DUse false (UseGroup ("backend" "bc_emit_data") ((mem "constructorInfo" false) (mem "fieldRead" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "SlotBinding" false) (mem "ChildRole" true) (mem "BindingSite" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" false) (mem "Lit" true) (mem "noDeclLoc" false))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeCtorId" true) (mem "namedRuntimeCtor" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CArm" true) (mem "CGuard" true) (mem "CTree" true) (mem "CTBranch" true) (mem "CHead" true) (mem "FailSite" true))))
(DUse false (UseAlias ("map") "M"))
(DData Private "MatchEmit" () ((variant "MatchEmit" (ConNamed (field "state" (TyCon "EmitState")) (field "output" (TyCon "FunctionEmit")) (field "subject" (TyCon "Int")) (field "arms" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CArm"))) (field "bindings" (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "SlotBinding")))) (field "guards" (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "FramedNode"))) (field "bodies" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "FramedNode")))) (field "done" (TyCon "Int")) (field "invalid" (TyCon "Int"))))) ())
(DTypeSig false "jump" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "jump" ((PVar "env") (PVar "label")) (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "label"))))))
(DTypeSig false "label" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "label" ((PVar "env") (PVar "target")) (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EVar "Label") (EVar "target"))))
(DData Private "HeadTest" () ((variant "HeadTest" (ConNamed (field "opcode" (TyCon "Int")) (field "operands" (TyApp (TyCon "List") (TyCon "Int"))) (field "arity" (TyCon "Int"))))) ())
(DTypeSig false "literalHead" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Lit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "HeadTest")))))
(DFunDef false "literalHead" (PWild (PCon "LUnit")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 26))) (EListLit)) (ELit (LInt 0)))))
(DFunDef false "literalHead" ((PVar "env") (PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EVar "value"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 22))) (EListLit (EMethodRef "index"))) (ELit (LInt 0)))))))
(DTypeSig false "headTest" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "CHead") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "HeadTest")))))
(DFunDef false "headTest" ((PVar "env") (PCon "HLit" (PVar "value"))) (EApp (EApp (EVar "literalHead") (EVar "env")) (EVar "value")))
(DFunDef false "headTest" (PWild (PCon "HUnit")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 26))) (EListLit)) (ELit (LInt 0)))))
(DFunDef false "headTest" (PWild (PCon "HNil")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 25))) (EListLit)) (ELit (LInt 0)))))
(DFunDef false "headTest" (PWild (PCon "HCons")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 24))) (EListLit)) (ELit (LInt 2)))))
(DFunDef false "headTest" ((PVar "env") (PCon "HTuple" (PVar "arity"))) (EIf (EBinOp "<" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "negative tuple head arity"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 23))) (EListLit (EVar "arity"))) (EVar "arity")))))
(DFunDef false "headTest" ((PVar "env") (PCon "HCon" (PVar "name") (PVar "arity"))) (EMatch (EApp (EApp (EVar "constructorInfo") (EFieldAccess (EVar "env") "state")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "expected"))) ((GBool (EBinOp "==" (EVar "arity") (EVar "expected")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 21))) (EListLit (EVar "constant"))) (EVar "arity")))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision constructor arity disagrees with its declaration")))) (arm (PCon "None") () (EMatch (ETuple (EApp (EVar "namedRuntimeCtor") (EVar "name")) (EVar "arity")) (arm (PTuple (PCon "Some" (PCon "RuntimeTrue")) (PLit (LInt 0))) () (EApp (EApp (EVar "literalHead") (EVar "env")) (EApp (EVar "LBool") (EVar "True")))) (arm (PTuple (PCon "Some" (PCon "RuntimeFalse")) (PLit (LInt 0))) () (EApp (EApp (EVar "literalHead") (EVar "env")) (EApp (EVar "LBool") (EVar "False")))) (arm (PTuple (PCon "Some" (PCon "RuntimeNil")) (PLit (LInt 0))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 25))) (EListLit)) (ELit (LInt 0))))) (arm (PTuple (PCon "Some" (PCon "RuntimeCons")) (PLit (LInt 2))) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "HeadTest") (ELit (LInt 24))) (EListLit)) (ELit (LInt 2))))) (arm PWild () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision constructor has no supported identity"))))))))
(DTypeSig false "headOwner" (TyFun (TyCon "CHead") (TyCon "String")))
(DFunDef false "headOwner" ((PCon "HCon" (PVar "name") PWild)) (EVar "name"))
(DFunDef false "headOwner" (PWild) (ELit (LString "")))
(DTypeSig false "fields" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "CHead") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "fields" ((PVar "env") (PVar "input") (PVar "head") (PVar "arity")) (ELetGroup ((lgb "go" (clause ((PVar "ordinal")) (EIf (EBinOp ">=" (EVar "ordinal") (EVar "arity")) (EListLit) (EBlock (DoLet false false (PVar "slot") (EApp (EVar "freshSlot") (EFieldAccess (EVar "env") "output"))) (DoLet false false (PTuple (PVar "opcode") (PVar "operands")) (EApp (EApp (EVar "fieldRead") (EApp (EVar "headOwner") (EVar "head"))) (EVar "ordinal"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EVar "operands"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 2))) (EListLit (EVar "slot")))) (DoExpr (EBinOp "::" (EVar "slot") (EApp (EVar "go") (EBinOp "+" (EVar "ordinal") (ELit (LInt 1))))))))))) (EVar "go")))
(DTypeSig false "bindPattern" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "bindPattern" ((PVar "env") (PVar "arm") (PVar "guard") (PVar "pattern") (PVar "failed")) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "arm") (EDictApp "guard"))) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "missing match binder frame")))) (arm (PCon "Some" (PVar "bindings")) () (EApp (EApp (EApp (EApp (EApp (EVar "emitPattern") (EFieldAccess (EVar "env") "state")) (EFieldAccess (EVar "env") "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed")))))
(DTypeSig false "armPattern" (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "armPattern" ((PVar "env") (PVar "arm") (PVar "pattern") (PVar "failed") (PVar "proven")) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "arm") (EUnOp "-" (ELit (LInt 1))))) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "missing match binder frame")))) (arm (PCon "Some" (PVar "bindings")) () (EIf (EVar "proven") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitProven") (EFieldAccess (EVar "env") "state")) (EFieldAccess (EVar "env") "output")) (EFieldAccess (EVar "env") "subject")) (EVar "pattern")) (EVar "bindings")) (EVar "failed")) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitParameter") (EFieldAccess (EVar "env") "state")) (EFieldAccess (EVar "env") "output")) (EFieldAccess (EVar "env") "subject")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))))))
(DTypeSig false "emitGuards" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "CGuard")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitGuards" ((PVar "emitValue") (PVar "env") (PVar "arm") (PVar "failed")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "index") (PCons (PVar "guard") (PVar "rest"))) (EMatch (EApp (EApp (EVar "M.get") (ETuple (EVar "arm") (EMethodRef "index"))) (EFieldAccess (EVar "env") "guards")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "missing guard frame")))) (arm (PCon "Some" (PVar "node")) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "emitValue") (EVar "node"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EDictApp "guard") (arm (PCon "CGBool" PWild) () (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "failed"))))))) (arm (PCon "CGBind" (PVar "pattern") PWild) () (EApp (EApp (EApp (EApp (EApp (EVar "bindPattern") (EVar "env")) (EVar "arm")) (EMethodRef "index")) (EVar "pattern")) (EVar "failed"))))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest"))))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "emitArm" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitArm" ((PVar "emitValue") (PVar "env") (PVar "index") (PVar "failed") (PVar "guarded")) (EMatch (EApp (EApp (EVar "M.get") (EMethodRef "index")) (EFieldAccess (EVar "env") "arms")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision arm index is out of range")))) (arm (PCon "Some" (PVar "arm")) () (EBlock (DoLet false false (PTuple (PVar "pattern") (PVar "guards") (PVar "owner")) (EMatch (EVar "arm") (arm (PCon "CArm" (PVar "pattern") (PVar "guards") PWild) () (ETuple (EVar "pattern") (EVar "guards") (EMethodRef "index"))) (arm (PCon "CArmAlt" (PVar "pattern") (PVar "guards") (PVar "owner")) () (ETuple (EVar "pattern") (EVar "guards") (EVar "owner"))))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "not") (EVar "guarded")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "guards")))) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "unguarded decision leaf selects guarded arm"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "owner")) (EFieldAccess (EVar "env") "bodies")) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision arm has no body owner")))) (arm (PCon "Some" (PTuple (PVar "target") PWild)) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "armPattern") (EVar "env")) (EMethodRef "index")) (EVar "pattern")) (EVar "failed")) (EApp (EVar "not") (EVar "guarded")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitGuards") (EVar "emitValue")) (EVar "env")) (EMethodRef "index")) (EVar "failed")) (EVar "guards"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "jump") (EVar "env")) (EVar "target")))))))))))))))
(DTypeSig false "emitTree" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyCon "CTree") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "emitTree" ((PVar "emitValue") (PVar "env") (PVar "columns")) (ELetGroup ((lgb "trap" (clause ((PVar "opcode") (PVar "location")) (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EListLit (EApp (EApp (EVar "sourceSite") (EFieldAccess (EVar "env") "state")) (EVar "location")))))) (lgb "go" (clause ((PCon "CTFail" (PCon "NoArm" (PVar "location")))) (EApp (EVar "Ok") (EApp (EApp (EVar "trap") (ELit (LInt 27))) (EVar "location")))) (clause ((PCon "CTFail" (PCon "LetRefuted" (PVar "location")))) (EApp (EVar "Ok") (EApp (EApp (EVar "trap") (ELit (LInt 28))) (EVar "location")))) (clause ((PCon "CTFail" (PCon "VariantMiss" (PVar "location") (PVar "constructor")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EApp (EVar "LString") (EVar "constructor")))) (ELam ((PVar "index")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 0))) (EListLit (EMethodRef "index"))) (EApp (EVar "Ok") (EApp (EApp (EVar "trap") (ELit (LInt 108))) (EVar "location"))))))) (clause ((PCon "CTLeaf" (PVar "index"))) (EApp (EApp (EApp (EApp (EApp (EVar "emitArm") (EVar "emitValue")) (EVar "env")) (EMethodRef "index")) (EFieldAccess (EVar "env") "invalid")) (EVar "False"))) (clause ((PCon "CTGuard" (PVar "index") (PVar "fallback"))) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitArm") (EVar "emitValue")) (EVar "env")) (EMethodRef "index")) (EVar "failed")) (EVar "True"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "label") (EVar "env")) (EVar "failed")) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EVar "columns")) (EVar "fallback"))))))) (clause ((PCon "CTDrop" (PVar "subtree"))) (EMatch (EVar "columns") (arm (PList) () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision drop has no focus column")))) (arm (PCons PWild (PVar "rest")) () (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EVar "rest")) (EVar "subtree"))))) (clause ((PCon "CTSwitch" (PVar "branches") (PVar "fallback"))) (EMatch (EVar "columns") (arm (PList) () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "decision switch has no focus column")))) (arm (PCons (PVar "input") (PVar "rest")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitBranches") (EVar "emitValue")) (EVar "env")) (EVar "input")) (EVar "rest")) (EVar "branches"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EVar "rest")) (EVar "fallback"))))))))) (EVar "go")))
(DTypeSig false "emitBranches" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyFun (TyApp (TyCon "List") (TyCon "CTBranch")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitBranches" ((PVar "emitValue") (PVar "env") (PVar "input") (PVar "rest")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PCon "CTBranch" (PVar "head") (PVar "subtree")) (PVar "branches"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "headTest") (EVar "env")) (EVar "head"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "HeadTest" (PVar "opcode") (PVar "operands") (PVar "arity")) () (ELet false (PVar "next") (EApp (EVar "freshLabel") (EFieldAccess (EVar "env") "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EVar "operands")) (ELet false PWild (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "next"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "enterFields") (EVar "head")) (ELit (LInt 0))) (EVar "arity")) (EVar "subtree"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "label") (EVar "env")) (EVar "next")) (EApp (EVar "go") (EVar "branches"))))))))))))))) (lgb "enterFields" (clause (PWild (PVar "ordinal") (PVar "arity") (PVar "tree")) (EIf (EBinOp ">=" (EVar "ordinal") (EVar "arity")) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EVar "rest")) (EVar "tree")) (EApp (EVar "$fallthrough") (ELit LUnit)))) (clause ((PVar "head") (PVar "ordinal") (PVar "arity") (PCon "CTDrop" (PVar "subtree"))) (EApp (EApp (EApp (EApp (EVar "enterFields") (EVar "head")) (EBinOp "+" (EVar "ordinal") (ELit (LInt 1)))) (EVar "arity")) (EVar "subtree"))) (clause (PWild PWild PWild (PAs "tree" (POr (PCon "CTFail" PWild) (PCon "CTLeaf" PWild)))) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EListLit)) (EVar "tree"))) (clause ((PVar "head") (PVar "ordinal") (PVar "arity") (PVar "tree")) (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EBinOp "++" (EApp (EApp (EApp (EApp (EApp (EVar "fields") (EVar "env")) (EVar "input")) (EVar "head")) (EVar "arity")) (EVar "ordinal")) (EVar "rest"))) (EVar "tree"))))) (EVar "go")))
(DTypeSig false "indexBindings" (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyCon "SlotBinding")))))
(DFunDef false "indexBindings" ((PVar "node")) (ELetGroup ((lgb "add" (clause ((PVar "out") (PTuple (PCon "ArmPattern" (PVar "arm")) (PVar "bindings"))) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "arm") (EUnOp "-" (ELit (LInt 1))))) (EVar "bindings")) (EVar "out"))) (clause ((PVar "out") (PTuple (PCon "GuardSite" (PVar "arm") (PVar "guard")) (PVar "bindings"))) (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "arm") (EDictApp "guard"))) (EVar "bindings")) (EVar "out"))) (clause ((PVar "out") PWild) (EVar "out")))) (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "add")) (EMethodRef "empty")) (EFieldAccess (EVar "node") "bindings"))))
(DTypeSig false "indexChildren" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyTuple (TyApp (TyApp (TyCon "M.Map") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "FramedNode")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "FramedNode")))))))
(DFunDef false "indexChildren" ((PVar "output") (PVar "node")) (ELetGroup ((lgb "add" (clause ((PTuple (PVar "guards") (PVar "bodies")) (PTuple (PCon "ArmGuard" (PVar "arm") (PVar "guard")) (PVar "node"))) (ETuple (EApp (EApp (EApp (EVar "M.insert") (ETuple (EVar "arm") (EDictApp "guard"))) (EVar "node")) (EVar "guards")) (EVar "bodies"))) (clause ((PTuple (PVar "guards") (PVar "bodies")) (PTuple (PCon "ArmBody" (PVar "arm")) (PVar "node"))) (ETuple (EVar "guards") (EApp (EApp (EApp (EVar "M.insert") (EVar "arm")) (ETuple (EApp (EVar "freshLabel") (EVar "output")) (EVar "node"))) (EVar "bodies")))) (clause ((PVar "out") PWild) (EVar "out")))) (EApp (EApp (EApp (EMethodRef "fold") (EMethodRef "add")) (ETuple (EMethodRef "empty") (EMethodRef "empty"))) (EFieldAccess (EVar "node") "children"))))
(DTypeSig false "indexArms" (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "CArm"))))
(DFunDef false "indexArms" ((PVar "arms")) (ELetGroup ((lgb "go" (clause (PWild (PVar "out") (PList)) (EVar "out")) (clause ((PVar "index") (PVar "out") (PCons (PVar "arm") (PVar "rest"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "M.insert") (EMethodRef "index")) (EVar "arm")) (EVar "out"))) (EVar "rest"))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EMethodRef "empty")) (EVar "arms"))))
(DTypeSig false "emitBodies" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "MatchEmit") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "FramedNode"))) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitBodies" ((PVar "emitValue") (PVar "env")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCons (PTuple (PVar "target") (PVar "node")) (PVar "rest"))) (ELet false PWild (EApp (EApp (EVar "label") (EVar "env")) (EVar "target")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "emitValue") (EVar "node"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "jump") (EVar "env")) (EFieldAccess (EVar "env") "done")) (EApp (EVar "go") (EVar "rest"))))))))) (EVar "go")))
(DTypeSig true "emitDecision" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "emitDecision" ((PVar "emitValue") (PVar "state") (PVar "output") (PVar "node") (PVar "arms") (PVar "tree")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionWith") (EVar "emitValue")) (EVar "emitValue")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms")) (EVar "tree")))
(DTypeSig true "emitDecisionWith" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyFun (TyCon "CTree") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitDecisionWith" ((PVar "emitValue") (PVar "emitBody") (PVar "state") (PVar "output") (PVar "node") (PVar "arms") (PVar "tree")) (EBlock (DoLet false false (PVar "subject") (EApp (EVar "subjectSlot") (EVar "output"))) (DoLet false false (PTuple (PVar "guards") (PVar "bodies")) (EApp (EApp (EVar "indexChildren") (EVar "output")) (EVar "node"))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "MatchEmit") (EVar "state")) (EVar "output")) (EVar "subject")) (EApp (EVar "indexArms") (EVar "arms"))) (EApp (EVar "indexBindings") (EVar "node"))) (EVar "guards")) (EVar "bodies")) (EApp (EVar "freshLabel") (EVar "output"))) (EApp (EVar "freshLabel") (EVar "output")))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "emitTree") (EVar "emitValue")) (EVar "env")) (EListLit (EVar "subject"))) (EVar "tree"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "emitBodies") (EVar "emitBody")) (EVar "env")) (EApp (EVar "M.values") (EVar "bodies")))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "label") (EVar "env")) (EFieldAccess (EVar "env") "invalid")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 27))) (EListLit (ELit (LInt 0)))) (EApp (EVar "Ok") (EApp (EApp (EVar "label") (EVar "env")) (EFieldAccess (EVar "env") "done"))))))))))))
(DTypeSig false "subjectSlot" (TyFun (TyCon "FunctionEmit") (TyCon "Int")))
(DFunDef false "subjectSlot" ((PVar "output")) (EMatch (EUnOp "!" (EFieldAccess (EVar "output") "code")) (arm (PCons (PCon "Emit" (PLit (LInt 1)) (PList (PCon "Immediate" (PVar "local")))) (PVar "before")) () (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "output") "code")) (EVar "before"))) (DoExpr (EVar "local")))) (arm PWild () (EBlock (DoLet false false (PVar "subject") (EApp (EVar "freshSlot") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "subject")))) (DoExpr (EVar "subject"))))))
(DTypeSig true "emitOrdered" (TyFun (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "CArm")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitOrdered" ((PVar "emitValue") (PVar "state") (PVar "output") (PVar "node") (PVar "arms")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecision") (EVar "emitValue")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms")) (EApp (EApp (EVar "chain") (ELit (LInt 0))) (EVar "arms"))))) (lgb "chain" (clause (PWild (PList)) (EApp (EVar "CTFail") (EApp (EVar "NoArm") (EVar "noDeclLoc")))) (clause ((PVar "index") (PCons PWild (PVar "rest"))) (EApp (EApp (EVar "CTGuard") (EMethodRef "index")) (EApp (EApp (EVar "chain") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")))))) (EApp (EVar "start") (ELit LUnit))))
