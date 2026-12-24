# META
source_lines=202
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.*
import backend.bc_frames.{
  FramedNode, FramedClause, FunctionFrame, FrameAccess(..), ChildRole(..),
  BindingSite(..)
}
import backend.bc_emit_pattern.{emitPattern}
import backend.bc_emit_match.{emitDecisionWith}
import backend.bc_asm.{AsmItem(..), AsmOperand(..)}
import backend.trmc_analysis.{
  SelfRef(..), TrmcVerdicts, isTrmcFn, isTrmcImpl, methodSelf, isSelfSatApp,
  selfFree
}
import backend.bc_emit_impls.{ImplFrame}
import ir.core_ir.{CExpr(..), entryKey, entryMethod}
import map as M
import list.{reverse, zip}

export
listLoopCandidates : TrmcVerdicts ->
  List FunctionUnit ->
  List ImplFrame ->
  M.Map String SelfRef
listLoopCandidates verdict units implementations =
  let functions =
    fold
      (table unit =>
        if isTrmcFn verdict (unit : FunctionUnit).name then
          M.insert unit.name (SelfByVar unit.name) table
        else
          table)
      empty
      units
  fold
    (table info =>
      let method = entryMethod (info : ImplFrame).entry
      let key = entryKey info.entry
      if isTrmcImpl verdict method key then
        M.insert info.owner (methodSelf method key info.patterns) table
      else
        table)
    functions
    implementations

-- This slice supports list cells only. The shared verdict must also hold;
-- unsupported wrappers or user constructors retain ordinary call emission.
export
supportsListFrame : SelfRef -> FunctionFrame -> Bool
supportsListFrame self frame =
  all
    (clause =>
      supportsListLoop self frame.argumentCount (clause : FramedClause).body)
    frame.clauses

supportsListLoop : SelfRef -> Int -> FramedNode -> Bool
supportsListLoop self arity = go
  where
    descend node role = optionOr False (map go (findChild node role))
    go node = match (node : FramedNode).source
      CIf _ _ _ => descend node ThenBranch && descend node ElseBranch
      CLet False _ _ _ => descend node LetBody
      CDecision _ _ _ => all arm node.children
      CBinPrim "::" _ _ _ _ =>
        selfFree self node.source
          || optionOr
            False
            (map (selfCall self arity) (findChild node RightOperand))
      value => selfCall self arity node || selfFree self value
    arm (ArmBody _, node) = go node
    arm _ = True

findChild : FramedNode -> ChildRole -> Option FramedNode
findChild node wanted = go node.children
  where
    go [] = None
    go ((role, value) :: rest) = if role == wanted then Some value else go rest

selfCall : SelfRef -> Int -> FramedNode -> Bool
selfCall self arity node = start ()
  where
    start () = isSelfSatApp self arity node.source && headMatches node
    headMatches node = match (node : FramedNode).source
      CApp _ _ _ => optionOr False (map headMatches (findChild node AppHead))
      _ => match self
        SelfByMethod _ _ _ => True
        SelfByVar name => match node.reads
          read :: _ => read.access == GlobalName name && not read.cell
          [] => False

child : FunctionEmit -> FramedNode -> ChildRole -> Result EmitFault FramedNode
child output node wanted = match findChild node wanted
  Some value => Ok value
  None => failure output "missing list-loop child"

arguments : FramedNode -> List FramedNode -> List FramedNode
arguments node accumulated = match (node : FramedNode).source
  CApp _ _ _ =>
    let args = map snd (filter ((role, _) => role /= AppHead) node.children)
    match filter ((role, _) => role == AppHead) node.children
      [(_, head)] => arguments head (args ++ accumulated)
      _ => accumulated
  _ => accumulated

recur : (FunctionEmit -> FramedNode -> Result EmitFault Unit) ->
  FunctionEmit ->
  Int ->
  FramedNode ->
  Result EmitFault Unit
recur emitValue output loop node = start ()
  where
    start () = do
      let args = arguments node []
      slots <- save args []
      let arity = output.unit.frame.argumentCount
      if length slots > arity then
        failure output "list-loop arguments exceed frame arity"
      else
        each
          ((target, source) =>
            instruction output 1 [source]
            instruction output 2 [target])
          (zip [arity - length slots..arity] slots)
        Ok (write output (Emit 19 [LabelTarget loop]))
    save [] acc = Ok (reverse acc)
    save (value :: rest) acc = do
      emitValue output value
      let slot = freshSlot output
      let _ = instruction output 2 [slot]
      save rest (slot :: acc)

export
emitListTail : (FunctionEmit -> FramedNode -> Result EmitFault Unit) ->
  EmitState ->
  FunctionEmit ->
  SelfRef ->
  Int ->
  Int ->
  FramedNode ->
  Result EmitFault Unit
emitListTail emitValue state output self builder loop = go
  where
    arity = output.unit.frame.argumentCount
    get node role = child output node role
    emitChild node role = do
      value <- get node role
      emitValue output value
    tailChild node role = do
      value <- get node role
      go value
    -- #4901: guard-only captures in where-local functions are lost by native lowering.
    go node = match (node : FramedNode).source
      CIf _ _ _ => do
        emitChild node Condition
        let no = freshLabel output
        let _ = write output (Emit 20 [LabelTarget no])
        tailChild node ThenBranch
        let _ = write output (Label no)
        tailChild node ElseBranch
      CLet False pattern _ _ => do
        emitChild node LetRhs
        bindings <- match node.bindings
          [(PatternSite, names)] => Ok names
          _ => failure output "missing list-loop let bindings"
        let failed = freshLabel output
        emitPattern state output pattern bindings failed
        tailChild node LetBody
        let _ = write output (Label failed)
        Ok (instruction output 28 [0])
      CDecision _ arms tree => do
        emitChild node Scrutinee
        emitDecisionWith (emitValue output) go state output node arms tree
      CBinPrim "::" _ _ _ _ => do
        call <- get node RightOperand
        if selfCall self arity call then do
          value <- get node LeftOperand
          emitValue { output | fallthroughTarget = None } value
          let head = freshSlot output
          let _ = instruction output 2 [head]
          let _ = instruction output 1 [builder]
          let _ = instruction output 1 [head]
          let _ = instruction output 106 []
          recur emitValue { output | fallthroughTarget = None } loop call
        else
          finish node
      _ =>
        if selfCall self arity node then
          recur emitValue output loop node
        else
          finish node
    -- `supportsListLoop` accepted the function, so a leaf with a self-call left in
    -- it is one that it descends and this does not.
    finish node = do
      _ <- if selfFree self node.source then
        Ok ()
      else
        failure output "a self-call is left inside the list loop"
      emitValue output node
      let tail = freshSlot output
      let _ = instruction output 2 [tail]
      let _ = instruction output 1 [builder]
      let _ = instruction output 1 [tail]
      let _ = instruction output 107 []
      Ok (instruction output 35 [])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "FramedClause" false) (mem "FunctionFrame" false) (mem "FrameAccess" true) (mem "ChildRole" true) (mem "BindingSite" true))))
(DUse false (UseGroup ("backend" "bc_emit_pattern") ((mem "emitPattern" false))))
(DUse false (UseGroup ("backend" "bc_emit_match") ((mem "emitDecisionWith" false))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" true) (mem "TrmcVerdicts" false) (mem "isTrmcFn" false) (mem "isTrmcImpl" false) (mem "methodSelf" false) (mem "isSelfSatApp" false) (mem "selfFree" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "ImplFrame" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "entryKey" false) (mem "entryMethod" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DTypeSig true "listLoopCandidates" (TyFun (TyCon "TrmcVerdicts") (TyFun (TyApp (TyCon "List") (TyCon "FunctionUnit")) (TyFun (TyApp (TyCon "List") (TyCon "ImplFrame")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "SelfRef"))))))
(DFunDef false "listLoopCandidates" ((PVar "verdict") (PVar "units") (PVar "implementations")) (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PVar "unit")) (EIf (EApp (EApp (EVar "isTrmcFn") (EVar "verdict")) (EFieldAccess (EAnnot (EVar "unit") (TyCon "FunctionUnit")) "name")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "unit") "name")) (EApp (EVar "SelfByVar") (EFieldAccess (EVar "unit") "name"))) (EVar "table")) (EVar "table")))) (EVar "empty")) (EVar "units"))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "table") (PVar "info")) (EBlock (DoLet false false (PVar "method") (EApp (EVar "entryMethod") (EFieldAccess (EAnnot (EVar "info") (TyCon "ImplFrame")) "entry"))) (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EFieldAccess (EVar "info") "entry"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "isTrmcImpl") (EVar "verdict")) (EVar "method")) (EVar "key")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "info") "owner")) (EApp (EApp (EApp (EVar "methodSelf") (EVar "method")) (EVar "key")) (EFieldAccess (EVar "info") "patterns"))) (EVar "table")) (EVar "table")))))) (EVar "functions")) (EVar "implementations")))))
(DTypeSig true "supportsListFrame" (TyFun (TyCon "SelfRef") (TyFun (TyCon "FunctionFrame") (TyCon "Bool"))))
(DFunDef false "supportsListFrame" ((PVar "self") (PVar "frame")) (EApp (EApp (EVar "all") (ELam ((PVar "clause")) (EApp (EApp (EApp (EVar "supportsListLoop") (EVar "self")) (EFieldAccess (EVar "frame") "argumentCount")) (EFieldAccess (EAnnot (EVar "clause") (TyCon "FramedClause")) "body")))) (EFieldAccess (EVar "frame") "clauses")))
(DTypeSig false "supportsListLoop" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "FramedNode") (TyCon "Bool")))))
(DFunDef false "supportsListLoop" ((PVar "self") (PVar "arity")) (ELetGroup ((lgb "descend" (clause ((PVar "node") (PVar "role")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "map") (EVar "go")) (EApp (EApp (EVar "findChild") (EVar "node")) (EVar "role")))))) (lgb "go" (clause ((PVar "node")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CIf" PWild PWild PWild) () (EBinOp "&&" (EApp (EApp (EVar "descend") (EVar "node")) (EVar "ThenBranch")) (EApp (EApp (EVar "descend") (EVar "node")) (EVar "ElseBranch")))) (arm (PCon "CLet" (PCon "False") PWild PWild PWild) () (EApp (EApp (EVar "descend") (EVar "node")) (EVar "LetBody"))) (arm (PCon "CDecision" PWild PWild PWild) () (EApp (EApp (EVar "all") (EVar "arm")) (EFieldAccess (EVar "node") "children"))) (arm (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild) () (EBinOp "||" (EApp (EApp (EVar "selfFree") (EVar "self")) (EFieldAccess (EVar "node") "source")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "map") (EApp (EApp (EVar "selfCall") (EVar "self")) (EVar "arity"))) (EApp (EApp (EVar "findChild") (EVar "node")) (EVar "RightOperand")))))) (arm (PVar "value") () (EBinOp "||" (EApp (EApp (EApp (EVar "selfCall") (EVar "self")) (EVar "arity")) (EVar "node")) (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "value"))))))) (lgb "arm" (clause ((PTuple (PCon "ArmBody" PWild) (PVar "node"))) (EApp (EVar "go") (EVar "node"))) (clause (PWild) (EVar "True")))) (EVar "go")))
(DTypeSig false "findChild" (TyFun (TyCon "FramedNode") (TyFun (TyCon "ChildRole") (TyApp (TyCon "Option") (TyCon "FramedNode")))))
(DFunDef false "findChild" ((PVar "node") (PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "role") (PVar "value")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "role") (EVar "wanted")) (EApp (EVar "Some") (EVar "value")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EFieldAccess (EVar "node") "children"))))
(DTypeSig false "selfCall" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "FramedNode") (TyCon "Bool")))))
(DFunDef false "selfCall" ((PVar "self") (PVar "arity") (PVar "node")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EBinOp "&&" (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EFieldAccess (EVar "node") "source")) (EApp (EVar "headMatches") (EVar "node"))))) (lgb "headMatches" (clause ((PVar "node")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CApp" PWild PWild PWild) () (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EVar "map") (EVar "headMatches")) (EApp (EApp (EVar "findChild") (EVar "node")) (EVar "AppHead"))))) (arm PWild () (EMatch (EVar "self") (arm (PCon "SelfByMethod" PWild PWild PWild) () (EVar "True")) (arm (PCon "SelfByVar" (PVar "name")) () (EMatch (EFieldAccess (EVar "node") "reads") (arm (PCons (PVar "read") PWild) () (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "read") "access") (EApp (EVar "GlobalName") (EVar "name"))) (EApp (EVar "not") (EFieldAccess (EVar "read") "cell")))) (arm (PList) () (EVar "False")))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig false "child" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "ChildRole") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "FramedNode"))))))
(DFunDef false "child" ((PVar "output") (PVar "node") (PVar "wanted")) (EMatch (EApp (EApp (EVar "findChild") (EVar "node")) (EVar "wanted")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing list-loop child"))))))
(DTypeSig false "arguments" (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "FramedNode")) (TyApp (TyCon "List") (TyCon "FramedNode")))))
(DFunDef false "arguments" ((PVar "node") (PVar "accumulated")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CApp" PWild PWild PWild) () (EBlock (DoLet false false (PVar "args") (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "role") PWild)) (EBinOp "/=" (EVar "role") (EVar "AppHead")))) (EFieldAccess (EVar "node") "children")))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PTuple (PVar "role") PWild)) (EBinOp "==" (EVar "role") (EVar "AppHead")))) (EFieldAccess (EVar "node") "children")) (arm (PList (PTuple PWild (PVar "head"))) () (EApp (EApp (EVar "arguments") (EVar "head")) (EBinOp "++" (EVar "args") (EVar "accumulated")))) (arm PWild () (EVar "accumulated")))))) (arm PWild () (EVar "accumulated"))))
(DTypeSig false "recur" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "recur" ((PVar "emitValue") (PVar "output") (PVar "loop") (PVar "node")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (ELet false (PVar "args") (EApp (EApp (EVar "arguments") (EVar "node")) (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "save") (EVar "args")) (EListLit))) (ELam ((PVar "slots")) (ELet false (PVar "arity") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "argumentCount") (EIf (EBinOp ">" (EApp (EVar "length") (EVar "slots")) (EVar "arity")) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "list-loop arguments exceed frame arity"))) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PTuple (PVar "target") (PVar "source"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "source")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "target"))))))) (EApp (EApp (EVar "zip") (ERangeList (EBinOp "-" (EVar "arity") (EApp (EVar "length") (EVar "slots"))) (EVar "arity") false)) (EVar "slots")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "loop"))))))))))))))) (lgb "save" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc")))) (clause ((PCons (PVar "value") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitValue") (EVar "output")) (EVar "value"))) (ELam (PWild) (ELet false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))) (EApp (EApp (EVar "save") (EVar "rest")) (EBinOp "::" (EVar "slot") (EVar "acc")))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "emitListTail" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitListTail" ((PVar "emitValue") (PVar "state") (PVar "output") (PVar "self") (PVar "builder") (PVar "loop")) (ELetGroup ((lgb "arity" (clause () (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "argumentCount"))) (lgb "get" (clause ((PVar "node") (PVar "role")) (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "role")))) (lgb "emitChild" (clause ((PVar "node") (PVar "role")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "node")) (EVar "role"))) (ELam ((PVar "value")) (EApp (EApp (EVar "emitValue") (EVar "output")) (EVar "value")))))) (lgb "tailChild" (clause ((PVar "node") (PVar "role")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "node")) (EVar "role"))) (ELam ((PVar "value")) (EApp (EVar "go") (EVar "value")))))) (lgb "go" (clause ((PVar "node")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CIf" PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitChild") (EVar "node")) (EVar "Condition"))) (ELam (PWild) (ELet false (PVar "no") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "no"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "tailChild") (EVar "node")) (EVar "ThenBranch"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "no"))) (EApp (EApp (EVar "tailChild") (EVar "node")) (EVar "ElseBranch")))))))))) (arm (PCon "CLet" (PCon "False") (PVar "pattern") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitChild") (EVar "node")) (EVar "LetRhs"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "node") "bindings") (arm (PList (PTuple (PCon "PatternSite") (PVar "names"))) () (EApp (EVar "Ok") (EVar "names"))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing list-loop let bindings")))))) (ELam ((PVar "bindings")) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitPattern") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "tailChild") (EVar "node")) (EVar "LetBody"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "failed"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 28))) (EListLit (ELit (LInt 0)))))))))))))))) (arm (PCon "CDecision" PWild (PVar "arms") (PVar "tree")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitChild") (EVar "node")) (EVar "Scrutinee"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionWith") (EApp (EVar "emitValue") (EVar "output"))) (EVar "go")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms")) (EVar "tree"))))) (arm (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "node")) (EVar "RightOperand"))) (ELam ((PVar "call")) (EIf (EApp (EApp (EApp (EVar "selfCall") (EVar "self")) (EVar "arity")) (EVar "call")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "node")) (EVar "LeftOperand"))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitValue") (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EVar "None"))))) (EVar "value"))) (ELam (PWild) (ELet false (PVar "head") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "head"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "builder"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "head"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 106))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "recur") (EVar "emitValue")) (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EVar "None"))))) (EVar "loop")) (EVar "call"))))))))))) (EApp (EVar "finish") (EVar "node")))))) (arm PWild () (EIf (EApp (EApp (EApp (EVar "selfCall") (EVar "self")) (EVar "arity")) (EVar "node")) (EApp (EApp (EApp (EApp (EVar "recur") (EVar "emitValue")) (EVar "output")) (EVar "loop")) (EVar "node")) (EApp (EVar "finish") (EVar "node"))))))) (lgb "finish" (clause ((PVar "node")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "selfFree") (EVar "self")) (EFieldAccess (EVar "node") "source")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "a self-call is left inside the list loop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitValue") (EVar "output")) (EVar "node"))) (ELam (PWild) (ELet false (PVar "tail") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "tail"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "builder"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "tail"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 107))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 35))) (EListLit))))))))))))))) (EVar "go")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseWild ("backend" "bc_emit_state")))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "FramedClause" false) (mem "FunctionFrame" false) (mem "FrameAccess" true) (mem "ChildRole" true) (mem "BindingSite" true))))
(DUse false (UseGroup ("backend" "bc_emit_pattern") ((mem "emitPattern" false))))
(DUse false (UseGroup ("backend" "bc_emit_match") ((mem "emitDecisionWith" false))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("backend" "trmc_analysis") ((mem "SelfRef" true) (mem "TrmcVerdicts" false) (mem "isTrmcFn" false) (mem "isTrmcImpl" false) (mem "methodSelf" false) (mem "isSelfSatApp" false) (mem "selfFree" false))))
(DUse false (UseGroup ("backend" "bc_emit_impls") ((mem "ImplFrame" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true) (mem "entryKey" false) (mem "entryMethod" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DTypeSig true "listLoopCandidates" (TyFun (TyCon "TrmcVerdicts") (TyFun (TyApp (TyCon "List") (TyCon "FunctionUnit")) (TyFun (TyApp (TyCon "List") (TyCon "ImplFrame")) (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "SelfRef"))))))
(DFunDef false "listLoopCandidates" ((PVar "verdict") (PVar "units") (PVar "implementations")) (EBlock (DoLet false false (PVar "functions") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PVar "unit")) (EIf (EApp (EApp (EVar "isTrmcFn") (EVar "verdict")) (EFieldAccess (EAnnot (EVar "unit") (TyCon "FunctionUnit")) "name")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "unit") "name")) (EApp (EVar "SelfByVar") (EFieldAccess (EVar "unit") "name"))) (EVar "table")) (EVar "table")))) (EMethodRef "empty")) (EVar "units"))) (DoExpr (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "table") (PVar "info")) (EBlock (DoLet false false (PVar "method") (EApp (EVar "entryMethod") (EFieldAccess (EAnnot (EVar "info") (TyCon "ImplFrame")) "entry"))) (DoLet false false (PVar "key") (EApp (EVar "entryKey") (EFieldAccess (EVar "info") "entry"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "isTrmcImpl") (EVar "verdict")) (EVar "method")) (EVar "key")) (EApp (EApp (EApp (EVar "M.insert") (EFieldAccess (EVar "info") "owner")) (EApp (EApp (EApp (EVar "methodSelf") (EVar "method")) (EVar "key")) (EFieldAccess (EVar "info") "patterns"))) (EVar "table")) (EVar "table")))))) (EVar "functions")) (EVar "implementations")))))
(DTypeSig true "supportsListFrame" (TyFun (TyCon "SelfRef") (TyFun (TyCon "FunctionFrame") (TyCon "Bool"))))
(DFunDef false "supportsListFrame" ((PVar "self") (PVar "frame")) (EApp (EApp (EDictApp "all") (ELam ((PVar "clause")) (EApp (EApp (EApp (EVar "supportsListLoop") (EVar "self")) (EFieldAccess (EVar "frame") "argumentCount")) (EFieldAccess (EAnnot (EVar "clause") (TyCon "FramedClause")) "body")))) (EFieldAccess (EVar "frame") "clauses")))
(DTypeSig false "supportsListLoop" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "FramedNode") (TyCon "Bool")))))
(DFunDef false "supportsListLoop" ((PVar "self") (PVar "arity")) (ELetGroup ((lgb "descend" (clause ((PVar "node") (PVar "role")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EMethodRef "map") (EVar "go")) (EApp (EApp (EVar "findChild") (EVar "node")) (EVar "role")))))) (lgb "go" (clause ((PVar "node")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CIf" PWild PWild PWild) () (EBinOp "&&" (EApp (EApp (EVar "descend") (EVar "node")) (EVar "ThenBranch")) (EApp (EApp (EVar "descend") (EVar "node")) (EVar "ElseBranch")))) (arm (PCon "CLet" (PCon "False") PWild PWild PWild) () (EApp (EApp (EVar "descend") (EVar "node")) (EVar "LetBody"))) (arm (PCon "CDecision" PWild PWild PWild) () (EApp (EApp (EDictApp "all") (EVar "arm")) (EFieldAccess (EVar "node") "children"))) (arm (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild) () (EBinOp "||" (EApp (EApp (EVar "selfFree") (EVar "self")) (EFieldAccess (EVar "node") "source")) (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EMethodRef "map") (EApp (EApp (EVar "selfCall") (EVar "self")) (EVar "arity"))) (EApp (EApp (EVar "findChild") (EVar "node")) (EVar "RightOperand")))))) (arm (PVar "value") () (EBinOp "||" (EApp (EApp (EApp (EVar "selfCall") (EVar "self")) (EVar "arity")) (EVar "node")) (EApp (EApp (EVar "selfFree") (EVar "self")) (EVar "value"))))))) (lgb "arm" (clause ((PTuple (PCon "ArmBody" PWild) (PVar "node"))) (EApp (EVar "go") (EVar "node"))) (clause (PWild) (EVar "True")))) (EVar "go")))
(DTypeSig false "findChild" (TyFun (TyCon "FramedNode") (TyFun (TyCon "ChildRole") (TyApp (TyCon "Option") (TyCon "FramedNode")))))
(DFunDef false "findChild" ((PVar "node") (PVar "wanted")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "None")) (clause ((PCons (PTuple (PVar "role") (PVar "value")) (PVar "rest"))) (EIf (EBinOp "==" (EVar "role") (EVar "wanted")) (EApp (EVar "Some") (EVar "value")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EFieldAccess (EVar "node") "children"))))
(DTypeSig false "selfCall" (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "FramedNode") (TyCon "Bool")))))
(DFunDef false "selfCall" ((PVar "self") (PVar "arity") (PVar "node")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (EBinOp "&&" (EApp (EApp (EApp (EVar "isSelfSatApp") (EVar "self")) (EVar "arity")) (EFieldAccess (EVar "node") "source")) (EApp (EVar "headMatches") (EVar "node"))))) (lgb "headMatches" (clause ((PVar "node")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CApp" PWild PWild PWild) () (EApp (EApp (EVar "optionOr") (EVar "False")) (EApp (EApp (EMethodRef "map") (EVar "headMatches")) (EApp (EApp (EVar "findChild") (EVar "node")) (EVar "AppHead"))))) (arm PWild () (EMatch (EVar "self") (arm (PCon "SelfByMethod" PWild PWild PWild) () (EVar "True")) (arm (PCon "SelfByVar" (PVar "name")) () (EMatch (EFieldAccess (EVar "node") "reads") (arm (PCons (PVar "read") PWild) () (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "read") "access") (EApp (EVar "GlobalName") (EVar "name"))) (EApp (EVar "not") (EFieldAccess (EVar "read") "cell")))) (arm (PList) () (EVar "False")))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig false "child" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyFun (TyCon "ChildRole") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "FramedNode"))))))
(DFunDef false "child" ((PVar "output") (PVar "node") (PVar "wanted")) (EMatch (EApp (EApp (EVar "findChild") (EVar "node")) (EVar "wanted")) (arm (PCon "Some" (PVar "value")) () (EApp (EVar "Ok") (EVar "value"))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing list-loop child"))))))
(DTypeSig false "arguments" (TyFun (TyCon "FramedNode") (TyFun (TyApp (TyCon "List") (TyCon "FramedNode")) (TyApp (TyCon "List") (TyCon "FramedNode")))))
(DFunDef false "arguments" ((PVar "node") (PVar "accumulated")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CApp" PWild PWild PWild) () (EBlock (DoLet false false (PVar "args") (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "role") PWild)) (EBinOp "/=" (EVar "role") (EVar "AppHead")))) (EFieldAccess (EVar "node") "children")))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PTuple (PVar "role") PWild)) (EBinOp "==" (EVar "role") (EVar "AppHead")))) (EFieldAccess (EVar "node") "children")) (arm (PList (PTuple PWild (PVar "head"))) () (EApp (EApp (EVar "arguments") (EVar "head")) (EBinOp "++" (EVar "args") (EVar "accumulated")))) (arm PWild () (EVar "accumulated")))))) (arm PWild () (EVar "accumulated"))))
(DTypeSig false "recur" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "recur" ((PVar "emitValue") (PVar "output") (PVar "loop") (PVar "node")) (ELetGroup ((lgb "start" (clause ((PLit LUnit)) (ELet false (PVar "args") (EApp (EApp (EVar "arguments") (EVar "node")) (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "save") (EVar "args")) (EListLit))) (ELam ((PVar "slots")) (ELet false (PVar "arity") (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "argumentCount") (EIf (EBinOp ">" (EApp (EMethodRef "length") (EVar "slots")) (EVar "arity")) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "list-loop arguments exceed frame arity"))) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PTuple (PVar "target") (PVar "source"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "source")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "target"))))))) (EApp (EApp (EVar "zip") (ERangeList (EBinOp "-" (EVar "arity") (EApp (EMethodRef "length") (EVar "slots"))) (EVar "arity") false)) (EVar "slots")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "loop"))))))))))))))) (lgb "save" (clause ((PList) (PVar "acc")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "acc")))) (clause ((PCons (PVar "value") (PVar "rest")) (PVar "acc")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitValue") (EVar "output")) (EVar "value"))) (ELam (PWild) (ELet false (PVar "slot") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))) (EApp (EApp (EVar "save") (EVar "rest")) (EBinOp "::" (EVar "slot") (EVar "acc")))))))))) (EApp (EVar "start") (ELit LUnit))))
(DTypeSig true "emitListTail" (TyFun (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))) (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "SelfRef") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))))
(DFunDef false "emitListTail" ((PVar "emitValue") (PVar "state") (PVar "output") (PVar "self") (PVar "builder") (PVar "loop")) (ELetGroup ((lgb "arity" (clause () (EFieldAccess (EFieldAccess (EFieldAccess (EVar "output") "unit") "frame") "argumentCount"))) (lgb "get" (clause ((PVar "node") (PVar "role")) (EApp (EApp (EApp (EVar "child") (EVar "output")) (EVar "node")) (EVar "role")))) (lgb "emitChild" (clause ((PVar "node") (PVar "role")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "node")) (EVar "role"))) (ELam ((PVar "value")) (EApp (EApp (EVar "emitValue") (EVar "output")) (EVar "value")))))) (lgb "tailChild" (clause ((PVar "node") (PVar "role")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "node")) (EVar "role"))) (ELam ((PVar "value")) (EApp (EVar "go") (EVar "value")))))) (lgb "go" (clause ((PVar "node")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CIf" PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitChild") (EVar "node")) (EVar "Condition"))) (ELam (PWild) (ELet false (PVar "no") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "no"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "tailChild") (EVar "node")) (EVar "ThenBranch"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "no"))) (EApp (EApp (EVar "tailChild") (EVar "node")) (EVar "ElseBranch")))))))))) (arm (PCon "CLet" (PCon "False") (PVar "pattern") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitChild") (EVar "node")) (EVar "LetRhs"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "node") "bindings") (arm (PList (PTuple (PCon "PatternSite") (PVar "names"))) () (EApp (EVar "Ok") (EVar "names"))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "missing list-loop let bindings")))))) (ELam ((PVar "bindings")) (ELet false (PVar "failed") (EApp (EVar "freshLabel") (EVar "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "emitPattern") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "tailChild") (EVar "node")) (EVar "LetBody"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "failed"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 28))) (EListLit (ELit (LInt 0)))))))))))))))) (arm (PCon "CDecision" PWild (PVar "arms") (PVar "tree")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitChild") (EVar "node")) (EVar "Scrutinee"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "emitDecisionWith") (EApp (EVar "emitValue") (EVar "output"))) (EVar "go")) (EVar "state")) (EVar "output")) (EVar "node")) (EVar "arms")) (EVar "tree"))))) (arm (PCon "CBinPrim" (PLit (LString "::")) PWild PWild PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "node")) (EVar "RightOperand"))) (ELam ((PVar "call")) (EIf (EApp (EApp (EApp (EVar "selfCall") (EVar "self")) (EVar "arity")) (EVar "call")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "get") (EVar "node")) (EVar "LeftOperand"))) (ELam ((PVar "value")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitValue") (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EVar "None"))))) (EVar "value"))) (ELam (PWild) (ELet false (PVar "head") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "head"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "builder"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "head"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 106))) (EListLit)) (EApp (EApp (EApp (EApp (EVar "recur") (EVar "emitValue")) (ERecordUpdate (EVar "output") ((fa "fallthroughTarget" (EVar "None"))))) (EVar "loop")) (EVar "call"))))))))))) (EApp (EVar "finish") (EVar "node")))))) (arm PWild () (EIf (EApp (EApp (EApp (EVar "selfCall") (EVar "self")) (EVar "arity")) (EVar "node")) (EApp (EApp (EApp (EApp (EVar "recur") (EVar "emitValue")) (EVar "output")) (EVar "loop")) (EVar "node")) (EApp (EVar "finish") (EVar "node"))))))) (lgb "finish" (clause ((PVar "node")) (EApp (EApp (EVar "$core.andThen") (EIf (EApp (EApp (EVar "selfFree") (EVar "self")) (EFieldAccess (EVar "node") "source")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "a self-call is left inside the list loop"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "emitValue") (EVar "output")) (EVar "node"))) (ELam (PWild) (ELet false (PVar "tail") (EApp (EVar "freshSlot") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "tail"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "builder"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "tail"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 107))) (EListLit)) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 35))) (EListLit))))))))))))))) (EVar "go")))
