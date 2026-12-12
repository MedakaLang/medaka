# META
source_lines=72
stages=DESUGAR,MARK
# SOURCE
-- A listing of a bytecode object for a reader: one block per function, one
-- line per instruction at its byte offset, each operand shown with what it
-- names in the object's tables. It shows the object as the VM's loader
-- receives it; the loader fuses some instruction pairs afterwards, so the VM
-- can execute fewer instructions than a block lists.

import array as A
import backend.bc_isa.{
  Instruction(..), OperandKind(..), decodeInstructions, opcodeAt
}
import backend.bc_object.{BytecodeObject, Constant, FunctionCode, Reference(..)}
import list.{indexed, zip}
import string.{join}

data Tables = Tables {
  constants : Array Constant,
  references : Array Reference,
  functions : Array FunctionCode,
}

export
renderListing : BytecodeObject -> String
renderListing object =
  let tables = Tables {
    constants = A.fromList object.constants,
    references = A.fromList object.references,
    functions = A.fromList object.functions,
  }
  join "\n" (flatMap (functionLines tables) (indexed object.functions)) ++ "\n"

functionLines : Tables -> (Int, FunctionCode) -> List String
functionLines tables (index, fn) =
  let header =
    "function \{index} \{fn.name}: arguments \{fn.argumentCount}, slots \{fn.slotCount}, captures \{fn.captureCount}"
  match decodeInstructions fn.code
    Err fault => [header, "  does not decode: \{fault}"]
    Ok instructions => header :: instructionLines tables 0 instructions

instructionLines : Tables -> Int -> List Instruction -> List String
instructionLines _ _ [] = []
instructionLines tables at ((Instruction code values) :: rest) =
  match opcodeAt code
    None => ["  \{at}: unknown opcode \{code}"]
    Some row =>
      let shown = map (operandText tables) (zip row.operands values)
      "  \{at}: \{join " " (row.name :: shown)}"
        :: instructionLines tables (at + 1 + 4 * length values) rest

operandText : Tables -> (OperandKind, Int) -> String
operandText tables (kind, value) = match kind
  Slot => "slot \{value}"
  Capture => "capture \{value}"
  Count => "\{value}"
  Target => "to \{value}"
  Site => "site \{value}"
  Field => "field \{value}"
  ValueKind => "kind \{value}"
  Constant => match A.get value tables.constants
    Some constant => debug constant
    None => "constant \{value} (out of range)"
  Function => referenceText tables value
  Global => referenceText tables value
  Extern => referenceText tables value
  Dictionary => referenceText tables value

referenceText : Tables -> Int -> String
referenceText tables value = match A.get value tables.references
  None => "reference \{value} (out of range)"
  Some (BytecodeFunction target) => match A.get target tables.functions
    Some fn => "function \{target} \{fn.name}"
    None => "function \{target} (out of range)"
  Some other => debug other
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "Instruction" true) (mem "OperandKind" true) (mem "decodeInstructions" false) (mem "opcodeAt" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "Constant" false) (mem "FunctionCode" false) (mem "Reference" true))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Private "Tables" () ((variant "Tables" (ConNamed (field "constants" (TyApp (TyCon "Array") (TyCon "Constant"))) (field "references" (TyApp (TyCon "Array") (TyCon "Reference"))) (field "functions" (TyApp (TyCon "Array") (TyCon "FunctionCode")))))) ())
(DTypeSig true "renderListing" (TyFun (TyCon "BytecodeObject") (TyCon "String")))
(DFunDef false "renderListing" ((PVar "object")) (EBlock (DoLet false false (PVar "tables") (ERecordCreate "Tables" ((fa "constants" (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "constants"))) (fa "references" (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "references"))) (fa "functions" (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "functions")))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "flatMap") (EApp (EVar "functionLines") (EVar "tables"))) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "functions")))) (ELit (LString "\n"))))))
(DTypeSig false "functionLines" (TyFun (TyCon "Tables") (TyFun (TyTuple (TyCon "Int") (TyCon "FunctionCode")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "functionLines" ((PVar "tables") (PTuple (PVar "index") (PVar "fn"))) (EBlock (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "function ")) (EApp (EVar "$core.display") (EVar "index"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "name"))) (ELit (LString ": arguments "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "argumentCount"))) (ELit (LString ", slots "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "slotCount"))) (ELit (LString ", captures "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "captureCount"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "decodeInstructions") (EFieldAccess (EVar "fn") "code")) (arm (PCon "Err" (PVar "fault")) () (EListLit (EVar "header") (EBinOp "++" (EBinOp "++" (ELit (LString "  does not decode: ")) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "instructions")) () (EBinOp "::" (EVar "header") (EApp (EApp (EApp (EVar "instructionLines") (EVar "tables")) (ELit (LInt 0))) (EVar "instructions"))))))))
(DTypeSig false "instructionLines" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Instruction")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "instructionLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "instructionLines" ((PVar "tables") (PVar "at") (PCons (PCon "Instruction" (PVar "code") (PVar "values")) (PVar "rest"))) (EMatch (EApp (EVar "opcodeAt") (EVar "code")) (arm (PCon "None") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": unknown opcode "))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EVar "map") (EApp (EVar "operandText") (EVar "tables"))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "row") "operands")) (EVar "values")))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EBinOp "::" (EFieldAccess (EVar "row") "name") (EVar "shown"))))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "instructionLines") (EVar "tables")) (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EApp (EVar "length") (EVar "values"))))) (EVar "rest"))))))))
(DTypeSig false "operandText" (TyFun (TyCon "Tables") (TyFun (TyTuple (TyCon "OperandKind") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "operandText" ((PVar "tables") (PTuple (PVar "kind") (PVar "value"))) (EMatch (EVar "kind") (arm (PCon "Slot") () (EBinOp "++" (EBinOp "++" (ELit (LString "slot ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Capture") () (EBinOp "++" (EBinOp "++" (ELit (LString "capture ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Count") () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Target") () (EBinOp "++" (EBinOp "++" (ELit (LString "to ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Site") () (EBinOp "++" (EBinOp "++" (ELit (LString "site ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Field") () (EBinOp "++" (EBinOp "++" (ELit (LString "field ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "ValueKind") () (EBinOp "++" (EBinOp "++" (ELit (LString "kind ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Constant") () (EMatch (EApp (EApp (EVar "A.get") (EVar "value")) (EFieldAccess (EVar "tables") "constants")) (arm (PCon "Some" (PVar "constant")) () (EApp (EVar "debug") (EVar "constant"))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "constant ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString " (out of range)")))))) (arm (PCon "Function") () (EApp (EApp (EVar "referenceText") (EVar "tables")) (EVar "value"))) (arm (PCon "Global") () (EApp (EApp (EVar "referenceText") (EVar "tables")) (EVar "value"))) (arm (PCon "Extern") () (EApp (EApp (EVar "referenceText") (EVar "tables")) (EVar "value"))) (arm (PCon "Dictionary") () (EApp (EApp (EVar "referenceText") (EVar "tables")) (EVar "value")))))
(DTypeSig false "referenceText" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "referenceText" ((PVar "tables") (PVar "value")) (EMatch (EApp (EApp (EVar "A.get") (EVar "value")) (EFieldAccess (EVar "tables") "references")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "reference ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString " (out of range)")))) (arm (PCon "Some" (PCon "BytecodeFunction" (PVar "target"))) () (EMatch (EApp (EApp (EVar "A.get") (EVar "target")) (EFieldAccess (EVar "tables") "functions")) (arm (PCon "Some" (PVar "fn")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "function ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "name"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "function ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " (out of range)")))))) (arm (PCon "Some" (PVar "other")) () (EApp (EVar "debug") (EVar "other")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("array") "A"))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "Instruction" true) (mem "OperandKind" true) (mem "decodeInstructions" false) (mem "opcodeAt" false))))
(DUse false (UseGroup ("backend" "bc_object") ((mem "BytecodeObject" false) (mem "Constant" false) (mem "FunctionCode" false) (mem "Reference" true))))
(DUse false (UseGroup ("list") ((mem "indexed" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "join" false))))
(DData Private "Tables" () ((variant "Tables" (ConNamed (field "constants" (TyApp (TyCon "Array") (TyCon "Constant"))) (field "references" (TyApp (TyCon "Array") (TyCon "Reference"))) (field "functions" (TyApp (TyCon "Array") (TyCon "FunctionCode")))))) ())
(DTypeSig true "renderListing" (TyFun (TyCon "BytecodeObject") (TyCon "String")))
(DFunDef false "renderListing" ((PVar "object")) (EBlock (DoLet false false (PVar "tables") (ERecordCreate "Tables" ((fa "constants" (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "constants"))) (fa "references" (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "references"))) (fa "functions" (EApp (EVar "A.fromList") (EFieldAccess (EVar "object") "functions")))))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EDictApp "flatMap") (EApp (EVar "functionLines") (EVar "tables"))) (EApp (EVar "indexed") (EFieldAccess (EVar "object") "functions")))) (ELit (LString "\n"))))))
(DTypeSig false "functionLines" (TyFun (TyCon "Tables") (TyFun (TyTuple (TyCon "Int") (TyCon "FunctionCode")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "functionLines" ((PVar "tables") (PTuple (PVar "index") (PVar "fn"))) (EBlock (DoLet false false (PVar "header") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "function ")) (EApp (EVar "$core.display") (EMethodRef "index"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "name"))) (ELit (LString ": arguments "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "argumentCount"))) (ELit (LString ", slots "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "slotCount"))) (ELit (LString ", captures "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "captureCount"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "decodeInstructions") (EFieldAccess (EVar "fn") "code")) (arm (PCon "Err" (PVar "fault")) () (EListLit (EVar "header") (EBinOp "++" (EBinOp "++" (ELit (LString "  does not decode: ")) (EApp (EVar "$core.display") (EVar "fault"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "instructions")) () (EBinOp "::" (EVar "header") (EApp (EApp (EApp (EVar "instructionLines") (EVar "tables")) (ELit (LInt 0))) (EVar "instructions"))))))))
(DTypeSig false "instructionLines" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyCon "Instruction")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "instructionLines" (PWild PWild (PList)) (EListLit))
(DFunDef false "instructionLines" ((PVar "tables") (PVar "at") (PCons (PCon "Instruction" (PVar "code") (PVar "values")) (PVar "rest"))) (EMatch (EApp (EVar "opcodeAt") (EVar "code")) (arm (PCon "None") () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": unknown opcode "))) (EApp (EVar "$core.display") (EVar "code"))) (ELit (LString ""))))) (arm (PCon "Some" (PVar "row")) () (EBlock (DoLet false false (PVar "shown") (EApp (EApp (EMethodRef "map") (EApp (EVar "operandText") (EVar "tables"))) (EApp (EApp (EVar "zip") (EFieldAccess (EVar "row") "operands")) (EVar "values")))) (DoExpr (EBinOp "::" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "  ")) (EApp (EVar "$core.display") (EVar "at"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString " "))) (EBinOp "::" (EFieldAccess (EVar "row") "name") (EVar "shown"))))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "instructionLines") (EVar "tables")) (EBinOp "+" (EBinOp "+" (EVar "at") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 4)) (EApp (EMethodRef "length") (EVar "values"))))) (EVar "rest"))))))))
(DTypeSig false "operandText" (TyFun (TyCon "Tables") (TyFun (TyTuple (TyCon "OperandKind") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "operandText" ((PVar "tables") (PTuple (PVar "kind") (PVar "value"))) (EMatch (EVar "kind") (arm (PCon "Slot") () (EBinOp "++" (EBinOp "++" (ELit (LString "slot ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Capture") () (EBinOp "++" (EBinOp "++" (ELit (LString "capture ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Count") () (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Target") () (EBinOp "++" (EBinOp "++" (ELit (LString "to ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Site") () (EBinOp "++" (EBinOp "++" (ELit (LString "site ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Field") () (EBinOp "++" (EBinOp "++" (ELit (LString "field ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "ValueKind") () (EBinOp "++" (EBinOp "++" (ELit (LString "kind ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "")))) (arm (PCon "Constant") () (EMatch (EApp (EApp (EVar "A.get") (EVar "value")) (EFieldAccess (EVar "tables") "constants")) (arm (PCon "Some" (PVar "constant")) () (EApp (EMethodRef "debug") (EVar "constant"))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "constant ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString " (out of range)")))))) (arm (PCon "Function") () (EApp (EApp (EVar "referenceText") (EVar "tables")) (EVar "value"))) (arm (PCon "Global") () (EApp (EApp (EVar "referenceText") (EVar "tables")) (EVar "value"))) (arm (PCon "Extern") () (EApp (EApp (EVar "referenceText") (EVar "tables")) (EVar "value"))) (arm (PCon "Dictionary") () (EApp (EApp (EVar "referenceText") (EVar "tables")) (EVar "value")))))
(DTypeSig false "referenceText" (TyFun (TyCon "Tables") (TyFun (TyCon "Int") (TyCon "String"))))
(DFunDef false "referenceText" ((PVar "tables") (PVar "value")) (EMatch (EApp (EApp (EVar "A.get") (EVar "value")) (EFieldAccess (EVar "tables") "references")) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "reference ")) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString " (out of range)")))) (arm (PCon "Some" (PCon "BytecodeFunction" (PVar "target"))) () (EMatch (EApp (EApp (EVar "A.get") (EVar "target")) (EFieldAccess (EVar "tables") "functions")) (arm (PCon "Some" (PVar "fn")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "function ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EFieldAccess (EVar "fn") "name"))) (ELit (LString "")))) (arm (PCon "None") () (EBinOp "++" (EBinOp "++" (ELit (LString "function ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " (out of range)")))))) (arm (PCon "Some" (PVar "other")) () (EApp (EMethodRef "debug") (EVar "other")))))
