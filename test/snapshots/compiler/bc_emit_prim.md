# META
source_lines=246
stages=DESUGAR,MARK
# SOURCE
import backend.bc_isa.{valueKinds, opcodeNamed, representationAllowed}
import backend.bc_emit_state.{EmitFault(..), EmitState}
import backend.bc_frames.{FramedNode, FrameRead, FrameAccess(..), ChildRole(..)}
import types.runtime_types.{RuntimeType(..), binderRowIn}
import frontend.ast.{Lit(..), BinderId(..), isTaggedFixedHead}
import ir.core_ir.{CExpr(..)}
import list.{findIndex}
import map as M
import string.{toUpperAscii}

-- A binary or negating instruction at one scalar representation: [kind] is its index in
-- `valueKinds`, and a [checked] one can trap, so it takes a source site.
public export data ScalarOp = ScalarOp {
  opcode : Int,
  kind : Int,
  checked : Bool,
} deriving (Eq, Debug)

literalHead : CExpr -> Option String
literalHead (CLit (LInt _)) = Some "Int"
literalHead (CLit (LFloat _)) = Some "Float"
literalHead (CLit (LU64 _ _)) = Some "U64"
literalHead (CLit (LI64 _ _)) = Some "I64"
literalHead (CLit (LByte _)) = Some "U8"
literalHead (CLit (LString _)) = Some "String"
literalHead (CLit (LChar _)) = Some "Char"
literalHead (CLit (LBool _)) = Some "Bool"
literalHead (CLit LUnit) = Some "Unit"
literalHead _ = None

scalarHead : RuntimeType -> Option String
scalarHead RTInt = Some "Int"
scalarHead RTFloat = Some "Float"
scalarHead RTBool = Some "Bool"
scalarHead RTChar = Some "Char"
scalarHead RTString = Some "String"
scalarHead RTUnit = Some "Unit"
scalarHead RTU64 = Some "U64"
scalarHead RTI64 = Some "I64"
scalarHead RTU32 = Some "U32"
scalarHead RTI32 = Some "I32"
scalarHead RTU16 = Some "U16"
scalarHead RTU8 = Some "U8"
scalarHead RTCon = None
scalarHead RTValue = None

export
operandHead : EmitState -> FramedNode -> Option String
operandHead state node = match node.source
  CBinPrim ("+" | "-" | "*" | "/" | "%") _ _ tag _ if tag /= "" => Some tag
  CUnOp "-" _ tag _ if tag /= "" => Some tag
  CUnOp "-" _ _ _ => match node.children
    [(UnaryOperand, value)] => operandHead state value
    _ => None
  CVar _ _ => match node.reads
    [read] => do
      binder <- match (read : FrameRead).access
        GlobalName name if M.has name !state.globalValues =>
          M.get name !state.globalBinders
        GlobalName _ => None
        _ => map ((owner, ordinal) => BinderId owner ordinal) read.binder
      row <- binderRowIn (Some !state.binderTypes) binder
      scalarHead row.brType
    _ => None
  CApp _ arguments _ => do
    head <- match node.children
      (AppHead, head) :: _ => Some head
      _ => None
    symbol <- match (head.source, head.reads)
      (CVar _ _, [read]) => match (read : FrameRead).access
        GlobalName symbol => Some symbol
        _ => None
      _ => None
    (arity, result) <- M.get symbol !state.runtimeResults
    if length arguments == arity then match kindOf result
      Ok _ => Some result
      Err _ => None
    else
      None
  _ => literalHead node.source

export
binaryFramed : EmitState ->
  String ->
  String ->
  FramedNode ->
  FramedNode ->
  Result EmitFault ScalarOp
binaryFramed state op tag left right = do
  let l = operandHead state left
  let r = operandHead state right
  head <- if tag /= "" then
    Ok tag
  else match (l, r)
    (Some a, Some b) if a == b => Ok a
    _ =>
      Err
        (EmitFault
          "primitive"
          "binary operation has no scalar representation evidence")
  let compatible node evidence = match (node : FramedNode).source
    CLit _ => literalCompatible op head node.source
    _ => match evidence
      Some actual => representationCompatible op head actual
      None => True
  if compatible left l && compatible right r then
    binaryPrimitive op head left.source right.source
  else
    Err
      (EmitFault "primitive" "scalar tag conflicts with binder representation")

-- Empty-tag append may be a String or a List, including a polymorphic list.
-- The sequence instruction validates both runtime spines before borrowing C.
export
appendFramed : EmitState ->
  String ->
  FramedNode ->
  FramedNode ->
  Result EmitFault (Int, List Int)
appendFramed state tag left right =
  let l = operandHead state left
  let r = operandHead state right
  if tag /= "" || l == Some "String" && r == Some "String" then do
    (ScalarOp opcode kind _) <- binaryFramed state "++" tag left right
    Ok (opcode, [kind])
  else if sequenceHead l && sequenceHead r then
    Ok (100, [])
  else
    Err (EmitFault "primitive" "append operand is not String or List")

sequenceHead : Option String -> Bool
sequenceHead None = True
sequenceHead (Some head) = head == "String"

export
unaryFramed : EmitState ->
  String ->
  String ->
  FramedNode ->
  Result EmitFault (Int, List Int)
unaryFramed state op tag node =
  unaryHead op (if tag /= "" then Some tag else operandHead state node)

kindOf : String -> Result EmitFault Int
kindOf tag =
  let key = toUpperAscii tag
  match findIndex (== key) valueKinds
    Some kind => Ok kind
    None =>
      Err (EmitFault "primitive" ("unknown scalar representation: " ++ tag))

representationCompatible : String -> String -> String -> Bool
representationCompatible op tag actual =
  if actual == tag then
    True
  else if tag == "Int" && isTaggedFixedHead actual then match binaryName op
    Some ("EQ" | "NE" | "LT" | "LE" | "GT" | "GE") => True
    _ => False
  else
    False

literalCompatible : String -> String -> CExpr -> Bool
literalCompatible op tag value = match literalHead value
  None => True
  Some head =>
    representationCompatible op tag head
      || head == "Int" && isTaggedFixedHead tag

binaryName : String -> Option String
binaryName "+" = Some "ADD"
binaryName "-" = Some "SUB"
binaryName "*" = Some "MUL"
binaryName "/" = Some "DIV"
binaryName "%" = Some "REM"
binaryName "==" = Some "EQ"
binaryName "/=" = Some "NE"
binaryName "<" = Some "LT"
binaryName "<=" = Some "LE"
binaryName ">" = Some "GT"
binaryName ">=" = Some "GE"
binaryName "++" = Some "APPEND"
binaryName _ = None

-- Explicit tags are checked against literal payload representations.
export
binaryPrimitive : String ->
  String ->
  CExpr ->
  CExpr ->
  Result EmitFault ScalarOp
binaryPrimitive op tag left right = do
  head <- if tag /= "" then
    Ok tag
  else match (literalHead left, literalHead right)
    (Some l, Some r) if l == r => Ok l
    _ =>
      Err
        (EmitFault
          "primitive"
          "binary operation has no scalar representation evidence")
  kind <- kindOf head
  if literalCompatible op head left && literalCompatible op head right then
    Ok ()
  else
    Err
      (EmitFault "primitive" "scalar tag conflicts with literal representation")
  name <- match binaryName op
    Some name => Ok name
    None => Err (EmitFault "primitive" ("unsupported binary operator: " ++ op))
  scalarInstruction name kind

scalarInstruction : String -> Int -> Result EmitFault ScalarOp
scalarInstruction name kind =
  let checked =
    kind == 0
        && (name == "ADD" || name == "SUB" || name == "MUL" || name == "NEGATE")
      || kind /= 1 && (name == "DIV" || name == "REM")
  let instructionName = name ++ (if checked then "_CHECKED" else "")
  match opcodeNamed instructionName
    Some row if representationAllowed instructionName kind =>
      Ok (ScalarOp row.ordinal kind checked)
    _ =>
      Err
        (EmitFault
          "primitive"
          ("unsupported scalar operation: " ++ instructionName))

export
unaryPrimitive : String -> CExpr -> Result EmitFault (Int, List Int)
unaryPrimitive op value = unaryHead op (literalHead value)

unaryHead : String -> Option String -> Result EmitFault (Int, List Int)
unaryHead op (Some head) = do
  kind <- kindOf head
  if op == "not" && head == "Bool" then
    Ok (55, [])
  else if op == "-" then do
    (ScalarOp opcode kind checked) <- scalarInstruction "NEGATE" kind
    Ok (opcode, if checked then [kind, 0] else [kind])
  else
    Err (EmitFault "primitive" ("unsupported unary operator: " ++ op))
unaryHead _ None =
  Err
    (EmitFault
      "primitive"
      "unary operation has no scalar representation evidence")
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "valueKinds" false) (mem "opcodeNamed" false) (mem "representationAllowed" false))))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitFault" true) (mem "EmitState" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "FrameRead" false) (mem "FrameAccess" true) (mem "ChildRole" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true) (mem "binderRowIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "BinderId" true) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("list") ((mem "findIndex" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "toUpperAscii" false))))
(DData Public "ScalarOp" () ((variant "ScalarOp" (ConNamed (field "opcode" (TyCon "Int")) (field "kind" (TyCon "Int")) (field "checked" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "ScalarOp")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ScalarOp" ((rf "opcode" (PVar "$der$a0")) (rf "kind" (PVar "$der$a1")) (rf "checked" (PVar "$der$a2"))) false) (PRec "ScalarOp" ((rf "opcode" (PVar "$der$b0")) (rf "kind" (PVar "$der$b1")) (rf "checked" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "ScalarOp")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ScalarOp" ((rf "opcode" (PVar "$der$a0")) (rf "kind" (PVar "$der$a1")) (rf "checked" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ScalarOp {")) (ELit (LString " opcode = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", checked = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig false "literalHead" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LInt" PWild))) (EApp (EVar "Some") (ELit (LString "Int"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LFloat" PWild))) (EApp (EVar "Some") (ELit (LString "Float"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LU64" PWild PWild))) (EApp (EVar "Some") (ELit (LString "U64"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LI64" PWild PWild))) (EApp (EVar "Some") (ELit (LString "I64"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LByte" PWild))) (EApp (EVar "Some") (ELit (LString "U8"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LString" PWild))) (EApp (EVar "Some") (ELit (LString "String"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LChar" PWild))) (EApp (EVar "Some") (ELit (LString "Char"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LBool" PWild))) (EApp (EVar "Some") (ELit (LString "Bool"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LUnit"))) (EApp (EVar "Some") (ELit (LString "Unit"))))
(DFunDef false "literalHead" (PWild) (EVar "None"))
(DTypeSig false "scalarHead" (TyFun (TyCon "RuntimeType") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "scalarHead" ((PCon "RTInt")) (EApp (EVar "Some") (ELit (LString "Int"))))
(DFunDef false "scalarHead" ((PCon "RTFloat")) (EApp (EVar "Some") (ELit (LString "Float"))))
(DFunDef false "scalarHead" ((PCon "RTBool")) (EApp (EVar "Some") (ELit (LString "Bool"))))
(DFunDef false "scalarHead" ((PCon "RTChar")) (EApp (EVar "Some") (ELit (LString "Char"))))
(DFunDef false "scalarHead" ((PCon "RTString")) (EApp (EVar "Some") (ELit (LString "String"))))
(DFunDef false "scalarHead" ((PCon "RTUnit")) (EApp (EVar "Some") (ELit (LString "Unit"))))
(DFunDef false "scalarHead" ((PCon "RTU64")) (EApp (EVar "Some") (ELit (LString "U64"))))
(DFunDef false "scalarHead" ((PCon "RTI64")) (EApp (EVar "Some") (ELit (LString "I64"))))
(DFunDef false "scalarHead" ((PCon "RTU32")) (EApp (EVar "Some") (ELit (LString "U32"))))
(DFunDef false "scalarHead" ((PCon "RTI32")) (EApp (EVar "Some") (ELit (LString "I32"))))
(DFunDef false "scalarHead" ((PCon "RTU16")) (EApp (EVar "Some") (ELit (LString "U16"))))
(DFunDef false "scalarHead" ((PCon "RTU8")) (EApp (EVar "Some") (ELit (LString "U8"))))
(DFunDef false "scalarHead" ((PCon "RTCon")) (EVar "None"))
(DFunDef false "scalarHead" ((PCon "RTValue")) (EVar "None"))
(DTypeSig true "operandHead" (TyFun (TyCon "EmitState") (TyFun (TyCon "FramedNode") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "operandHead" ((PVar "state") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "source") (arm (PCon "CBinPrim" (POr (PLit (LString "+")) (PLit (LString "-")) (PLit (LString "*")) (PLit (LString "/")) (PLit (LString "%"))) PWild PWild (PVar "tag") PWild) ((GBool (EBinOp "/=" (EVar "tag") (ELit (LString ""))))) (EApp (EVar "Some") (EVar "tag"))) (arm (PCon "CUnOp" (PLit (LString "-")) PWild (PVar "tag") PWild) ((GBool (EBinOp "/=" (EVar "tag") (ELit (LString ""))))) (EApp (EVar "Some") (EVar "tag"))) (arm (PCon "CUnOp" (PLit (LString "-")) PWild PWild PWild) () (EMatch (EFieldAccess (EVar "node") "children") (arm (PList (PTuple (PCon "UnaryOperand") (PVar "value"))) () (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "value"))) (arm PWild () (EVar "None")))) (arm (PCon "CVar" PWild PWild) () (EMatch (EFieldAccess (EVar "node") "reads") (arm (PList (PVar "read")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EAnnot (EVar "read") (TyCon "FrameRead")) "access") (arm (PCon "GlobalName" (PVar "name")) ((GBool (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))) (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalBinders")))) (arm (PCon "GlobalName" PWild) () (EVar "None")) (arm PWild () (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "owner") (PVar "ordinal"))) (EApp (EApp (EVar "BinderId") (EVar "owner")) (EVar "ordinal")))) (EFieldAccess (EVar "read") "binder"))))) (ELam ((PVar "binder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "binderRowIn") (EApp (EVar "Some") (EUnOp "!" (EFieldAccess (EVar "state") "binderTypes")))) (EVar "binder"))) (ELam ((PVar "row")) (EApp (EVar "scalarHead") (EFieldAccess (EVar "row") "brType"))))))) (arm PWild () (EVar "None")))) (arm (PCon "CApp" PWild (PVar "arguments") PWild) () (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "node") "children") (arm (PCons (PTuple (PCon "AppHead") (PVar "head")) PWild) () (EApp (EVar "Some") (EVar "head"))) (arm PWild () (EVar "None")))) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.andThen") (EMatch (ETuple (EFieldAccess (EVar "head") "source") (EFieldAccess (EVar "head") "reads")) (arm (PTuple (PCon "CVar" PWild PWild) (PList (PVar "read"))) () (EMatch (EFieldAccess (EAnnot (EVar "read") (TyCon "FrameRead")) "access") (arm (PCon "GlobalName" (PVar "symbol")) () (EApp (EVar "Some") (EVar "symbol"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None")))) (ELam ((PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "symbol")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeResults")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "arity") (PVar "result")) () (EIf (EBinOp "==" (EApp (EVar "length") (EVar "arguments")) (EVar "arity")) (EMatch (EApp (EVar "kindOf") (EVar "result")) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (EVar "result"))) (arm (PCon "Err" PWild) () (EVar "None"))) (EVar "None"))))))))))) (arm PWild () (EApp (EVar "literalHead") (EFieldAccess (EVar "node") "source")))))
(DTypeSig true "binaryFramed" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "FramedNode") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "ScalarOp"))))))))
(DFunDef false "binaryFramed" ((PVar "state") (PVar "op") (PVar "tag") (PVar "left") (PVar "right")) (ELet false (PVar "l") (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "left")) (ELet false (PVar "r") (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "right")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "/=" (EVar "tag") (ELit (LString ""))) (EApp (EVar "Ok") (EVar "tag")) (EMatch (ETuple (EVar "l") (EVar "r")) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) ((GBool (EBinOp "==" (EVar "a") (EVar "b")))) (EApp (EVar "Ok") (EVar "a"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "binary operation has no scalar representation evidence")))))))) (ELam ((PVar "head")) (ELet false (PVar "compatible") (ELam ((PVar "node")) (ELam ((PVar "evidence")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CLit" PWild) () (EApp (EApp (EApp (EVar "literalCompatible") (EVar "op")) (EVar "head")) (EFieldAccess (EVar "node") "source"))) (arm PWild () (EMatch (EVar "evidence") (arm (PCon "Some" (PVar "actual")) () (EApp (EApp (EApp (EVar "representationCompatible") (EVar "op")) (EVar "head")) (EVar "actual"))) (arm (PCon "None") () (EVar "True"))))))) (EIf (EBinOp "&&" (EApp (EApp (EVar "compatible") (EVar "left")) (EVar "l")) (EApp (EApp (EVar "compatible") (EVar "right")) (EVar "r"))) (EApp (EApp (EApp (EApp (EVar "binaryPrimitive") (EVar "op")) (EVar "head")) (EFieldAccess (EVar "left") "source")) (EFieldAccess (EVar "right") "source")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "scalar tag conflicts with binder representation")))))))))))
(DTypeSig true "appendFramed" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "FramedNode") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "appendFramed" ((PVar "state") (PVar "tag") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "left"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "right"))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EVar "tag") (ELit (LString ""))) (EBinOp "&&" (EBinOp "==" (EVar "l") (EApp (EVar "Some") (ELit (LString "String")))) (EBinOp "==" (EVar "r") (EApp (EVar "Some") (ELit (LString "String")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "binaryFramed") (EVar "state")) (ELit (LString "++"))) (EVar "tag")) (EVar "left")) (EVar "right"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "opcode") (PVar "kind") PWild) () (EApp (EVar "Ok") (ETuple (EVar "opcode") (EListLit (EVar "kind")))))))) (EIf (EBinOp "&&" (EApp (EVar "sequenceHead") (EVar "l")) (EApp (EVar "sequenceHead") (EVar "r"))) (EApp (EVar "Ok") (ETuple (ELit (LInt 100)) (EListLit))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "append operand is not String or List")))))))))
(DTypeSig false "sequenceHead" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "sequenceHead" ((PCon "None")) (EVar "True"))
(DFunDef false "sequenceHead" ((PCon "Some" (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "String"))))
(DTypeSig true "unaryFramed" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "unaryFramed" ((PVar "state") (PVar "op") (PVar "tag") (PVar "node")) (EApp (EApp (EVar "unaryHead") (EVar "op")) (EIf (EBinOp "/=" (EVar "tag") (ELit (LString ""))) (EApp (EVar "Some") (EVar "tag")) (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "node")))))
(DTypeSig false "kindOf" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))
(DFunDef false "kindOf" ((PVar "tag")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "toUpperAscii") (EVar "tag"))) (DoExpr (EMatch (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EVar "valueKinds")) (arm (PCon "Some" (PVar "kind")) () (EApp (EVar "Ok") (EVar "kind"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (EBinOp "++" (ELit (LString "unknown scalar representation: ")) (EVar "tag")))))))))
(DTypeSig false "representationCompatible" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "representationCompatible" ((PVar "op") (PVar "tag") (PVar "actual")) (EIf (EBinOp "==" (EVar "actual") (EVar "tag")) (EVar "True") (EIf (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EApp (EVar "isTaggedFixedHead") (EVar "actual"))) (EMatch (EApp (EVar "binaryName") (EVar "op")) (arm (PCon "Some" (POr (PLit (LString "EQ")) (PLit (LString "NE")) (PLit (LString "LT")) (PLit (LString "LE")) (PLit (LString "GT")) (PLit (LString "GE")))) () (EVar "True")) (arm PWild () (EVar "False"))) (EVar "False"))))
(DTypeSig false "literalCompatible" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "literalCompatible" ((PVar "op") (PVar "tag") (PVar "value")) (EMatch (EApp (EVar "literalHead") (EVar "value")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "head")) () (EBinOp "||" (EApp (EApp (EApp (EVar "representationCompatible") (EVar "op")) (EVar "tag")) (EVar "head")) (EBinOp "&&" (EBinOp "==" (EVar "head") (ELit (LString "Int"))) (EApp (EVar "isTaggedFixedHead") (EVar "tag")))))))
(DTypeSig false "binaryName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "binaryName" ((PLit (LString "+"))) (EApp (EVar "Some") (ELit (LString "ADD"))))
(DFunDef false "binaryName" ((PLit (LString "-"))) (EApp (EVar "Some") (ELit (LString "SUB"))))
(DFunDef false "binaryName" ((PLit (LString "*"))) (EApp (EVar "Some") (ELit (LString "MUL"))))
(DFunDef false "binaryName" ((PLit (LString "/"))) (EApp (EVar "Some") (ELit (LString "DIV"))))
(DFunDef false "binaryName" ((PLit (LString "%"))) (EApp (EVar "Some") (ELit (LString "REM"))))
(DFunDef false "binaryName" ((PLit (LString "=="))) (EApp (EVar "Some") (ELit (LString "EQ"))))
(DFunDef false "binaryName" ((PLit (LString "/="))) (EApp (EVar "Some") (ELit (LString "NE"))))
(DFunDef false "binaryName" ((PLit (LString "<"))) (EApp (EVar "Some") (ELit (LString "LT"))))
(DFunDef false "binaryName" ((PLit (LString "<="))) (EApp (EVar "Some") (ELit (LString "LE"))))
(DFunDef false "binaryName" ((PLit (LString ">"))) (EApp (EVar "Some") (ELit (LString "GT"))))
(DFunDef false "binaryName" ((PLit (LString ">="))) (EApp (EVar "Some") (ELit (LString "GE"))))
(DFunDef false "binaryName" ((PLit (LString "++"))) (EApp (EVar "Some") (ELit (LString "APPEND"))))
(DFunDef false "binaryName" (PWild) (EVar "None"))
(DTypeSig true "binaryPrimitive" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "ScalarOp")))))))
(DFunDef false "binaryPrimitive" ((PVar "op") (PVar "tag") (PVar "left") (PVar "right")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "/=" (EVar "tag") (ELit (LString ""))) (EApp (EVar "Ok") (EVar "tag")) (EMatch (ETuple (EApp (EVar "literalHead") (EVar "left")) (EApp (EVar "literalHead") (EVar "right"))) (arm (PTuple (PCon "Some" (PVar "l")) (PCon "Some" (PVar "r"))) ((GBool (EBinOp "==" (EVar "l") (EVar "r")))) (EApp (EVar "Ok") (EVar "l"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "binary operation has no scalar representation evidence")))))))) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "kindOf") (EVar "head"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "literalCompatible") (EVar "op")) (EVar "head")) (EVar "left")) (EApp (EApp (EApp (EVar "literalCompatible") (EVar "op")) (EVar "head")) (EVar "right"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "scalar tag conflicts with literal representation")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "binaryName") (EVar "op")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "Ok") (EVar "name"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (EBinOp "++" (ELit (LString "unsupported binary operator: ")) (EVar "op"))))))) (ELam ((PVar "name")) (EApp (EApp (EVar "scalarInstruction") (EVar "name")) (EVar "kind")))))))))))
(DTypeSig false "scalarInstruction" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "ScalarOp")))))
(DFunDef false "scalarInstruction" ((PVar "name") (PVar "kind")) (EBlock (DoLet false false (PVar "checked") (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "kind") (ELit (LInt 0))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "ADD"))) (EBinOp "==" (EVar "name") (ELit (LString "SUB")))) (EBinOp "==" (EVar "name") (ELit (LString "MUL")))) (EBinOp "==" (EVar "name") (ELit (LString "NEGATE"))))) (EBinOp "&&" (EBinOp "/=" (EVar "kind") (ELit (LInt 1))) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "DIV"))) (EBinOp "==" (EVar "name") (ELit (LString "REM"))))))) (DoLet false false (PVar "instructionName") (EBinOp "++" (EVar "name") (EIf (EVar "checked") (ELit (LString "_CHECKED")) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "opcodeNamed") (EVar "instructionName")) (arm (PCon "Some" (PVar "row")) ((GBool (EApp (EApp (EVar "representationAllowed") (EVar "instructionName")) (EVar "kind")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ScalarOp") (EFieldAccess (EVar "row") "ordinal")) (EVar "kind")) (EVar "checked")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (EBinOp "++" (ELit (LString "unsupported scalar operation: ")) (EVar "instructionName")))))))))
(DTypeSig true "unaryPrimitive" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "unaryPrimitive" ((PVar "op") (PVar "value")) (EApp (EApp (EVar "unaryHead") (EVar "op")) (EApp (EVar "literalHead") (EVar "value"))))
(DTypeSig false "unaryHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "unaryHead" ((PVar "op") (PCon "Some" (PVar "head"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "kindOf") (EVar "head"))) (ELam ((PVar "kind")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "not"))) (EBinOp "==" (EVar "head") (ELit (LString "Bool")))) (EApp (EVar "Ok") (ETuple (ELit (LInt 55)) (EListLit))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "scalarInstruction") (ELit (LString "NEGATE"))) (EVar "kind"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "opcode") (PVar "kind") (PVar "checked")) () (EApp (EVar "Ok") (ETuple (EVar "opcode") (EIf (EVar "checked") (EListLit (EVar "kind") (ELit (LInt 0))) (EListLit (EVar "kind"))))))))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (EBinOp "++" (ELit (LString "unsupported unary operator: ")) (EVar "op")))))))))
(DFunDef false "unaryHead" (PWild (PCon "None")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "unary operation has no scalar representation evidence")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("backend" "bc_isa") ((mem "valueKinds" false) (mem "opcodeNamed" false) (mem "representationAllowed" false))))
(DUse false (UseGroup ("backend" "bc_emit_state") ((mem "EmitFault" true) (mem "EmitState" false))))
(DUse false (UseGroup ("backend" "bc_frames") ((mem "FramedNode" false) (mem "FrameRead" false) (mem "FrameAccess" true) (mem "ChildRole" true))))
(DUse false (UseGroup ("types" "runtime_types") ((mem "RuntimeType" true) (mem "binderRowIn" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true) (mem "BinderId" true) (mem "isTaggedFixedHead" false))))
(DUse false (UseGroup ("ir" "core_ir") ((mem "CExpr" true))))
(DUse false (UseGroup ("list") ((mem "findIndex" false))))
(DUse false (UseAlias ("map") "M"))
(DUse false (UseGroup ("string") ((mem "toUpperAscii" false))))
(DData Public "ScalarOp" () ((variant "ScalarOp" (ConNamed (field "opcode" (TyCon "Int")) (field "kind" (TyCon "Int")) (field "checked" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "ScalarOp")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "ScalarOp" ((rf "opcode" (PVar "$der$a0")) (rf "kind" (PVar "$der$a1")) (rf "checked" (PVar "$der$a2"))) false) (PRec "ScalarOp" ((rf "opcode" (PVar "$der$b0")) (rf "kind" (PVar "$der$b1")) (rf "checked" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "ScalarOp")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "ScalarOp" ((rf "opcode" (PVar "$der$a0")) (rf "kind" (PVar "$der$a1")) (rf "checked" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "ScalarOp {")) (ELit (LString " opcode = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", kind = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", checked = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig false "literalHead" (TyFun (TyCon "CExpr") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LInt" PWild))) (EApp (EVar "Some") (ELit (LString "Int"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LFloat" PWild))) (EApp (EVar "Some") (ELit (LString "Float"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LU64" PWild PWild))) (EApp (EVar "Some") (ELit (LString "U64"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LI64" PWild PWild))) (EApp (EVar "Some") (ELit (LString "I64"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LByte" PWild))) (EApp (EVar "Some") (ELit (LString "U8"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LString" PWild))) (EApp (EVar "Some") (ELit (LString "String"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LChar" PWild))) (EApp (EVar "Some") (ELit (LString "Char"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LBool" PWild))) (EApp (EVar "Some") (ELit (LString "Bool"))))
(DFunDef false "literalHead" ((PCon "CLit" (PCon "LUnit"))) (EApp (EVar "Some") (ELit (LString "Unit"))))
(DFunDef false "literalHead" (PWild) (EVar "None"))
(DTypeSig false "scalarHead" (TyFun (TyCon "RuntimeType") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "scalarHead" ((PCon "RTInt")) (EApp (EVar "Some") (ELit (LString "Int"))))
(DFunDef false "scalarHead" ((PCon "RTFloat")) (EApp (EVar "Some") (ELit (LString "Float"))))
(DFunDef false "scalarHead" ((PCon "RTBool")) (EApp (EVar "Some") (ELit (LString "Bool"))))
(DFunDef false "scalarHead" ((PCon "RTChar")) (EApp (EVar "Some") (ELit (LString "Char"))))
(DFunDef false "scalarHead" ((PCon "RTString")) (EApp (EVar "Some") (ELit (LString "String"))))
(DFunDef false "scalarHead" ((PCon "RTUnit")) (EApp (EVar "Some") (ELit (LString "Unit"))))
(DFunDef false "scalarHead" ((PCon "RTU64")) (EApp (EVar "Some") (ELit (LString "U64"))))
(DFunDef false "scalarHead" ((PCon "RTI64")) (EApp (EVar "Some") (ELit (LString "I64"))))
(DFunDef false "scalarHead" ((PCon "RTU32")) (EApp (EVar "Some") (ELit (LString "U32"))))
(DFunDef false "scalarHead" ((PCon "RTI32")) (EApp (EVar "Some") (ELit (LString "I32"))))
(DFunDef false "scalarHead" ((PCon "RTU16")) (EApp (EVar "Some") (ELit (LString "U16"))))
(DFunDef false "scalarHead" ((PCon "RTU8")) (EApp (EVar "Some") (ELit (LString "U8"))))
(DFunDef false "scalarHead" ((PCon "RTCon")) (EVar "None"))
(DFunDef false "scalarHead" ((PCon "RTValue")) (EVar "None"))
(DTypeSig true "operandHead" (TyFun (TyCon "EmitState") (TyFun (TyCon "FramedNode") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "operandHead" ((PVar "state") (PVar "node")) (EMatch (EFieldAccess (EVar "node") "source") (arm (PCon "CBinPrim" (POr (PLit (LString "+")) (PLit (LString "-")) (PLit (LString "*")) (PLit (LString "/")) (PLit (LString "%"))) PWild PWild (PVar "tag") PWild) ((GBool (EBinOp "/=" (EVar "tag") (ELit (LString ""))))) (EApp (EVar "Some") (EVar "tag"))) (arm (PCon "CUnOp" (PLit (LString "-")) PWild (PVar "tag") PWild) ((GBool (EBinOp "/=" (EVar "tag") (ELit (LString ""))))) (EApp (EVar "Some") (EVar "tag"))) (arm (PCon "CUnOp" (PLit (LString "-")) PWild PWild PWild) () (EMatch (EFieldAccess (EVar "node") "children") (arm (PList (PTuple (PCon "UnaryOperand") (PVar "value"))) () (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "value"))) (arm PWild () (EVar "None")))) (arm (PCon "CVar" PWild PWild) () (EMatch (EFieldAccess (EVar "node") "reads") (arm (PList (PVar "read")) () (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EAnnot (EVar "read") (TyCon "FrameRead")) "access") (arm (PCon "GlobalName" (PVar "name")) ((GBool (EApp (EApp (EVar "M.has") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalValues"))))) (EApp (EApp (EVar "M.get") (EVar "name")) (EUnOp "!" (EFieldAccess (EVar "state") "globalBinders")))) (arm (PCon "GlobalName" PWild) () (EVar "None")) (arm PWild () (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "owner") (PVar "ordinal"))) (EApp (EApp (EVar "BinderId") (EVar "owner")) (EVar "ordinal")))) (EFieldAccess (EVar "read") "binder"))))) (ELam ((PVar "binder")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "binderRowIn") (EApp (EVar "Some") (EUnOp "!" (EFieldAccess (EVar "state") "binderTypes")))) (EVar "binder"))) (ELam ((PVar "row")) (EApp (EVar "scalarHead") (EFieldAccess (EVar "row") "brType"))))))) (arm PWild () (EVar "None")))) (arm (PCon "CApp" PWild (PVar "arguments") PWild) () (EApp (EApp (EVar "$core.andThen") (EMatch (EFieldAccess (EVar "node") "children") (arm (PCons (PTuple (PCon "AppHead") (PVar "head")) PWild) () (EApp (EVar "Some") (EVar "head"))) (arm PWild () (EVar "None")))) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.andThen") (EMatch (ETuple (EFieldAccess (EVar "head") "source") (EFieldAccess (EVar "head") "reads")) (arm (PTuple (PCon "CVar" PWild PWild) (PList (PVar "read"))) () (EMatch (EFieldAccess (EAnnot (EVar "read") (TyCon "FrameRead")) "access") (arm (PCon "GlobalName" (PVar "symbol")) () (EApp (EVar "Some") (EVar "symbol"))) (arm PWild () (EVar "None")))) (arm PWild () (EVar "None")))) (ELam ((PVar "symbol")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "M.get") (EVar "symbol")) (EUnOp "!" (EFieldAccess (EVar "state") "runtimeResults")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "arity") (PVar "result")) () (EIf (EBinOp "==" (EApp (EMethodRef "length") (EVar "arguments")) (EVar "arity")) (EMatch (EApp (EVar "kindOf") (EVar "result")) (arm (PCon "Ok" PWild) () (EApp (EVar "Some") (EVar "result"))) (arm (PCon "Err" PWild) () (EVar "None"))) (EVar "None"))))))))))) (arm PWild () (EApp (EVar "literalHead") (EFieldAccess (EVar "node") "source")))))
(DTypeSig true "binaryFramed" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "FramedNode") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "ScalarOp"))))))))
(DFunDef false "binaryFramed" ((PVar "state") (PVar "op") (PVar "tag") (PVar "left") (PVar "right")) (ELet false (PVar "l") (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "left")) (ELet false (PVar "r") (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "right")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "/=" (EVar "tag") (ELit (LString ""))) (EApp (EVar "Ok") (EVar "tag")) (EMatch (ETuple (EVar "l") (EVar "r")) (arm (PTuple (PCon "Some" (PVar "a")) (PCon "Some" (PVar "b"))) ((GBool (EBinOp "==" (EVar "a") (EVar "b")))) (EApp (EVar "Ok") (EVar "a"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "binary operation has no scalar representation evidence")))))))) (ELam ((PVar "head")) (ELet false (PVar "compatible") (ELam ((PVar "node")) (ELam ((PVar "evidence")) (EMatch (EFieldAccess (EAnnot (EVar "node") (TyCon "FramedNode")) "source") (arm (PCon "CLit" PWild) () (EApp (EApp (EApp (EVar "literalCompatible") (EVar "op")) (EVar "head")) (EFieldAccess (EVar "node") "source"))) (arm PWild () (EMatch (EVar "evidence") (arm (PCon "Some" (PVar "actual")) () (EApp (EApp (EApp (EVar "representationCompatible") (EVar "op")) (EVar "head")) (EVar "actual"))) (arm (PCon "None") () (EVar "True"))))))) (EIf (EBinOp "&&" (EApp (EApp (EVar "compatible") (EVar "left")) (EVar "l")) (EApp (EApp (EVar "compatible") (EVar "right")) (EVar "r"))) (EApp (EApp (EApp (EApp (EVar "binaryPrimitive") (EVar "op")) (EVar "head")) (EFieldAccess (EVar "left") "source")) (EFieldAccess (EVar "right") "source")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "scalar tag conflicts with binder representation")))))))))))
(DTypeSig true "appendFramed" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "FramedNode") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "appendFramed" ((PVar "state") (PVar "tag") (PVar "left") (PVar "right")) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "left"))) (DoLet false false (PVar "r") (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "right"))) (DoExpr (EIf (EBinOp "||" (EBinOp "/=" (EVar "tag") (ELit (LString ""))) (EBinOp "&&" (EBinOp "==" (EVar "l") (EApp (EVar "Some") (ELit (LString "String")))) (EBinOp "==" (EVar "r") (EApp (EVar "Some") (ELit (LString "String")))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EVar "binaryFramed") (EVar "state")) (ELit (LString "++"))) (EVar "tag")) (EVar "left")) (EVar "right"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "opcode") (PVar "kind") PWild) () (EApp (EVar "Ok") (ETuple (EVar "opcode") (EListLit (EVar "kind")))))))) (EIf (EBinOp "&&" (EApp (EVar "sequenceHead") (EVar "l")) (EApp (EVar "sequenceHead") (EVar "r"))) (EApp (EVar "Ok") (ETuple (ELit (LInt 100)) (EListLit))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "append operand is not String or List")))))))))
(DTypeSig false "sequenceHead" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyCon "Bool")))
(DFunDef false "sequenceHead" ((PCon "None")) (EVar "True"))
(DFunDef false "sequenceHead" ((PCon "Some" (PVar "head"))) (EBinOp "==" (EVar "head") (ELit (LString "String"))))
(DTypeSig true "unaryFramed" (TyFun (TyCon "EmitState") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "FramedNode") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))))
(DFunDef false "unaryFramed" ((PVar "state") (PVar "op") (PVar "tag") (PVar "node")) (EApp (EApp (EVar "unaryHead") (EVar "op")) (EIf (EBinOp "/=" (EVar "tag") (ELit (LString ""))) (EApp (EVar "Some") (EVar "tag")) (EApp (EApp (EVar "operandHead") (EVar "state")) (EVar "node")))))
(DTypeSig false "kindOf" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "Int"))))
(DFunDef false "kindOf" ((PVar "tag")) (EBlock (DoLet false false (PVar "key") (EApp (EVar "toUpperAscii") (EVar "tag"))) (DoExpr (EMatch (EApp (EApp (EVar "findIndex") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "key")))) (EVar "valueKinds")) (arm (PCon "Some" (PVar "kind")) () (EApp (EVar "Ok") (EVar "kind"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (EBinOp "++" (ELit (LString "unknown scalar representation: ")) (EVar "tag")))))))))
(DTypeSig false "representationCompatible" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool")))))
(DFunDef false "representationCompatible" ((PVar "op") (PVar "tag") (PVar "actual")) (EIf (EBinOp "==" (EVar "actual") (EVar "tag")) (EVar "True") (EIf (EBinOp "&&" (EBinOp "==" (EVar "tag") (ELit (LString "Int"))) (EApp (EVar "isTaggedFixedHead") (EVar "actual"))) (EMatch (EApp (EVar "binaryName") (EVar "op")) (arm (PCon "Some" (POr (PLit (LString "EQ")) (PLit (LString "NE")) (PLit (LString "LT")) (PLit (LString "LE")) (PLit (LString "GT")) (PLit (LString "GE")))) () (EVar "True")) (arm PWild () (EVar "False"))) (EVar "False"))))
(DTypeSig false "literalCompatible" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyCon "Bool")))))
(DFunDef false "literalCompatible" ((PVar "op") (PVar "tag") (PVar "value")) (EMatch (EApp (EVar "literalHead") (EVar "value")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PVar "head")) () (EBinOp "||" (EApp (EApp (EApp (EVar "representationCompatible") (EVar "op")) (EVar "tag")) (EVar "head")) (EBinOp "&&" (EBinOp "==" (EVar "head") (ELit (LString "Int"))) (EApp (EVar "isTaggedFixedHead") (EVar "tag")))))))
(DTypeSig false "binaryName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "binaryName" ((PLit (LString "+"))) (EApp (EVar "Some") (ELit (LString "ADD"))))
(DFunDef false "binaryName" ((PLit (LString "-"))) (EApp (EVar "Some") (ELit (LString "SUB"))))
(DFunDef false "binaryName" ((PLit (LString "*"))) (EApp (EVar "Some") (ELit (LString "MUL"))))
(DFunDef false "binaryName" ((PLit (LString "/"))) (EApp (EVar "Some") (ELit (LString "DIV"))))
(DFunDef false "binaryName" ((PLit (LString "%"))) (EApp (EVar "Some") (ELit (LString "REM"))))
(DFunDef false "binaryName" ((PLit (LString "=="))) (EApp (EVar "Some") (ELit (LString "EQ"))))
(DFunDef false "binaryName" ((PLit (LString "/="))) (EApp (EVar "Some") (ELit (LString "NE"))))
(DFunDef false "binaryName" ((PLit (LString "<"))) (EApp (EVar "Some") (ELit (LString "LT"))))
(DFunDef false "binaryName" ((PLit (LString "<="))) (EApp (EVar "Some") (ELit (LString "LE"))))
(DFunDef false "binaryName" ((PLit (LString ">"))) (EApp (EVar "Some") (ELit (LString "GT"))))
(DFunDef false "binaryName" ((PLit (LString ">="))) (EApp (EVar "Some") (ELit (LString "GE"))))
(DFunDef false "binaryName" ((PLit (LString "++"))) (EApp (EVar "Some") (ELit (LString "APPEND"))))
(DFunDef false "binaryName" (PWild) (EVar "None"))
(DTypeSig true "binaryPrimitive" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyFun (TyCon "CExpr") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "ScalarOp")))))))
(DFunDef false "binaryPrimitive" ((PVar "op") (PVar "tag") (PVar "left") (PVar "right")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "/=" (EVar "tag") (ELit (LString ""))) (EApp (EVar "Ok") (EVar "tag")) (EMatch (ETuple (EApp (EVar "literalHead") (EVar "left")) (EApp (EVar "literalHead") (EVar "right"))) (arm (PTuple (PCon "Some" (PVar "l")) (PCon "Some" (PVar "r"))) ((GBool (EBinOp "==" (EVar "l") (EVar "r")))) (EApp (EVar "Ok") (EVar "l"))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "binary operation has no scalar representation evidence")))))))) (ELam ((PVar "head")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "kindOf") (EVar "head"))) (ELam ((PVar "kind")) (EApp (EApp (EVar "$core.andThen") (EIf (EBinOp "&&" (EApp (EApp (EApp (EVar "literalCompatible") (EVar "op")) (EVar "head")) (EVar "left")) (EApp (EApp (EApp (EVar "literalCompatible") (EVar "op")) (EVar "head")) (EVar "right"))) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "scalar tag conflicts with literal representation")))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EMatch (EApp (EVar "binaryName") (EVar "op")) (arm (PCon "Some" (PVar "name")) () (EApp (EVar "Ok") (EVar "name"))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (EBinOp "++" (ELit (LString "unsupported binary operator: ")) (EVar "op"))))))) (ELam ((PVar "name")) (EApp (EApp (EVar "scalarInstruction") (EVar "name")) (EVar "kind")))))))))))
(DTypeSig false "scalarInstruction" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyCon "ScalarOp")))))
(DFunDef false "scalarInstruction" ((PVar "name") (PVar "kind")) (EBlock (DoLet false false (PVar "checked") (EBinOp "||" (EBinOp "&&" (EBinOp "==" (EVar "kind") (ELit (LInt 0))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "ADD"))) (EBinOp "==" (EVar "name") (ELit (LString "SUB")))) (EBinOp "==" (EVar "name") (ELit (LString "MUL")))) (EBinOp "==" (EVar "name") (ELit (LString "NEGATE"))))) (EBinOp "&&" (EBinOp "/=" (EVar "kind") (ELit (LInt 1))) (EBinOp "||" (EBinOp "==" (EVar "name") (ELit (LString "DIV"))) (EBinOp "==" (EVar "name") (ELit (LString "REM"))))))) (DoLet false false (PVar "instructionName") (EBinOp "++" (EVar "name") (EIf (EVar "checked") (ELit (LString "_CHECKED")) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "opcodeNamed") (EVar "instructionName")) (arm (PCon "Some" (PVar "row")) ((GBool (EApp (EApp (EVar "representationAllowed") (EVar "instructionName")) (EVar "kind")))) (EApp (EVar "Ok") (EApp (EApp (EApp (EVar "ScalarOp") (EFieldAccess (EVar "row") "ordinal")) (EVar "kind")) (EVar "checked")))) (arm PWild () (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (EBinOp "++" (ELit (LString "unsupported scalar operation: ")) (EVar "instructionName")))))))))
(DTypeSig true "unaryPrimitive" (TyFun (TyCon "String") (TyFun (TyCon "CExpr") (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "unaryPrimitive" ((PVar "op") (PVar "value")) (EApp (EApp (EVar "unaryHead") (EVar "op")) (EApp (EVar "literalHead") (EVar "value"))))
(DTypeSig false "unaryHead" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyApp (TyApp (TyCon "Result") (TyCon "EmitFault")) (TyTuple (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))))
(DFunDef false "unaryHead" ((PVar "op") (PCon "Some" (PVar "head"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "kindOf") (EVar "head"))) (ELam ((PVar "kind")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "op") (ELit (LString "not"))) (EBinOp "==" (EVar "head") (ELit (LString "Bool")))) (EApp (EVar "Ok") (ETuple (ELit (LInt 55)) (EListLit))) (EIf (EBinOp "==" (EVar "op") (ELit (LString "-"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "scalarInstruction") (ELit (LString "NEGATE"))) (EVar "kind"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PCon "ScalarOp" (PVar "opcode") (PVar "kind") (PVar "checked")) () (EApp (EVar "Ok") (ETuple (EVar "opcode") (EIf (EVar "checked") (EListLit (EVar "kind") (ELit (LInt 0))) (EListLit (EVar "kind"))))))))) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (EBinOp "++" (ELit (LString "unsupported unary operator: ")) (EVar "op")))))))))
(DFunDef false "unaryHead" (PWild (PCon "None")) (EApp (EVar "Err") (EApp (EApp (EVar "EmitFault") (ELit (LString "primitive"))) (ELit (LString "unary operation has no scalar representation evidence")))))
