# META
source_lines=169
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

-- Written raw, the character cannot be seen in source, moves the text around
-- it, ends the line, or reads as damage to the file: a control (C0, DEL, C1),
-- the soft hyphen, the zero width space, a directional mark or control, a line
-- or paragraph separator, the word joiner and the invisible operators, the
-- byte order mark, an interlinear annotation character, the object
-- replacement and replacement characters. The printer writes a literal
-- from its value, so this decides the spelling whatever the author wrote, and
-- a manifest writes a path or a host with it. The ranges are tests in the
-- function, not a table: a top-level value of a module is initialised after
-- the globals of the modules that reach it.
export
hiddenInSource : Int -> Bool
hiddenInSource n
  | n < 127 = n < 32
  | n < 160 = True
  | otherwise =
    n == 0xAD
      || n == 0x61C
      || n == 0x180E
      || n == 0x200B
      || n >= 0x200E && n <= 0x200F
      || n >= 0x2028 && n <= 0x202E
      || n >= 0x2060 && n <= 0x206F
      || n == 0xFEFF
      || n >= 0xFFF9 && n <= 0xFFFD

-- Also hidden when it is a char literal's whole content, though it belongs
-- raw in running text: a space other than U+0020, a joiner (emoji sequences,
-- Indic and Persian text), a variation selector, a tag character, and the
-- letters that draw as a blank (the Hangul fillers, the blank Braille
-- pattern).
export
hiddenAlone : Int -> Bool
hiddenAlone n =
  hiddenInSource n
    || n == 0xA0
    || n == 0x34F
    || n >= 0x115F && n <= 0x1160
    || n == 0x1680
    || n >= 0x180B && n <= 0x180F
    || n >= 0x2000 && n <= 0x200A
    || n >= 0x200C && n <= 0x200D
    || n == 0x202F
    || n == 0x205F
    || n == 0x2800
    || n == 0x3000
    || n == 0x3164
    || n >= 0xFE00 && n <= 0xFE0F
    || n == 0xFFA0
    || n >= 0xE0000 && n <= 0xE0FFF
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
(DTypeSig true "hiddenInSource" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "hiddenInSource" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 127))) (EBinOp "<" (EVar "n") (ELit (LInt 32))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 160))) (EVar "True") (EIf (EVar "otherwise") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LInt 173))) (EBinOp "==" (EVar "n") (ELit (LInt 1564)))) (EBinOp "==" (EVar "n") (ELit (LInt 6158)))) (EBinOp "==" (EVar "n") (ELit (LInt 8203)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8206))) (EBinOp "<=" (EVar "n") (ELit (LInt 8207))))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8232))) (EBinOp "<=" (EVar "n") (ELit (LInt 8238))))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8288))) (EBinOp "<=" (EVar "n") (ELit (LInt 8303))))) (EBinOp "==" (EVar "n") (ELit (LInt 65279)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65529))) (EBinOp "<=" (EVar "n") (ELit (LInt 65533))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "hiddenAlone" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "hiddenAlone" ((PVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "hiddenInSource") (EVar "n")) (EBinOp "==" (EVar "n") (ELit (LInt 160)))) (EBinOp "==" (EVar "n") (ELit (LInt 847)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 4447))) (EBinOp "<=" (EVar "n") (ELit (LInt 4448))))) (EBinOp "==" (EVar "n") (ELit (LInt 5760)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 6155))) (EBinOp "<=" (EVar "n") (ELit (LInt 6159))))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8192))) (EBinOp "<=" (EVar "n") (ELit (LInt 8202))))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8204))) (EBinOp "<=" (EVar "n") (ELit (LInt 8205))))) (EBinOp "==" (EVar "n") (ELit (LInt 8239)))) (EBinOp "==" (EVar "n") (ELit (LInt 8287)))) (EBinOp "==" (EVar "n") (ELit (LInt 10240)))) (EBinOp "==" (EVar "n") (ELit (LInt 12288)))) (EBinOp "==" (EVar "n") (ELit (LInt 12644)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65024))) (EBinOp "<=" (EVar "n") (ELit (LInt 65039))))) (EBinOp "==" (EVar "n") (ELit (LInt 65440)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 917504))) (EBinOp "<=" (EVar "n") (ELit (LInt 921599))))))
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
(DTypeSig true "hiddenInSource" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "hiddenInSource" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 127))) (EBinOp "<" (EVar "n") (ELit (LInt 32))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 160))) (EVar "True") (EIf (EVar "otherwise") (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "n") (ELit (LInt 173))) (EBinOp "==" (EVar "n") (ELit (LInt 1564)))) (EBinOp "==" (EVar "n") (ELit (LInt 6158)))) (EBinOp "==" (EVar "n") (ELit (LInt 8203)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8206))) (EBinOp "<=" (EVar "n") (ELit (LInt 8207))))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8232))) (EBinOp "<=" (EVar "n") (ELit (LInt 8238))))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8288))) (EBinOp "<=" (EVar "n") (ELit (LInt 8303))))) (EBinOp "==" (EVar "n") (ELit (LInt 65279)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65529))) (EBinOp "<=" (EVar "n") (ELit (LInt 65533))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "hiddenAlone" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "hiddenAlone" ((PVar "n")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "hiddenInSource") (EVar "n")) (EBinOp "==" (EVar "n") (ELit (LInt 160)))) (EBinOp "==" (EVar "n") (ELit (LInt 847)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 4447))) (EBinOp "<=" (EVar "n") (ELit (LInt 4448))))) (EBinOp "==" (EVar "n") (ELit (LInt 5760)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 6155))) (EBinOp "<=" (EVar "n") (ELit (LInt 6159))))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8192))) (EBinOp "<=" (EVar "n") (ELit (LInt 8202))))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 8204))) (EBinOp "<=" (EVar "n") (ELit (LInt 8205))))) (EBinOp "==" (EVar "n") (ELit (LInt 8239)))) (EBinOp "==" (EVar "n") (ELit (LInt 8287)))) (EBinOp "==" (EVar "n") (ELit (LInt 10240)))) (EBinOp "==" (EVar "n") (ELit (LInt 12288)))) (EBinOp "==" (EVar "n") (ELit (LInt 12644)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 65024))) (EBinOp "<=" (EVar "n") (ELit (LInt 65039))))) (EBinOp "==" (EVar "n") (ELit (LInt 65440)))) (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 917504))) (EBinOp "<=" (EVar "n") (ELit (LInt 921599))))))
