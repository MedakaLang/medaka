# META
source_lines=151
stages=DESUGAR,MARK
# SOURCE
import backend.bc_isa.{
  Instruction(..), OperandKind(..), DecodeFault, opcodeAt, encodeInstructions
}
import backend.bc_object.{Constant(..), SwitchArm(..)}
import bytes as B
import map as M
import list.{reverse, zip}

-- Both alternatives are valid operands; their tags distinguish relocation
-- from an immediate index rather than success from failure.
-- lint-disable-next-line rule-clone-type
public export data AsmOperand =
  | Immediate Int
  | LabelTarget Int
  deriving (Eq, Debug)
public export data AsmItem =
  | Label Int
  | Emit Int (List AsmOperand)
  deriving (Eq, Debug)
public export data SwitchCase = SwitchCase Int Int deriving (Eq, Debug)
public export data SwitchTemplate =
  SwitchTemplate (List SwitchCase) Int
  deriving (Eq, Debug)
public export data Assembly = Assembly {
  code : B.Bytes,
  switches : List Constant,
}
public export data AssemblyFault =
  | DuplicateLabel Int
  | MissingLabel Int
  | LabelOutsideCode Int
  | InvalidLabel Int
  | InvalidOpcode Int Int
  | WrongOperandCount Int Int Int
  | WrongOperandKind Int Int
  | CodeTooLarge
  | InvalidEncoding DecodeFault
  deriving (Eq, Debug, Display)

data Layout = Layout { labels : M.Map Int Int, starts : M.Map Int Unit }

layout : List AsmItem -> Result AssemblyFault Layout
layout items = go 0 items empty empty
  where
    go _ [] labels starts = Ok (Layout labels starts)
    go at ((Label label) :: rest) labels starts =
      if label < 0 then
        Err (InvalidLabel label)
      else if M.has label labels then
        Err (DuplicateLabel label)
      else
        go at rest (M.set label at labels) starts
    go at ((Emit opcode operands) :: rest) labels starts = match opcodeAt opcode
      None => Err (InvalidOpcode at opcode)
      Some row =>
        let expected = length row.operands
        let actual = length operands
        let next = at + 1 + 4 * expected
        if expected /= actual then
          Err (WrongOperandCount at expected actual)
        else if next > 4294967295 then
          Err CodeTooLarge
        else
          go next rest labels (M.set at () starts)

labelOffset : Layout -> Int -> Result AssemblyFault Int
labelOffset positions label =
  if label < 0 then
    Err (InvalidLabel label)
  else match M.get label positions.labels
    None => Err (MissingLabel label)
    Some at =>
      if M.has at positions.starts then Ok at else Err (LabelOutsideCode label)

operandValue : Layout ->
  Int ->
  Int ->
  OperandKind ->
  AsmOperand ->
  Result AssemblyFault Int
operandValue positions at index kind operand = match (kind, operand)
  (Target, LabelTarget label) => labelOffset positions label
  (Target, Immediate _) => Err (WrongOperandKind at index)
  (_, LabelTarget _) => Err (WrongOperandKind at index)
  (_, Immediate value) => Ok value

resolveOperands : Layout ->
  Int ->
  List OperandKind ->
  List AsmOperand ->
  Result AssemblyFault (List Int)
resolveOperands positions at kinds operands = go 0 (zip kinds operands) []
  where
    go _ [] values = Ok (reverse values)
    go index ((kind, operand) :: rest) values = do
      value <- operandValue positions at index kind operand
      go (index + 1) rest (value :: values)

resolveCode : Layout -> List AsmItem -> Result AssemblyFault (List Instruction)
resolveCode positions items = go 0 items []
  where
    go _ [] instructions = Ok (reverse instructions)
    go at ((Label _) :: rest) instructions = go at rest instructions
    go at ((Emit opcode operands) :: rest) instructions = match opcodeAt opcode
      None => Err (InvalidOpcode at opcode)
      Some row => do
        values <- resolveOperands positions at row.operands operands
        go
          (at + 1 + 4 * length values)
          rest
          (Instruction opcode values :: instructions)

resolveCases : Layout ->
  List SwitchCase ->
  Result AssemblyFault (List SwitchArm)
resolveCases positions cases = go cases []
  where
    go [] arms = Ok (reverse arms)
    go ((SwitchCase key label) :: rest) arms = do
      target <- labelOffset positions label
      go rest (SwitchArm key target :: arms)

resolveSwitch : Layout -> SwitchTemplate -> Result AssemblyFault Constant
resolveSwitch positions (SwitchTemplate cases fallback) = do
  defaultOffset <- labelOffset positions fallback
  arms <- resolveCases positions cases
  Ok (SwitchConstant arms defaultOffset)

resolveSwitches : Layout ->
  List SwitchTemplate ->
  Result AssemblyFault (List Constant)
resolveSwitches positions templates = go templates []
  where
    go [] constants = Ok (reverse constants)
    go (template :: rest) constants = do
      constant <- resolveSwitch positions template
      go rest (constant :: constants)

-- Switch constants retain template order, so the caller can reserve their pool
-- indices before emitting SWITCH_HEADER instructions. Only branch operands may
-- name labels; every other operand remains in its own index/count space.
export
assemble : List AsmItem -> List SwitchTemplate -> Result AssemblyFault Assembly
assemble items switches = do
  positions <- layout items
  instructions <- resolveCode positions items
  constants <- resolveSwitches positions switches
  code <- match encodeInstructions instructions
    Ok bytes => Ok bytes
    Err fault => Err (InvalidEncoding fault)
  Ok (Assembly code constants)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "Instruction" true) (mem "OperandKind" true) (mem "DecodeFault" false) (mem "opcodeAt" false) (mem "encodeInstructions" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Constant" true) (mem "SwitchArm" true))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DData Public "AsmOperand" () ((variant "Immediate" (ConPos (TyCon "Int"))) (variant "LabelTarget" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "AsmOperand")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "Immediate" (PVar "__a0")) (PCon "Immediate" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "LabelTarget" (PVar "__a0")) (PCon "LabelTarget" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AsmOperand")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "Immediate" (PVar "__a0")) () (EBinOp "++" (ELit (LString "Immediate ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "LabelTarget" (PVar "__a0")) () (EBinOp "++" (ELit (LString "LabelTarget ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))))))))
(DData Public "AsmItem" () ((variant "Label" (ConPos (TyCon "Int"))) (variant "Emit" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "AsmOperand"))))) ())
(DImpl true "Eq" ((TyCon "AsmItem")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "Label" (PVar "__a0")) (PCon "Label" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "Emit" (PVar "__a0") (PVar "__a1")) (PCon "Emit" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AsmItem")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "Label" (PVar "__a0")) () (EBinOp "++" (ELit (LString "Label ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "Emit" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Emit ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))))))))
(DData Public "SwitchCase" () ((variant "SwitchCase" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SwitchCase")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "SwitchCase" (PVar "__a0") (PVar "__a1")) (PCon "SwitchCase" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "SwitchCase")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "SwitchCase" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SwitchCase ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))))))))
(DData Public "SwitchTemplate" () ((variant "SwitchTemplate" (ConPos (TyApp (TyCon "List") (TyCon "SwitchCase")) (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SwitchTemplate")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "SwitchTemplate" (PVar "__a0") (PVar "__a1")) (PCon "SwitchTemplate" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "SwitchTemplate")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "SwitchTemplate" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SwitchTemplate ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))))))))
(DData Public "Assembly" () ((variant "Assembly" (ConNamed (field "code" (TyCon "B.Bytes")) (field "switches" (TyApp (TyCon "List") (TyCon "Constant")))))) ())
(DData Public "AssemblyFault" () ((variant "DuplicateLabel" (ConPos (TyCon "Int"))) (variant "MissingLabel" (ConPos (TyCon "Int"))) (variant "LabelOutsideCode" (ConPos (TyCon "Int"))) (variant "InvalidLabel" (ConPos (TyCon "Int"))) (variant "InvalidOpcode" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "WrongOperandCount" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "WrongOperandKind" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "CodeTooLarge" (ConPos)) (variant "InvalidEncoding" (ConPos (TyCon "DecodeFault")))) ())
(DImpl true "Eq" ((TyCon "AssemblyFault")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "DuplicateLabel" (PVar "__a0")) (PCon "DuplicateLabel" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "MissingLabel" (PVar "__a0")) (PCon "MissingLabel" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "LabelOutsideCode" (PVar "__a0")) (PCon "LabelOutsideCode" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "InvalidLabel" (PVar "__a0")) (PCon "InvalidLabel" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "InvalidOpcode" (PVar "__a0") (PVar "__a1")) (PCon "InvalidOpcode" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1")))) (arm (PTuple (PCon "WrongOperandCount" (PVar "__a0") (PVar "__a1") (PVar "__a2")) (PCon "WrongOperandCount" (PVar "__b0") (PVar "__b1") (PVar "__b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2")))) (arm (PTuple (PCon "WrongOperandKind" (PVar "__a0") (PVar "__a1")) (PCon "WrongOperandKind" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1")))) (arm (PTuple (PCon "CodeTooLarge") (PCon "CodeTooLarge")) () (EVar "True")) (arm (PTuple (PCon "InvalidEncoding" (PVar "__a0")) (PCon "InvalidEncoding" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AssemblyFault")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "DuplicateLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "DuplicateLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "MissingLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "MissingLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "LabelOutsideCode" (PVar "__a0")) () (EBinOp "++" (ELit (LString "LabelOutsideCode ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "InvalidLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "InvalidLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "InvalidOpcode" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidOpcode ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1"))))) (arm (PCon "WrongOperandCount" (PVar "__a0") (PVar "__a1") (PVar "__a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongOperandCount ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a2"))))) (arm (PCon "WrongOperandKind" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongOperandKind ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1"))))) (arm (PCon "CodeTooLarge") () (ELit (LString "CodeTooLarge"))) (arm (PCon "InvalidEncoding" (PVar "__a0")) () (EBinOp "++" (ELit (LString "InvalidEncoding ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))))))))
(DImpl true "Display" ((TyCon "AssemblyFault")) () ((im "display" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "DuplicateLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "DuplicateLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0"))))) (arm (PCon "MissingLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "MissingLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0"))))) (arm (PCon "LabelOutsideCode" (PVar "__a0")) () (EBinOp "++" (ELit (LString "LabelOutsideCode ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0"))))) (arm (PCon "InvalidLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "InvalidLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0"))))) (arm (PCon "InvalidOpcode" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidOpcode ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a1"))))) (arm (PCon "WrongOperandCount" (PVar "__a0") (PVar "__a1") (PVar "__a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongOperandCount ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a2"))))) (arm (PCon "WrongOperandKind" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongOperandKind ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a1"))))) (arm (PCon "CodeTooLarge") () (ELit (LString "CodeTooLarge"))) (arm (PCon "InvalidEncoding" (PVar "__a0")) () (EBinOp "++" (ELit (LString "InvalidEncoding ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0")))))))))
(DData Private "Layout" () ((variant "Layout" (ConNamed (field "labels" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))) (field "starts" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DTypeSig false "layout" (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Layout"))))
(DFunDef false "layout" ((PVar "items")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "labels") (PVar "starts")) (EApp (EVar "Ok") (EApp (EApp (EVar "Layout") (EVar "labels")) (EVar "starts")))) (clause ((PVar "at") (PCons (PCon "Label" (PVar "label")) (PVar "rest")) (PVar "labels") (PVar "starts")) (EIf (EBinOp "<" (EVar "label") (ELit (LInt 0))) (EApp (EVar "Err") (EApp (EVar "InvalidLabel") (EVar "label"))) (EIf (EApp (EApp (EVar "M.has") (EVar "label")) (EVar "labels")) (EApp (EVar "Err") (EApp (EVar "DuplicateLabel") (EVar "label"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "label")) (EVar "at")) (EVar "labels"))) (EVar "starts"))))) (clause ((PVar "at") (PCons (PCon "Emit" (PVar "opcode") (PVar "operands")) (PVar "rest")) (PVar "labels") (PVar "starts")) (EMatch (EApp (EVar "opcodeAt") (EVar "opcode")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "InvalidOpcode") (EVar "at")) (EVar "opcode")))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "expected") (EApp (EVar "length") (EFieldAccess (EVar "row") "operands"))) (DoLet false false (PVar "actual") (EApp (EVar "length") (EVar "operands"))) (DoLet false false (PVar "next") (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EVar "expected")))) (DoExpr (EIf (EBinOp "/=" (EVar "expected") (EVar "actual")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "WrongOperandCount") (EVar "at")) (EVar "expected")) (EVar "actual"))) (EIf (EBinOp ">" (EVar "next") (ELit (LInt 4294967295))) (EApp (EVar "Err") (EVar "CodeTooLarge")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest")) (EVar "labels")) (EApp (EApp (EApp (EVar "M.set") (EVar "at")) (ELit LUnit)) (EVar "starts")))))))))))) (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "items")) (EVar "empty")) (EVar "empty"))))
(DTypeSig false "labelOffset" (TyFun (TyCon "Layout") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Int")))))
(DFunDef false "labelOffset" ((PVar "positions") (PVar "label")) (EIf (EBinOp "<" (EVar "label") (ELit (LInt 0))) (EApp (EVar "Err") (EApp (EVar "InvalidLabel") (EVar "label"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EFieldAccess (EVar "positions") "labels")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "MissingLabel") (EVar "label")))) (arm (PCon "Some" (PVar "at")) () (EIf (EApp (EApp (EVar "M.has") (EVar "at")) (EFieldAccess (EVar "positions") "starts")) (EApp (EVar "Ok") (EVar "at")) (EApp (EVar "Err") (EApp (EVar "LabelOutsideCode") (EVar "label"))))))))
(DTypeSig false "operandValue" (TyFun (TyCon "Layout") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "OperandKind") (TyFun (TyCon "AsmOperand") (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Int"))))))))
(DFunDef false "operandValue" ((PVar "positions") (PVar "at") (PVar "index") (PVar "kind") (PVar "operand")) (EMatch (ETuple (EVar "kind") (EVar "operand")) (arm (PTuple (PCon "Target") (PCon "LabelTarget" (PVar "label"))) () (EApp (EApp (EVar "labelOffset") (EVar "positions")) (EVar "label"))) (arm (PTuple (PCon "Target") (PCon "Immediate" PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "WrongOperandKind") (EVar "at")) (EVar "index")))) (arm (PTuple PWild (PCon "LabelTarget" PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "WrongOperandKind") (EVar "at")) (EVar "index")))) (arm (PTuple PWild (PCon "Immediate" (PVar "value"))) () (EApp (EVar "Ok") (EVar "value")))))
(DTypeSig false "resolveOperands" (TyFun (TyCon "Layout") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyFun (TyApp (TyCon "List") (TyCon "AsmOperand")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "resolveOperands" ((PVar "positions") (PVar "at") (PVar "kinds") (PVar "operands")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "values")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "values")))) (clause ((PVar "index") (PCons (PTuple (PVar "kind") (PVar "operand")) (PVar "rest")) (PVar "values")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "operandValue") (EVar "positions")) (EVar "at")) (EVar "index")) (EVar "kind")) (EVar "operand"))) (ELam ((PVar "value")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "index") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "value") (EVar "values")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EApp (EVar "zip") (EVar "kinds")) (EVar "operands"))) (EListLit))))
(DTypeSig false "resolveCode" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyApp (TyCon "List") (TyCon "Instruction"))))))
(DFunDef false "resolveCode" ((PVar "positions") (PVar "items")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "instructions")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "instructions")))) (clause ((PVar "at") (PCons (PCon "Label" PWild) (PVar "rest")) (PVar "instructions")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest")) (EVar "instructions"))) (clause ((PVar "at") (PCons (PCon "Emit" (PVar "opcode") (PVar "operands")) (PVar "rest")) (PVar "instructions")) (EMatch (EApp (EVar "opcodeAt") (EVar "opcode")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "InvalidOpcode") (EVar "at")) (EVar "opcode")))) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "resolveOperands") (EVar "positions")) (EVar "at")) (EFieldAccess (EVar "row") "operands")) (EVar "operands"))) (ELam ((PVar "values")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "length") (EVar "values"))))) (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "Instruction") (EVar "opcode")) (EVar "values")) (EVar "instructions")))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "items")) (EListLit))))
(DTypeSig false "resolveCases" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "SwitchCase")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyApp (TyCon "List") (TyCon "SwitchArm"))))))
(DFunDef false "resolveCases" ((PVar "positions") (PVar "cases")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "arms")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "arms")))) (clause ((PCons (PCon "SwitchCase" (PVar "key") (PVar "label")) (PVar "rest")) (PVar "arms")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "labelOffset") (EVar "positions")) (EVar "label"))) (ELam ((PVar "target")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "SwitchArm") (EVar "key")) (EVar "target")) (EVar "arms")))))))) (EApp (EApp (EVar "go") (EVar "cases")) (EListLit))))
(DTypeSig false "resolveSwitch" (TyFun (TyCon "Layout") (TyFun (TyCon "SwitchTemplate") (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Constant")))))
(DFunDef false "resolveSwitch" ((PVar "positions") (PCon "SwitchTemplate" (PVar "cases") (PVar "fallback"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "labelOffset") (EVar "positions")) (EVar "fallback"))) (ELam ((PVar "defaultOffset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveCases") (EVar "positions")) (EVar "cases"))) (ELam ((PVar "arms")) (EApp (EVar "Ok") (EApp (EApp (EVar "SwitchConstant") (EVar "arms")) (EVar "defaultOffset"))))))))
(DTypeSig false "resolveSwitches" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "SwitchTemplate")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyApp (TyCon "List") (TyCon "Constant"))))))
(DFunDef false "resolveSwitches" ((PVar "positions") (PVar "templates")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "constants")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "constants")))) (clause ((PCons (PVar "template") (PVar "rest")) (PVar "constants")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveSwitch") (EVar "positions")) (EVar "template"))) (ELam ((PVar "constant")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "constant") (EVar "constants")))))))) (EApp (EApp (EVar "go") (EVar "templates")) (EListLit))))
(DTypeSig true "assemble" (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyFun (TyApp (TyCon "List") (TyCon "SwitchTemplate")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Assembly")))))
(DFunDef false "assemble" ((PVar "items") (PVar "switches")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "layout") (EVar "items"))) (ELam ((PVar "positions")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveCode") (EVar "positions")) (EVar "items"))) (ELam ((PVar "instructions")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveSwitches") (EVar "positions")) (EVar "switches"))) (ELam ((PVar "constants")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "encodeInstructions") (EVar "instructions")) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EVar "Ok") (EVar "bytes"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "InvalidEncoding") (EVar "fault")))))) (ELam ((PVar "code")) (EApp (EVar "Ok") (EApp (EApp (EVar "Assembly") (EVar "code")) (EVar "constants"))))))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "Instruction" true) (mem "OperandKind" true) (mem "DecodeFault" false) (mem "opcodeAt" false) (mem "encodeInstructions" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "Constant" true) (mem "SwitchArm" true))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "zip" false))))
(DData Public "AsmOperand" () ((variant "Immediate" (ConPos (TyCon "Int"))) (variant "LabelTarget" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "AsmOperand")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "Immediate" (PVar "__a0")) (PCon "Immediate" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "LabelTarget" (PVar "__a0")) (PCon "LabelTarget" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AsmOperand")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "Immediate" (PVar "__a0")) () (EBinOp "++" (ELit (LString "Immediate ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "LabelTarget" (PVar "__a0")) () (EBinOp "++" (ELit (LString "LabelTarget ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))))))))
(DData Public "AsmItem" () ((variant "Label" (ConPos (TyCon "Int"))) (variant "Emit" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyCon "AsmOperand"))))) ())
(DImpl true "Eq" ((TyCon "AsmItem")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "Label" (PVar "__a0")) (PCon "Label" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "Emit" (PVar "__a0") (PVar "__a1")) (PCon "Emit" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1")))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AsmItem")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "Label" (PVar "__a0")) () (EBinOp "++" (ELit (LString "Label ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "Emit" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Emit ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))))))))
(DData Public "SwitchCase" () ((variant "SwitchCase" (ConPos (TyCon "Int") (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SwitchCase")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "SwitchCase" (PVar "__a0") (PVar "__a1")) (PCon "SwitchCase" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "SwitchCase")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "SwitchCase" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SwitchCase ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))))))))
(DData Public "SwitchTemplate" () ((variant "SwitchTemplate" (ConPos (TyApp (TyCon "List") (TyCon "SwitchCase")) (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "SwitchTemplate")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "SwitchTemplate" (PVar "__a0") (PVar "__a1")) (PCon "SwitchTemplate" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))))))))
(DImpl true "Debug" ((TyCon "SwitchTemplate")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "SwitchTemplate" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "SwitchTemplate ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))))))))
(DData Public "Assembly" () ((variant "Assembly" (ConNamed (field "code" (TyCon "B.Bytes")) (field "switches" (TyApp (TyCon "List") (TyCon "Constant")))))) ())
(DData Public "AssemblyFault" () ((variant "DuplicateLabel" (ConPos (TyCon "Int"))) (variant "MissingLabel" (ConPos (TyCon "Int"))) (variant "LabelOutsideCode" (ConPos (TyCon "Int"))) (variant "InvalidLabel" (ConPos (TyCon "Int"))) (variant "InvalidOpcode" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "WrongOperandCount" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "WrongOperandKind" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "CodeTooLarge" (ConPos)) (variant "InvalidEncoding" (ConPos (TyCon "DecodeFault")))) ())
(DImpl true "Eq" ((TyCon "AssemblyFault")) () ((im "eq" ((PVar "__x") (PVar "__y")) (EMatch (ETuple (EVar "__x") (EVar "__y")) (arm (PTuple (PCon "DuplicateLabel" (PVar "__a0")) (PCon "DuplicateLabel" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "MissingLabel" (PVar "__a0")) (PCon "MissingLabel" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "LabelOutsideCode" (PVar "__a0")) (PCon "LabelOutsideCode" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "InvalidLabel" (PVar "__a0")) (PCon "InvalidLabel" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple (PCon "InvalidOpcode" (PVar "__a0") (PVar "__a1")) (PCon "InvalidOpcode" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1")))) (arm (PTuple (PCon "WrongOperandCount" (PVar "__a0") (PVar "__a1") (PVar "__a2")) (PCon "WrongOperandCount" (PVar "__b0") (PVar "__b1") (PVar "__b2"))) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1"))) (EApp (EApp (EVar "$core.eq") (EVar "__a2")) (EVar "__b2")))) (arm (PTuple (PCon "WrongOperandKind" (PVar "__a0") (PVar "__a1")) (PCon "WrongOperandKind" (PVar "__b0") (PVar "__b1"))) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0")) (EApp (EApp (EVar "$core.eq") (EVar "__a1")) (EVar "__b1")))) (arm (PTuple (PCon "CodeTooLarge") (PCon "CodeTooLarge")) () (EVar "True")) (arm (PTuple (PCon "InvalidEncoding" (PVar "__a0")) (PCon "InvalidEncoding" (PVar "__b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "__a0")) (EVar "__b0"))) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Debug" ((TyCon "AssemblyFault")) () ((im "debug" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "DuplicateLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "DuplicateLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "MissingLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "MissingLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "LabelOutsideCode" (PVar "__a0")) () (EBinOp "++" (ELit (LString "LabelOutsideCode ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "InvalidLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "InvalidLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0"))))) (arm (PCon "InvalidOpcode" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidOpcode ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1"))))) (arm (PCon "WrongOperandCount" (PVar "__a0") (PVar "__a1") (PVar "__a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongOperandCount ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a2"))))) (arm (PCon "WrongOperandKind" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongOperandKind ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a1"))))) (arm (PCon "CodeTooLarge") () (ELit (LString "CodeTooLarge"))) (arm (PCon "InvalidEncoding" (PVar "__a0")) () (EBinOp "++" (ELit (LString "InvalidEncoding ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.debug") (EVar "__a0")))))))))
(DImpl true "Display" ((TyCon "AssemblyFault")) () ((im "display" ((PVar "__x")) (EMatch (EVar "__x") (arm (PCon "DuplicateLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "DuplicateLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0"))))) (arm (PCon "MissingLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "MissingLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0"))))) (arm (PCon "LabelOutsideCode" (PVar "__a0")) () (EBinOp "++" (ELit (LString "LabelOutsideCode ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0"))))) (arm (PCon "InvalidLabel" (PVar "__a0")) () (EBinOp "++" (ELit (LString "InvalidLabel ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0"))))) (arm (PCon "InvalidOpcode" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "InvalidOpcode ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a1"))))) (arm (PCon "WrongOperandCount" (PVar "__a0") (PVar "__a1") (PVar "__a2")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongOperandCount ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a1")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a2"))))) (arm (PCon "WrongOperandKind" (PVar "__a0") (PVar "__a1")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "WrongOperandKind ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0")))) (ELit (LString " "))) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a1"))))) (arm (PCon "CodeTooLarge") () (ELit (LString "CodeTooLarge"))) (arm (PCon "InvalidEncoding" (PVar "__a0")) () (EBinOp "++" (ELit (LString "InvalidEncoding ")) (EApp (EVar "$core.derivedShowWrap") (EApp (EVar "$core.display") (EVar "__a0")))))))))
(DData Private "Layout" () ((variant "Layout" (ConNamed (field "labels" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Int"))) (field "starts" (TyApp (TyApp (TyCon "M.Map") (TyCon "Int")) (TyCon "Unit")))))) ())
(DTypeSig false "layout" (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Layout"))))
(DFunDef false "layout" ((PVar "items")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "labels") (PVar "starts")) (EApp (EVar "Ok") (EApp (EApp (EVar "Layout") (EVar "labels")) (EVar "starts")))) (clause ((PVar "at") (PCons (PCon "Label" (PVar "label")) (PVar "rest")) (PVar "labels") (PVar "starts")) (EIf (EBinOp "<" (EVar "label") (ELit (LInt 0))) (EApp (EVar "Err") (EApp (EVar "InvalidLabel") (EVar "label"))) (EIf (EApp (EApp (EVar "M.has") (EVar "label")) (EVar "labels")) (EApp (EVar "Err") (EApp (EVar "DuplicateLabel") (EVar "label"))) (EApp (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest")) (EApp (EApp (EApp (EVar "M.set") (EVar "label")) (EVar "at")) (EVar "labels"))) (EVar "starts"))))) (clause ((PVar "at") (PCons (PCon "Emit" (PVar "opcode") (PVar "operands")) (PVar "rest")) (PVar "labels") (PVar "starts")) (EMatch (EApp (EVar "opcodeAt") (EVar "opcode")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "InvalidOpcode") (EVar "at")) (EVar "opcode")))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "expected") (EApp (EMethodRef "length") (EFieldAccess (EVar "row") "operands"))) (DoLet false false (PVar "actual") (EApp (EMethodRef "length") (EVar "operands"))) (DoLet false false (PVar "next") (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EVar "expected")))) (DoExpr (EIf (EBinOp "/=" (EVar "expected") (EVar "actual")) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "WrongOperandCount") (EVar "at")) (EVar "expected")) (EVar "actual"))) (EIf (EBinOp ">" (EVar "next") (ELit (LInt 4294967295))) (EApp (EVar "Err") (EVar "CodeTooLarge")) (EApp (EApp (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest")) (EVar "labels")) (EApp (EApp (EApp (EVar "M.set") (EVar "at")) (ELit LUnit)) (EVar "starts")))))))))))) (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "items")) (EMethodRef "empty")) (EMethodRef "empty"))))
(DTypeSig false "labelOffset" (TyFun (TyCon "Layout") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Int")))))
(DFunDef false "labelOffset" ((PVar "positions") (PVar "label")) (EIf (EBinOp "<" (EVar "label") (ELit (LInt 0))) (EApp (EVar "Err") (EApp (EVar "InvalidLabel") (EVar "label"))) (EMatch (EApp (EApp (EVar "M.get") (EVar "label")) (EFieldAccess (EVar "positions") "labels")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EVar "MissingLabel") (EVar "label")))) (arm (PCon "Some" (PVar "at")) () (EIf (EApp (EApp (EVar "M.has") (EVar "at")) (EFieldAccess (EVar "positions") "starts")) (EApp (EVar "Ok") (EVar "at")) (EApp (EVar "Err") (EApp (EVar "LabelOutsideCode") (EVar "label"))))))))
(DTypeSig false "operandValue" (TyFun (TyCon "Layout") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "OperandKind") (TyFun (TyCon "AsmOperand") (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Int"))))))))
(DFunDef false "operandValue" ((PVar "positions") (PVar "at") (PVar "index") (PVar "kind") (PVar "operand")) (EMatch (ETuple (EVar "kind") (EVar "operand")) (arm (PTuple (PCon "Target") (PCon "LabelTarget" (PVar "label"))) () (EApp (EApp (EVar "labelOffset") (EVar "positions")) (EVar "label"))) (arm (PTuple (PCon "Target") (PCon "Immediate" PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "WrongOperandKind") (EVar "at")) (EMethodRef "index")))) (arm (PTuple PWild (PCon "LabelTarget" PWild)) () (EApp (EVar "Err") (EApp (EApp (EVar "WrongOperandKind") (EVar "at")) (EMethodRef "index")))) (arm (PTuple PWild (PCon "Immediate" (PVar "value"))) () (EApp (EVar "Ok") (EVar "value")))))
(DTypeSig false "resolveOperands" (TyFun (TyCon "Layout") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "OperandKind")) (TyFun (TyApp (TyCon "List") (TyCon "AsmOperand")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DFunDef false "resolveOperands" ((PVar "positions") (PVar "at") (PVar "kinds") (PVar "operands")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "values")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "values")))) (clause ((PVar "index") (PCons (PTuple (PVar "kind") (PVar "operand")) (PVar "rest")) (PVar "values")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "operandValue") (EVar "positions")) (EVar "at")) (EMethodRef "index")) (EVar "kind")) (EVar "operand"))) (ELam ((PVar "value")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EMethodRef "index") (ELit (LInt 1)))) (EVar "rest")) (EBinOp "::" (EVar "value") (EVar "values")))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EApp (EApp (EVar "zip") (EVar "kinds")) (EVar "operands"))) (EListLit))))
(DTypeSig false "resolveCode" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyApp (TyCon "List") (TyCon "Instruction"))))))
(DFunDef false "resolveCode" ((PVar "positions") (PVar "items")) (ELetGroup ((lgb "go" (clause (PWild (PList) (PVar "instructions")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "instructions")))) (clause ((PVar "at") (PCons (PCon "Label" PWild) (PVar "rest")) (PVar "instructions")) (EApp (EApp (EApp (EVar "go") (EVar "at")) (EVar "rest")) (EVar "instructions"))) (clause ((PVar "at") (PCons (PCon "Emit" (PVar "opcode") (PVar "operands")) (PVar "rest")) (PVar "instructions")) (EMatch (EApp (EVar "opcodeAt") (EVar "opcode")) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "InvalidOpcode") (EVar "at")) (EVar "opcode")))) (arm (PCon "Some" (PVar "row")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "resolveOperands") (EVar "positions")) (EVar "at")) (EFieldAccess (EVar "row") "operands")) (EVar "operands"))) (ELam ((PVar "values")) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EApp (EMethodRef "length") (EVar "values"))))) (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "Instruction") (EVar "opcode")) (EVar "values")) (EVar "instructions")))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "items")) (EListLit))))
(DTypeSig false "resolveCases" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "SwitchCase")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyApp (TyCon "List") (TyCon "SwitchArm"))))))
(DFunDef false "resolveCases" ((PVar "positions") (PVar "cases")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "arms")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "arms")))) (clause ((PCons (PCon "SwitchCase" (PVar "key") (PVar "label")) (PVar "rest")) (PVar "arms")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "labelOffset") (EVar "positions")) (EVar "label"))) (ELam ((PVar "target")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EApp (EApp (EVar "SwitchArm") (EVar "key")) (EVar "target")) (EVar "arms")))))))) (EApp (EApp (EVar "go") (EVar "cases")) (EListLit))))
(DTypeSig false "resolveSwitch" (TyFun (TyCon "Layout") (TyFun (TyCon "SwitchTemplate") (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Constant")))))
(DFunDef false "resolveSwitch" ((PVar "positions") (PCon "SwitchTemplate" (PVar "cases") (PVar "fallback"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "labelOffset") (EVar "positions")) (EVar "fallback"))) (ELam ((PVar "defaultOffset")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveCases") (EVar "positions")) (EVar "cases"))) (ELam ((PVar "arms")) (EApp (EVar "Ok") (EApp (EApp (EVar "SwitchConstant") (EVar "arms")) (EVar "defaultOffset"))))))))
(DTypeSig false "resolveSwitches" (TyFun (TyCon "Layout") (TyFun (TyApp (TyCon "List") (TyCon "SwitchTemplate")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyApp (TyCon "List") (TyCon "Constant"))))))
(DFunDef false "resolveSwitches" ((PVar "positions") (PVar "templates")) (ELetGroup ((lgb "go" (clause ((PList) (PVar "constants")) (EApp (EVar "Ok") (EApp (EVar "reverse") (EVar "constants")))) (clause ((PCons (PVar "template") (PVar "rest")) (PVar "constants")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveSwitch") (EVar "positions")) (EVar "template"))) (ELam ((PVar "constant")) (EApp (EApp (EVar "go") (EVar "rest")) (EBinOp "::" (EVar "constant") (EVar "constants")))))))) (EApp (EApp (EVar "go") (EVar "templates")) (EListLit))))
(DTypeSig true "assemble" (TyFun (TyApp (TyCon "List") (TyCon "AsmItem")) (TyFun (TyApp (TyCon "List") (TyCon "SwitchTemplate")) (TyApp (TyApp (TyCon "Result") (TyCon "AssemblyFault")) (TyCon "Assembly")))))
(DFunDef false "assemble" ((PVar "items") (PVar "switches")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "layout") (EVar "items"))) (ELam ((PVar "positions")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveCode") (EVar "positions")) (EVar "items"))) (ELam ((PVar "instructions")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "resolveSwitches") (EVar "positions")) (EVar "switches"))) (ELam ((PVar "constants")) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "encodeInstructions") (EVar "instructions")) (arm (PCon "Ok" (PVar "bytes")) () (EApp (EVar "Ok") (EVar "bytes"))) (arm (PCon "Err" (PVar "fault")) () (EApp (EVar "Err") (EApp (EVar "InvalidEncoding") (EVar "fault")))))) (ELam ((PVar "code")) (EApp (EVar "Ok") (EApp (EApp (EVar "Assembly") (EVar "code")) (EVar "constants"))))))))))))
