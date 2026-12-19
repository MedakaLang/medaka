# META
source_lines=204
stages=DESUGAR,MARK
# SOURCE
{- | Operations on `Char`, one Unicode codepoint.

   Letter, digit and case functions here are ASCII only: a non-ASCII character
   is never a letter or a digit and has no other case, and each such function
   but `isDigit` says so in its name. `isSpace` also accepts the Unicode
   spaces. Case mapping that follows Unicode works on a whole `String`, since
   one character can map to several: see `string.toUpper`.

   ```medaka
   import char as Char

   main = println (Char.isDigit '7' && not (Char.isSpace '7'))
   ``` -}

-- # Codepoints

{- | The codepoint of `c`, from `0` to `1114111`.

   > code 'A'
   65
   > code 'é'
   233 -}
export
code : Char -> Int
code c = charCode c

{- | The character at the codepoint `n`, or `None` when `n` is not one: below
   `0`, above `1114111`, or a surrogate.

   > fromCode 65
   Some 'A'
   > fromCode (-1)
   None -}
export
fromCode : Int -> Option Char
fromCode n = charFromCode n

-- > fromCode 55296
-- None
-- > fromCode 1114112
-- None

-- # Classification

{- | Whether `c` is an ASCII decimal digit, `'0'` to `'9'`.

   > isDigit '7'
   True
   > isDigit 'x'
   False -}
export
isDigit : Char -> Bool
isDigit c = charCode c >= 48 && charCode c <= 57

{- | Whether `c` is an ASCII letter.

   > isAlphaAscii 'q'
   True
   > isAlphaAscii 'é'
   False -}
export
isAlphaAscii : Char -> Bool
isAlphaAscii c = charIsAlpha c

{- | Whether `c` is an ASCII letter or digit.

   > isAlphaNumAscii '7'
   True
   > isAlphaNumAscii '_'
   False -}
export
isAlphaNumAscii : Char -> Bool
isAlphaNumAscii c = charIsAlpha c || isDigit c

{- | Whether `c` is whitespace, as Python counts it.

   The set has 29 members: the ASCII spaces (tab through carriage return and
   the space itself), the ASCII separators 28 through 31, the next-line
   control U+0085, the no-break space, the Unicode space separators and the
   line and paragraph separators.

   > isSpace '\u{00A0}'
   True
   > isSpace 'x'
   False -}
export
isSpace : Char -> Bool
isSpace c =
  let k = charCode c
  if k < 128 then
    k >= 9 && k <= 13 || k >= 28 && k <= 32
  else
    k == 133
      || k == 160
      || k == 5760
      || k >= 8192 && k <= 8202
      || k == 8232
      || k == 8233
      || k == 8239
      || k == 8287
      || k == 12288

{- | Whether `c` is an ASCII uppercase letter.

   Non-ASCII letters such as `É` are not, though `string.toLower` maps them.

   > isUpperAscii 'Q'
   True
   > isUpperAscii 'É'
   False -}
export
isUpperAscii : Char -> Bool
isUpperAscii c = charIsUpper c

{- | Whether `c` is an ASCII lowercase letter.

   Non-ASCII letters such as `é` are not, though `string.toUpper` maps them.

   > isLowerAscii 'q'
   True
   > isLowerAscii 'é'
   False -}
export
isLowerAscii : Char -> Bool
isLowerAscii c = charIsLower c

{- | Whether `c` is ASCII punctuation: printable, not a letter, digit or space.

   > isPunctAscii '+'
   True
   > isPunctAscii 'a'
   False -}
export
isPunctAscii : Char -> Bool
isPunctAscii c = charCode c > 32 && charCode c < 127 && not (isAlphaNumAscii c)

-- # Case

{- | `c` in uppercase when it is an ASCII letter, and `c` itself otherwise.

   > toUpperAscii 'q'
   'Q'
   > toUpperAscii 'é'
   'é' -}
export
toUpperAscii : Char -> Char
toUpperAscii c = charToUpper c

{- | `c` in lowercase when it is an ASCII letter, and `c` itself otherwise.

   > toLowerAscii 'Q'
   'q'
   > toLowerAscii 'É'
   'É' -}
export
toLowerAscii : Char -> Char
toLowerAscii c = charToLower c

-- # Digits

{- | The value of a hexadecimal digit: `'0'` to `'9'` give `0` to `9`, and
   `'a'` to `'f'` or `'A'` to `'F'` give `10` to `15`. `None` for any other
   character.

   A caller reading decimal digits checks `isDigit` first.

   > toDigit '7'
   Some 7
   > toDigit 'f'
   Some 15 -}
export
toDigit : Char -> Option Int
toDigit c =
  let k = charCode c
  if k >= 48 && k <= 57 then
    Some (k - 48)
  else if k >= 97 && k <= 102 then
    Some (k - 87)
  else if k >= 65 && k <= 70 then
    Some (k - 55)
  else
    None

-- > toDigit 'F'
-- Some 15
-- > toDigit 'g'
-- None

{- | The lowercase hexadecimal digit for a value from `0` to `15`, or `None`
   outside that range. The inverse of `toDigit`.

   > fromDigit 7
   Some '7'
   > fromDigit 12
   Some 'c' -}
export
fromDigit : Int -> Option Char
fromDigit n
  | n >= 0 && n <= 9 = charFromCode (n + 48)
  | n >= 10 && n <= 15 = charFromCode (n + 87)
  | otherwise = None

-- > fromDigit 16
-- None
# DESUGAR
(DTypeSig true "code" (TyFun (TyCon "Char") (TyCon "Int")))
(DFunDef false "code" ((PVar "c")) (EApp (EVar "charCode") (EVar "c")))
(DTypeSig true "fromCode" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "fromCode" ((PVar "n")) (EApp (EVar "charFromCode") (EVar "n")))
(DTypeSig true "isDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 57)))))
(DTypeSig true "isAlphaAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlphaAscii" ((PVar "c")) (EApp (EVar "charIsAlpha") (EVar "c")))
(DTypeSig true "isAlphaNumAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlphaNumAscii" ((PVar "c")) (EBinOp "||" (EApp (EVar "charIsAlpha") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))))
(DTypeSig true "isSpace" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSpace" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "<" (EVar "k") (ELit (LInt 128))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 9))) (EBinOp "<=" (EVar "k") (ELit (LInt 13)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 28))) (EBinOp "<=" (EVar "k") (ELit (LInt 32))))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 133))) (EBinOp "==" (EVar "k") (ELit (LInt 160)))) (EBinOp "==" (EVar "k") (ELit (LInt 5760)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 8192))) (EBinOp "<=" (EVar "k") (ELit (LInt 8202))))) (EBinOp "==" (EVar "k") (ELit (LInt 8232)))) (EBinOp "==" (EVar "k") (ELit (LInt 8233)))) (EBinOp "==" (EVar "k") (ELit (LInt 8239)))) (EBinOp "==" (EVar "k") (ELit (LInt 8287)))) (EBinOp "==" (EVar "k") (ELit (LInt 12288))))))))
(DTypeSig true "isUpperAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isUpperAscii" ((PVar "c")) (EApp (EVar "charIsUpper") (EVar "c")))
(DTypeSig true "isLowerAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLowerAscii" ((PVar "c")) (EApp (EVar "charIsLower") (EVar "c")))
(DTypeSig true "isPunctAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isPunctAscii" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))) (EApp (EVar "not") (EApp (EVar "isAlphaNumAscii") (EVar "c")))))
(DTypeSig true "toUpperAscii" (TyFun (TyCon "Char") (TyCon "Char")))
(DFunDef false "toUpperAscii" ((PVar "c")) (EApp (EVar "charToUpper") (EVar "c")))
(DTypeSig true "toLowerAscii" (TyFun (TyCon "Char") (TyCon "Char")))
(DFunDef false "toLowerAscii" ((PVar "c")) (EApp (EVar "charToLower") (EVar "c")))
(DTypeSig true "toDigit" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "toDigit" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 48))) (EBinOp "<=" (EVar "k") (ELit (LInt 57)))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 97))) (EBinOp "<=" (EVar "k") (ELit (LInt 102)))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 65))) (EBinOp "<=" (EVar "k") (ELit (LInt 70)))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (ELit (LInt 55)))) (EVar "None")))))))
(DTypeSig true "fromDigit" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "fromDigit" ((PVar "n")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (ELit (LInt 9)))) (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 10))) (EBinOp "<=" (EVar "n") (ELit (LInt 15)))) (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 87)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
# MARK
(DTypeSig true "code" (TyFun (TyCon "Char") (TyCon "Int")))
(DFunDef false "code" ((PVar "c")) (EApp (EVar "charCode") (EVar "c")))
(DTypeSig true "fromCode" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "fromCode" ((PVar "n")) (EApp (EVar "charFromCode") (EVar "n")))
(DTypeSig true "isDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))) (EBinOp "<=" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 57)))))
(DTypeSig true "isAlphaAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlphaAscii" ((PVar "c")) (EApp (EVar "charIsAlpha") (EVar "c")))
(DTypeSig true "isAlphaNumAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAlphaNumAscii" ((PVar "c")) (EBinOp "||" (EApp (EVar "charIsAlpha") (EVar "c")) (EApp (EVar "isDigit") (EVar "c"))))
(DTypeSig true "isSpace" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isSpace" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "<" (EVar "k") (ELit (LInt 128))) (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 9))) (EBinOp "<=" (EVar "k") (ELit (LInt 13)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 28))) (EBinOp "<=" (EVar "k") (ELit (LInt 32))))) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "k") (ELit (LInt 133))) (EBinOp "==" (EVar "k") (ELit (LInt 160)))) (EBinOp "==" (EVar "k") (ELit (LInt 5760)))) (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 8192))) (EBinOp "<=" (EVar "k") (ELit (LInt 8202))))) (EBinOp "==" (EVar "k") (ELit (LInt 8232)))) (EBinOp "==" (EVar "k") (ELit (LInt 8233)))) (EBinOp "==" (EVar "k") (ELit (LInt 8239)))) (EBinOp "==" (EVar "k") (ELit (LInt 8287)))) (EBinOp "==" (EVar "k") (ELit (LInt 12288))))))))
(DTypeSig true "isUpperAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isUpperAscii" ((PVar "c")) (EApp (EVar "charIsUpper") (EVar "c")))
(DTypeSig true "isLowerAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isLowerAscii" ((PVar "c")) (EApp (EVar "charIsLower") (EVar "c")))
(DTypeSig true "isPunctAscii" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isPunctAscii" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 32))) (EBinOp "<" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 127)))) (EApp (EVar "not") (EApp (EVar "isAlphaNumAscii") (EVar "c")))))
(DTypeSig true "toUpperAscii" (TyFun (TyCon "Char") (TyCon "Char")))
(DFunDef false "toUpperAscii" ((PVar "c")) (EApp (EVar "charToUpper") (EVar "c")))
(DTypeSig true "toLowerAscii" (TyFun (TyCon "Char") (TyCon "Char")))
(DFunDef false "toLowerAscii" ((PVar "c")) (EApp (EVar "charToLower") (EVar "c")))
(DTypeSig true "toDigit" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "toDigit" ((PVar "c")) (EBlock (DoLet false false (PVar "k") (EApp (EVar "charCode") (EVar "c"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 48))) (EBinOp "<=" (EVar "k") (ELit (LInt 57)))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 97))) (EBinOp "<=" (EVar "k") (ELit (LInt 102)))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "k") (ELit (LInt 65))) (EBinOp "<=" (EVar "k") (ELit (LInt 70)))) (EApp (EVar "Some") (EBinOp "-" (EVar "k") (ELit (LInt 55)))) (EVar "None")))))))
(DTypeSig true "fromDigit" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Char"))))
(DFunDef false "fromDigit" ((PVar "n")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 0))) (EBinOp "<=" (EVar "n") (ELit (LInt 9)))) (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (ELit (LInt 10))) (EBinOp "<=" (EVar "n") (ELit (LInt 15)))) (EApp (EVar "charFromCode") (EBinOp "+" (EVar "n") (ELit (LInt 87)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
