# META
source_lines=265
stages=DESUGAR,MARK
# SOURCE
import backend.bc_emit_state.{
  EmitState, FunctionEmit, EmitFault, failure, instruction, write, freshSlot,
  freshLabel, literal
}
import backend.bc_frames.{SlotBinding}
import backend.bc_emit_prim.{ScalarOp(..), binaryPrimitive}
import backend.bc_emit_data.{constructorInfo, fieldRead}
import ir.core_ir.{CExpr(..)}
import backend.bc_asm.{AsmItem(..), AsmOperand(..)}
import frontend.ast.{Pat(..), Lit(..)}
import frontend.runtime_constructors.{RuntimeCtorId(..), namedRuntimeCtor}
import ir.core_walk.{patBinders}
import map as M

-- Matching reads an immutable saved value. Every failed alternative can reuse
-- it, and every exit preserves the operand stack below the matched value.
-- `proven` says the value is known to match, so a head is not tested: the
-- pattern only binds.
data PatternEmit = PatternEmit {
  state : EmitState,
  output : FunctionEmit,
  bindings : M.Map String Int,
  failure : Int,
  proven : Bool,
}

export
patternCanFail : Pat -> Bool
patternCanFail (PVar _ _ _ | PWild) = False
patternCanFail (PAs _ _ _ pattern | PAnn pattern _ | PLoc _ pattern) =
  patternCanFail pattern
patternCanFail _ = True

bindSlot : PatternEmit -> String -> Int -> Result EmitFault Unit
bindSlot env name input = match M.get name env.bindings
  Some slot if slot == input => Ok ()
  Some slot =>
    instruction env.output 1 [input]
    Ok (instruction env.output 2 [slot])
  None => failure env.output "pattern binder has no frame slot"

checkHead : PatternEmit -> Int -> Int -> List Int -> Unit
checkHead env input opcode operands =
  if env.proven then
    ()
  else
    instruction env.output 1 [input]
    instruction env.output opcode operands
    write env.output (Emit 20 [LabelTarget env.failure])

checkLiteral : PatternEmit -> Int -> Lit -> Result EmitFault Unit
checkLiteral env input value =
  if env.proven then
    Ok ()
  else do
    index <- literal env.state value
    Ok (checkHead env input 22 [index])

-- `owner` is the constructor the value matched, "" for a tuple or a cons cell.
fieldPattern : PatternEmit ->
  Int ->
  String ->
  Int ->
  Pat ->
  Result EmitFault Unit
fieldPattern env input owner ordinal = go
  where
    go PWild = Ok ()
    go (PAnn pattern _ | PLoc _ pattern) = go pattern
    go pattern =
      if env.proven && isEmpty (patBinders pattern) then
        Ok ()
      else
        let (opcode, operands) = fieldRead owner ordinal
        instruction env.output 1 [input]
        instruction env.output opcode operands
        consumePattern env pattern

fieldPatterns : PatternEmit ->
  Int ->
  String ->
  List Pat ->
  Result EmitFault Unit
fieldPatterns env input owner = go 0
  where
    go _ [] = Ok ()
    go ordinal (pattern :: rest) = do
      fieldPattern env input owner ordinal pattern
      go (ordinal + 1) rest

constructorPattern : PatternEmit ->
  Int ->
  String ->
  List Pat ->
  Result EmitFault Unit
constructorPattern env input name patterns =
  match constructorInfo env.state name
    Some (constant, arity) if arity == length patterns =>
      checkHead env input 21 [constant]
      fieldPatterns env input name patterns
    Some _ =>
      failure
        env.output
        "constructor pattern arity disagrees with its declaration"
    None => match (namedRuntimeCtor name, patterns)
      (Some RuntimeTrue, []) => checkLiteral env input (LBool True)
      (Some RuntimeFalse, []) => checkLiteral env input (LBool False)
      (Some RuntimeNil, []) => Ok (checkHead env input 25 [])
      (Some RuntimeCons, [head, tail]) =>
        matchPattern env input (PCons head tail)
      _ => failure env.output "constructor pattern has no supported identity"

rangePattern : PatternEmit -> Int -> Lit -> Lit -> Bool -> Result EmitFault Unit
rangePattern env input lo hi inclusive = match (lo, hi)
  (LInt _, LInt _) | (LChar _, LChar _) => do
    (ScalarOp lower kind _) <- binaryPrimitive "<=" "" (CLit lo) (CLit hi)
    (ScalarOp upper _ _) <- binaryPrimitive
      (if inclusive then "<=" else "<")
      ""
      (CLit lo)
      (CLit hi)
    lowerIndex <- literal env.state lo
    upperIndex <- literal env.state hi
    let _ = instruction env.output 0 [lowerIndex]
    let _ = instruction env.output 1 [input]
    let _ = instruction env.output lower [kind]
    let _ = write env.output (Emit 20 [LabelTarget env.failure])
    let _ = instruction env.output 1 [input]
    let _ = instruction env.output 0 [upperIndex]
    let _ = instruction env.output upper [kind]
    Ok (write env.output (Emit 20 [LabelTarget env.failure]))
  _ => failure env.output "range bounds must be matching Int or Char literals"

binderNames : Pat -> List String
binderNames pattern =
  M.keys (M.fromList (map (name => (name, ())) (patBinders pattern)))

alternatives : PatternEmit -> Int -> List Pat -> Result EmitFault Unit
alternatives env _ [] = failure env.output "empty alternative pattern"
alternatives env input (patterns@(first :: _)) =
  let names = binderNames first
  if any (pattern => binderNames pattern /= names) patterns then
    failure env.output "alternative patterns bind different names"
  else
    let done = freshLabel env.output
    do
      alternativeArms env input done patterns
      Ok (write env.output (Label done))

alternativeArms : PatternEmit -> Int -> Int -> List Pat -> Result EmitFault Unit
alternativeArms env input done = go
  where
    go [] = Ok ()
    go [pattern] = matchPattern env input pattern
    go (pattern :: rest) = do
      let next = freshLabel env.output
      matchPattern { env | failure = next } input pattern
      let _ = write env.output (Emit 19 [LabelTarget done])
      let _ = write env.output (Label next)
      go rest

matchPattern : PatternEmit -> Int -> Pat -> Result EmitFault Unit
matchPattern env input = go
  where
    go (PVar name _ _) = bindSlot env name input
    go PWild = Ok ()
    go (PLit LUnit) = Ok (checkHead env input 26 [])
    go (PLit value) = checkLiteral env input value
    go (PCon name _ patterns) = constructorPattern env input name patterns
    go (PCons head tail) = do
      let _ = checkHead env input 24 []
      fieldPattern env input "" 0 head
      fieldPattern env input "" 1 tail
    go (PTuple patterns) =
      checkHead env input 23 [length patterns]
      fieldPatterns env input "" patterns
    go (PList []) = Ok (checkHead env input 25 [])
    go (PList (head :: rest)) = go (PCons head (PList rest))
    go (PAs name _ _ pattern) = do
      bindSlot env name input
      go pattern
    -- Which alternative holds, and whether a value is in a range, is not
    -- something a proven match says: these test as an unproven one does.
    go (POr patterns) = alternatives { env | proven = False } input patterns
    go (PAnn pattern _ | PLoc _ pattern) = go pattern
    go (PRng lo hi inclusive) =
      rangePattern { env | proven = False } input lo hi inclusive
    go (PRec _ _ _ _) =
      failure
        env.output
        "record pattern emission is not supported yet: core_ir_lower rewritePat turns a record pattern of a declared type into a positional constructor pattern"

patternEnv : EmitState ->
  FunctionEmit ->
  Pat ->
  List SlotBinding ->
  Int ->
  Result EmitFault PatternEmit
patternEnv state output pattern bindings failed =
  let slots =
    M.fromList
      (map (binding => ((binding : SlotBinding).name, binding.slot)) bindings)
  let env = PatternEmit state output slots failed False
  if any (binding => (binding : SlotBinding).cell) bindings then
    failure
      env.output
      "recursive pattern cells are not supported yet: bc_frames allocates cells only for recursive lets, which bc_emit_bindings emits without emitPattern"
  else if M.keys slots /= binderNames pattern then
    failure env.output "pattern binders disagree with frame metadata"
  else
    Ok env

-- Parameters already occupy frame slots, including when a previous clause
-- fell through. Inspect the incoming word in place.
export
emitParameter : EmitState ->
  FunctionEmit ->
  Int ->
  Pat ->
  List SlotBinding ->
  Int ->
  Result EmitFault Unit
emitParameter state output slot pattern bindings failed = do
  env <- patternEnv state output pattern bindings failed
  matchPattern env slot pattern

-- The pattern of an arm that a decision tree has selected outright: the path to
-- the leaf tested every head of it, so the slot's value is only taken apart.
export
emitProven : EmitState ->
  FunctionEmit ->
  Int ->
  Pat ->
  List SlotBinding ->
  Int ->
  Result EmitFault Unit
emitProven state output slot pattern bindings failed = do
  env <- patternEnv state output pattern bindings failed
  matchPattern { env | proven = True } slot pattern

-- A let or a guard's bind consumes its input from the operand stack.
export
emitPattern : EmitState ->
  FunctionEmit ->
  Pat ->
  List SlotBinding ->
  Int ->
  Result EmitFault Unit
emitPattern state output pattern bindings failed = do
  env <- patternEnv state output pattern bindings failed
  consumePattern env pattern

-- A binder consumes the operand directly. A refutable pattern retains its
-- subject so that a failed alternative can try the same value again.
consumePattern : PatternEmit -> Pat -> Result EmitFault Unit
consumePattern env (PVar name _ _) = match M.get name env.bindings
  Some slot => Ok (instruction env.output 2 [slot])
  None => failure env.output "pattern binder has no frame slot"
consumePattern env PWild = Ok (instruction env.output 3 [])
consumePattern env (PAnn pattern _ | PLoc _ pattern) =
  consumePattern env pattern
consumePattern env pattern =
  let input = freshSlot env.output
  instruction env.output 2 [input]
  matchPattern env input pattern
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "FunctionEmit" false) (mem "EmitFault" false) (mem "failure" false) (mem "instruction" false) (mem "write" false) (mem "freshSlot" false) (mem "freshLabel" false) (mem "literal" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "SlotBinding" false))))
(DUse false (UseGroup ("backend" "bc_emit_prim") ((mem "ScalarOp" true) (mem "binaryPrimitive" false))))
(DUse false (UseGroup ("backend" "bc_emit_data") ((mem "constructorInfo" false) (mem "fieldRead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Lit" true))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeCtorId" true) (mem "namedRuntimeCtor" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseAlias ("map") "M"))
(DData Private "PatternEmit" () ((variant "PatternEmit" (ConNamed (field "state" (TyCon "EmitState")) (field "output" (TyCon "FunctionEmit")) (field "bindings" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int"))) (field "failure" (TyCon "Int")) (field "proven" (TyCon "Bool"))))) ())
(DTypeSig true "patternCanFail" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patternCanFail" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild"))) (EVar "False"))
(DFunDef false "patternCanFail" ((POr (PCon "PAs" PWild PWild PWild (PVar "pattern")) (PCon "PAnn" (PVar "pattern") PWild) (PCon "PLoc" PWild (PVar "pattern")))) (EApp (EVar "patternCanFail") (EVar "pattern")))
(DFunDef false "patternCanFail" (PWild) (EVar "True"))
(DTypeSig false "bindSlot" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "bindSlot" ((PVar "env") (PVar "name") (PVar "input")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "Some" (PVar "slot")) ((GBool (EBinOp "==" (EVar "slot") (EVar "input")))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "slot")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))))))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "pattern binder has no frame slot"))))))
(DTypeSig false "checkHead" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "checkHead" ((PVar "env") (PVar "input") (PVar "opcode") (PVar "operands")) (EIf (EFieldAccess (EVar "env") "proven") (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EVar "operands"))) (DoExpr (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EFieldAccess (EVar "env") "failure")))))))))
(DTypeSig false "checkLiteral" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Lit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "checkLiteral" ((PVar "env") (PVar "input") (PVar "value")) (EIf (EFieldAccess (EVar "env") "proven") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EVar "value"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 22))) (EListLit (EVar "index"))))))))
(DTypeSig false "fieldPattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "fieldPattern" ((PVar "env") (PVar "input") (PVar "owner") (PVar "ordinal")) (ELetGroup ((lgb "go" (clause ((PCon "PWild")) (EApp (EVar "Ok") (ELit LUnit))) (clause ((POr (PCon "PAnn" (PVar "pattern") PWild) (PCon "PLoc" PWild (PVar "pattern")))) (EApp (EVar "go") (EVar "pattern"))) (clause ((PVar "pattern")) (EIf (EBinOp "&&" (EFieldAccess (EVar "env") "proven") (EApp (EVar "isEmpty") (EApp (EVar "patBinders") (EVar "pattern")))) (EApp (EVar "Ok") (ELit LUnit)) (EBlock (DoLet false false (PTuple (PVar "opcode") (PVar "operands")) (EApp (EApp (EVar "fieldRead") (EVar "owner")) (EVar "ordinal"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EVar "operands"))) (DoExpr (EApp (EApp (EVar "consumePattern") (EVar "env")) (EVar "pattern")))))))) (EVar "go")))
(DTypeSig false "fieldPatterns" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "fieldPatterns" ((PVar "env") (PVar "input") (PVar "owner")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "ordinal") (PCons (PVar "pattern") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "fieldPattern") (EVar "env")) (EVar "input")) (EVar "owner")) (EVar "ordinal")) (EVar "pattern"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "ordinal") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "constructorPattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "constructorPattern" ((PVar "env") (PVar "input") (PVar "name") (PVar "patterns")) (EMatch (EApp (EApp (EVar "constructorInfo") (EFieldAccess (EVar "env") "state")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) ((GBool (EBinOp "==" (EVar "arity") (EApp (EVar "length") (EVar "patterns"))))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 21))) (EListLit (EVar "constant")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fieldPatterns") (EVar "env")) (EVar "input")) (EVar "name")) (EVar "patterns"))))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "constructor pattern arity disagrees with its declaration")))) (arm (PCon "None") () (EMatch (ETuple (EApp (EVar "namedRuntimeCtor") (EVar "name")) (EVar "patterns")) (arm (PTuple (PCon "Some" (PCon "RuntimeTrue")) (PList)) () (EApp (EApp (EApp (EVar "checkLiteral") (EVar "env")) (EVar "input")) (EApp (EVar "LBool") (EVar "True")))) (arm (PTuple (PCon "Some" (PCon "RuntimeFalse")) (PList)) () (EApp (EApp (EApp (EVar "checkLiteral") (EVar "env")) (EVar "input")) (EApp (EVar "LBool") (EVar "False")))) (arm (PTuple (PCon "Some" (PCon "RuntimeNil")) (PList)) () (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 25))) (EListLit)))) (arm (PTuple (PCon "Some" (PCon "RuntimeCons")) (PList (PVar "head") (PVar "tail"))) () (EApp (EApp (EApp (EVar "matchPattern") (EVar "env")) (EVar "input")) (EApp (EApp (EVar "PCons") (EVar "head")) (EVar "tail")))) (arm PWild () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "constructor pattern has no supported identity"))))))))
(DTypeSig false "rangePattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Lit") (TyFun (TyCon "Lit") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "rangePattern" ((PVar "env") (PVar "input") (PVar "lo") (PVar "hi") (PVar "inclusive")) (EMatch (ETuple (EVar "lo") (EVar "hi")) (arm (POr (PTuple (PCon "LInt" PWild) (PCon "LInt" PWild)) (PTuple (PCon "LChar" PWild) (PCon "LChar" PWild))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "binaryPrimitive") (ELit (LString "<="))) (ELit (LString ""))) (EApp (EVar "CLit") (EVar "lo"))) (EApp (EVar "CLit") (EVar "hi")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "lower") (PVar "kind") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "binaryPrimitive") (EIf (EVar "inclusive") (ELit (LString "<=")) (ELit (LString "<")))) (ELit (LString ""))) (EApp (EVar "CLit") (EVar "lo"))) (EApp (EVar "CLit") (EVar "hi")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "upper") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EVar "lo"))) (ELam ((PVar "lowerIndex")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EVar "hi"))) (ELam ((PVar "upperIndex")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 0))) (EListLit (EVar "lowerIndex"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "lower")) (EListLit (EVar "kind"))) (ELet false PWild (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EFieldAccess (EVar "env") "failure"))))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 0))) (EListLit (EVar "upperIndex"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "upper")) (EListLit (EVar "kind"))) (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EFieldAccess (EVar "env") "failure")))))))))))))))))))))))))) (arm PWild () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "range bounds must be matching Int or Char literals"))))))
(DTypeSig false "binderNames" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "binderNames" ((PVar "pattern")) (EApp (EVar "M.keys") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (ETuple (EVar "name") (ELit LUnit)))) (EApp (EVar "patBinders") (EVar "pattern"))))))
(DTypeSig false "alternatives" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "alternatives" ((PVar "env") PWild (PList)) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "empty alternative pattern"))))
(DFunDef false "alternatives" ((PVar "env") (PVar "input") (PAs "patterns" (PCons (PVar "first") PWild))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "binderNames") (EVar "first"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "pattern")) (EBinOp "/=" (EApp (EVar "binderNames") (EVar "pattern")) (EVar "names")))) (EVar "patterns")) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "alternative patterns bind different names"))) (EBlock (DoLet false false (PVar "done") (EApp (EVar "freshLabel") (EFieldAccess (EVar "env") "output"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "alternativeArms") (EVar "env")) (EVar "input")) (EVar "done")) (EVar "patterns"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EVar "Label") (EVar "done"))))))))))))
(DTypeSig false "alternativeArms" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "alternativeArms" ((PVar "env") (PVar "input") (PVar "done")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PList (PVar "pattern"))) (EApp (EApp (EApp (EVar "matchPattern") (EVar "env")) (EVar "input")) (EVar "pattern"))) (clause ((PCons (PVar "pattern") (PVar "rest"))) (ELet false (PVar "next") (EApp (EVar "freshLabel") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "matchPattern") (ERecordUpdate (EVar "env") ((fa "failure" (EVar "next"))))) (EVar "input")) (EVar "pattern"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "done"))))) (ELet false PWild (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EVar "Label") (EVar "next"))) (EApp (EVar "go") (EVar "rest")))))))))) (EVar "go")))
(DTypeSig false "matchPattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "matchPattern" ((PVar "env") (PVar "input")) (ELetGroup ((lgb "go" (clause ((PCon "PVar" (PVar "name") PWild PWild)) (EApp (EApp (EApp (EVar "bindSlot") (EVar "env")) (EVar "name")) (EVar "input"))) (clause ((PCon "PWild")) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCon "PLit" (PCon "LUnit"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 26))) (EListLit)))) (clause ((PCon "PLit" (PVar "value"))) (EApp (EApp (EApp (EVar "checkLiteral") (EVar "env")) (EVar "input")) (EVar "value"))) (clause ((PCon "PCon" (PVar "name") PWild (PVar "patterns"))) (EApp (EApp (EApp (EApp (EVar "constructorPattern") (EVar "env")) (EVar "input")) (EVar "name")) (EVar "patterns"))) (clause ((PCon "PCons" (PVar "head") (PVar "tail"))) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 24))) (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "fieldPattern") (EVar "env")) (EVar "input")) (ELit (LString ""))) (ELit (LInt 0))) (EVar "head"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "fieldPattern") (EVar "env")) (EVar "input")) (ELit (LString ""))) (ELit (LInt 1))) (EVar "tail")))))) (clause ((PCon "PTuple" (PVar "patterns"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 23))) (EListLit (EApp (EVar "length") (EVar "patterns"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fieldPatterns") (EVar "env")) (EVar "input")) (ELit (LString ""))) (EVar "patterns"))))) (clause ((PCon "PList" (PList))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 25))) (EListLit)))) (clause ((PCon "PList" (PCons (PVar "head") (PVar "rest")))) (EApp (EVar "go") (EApp (EApp (EVar "PCons") (EVar "head")) (EApp (EVar "PList") (EVar "rest"))))) (clause ((PCon "PAs" (PVar "name") PWild PWild (PVar "pattern"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindSlot") (EVar "env")) (EVar "name")) (EVar "input"))) (ELam (PWild) (EApp (EVar "go") (EVar "pattern"))))) (clause ((PCon "POr" (PVar "patterns"))) (EApp (EApp (EApp (EVar "alternatives") (ERecordUpdate (EVar "env") ((fa "proven" (EVar "False"))))) (EVar "input")) (EVar "patterns"))) (clause ((POr (PCon "PAnn" (PVar "pattern") PWild) (PCon "PLoc" PWild (PVar "pattern")))) (EApp (EVar "go") (EVar "pattern"))) (clause ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EApp (EApp (EApp (EApp (EApp (EVar "rangePattern") (ERecordUpdate (EVar "env") ((fa "proven" (EVar "False"))))) (EVar "input")) (EVar "lo")) (EVar "hi")) (EVar "inclusive"))) (clause ((PCon "PRec" PWild PWild PWild PWild)) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "record pattern emission is not supported yet: core_ir_lower rewritePat turns a record pattern of a declared type into a positional constructor pattern")))))) (EVar "go")))
(DTypeSig false "patternEnv" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "PatternEmit"))))))))
(DFunDef false "patternEnv" ((PVar "state") (PVar "output") (PVar "pattern") (PVar "bindings") (PVar "failed")) (EBlock (DoLet false false (PVar "slots") (EApp (EVar "M.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "binding")) (ETuple (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "name") (EFieldAccess (EVar "binding") "slot")))) (EVar "bindings")))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EVar "PatternEmit") (EVar "state")) (EVar "output")) (EVar "slots")) (EVar "failed")) (EVar "False"))) (DoExpr (EIf (EApp (EApp (EVar "any") (ELam ((PVar "binding")) (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "cell"))) (EVar "bindings")) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "recursive pattern cells are not supported yet: bc_frames allocates cells only for recursive lets, which bc_emit_bindings emits without emitPattern"))) (EIf (EBinOp "/=" (EApp (EVar "M.keys") (EVar "slots")) (EApp (EVar "binderNames") (EVar "pattern"))) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "pattern binders disagree with frame metadata"))) (EApp (EVar "Ok") (EVar "env")))))))
(DTypeSig true "emitParameter" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "emitParameter" ((PVar "state") (PVar "output") (PVar "slot") (PVar "pattern") (PVar "bindings") (PVar "failed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "patternEnv") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam ((PVar "env")) (EApp (EApp (EApp (EVar "matchPattern") (EVar "env")) (EVar "slot")) (EVar "pattern")))))
(DTypeSig true "emitProven" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "emitProven" ((PVar "state") (PVar "output") (PVar "slot") (PVar "pattern") (PVar "bindings") (PVar "failed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "patternEnv") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam ((PVar "env")) (EApp (EApp (EApp (EVar "matchPattern") (ERecordUpdate (EVar "env") ((fa "proven" (EVar "True"))))) (EVar "slot")) (EVar "pattern")))))
(DTypeSig true "emitPattern" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitPattern" ((PVar "state") (PVar "output") (PVar "pattern") (PVar "bindings") (PVar "failed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "patternEnv") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam ((PVar "env")) (EApp (EApp (EVar "consumePattern") (EVar "env")) (EVar "pattern")))))
(DTypeSig false "consumePattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Pat") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "consumePattern" ((PVar "env") (PCon "PVar" (PVar "name") PWild PWild)) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "Some" (PVar "slot")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "pattern binder has no frame slot"))))))
(DFunDef false "consumePattern" ((PVar "env") (PCon "PWild")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 3))) (EListLit))))
(DFunDef false "consumePattern" ((PVar "env") (POr (PCon "PAnn" (PVar "pattern") PWild) (PCon "PLoc" PWild (PVar "pattern")))) (EApp (EApp (EVar "consumePattern") (EVar "env")) (EVar "pattern")))
(DFunDef false "consumePattern" ((PVar "env") (PVar "pattern")) (EBlock (DoLet false false (PVar "input") (EApp (EVar "freshSlot") (EFieldAccess (EVar "env") "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 2))) (EListLit (EVar "input")))) (DoExpr (EApp (EApp (EApp (EVar "matchPattern") (EVar "env")) (EVar "input")) (EVar "pattern")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitState" false) (mem "FunctionEmit" false) (mem "EmitFault" false) (mem "failure" false) (mem "instruction" false) (mem "write" false) (mem "freshSlot" false) (mem "freshLabel" false) (mem "literal" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "SlotBinding" false))))
(DUse false (UseGroup ("backend" "bc_emit_prim") ((mem "ScalarOp" true) (mem "binaryPrimitive" false))))
(DUse false (UseGroup ("backend" "bc_emit_data") ((mem "constructorInfo" false) (mem "fieldRead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("backend" "bc_asm") ((mem "AsmItem" true) (mem "AsmOperand" true))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Pat" true) (mem "Lit" true))))
(DUse false (UseGroup ("frontend" "runtime_constructors") ((mem "RuntimeCtorId" true) (mem "namedRuntimeCtor" false))))
(DUse false (UseGroup ("ir" "core_walk") ((mem "patBinders" false))))
(DUse false (UseAlias ("map") "M"))
(DData Private "PatternEmit" () ((variant "PatternEmit" (ConNamed (field "state" (TyCon "EmitState")) (field "output" (TyCon "FunctionEmit")) (field "bindings" (TyApp (TyApp (TyCon "M.Map") (TyCon "String")) (TyCon "Int"))) (field "failure" (TyCon "Int")) (field "proven" (TyCon "Bool"))))) ())
(DTypeSig true "patternCanFail" (TyFun (TyCon "Pat") (TyCon "Bool")))
(DFunDef false "patternCanFail" ((POr (PCon "PVar" PWild PWild PWild) (PCon "PWild"))) (EVar "False"))
(DFunDef false "patternCanFail" ((POr (PCon "PAs" PWild PWild PWild (PVar "pattern")) (PCon "PAnn" (PVar "pattern") PWild) (PCon "PLoc" PWild (PVar "pattern")))) (EApp (EVar "patternCanFail") (EVar "pattern")))
(DFunDef false "patternCanFail" (PWild) (EVar "True"))
(DTypeSig false "bindSlot" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "bindSlot" ((PVar "env") (PVar "name") (PVar "input")) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "Some" (PVar "slot")) ((GBool (EBinOp "==" (EVar "slot") (EVar "input")))) (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Some" (PVar "slot")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input")))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))))))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "pattern binder has no frame slot"))))))
(DTypeSig false "checkHead" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Unit"))))))
(DFunDef false "checkHead" ((PVar "env") (PVar "input") (PVar "opcode") (PVar "operands")) (EIf (EFieldAccess (EVar "env") "proven") (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EVar "operands"))) (DoExpr (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EFieldAccess (EVar "env") "failure")))))))))
(DTypeSig false "checkLiteral" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Lit") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "checkLiteral" ((PVar "env") (PVar "input") (PVar "value")) (EIf (EFieldAccess (EVar "env") "proven") (EApp (EVar "Ok") (ELit LUnit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EVar "value"))) (ELam ((PVar "index")) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 22))) (EListLit (EMethodRef "index"))))))))
(DTypeSig false "fieldPattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "fieldPattern" ((PVar "env") (PVar "input") (PVar "owner") (PVar "ordinal")) (ELetGroup ((lgb "go" (clause ((PCon "PWild")) (EApp (EVar "Ok") (ELit LUnit))) (clause ((POr (PCon "PAnn" (PVar "pattern") PWild) (PCon "PLoc" PWild (PVar "pattern")))) (EApp (EVar "go") (EVar "pattern"))) (clause ((PVar "pattern")) (EIf (EBinOp "&&" (EFieldAccess (EVar "env") "proven") (EApp (EMethodRef "isEmpty") (EApp (EVar "patBinders") (EVar "pattern")))) (EApp (EVar "Ok") (ELit LUnit)) (EBlock (DoLet false false (PTuple (PVar "opcode") (PVar "operands")) (EApp (EApp (EVar "fieldRead") (EVar "owner")) (EVar "ordinal"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input")))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "opcode")) (EVar "operands"))) (DoExpr (EApp (EApp (EVar "consumePattern") (EVar "env")) (EVar "pattern")))))))) (EVar "go")))
(DTypeSig false "fieldPatterns" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "fieldPatterns" ((PVar "env") (PVar "input") (PVar "owner")) (ELetGroup ((lgb "go" (clause (PWild (PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PVar "ordinal") (PCons (PVar "pattern") (PVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "fieldPattern") (EVar "env")) (EVar "input")) (EVar "owner")) (EVar "ordinal")) (EVar "pattern"))) (ELam (PWild) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "ordinal") (ELit (LInt 1)))) (EVar "rest"))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "constructorPattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "constructorPattern" ((PVar "env") (PVar "input") (PVar "name") (PVar "patterns")) (EMatch (EApp (EApp (EVar "constructorInfo") (EFieldAccess (EVar "env") "state")) (EVar "name")) (arm (PCon "Some" (PTuple (PVar "constant") (PVar "arity"))) ((GBool (EBinOp "==" (EVar "arity") (EApp (EMethodRef "length") (EVar "patterns"))))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 21))) (EListLit (EVar "constant")))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fieldPatterns") (EVar "env")) (EVar "input")) (EVar "name")) (EVar "patterns"))))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "constructor pattern arity disagrees with its declaration")))) (arm (PCon "None") () (EMatch (ETuple (EApp (EVar "namedRuntimeCtor") (EVar "name")) (EVar "patterns")) (arm (PTuple (PCon "Some" (PCon "RuntimeTrue")) (PList)) () (EApp (EApp (EApp (EVar "checkLiteral") (EVar "env")) (EVar "input")) (EApp (EVar "LBool") (EVar "True")))) (arm (PTuple (PCon "Some" (PCon "RuntimeFalse")) (PList)) () (EApp (EApp (EApp (EVar "checkLiteral") (EVar "env")) (EVar "input")) (EApp (EVar "LBool") (EVar "False")))) (arm (PTuple (PCon "Some" (PCon "RuntimeNil")) (PList)) () (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 25))) (EListLit)))) (arm (PTuple (PCon "Some" (PCon "RuntimeCons")) (PList (PVar "head") (PVar "tail"))) () (EApp (EApp (EApp (EVar "matchPattern") (EVar "env")) (EVar "input")) (EApp (EApp (EVar "PCons") (EVar "head")) (EVar "tail")))) (arm PWild () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "constructor pattern has no supported identity"))))))))
(DTypeSig false "rangePattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Lit") (TyFun (TyCon "Lit") (TyFun (TyCon "Bool") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "rangePattern" ((PVar "env") (PVar "input") (PVar "lo") (PVar "hi") (PVar "inclusive")) (EMatch (ETuple (EVar "lo") (EVar "hi")) (arm (POr (PTuple (PCon "LInt" PWild) (PCon "LInt" PWild)) (PTuple (PCon "LChar" PWild) (PCon "LChar" PWild))) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "binaryPrimitive") (ELit (LString "<="))) (ELit (LString ""))) (EApp (EVar "CLit") (EVar "lo"))) (EApp (EVar "CLit") (EVar "hi")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "lower") (PVar "kind") PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "binaryPrimitive") (EIf (EVar "inclusive") (ELit (LString "<=")) (ELit (LString "<")))) (ELit (LString ""))) (EApp (EVar "CLit") (EVar "lo"))) (EApp (EVar "CLit") (EVar "hi")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "upper") PWild PWild) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EVar "lo"))) (ELam ((PVar "lowerIndex")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "literal") (EFieldAccess (EVar "env") "state")) (EVar "hi"))) (ELam ((PVar "upperIndex")) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 0))) (EListLit (EVar "lowerIndex"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "lower")) (EListLit (EVar "kind"))) (ELet false PWild (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EFieldAccess (EVar "env") "failure"))))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 1))) (EListLit (EVar "input"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 0))) (EListLit (EVar "upperIndex"))) (ELet false PWild (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (EVar "upper")) (EListLit (EVar "kind"))) (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 20))) (EListLit (EApp (EVar "LabelTarget") (EFieldAccess (EVar "env") "failure")))))))))))))))))))))))))) (arm PWild () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "range bounds must be matching Int or Char literals"))))))
(DTypeSig false "binderNames" (TyFun (TyCon "Pat") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "binderNames" ((PVar "pattern")) (EApp (EVar "M.keys") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (ETuple (EVar "name") (ELit LUnit)))) (EApp (EVar "patBinders") (EVar "pattern"))))))
(DTypeSig false "alternatives" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "alternatives" ((PVar "env") PWild (PList)) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "empty alternative pattern"))))
(DFunDef false "alternatives" ((PVar "env") (PVar "input") (PAs "patterns" (PCons (PVar "first") PWild))) (EBlock (DoLet false false (PVar "names") (EApp (EVar "binderNames") (EVar "first"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "pattern")) (EBinOp "/=" (EApp (EVar "binderNames") (EVar "pattern")) (EVar "names")))) (EVar "patterns")) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "alternative patterns bind different names"))) (EBlock (DoLet false false (PVar "done") (EApp (EVar "freshLabel") (EFieldAccess (EVar "env") "output"))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "alternativeArms") (EVar "env")) (EVar "input")) (EVar "done")) (EVar "patterns"))) (ELam (PWild) (EApp (EVar "Ok") (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EVar "Label") (EVar "done"))))))))))))
(DTypeSig false "alternativeArms" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Pat")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))
(DFunDef false "alternativeArms" ((PVar "env") (PVar "input") (PVar "done")) (ELetGroup ((lgb "go" (clause ((PList)) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PList (PVar "pattern"))) (EApp (EApp (EApp (EVar "matchPattern") (EVar "env")) (EVar "input")) (EVar "pattern"))) (clause ((PCons (PVar "pattern") (PVar "rest"))) (ELet false (PVar "next") (EApp (EVar "freshLabel") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "matchPattern") (ERecordUpdate (EVar "env") ((fa "failure" (EVar "next"))))) (EVar "input")) (EVar "pattern"))) (ELam (PWild) (ELet false PWild (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EApp (EVar "Emit") (ELit (LInt 19))) (EListLit (EApp (EVar "LabelTarget") (EVar "done"))))) (ELet false PWild (EApp (EApp (EVar "write") (EFieldAccess (EVar "env") "output")) (EApp (EVar "Label") (EVar "next"))) (EApp (EVar "go") (EVar "rest")))))))))) (EVar "go")))
(DTypeSig false "matchPattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))
(DFunDef false "matchPattern" ((PVar "env") (PVar "input")) (ELetGroup ((lgb "go" (clause ((PCon "PVar" (PVar "name") PWild PWild)) (EApp (EApp (EApp (EVar "bindSlot") (EVar "env")) (EVar "name")) (EVar "input"))) (clause ((PCon "PWild")) (EApp (EVar "Ok") (ELit LUnit))) (clause ((PCon "PLit" (PCon "LUnit"))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 26))) (EListLit)))) (clause ((PCon "PLit" (PVar "value"))) (EApp (EApp (EApp (EVar "checkLiteral") (EVar "env")) (EVar "input")) (EVar "value"))) (clause ((PCon "PCon" (PVar "name") PWild (PVar "patterns"))) (EApp (EApp (EApp (EApp (EVar "constructorPattern") (EVar "env")) (EVar "input")) (EVar "name")) (EVar "patterns"))) (clause ((PCon "PCons" (PVar "head") (PVar "tail"))) (ELet false PWild (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 24))) (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "fieldPattern") (EVar "env")) (EVar "input")) (ELit (LString ""))) (ELit (LInt 0))) (EVar "head"))) (ELam (PWild) (EApp (EApp (EApp (EApp (EApp (EVar "fieldPattern") (EVar "env")) (EVar "input")) (ELit (LString ""))) (ELit (LInt 1))) (EVar "tail")))))) (clause ((PCon "PTuple" (PVar "patterns"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 23))) (EListLit (EApp (EMethodRef "length") (EVar "patterns"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fieldPatterns") (EVar "env")) (EVar "input")) (ELit (LString ""))) (EVar "patterns"))))) (clause ((PCon "PList" (PList))) (EApp (EVar "Ok") (EApp (EApp (EApp (EApp (EVar "checkHead") (EVar "env")) (EVar "input")) (ELit (LInt 25))) (EListLit)))) (clause ((PCon "PList" (PCons (PVar "head") (PVar "rest")))) (EApp (EVar "go") (EApp (EApp (EVar "PCons") (EVar "head")) (EApp (EVar "PList") (EVar "rest"))))) (clause ((PCon "PAs" (PVar "name") PWild PWild (PVar "pattern"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "bindSlot") (EVar "env")) (EVar "name")) (EVar "input"))) (ELam (PWild) (EApp (EVar "go") (EVar "pattern"))))) (clause ((PCon "POr" (PVar "patterns"))) (EApp (EApp (EApp (EVar "alternatives") (ERecordUpdate (EVar "env") ((fa "proven" (EVar "False"))))) (EVar "input")) (EVar "patterns"))) (clause ((POr (PCon "PAnn" (PVar "pattern") PWild) (PCon "PLoc" PWild (PVar "pattern")))) (EApp (EVar "go") (EVar "pattern"))) (clause ((PCon "PRng" (PVar "lo") (PVar "hi") (PVar "inclusive"))) (EApp (EApp (EApp (EApp (EApp (EVar "rangePattern") (ERecordUpdate (EVar "env") ((fa "proven" (EVar "False"))))) (EVar "input")) (EVar "lo")) (EVar "hi")) (EVar "inclusive"))) (clause ((PCon "PRec" PWild PWild PWild PWild)) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "record pattern emission is not supported yet: core_ir_lower rewritePat turns a record pattern of a declared type into a positional constructor pattern")))))) (EVar "go")))
(DTypeSig false "patternEnv" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "PatternEmit"))))))))
(DFunDef false "patternEnv" ((PVar "state") (PVar "output") (PVar "pattern") (PVar "bindings") (PVar "failed")) (EBlock (DoLet false false (PVar "slots") (EApp (EVar "M.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "binding")) (ETuple (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "name") (EFieldAccess (EVar "binding") "slot")))) (EVar "bindings")))) (DoLet false false (PVar "env") (EApp (EApp (EApp (EApp (EApp (EVar "PatternEmit") (EVar "state")) (EVar "output")) (EVar "slots")) (EVar "failed")) (EVar "False"))) (DoExpr (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "binding")) (EFieldAccess (EAnnot (EVar "binding") (TyCon "SlotBinding")) "cell"))) (EVar "bindings")) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "recursive pattern cells are not supported yet: bc_frames allocates cells only for recursive lets, which bc_emit_bindings emits without emitPattern"))) (EIf (EBinOp "/=" (EApp (EVar "M.keys") (EVar "slots")) (EApp (EVar "binderNames") (EVar "pattern"))) (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "pattern binders disagree with frame metadata"))) (EApp (EVar "Ok") (EVar "env")))))))
(DTypeSig true "emitParameter" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "emitParameter" ((PVar "state") (PVar "output") (PVar "slot") (PVar "pattern") (PVar "bindings") (PVar "failed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "patternEnv") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam ((PVar "env")) (EApp (EApp (EApp (EVar "matchPattern") (EVar "env")) (EVar "slot")) (EVar "pattern")))))
(DTypeSig true "emitProven" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Int") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))))))
(DFunDef false "emitProven" ((PVar "state") (PVar "output") (PVar "slot") (PVar "pattern") (PVar "bindings") (PVar "failed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "patternEnv") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam ((PVar "env")) (EApp (EApp (EApp (EVar "matchPattern") (ERecordUpdate (EVar "env") ((fa "proven" (EVar "True"))))) (EVar "slot")) (EVar "pattern")))))
(DTypeSig true "emitPattern" (TyFun (TyCon "EmitState") (TyFun (TyCon "FunctionEmit") (TyFun (TyCon "Pat") (TyFun (TyApp (TyCon "List") (TyCon "SlotBinding")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit"))))))))
(DFunDef false "emitPattern" ((PVar "state") (PVar "output") (PVar "pattern") (PVar "bindings") (PVar "failed")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "patternEnv") (EVar "state")) (EVar "output")) (EVar "pattern")) (EVar "bindings")) (EVar "failed"))) (ELam ((PVar "env")) (EApp (EApp (EVar "consumePattern") (EVar "env")) (EVar "pattern")))))
(DTypeSig false "consumePattern" (TyFun (TyCon "PatternEmit") (TyFun (TyCon "Pat") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Unit")))))
(DFunDef false "consumePattern" ((PVar "env") (PCon "PVar" (PVar "name") PWild PWild)) (EMatch (EApp (EApp (EVar "M.get") (EVar "name")) (EFieldAccess (EVar "env") "bindings")) (arm (PCon "Some" (PVar "slot")) () (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 2))) (EListLit (EVar "slot"))))) (arm (PCon "None") () (EApp (EApp (EVar "failure") (EFieldAccess (EVar "env") "output")) (ELit (LString "pattern binder has no frame slot"))))))
(DFunDef false "consumePattern" ((PVar "env") (PCon "PWild")) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 3))) (EListLit))))
(DFunDef false "consumePattern" ((PVar "env") (POr (PCon "PAnn" (PVar "pattern") PWild) (PCon "PLoc" PWild (PVar "pattern")))) (EApp (EApp (EVar "consumePattern") (EVar "env")) (EVar "pattern")))
(DFunDef false "consumePattern" ((PVar "env") (PVar "pattern")) (EBlock (DoLet false false (PVar "input") (EApp (EVar "freshSlot") (EFieldAccess (EVar "env") "output"))) (DoExpr (EApp (EApp (EApp (EVar "instruction") (EFieldAccess (EVar "env") "output")) (ELit (LInt 2))) (EListLit (EVar "input")))) (DoExpr (EApp (EApp (EApp (EVar "matchPattern") (EVar "env")) (EVar "input")) (EVar "pattern")))))
