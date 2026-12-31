# META
source_lines=204
stages=DESUGAR,MARK
# SOURCE
import frontend.parse_diagnostic.{ParseDiagnosticKind(..)}
import frontend.lex_token.{Token(..)}
import frontend.lex_literal.{LexError(..), charAt, copyCharRange, identEnd}
import support.char.{isDigit, isLower, isUpper, isAlnum, isHexDigit}
import float.{isFinite}
import string.{replaceAll}

data Radix = Hex | Octal | Binary

radixOf : Char -> Option Radix
radixOf 'x' = Some Hex
radixOf 'o' = Some Octal
radixOf 'b' = Some Binary
radixOf _ = None

radixBase : Radix -> Int
radixBase Hex = 16
radixBase Octal = 8
radixBase Binary = 2

isRadixDigit : Radix -> Char -> Bool
isRadixDigit Hex c = isHexDigit c
isRadixDigit Octal c = c >= '0' && c <= '7'
isRadixDigit Binary c = c == '0' || c == '1'

digitVal : Char -> Int
digitVal c
  | isDigit c = charCode c - 48
  | c >= 'a' && c <= 'f' = charCode c - 87
  | otherwise = charCode c - 55

-- | The number literal whose first digit is at `pos`, and the position after it.
export
readNumber : Array Char -> Int -> Result LexError (Token, Int)
readNumber src pos = match radixAt src pos
  Some radix if isRadixDigit radix (charAt src (pos + 2)) =>
    readRadix src pos radix
  Some radix if charAt src (pos + 2) == '_' =>
    Err (malformedRadix src pos radix)
  _ => readDecimal src pos

radixAt : Array Char -> Int -> Option Radix
radixAt src pos
  | charAt src pos == '0' = radixOf (charAt src (pos + 1))
  | otherwise = None

readRadix : Array Char -> Int -> Radix -> Result LexError (Token, Int)
readRadix src pos radix =
  let end = radixEnd src (pos + 2) radix
  if isAlnum (charAt src end) then
    Err (gluedNumber src pos end)
  else
    readInteger src pos (pos + 2) end (radixBase radix)

readDecimal : Array Char -> Int -> Result LexError (Token, Int)
readDecimal src pos =
  let whole = digitsEnd src pos
  let end = expEnd src (if isFractionAt src whole then
    digitsEnd src (whole + 1)
  else
    whole)
  if isAlnum (charAt src end) then
    Err (gluedNumber src pos end)
  else if end > whole then
    readFloat src pos end
  else if charAt src whole == '.' && expEnd src (whole + 1) > whole + 1 then
    Err (missingFraction src pos whole)
  else if charAt src whole == '.' && not (continuesAccess src whole) then
    Err (trailingDot src pos whole)
  else
    readInteger src pos pos whole 10

-- ── Where a run of digits ends ──────────────────────────────────────────────

digitsEnd : Array Char -> Int -> Int
digitsEnd src p0 = go p0
  where
    go p =
      let c = charAt src p
      if isDigit c || c == '_' then go (p + 1) else p

radixEnd : Array Char -> Int -> Radix -> Int
radixEnd src p0 radix = go p0
  where
    go p =
      let c = charAt src p
      if isRadixDigit radix c || c == '_' then go (p + 1) else p

isFractionAt : Array Char -> Int -> Bool
isFractionAt src p = charAt src p == '.' && isDigit (charAt src (p + 1))

-- The position after the exponent (`e3`, `E-12`) at `p`, or `p` when there is none:
-- an `e` that no digit follows belongs to the name after it.
expEnd : Array Char -> Int -> Int
expEnd src p =
  let marker = charAt src p
  if marker == 'e' || marker == 'E' then
    let sign = charAt src (p + 1)
    let digits = if sign == '+' || sign == '-' then p + 2 else p + 1
    if isDigit (charAt src digits) then digitsEnd src digits else p
  else
    p

-- ── Values ──────────────────────────────────────────────────────────────────

-- The literal at `pos` whose digits are [digits, end) in `base`.
readInteger : Array Char ->
  Int ->
  Int ->
  Int ->
  Int ->
  Result LexError (Token, Int)
readInteger src pos digits end base = match halves src digits end base
  Some (hi, lo) => Ok (integerTok hi lo (copyCharRange src pos end), end)
  None => Err (LexError IntegerOverflow pos end)

-- The value of [start, end) as two 32-bit halves, or `None` past 2^64 - 1.  An `Int`
-- has 63 bits and its arithmetic traps; no step here goes past 2^37.
halves : Array Char -> Int -> Int -> Int -> Option (Int, Int)
halves src start end base = go start 0 0
  where
    go p hi lo
      | p >= end = Some (hi, lo)
      | charAt src p == '_' = go (p + 1) hi lo
      | otherwise =
        let low = lo * base + digitVal (charAt src p)
        let high = hi * base + low / 4294967296
        if high > 4294967295 then None else go (p + 1) high (low % 4294967296)

-- An `Int` spans [-2^62, 2^62 - 1], and the `-` of a negative literal is a token of
-- its own.  So 2^62 is admitted, as `intMinBound`, for `-4611686018427387904` to be
-- writable; the parser refuses it where no `-` precedes (`isIntMinLit`).
integerTok : Int -> Int -> String -> Token
integerTok hi lo text
  | hi < 1073741824 = TInt (hi * 4294967296 + lo) text
  | hi == 1073741824 && lo == 0 = TInt intMinBound text
  | otherwise = TWideInt hi lo text

-- A magnitude past the range of a double parses to `inf`, which no engine can spell.
readFloat : Array Char -> Int -> Int -> Result LexError (Token, Int)
readFloat src pos end =
  let text = replaceAll "_" "" (copyCharRange src pos end)
  let value = optionOr 0.0 (stringToFloat text)
  if isFinite value then
    Ok (TFloat value, end)
  else
    Err (LexError FloatOverflow pos end)

-- ── Spellings refused, each with the one to write ───────────────────────────

-- `1a` would otherwise be the two arguments `1` and `a`.
gluedNumber : Array Char -> Int -> Int -> LexError
gluedNumber src pos end =
  let nameEnd = identEnd src end
  let number = copyCharRange src pos end
  LexError (GluedNumber number (copyCharRange src end nameEnd)) pos nameEnd

-- `0x_FF`: a separator stands between digits.
malformedRadix : Array Char -> Int -> Radix -> LexError
malformedRadix src pos radix =
  let end = radixEnd src (pos + 2) radix
  let bad = copyCharRange src pos end
  let prefix = copyCharRange src pos (pos + 2)
  let digits = copyCharRange src (skipSeparators src (pos + 2)) end
  LexError (MalformedRadix bad prefix digits) pos end

skipSeparators : Array Char -> Int -> Int
skipSeparators src p
  | charAt src p == '_' = skipSeparators src (p + 1)
  | otherwise = p

-- `5.e3`: no field is named `e3`, so the dot can only want its digit.
missingFraction : Array Char -> Int -> Int -> LexError
missingFraction src pos dot =
  let end = expEnd src (dot + 1)
  let whole = copyCharRange src pos (dot + 1)
  let good = "\{whole}0\{copyCharRange src (dot + 1) end}"
  LexError (MalformedFloat (copyCharRange src pos end) good False) pos end

-- `5.` with nothing after the dot that could go on from it.
trailingDot : Array Char -> Int -> Int -> LexError
trailingDot src pos dot =
  let bad = copyCharRange src pos (dot + 1)
  LexError (MalformedFloat bad (bad ++ "0") False) pos (dot + 1)

-- Does the dot at `dot` begin a field access, an index or a longer dot operator?
continuesAccess : Array Char -> Int -> Bool
continuesAccess src dot =
  let c = charAt src (dot + 1)
  isLower c
    || isUpper c
    || c == '_'
    || c == '['
    || c == '.'
    || c == '{'
    || c == '*'

-- | The error for `.5`, whose dot is at `pos`.
export
missingWhole : Array Char -> Int -> LexError
missingWhole src pos =
  let end = expEnd src (digitsEnd src (pos + 1))
  let bad = copyCharRange src pos end
  LexError (MalformedFloat bad ("0" ++ bad) True) pos end
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "LexError" true) (mem "charAt" false) (mem "copyCharRange" false) (mem "identEnd" false))))
(DUse false (UseGroup ("support" "char") ((mem "isDigit" false) (mem "isLower" false) (mem "isUpper" false) (mem "isAlnum" false) (mem "isHexDigit" false))))
(DUse false (UseGroup ("float") ((mem "isFinite" false))))
(DUse false (UseGroup ("string") ((mem "replaceAll" false))))
(DData Private "Radix" () ((variant "Hex" (ConPos)) (variant "Octal" (ConPos)) (variant "Binary" (ConPos))) ())
(DTypeSig false "radixOf" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Radix"))))
(DFunDef false "radixOf" ((PLit (LChar "x"))) (EApp (EVar "Some") (EVar "Hex")))
(DFunDef false "radixOf" ((PLit (LChar "o"))) (EApp (EVar "Some") (EVar "Octal")))
(DFunDef false "radixOf" ((PLit (LChar "b"))) (EApp (EVar "Some") (EVar "Binary")))
(DFunDef false "radixOf" (PWild) (EVar "None"))
(DTypeSig false "radixBase" (TyFun (TyCon "Radix") (TyCon "Int")))
(DFunDef false "radixBase" ((PCon "Hex")) (ELit (LInt 16)))
(DFunDef false "radixBase" ((PCon "Octal")) (ELit (LInt 8)))
(DFunDef false "radixBase" ((PCon "Binary")) (ELit (LInt 2)))
(DTypeSig false "isRadixDigit" (TyFun (TyCon "Radix") (TyFun (TyCon "Char") (TyCon "Bool"))))
(DFunDef false "isRadixDigit" ((PCon "Hex") (PVar "c")) (EApp (EVar "isHexDigit") (EVar "c")))
(DFunDef false "isRadixDigit" ((PCon "Octal") (PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "7")))))
(DFunDef false "isRadixDigit" ((PCon "Binary") (PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "0"))) (EBinOp "==" (EVar "c") (ELit (LChar "1")))))
(DTypeSig false "digitVal" (TyFun (TyCon "Char") (TyCon "Int")))
(DFunDef false "digitVal" ((PVar "c")) (EIf (EApp (EVar "isDigit") (EVar "c")) (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f")))) (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 87))) (EIf (EVar "otherwise") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 55))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "readNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int"))))))
(DFunDef false "readNumber" ((PVar "src") (PVar "pos")) (EMatch (EApp (EApp (EVar "radixAt") (EVar "src")) (EVar "pos")) (arm (PCon "Some" (PVar "radix")) ((GBool (EApp (EApp (EVar "isRadixDigit") (EVar "radix")) (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))))) (EApp (EApp (EApp (EVar "readRadix") (EVar "src")) (EVar "pos")) (EVar "radix"))) (arm (PCon "Some" (PVar "radix")) ((GBool (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (ELit (LChar "_"))))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "malformedRadix") (EVar "src")) (EVar "pos")) (EVar "radix")))) (arm PWild () (EApp (EApp (EVar "readDecimal") (EVar "src")) (EVar "pos")))))
(DTypeSig false "radixAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Radix")))))
(DFunDef false "radixAt" ((PVar "src") (PVar "pos")) (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")) (ELit (LChar "0"))) (EApp (EVar "radixOf") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "readRadix" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Radix") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int")))))))
(DFunDef false "readRadix" ((PVar "src") (PVar "pos") (PVar "radix")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "radixEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "radix"))) (DoExpr (EIf (EApp (EVar "isAlnum") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "end"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "gluedNumber") (EVar "src")) (EVar "pos")) (EVar "end"))) (EApp (EApp (EApp (EApp (EApp (EVar "readInteger") (EVar "src")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "end")) (EApp (EVar "radixBase") (EVar "radix")))))))
(DTypeSig false "readDecimal" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int"))))))
(DFunDef false "readDecimal" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EVar "digitsEnd") (EVar "src")) (EVar "pos"))) (DoLet false false (PVar "end") (EApp (EApp (EVar "expEnd") (EVar "src")) (EIf (EApp (EApp (EVar "isFractionAt") (EVar "src")) (EVar "whole")) (EApp (EApp (EVar "digitsEnd") (EVar "src")) (EBinOp "+" (EVar "whole") (ELit (LInt 1)))) (EVar "whole")))) (DoExpr (EIf (EApp (EVar "isAlnum") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "end"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "gluedNumber") (EVar "src")) (EVar "pos")) (EVar "end"))) (EIf (EBinOp ">" (EVar "end") (EVar "whole")) (EApp (EApp (EApp (EVar "readFloat") (EVar "src")) (EVar "pos")) (EVar "end")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "whole")) (ELit (LChar "."))) (EBinOp ">" (EApp (EApp (EVar "expEnd") (EVar "src")) (EBinOp "+" (EVar "whole") (ELit (LInt 1)))) (EBinOp "+" (EVar "whole") (ELit (LInt 1))))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingFraction") (EVar "src")) (EVar "pos")) (EVar "whole"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "whole")) (ELit (LChar "."))) (EApp (EVar "not") (EApp (EApp (EVar "continuesAccess") (EVar "src")) (EVar "whole")))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "trailingDot") (EVar "src")) (EVar "pos")) (EVar "whole"))) (EApp (EApp (EApp (EApp (EApp (EVar "readInteger") (EVar "src")) (EVar "pos")) (EVar "pos")) (EVar "whole")) (ELit (LInt 10))))))))))
(DTypeSig false "digitsEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "digitsEnd" ((PVar "src") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "p"))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "radixEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Radix") (TyCon "Int")))))
(DFunDef false "radixEnd" ((PVar "src") (PVar "p0") (PVar "radix")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "isRadixDigit") (EVar "radix")) (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "p"))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "isFractionAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isFractionAt" ((PVar "src") (PVar "p")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "."))) (EApp (EVar "isDigit") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))))))
(DTypeSig false "expEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "expEnd" ((PVar "src") (PVar "p")) (EBlock (DoLet false false (PVar "marker") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "marker") (ELit (LChar "e"))) (EBinOp "==" (EVar "marker") (ELit (LChar "E")))) (EBlock (DoLet false false (PVar "sign") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (DoLet false false (PVar "digits") (EIf (EBinOp "||" (EBinOp "==" (EVar "sign") (ELit (LChar "+"))) (EBinOp "==" (EVar "sign") (ELit (LChar "-")))) (EBinOp "+" (EVar "p") (ELit (LInt 2))) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EVar "isDigit") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "digits"))) (EApp (EApp (EVar "digitsEnd") (EVar "src")) (EVar "digits")) (EVar "p")))) (EVar "p")))))
(DTypeSig false "readInteger" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int")))))))))
(DFunDef false "readInteger" ((PVar "src") (PVar "pos") (PVar "digits") (PVar "end") (PVar "base")) (EMatch (EApp (EApp (EApp (EApp (EVar "halves") (EVar "src")) (EVar "digits")) (EVar "end")) (EVar "base")) (arm (PCon "Some" (PTuple (PVar "hi") (PVar "lo"))) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "integerTok") (EVar "hi")) (EVar "lo")) (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (EVar "end")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LexError") (EVar "IntegerOverflow")) (EVar "pos")) (EVar "end"))))))
(DTypeSig false "halves" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "halves" ((PVar "src") (PVar "start") (PVar "end") (PVar "base")) (ELetGroup ((lgb "go" (clause ((PVar "p") (PVar "hi") (PVar "lo")) (EIf (EBinOp ">=" (EVar "p") (EVar "end")) (EApp (EVar "Some") (ETuple (EVar "hi") (EVar "lo"))) (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "_"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hi")) (EVar "lo")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "low") (EBinOp "+" (EBinOp "*" (EVar "lo") (EVar "base")) (EApp (EVar "digitVal") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))))) (DoLet false false (PVar "high") (EBinOp "+" (EBinOp "*" (EVar "hi") (EVar "base")) (EBinOp "/" (EVar "low") (ELit (LInt 4294967296))))) (DoExpr (EIf (EBinOp ">" (EVar "high") (ELit (LInt 4294967295))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "high")) (EBinOp "%" (EVar "low") (ELit (LInt 4294967296))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "integerTok" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Token")))))
(DFunDef false "integerTok" ((PVar "hi") (PVar "lo") (PVar "text")) (EIf (EBinOp "<" (EVar "hi") (ELit (LInt 1073741824))) (EApp (EApp (EVar "TInt") (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 4294967296))) (EVar "lo"))) (EVar "text")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "hi") (ELit (LInt 1073741824))) (EBinOp "==" (EVar "lo") (ELit (LInt 0)))) (EApp (EApp (EVar "TInt") (EVar "intMinBound")) (EVar "text")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "TWideInt") (EVar "hi")) (EVar "lo")) (EVar "text")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "readFloat" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int")))))))
(DFunDef false "readFloat" ((PVar "src") (PVar "pos") (PVar "end")) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "_"))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end")))) (DoLet false false (PVar "value") (EApp (EApp (EVar "optionOr") (ELit (LFloat 0.0))) (EApp (EVar "stringToFloat") (EVar "text")))) (DoExpr (EIf (EApp (EVar "isFinite") (EVar "value")) (EApp (EVar "Ok") (ETuple (EApp (EVar "TFloat") (EVar "value")) (EVar "end"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LexError") (EVar "FloatOverflow")) (EVar "pos")) (EVar "end")))))))
(DTypeSig false "gluedNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "LexError")))))
(DFunDef false "gluedNumber" ((PVar "src") (PVar "pos") (PVar "end")) (EBlock (DoLet false false (PVar "nameEnd") (EApp (EApp (EVar "identEnd") (EVar "src")) (EVar "end"))) (DoLet false false (PVar "number") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "GluedNumber") (EVar "number")) (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "end")) (EVar "nameEnd")))) (EVar "pos")) (EVar "nameEnd")))))
(DTypeSig false "malformedRadix" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Radix") (TyCon "LexError")))))
(DFunDef false "malformedRadix" ((PVar "src") (PVar "pos") (PVar "radix")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "radixEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "radix"))) (DoLet false false (PVar "bad") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (DoLet false false (PVar "prefix") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (DoLet false false (PVar "digits") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EApp (EApp (EVar "skipSeparators") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (EVar "end"))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EApp (EVar "MalformedRadix") (EVar "bad")) (EVar "prefix")) (EVar "digits"))) (EVar "pos")) (EVar "end")))))
(DTypeSig false "skipSeparators" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipSeparators" ((PVar "src") (PVar "p")) (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "_"))) (EApp (EApp (EVar "skipSeparators") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "p") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "missingFraction" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "LexError")))))
(DFunDef false "missingFraction" ((PVar "src") (PVar "pos") (PVar "dot")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "expEnd") (EVar "src")) (EBinOp "+" (EVar "dot") (ELit (LInt 1))))) (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EBinOp "+" (EVar "dot") (ELit (LInt 1))))) (DoLet false false (PVar "good") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "0"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EBinOp "+" (EVar "dot") (ELit (LInt 1)))) (EVar "end")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EApp (EVar "MalformedFloat") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (EVar "good")) (EVar "False"))) (EVar "pos")) (EVar "end")))))
(DTypeSig false "trailingDot" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "LexError")))))
(DFunDef false "trailingDot" ((PVar "src") (PVar "pos") (PVar "dot")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EBinOp "+" (EVar "dot") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EApp (EVar "MalformedFloat") (EVar "bad")) (EBinOp "++" (EVar "bad") (ELit (LString "0")))) (EVar "False"))) (EVar "pos")) (EBinOp "+" (EVar "dot") (ELit (LInt 1)))))))
(DTypeSig false "continuesAccess" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "continuesAccess" ((PVar "src") (PVar "dot")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "dot") (ELit (LInt 1))))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isLower") (EVar "c")) (EApp (EVar "isUpper") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EBinOp "==" (EVar "c") (ELit (LChar "*")))))))
(DTypeSig true "missingWhole" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "LexError"))))
(DFunDef false "missingWhole" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "expEnd") (EVar "src")) (EApp (EApp (EVar "digitsEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))) (DoLet false false (PVar "bad") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EApp (EVar "MalformedFloat") (EVar "bad")) (EBinOp "++" (ELit (LString "0")) (EVar "bad"))) (EVar "True"))) (EVar "pos")) (EVar "end")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("frontend" "parse_diagnostic") ((mem "ParseDiagnosticKind" true))))
(DUse false (UseGroup ("frontend" "lex_token") ((mem "Token" true))))
(DUse false (UseGroup ("frontend" "lex_literal") ((mem "LexError" true) (mem "charAt" false) (mem "copyCharRange" false) (mem "identEnd" false))))
(DUse false (UseGroup ("support" "char") ((mem "isDigit" false) (mem "isLower" false) (mem "isUpper" false) (mem "isAlnum" false) (mem "isHexDigit" false))))
(DUse false (UseGroup ("float") ((mem "isFinite" false))))
(DUse false (UseGroup ("string") ((mem "replaceAll" false))))
(DData Private "Radix" () ((variant "Hex" (ConPos)) (variant "Octal" (ConPos)) (variant "Binary" (ConPos))) ())
(DTypeSig false "radixOf" (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Radix"))))
(DFunDef false "radixOf" ((PLit (LChar "x"))) (EApp (EVar "Some") (EVar "Hex")))
(DFunDef false "radixOf" ((PLit (LChar "o"))) (EApp (EVar "Some") (EVar "Octal")))
(DFunDef false "radixOf" ((PLit (LChar "b"))) (EApp (EVar "Some") (EVar "Binary")))
(DFunDef false "radixOf" (PWild) (EVar "None"))
(DTypeSig false "radixBase" (TyFun (TyCon "Radix") (TyCon "Int")))
(DFunDef false "radixBase" ((PCon "Hex")) (ELit (LInt 16)))
(DFunDef false "radixBase" ((PCon "Octal")) (ELit (LInt 8)))
(DFunDef false "radixBase" ((PCon "Binary")) (ELit (LInt 2)))
(DTypeSig false "isRadixDigit" (TyFun (TyCon "Radix") (TyFun (TyCon "Char") (TyCon "Bool"))))
(DFunDef false "isRadixDigit" ((PCon "Hex") (PVar "c")) (EApp (EVar "isHexDigit") (EVar "c")))
(DFunDef false "isRadixDigit" ((PCon "Octal") (PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "7")))))
(DFunDef false "isRadixDigit" ((PCon "Binary") (PVar "c")) (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "0"))) (EBinOp "==" (EVar "c") (ELit (LChar "1")))))
(DTypeSig false "digitVal" (TyFun (TyCon "Char") (TyCon "Int")))
(DFunDef false "digitVal" ((PVar "c")) (EIf (EApp (EVar "isDigit") (EVar "c")) (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "f")))) (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 87))) (EIf (EVar "otherwise") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 55))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "readNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int"))))))
(DFunDef false "readNumber" ((PVar "src") (PVar "pos")) (EMatch (EApp (EApp (EVar "radixAt") (EVar "src")) (EVar "pos")) (arm (PCon "Some" (PVar "radix")) ((GBool (EApp (EApp (EVar "isRadixDigit") (EVar "radix")) (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))))) (EApp (EApp (EApp (EVar "readRadix") (EVar "src")) (EVar "pos")) (EVar "radix"))) (arm (PCon "Some" (PVar "radix")) ((GBool (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (ELit (LChar "_"))))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "malformedRadix") (EVar "src")) (EVar "pos")) (EVar "radix")))) (arm PWild () (EApp (EApp (EVar "readDecimal") (EVar "src")) (EVar "pos")))))
(DTypeSig false "radixAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Radix")))))
(DFunDef false "radixAt" ((PVar "src") (PVar "pos")) (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "pos")) (ELit (LChar "0"))) (EApp (EVar "radixOf") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1))))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "readRadix" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Radix") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int")))))))
(DFunDef false "readRadix" ((PVar "src") (PVar "pos") (PVar "radix")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "radixEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "radix"))) (DoExpr (EIf (EApp (EVar "isAlnum") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "end"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "gluedNumber") (EVar "src")) (EVar "pos")) (EVar "end"))) (EApp (EApp (EApp (EApp (EApp (EVar "readInteger") (EVar "src")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "end")) (EApp (EVar "radixBase") (EVar "radix")))))))
(DTypeSig false "readDecimal" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int"))))))
(DFunDef false "readDecimal" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "whole") (EApp (EApp (EVar "digitsEnd") (EVar "src")) (EVar "pos"))) (DoLet false false (PVar "end") (EApp (EApp (EVar "expEnd") (EVar "src")) (EIf (EApp (EApp (EVar "isFractionAt") (EVar "src")) (EVar "whole")) (EApp (EApp (EVar "digitsEnd") (EVar "src")) (EBinOp "+" (EVar "whole") (ELit (LInt 1)))) (EVar "whole")))) (DoExpr (EIf (EApp (EVar "isAlnum") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "end"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "gluedNumber") (EVar "src")) (EVar "pos")) (EVar "end"))) (EIf (EBinOp ">" (EVar "end") (EVar "whole")) (EApp (EApp (EApp (EVar "readFloat") (EVar "src")) (EVar "pos")) (EVar "end")) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "whole")) (ELit (LChar "."))) (EBinOp ">" (EApp (EApp (EVar "expEnd") (EVar "src")) (EBinOp "+" (EVar "whole") (ELit (LInt 1)))) (EBinOp "+" (EVar "whole") (ELit (LInt 1))))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "missingFraction") (EVar "src")) (EVar "pos")) (EVar "whole"))) (EIf (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "whole")) (ELit (LChar "."))) (EApp (EVar "not") (EApp (EApp (EVar "continuesAccess") (EVar "src")) (EVar "whole")))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "trailingDot") (EVar "src")) (EVar "pos")) (EVar "whole"))) (EApp (EApp (EApp (EApp (EApp (EVar "readInteger") (EVar "src")) (EVar "pos")) (EVar "pos")) (EVar "whole")) (ELit (LInt 10))))))))))
(DTypeSig false "digitsEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "digitsEnd" ((PVar "src") (PVar "p0")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))) (DoExpr (EIf (EBinOp "||" (EApp (EVar "isDigit") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "p"))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "radixEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Radix") (TyCon "Int")))))
(DFunDef false "radixEnd" ((PVar "src") (PVar "p0") (PVar "radix")) (ELetGroup ((lgb "go" (clause ((PVar "p")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))) (DoExpr (EIf (EBinOp "||" (EApp (EApp (EVar "isRadixDigit") (EVar "radix")) (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "p"))))))) (EApp (EVar "go") (EVar "p0"))))
(DTypeSig false "isFractionAt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "isFractionAt" ((PVar "src") (PVar "p")) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "."))) (EApp (EVar "isDigit") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))))))
(DTypeSig false "expEnd" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "expEnd" ((PVar "src") (PVar "p")) (EBlock (DoLet false false (PVar "marker") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))) (DoExpr (EIf (EBinOp "||" (EBinOp "==" (EVar "marker") (ELit (LChar "e"))) (EBinOp "==" (EVar "marker") (ELit (LChar "E")))) (EBlock (DoLet false false (PVar "sign") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (DoLet false false (PVar "digits") (EIf (EBinOp "||" (EBinOp "==" (EVar "sign") (ELit (LChar "+"))) (EBinOp "==" (EVar "sign") (ELit (LChar "-")))) (EBinOp "+" (EVar "p") (ELit (LInt 2))) (EBinOp "+" (EVar "p") (ELit (LInt 1))))) (DoExpr (EIf (EApp (EVar "isDigit") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "digits"))) (EApp (EApp (EVar "digitsEnd") (EVar "src")) (EVar "digits")) (EVar "p")))) (EVar "p")))))
(DTypeSig false "readInteger" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int")))))))))
(DFunDef false "readInteger" ((PVar "src") (PVar "pos") (PVar "digits") (PVar "end") (PVar "base")) (EMatch (EApp (EApp (EApp (EApp (EVar "halves") (EVar "src")) (EVar "digits")) (EVar "end")) (EVar "base")) (arm (PCon "Some" (PTuple (PVar "hi") (PVar "lo"))) () (EApp (EVar "Ok") (ETuple (EApp (EApp (EApp (EVar "integerTok") (EVar "hi")) (EVar "lo")) (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (EVar "end")))) (arm (PCon "None") () (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LexError") (EVar "IntegerOverflow")) (EVar "pos")) (EVar "end"))))))
(DTypeSig false "halves" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))))
(DFunDef false "halves" ((PVar "src") (PVar "start") (PVar "end") (PVar "base")) (ELetGroup ((lgb "go" (clause ((PVar "p") (PVar "hi") (PVar "lo")) (EIf (EBinOp ">=" (EVar "p") (EVar "end")) (EApp (EVar "Some") (ETuple (EVar "hi") (EVar "lo"))) (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "_"))) (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "hi")) (EVar "lo")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "low") (EBinOp "+" (EBinOp "*" (EVar "lo") (EVar "base")) (EApp (EVar "digitVal") (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p"))))) (DoLet false false (PVar "high") (EBinOp "+" (EBinOp "*" (EVar "hi") (EVar "base")) (EBinOp "/" (EVar "low") (ELit (LInt 4294967296))))) (DoExpr (EIf (EBinOp ">" (EVar "high") (ELit (LInt 4294967295))) (EVar "None") (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EVar "high")) (EBinOp "%" (EVar "low") (ELit (LInt 4294967296))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EApp (EVar "go") (EVar "start")) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "integerTok" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "Token")))))
(DFunDef false "integerTok" ((PVar "hi") (PVar "lo") (PVar "text")) (EIf (EBinOp "<" (EVar "hi") (ELit (LInt 1073741824))) (EApp (EApp (EVar "TInt") (EBinOp "+" (EBinOp "*" (EVar "hi") (ELit (LInt 4294967296))) (EVar "lo"))) (EVar "text")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "hi") (ELit (LInt 1073741824))) (EBinOp "==" (EVar "lo") (ELit (LInt 0)))) (EApp (EApp (EVar "TInt") (EVar "intMinBound")) (EVar "text")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "TWideInt") (EVar "hi")) (EVar "lo")) (EVar "text")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "readFloat" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyApp (TyCon "Result") (TyCon "LexError")) (TyTuple (TyCon "Token") (TyCon "Int")))))))
(DFunDef false "readFloat" ((PVar "src") (PVar "pos") (PVar "end")) (EBlock (DoLet false false (PVar "text") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "_"))) (ELit (LString ""))) (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end")))) (DoLet false false (PVar "value") (EApp (EApp (EVar "optionOr") (ELit (LFloat 0.0))) (EApp (EVar "stringToFloat") (EVar "text")))) (DoExpr (EIf (EApp (EVar "isFinite") (EVar "value")) (EApp (EVar "Ok") (ETuple (EApp (EVar "TFloat") (EVar "value")) (EVar "end"))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "LexError") (EVar "FloatOverflow")) (EVar "pos")) (EVar "end")))))))
(DTypeSig false "gluedNumber" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "LexError")))))
(DFunDef false "gluedNumber" ((PVar "src") (PVar "pos") (PVar "end")) (EBlock (DoLet false false (PVar "nameEnd") (EApp (EApp (EVar "identEnd") (EVar "src")) (EVar "end"))) (DoLet false false (PVar "number") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EVar "GluedNumber") (EVar "number")) (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "end")) (EVar "nameEnd")))) (EVar "pos")) (EVar "nameEnd")))))
(DTypeSig false "malformedRadix" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Radix") (TyCon "LexError")))))
(DFunDef false "malformedRadix" ((PVar "src") (PVar "pos") (PVar "radix")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EApp (EVar "radixEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2)))) (EVar "radix"))) (DoLet false false (PVar "bad") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (DoLet false false (PVar "prefix") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (DoLet false false (PVar "digits") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EApp (EApp (EVar "skipSeparators") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 2))))) (EVar "end"))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EApp (EVar "MalformedRadix") (EVar "bad")) (EVar "prefix")) (EVar "digits"))) (EVar "pos")) (EVar "end")))))
(DTypeSig false "skipSeparators" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "skipSeparators" ((PVar "src") (PVar "p")) (EIf (EBinOp "==" (EApp (EApp (EVar "charAt") (EVar "src")) (EVar "p")) (ELit (LChar "_"))) (EApp (EApp (EVar "skipSeparators") (EVar "src")) (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EIf (EVar "otherwise") (EVar "p") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "missingFraction" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "LexError")))))
(DFunDef false "missingFraction" ((PVar "src") (PVar "pos") (PVar "dot")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "expEnd") (EVar "src")) (EBinOp "+" (EVar "dot") (ELit (LInt 1))))) (DoLet false false (PVar "whole") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EBinOp "+" (EVar "dot") (ELit (LInt 1))))) (DoLet false false (PVar "good") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "0"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EBinOp "+" (EVar "dot") (ELit (LInt 1)))) (EVar "end")))) (ELit (LString "")))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EApp (EVar "MalformedFloat") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (EVar "good")) (EVar "False"))) (EVar "pos")) (EVar "end")))))
(DTypeSig false "trailingDot" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "LexError")))))
(DFunDef false "trailingDot" ((PVar "src") (PVar "pos") (PVar "dot")) (EBlock (DoLet false false (PVar "bad") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EBinOp "+" (EVar "dot") (ELit (LInt 1))))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EApp (EVar "MalformedFloat") (EVar "bad")) (EBinOp "++" (EVar "bad") (ELit (LString "0")))) (EVar "False"))) (EVar "pos")) (EBinOp "+" (EVar "dot") (ELit (LInt 1)))))))
(DTypeSig false "continuesAccess" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "continuesAccess" ((PVar "src") (PVar "dot")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EVar "charAt") (EVar "src")) (EBinOp "+" (EVar "dot") (ELit (LInt 1))))) (DoExpr (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EApp (EVar "isLower") (EVar "c")) (EApp (EVar "isUpper") (EVar "c"))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))) (EBinOp "==" (EVar "c") (ELit (LChar "[")))) (EBinOp "==" (EVar "c") (ELit (LChar ".")))) (EBinOp "==" (EVar "c") (ELit (LChar "{")))) (EBinOp "==" (EVar "c") (ELit (LChar "*")))))))
(DTypeSig true "missingWhole" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyCon "LexError"))))
(DFunDef false "missingWhole" ((PVar "src") (PVar "pos")) (EBlock (DoLet false false (PVar "end") (EApp (EApp (EVar "expEnd") (EVar "src")) (EApp (EApp (EVar "digitsEnd") (EVar "src")) (EBinOp "+" (EVar "pos") (ELit (LInt 1)))))) (DoLet false false (PVar "bad") (EApp (EApp (EApp (EVar "copyCharRange") (EVar "src")) (EVar "pos")) (EVar "end"))) (DoExpr (EApp (EApp (EApp (EVar "LexError") (EApp (EApp (EApp (EVar "MalformedFloat") (EVar "bad")) (EBinOp "++" (ELit (LString "0")) (EVar "bad"))) (EVar "True"))) (EVar "pos")) (EVar "end")))))
