# META
source_lines=95
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/lsp_signature.mdk — the `SignatureHelp` an editor shows inside an
-- application: what is applied with its type, and the parameter the cursor is at.

import array.{get as arrayAt}
import json.{Json(..), jArray, jObject}
import list.{reverse}

{- | The parameters a type as it is printed takes, each from one character up to another.
   A constraint before `=>` is none.

   > map ((a, b) => stringSlice a b "Eq a => a -> (b -> <IO> c) -> d") (parametersOf "Eq a => a -> (b -> <IO> c) -> d")
   ["a", "(b -> <IO> c)"]

   > parametersOf "List Int"
   [] -}
export
parametersOf : String -> List (Int, Int)
parametersOf type' =
  let chars = stringToChars type'
  let at i = optionOr ' ' (arrayAt i chars)
  -- [from] is where the part being read starts, and [depth] how many brackets hold it
  let go i from depth found =
    if i >= arrayLength chars then
      found
    else match (at i, at (i + 1))
      ('-', '>') =>
        if depth == 0 then
          go (i + 2) (i + 2) depth ((from, i) :: found)
        else
          go (i + 2) from depth found
      ('=', '>') => go (i + 2) (if depth == 0 then i + 2 else from) depth found
      ('(' | '[' | '{' | '<', _) => go (i + 1) from (depth + 1) found
      (')' | ']' | '}' | '>', _) => go (i + 1) from (depth - 1) found
      ('"', _) => go (stringEnd chars (i + 1)) from depth found
      _ => go (i + 1) from depth found
  map (trimmed at) (reverse (go 0 0 0 []))

-- Where the string that is open at [i] ends.
stringEnd : Array Char -> Int -> Int
stringEnd chars start = go start
  where
    go i = match arrayAt i chars
      None | Some '"' => i + 1
      Some '\\' => go (i + 2)
      Some _ => go (i + 1)

-- A part without the spaces around it.
trimmed : (Int -> Char) -> (Int, Int) -> (Int, Int)
trimmed at (from, to)
  | from < to && at from == ' ' = trimmed at (from + 1, to)
  | from < to && at (to - 1) == ' ' = trimmed at (from, to - 1)
  | otherwise = (from, to)

{- | The help for the argument numbered [argument] of [name], whose type prints as
   [type'], or `None` when the type takes no such argument.  With [offsets] a parameter is
   given by its place in the label, else by its text. -}
export
signatureHelp : Bool -> String -> String -> Int -> Option Json
signatureHelp offsets name type' argument =
  let label = "\{name} : \{type'}"
  let before = stringLength label - stringLength type'
  let parameters = map ((a, b) => (before + a, before + b)) (parametersOf type')
  let parameter (from, to) =
    if offsets then
      jArray [JInt (units label from), JInt (units label to)]
    else
      JString (stringSlice from to label)
  if argument >= length parameters then
    None
  else
    Some
      (jObject [
        (
          "signatures",
          jArray [
            jObject [
              ("label", JString label),
              (
                "parameters",
                jArray (map (p => jObject [("label", parameter p)]) parameters),
              ),
            ],
          ],
        ),
        ("activeSignature", JInt 0),
        ("activeParameter", JInt argument),
      ])

-- The place [at] of [text] as an editor counts it, in UTF-16 code units.
units : String -> Int -> Int
units text at =
  fold
    (n c => n + (if charCode c > 0xFFFF then 2 else 1))
    0
    (stringToChars (stringSlice 0 at text))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DTypeSig true "parametersOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "parametersOf" ((PVar "type'")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "type'"))) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOr") (ELit (LChar " "))) (EApp (EApp (EVar "arrayAt") (EVar "i")) (EVar "chars"))))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (ELam ((PVar "from")) (ELam ((PVar "depth")) (ELam ((PVar "found")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "found") (EMatch (ETuple (EApp (EVar "at") (EVar "i")) (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PTuple (PLit (LChar "-")) (PLit (LChar ">"))) () (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EBinOp "::" (ETuple (EVar "from") (EVar "i")) (EVar "found"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EVar "depth")) (EVar "found")))) (arm (PTuple (PLit (LChar "=")) (PLit (LChar ">"))) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "from"))) (EVar "depth")) (EVar "found"))) (arm (PTuple (POr (PLit (LChar "(")) (PLit (LChar "[")) (PLit (LChar "{")) (PLit (LChar "<"))) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "found"))) (arm (PTuple (POr (PLit (LChar ")")) (PLit (LChar "]")) (PLit (LChar "}")) (PLit (LChar ">"))) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "found"))) (arm (PTuple (PLit (LChar "\"")) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "from")) (EVar "depth")) (EVar "found"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "depth")) (EVar "found")))))))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "trimmed") (EVar "at"))) (EApp (EVar "reverse") (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))))))
(DTypeSig false "stringEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "stringEnd" ((PVar "chars") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EMatch (EApp (EApp (EVar "arrayAt") (EVar "i")) (EVar "chars")) (arm (POr (PCon "None") (PCon "Some" (PLit (LChar "\"")))) () (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Some" (PLit (LChar "\\"))) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PCon "Some" PWild) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "trimmed" (TyFun (TyFun (TyCon "Int") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trimmed" ((PVar "at") (PTuple (PVar "from") (PVar "to"))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "from") (EVar "to")) (EBinOp "==" (EApp (EVar "at") (EVar "from")) (ELit (LChar " ")))) (EApp (EApp (EVar "trimmed") (EVar "at")) (ETuple (EBinOp "+" (EVar "from") (ELit (LInt 1))) (EVar "to"))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "from") (EVar "to")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "to") (ELit (LInt 1)))) (ELit (LChar " ")))) (EApp (EApp (EVar "trimmed") (EVar "at")) (ETuple (EVar "from") (EBinOp "-" (EVar "to") (ELit (LInt 1))))) (EIf (EVar "otherwise") (ETuple (EVar "from") (EVar "to")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "signatureHelp" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "signatureHelp" ((PVar "offsets") (PVar "name") (PVar "type'") (PVar "argument")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "type'"))) (ELit (LString "")))) (DoLet false false (PVar "before") (EBinOp "-" (EApp (EVar "stringLength") (EVar "label")) (EApp (EVar "stringLength") (EVar "type'")))) (DoLet false false (PVar "parameters") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "a") (PVar "b"))) (ETuple (EBinOp "+" (EVar "before") (EVar "a")) (EBinOp "+" (EVar "before") (EVar "b"))))) (EApp (EVar "parametersOf") (EVar "type'")))) (DoLet false true (PVar "parameter") (ELam ((PTuple (PVar "from") (PVar "to"))) (EIf (EVar "offsets") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (EApp (EApp (EVar "units") (EVar "label")) (EVar "from"))) (EApp (EVar "JInt") (EApp (EApp (EVar "units") (EVar "label")) (EVar "to"))))) (EApp (EVar "JString") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "label")))))) (DoExpr (EIf (EBinOp ">=" (EVar "argument") (EApp (EVar "length") (EVar "parameters"))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "signatures")) (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "parameters")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "parameter") (EVar "p"))))))) (EVar "parameters"))))))))) (ETuple (ELit (LString "activeSignature")) (EApp (EVar "JInt") (ELit (LInt 0)))) (ETuple (ELit (LString "activeParameter")) (EApp (EVar "JInt") (EVar "argument"))))))))))
(DTypeSig false "units" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "units" ((PVar "text") (PVar "at")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "c")) (EBinOp "+" (EVar "n") (EIf (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 65535))) (ELit (LInt 2)) (ELit (LInt 1)))))) (ELit (LInt 0))) (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "text")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "get" false "arrayAt"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DTypeSig true "parametersOf" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "parametersOf" ((PVar "type'")) (EBlock (DoLet false false (PVar "chars") (EApp (EVar "stringToChars") (EVar "type'"))) (DoLet false true (PVar "at") (ELam ((PVar "i")) (EApp (EApp (EVar "optionOr") (ELit (LChar " "))) (EApp (EApp (EVar "arrayAt") (EVar "i")) (EVar "chars"))))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (ELam ((PVar "from")) (ELam ((PVar "depth")) (ELam ((PVar "found")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "chars"))) (EVar "found") (EMatch (ETuple (EApp (EVar "at") (EVar "i")) (EApp (EVar "at") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (arm (PTuple (PLit (LChar "-")) (PLit (LChar ">"))) () (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "depth")) (EBinOp "::" (ETuple (EVar "from") (EVar "i")) (EVar "found"))) (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EVar "from")) (EVar "depth")) (EVar "found")))) (arm (PTuple (PLit (LChar "=")) (PLit (LChar ">"))) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2)))) (EIf (EBinOp "==" (EVar "depth") (ELit (LInt 0))) (EBinOp "+" (EVar "i") (ELit (LInt 2))) (EVar "from"))) (EVar "depth")) (EVar "found"))) (arm (PTuple (POr (PLit (LChar "(")) (PLit (LChar "[")) (PLit (LChar "{")) (PLit (LChar "<"))) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "+" (EVar "depth") (ELit (LInt 1)))) (EVar "found"))) (arm (PTuple (POr (PLit (LChar ")")) (PLit (LChar "]")) (PLit (LChar "}")) (PLit (LChar ">"))) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EBinOp "-" (EVar "depth") (ELit (LInt 1)))) (EVar "found"))) (arm (PTuple (PLit (LChar "\"")) PWild) () (EApp (EApp (EApp (EApp (EVar "go") (EApp (EApp (EVar "stringEnd") (EVar "chars")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EVar "from")) (EVar "depth")) (EVar "found"))) (arm PWild () (EApp (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "from")) (EVar "depth")) (EVar "found")))))))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "trimmed") (EVar "at"))) (EApp (EVar "reverse") (EApp (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (EListLit)))))))
(DTypeSig false "stringEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "stringEnd" ((PVar "chars") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EMatch (EApp (EApp (EVar "arrayAt") (EVar "i")) (EVar "chars")) (arm (POr (PCon "None") (PCon "Some" (PLit (LChar "\"")))) () (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (arm (PCon "Some" (PLit (LChar "\\"))) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 2))))) (arm (PCon "Some" PWild) () (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "trimmed" (TyFun (TyFun (TyCon "Int") (TyCon "Char")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "trimmed" ((PVar "at") (PTuple (PVar "from") (PVar "to"))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "from") (EVar "to")) (EBinOp "==" (EApp (EVar "at") (EVar "from")) (ELit (LChar " ")))) (EApp (EApp (EVar "trimmed") (EVar "at")) (ETuple (EBinOp "+" (EVar "from") (ELit (LInt 1))) (EVar "to"))) (EIf (EBinOp "&&" (EBinOp "<" (EVar "from") (EVar "to")) (EBinOp "==" (EApp (EVar "at") (EBinOp "-" (EVar "to") (ELit (LInt 1)))) (ELit (LChar " ")))) (EApp (EApp (EVar "trimmed") (EVar "at")) (ETuple (EVar "from") (EBinOp "-" (EVar "to") (ELit (LInt 1))))) (EIf (EVar "otherwise") (ETuple (EVar "from") (EVar "to")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "signatureHelp" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Json")))))))
(DFunDef false "signatureHelp" ((PVar "offsets") (PVar "name") (PVar "type'") (PVar "argument")) (EBlock (DoLet false false (PVar "label") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString " : "))) (EApp (EVar "$core.display") (EVar "type'"))) (ELit (LString "")))) (DoLet false false (PVar "before") (EBinOp "-" (EApp (EVar "stringLength") (EVar "label")) (EApp (EVar "stringLength") (EVar "type'")))) (DoLet false false (PVar "parameters") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "a") (PVar "b"))) (ETuple (EBinOp "+" (EVar "before") (EVar "a")) (EBinOp "+" (EVar "before") (EVar "b"))))) (EApp (EVar "parametersOf") (EVar "type'")))) (DoLet false true (PVar "parameter") (ELam ((PTuple (PVar "from") (PVar "to"))) (EIf (EVar "offsets") (EApp (EVar "jArray") (EListLit (EApp (EVar "JInt") (EApp (EApp (EVar "units") (EVar "label")) (EVar "from"))) (EApp (EVar "JInt") (EApp (EApp (EVar "units") (EVar "label")) (EVar "to"))))) (EApp (EVar "JString") (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EVar "to")) (EVar "label")))))) (DoExpr (EIf (EBinOp ">=" (EVar "argument") (EApp (EMethodRef "length") (EVar "parameters"))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "signatures")) (EApp (EVar "jArray") (EListLit (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "JString") (EVar "label"))) (ETuple (ELit (LString "parameters")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "label")) (EApp (EVar "parameter") (EVar "p"))))))) (EVar "parameters"))))))))) (ETuple (ELit (LString "activeSignature")) (EApp (EVar "JInt") (ELit (LInt 0)))) (ETuple (ELit (LString "activeParameter")) (EApp (EVar "JInt") (EVar "argument"))))))))))
(DTypeSig false "units" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "units" ((PVar "text") (PVar "at")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "c")) (EBinOp "+" (EVar "n") (EIf (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 65535))) (ELit (LInt 2)) (ELit (LInt 1)))))) (ELit (LInt 0))) (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "at")) (EVar "text")))))
