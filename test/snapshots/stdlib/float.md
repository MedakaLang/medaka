# META
source_lines=206
stages=DESUGAR,MARK
# SOURCE
{- | Operations on `Float`: its text forms, rounding to an integer, and the
   tests for NaN and infinity.

   A `Float` is an IEEE 754 double. Arithmetic, comparison, `abs`, `min`,
   `max`, and the libm functions (`sqrt`, `pow`, `floor`, `round` and the
   rest, each from `Float` to `Float`) are in scope without an import; the
   `math` module adds angles, interpolation and statistics. This module holds
   what is specific to `Float` beyond those.

   ```medaka
   import float as Float

   main = match Float.parse "2.675"
     Some x => println (Float.toFixed 2 x)
     None => println "not a number"
   ``` -}

-- # Text

{- | `x` written in decimal, in the shortest form that reads back as `x`.

   > toString 3.5
   "3.5"
   > toString 1.0e21
   "1e+21" -}
export
toString : Float -> String
toString x = floatToString x

{- | The floating-point number written in `s`, or `None` when `s` is not
   one.

   The whole of `s` must be the number. Decimal notation with an optional
   exponent is accepted, and so is everything else the C library reads as a
   number: a hexadecimal float such as "0x10", the words "inf", "infinity"
   and "nan" in any letter case, and white space before the number (none
   after it). A caller that wants decimal notation alone checks the
   characters first.

   > parse "3.5"
   Some 3.5
   > parse "1e3"
   Some 1000.0
   > parse "0x10"
   Some 16.0
   > parse "3.5 "
   None
   > parse "nope"
   None -}
export
parse : String -> Option Float
parse s = stringToFloat s

{- | `x` written with `digits` places after the decimal point, the digit count
   first.

   The text is rounded from the exact binary value of `x`, not from its
   shortest decimal form, and an exact tie goes to the even digit, as in C
   and Python. A negative `digits` counts as `0` and one above `100` as `100`.
   `NaN` and the infinities print as `floatToString` prints them, and a
   negative value that rounds to zero keeps its `-`.

   > toFixed 2 12.3456
   "12.35"
   > toFixed 2 2.675
   "2.67"
   > toFixed 0 2.5
   "2"
   > toFixed (-3) 7.5
   "8" -}
export
toFixed : Int -> Float -> String
toFixed digits x = floatToFixed (max 0 (min 100 digits)) x

{- | `x` written with at most `digits` significant digits, the digit count
   first, as C and Python write `%.6g`.

   The digits are rounded from the exact binary value of `x`, not from its
   shortest decimal form, and an exact tie goes to the even digit. The text is
   in fixed notation when the decimal exponent of the rounded value is from `-4`
   up to one below `digits`, and in exponent notation otherwise, with a sign and
   at least two exponent digits. Trailing zeros are dropped, and the point with
   them. A `digits` below `1` counts as `1` and one above `100` as `100`. Zero
   is `0` and negative zero is `-0`; `NaN` and the infinities print as
   `floatToString` prints them.

   > toSignificant 6 3.14159265
   "3.14159"
   > toSignificant 6 2.0
   "2"
   > toSignificant 6 1000000.0
   "1e+06"
   > toSignificant 3 1234567.0
   "1.23e+06"
   > toSignificant 6 0.00001
   "1e-05"
   > toSignificant 1 2.5
   "2" -}
export
toSignificant : Int -> Float -> String
toSignificant digits x = floatToSignificant (max 1 (min 100 digits)) x

-- # Rounding to integers

{- | `x` with its fraction dropped, as an integer: rounding towards zero.

   Values outside the `Int` range saturate to the nearest bound, and `NaN`
   gives `0`.

   > truncInt 3.7
   3
   > truncInt (-3.7)
   -3 -}
export
truncInt : Float -> Int
truncInt x = floatToInt x

-- > truncInt 1.0e20
-- 4611686018427387903
-- > truncInt (0.0 / 0.0)
-- 0

{- | The integer nearest to `x`, with a half rounded away from zero.

   Values outside the `Int` range saturate to the nearest bound, and `NaN`
   gives `0`.

   > roundInt 2.5
   3
   > roundInt (-2.5)
   -3 -}
export
roundInt : Float -> Int
roundInt x = floatToInt (round x)

-- > roundInt 0.4
-- 0
-- > roundInt 1.0e20
-- 4611686018427387903
-- > roundInt (0.0 - 1.0e20)
-- -4611686018427387904
-- > roundInt (0.0 / 0.0)
-- 0

{- | The greatest integer not above `x`.

   Values outside the `Int` range saturate to the nearest bound, and `NaN`
   gives `0`.

   > floorInt 3.7
   3
   > floorInt (-0.5)
   -1 -}
export
floorInt : Float -> Int
floorInt x = floatToInt (floor x)

-- > floorInt (0.0 - 1.0e20)
-- -4611686018427387904
-- > floorInt (0.0 / 0.0)
-- 0

{- | The least integer not below `x`.

   Values outside the `Int` range saturate to the nearest bound, and `NaN`
   gives `0`.

   > ceilInt 3.2
   4
   > ceilInt (-0.5)
   0 -}
export
ceilInt : Float -> Int
ceilInt x = floatToInt (ceil x)

-- > ceilInt 1.0e20
-- 4611686018427387903
-- > ceilInt (0.0 / 0.0)
-- 0

-- # Predicates

{- | Whether `x` is NaN, the one value not equal to itself.

   > isNaN 1.0
   False -}
export
isNaN : Float -> Bool
isNaN x = x /= x

-- A finite `x` has `x - x == 0.0`; an infinite `x` has `x - x == NaN`.
{- | Whether `x` is positive or negative infinity.

   > isInfinite 1.0
   False -}
export
isInfinite : Float -> Bool
isInfinite x = not (isNaN x) && isNaN (x - x)

{- | Whether `x` is an ordinary number: neither NaN nor infinite.

   > isFinite 1.0
   True -}
export
isFinite : Float -> Bool
isFinite x = not (isNaN x) && not (isInfinite x)
# DESUGAR
(DTypeSig true "toString" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "toString" ((PVar "x")) (EApp (EVar "floatToString") (EVar "x")))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EVar "stringToFloat") (EVar "s")))
(DTypeSig true "toFixed" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DFunDef false "toFixed" ((PVar "digits") (PVar "x")) (EApp (EApp (EVar "floatToFixed") (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "min") (ELit (LInt 100))) (EVar "digits")))) (EVar "x")))
(DTypeSig true "toSignificant" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DFunDef false "toSignificant" ((PVar "digits") (PVar "x")) (EApp (EApp (EVar "floatToSignificant") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EApp (EApp (EVar "min") (ELit (LInt 100))) (EVar "digits")))) (EVar "x")))
(DTypeSig true "truncInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "truncInt" ((PVar "x")) (EApp (EVar "floatToInt") (EVar "x")))
(DTypeSig true "roundInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "roundInt" ((PVar "x")) (EApp (EVar "floatToInt") (EApp (EVar "round") (EVar "x"))))
(DTypeSig true "floorInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "floorInt" ((PVar "x")) (EApp (EVar "floatToInt") (EApp (EVar "floor") (EVar "x"))))
(DTypeSig true "ceilInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "ceilInt" ((PVar "x")) (EApp (EVar "floatToInt") (EApp (EVar "ceil") (EVar "x"))))
(DTypeSig true "isNaN" (TyFun (TyCon "Float") (TyCon "Bool")))
(DFunDef false "isNaN" ((PVar "x")) (EBinOp "/=" (EVar "x") (EVar "x")))
(DTypeSig true "isInfinite" (TyFun (TyCon "Float") (TyCon "Bool")))
(DFunDef false "isInfinite" ((PVar "x")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNaN") (EVar "x"))) (EApp (EVar "isNaN") (EBinOp "-" (EVar "x") (EVar "x")))))
(DTypeSig true "isFinite" (TyFun (TyCon "Float") (TyCon "Bool")))
(DFunDef false "isFinite" ((PVar "x")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNaN") (EVar "x"))) (EApp (EVar "not") (EApp (EVar "isInfinite") (EVar "x")))))
# MARK
(DTypeSig true "toString" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "toString" ((PVar "x")) (EApp (EVar "floatToString") (EVar "x")))
(DTypeSig true "parse" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Float"))))
(DFunDef false "parse" ((PVar "s")) (EApp (EVar "stringToFloat") (EVar "s")))
(DTypeSig true "toFixed" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DFunDef false "toFixed" ((PVar "digits") (PVar "x")) (EApp (EApp (EVar "floatToFixed") (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EMethodRef "min") (ELit (LInt 100))) (EVar "digits")))) (EVar "x")))
(DTypeSig true "toSignificant" (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "String"))))
(DFunDef false "toSignificant" ((PVar "digits") (PVar "x")) (EApp (EApp (EVar "floatToSignificant") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EApp (EApp (EMethodRef "min") (ELit (LInt 100))) (EVar "digits")))) (EVar "x")))
(DTypeSig true "truncInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "truncInt" ((PVar "x")) (EApp (EVar "floatToInt") (EVar "x")))
(DTypeSig true "roundInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "roundInt" ((PVar "x")) (EApp (EVar "floatToInt") (EApp (EVar "round") (EVar "x"))))
(DTypeSig true "floorInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "floorInt" ((PVar "x")) (EApp (EVar "floatToInt") (EApp (EVar "floor") (EVar "x"))))
(DTypeSig true "ceilInt" (TyFun (TyCon "Float") (TyCon "Int")))
(DFunDef false "ceilInt" ((PVar "x")) (EApp (EVar "floatToInt") (EApp (EVar "ceil") (EVar "x"))))
(DTypeSig true "isNaN" (TyFun (TyCon "Float") (TyCon "Bool")))
(DFunDef false "isNaN" ((PVar "x")) (EBinOp "/=" (EVar "x") (EVar "x")))
(DTypeSig true "isInfinite" (TyFun (TyCon "Float") (TyCon "Bool")))
(DFunDef false "isInfinite" ((PVar "x")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNaN") (EVar "x"))) (EApp (EVar "isNaN") (EBinOp "-" (EVar "x") (EVar "x")))))
(DTypeSig true "isFinite" (TyFun (TyCon "Float") (TyCon "Bool")))
(DFunDef false "isFinite" ((PVar "x")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "isNaN") (EVar "x"))) (EApp (EVar "not") (EApp (EVar "isInfinite") (EVar "x")))))
