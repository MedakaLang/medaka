# META
source_lines=92
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/request_id.mdk — whom to answer when a JSON-RPC message does
-- not parse.
--
-- `agent-service/request_id.mdk` holds the same function for the agent service,
-- a project of its own that imports nothing of the compiler.
-- `agent-service/test/check_test.mdk` holds the two to one text.
-- lint-disable-file rule-duplicate-body

import json.{Json(..), parse}

{- | The `id` of the JSON-RPC message `text`, which `json.parse` refused, or
   `null` when no readable one is there.

   A message can be refused for something that says nothing about who sent it,
   an integer out of range or an end cut off. The client still waits for the
   answer to the id it wrote.

   > requestIdIn "{\"id\": 7, \"params\": {\"id\": 1, \"n\": 1e"
   7
   > requestIdIn "{\"params\": {\"id\": 1}, \"n\": x}"
   null -}
export
requestIdIn : String -> Json
requestIdIn text =
  let chars = stringToChars text
  optionOr JNull (memberFrom chars 0 0)

-- The value of the member `id` of the outermost object, looked for from [i] on,
-- which is inside [depth] brackets.
memberFrom : Array Char -> Int -> Int -> Option Json
memberFrom chars i depth
  | i >= arrayLength chars = None
  | otherwise = match chars[i]
    '"' =>
      let end = stringEnd chars (i + 1)
      let colon = skipBlanks chars end
      if depth == 1
        && charsBetween chars i end == "\"id\""
        && charAt chars colon == Some ':' then
        scalarAt chars (skipBlanks chars (colon + 1))
      else
        memberFrom chars end depth
    '{' => memberFrom chars (i + 1) (depth + 1)
    '[' => memberFrom chars (i + 1) (depth + 1)
    '}' => memberFrom chars (i + 1) (depth - 1)
    ']' => memberFrom chars (i + 1) (depth - 1)
    _ => memberFrom chars (i + 1) depth

-- The number or string that starts at [i], the only values an id may take.
scalarAt : Array Char -> Int -> Option Json
scalarAt chars i =
  let end =
    if charAt chars i == Some '"' then
      stringEnd chars (i + 1)
    else
      wordEnd chars i
  match parse (charsBetween chars i end)
    Ok (id@(JInt _)) => Some id
    Ok (id@(JFloat _)) => Some id
    Ok (id@(JString _)) => Some id
    _ => None

-- The index after the quote that closes the string whose text starts at [i], or
-- the end of the text when none does.
stringEnd : Array Char -> Int -> Int
stringEnd chars i = match charAt chars i
  None => arrayLength chars
  Some '"' => i + 1
  Some '\\' => stringEnd chars (i + 2)
  Some _ => stringEnd chars (i + 1)

wordEnd : Array Char -> Int -> Int
wordEnd chars i = match charAt chars i
  None => i
  Some c =>
    if c == ',' || c == '}' || c == ']' || isBlank c then
      i
    else
      wordEnd chars (i + 1)

skipBlanks : Array Char -> Int -> Int
skipBlanks chars i =
  if option False isBlank (charAt chars i) then skipBlanks chars (i + 1) else i

isBlank : Char -> Bool
isBlank c = c == ' ' || c == '\t' || c == '\n' || c == '\r'

charAt : Array Char -> Int -> Option Char
charAt chars i = if i < arrayLength chars then Some chars[i] else None

charsBetween : Array Char -> Int -> Int -> String
charsBetween chars from to = stringFromChars chars.[from..to]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "parse" false))))
(DTypeSig true "requestIdIn" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "requestIdIn" ((PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "text"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (ELit (LInt 0))) (ELit (LInt 0)))))))
(DTypeSig false "memberFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "memberFrom" ((PVar "chars") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i")) (arm (PLit (LChar "\"")) () (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoLet false false (PVar "colon") (EApp (EApp (EVar "skipBlanks") (EVar "chars")) (EVar "end"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "charsBetween") (EVar "chars")) (EVar "i")) (EVar "end")) (ELit (LString "\"id\"")))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "colon")) (EApp (EVar "Some") (ELit (LChar ":"))))) (EApp (EApp (EVar "scalarAt") (EVar "chars")) (EApp (EApp (EVar "skipBlanks") (EVar "chars")) (EBinOp "+" (EVar "colon") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EVar "end")) (EVar "depth")))))) (arm (PLit (LChar "{")) () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "[")) () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "}")) () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "]")) () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm PWild () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "scalarAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "scalarAt" ((PVar "chars") (PVar "i")) (EBlock (DoLet false false (PVar "end") (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "i")) (EApp (EVar "Some") (ELit (LChar "\"")))) (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "wordEnd") (EVar "chars")) (EVar "i")))) (DoExpr (EMatch (EApp (EVar "parse") (EApp (EApp (EApp (EVar "charsBetween") (EVar "chars")) (EVar "i")) (EVar "end"))) (arm (PCon "Ok" (PAs "id" (PCon "JInt" PWild))) () (EApp (EVar "Some") (EVar "id"))) (arm (PCon "Ok" (PAs "id" (PCon "JFloat" PWild))) () (EApp (EVar "Some") (EVar "id"))) (arm (PCon "Ok" (PAs "id" (PCon "JString" PWild))) () (EApp (EVar "Some") (EVar "id"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "stringEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "stringEnd" ((PVar "chars") (PVar "i")) (EMatch (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "i")) (arm (PCon "None") () (EApp (EVar "arrayLength") (EVar "chars"))) (arm (PCon "Some" (PLit (LChar "\""))) () (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Some" (PLit (LChar "\\"))) () (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "wordEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "wordEnd" ((PVar "chars") (PVar "i")) (EMatch (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "i")) (arm (PCon "None") () (EVar "i")) (arm (PCon "Some" (PVar "c")) () (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ","))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EApp (EVar "isBlank") (EVar "c"))) (EVar "i") (EApp (EApp (EVar "wordEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "skipBlanks" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipBlanks" ((PVar "chars") (PVar "i")) (EIf (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "isBlank")) (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "i"))) (EApp (EApp (EVar "skipBlanks") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "isBlank" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBlank" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))) (EBinOp "==" (EVar "c") (ELit (LChar "\n")))) (EBinOp "==" (EVar "c") (ELit (LChar "\r")))))
(DTypeSig false "charAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char")))))
(DFunDef false "charAt" ((PVar "chars") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i"))) (EVar "None")))
(DTypeSig false "charsBetween" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "charsBetween" ((PVar "chars") (PVar "from") (PVar "to")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "$core.slice") (EVar "chars")) (EVar "from")) (EVar "to"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "parse" false))))
(DTypeSig true "requestIdIn" (TyFun (TyCon "String") (TyCon "Json")))
(DFunDef false "requestIdIn" ((PVar "text")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "text"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "JNull")) (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (ELit (LInt 0))) (ELit (LInt 0)))))))
(DTypeSig false "memberFrom" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json"))))))
(DFunDef false "memberFrom" ((PVar "chars") (PVar "i") (PVar "depth")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "None") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i")) (arm (PLit (LChar "\"")) () (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (DoLet false false (PVar "colon") (EApp (EApp (EVar "skipBlanks") (EVar "chars")) (EVar "end"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "depth") (ELit (LInt 1))) (EBinOp "==" (EApp (EApp (EApp (EVar "charsBetween") (EVar "chars")) (EVar "i")) (EVar "end")) (ELit (LString "\"id\"")))) (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "colon")) (EApp (EVar "Some") (ELit (LChar ":"))))) (EApp (EApp (EVar "scalarAt") (EVar "chars")) (EApp (EApp (EVar "skipBlanks") (EVar "chars")) (EBinOp "+" (EVar "colon") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EVar "end")) (EVar "depth")))))) (arm (PLit (LChar "{")) () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "[")) () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "}")) () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm (PLit (LChar "]")) () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "depth") (ELit (LInt 1))))) (arm PWild () (EApp (EApp (EApp (EVar "memberFrom") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "depth")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "scalarAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json")))))
(DFunDef false "scalarAt" ((PVar "chars") (PVar "i")) (EBlock (DoLet false false (PVar "end") (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "i")) (EApp (EVar "Some") (ELit (LChar "\"")))) (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "wordEnd") (EVar "chars")) (EVar "i")))) (DoExpr (EMatch (EApp (EVar "parse") (EApp (EApp (EApp (EVar "charsBetween") (EVar "chars")) (EVar "i")) (EVar "end"))) (arm (PCon "Ok" (PAs "id" (PCon "JInt" PWild))) () (EApp (EVar "Some") (EVar "id"))) (arm (PCon "Ok" (PAs "id" (PCon "JFloat" PWild))) () (EApp (EVar "Some") (EVar "id"))) (arm (PCon "Ok" (PAs "id" (PCon "JString" PWild))) () (EApp (EVar "Some") (EVar "id"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "stringEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "stringEnd" ((PVar "chars") (PVar "i")) (EMatch (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "i")) (arm (PCon "None") () (EApp (EVar "arrayLength") (EVar "chars"))) (arm (PCon "Some" (PLit (LChar "\""))) () (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Some" (PLit (LChar "\\"))) () (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))
(DTypeSig false "wordEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "wordEnd" ((PVar "chars") (PVar "i")) (EMatch (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "i")) (arm (PCon "None") () (EVar "i")) (arm (PCon "Some" (PVar "c")) () (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar ","))) (EBinOp "==" (EVar "c") (ELit (LChar "}")))) (EBinOp "==" (EVar "c") (ELit (LChar "]")))) (EApp (EVar "isBlank") (EVar "c"))) (EVar "i") (EApp (EApp (EVar "wordEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "skipBlanks" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipBlanks" ((PVar "chars") (PVar "i")) (EIf (EApp (EApp (EApp (EVar "option") (EVar "False")) (EVar "isBlank")) (EApp (EApp (EVar "charAt") (EVar "chars")) (EVar "i"))) (EApp (EApp (EVar "skipBlanks") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "i")))
(DTypeSig false "isBlank" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBlank" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar " "))) (EBinOp "==" (EVar "c") (ELit (LChar "\t")))) (EBinOp "==" (EVar "c") (ELit (LChar "\n")))) (EBinOp "==" (EVar "c") (ELit (LChar "\r")))))
(DTypeSig false "charAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char")))))
(DFunDef false "charAt" ((PVar "chars") (PVar "i")) (EIf (EBinOp "<" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "chars")) (EVar "i"))) (EVar "None")))
(DTypeSig false "charsBetween" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "charsBetween" ((PVar "chars") (PVar "from") (PVar "to")) (EApp (EVar "stringFromChars") (EApp (EApp (EApp (EVar "$core.slice") (EVar "chars")) (EVar "from")) (EVar "to"))))
