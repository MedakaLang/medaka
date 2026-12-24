# META
source_lines=118
stages=DESUGAR,MARK
# SOURCE
-- Shared ASCII Char -> Bool predicates for the self-hosted compiler stages.
-- compiler deliberately avoids the standard library, so the small character
-- classification helpers the lexer/parser/lsp need live here once instead of
-- being re-implemented per file.

import string.{split}

export
isSp : Char -> Bool
isSp c = c == ' '

export
isTab : Char -> Bool
isTab c = c == '\t'

export
isNL : Char -> Bool
isNL c = c == '\n'

export
isCR : Char -> Bool
isCR c = c == '\r'

export
isQuote : Char -> Bool
isQuote c = c == '"'

export
isApos : Char -> Bool
isApos c = c == '\''

export
isBackslash : Char -> Bool
isBackslash c = c == '\\'

export
isBacktick : Char -> Bool
isBacktick c = c == '`'

export
isSpace : Char -> Bool
isSpace c = isSp c || isTab c

{- | Whether `c` is an ASCII control character: below the space, or DEL.

   > isControlChar '\n'
   True
   > isControlChar '\u{7f}'
   True
   > isControlChar ' '
   False
   > isControlChar '~'
   False -}
export
isControlChar : Char -> Bool
isControlChar c = charCode c < 32 || charCode c == 127

export
isDigit : Char -> Bool
isDigit c = c >= '0' && c <= '9'

export
isLower : Char -> Bool
isLower c = c >= 'a' && c <= 'z'

export
isUpper : Char -> Bool
isUpper c = c >= 'A' && c <= 'Z'

export
isAlnum : Char -> Bool
isAlnum c = isLower c || isUpper c || isDigit c || c == '_' || isApos c

export
isHexDigit : Char -> Bool
isHexDigit c = isDigit c || c >= 'a' && c <= 'f' || c >= 'A' && c <= 'F'

-- Identifier-continuation char (a-z A-Z 0-9 _ ').
export
isIdentChar : Char -> Bool
isIdentChar c = isAlnum c

-- Whether `haystack` spells `w` as a word of its own, not inside a longer
-- identifier; `string.contains` has this signature and no boundary condition.
-- A left-to-right split skips only the occurrences that begin inside one it
-- kept; when `w` is made of identifier characters, none of those is a word of
-- its own, so the split misses none.
export
containsWord : String -> String -> Bool
-- lint-disable-next-line rule-stdlib-reimpl
containsWord w haystack = match split w haystack
  [] => False
  first :: rest => wordBefore w (endsIdent first) rest

-- Whether a copy of `w` in front of one of `pieces` is a word of its own, where
-- `leftIdent` says whether an identifier character precedes the first copy.  An
-- empty piece between two copies puts them side by side, so each one's
-- neighbour is the other's edge; an empty last piece is the end of the text.
wordBefore : String -> Bool -> List String -> Bool
wordBefore _ _ [] = False
wordBefore w leftIdent (piece :: rest) =
  let rightIdent =
    if piece /= "" then
      startsIdent piece
    else
      not (isEmpty rest) && startsIdent w
  let nextLeft = if piece /= "" then endsIdent piece else endsIdent w
  not leftIdent && not rightIdent || wordBefore w nextLeft rest

endsIdent : String -> Bool
endsIdent s =
  let n = stringLength s
  startsIdent (stringSlice (n - 1) n s)

startsIdent : String -> Bool
startsIdent s =
  let cs = stringToChars (stringSlice 0 1 s)
  arrayLength cs > 0 && isIdentChar (arrayGetUnsafe 0 cs)
# DESUGAR
(DUse false (UseGroup ("string") ((mem "split" false))))
(DTypeSig true "isSp" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSp" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar " "))))
(DTypeSig true "isTab" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isTab" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\t"))))
(DTypeSig true "isNL" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isNL" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\n"))))
(DTypeSig true "isCR" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCR" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\r"))))
(DTypeSig true "isQuote" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isQuote" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\""))))
(DTypeSig true "isApos" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isApos" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "'"))))
(DTypeSig true "isBackslash" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBackslash" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\\"))))
(DTypeSig true "isBacktick" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBacktick" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "`"))))
(DTypeSig true "isSpace" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSpace" ((PVar "c")) (EBinOp "||" (EApp (EVar "isSp") (EVar "c")) (EApp (EVar "isTab") (EVar "c"))))
(DTypeSig true "isControlChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isControlChar" ((PVar "c")) (EBinOp "||" (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))))
(DTypeSig true "isDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))))
(DTypeSig true "isLower" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLower" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "z")))))
(DTypeSig true "isUpper" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isUpper" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z")))))
(DTypeSig true "isAlnum" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlnum" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isLower") (EVar "c")) (EApp (EVar "isUpper") (EVar "c"))) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "isApos") (EVar "c"))))
(DTypeSig true "isHexDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isHexDigit" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "F"))))))
(DTypeSig true "isIdentChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isIdentChar" ((PVar "c")) (EApp (EVar "isAlnum") (EVar "c")))
(DTypeSig true "containsWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "containsWord" ((PVar "w") (PVar "haystack")) (EMatch (EApp (EApp (EVar "split") (EVar "w")) (EVar "haystack")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "first") (PVar "rest")) () (EApp (EApp (EApp (EVar "wordBefore") (EVar "w")) (EApp (EVar "endsIdent") (EVar "first"))) (EVar "rest")))))
(DTypeSig false "wordBefore" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "wordBefore" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "wordBefore" ((PVar "w") (PVar "leftIdent") (PCons (PVar "piece") (PVar "rest"))) (EBlock (DoLet false false (PVar "rightIdent") (EIf (EBinOp "/=" (EVar "piece") (ELit (LString ""))) (EApp (EVar "startsIdent") (EVar "piece")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isEmpty") (EVar "rest"))) (EApp (EVar "startsIdent") (EVar "w"))))) (DoLet false false (PVar "nextLeft") (EIf (EBinOp "/=" (EVar "piece") (ELit (LString ""))) (EApp (EVar "endsIdent") (EVar "piece")) (EApp (EVar "endsIdent") (EVar "w")))) (DoExpr (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EVar "leftIdent")) (EApp (EVar "not") (EVar "rightIdent"))) (EApp (EApp (EApp (EVar "wordBefore") (EVar "w")) (EVar "nextLeft")) (EVar "rest"))))))
(DTypeSig false "endsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EVar "startsIdent") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s"))))))
(DTypeSig false "startsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
# MARK
(DUse false (UseGroup ("string") ((mem "split" false))))
(DTypeSig true "isSp" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSp" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar " "))))
(DTypeSig true "isTab" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isTab" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\t"))))
(DTypeSig true "isNL" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isNL" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\n"))))
(DTypeSig true "isCR" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isCR" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\r"))))
(DTypeSig true "isQuote" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isQuote" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\""))))
(DTypeSig true "isApos" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isApos" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "'"))))
(DTypeSig true "isBackslash" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBackslash" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "\\"))))
(DTypeSig true "isBacktick" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isBacktick" ((PVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "`"))))
(DTypeSig true "isSpace" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSpace" ((PVar "c")) (EBinOp "||" (EApp (EVar "isSp") (EVar "c")) (EApp (EVar "isTab") (EVar "c"))))
(DTypeSig true "isControlChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isControlChar" ((PVar "c")) (EBinOp "||" (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "==" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))))
(DTypeSig true "isDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))))
(DTypeSig true "isLower" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLower" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "z")))))
(DTypeSig true "isUpper" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isUpper" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z")))))
(DTypeSig true "isAlnum" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlnum" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isLower") (EVar "c")) (EApp (EVar "isUpper") (EVar "c"))) (EApp (EVar "isDigit") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "isApos") (EVar "c"))))
(DTypeSig true "isHexDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isHexDigit" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "F"))))))
(DTypeSig true "isIdentChar" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isIdentChar" ((PVar "c")) (EApp (EVar "isAlnum") (EVar "c")))
(DTypeSig true "containsWord" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "containsWord" ((PVar "w") (PVar "haystack")) (EMatch (EApp (EApp (EVar "split") (EVar "w")) (EVar "haystack")) (arm (PList) () (EVar "False")) (arm (PCons (PVar "first") (PVar "rest")) () (EApp (EApp (EApp (EVar "wordBefore") (EVar "w")) (EApp (EVar "endsIdent") (EVar "first"))) (EVar "rest")))))
(DTypeSig false "wordBefore" (TyFun (TyCon "String") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "wordBefore" (PWild PWild (PList)) (EVar "False"))
(DFunDef false "wordBefore" ((PVar "w") (PVar "leftIdent") (PCons (PVar "piece") (PVar "rest"))) (EBlock (DoLet false false (PVar "rightIdent") (EIf (EBinOp "/=" (EVar "piece") (ELit (LString ""))) (EApp (EVar "startsIdent") (EVar "piece")) (EBinOp "&&" (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EVar "rest"))) (EApp (EVar "startsIdent") (EVar "w"))))) (DoLet false false (PVar "nextLeft") (EIf (EBinOp "/=" (EVar "piece") (ELit (LString ""))) (EApp (EVar "endsIdent") (EVar "piece")) (EApp (EVar "endsIdent") (EVar "w")))) (DoExpr (EBinOp "||" (EBinOp "&&" (EApp (EVar "not") (EVar "leftIdent")) (EApp (EVar "not") (EVar "rightIdent"))) (EApp (EApp (EApp (EVar "wordBefore") (EVar "w")) (EVar "nextLeft")) (EVar "rest"))))))
(DTypeSig false "endsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "endsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EApp (EVar "startsIdent") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "n")) (EVar "s"))))))
(DTypeSig false "startsIdent" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsIdent" ((PVar "s")) (EBlock (DoLet false false (PVar "cs") (EApp (EVar "stringToChars") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (ELit (LInt 1))) (EVar "s")))) (DoExpr (EBinOp "&&" (EBinOp ">" (EApp (EVar "arrayLength") (EVar "cs")) (ELit (LInt 0))) (EApp (EVar "isIdentChar") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "cs")))))))
