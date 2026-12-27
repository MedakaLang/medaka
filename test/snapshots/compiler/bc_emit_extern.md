# META
source_lines=141
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{EmitState, EmitFault(..), reference}
import backend.bc_extern.{VmLowering(..), vmExtern}
import backend.bc_isa.{
  OpcodeRow, OperandKind(..), StackUse(..), Flow(..), opcodeAt, inlineOwner
}
import backend.bc_object.{Reference(..), FunctionCode(..)}
import backend.bc_asm.{AsmItem(..), AsmOperand(..), assemble}
import backend.extern_requirements.{
  ExternRequirements, ExternRequirement, RequirementBinding(..)
}
import backend.extern_catalog.{totalCalls}
import map as M
import support.util.{fallthroughName}

export
inlineShape : String -> Int -> Int -> Result EmitFault (OpcodeRow, List Int)
inlineShape key opcode arity = match opcodeAt opcode
  None => Err (EmitFault key "runtime inline opcode is missing")
  Some row =>
    let operands = match row.operands
      [] => Some []
      [Site] => Some [0]
      _ => None
    let compatible = match (row.consumes, row.produces, row.flow)
      (Fixed count, 1, Next) => count == arity
      (Fixed 0, 0, Trap) => key == fallthroughName && arity == 1
      _ => False
    match operands
      Some values if row.inlineExtern == Some (inlineOwner key)
        && compatible => Ok (row, values)
      _ => Err (EmitFault key "runtime inline opcode disagrees with its ABI")

argumentLoads : Int -> List AsmItem
argumentLoads arity = map (slot => Emit 1 [Immediate slot]) [0..arity]

wrapperCode : EmitState ->
  String ->
  Int ->
  VmLowering ->
  Result EmitFault (List AsmItem)
wrapperCode _ key arity (VmOpcode opcode) = do
  (row, operands) <- inlineShape key opcode arity
  if row.flow == Trap then
    Ok [Emit opcode (map Immediate operands)]
  else
    Ok
      (argumentLoads arity
        ++ [Emit opcode (map Immediate operands), Emit 35 []])
wrapperCode state key arity (VmCSymbol _) =
  let (opcode, operands) = externCall state key arity
  Ok (argumentLoads arity ++ [Emit opcode (map Immediate operands), Emit 35 []])
wrapperCode _ key _ (VmUnavailable reason) = Err (EmitFault key reason)

externCall : EmitState -> String -> Int -> (Int, List Int)
externCall state key arity =
  (36, [reference state (RuntimeExtern key), arity, 0])

makeWrapper : EmitState -> String -> Int -> VmLowering -> Result EmitFault Int
makeWrapper state key arity lowering = do
  code <- wrapperCode state key arity lowering
  assembled <- match assemble code []
    Ok result => Ok result
    Err fault => Err (EmitFault key (display fault))
  let index = !state.nextFunction
  let _ = state.nextFunction := index + 1
  let _ =
    state.functions :=
      M.insert
        index
        (FunctionCode ("<runtime:" ++ key ++ ">") arity arity 0 assembled.code)
        !state.functions
  let target = reference state (BytecodeFunction index)
  -- An opcode with no operands consumes only its arguments and needs no caller
  -- site, and neither does a call that cannot stop the program, so a saturated
  -- call runs either in place. The wrapper still serves first-class function
  -- values and partial applications.
  let _ = match lowering
    VmOpcode opcode => match inlineShape key opcode arity
      Ok (row, []) if row.flow == Next =>
        state.inlineOpcodes := M.insert target (opcode, []) !state.inlineOpcodes
      _ => ()
    VmCSymbol _ if elem key totalCalls =>
      state.inlineOpcodes :=
        M.insert target (externCall state key arity) !state.inlineOpcodes
    _ => ()
  Ok target

reserveConstant : EmitState ->
  String ->
  String ->
  VmLowering ->
  Result EmitFault Unit
reserveConstant state symbol key (VmOpcode opcode) = do
  (row, operands) <- inlineShape key opcode 0
  if row.flow /= Next then
    Err (EmitFault key "runtime value is not a value-producing opcode")
  else
    Ok
      (state.runtimeConstants :=
        M.insert symbol (opcode, operands) !state.runtimeConstants)
reserveConstant _ _ key _ =
  Err (EmitFault key "runtime constant has no inline value opcode")

-- Wrappers accept the lowered Core arity, including trailing file grants.
-- Runtime constants remain values; function references use their own indices.
export
reserveRuntimeExterns : EmitState -> ExternRequirements -> Result EmitFault Unit
reserveRuntimeExterns state requirements = go empty requirements.rows
  where
    go _ [] = Ok ()
    go cache (requirement :: rest) =
      let symbol = (requirement : ExternRequirement).declaration.symbol
      if M.has symbol !state.globals
        || M.has symbol !state.runtimeConstants then
        Err
          (EmitFault symbol "runtime extern conflicts with an existing binding")
      else match (
        requirement.selectedBinding,
        requirement.declaration.callableShape,
      )
        (RuntimeRequirement key, Some shape) => do
          lowering <- match vmExtern key
            Ok lowering => Ok lowering
            Err fault => Err (EmitFault symbol (display fault))
          let arity = shape.loweredCoreArity
          let _ =
            state.runtimeResults :=
              M.insert symbol (arity, shape.resultHead) !state.runtimeResults
          if arity == 0 then do
            reserveConstant state symbol key lowering
            go cache rest
          else do
            index <- match M.get key cache
              Some (index, previous) if previous == arity => Ok index
              Some _ => Err (EmitFault key "runtime aliases disagree on arity")
              None => makeWrapper state key arity lowering
            let _ =
              state.globals := M.insert symbol (index, arity) !state.globals
            go (M.insert key (index, arity) cache) rest
        _ =>
          Err (EmitFault symbol "runtime extern has no supported ABI selection")
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "EmitFault" true) (mem "reference" false))))
(DUse false (UseGroup ("backend" "bc_extern") ((mem "VmLowering" true) (mem "vmExtern" false))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "OpcodeRow" false) (mem "OperandKind" true) (mem "StackUse" true) (mem "Flow" true) (mem "opcodeAt" false) (mem "inlineOwner" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true) (mem "FunctionCode" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true) (mem "assemble" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "ExternRequirements" false) (mem "ExternRequirement" false) (mem "RequirementBinding" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "totalCalls" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false))))
(DTypeSig true "inlineShape" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "OpcodeRow") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "inlineShape" ((PVar "key") (PVar "opcode") (PVar "arity")) (EMatch (EApp (EVar "opcodeAt") (EVar "opcode")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime inline opcode is missing"))))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "operands") (EMatch (EFieldAccess (EVar "row") "operands") (arm (PList) () (EApp (EVar "Some") (EListLit))) (arm (PList (PCon "Site")) () (EApp (EVar "Some") (EListLit (ELit (LInt 0))))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "compatible") (EMatch (ETuple (EFieldAccess (EVar "row") "consumes") (EFieldAccess (EVar "row") "produces") (EFieldAccess (EVar "row") "flow")) (arm (PTuple (PCon "Fixed" (PVar "count")) (PLit (LInt 1)) (PCon "Next")) () (EBinOp "==" (EVar "count") (EVar "arity"))) (arm (PTuple (PCon "Fixed" (PLit (LInt 0))) (PLit (LInt 0)) (PCon "Trap")) () (EBinOp "&&" (EBinOp "==" (EVar "key") (EVar "fallthroughName")) (EBinOp "==" (EVar "arity") (ELit (LInt 1))))) (arm PWild () (EVar "False")))) (DoExpr (EMatch (EVar "operands") (arm (PCon "Some" (PVar "values")) ((GBool (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "row") "inlineExtern") (EApp (EVar "Some") (EApp (EVar "inlineOwner") (EVar "key")))) (EVar "compatible")))) (EApp (EVar "Ok") (ETuple (EVar "row") (EVar "values")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime inline opcode disagrees with its ABI")))))))))))
(DTypeSig false "argumentLoads" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "AsmItem"))))
(DFunDef false "argumentLoads" ((PVar "arity")) (EApp (EApp (EVar "map") (ELam ((PVar "slot")) (EApp (EApp (EVar "Emit") (ELit (LInt 1))) (EListLit (EApp (EVar "Immediate") (EVar "slot")))))) (ERangeList (ELit (LInt 0)) (EVar "arity") false)))
(DTypeSig false "wrapperCode" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "VmLowering") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "AsmItem"))))))))
(DFunDef false "wrapperCode" (PWild (PVar "key") (PVar "arity") (PCon "VmOpcode" (PVar "opcode"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "inlineShape") (EVar "key")) (EVar "opcode")) (EVar "arity"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "row") (PVar "operands")) () (EIf (EBinOp "==" (EFieldAccess (EVar "row") "flow") (EVar "Trap")) (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "Emit") (EVar "opcode")) (EApp (EApp (EVar "map") (EVar "Immediate")) (EVar "operands"))))) (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "argumentLoads") (EVar "arity")) (EListLit (EApp (EApp (EVar "Emit") (EVar "opcode")) (EApp (EApp (EVar "map") (EVar "Immediate")) (EVar "operands"))) (EApp (EApp (EVar "Emit") (ELit (LInt 35))) (EListLit)))))))))))
(DFunDef false "wrapperCode" ((PVar "state") (PVar "key") (PVar "arity") (PCon "VmCSymbol" PWild)) (EBlock (DoLet false false (PTuple (PVar "opcode") (PVar "operands")) (EApp (EApp (EApp (EVar "externCall") (EVar "state")) (EVar "key")) (EVar "arity"))) (DoExpr (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "argumentLoads") (EVar "arity")) (EListLit (EApp (EApp (EVar "Emit") (EVar "opcode")) (EApp (EApp (EVar "map") (EVar "Immediate")) (EVar "operands"))) (EApp (EApp (EVar "Emit") (ELit (LInt 35))) (EListLit))))))))
(DFunDef false "wrapperCode" (PWild (PVar "key") PWild (PCon "VmUnavailable" (PVar "reason"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (EVar "reason"))))
(DTypeSig false "externCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "externCall" ((PVar "state") (PVar "key") (PVar "arity")) (ETuple (ELit (LInt 36)) (EListLit (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "RuntimeExtern") (EVar "key"))) (EVar "arity") (ELit (LInt 0)))))
(DTypeSig false "makeWrapper" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "VmLowering") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int")))))))
(DFunDef false "makeWrapper" ((PVar "state") (PVar "key") (PVar "arity") (PVar "lowering")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "wrapperCode") (EVar "state")) (EVar "key")) (EVar "arity")) (EVar "lowering"))) (ELam ((PVar "code")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EVar "code")) (EListLit)) (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (EApp (EVar "display") (EVar "fault"))))))) (ELam ((PVar "assembled")) (ELet false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.insert") (EVar "index")) (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EBinOp "++" (EBinOp "++" (ELit (LString "<runtime:")) (EVar "key")) (ELit (LString ">")))) (EVar "arity")) (EVar "arity")) (ELit (LInt 0))) (EFieldAccess (EVar "assembled") "code"))) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (ELet false (PVar "target") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "BytecodeFunction") (EVar "index"))) (ELet false PWild (EMatch (EVar "lowering") (arm (PCon "VmOpcode" (PVar "opcode")) () (EMatch (EApp (EApp (EApp (EVar "inlineShape") (EVar "key")) (EVar "opcode")) (EVar "arity")) (arm (PCon "Ok" (PTuple (PVar "row") (PList))) ((GBool (EBinOp "==" (EFieldAccess (EVar "row") "flow") (EVar "Next")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "inlineOpcodes")) (EApp (EApp (EApp (EVar "M.insert") (EVar "target")) (ETuple (EVar "opcode") (EListLit))) (EUnOp "!" (EFieldAccess (EVar "state") "inlineOpcodes"))))) (arm PWild () (ELit LUnit)))) (arm (PCon "VmCSymbol" PWild) ((GBool (EApp (EApp (EVar "elem") (EVar "key")) (EVar "totalCalls")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "inlineOpcodes")) (EApp (EApp (EApp (EVar "M.insert") (EVar "target")) (EApp (EApp (EApp (EVar "externCall") (EVar "state")) (EVar "key")) (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "inlineOpcodes"))))) (arm PWild () (ELit LUnit))) (EApp (EVar "Ok") (EVar "target"))))))))))))
(DTypeSig false "reserveConstant" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "VmLowering") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "reserveConstant" ((PVar "state") (PVar "symbol") (PVar "key") (PCon "VmOpcode" (PVar "opcode"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "inlineShape") (EVar "key")) (EVar "opcode")) (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "row") (PVar "operands")) () (EIf (EBinOp "/=" (EFieldAccess (EVar "row") "flow") (EVar "Next")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime value is not a value-producing opcode")))) (EApp (EVar "Ok") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "runtimeConstants")) (EApp (EApp (EApp (EVar "M.insert") (EVar "symbol")) (ETuple (EVar "opcode") (EVar "operands"))) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants")))))))))))
(DFunDef false "reserveConstant" (PWild PWild (PVar "key") PWild) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime constant has no inline value opcode")))))
(DTypeSig true "reserveRuntimeExterns" (TyFun (TyCon "EmitState") (TyFun (TyCon "ExternRequirements") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "reserveRuntimeExterns" ((PVar "state") (PVar "requirements")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "cache") (PCons (PVar "requirement") (PVar "rest"))) (EBlock (DoLet false false (PVar "symbol") (EFieldAccess (EFieldAccess (EAnnot (EVar "requirement") (TyCon "ExternRequirement")) "declaration") "symbol")) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "symbol")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (EApp (EApp (EVar "M.has") (EVar "symbol")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "symbol")) (ELit (LString "runtime extern conflicts with an existing binding")))) (EMatch (ETuple (EFieldAccess (EVar "requirement") "selectedBinding") (EFieldAccess (EFieldAccess (EVar "requirement") "declaration") "callableShape")) (arm (PTuple (PCon "RuntimeRequirement" (PVar "key")) (PCon "Some" (PVar "shape"))) () (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "vmExtern") (EVar "key")) (arm (PCon "Ok" (PVar "lowering")) () (EApp (EVar "Ok") (EVar "lowering"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "symbol")) (EApp (EVar "display") (EVar "fault"))))))) (ELam ((PVar "lowering")) (ELet false (PVar "arity") (EFieldAccess (EVar "shape") "loweredCoreArity") (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "runtimeResults")) (EApp (EApp (EApp (EVar "M.insert") (EVar "symbol")) (ETuple (EVar "arity") (EFieldAccess (EVar "shape") "resultHead"))) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeResults")))) (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "reserveConstant") (EVar "state")) (EVar "symbol")) (EVar "key")) (EVar "lowering"))) (ELam (PWild) (EApp (EApp (EVar "go") (EVar "cache")) (EVar "rest")))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "cache")) (arm (PCon "Some" (PTuple (PVar "index") (PVar "previous"))) ((GBool (EBinOp "==" (EVar "previous") (EVar "arity")))) (EApp (EVar "Ok") (EVar "index"))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime aliases disagree on arity"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "makeWrapper") (EVar "state")) (EVar "key")) (EVar "arity")) (EVar "lowering"))))) (ELam ((PVar "index")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.insert") (EVar "symbol")) (ETuple (EVar "index") (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (ETuple (EVar "index") (EVar "arity"))) (EVar "cache"))) (EVar "rest"))))))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "symbol")) (ELit (LString "runtime extern has no supported ABI selection")))))))))))) (EApp (EApp (EVar "go") (EVar "empty")) (EFieldAccess (EVar "requirements") "rows"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "EmitFault" true) (mem "reference" false))))
(DUse false (UseGroup ("backend" "bc_extern") ((mem "VmLowering" true) (mem "vmExtern" false))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "OpcodeRow" false) (mem "OperandKind" true) (mem "StackUse" true) (mem "Flow" true) (mem "opcodeAt" false) (mem "inlineOwner" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true) (mem "FunctionCode" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true) (mem "assemble" false))))
(DUse false (UseGroup ("backend" "extern_requirements") ((mem "ExternRequirements" false) (mem "ExternRequirement" false) (mem "RequirementBinding" true))))
(DUse false (UseGroup ("backend" "extern_catalog") ((mem "totalCalls" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("support" "util") ((mem "fallthroughName" false))))
(DTypeSig true "inlineShape" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "OpcodeRow") (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "inlineShape" ((PVar "key") (PVar "opcode") (PVar "arity")) (EMatch (EApp (EVar "opcodeAt") (EVar "opcode")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime inline opcode is missing"))))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "operands") (EMatch (EFieldAccess (EVar "row") "operands") (arm (PList) () (EApp (EVar "Some") (EListLit))) (arm (PList (PCon "Site")) () (EApp (EVar "Some") (EListLit (ELit (LInt 0))))) (arm PWild () (EVar "None")))) (DoLet false false (PVar "compatible") (EMatch (ETuple (EFieldAccess (EVar "row") "consumes") (EFieldAccess (EVar "row") "produces") (EFieldAccess (EVar "row") "flow")) (arm (PTuple (PCon "Fixed" (PVar "count")) (PLit (LInt 1)) (PCon "Next")) () (EBinOp "==" (EDictApp "count") (EVar "arity"))) (arm (PTuple (PCon "Fixed" (PLit (LInt 0))) (PLit (LInt 0)) (PCon "Trap")) () (EBinOp "&&" (EBinOp "==" (EVar "key") (EVar "fallthroughName")) (EBinOp "==" (EVar "arity") (ELit (LInt 1))))) (arm PWild () (EVar "False")))) (DoExpr (EMatch (EVar "operands") (arm (PCon "Some" (PVar "values")) ((GBool (EBinOp "&&" (EBinOp "==" (EFieldAccess (EVar "row") "inlineExtern") (EApp (EVar "Some") (EApp (EVar "inlineOwner") (EVar "key")))) (EVar "compatible")))) (EApp (EVar "Ok") (ETuple (EVar "row") (EVar "values")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime inline opcode disagrees with its ABI")))))))))))
(DTypeSig false "argumentLoads" (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "AsmItem"))))
(DFunDef false "argumentLoads" ((PVar "arity")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "slot")) (EApp (EApp (EVar "Emit") (ELit (LInt 1))) (EListLit (EApp (EVar "Immediate") (EVar "slot")))))) (ERangeList (ELit (LInt 0)) (EVar "arity") false)))
(DTypeSig false "wrapperCode" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "VmLowering") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyApp (TyCon "List") (TyCon "AsmItem"))))))))
(DFunDef false "wrapperCode" (PWild (PVar "key") (PVar "arity") (PCon "VmOpcode" (PVar "opcode"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "inlineShape") (EVar "key")) (EVar "opcode")) (EVar "arity"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "row") (PVar "operands")) () (EIf (EBinOp "==" (EFieldAccess (EVar "row") "flow") (EVar "Trap")) (EApp (EVar "Ok") (EListLit (EApp (EApp (EVar "Emit") (EVar "opcode")) (EApp (EApp (EMethodRef "map") (EVar "Immediate")) (EVar "operands"))))) (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "argumentLoads") (EVar "arity")) (EListLit (EApp (EApp (EVar "Emit") (EVar "opcode")) (EApp (EApp (EMethodRef "map") (EVar "Immediate")) (EVar "operands"))) (EApp (EApp (EVar "Emit") (ELit (LInt 35))) (EListLit)))))))))))
(DFunDef false "wrapperCode" ((PVar "state") (PVar "key") (PVar "arity") (PCon "VmCSymbol" PWild)) (EBlock (DoLet false false (PTuple (PVar "opcode") (PVar "operands")) (EApp (EApp (EApp (EVar "externCall") (EVar "state")) (EVar "key")) (EVar "arity"))) (DoExpr (EApp (EVar "Ok") (EBinOp "++" (EApp (EVar "argumentLoads") (EVar "arity")) (EListLit (EApp (EApp (EVar "Emit") (EVar "opcode")) (EApp (EApp (EMethodRef "map") (EVar "Immediate")) (EVar "operands"))) (EApp (EApp (EVar "Emit") (ELit (LInt 35))) (EListLit))))))))
(DFunDef false "wrapperCode" (PWild (PVar "key") PWild (PCon "VmUnavailable" (PVar "reason"))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (EVar "reason"))))
(DTypeSig false "externCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "externCall" ((PVar "state") (PVar "key") (PVar "arity")) (ETuple (ELit (LInt 36)) (EListLit (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "RuntimeExtern") (EVar "key"))) (EVar "arity") (ELit (LInt 0)))))
(DTypeSig false "makeWrapper" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "VmLowering") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int")))))))
(DFunDef false "makeWrapper" ((PVar "state") (PVar "key") (PVar "arity") (PVar "lowering")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "wrapperCode") (EVar "state")) (EVar "key")) (EVar "arity")) (EVar "lowering"))) (ELam ((PVar "code")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "assemble") (EVar "code")) (EListLit)) (arm (PCon "Ok" (PVar "result")) () (EApp (EVar "Ok") (EVar "result"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (EApp (EMethodRef "display") (EVar "fault"))))))) (ELam ((PVar "assembled")) (ELet false (PVar "index") (EUnOp "!" (EFieldAccess (EVar "state") "nextFunction")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "nextFunction")) (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "functions")) (EApp (EApp (EApp (EVar "M.insert") (EMethodRef "index")) (EApp (EApp (EApp (EApp (EApp (EVar "FunctionCode") (EBinOp "++" (EBinOp "++" (ELit (LString "<runtime:")) (EVar "key")) (ELit (LString ">")))) (EVar "arity")) (EVar "arity")) (ELit (LInt 0))) (EFieldAccess (EVar "assembled") "code"))) (EUnOp "!" (EFieldAccess (EVar "state") "functions")))) (ELet false (PVar "target") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "BytecodeFunction") (EMethodRef "index"))) (ELet false PWild (EMatch (EVar "lowering") (arm (PCon "VmOpcode" (PVar "opcode")) () (EMatch (EApp (EApp (EApp (EVar "inlineShape") (EVar "key")) (EVar "opcode")) (EVar "arity")) (arm (PCon "Ok" (PTuple (PVar "row") (PList))) ((GBool (EBinOp "==" (EFieldAccess (EVar "row") "flow") (EVar "Next")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "inlineOpcodes")) (EApp (EApp (EApp (EVar "M.insert") (EVar "target")) (ETuple (EVar "opcode") (EListLit))) (EUnOp "!" (EFieldAccess (EVar "state") "inlineOpcodes"))))) (arm PWild () (ELit LUnit)))) (arm (PCon "VmCSymbol" PWild) ((GBool (EApp (EApp (EDictApp "elem") (EVar "key")) (EVar "totalCalls")))) (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "inlineOpcodes")) (EApp (EApp (EApp (EVar "M.insert") (EVar "target")) (EApp (EApp (EApp (EVar "externCall") (EVar "state")) (EVar "key")) (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "inlineOpcodes"))))) (arm PWild () (ELit LUnit))) (EApp (EVar "Ok") (EVar "target"))))))))))))
(DTypeSig false "reserveConstant" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "VmLowering") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "reserveConstant" ((PVar "state") (PVar "symbol") (PVar "key") (PCon "VmOpcode" (PVar "opcode"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "inlineShape") (EVar "key")) (EVar "opcode")) (ELit (LInt 0)))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "row") (PVar "operands")) () (EIf (EBinOp "/=" (EFieldAccess (EVar "row") "flow") (EVar "Next")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime value is not a value-producing opcode")))) (EApp (EVar "Ok") (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "runtimeConstants")) (EApp (EApp (EApp (EVar "M.insert") (EVar "symbol")) (ETuple (EVar "opcode") (EVar "operands"))) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants")))))))))))
(DFunDef false "reserveConstant" (PWild PWild (PVar "key") PWild) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime constant has no inline value opcode")))))
(DTypeSig true "reserveRuntimeExterns" (TyFun (TyCon "EmitState") (TyFun (TyCon "ExternRequirements") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "reserveRuntimeExterns" ((PVar "state") (PVar "requirements")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "cache") (PCons (PVar "requirement") (PVar "rest"))) (EBlock (DoLet false false (PVar "symbol") (EFieldAccess (EFieldAccess (EAnnot (EVar "requirement") (TyCon "ExternRequirement")) "declaration") "symbol")) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "M.has") (EVar "symbol")) (EUnOp "!" (EFieldAccess (EVar "state") "globals"))) (EApp (EApp (EVar "M.has") (EVar "symbol")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeConstants")))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "symbol")) (ELit (LString "runtime extern conflicts with an existing binding")))) (EMatch (ETuple (EFieldAccess (EVar "requirement") "selectedBinding") (EFieldAccess (EFieldAccess (EVar "requirement") "declaration") "callableShape")) (arm (PTuple (PCon "RuntimeRequirement" (PVar "key")) (PCon "Some" (PVar "shape"))) () (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "vmExtern") (EVar "key")) (arm (PCon "Ok" (PVar "lowering")) () (EApp (EVar "Ok") (EVar "lowering"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "symbol")) (EApp (EMethodRef "display") (EVar "fault"))))))) (ELam ((PVar "lowering")) (ELet false (PVar "arity") (EFieldAccess (EVar "shape") "loweredCoreArity") (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "runtimeResults")) (EApp (EApp (EApp (EVar "M.insert") (EVar "symbol")) (ETuple (EVar "arity") (EFieldAccess (EVar "shape") "resultHead"))) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeResults")))) (EIf (EBinOp "==" (EVar "arity") (ELit (LInt 0))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "reserveConstant") (EVar "state")) (EVar "symbol")) (EVar "key")) (EVar "lowering"))) (ELam (PWild) (EApp (EApp (EVar "go") (EVar "cache")) (EVar "rest")))) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EApp (EVar "M.get") (EVar "key")) (EVar "cache")) (arm (PCon "Some" (PTuple (PVar "index") (PVar "previous"))) ((GBool (EBinOp "==" (EVar "previous") (EVar "arity")))) (EApp (EVar "Ok") (EMethodRef "index"))) (arm (PCon "Some" PWild) () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "key")) (ELit (LString "runtime aliases disagree on arity"))))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "makeWrapper") (EVar "state")) (EVar "key")) (EVar "arity")) (EVar "lowering"))))) (ELam ((PVar "index")) (ELet false PWild (EApp (EApp (EVar "$setRef") (EFieldAccess (EVar "state") "globals")) (EApp (EApp (EApp (EVar "M.insert") (EVar "symbol")) (ETuple (EMethodRef "index") (EVar "arity"))) (EUnOp "!" (EFieldAccess (EVar "state") "globals")))) (EApp (EApp (EVar "go") (EApp (EApp (EApp (EVar "M.insert") (EVar "key")) (ETuple (EMethodRef "index") (EVar "arity"))) (EVar "cache"))) (EVar "rest"))))))))))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (EVar "symbol")) (ELit (LString "runtime extern has no supported ABI selection")))))))))))) (EApp (EApp (EVar "go") (EMethodRef "empty")) (EFieldAccess (EVar "requirements") "rows"))))
