# META
source_lines=120
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/printer_literals.mdk — a literal as source text, with its escapes.

import bytes as B
import frontend.ast.{Lit(..)}
import hex as Hex
import support.char.{hiddenAlone, hiddenInSource}
import support.util.{u64HalvesHex, i64HalvesLiteral, escOneHex2}
import tools.printer_doc.{Doc, text}

-- A char literal's body. A character that reads as nothing between two
-- quotes, or as an ordinary space, is written as its escape.
export
escapeCharLit : String -> String
escapeCharLit c = match shortCharEscape c
  Some escaped => escaped
  None =>
    let cs = stringToChars c
    if arrayLength cs == 1 && hiddenAlone (charCode (arrayGetUnsafe 0 cs)) then
      unicodeEscape (charCode (arrayGetUnsafe 0 cs))
    else
      c

-- The escapes a char literal and a byte literal share.
shortCharEscape : String -> Option String
shortCharEscape c
  | c == "'" = Some "\\'"
  | c == "\\" = Some "\\\\"
  | c == "\n" = Some "\\n"
  | c == "\t" = Some "\\t"
  | c == "\r" = Some "\\r"
  | c == "\0" = Some "\\0"
  | otherwise = None

-- A byte literal body: the char-literal escapes, then printable ASCII as itself,
-- everything else as `\xNN` in uppercase hex.
export
escapeByteLit : Int -> String
escapeByteLit n = match charFromCode n
  Some c =>
    let s = charToStr c
    match shortCharEscape s
      Some escaped => escaped
      None => if n >= 32 && n < 127 then s else byteHexEscape n
  None => byteHexEscape n

byteHexEscape : Int -> String
byteHexEscape n = "\\x" ++ Hex.encodeUpper (B.fromArrayAssumeByteDomain [|n|])

-- `\u{...}` with an even number of hex digits.
unicodeEscape : Int -> String
unicodeEscape n = "\\u{\{codeHex n}}"

codeHex : Int -> String
codeHex n =
  if n < 256 then escOneHex2 n else codeHex (n / 256) ++ escOneHex2 (n % 256)

-- The body of a string literal: a quote, a backslash, \n, \t, \r and NUL by their short
-- escapes, and every other character `hiddenInSource` names as `\u{XX}`.  A string made
-- only of characters that are hidden alone has no running text to carry them, so it is
-- written as a char literal of each would be.
export
escStringLit : String -> String
escStringLit s =
  let cs = stringToChars s
  let hidden = if allHiddenAlone cs 0 then hiddenAlone else hiddenInSource
  "\"" ++ stringConcat (escSChars hidden cs) ++ "\""

-- Every character of [cs] from [i] on is hidden alone, and there is one.
allHiddenAlone : Array Char -> Int -> Bool
allHiddenAlone cs i
  | i >= arrayLength cs = i > 0
  | otherwise =
    hiddenAlone (charCode (arrayGetUnsafe i cs)) && allHiddenAlone cs (i + 1)

export
escSChars : (Int -> Bool) -> Array Char -> List String
escSChars hidden cs = go 0
  where
    go i
      | i >= arrayLength cs = []
      | otherwise = escSOne hidden (arrayGetUnsafe i cs) :: go (i + 1)

-- `escOne` in compiler/support/util.mdk writes messages, and leaves hidden characters
-- above the C0 controls; this one writes source.
escSOne : (Int -> Bool) -> Char -> String
escSOne hidden c
  | c == '\\' = "\\\\"
  | c == '"' = "\\\""
  | c == '\n' = "\\n"
  | c == '\t' = "\\t"
  | c == '\r' = "\\r"
  | c == '\0' = "\\0"
  | hidden (charCode c) = unicodeEscape (charCode c)
  | otherwise = charToStr c

export
printLit : Lit -> Doc
printLit (LInt n) = text (intToString n)
-- `floatToString` renders a whole-valued float as `N.` (no fractional digit),
-- which is not a parseable literal; append `0` so `1.0` round-trips.
printLit (LFloat f) =
  let s = floatToString f
  let n = stringLength s
  text (if n > 0 && stringSlice (n - 1) n s == "." then s ++ "0" else s)
printLit (LString s) = text (escStringLit s)
printLit (LChar c) = text ("'" ++ escapeCharLit c ++ "'")
printLit (LByte n) = text ("b'" ++ escapeByteLit n ++ "'")
printLit (LBool b) = text (if b then "True" else "False")
printLit LUnit = text "()"
printLit (LU64 hi lo) = text ("0x" ++ u64HalvesHex hi lo)
printLit (LI64 hi lo) = text (i64HalvesLiteral hi lo)

export
isNegLit : Lit -> Bool
isNegLit (LInt n) = n < 0
isNegLit (LFloat f) =
  let s = floatToString f
  stringLength s > 0 && stringSlice 0 1 s == "-"
isNegLit (LI64 hi _) = hi >= 2147483648
isNegLit _ = False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("support" "char") ((mem "hiddenAlone" false) (mem "hiddenInSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "u64HalvesHex" false) (mem "i64HalvesLiteral" false) (mem "escOneHex2" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" false) (mem "text" false))))
(DTypeSig true "escapeCharLit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escapeCharLit" ((PVar "c")) (EMatch (EApp (EVar "shortCharEscape") (EVar "c")) (arm (PCon "Some" (PVar "escaped")) () (EVar "escaped")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 1))) (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EVar "c")))))))
(DTypeSig false "shortCharEscape" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "shortCharEscape" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "'"))) (EApp (EVar "Some") (ELit (LString "\\'"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\\"))) (EApp (EVar "Some") (ELit (LString "\\\\"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\n"))) (EApp (EVar "Some") (ELit (LString "\\n"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\t"))) (EApp (EVar "Some") (ELit (LString "\\t"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\r"))) (EApp (EVar "Some") (ELit (LString "\\r"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\0"))) (EApp (EVar "Some") (ELit (LString "\\0"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig true "escapeByteLit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "escapeByteLit" ((PVar "n")) (EMatch (EApp (EVar "charFromCode") (EVar "n")) (arm (PCon "Some" (PVar "c")) () (EBlock (DoLet false false (PVar "s") (EApp (EVar "charToStr") (EVar "c"))) (DoExpr (EMatch (EApp (EVar "shortCharEscape") (EVar "s")) (arm (PCon "Some" (PVar "escaped")) () (EVar "escaped")) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 32))) (EBinOp "<" (EVar "n") (ELit (LInt 127)))) (EVar "s") (EApp (EVar "byteHexEscape") (EVar "n")))))))) (arm (PCon "None") () (EApp (EVar "byteHexEscape") (EVar "n")))))
(DTypeSig false "byteHexEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "byteHexEscape" ((PVar "n")) (EBinOp "++" (ELit (LString "\\x")) (EApp (EVar "Hex.encodeUpper") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (EVar "n"))))))
(DTypeSig false "unicodeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "unicodeEscape" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "\\u{")) (EApp (EVar "$core.display") (EApp (EVar "codeHex") (EVar "n")))) (ELit (LString "}"))))
(DTypeSig false "codeHex" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeHex" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 256))) (EApp (EVar "escOneHex2") (EVar "n")) (EBinOp "++" (EApp (EVar "codeHex") (EBinOp "/" (EVar "n") (ELit (LInt 256)))) (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256)))))))
(DTypeSig true "escStringLit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escStringLit" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "hidden") (EIf (EApp (EApp (EVar "allHiddenAlone") (EVar "cs")) (ELit (LInt 0))) (EVar "hiddenAlone") (EVar "hiddenInSource"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escSChars") (EVar "hidden")) (EVar "cs")))) (ELit (LString "\""))))))
(DTypeSig false "allHiddenAlone" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allHiddenAlone" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EVar "allHiddenAlone") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "escSChars" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escSChars" ((PVar "hidden") (PVar "cs")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "escSOne") (EVar "hidden")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "escSOne" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Char") (TyCon "String"))))
(DFunDef false "escSOne" ((PVar "hidden") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\t"))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (ELit (LString "\\r")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\0"))) (ELit (LString "\\0")) (EIf (EApp (EVar "hidden") (EApp (EVar "charCode") (EVar "c"))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig true "printLit" (TyFun (TyCon "Lit") (TyCon "Doc")))
(DFunDef false "printLit" ((PCon "LInt" (PVar "n"))) (EApp (EVar "text") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "printLit" ((PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "floatToString") (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EVar "text") (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString ".")))) (EBinOp "++" (EVar "s") (ELit (LString "0"))) (EVar "s"))))))
(DFunDef false "printLit" ((PCon "LString" (PVar "s"))) (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "s"))))
(DFunDef false "printLit" ((PCon "LChar" (PVar "c"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "escapeCharLit") (EVar "c"))) (ELit (LString "'")))))
(DFunDef false "printLit" ((PCon "LByte" (PVar "n"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "b'")) (EApp (EVar "escapeByteLit") (EVar "n"))) (ELit (LString "'")))))
(DFunDef false "printLit" ((PCon "LBool" (PVar "b"))) (EApp (EVar "text") (EIf (EVar "b") (ELit (LString "True")) (ELit (LString "False")))))
(DFunDef false "printLit" ((PCon "LUnit")) (EApp (EVar "text") (ELit (LString "()"))))
(DFunDef false "printLit" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "text") (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo")))))
(DFunDef false "printLit" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "text") (EApp (EApp (EVar "i64HalvesLiteral") (EVar "hi")) (EVar "lo"))))
(DTypeSig true "isNegLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "isNegLit" ((PCon "LInt" (PVar "n"))) (EBinOp "<" (EVar "n") (ELit (LInt 0))))
(DFunDef false "isNegLit" ((PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "floatToString") (EVar "f"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "-")))))))
(DFunDef false "isNegLit" ((PCon "LI64" (PVar "hi") PWild)) (EBinOp ">=" (EVar "hi") (ELit (LInt 2147483648))))
(DFunDef false "isNegLit" (PWild) (EVar "False"))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("frontend" "ast") ((mem "Lit" true))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("support" "char") ((mem "hiddenAlone" false) (mem "hiddenInSource" false))))
(DUse false (UseGroup ("support" "util") ((mem "u64HalvesHex" false) (mem "i64HalvesLiteral" false) (mem "escOneHex2" false))))
(DUse false (UseGroup ("tools" "printer_doc") ((mem "Doc" false) (mem "text" false))))
(DTypeSig true "escapeCharLit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escapeCharLit" ((PVar "c")) (EMatch (EApp (EVar "shortCharEscape") (EVar "c")) (arm (PCon "Some" (PVar "escaped")) () (EVar "escaped")) (arm (PCon "None") () (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "==" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 1))) (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs"))))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))) (EVar "c")))))))
(DTypeSig false "shortCharEscape" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "shortCharEscape" ((PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LString "'"))) (EApp (EVar "Some") (ELit (LString "\\'"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\\"))) (EApp (EVar "Some") (ELit (LString "\\\\"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\n"))) (EApp (EVar "Some") (ELit (LString "\\n"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\t"))) (EApp (EVar "Some") (ELit (LString "\\t"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\r"))) (EApp (EVar "Some") (ELit (LString "\\r"))) (EIf (EBinOp "==" (EVar "c") (ELit (LString "\0"))) (EApp (EVar "Some") (ELit (LString "\\0"))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))))))
(DTypeSig true "escapeByteLit" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "escapeByteLit" ((PVar "n")) (EMatch (EApp (EVar "charFromCode") (EVar "n")) (arm (PCon "Some" (PVar "c")) () (EBlock (DoLet false false (PVar "s") (EApp (EVar "charToStr") (EVar "c"))) (DoExpr (EMatch (EApp (EVar "shortCharEscape") (EVar "s")) (arm (PCon "Some" (PVar "escaped")) () (EVar "escaped")) (arm (PCon "None") () (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 32))) (EBinOp "<" (EVar "n") (ELit (LInt 127)))) (EVar "s") (EApp (EVar "byteHexEscape") (EVar "n")))))))) (arm (PCon "None") () (EApp (EVar "byteHexEscape") (EVar "n")))))
(DTypeSig false "byteHexEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "byteHexEscape" ((PVar "n")) (EBinOp "++" (ELit (LString "\\x")) (EApp (EVar "Hex.encodeUpper") (EApp (EVar "B.fromArrayAssumeByteDomain") (EArrayLit (EVar "n"))))))
(DTypeSig false "unicodeEscape" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "unicodeEscape" ((PVar "n")) (EBinOp "++" (EBinOp "++" (ELit (LString "\\u{")) (EApp (EVar "$core.display") (EApp (EVar "codeHex") (EVar "n")))) (ELit (LString "}"))))
(DTypeSig false "codeHex" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "codeHex" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 256))) (EApp (EVar "escOneHex2") (EVar "n")) (EBinOp "++" (EApp (EVar "codeHex") (EBinOp "/" (EVar "n") (ELit (LInt 256)))) (EApp (EVar "escOneHex2") (EBinOp "%" (EVar "n") (ELit (LInt 256)))))))
(DTypeSig true "escStringLit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "escStringLit" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EVar "s"))) (DoLet false false (PVar "hidden") (EIf (EApp (EApp (EVar "allHiddenAlone") (EVar "cs")) (ELit (LInt 0))) (EVar "hiddenAlone") (EVar "hiddenInSource"))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "\"")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "escSChars") (EVar "hidden")) (EVar "cs")))) (ELit (LString "\""))))))
(DTypeSig false "allHiddenAlone" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "allHiddenAlone" ((PVar "cs") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EBinOp ">" (EVar "i") (ELit (LInt 0))) (EIf (EVar "otherwise") (EBinOp "&&" (EApp (EVar "hiddenAlone") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs")))) (EApp (EApp (EVar "allHiddenAlone") (EVar "cs")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "escSChars" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "escSChars" ((PVar "hidden") (PVar "cs")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "arrayLength") (EVar "cs"))) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EApp (EApp (EVar "escSOne") (EVar "hidden")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "cs"))) (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "escSOne" (TyFun (TyFun (TyCon "Int") (TyCon "Bool")) (TyFun (TyCon "Char") (TyCon "String"))))
(DFunDef false "escSOne" ((PVar "hidden") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\\"))) (ELit (LString "\\\\")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (ELit (LString "\\\"")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\n"))) (ELit (LString "\\n")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\t"))) (ELit (LString "\\t")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\r"))) (ELit (LString "\\r")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "\0"))) (ELit (LString "\\0")) (EIf (EApp (EVar "hidden") (EApp (EVar "charCode") (EVar "c"))) (EApp (EVar "unicodeEscape") (EApp (EVar "charCode") (EVar "c"))) (EIf (EVar "otherwise") (EApp (EVar "charToStr") (EVar "c")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))))))
(DTypeSig true "printLit" (TyFun (TyCon "Lit") (TyCon "Doc")))
(DFunDef false "printLit" ((PCon "LInt" (PVar "n"))) (EApp (EVar "text") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "printLit" ((PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "floatToString") (EVar "f"))) (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EVar "text") (EIf (EBinOp "&&" (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s")) (ELit (LString ".")))) (EBinOp "++" (EVar "s") (ELit (LString "0"))) (EVar "s"))))))
(DFunDef false "printLit" ((PCon "LString" (PVar "s"))) (EApp (EVar "text") (EApp (EVar "escStringLit") (EVar "s"))))
(DFunDef false "printLit" ((PCon "LChar" (PVar "c"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "escapeCharLit") (EVar "c"))) (ELit (LString "'")))))
(DFunDef false "printLit" ((PCon "LByte" (PVar "n"))) (EApp (EVar "text") (EBinOp "++" (EBinOp "++" (ELit (LString "b'")) (EApp (EVar "escapeByteLit") (EVar "n"))) (ELit (LString "'")))))
(DFunDef false "printLit" ((PCon "LBool" (PVar "b"))) (EApp (EVar "text") (EIf (EVar "b") (ELit (LString "True")) (ELit (LString "False")))))
(DFunDef false "printLit" ((PCon "LUnit")) (EApp (EVar "text") (ELit (LString "()"))))
(DFunDef false "printLit" ((PCon "LU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "text") (EBinOp "++" (ELit (LString "0x")) (EApp (EApp (EVar "u64HalvesHex") (EVar "hi")) (EVar "lo")))))
(DFunDef false "printLit" ((PCon "LI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "text") (EApp (EApp (EVar "i64HalvesLiteral") (EVar "hi")) (EVar "lo"))))
(DTypeSig true "isNegLit" (TyFun (TyCon "Lit") (TyCon "Bool")))
(DFunDef false "isNegLit" ((PCon "LInt" (PVar "n"))) (EBinOp "<" (EVar "n") (ELit (LInt 0))))
(DFunDef false "isNegLit" ((PCon "LFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "floatToString") (EVar "f"))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EBinOp "==" (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")) (ELit (LString "-")))))))
(DFunDef false "isNegLit" ((PCon "LI64" (PVar "hi") PWild)) (EBinOp ">=" (EVar "hi") (ELit (LInt 2147483648))))
(DFunDef false "isNegLit" (PWild) (EVar "False"))
