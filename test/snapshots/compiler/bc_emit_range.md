# META
source_lines=154
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{
  EmitState, FunctionEmit, EmitFault, failure, freshSlot, freshLabel,
  instruction, write, literal, reference
}
import backend.bc_asm.{AsmItem(..), AsmOperand(..)}
import backend.bc_object.{Reference(..)}
import backend.bc_extern.{vmExtern, VmLowering(..)}
import backend.bc_emit_extern.{inlineShape}
import backend.bc_isa.{Flow(..)}
import types.runtime_abi.{runtimeAbi}
import frontend.ast.{Lit(..)}

-- Bounds are already evaluated left to right. Saving both keeps every loop
-- edge balanced above the enclosing expression's pending operands.
saveBounds : FunctionEmit -> (Int, Int)
saveBounds output =
  let upper = freshSlot output
  let lower = freshSlot output
  instruction output 2 [upper]
  instruction output 2 [lower]
  (lower, upper)

jump : FunctionEmit -> Int -> Unit
jump output target = write output (Emit 19 [LabelTarget target])

branchFalse : FunctionEmit -> Int -> Unit
branchFalse output target = write output (Emit 20 [LabelTarget target])

compareSlots : FunctionEmit -> Int -> Int -> Int -> Unit
compareSlots output opcode left right =
  instruction output 1 [left]
  instruction output 1 [right]
  instruction output opcode [0]

subtractOne : FunctionEmit -> Int -> Int -> Unit
subtractOne output slot one =
  instruction output 1 [slot]
  instruction output 0 [one]
  instruction output 40 [0, 0]
  instruction output 2 [slot]

-- The counter reaches the lower bound before decrementing. Exclusive empty
-- ranges branch away before upper-1, including an upper bound at Int minimum.
export
emitListRange : EmitState -> FunctionEmit -> Bool -> Result EmitFault Unit
emitListRange state output inclusive = do
  one <- literal state (LInt 1)
  let (lower, upper) = saveBounds output
  let result = freshSlot output
  let loop = freshLabel output
  let next = freshLabel output
  let done = freshLabel output
  let _ = instruction output 14 []
  let _ = instruction output 2 [result]
  let _ = compareSlots output (if inclusive then 50 else 49) lower upper
  let _ = branchFalse output done
  let _ = if not inclusive then subtractOne output upper one
  let _ = write output (Label loop)
  let _ = instruction output 1 [upper]
  let _ = instruction output 1 [result]
  let _ = instruction output 13 []
  let _ = instruction output 2 [result]
  let _ = compareSlots output 47 lower upper
  let _ = branchFalse output next
  let _ = jump output done
  let _ = write output (Label next)
  let _ = subtractOne output upper one
  let _ = jump output loop
  let _ = write output (Label done)
  Ok (instruction output 1 [result])

runtimeCall : EmitState ->
  FunctionEmit ->
  String ->
  Int ->
  Result EmitFault Unit
runtimeCall state output key arity = match (vmExtern key, runtimeAbi key)
  (Ok (VmCSymbol _), Some shape) if shape.loweredCoreArity == arity =>
    let index = reference state (RuntimeExtern key)
    Ok (instruction output 36 [index, arity, 0])
  (Ok (VmOpcode opcode), Some shape) if shape.loweredCoreArity == arity => do
    (row, operands) <- inlineShape key opcode arity
    if row.flow == Next then
      Ok (instruction output opcode operands)
    else
      failure output "range runtime helper cannot terminate control flow"
  _ => failure output ("range runtime helper has no matching ABI: " ++ key)

rangeCount : FunctionEmit -> Int -> Int -> Int -> Int -> Bool -> Int
rangeCount output lower upper zero one inclusive =
  let count = freshSlot output
  let empty = freshLabel output
  let done = freshLabel output
  compareSlots output (if inclusive then 50 else 49) lower upper
  branchFalse output empty
  instruction output 1 [upper]
  instruction output 1 [lower]
  instruction output 40 [0, 0]
  if inclusive then
    instruction output 0 [one]
    instruction output 38 [0, 0]
  instruction output 2 [count]
  jump output done
  write output (Label empty)
  instruction output 0 [zero]
  instruction output 2 [count]
  write output (Label done)
  count

-- Array allocation uses a checked representable length and fills in place;
-- storage bytes must also fit Int, before the C allocator can multiply them.
-- No temporary list or overflowing upper+1 is needed.
export
emitArrayRange : EmitState -> FunctionEmit -> Bool -> Result EmitFault Unit
emitArrayRange state output inclusive = do
  zero <- literal state (LInt 0)
  one <- literal state (LInt 1)
  unit <- literal state LUnit
  wordBytes <- literal state (LInt 8)
  let (lower, upper) = saveBounds output
  let count = rangeCount output lower upper zero one inclusive
  let _ = instruction output 1 [count]
  let _ = instruction output 0 [one]
  let _ = instruction output 38 [0, 0]
  let _ = instruction output 0 [wordBytes]
  let _ = instruction output 42 [0, 0]
  let _ = instruction output 3 []
  let result = freshSlot output
  let index = freshSlot output
  let loop = freshLabel output
  let done = freshLabel output
  let _ = instruction output 1 [count]
  let _ = instruction output 0 [unit]
  runtimeCall state output "arrayMake" 2
  let _ = instruction output 2 [result]
  let _ = instruction output 0 [zero]
  let _ = instruction output 2 [index]
  let _ = write output (Label loop)
  let _ = compareSlots output 49 index count
  let _ = branchFalse output done
  let _ = instruction output 1 [index]
  let _ = instruction output 1 [lower]
  let _ = instruction output 1 [index]
  let _ = instruction output 38 [0, 0]
  let _ = instruction output 1 [result]
  runtimeCall state output "arraySetUnsafe" 3
  let _ = instruction output 3 []
  let _ = instruction output 1 [index]
  let _ = instruction output 0 [one]
  let _ = instruction output 38 [0, 0]
  let _ = instruction output 2 [index]
  let _ = jump output loop
  let _ = write output (Label done)
  Ok (instruction output 1 [result])
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "FunctionEmit" false) (mem "EmitFault" false) (mem "failure" false) (mem "freshSlot" false) (mem "freshLabel" false) (mem "instruction" false) (mem "write" false) (mem "literal" false) (mem "reference" false))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true))))
(DUse false (UseGroup ("backend" "bc_extern") ((mem "vmExtern" false) (mem "VmLowering" true))))
(DUse false (UseGroup ("backend" "bc_emit_extern") ((mem "inlineShape" false))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "Flow" true))))
(DUse false (UseGroup ("types" "runtime_abi") ((mem "runtimeAbi" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DTypeSig false "saveBounds" (TyFun (TyCon "FunctionEmit") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "saveBounds" ((PVar "output")) (EBlock (DoLet false false (PVar "upper") (EApp (EVar "freshSlot") (EVar "output"))) (DoLet false false (PVar "lower") (EApp (EVar "freshSlot") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "upper")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "lower")))) (DoExpr (ETuple (EVar "lower") (EVar "upper")))))
(DTypeSig false "jump" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "jump" ((PVar "output") (PVar "target")) (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "target"))))))
(DTypeSig false "branchFalse" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "branchFalse" ((PVar "output") (PVar "target")) (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "target"))))))
(DTypeSig false "compareSlots" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "compareSlots" ((PVar "output") (PVar "opcode") (PVar "left") (PVar "right")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "left")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "right")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EListLit (ELit (LInt 0)))))))
(DTypeSig false "subtractOne" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "subtractOne" ((PVar "output") (PVar "slot") (PVar "one")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "one")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 40))) (EListLit (ELit (LInt 0)) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))))))
(DTypeSig true "emitListRange" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitListRange" ((PVar "state") (PVar "output") (PVar "inclusive")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (ELit (LInt 1))))) (ELam ((PVar "one")) (ELet false (PTuple (PVar "lower") (PVar "upper")) (EApp (EVar "saveBounds") (EVar "output")) (ELet false (PVar "result") (EApp (EVar "freshSlot") (EVar "output")) (ELet false (PVar "loop") (EApp (EVar "freshLabel") (EVar "output")) (ELet false (PVar "next") (EApp (EVar "freshLabel") (EVar "output")) (ELet false (PVar "done") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 14))) (EListLit)) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "result"))) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "compareSlots") (EVar "output")) (EIf (EVar "inclusive") (ELit (LInt 50)) (ELit (LInt 49)))) (EVar "lower")) (EVar "upper")) (ELet false PWild (EApp (EApp (EVar "branchFalse") (EVar "output")) (EVar "done")) (ELet false PWild (EIf (EApp (EVar "not") (EVar "inclusive")) (EApp (EApp (EApp (EVar "subtractOne") (EVar "output")) (EVar "upper")) (EVar "one")) (ELit LUnit)) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "loop"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "upper"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "result"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 13))) (EListLit)) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "result"))) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "compareSlots") (EVar "output")) (ELit (LInt 47))) (EVar "lower")) (EVar "upper")) (ELet false PWild (EApp (EApp (EVar "branchFalse") (EVar "output")) (EVar "next")) (ELet false PWild (EApp (EApp (EVar "jump") (EVar "output")) (EVar "done")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "next"))) (ELet false PWild (EApp (EApp (EApp (EVar "subtractOne") (EVar "output")) (EVar "upper")) (EVar "one")) (ELet false PWild (EApp (EApp (EVar "jump") (EVar "output")) (EVar "loop")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "result")))))))))))))))))))))))))))))
(DTypeSig false "runtimeCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "runtimeCall" ((PVar "state") (PVar "output") (PVar "key") (PVar "arity")) (EMatch (ETuple (EApp (EVar "vmExtern") (EVar "key")) (EApp (EVar "runtimeAbi") (EVar "key"))) (arm (PTuple (PCon "Ok" (PCon "VmCSymbol" PWild)) (PCon "Some" (PVar "shape"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "shape") "loweredCoreArity") (EVar "arity")))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "RuntimeExtern") (EVar "key")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 36))) (EListLit (EVar "index") (EVar "arity") (ELit (LInt 0)))))))) (arm (PTuple (PCon "Ok" (PCon "VmOpcode" (PVar "opcode"))) (PCon "Some" (PVar "shape"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "shape") "loweredCoreArity") (EVar "arity")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "inlineShape") (EVar "key")) (EVar "opcode")) (EVar "arity"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "row") (PVar "operands")) () (EIf (EBinOp "==" (EFieldAccess (EVar "row") "flow") (EVar "Next")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands"))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "range runtime helper cannot terminate control flow"))))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "range runtime helper has no matching ABI: ")) (EVar "key"))))))
(DTypeSig false "rangeCount" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int"))))))))
(DFunDef false "rangeCount" ((PVar "output") (PVar "lower") (PVar "upper") (PVar "zero") (PVar "one") (PVar "inclusive")) (EBlock (DoLet false false (PVar "count") (EApp (EVar "freshSlot") (EVar "output"))) (DoLet false false (PVar "empty") (EApp (EVar "freshLabel") (EVar "output"))) (DoLet false false (PVar "done") (EApp (EVar "freshLabel") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "compareSlots") (EVar "output")) (EIf (EVar "inclusive") (ELit (LInt 50)) (ELit (LInt 49)))) (EVar "lower")) (EVar "upper"))) (DoExpr (EApp (EApp (EVar "branchFalse") (EVar "output")) (EVar "empty"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "upper")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "lower")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 40))) (EListLit (ELit (LInt 0)) (ELit (LInt 0))))) (DoExpr (EIf (EVar "inclusive") (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "one")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 38))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "count")))) (DoExpr (EApp (EApp (EVar "jump") (EVar "output")) (EVar "done"))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "empty")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "zero")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "count")))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done")))) (DoExpr (EVar "count"))))
(DTypeSig true "emitArrayRange" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitArrayRange" ((PVar "state") (PVar "output") (PVar "inclusive")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (ELit (LInt 0))))) (ELam ((PVar "zero")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (ELit (LInt 1))))) (ELam ((PVar "one")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EVar "LUnit"))) (ELam ((PVar "unit")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (ELit (LInt 8))))) (ELam ((PVar "wordBytes")) (ELet false (PTuple (PVar "lower") (PVar "upper")) (EApp (EVar "saveBounds") (EVar "output")) (ELet false (PVar "count") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rangeCount") (EVar "output")) (EVar "lower")) (EVar "upper")) (EVar "zero")) (EVar "one")) (EVar "inclusive")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "count"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "one"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 38))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "wordBytes"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 42))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit)) (ELet false (PVar "result") (EApp (EVar "freshSlot") (EVar "output")) (ELet false (PVar "index") (EApp (EVar "freshSlot") (EVar "output")) (ELet false (PVar "loop") (EApp (EVar "freshLabel") (EVar "output")) (ELet false (PVar "done") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "count"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "unit"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "runtimeCall") (EVar "state")) (EVar "output")) (ELit (LString "arrayMake"))) (ELit (LInt 2)))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "result"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "zero"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "index"))) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "loop"))) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "compareSlots") (EVar "output")) (ELit (LInt 49))) (EVar "index")) (EVar "count")) (ELet false PWild (EApp (EApp (EVar "branchFalse") (EVar "output")) (EVar "done")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "index"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "lower"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "index"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 38))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "result"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "runtimeCall") (EVar "state")) (EVar "output")) (ELit (LString "arraySetUnsafe"))) (ELit (LInt 3)))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit)) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "index"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "one"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 38))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "index"))) (ELet false PWild (EApp (EApp (EVar "jump") (EVar "output")) (EVar "loop")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "result")))))))))))))))))))))))))))))))))))))))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "FunctionEmit" false) (mem "EmitFault" false) (mem "failure" false) (mem "freshSlot" false) (mem "freshLabel" false) (mem "instruction" false) (mem "write" false) (mem "literal" false) (mem "reference" false))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Reference" true))))
(DUse false (UseGroup ("backend" "bc_extern") ((mem "vmExtern" false) (mem "VmLowering" true))))
(DUse false (UseGroup ("backend" "bc_emit_extern") ((mem "inlineShape" false))))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "Flow" true))))
(DUse false (UseGroup ("types" "runtime_abi") ((mem "runtimeAbi" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DTypeSig false "saveBounds" (TyFun (TyCon "FunctionEmit") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "saveBounds" ((PVar "output")) (EBlock (DoLet false false (PVar "upper") (EApp (EVar "freshSlot") (EVar "output"))) (DoLet false false (PVar "lower") (EApp (EVar "freshSlot") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "upper")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "lower")))) (DoExpr (ETuple (EVar "lower") (EVar "upper")))))
(DTypeSig false "jump" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "jump" ((PVar "output") (PVar "target")) (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "target"))))))
(DTypeSig false "branchFalse" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "branchFalse" ((PVar "output") (PVar "target")) (EApp (EApp (EVar "write") (EVar "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EVar "target"))))))
(DTypeSig false "compareSlots" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "compareSlots" ((PVar "output") (PVar "opcode") (PVar "left") (PVar "right")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "left")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "right")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EListLit (ELit (LInt 0)))))))
(DTypeSig false "subtractOne" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "subtractOne" ((PVar "output") (PVar "slot") (PVar "one")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "slot")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "one")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 40))) (EListLit (ELit (LInt 0)) (ELit (LInt 0))))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))))))
(DTypeSig true "emitListRange" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitListRange" ((PVar "state") (PVar "output") (PVar "inclusive")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (ELit (LInt 1))))) (ELam ((PVar "one")) (ELet false (PTuple (PVar "lower") (PVar "upper")) (EApp (EVar "saveBounds") (EVar "output")) (ELet false (PVar "result") (EApp (EVar "freshSlot") (EVar "output")) (ELet false (PVar "loop") (EApp (EVar "freshLabel") (EVar "output")) (ELet false (PVar "next") (EApp (EVar "freshLabel") (EVar "output")) (ELet false (PVar "done") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 14))) (EListLit)) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "result"))) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "compareSlots") (EVar "output")) (EIf (EVar "inclusive") (ELit (LInt 50)) (ELit (LInt 49)))) (EVar "lower")) (EVar "upper")) (ELet false PWild (EApp (EApp (EVar "branchFalse") (EVar "output")) (EVar "done")) (ELet false PWild (EIf (EApp (EVar "not") (EVar "inclusive")) (EApp (EApp (EApp (EVar "subtractOne") (EVar "output")) (EVar "upper")) (EVar "one")) (ELit LUnit)) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "loop"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "upper"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "result"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 13))) (EListLit)) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "result"))) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "compareSlots") (EVar "output")) (ELit (LInt 47))) (EVar "lower")) (EVar "upper")) (ELet false PWild (EApp (EApp (EVar "branchFalse") (EVar "output")) (EVar "next")) (ELet false PWild (EApp (EApp (EVar "jump") (EVar "output")) (EVar "done")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "next"))) (ELet false PWild (EApp (EApp (EApp (EVar "subtractOne") (EVar "output")) (EVar "upper")) (EVar "one")) (ELet false PWild (EApp (EApp (EVar "jump") (EVar "output")) (EVar "loop")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "result")))))))))))))))))))))))))))))
(DTypeSig false "runtimeCall" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "runtimeCall" ((PVar "state") (PVar "output") (PVar "key") (PVar "arity")) (EMatch (ETuple (EApp (EVar "vmExtern") (EVar "key")) (EApp (EVar "runtimeAbi") (EVar "key"))) (arm (PTuple (PCon "Ok" (PCon "VmCSymbol" PWild)) (PCon "Some" (PVar "shape"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "shape") "loweredCoreArity") (EVar "arity")))) (EBlock (DoLet false false (PVar "index") (EApp (EApp (EVar "reference") (EVar "state")) (EApp (EVar "RuntimeExtern") (EVar "key")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 36))) (EListLit (EMethodRef "index") (EVar "arity") (ELit (LInt 0)))))))) (arm (PTuple (PCon "Ok" (PCon "VmOpcode" (PVar "opcode"))) (PCon "Some" (PVar "shape"))) ((GBool (EBinOp "==" (EFieldAccess (EVar "shape") "loweredCoreArity") (EVar "arity")))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "inlineShape") (EVar "key")) (EVar "opcode")) (EVar "arity"))) (ELam ((PVar "__do_x")) (EMatch (EVar "__do_x") (arm (PTuple (PVar "row") (PVar "operands")) () (EIf (EBinOp "==" (EFieldAccess (EVar "row") "flow") (EVar "Next")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (EVar "opcode")) (EVar "operands"))) (EApp (EApp (EVar "failure") (EVar "output")) (ELit (LString "range runtime helper cannot terminate control flow"))))))))) (arm PWild () (EApp (EApp (EVar "failure") (EVar "output")) (EBinOp "++" (ELit (LString "range runtime helper has no matching ABI: ")) (EVar "key"))))))
(DTypeSig false "rangeCount" (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyCon "Int"))))))))
(DFunDef false "rangeCount" ((PVar "output") (PVar "lower") (PVar "upper") (PVar "zero") (PVar "one") (PVar "inclusive")) (EBlock (DoLet false false (PVar "count") (EApp (EVar "freshSlot") (EVar "output"))) (DoLet false false (PVar "empty") (EApp (EVar "freshLabel") (EVar "output"))) (DoLet false false (PVar "done") (EApp (EVar "freshLabel") (EVar "output"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "compareSlots") (EVar "output")) (EIf (EVar "inclusive") (ELit (LInt 50)) (ELit (LInt 49)))) (EVar "lower")) (EVar "upper"))) (DoExpr (EApp (EApp (EVar "branchFalse") (EVar "output")) (EMethodRef "empty"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "upper")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "lower")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 40))) (EListLit (ELit (LInt 0)) (ELit (LInt 0))))) (DoExpr (EIf (EVar "inclusive") (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "one")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 38))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EDictApp "count")))) (DoExpr (EApp (EApp (EVar "jump") (EVar "output")) (EVar "done"))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EMethodRef "empty")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "zero")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EDictApp "count")))) (DoExpr (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done")))) (DoExpr (EDictApp "count"))))
(DTypeSig true "emitArrayRange" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "emitArrayRange" ((PVar "state") (PVar "output") (PVar "inclusive")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (ELit (LInt 0))))) (ELam ((PVar "zero")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (ELit (LInt 1))))) (ELam ((PVar "one")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EVar "LUnit"))) (ELam ((PVar "unit")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EVar "state")) (EApp (EVar "LInt") (ELit (LInt 8))))) (ELam ((PVar "wordBytes")) (ELet false (PTuple (PVar "lower") (PVar "upper")) (EApp (EVar "saveBounds") (EVar "output")) (ELet false (PVar "count") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "rangeCount") (EVar "output")) (EVar "lower")) (EVar "upper")) (EVar "zero")) (EVar "one")) (EVar "inclusive")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EDictApp "count"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "one"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 38))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "wordBytes"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 42))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit)) (ELet false (PVar "result") (EApp (EVar "freshSlot") (EVar "output")) (ELet false (PVar "index") (EApp (EVar "freshSlot") (EVar "output")) (ELet false (PVar "loop") (EApp (EVar "freshLabel") (EVar "output")) (ELet false (PVar "done") (EApp (EVar "freshLabel") (EVar "output")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EDictApp "count"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "unit"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "runtimeCall") (EVar "state")) (EVar "output")) (ELit (LString "arrayMake"))) (ELit (LInt 2)))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EVar "result"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "zero"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EMethodRef "index"))) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "loop"))) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "compareSlots") (EVar "output")) (ELit (LInt 49))) (EMethodRef "index")) (EDictApp "count")) (ELet false PWild (EApp (EApp (EVar "branchFalse") (EVar "output")) (EVar "done")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EMethodRef "index"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "lower"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EMethodRef "index"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 38))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "result"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "runtimeCall") (EVar "state")) (EVar "output")) (ELit (LString "arraySetUnsafe"))) (ELit (LInt 3)))) (ELam (PWild) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 3))) (EListLit)) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EMethodRef "index"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 0))) (EListLit (EVar "one"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 38))) (EListLit (ELit (LInt 0)) (ELit (LInt 0)))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 2))) (EListLit (EMethodRef "index"))) (ELet false PWild (EApp (EApp (EVar "jump") (EVar "output")) (EVar "loop")) (ELet false PWild (EApp (EApp (EVar "write") (EVar "output")) (EApp (EVar "Label") (EVar "done"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EVar "output")) (ELit (LInt 1))) (EListLit (EVar "result")))))))))))))))))))))))))))))))))))))))))))))))))
