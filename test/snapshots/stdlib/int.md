# META
source_lines=344
stages=DESUGAR,MARK
# SOURCE
{- | Operations on `Int`: its text forms, exact division, and integer powers.

   An `Int` is a signed 63-bit integer. Arithmetic, comparison, `abs`, `min`,
   `max` and the bit operations (`bitAnd`, `shiftLeft` and the rest) are in
   scope without an import, and `minBound` and `maxBound` give its range.
   This module holds what is specific to `Int` beyond those.

   ```medaka
   import int as Int

   main = match Int.parse "42"
     Some n => println (Int.toStringRadix 2 n)
     None => println "not a number"
   ``` -}

-- # Text

{- | `n` written in decimal.

   > toString 42
   "42"
   > toString (-7)
   "-7" -}
export
toString : Int -> String
toString n = intToString n

{- | The integer written in decimal in `s`, with an optional leading `-` or
   `+`.

   `None` when `s` is empty, contains any other character, or names a value
   outside the `Int` range.

   > parse "42"
   Some 42
   > parse "12x"
   None -}
export
parse : String -> Option Int
parse s = stringToInt s

-- > parse "-7"
-- Some (-7)
-- > parse "4611686018427387903"
-- Some 4611686018427387903
-- > parse "4611686018427387904"
-- None
-- > parse "-4611686018427387904"
-- Some (-4611686018427387904)
-- > parse "-4611686018427387905"
-- None
-- > parse "99999999999999999999"
-- None

{- | `n` written in `radix`, the radix first.

   The digits are 0 to 9 then the lowercase letters a to z, with a leading `-`
   for a negative `n` and no prefix. `None` when `radix` is outside 2 to 36. The
   most negative `Int` renders correctly.

   > toStringRadix 16 255
   Some "ff"
   > toStringRadix 2 (-5)
   Some "-101" -}
export
toStringRadix : Int -> Int -> Option String
toStringRadix radix n =
  if radix < 2 || radix > 36 then
    None
  else
    let body = radixDigitsFrom radix (if n > 0 then 0 - n else n) ""
    Some (if n < 0 then "-" ++ body else body)

-- > toStringRadix 36 35
-- Some "z"
-- > toStringRadix 10 0
-- Some "0"
-- > toStringRadix 37 5
-- None

-- Renders the non-positive `m` by peeling the least significant digit with
-- truncating division. Working below zero is what lets the most negative `Int`
-- through, since negating it overflows.
radixDigitsFrom : Int -> Int -> String -> String
radixDigitsFrom radix m acc =
  let d = 0 - m % radix
  let acc2 = stringSlice d (d + 1) "0123456789abcdefghijklmnopqrstuvwxyz" ++ acc
  let q = m / radix
  if q == 0 then acc2 else radixDigitsFrom radix q acc2

{- | The integer written in `s` in `radix`, the radix first.

   Letters are read in either case, and one leading `-` is allowed. Leading
   zeros are fine. `None` for a radix outside 2 to 36, an empty string, a lone
   `-`, a `+`, a prefix such as `0x`, an underscore, whitespace, a digit
   outside the radix, or a value outside the `Int` range; the text of the
   smallest and the largest `Int` is accepted.

   > parseRadix 16 "FF"
   Some 255
   > parseRadix 2 "12"
   None -}
export
parseRadix : Int -> String -> Option Int
parseRadix radix s =
  let n = stringByteLength s
  if radix < 2 || radix > 36 || n == 0 then
    None
  else
    let negative = stringCodepointAtByte s 0 / 8 == 45
    let start = if negative then 1 else 0
    if start >= n then
      None
    else do
      acc <- radixAccumulate radix s start n
      if negative then
        Some acc
      else if acc == intMinBound then
        None
      else
        Some (0 - acc)

-- > parseRadix 16 "ff"
-- Some 255
-- > parseRadix 10 "-0"
-- Some 0
-- > parseRadix 10 "007"
-- Some 7
-- > parseRadix 10 "+1"
-- None
-- > parseRadix 16 "0x1f"
-- None
-- > parseRadix 16 "g"
-- None
-- > parseRadix 10 "4611686018427387903"
-- Some 4611686018427387903
-- > parseRadix 10 "4611686018427387904"
-- None
-- > parseRadix 10 "-4611686018427387904"
-- Some (-4611686018427387904)
-- > parseRadix 10 "-4611686018427387905"
-- None

-- Accumulates the digits as a negative number, so the text of the smallest
-- `Int` fits. `acc * radix - d >= intMinBound` holds exactly when
-- `acc >= (intMinBound + d) / radix`, and testing that first means no
-- intermediate overflows.
radixAccumulate : Int -> String -> Int -> Int -> Option Int
radixAccumulate radix s start n = go start 0
  where
    go i acc
      | i >= n = Some acc
      | otherwise = match digitValueIn radix (stringCodepointAtByte s i / 8)
        Some d =>
          if acc < (intMinBound + d) / radix then
            None
          else
            go (i + 1) (acc * radix - d)
        None => None

-- The value of the ASCII code as a digit in `base` (at most 36), or `None` when
-- the code is not a digit of that base.
digitValueIn : Int -> Int -> Option Int
digitValueIn base c
  | c >= 48 && c <= 57 && c - 48 < base = Some (c - 48)
  | c >= 97 && c <= 122 && c - 87 < base = Some (c - 87)
  | c >= 65 && c <= 90 && c - 55 < base = Some (c - 55)
  | otherwise = None

{- | `n` written in decimal, with a comma before each group of three digits.

   The groups count from the last digit, and a leading minus sign stays in
   front. An `n` of magnitude below `1000` is written unchanged. The grouping
   works on the written digits, so the most negative `Int` groups correctly.

   > groupThousands 1234567
   "1,234,567"
   > groupThousands (-1234)
   "-1,234" -}
export
groupThousands : Int -> String
groupThousands n = groupSigned (intToString n)

-- > groupThousands 0
-- "0"
-- > groupThousands 999
-- "999"
-- > groupThousands 1000
-- "1,000"
-- > groupThousands (-1000)
-- "-1,000"
-- > groupThousands intMaxBound
-- "4,611,686,018,427,387,903"
-- > groupThousands intMinBound
-- "-4,611,686,018,427,387,904"

-- Splits off a leading minus sign, which the grouping leaves in front.
groupSigned : String -> String
groupSigned s
  | stringStartsWith "-" s =
    "-" ++ groupDigits (stringSlice 1 (stringLength s) s)
  | otherwise = groupDigits s

-- Inserts a comma before each group of three digits, counting from the right.
groupDigits : String -> String
groupDigits s =
  let n = stringLength s
  if n <= 3 then
    s
  else
    "\{groupDigits (stringSlice 0 (n - 3) s)},\{stringSlice (n - 3) n s}"

-- # Conversion

{- | `n` as a float.

   An `n` of magnitude above `9007199254740992` may not have an exact float,
   and gives the nearest one.

   > toFloat 3
   3.0 -}
export
toFloat : Int -> Float
toFloat n = intToFloat n

-- # Division

{- | Division rounding the quotient towards negative infinity.

   The `/` operator rounds towards zero, so the two differ on negative
   operands. This is the form that calendar and index arithmetic want.

   > floorDiv 7 3
   2
   > floorDiv (0 - 7) 3
   -3 -}
export
floorDiv : Int -> Int -> Int
floorDiv a b =
  let q = a / b
  let r = a - q * b
  if r /= 0 && r < 0 /= (b < 0) then q - 1 else q

-- > floorDiv 7 (0 - 3)
-- -3
-- > floorDiv (0 - 7) (0 - 3)
-- 2
-- > floorDiv 0 5
-- 0

{- | The remainder that goes with `floorDiv`, taking the sign of the
   divisor.

   `floorDiv a b * b + floorMod a b` is always `a`. The `%` operator takes
   the sign of the dividend instead.

   > floorMod 7 3
   1
   > floorMod (0 - 7) 3
   2 -}
export
floorMod : Int -> Int -> Int
floorMod a b =
  let r = a % b
  if r /= 0 && r < 0 /= (b < 0) then r + b else r

-- > floorMod 7 (0 - 3)
-- -2
-- > floorMod (0 - 7) (0 - 3)
-- -1
-- > floorMod 0 5
-- 0

{- | The greatest common divisor, never negative.

   `gcd 0 0` is `0`.

   > gcd 12 18
   6 -}
export
gcd : Int -> Int -> Int
gcd a b = 0 - gcdGo (negMagnitude a) (negMagnitude b)

-- > gcd 17 5
-- 1
-- > gcd intMinBound 6
-- 2

-- Euclid on non-positive values: `intMinBound` has no positive `Int`, so the
-- magnitudes are negated rather than made positive, and only a result of 2^62
-- (the gcd of `intMinBound` with itself or with 0) cannot be returned.
gcdGo : Int -> Int -> Int
gcdGo a 0 = a
gcdGo a b = gcdGo b (a % b)

negMagnitude : Int -> Int
negMagnitude n = if n > 0 then 0 - n else n

{- | The least common multiple, never negative.

   `0` when either argument is `0`.

   > lcm 4 6
   12 -}
export
lcm : Int -> Int -> Int
lcm 0 _ = 0
lcm _ 0 = 0
lcm a b = absInt (a / gcd a b * b)

-- > lcm 3 5
-- 15

-- # Powers

{- | `b` raised to the integer power `n`.

   `1` when `n <= 0`. The prelude's `pow` is the float form.

   > pow 2 10
   1024 -}
export
pow : Int -> Int -> Int
pow _ 0 = 1
pow b n = if n < 0 then 1 else powGo b n 1

-- > pow 3 0
-- 1
-- > pow 5 3
-- 125

-- The base is squared only while bits of `n` remain, so the last square, which
-- the result never uses, is not computed (it can pass `Int` when the result
-- does not).
powGo : Int -> Int -> Int -> Int
powGo _ 0 acc = acc
powGo b n acc =
  let acc2 = if n % 2 == 1 then acc * b else acc
  if n / 2 == 0 then acc2 else powGo (b * b) (n / 2) acc2

-- Absolute value on Int (local helper: core's `abs` is a Num method but a
-- monomorphic helper keeps the fast integer path here self-contained).
absInt : Int -> Int
absInt n = if n < 0 then 0 - n else n
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DTypeSig true "toString" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "toString" ((PVar "n")) (EApp (EVar "intToString") (EVar "n")))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EVar "stringToInt") (EVar "s")))
(DTypeSig true "toStringRadix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "toStringRadix" ((PVar "radix") (PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "radix") (ELit (LInt 2))) (EBinOp ">" (EVar "radix") (ELit (LInt 36)))) (EVar "None") (EBlock (DoLet false false (PVar "body") (EApp (EApp (EApp (EVar "radixDigitsFrom") (EVar "radix")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n"))) (ELit (LString "")))) (DoExpr (EApp (EVar "Some") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EVar "body")) (EVar "body")))))))
(DTypeSig false "radixDigitsFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "radixDigitsFrom" ((PVar "radix") (PVar "m") (PVar "acc")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (ELit (LInt 0)) (EBinOp "%" (EVar "m") (EVar "radix")))) (DoLet false false (PVar "acc2") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdefghijklmnopqrstuvwxyz"))) (EVar "acc"))) (DoLet false false (PVar "q") (EBinOp "/" (EVar "m") (EVar "radix"))) (DoExpr (EIf (EBinOp "==" (EVar "q") (ELit (LInt 0))) (EVar "acc2") (EApp (EApp (EApp (EVar "radixDigitsFrom") (EVar "radix")) (EVar "q")) (EVar "acc2"))))))
(DTypeSig true "parseRadix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseRadix" ((PVar "radix") (PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "s"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "radix") (ELit (LInt 2))) (EBinOp ">" (EVar "radix") (ELit (LInt 36)))) (EBinOp "==" (EVar "n") (ELit (LInt 0)))) (EVar "None") (EBlock (DoLet false false (PVar "negative") (EBinOp "==" (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (ELit (LInt 0))) (ELit (LInt 8))) (ELit (LInt 45)))) (DoLet false false (PVar "start") (EIf (EVar "negative") (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "radixAccumulate") (EVar "radix")) (EVar "s")) (EVar "start")) (EVar "n"))) (ELam ((PVar "acc")) (EIf (EVar "negative") (EApp (EVar "Some") (EVar "acc")) (EIf (EBinOp "==" (EVar "acc") (EVar "intMinBound")) (EVar "None") (EApp (EVar "Some") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))))))))))
(DTypeSig false "radixAccumulate" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "radixAccumulate" ((PVar "radix") (PVar "s") (PVar "start") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Some") (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "digitValueIn") (EVar "radix")) (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "i")) (ELit (LInt 8)))) (arm (PCon "Some" (PVar "d")) () (EIf (EBinOp "<" (EVar "acc") (EBinOp "/" (EBinOp "+" (EVar "intMinBound") (EVar "d")) (EVar "radix"))) (EVar "None") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (EVar "radix")) (EVar "d"))))) (arm (PCon "None") () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "start")) (ELit (LInt 0)))))
(DTypeSig false "digitValueIn" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "digitValueIn" ((PVar "base") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 48))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 122)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 87))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 55))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 55)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "groupThousands" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "groupThousands" ((PVar "n")) (EApp (EVar "groupSigned") (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "groupSigned" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupSigned" ((PVar "s")) (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "-"))) (EVar "s")) (EBinOp "++" (ELit (LString "-")) (EApp (EVar "groupDigits") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (EIf (EVar "otherwise") (EApp (EVar "groupDigits") (EVar "s")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "groupDigits" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupDigits" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 3))) (EVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "groupDigits") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s"))))) (ELit (LString ","))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")))) (ELit (LString "")))))))
(DTypeSig true "toFloat" (TyFun (TyCon "Int") (TyCon "Float")))
(DFunDef false "toFloat" ((PVar "n")) (EApp (EVar "intToFloat") (EVar "n")))
(DTypeSig true "floorDiv" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "floorDiv" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "q") (EBinOp "/" (EVar "a") (EVar "b"))) (DoLet false false (PVar "r") (EBinOp "-" (EVar "a") (EBinOp "*" (EVar "q") (EVar "b")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "r") (ELit (LInt 0))) (EBinOp "/=" (EBinOp "<" (EVar "r") (ELit (LInt 0))) (EBinOp "<" (EVar "b") (ELit (LInt 0))))) (EBinOp "-" (EVar "q") (ELit (LInt 1))) (EVar "q")))))
(DTypeSig true "floorMod" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "floorMod" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "r") (EBinOp "%" (EVar "a") (EVar "b"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "r") (ELit (LInt 0))) (EBinOp "/=" (EBinOp "<" (EVar "r") (ELit (LInt 0))) (EBinOp "<" (EVar "b") (ELit (LInt 0))))) (EBinOp "+" (EVar "r") (EVar "b")) (EVar "r")))))
(DTypeSig true "gcd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gcd" ((PVar "a") (PVar "b")) (EBinOp "-" (ELit (LInt 0)) (EApp (EApp (EVar "gcdGo") (EApp (EVar "negMagnitude") (EVar "a"))) (EApp (EVar "negMagnitude") (EVar "b")))))
(DTypeSig false "gcdGo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gcdGo" ((PVar "a") (PLit (LInt 0))) (EVar "a"))
(DFunDef false "gcdGo" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "gcdGo") (EVar "b")) (EBinOp "%" (EVar "a") (EVar "b"))))
(DTypeSig false "negMagnitude" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "negMagnitude" ((PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")))
(DTypeSig true "lcm" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lcm" ((PLit (LInt 0)) PWild) (ELit (LInt 0)))
(DFunDef false "lcm" (PWild (PLit (LInt 0))) (ELit (LInt 0)))
(DFunDef false "lcm" ((PVar "a") (PVar "b")) (EApp (EVar "absInt") (EBinOp "*" (EBinOp "/" (EVar "a") (EApp (EApp (EVar "gcd") (EVar "a")) (EVar "b"))) (EVar "b"))))
(DTypeSig true "pow" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "pow" (PWild (PLit (LInt 0))) (ELit (LInt 1)))
(DFunDef false "pow" ((PVar "b") (PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (ELit (LInt 1)) (EApp (EApp (EApp (EVar "powGo") (EVar "b")) (EVar "n")) (ELit (LInt 1)))))
(DTypeSig false "powGo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "powGo" (PWild (PLit (LInt 0)) (PVar "acc")) (EVar "acc"))
(DFunDef false "powGo" ((PVar "b") (PVar "n") (PVar "acc")) (EBlock (DoLet false false (PVar "acc2") (EIf (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 2))) (ELit (LInt 1))) (EBinOp "*" (EVar "acc") (EVar "b")) (EVar "acc"))) (DoExpr (EIf (EBinOp "==" (EBinOp "/" (EVar "n") (ELit (LInt 2))) (ELit (LInt 0))) (EVar "acc2") (EApp (EApp (EApp (EVar "powGo") (EBinOp "*" (EVar "b") (EVar "b"))) (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EVar "acc2"))))))
(DTypeSig false "absInt" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "absInt" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DTypeSig true "toString" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "toString" ((PVar "n")) (EApp (EVar "intToString") (EVar "n")))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EVar "stringToInt") (EVar "s")))
(DTypeSig true "toStringRadix" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "toStringRadix" ((PVar "radix") (PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "radix") (ELit (LInt 2))) (EBinOp ">" (EVar "radix") (ELit (LInt 36)))) (EVar "None") (EBlock (DoLet false false (PVar "body") (EApp (EApp (EApp (EVar "radixDigitsFrom") (EVar "radix")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n"))) (ELit (LString "")))) (DoExpr (EApp (EVar "Some") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EVar "body")) (EVar "body")))))))
(DTypeSig false "radixDigitsFrom" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "radixDigitsFrom" ((PVar "radix") (PVar "m") (PVar "acc")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (ELit (LInt 0)) (EBinOp "%" (EVar "m") (EVar "radix")))) (DoLet false false (PVar "acc2") (EBinOp "++" (EApp (EApp (EApp (EVar "stringSlice") (EVar "d")) (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (ELit (LString "0123456789abcdefghijklmnopqrstuvwxyz"))) (EVar "acc"))) (DoLet false false (PVar "q") (EBinOp "/" (EVar "m") (EVar "radix"))) (DoExpr (EIf (EBinOp "==" (EVar "q") (ELit (LInt 0))) (EVar "acc2") (EApp (EApp (EApp (EVar "radixDigitsFrom") (EVar "radix")) (EVar "q")) (EVar "acc2"))))))
(DTypeSig true "parseRadix" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "parseRadix" ((PVar "radix") (PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringByteLength") (EVar "s"))) (DoExpr (EIf (EBinOp "||" (EBinOp "||" (EBinOp "<" (EVar "radix") (ELit (LInt 2))) (EBinOp ">" (EVar "radix") (ELit (LInt 36)))) (EBinOp "==" (EVar "n") (ELit (LInt 0)))) (EVar "None") (EBlock (DoLet false false (PVar "negative") (EBinOp "==" (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (ELit (LInt 0))) (ELit (LInt 8))) (ELit (LInt 45)))) (DoLet false false (PVar "start") (EIf (EVar "negative") (ELit (LInt 1)) (ELit (LInt 0)))) (DoExpr (EIf (EBinOp ">=" (EVar "start") (EVar "n")) (EVar "None") (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "radixAccumulate") (EVar "radix")) (EVar "s")) (EVar "start")) (EVar "n"))) (ELam ((PVar "acc")) (EIf (EVar "negative") (EApp (EVar "Some") (EVar "acc")) (EIf (EBinOp "==" (EVar "acc") (EVar "intMinBound")) (EVar "None") (EApp (EVar "Some") (EBinOp "-" (ELit (LInt 0)) (EVar "acc"))))))))))))))
(DTypeSig false "radixAccumulate" (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))))
(DFunDef false "radixAccumulate" ((PVar "radix") (PVar "s") (PVar "start") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EVar "Some") (EVar "acc")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "digitValueIn") (EVar "radix")) (EBinOp "/" (EApp (EApp (EVar "stringCodepointAtByte") (EVar "s")) (EVar "i")) (ELit (LInt 8)))) (arm (PCon "Some" (PVar "d")) () (EIf (EBinOp "<" (EVar "acc") (EBinOp "/" (EBinOp "+" (EVar "intMinBound") (EVar "d")) (EVar "radix"))) (EVar "None") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EBinOp "*" (EVar "acc") (EVar "radix")) (EVar "d"))))) (arm (PCon "None") () (EVar "None"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "start")) (ELit (LInt 0)))))
(DTypeSig false "digitValueIn" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "digitValueIn" ((PVar "base") (PVar "c")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 48))) (EBinOp "<=" (EVar "c") (ELit (LInt 57)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 48))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 48)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 97))) (EBinOp "<=" (EVar "c") (ELit (LInt 122)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 87))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 87)))) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LInt 65))) (EBinOp "<=" (EVar "c") (ELit (LInt 90)))) (EBinOp "<" (EBinOp "-" (EVar "c") (ELit (LInt 55))) (EVar "base"))) (EApp (EVar "Some") (EBinOp "-" (EVar "c") (ELit (LInt 55)))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "groupThousands" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "groupThousands" ((PVar "n")) (EApp (EVar "groupSigned") (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "groupSigned" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupSigned" ((PVar "s")) (EIf (EApp (EApp (EVar "stringStartsWith") (ELit (LString "-"))) (EVar "s")) (EBinOp "++" (ELit (LString "-")) (EApp (EVar "groupDigits") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 1))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (EIf (EVar "otherwise") (EApp (EVar "groupDigits") (EVar "s")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "groupDigits" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "groupDigits" ((PVar "s")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "stringLength") (EVar "s"))) (DoExpr (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 3))) (EVar "s") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "groupDigits") (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "s"))))) (ELit (LString ","))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "-" (EVar "n") (ELit (LInt 3)))) (EVar "n")) (EVar "s")))) (ELit (LString "")))))))
(DTypeSig true "toFloat" (TyFun (TyCon "Int") (TyCon "Float")))
(DFunDef false "toFloat" ((PVar "n")) (EApp (EVar "intToFloat") (EVar "n")))
(DTypeSig true "floorDiv" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "floorDiv" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "q") (EBinOp "/" (EVar "a") (EVar "b"))) (DoLet false false (PVar "r") (EBinOp "-" (EVar "a") (EBinOp "*" (EVar "q") (EVar "b")))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "r") (ELit (LInt 0))) (EBinOp "/=" (EBinOp "<" (EVar "r") (ELit (LInt 0))) (EBinOp "<" (EVar "b") (ELit (LInt 0))))) (EBinOp "-" (EVar "q") (ELit (LInt 1))) (EVar "q")))))
(DTypeSig true "floorMod" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "floorMod" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "r") (EBinOp "%" (EVar "a") (EVar "b"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "r") (ELit (LInt 0))) (EBinOp "/=" (EBinOp "<" (EVar "r") (ELit (LInt 0))) (EBinOp "<" (EVar "b") (ELit (LInt 0))))) (EBinOp "+" (EVar "r") (EVar "b")) (EVar "r")))))
(DTypeSig true "gcd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gcd" ((PVar "a") (PVar "b")) (EBinOp "-" (ELit (LInt 0)) (EApp (EApp (EVar "gcdGo") (EApp (EVar "negMagnitude") (EVar "a"))) (EApp (EVar "negMagnitude") (EVar "b")))))
(DTypeSig false "gcdGo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "gcdGo" ((PVar "a") (PLit (LInt 0))) (EVar "a"))
(DFunDef false "gcdGo" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "gcdGo") (EVar "b")) (EBinOp "%" (EVar "a") (EVar "b"))))
(DTypeSig false "negMagnitude" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "negMagnitude" ((PVar "n")) (EIf (EBinOp ">" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")))
(DTypeSig true "lcm" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "lcm" ((PLit (LInt 0)) PWild) (ELit (LInt 0)))
(DFunDef false "lcm" (PWild (PLit (LInt 0))) (ELit (LInt 0)))
(DFunDef false "lcm" ((PVar "a") (PVar "b")) (EApp (EVar "absInt") (EBinOp "*" (EBinOp "/" (EVar "a") (EApp (EApp (EVar "gcd") (EVar "a")) (EVar "b"))) (EVar "b"))))
(DTypeSig true "pow" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "pow" (PWild (PLit (LInt 0))) (ELit (LInt 1)))
(DFunDef false "pow" ((PVar "b") (PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (ELit (LInt 1)) (EApp (EApp (EApp (EVar "powGo") (EVar "b")) (EVar "n")) (ELit (LInt 1)))))
(DTypeSig false "powGo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "powGo" (PWild (PLit (LInt 0)) (PVar "acc")) (EVar "acc"))
(DFunDef false "powGo" ((PVar "b") (PVar "n") (PVar "acc")) (EBlock (DoLet false false (PVar "acc2") (EIf (EBinOp "==" (EBinOp "%" (EVar "n") (ELit (LInt 2))) (ELit (LInt 1))) (EBinOp "*" (EVar "acc") (EVar "b")) (EVar "acc"))) (DoExpr (EIf (EBinOp "==" (EBinOp "/" (EVar "n") (ELit (LInt 2))) (ELit (LInt 0))) (EVar "acc2") (EApp (EApp (EApp (EVar "powGo") (EBinOp "*" (EVar "b") (EVar "b"))) (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EVar "acc2"))))))
(DTypeSig false "absInt" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "absInt" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")))
