# META
source_lines=139
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `float` module.

import float.{toFixed, toSignificant, toString}
import string.{repeat}
import test.{expectEqual}

-- # toFixed

test "toFixed rounds the exact binary value, so 2.675 gives 2.67" =
  expectEqual "2.67" (toFixed 2 2.675)

test "toFixed sends exact ties to the even digit" =
  expectEqual
    ["0.12", "0.38", "0.62"]
    [toFixed 2 0.125, toFixed 2 0.375, toFixed 2 0.625]

test "toFixed keeps the sign of negative zero and of a value that rounds to zero" =
  expectEqual ["-0.00", "-0"] [toFixed 2 (-0.0), toFixed 0 (-0.4)]

test "toFixed treats a negative digit count as 0" =
  expectEqual "2" (toFixed (-1) 1.5)

test "toFixed clamps the digit count to 100" =
  expectEqual ("1.5" ++ repeat 99 "0") (toFixed 120 1.5)

test "toFixed prints NaN and the infinities as floatToString does" =
  expectEqual
    ["nan", "inf", "-inf"]
    [toFixed 2 (0.0 / 0.0), toFixed 2 (1.0 / 0.0), toFixed 2 (-1.0 / 0.0)]

-- # toSignificant

test "toSignificant sends an exact tie to the even digit" =
  expectEqual
    ["2", "0.12", "489584", "1707.43"]
    [
      toSignificant 1 2.5,
      toSignificant 2 0.125,
      toSignificant 6 489583.5,
      toSignificant 6 1707.435,
    ]

test "toSignificant rounds the exact binary value, not the shortest decimal" =
  expectEqual
    ["99999.9", "0.000999", "1.234e+04", "9.99999e-08"]
    [
      toSignificant 6 99999.95,
      toSignificant 3 0.0009995,
      toSignificant 4 12345.0,
      toSignificant 6 9.999995e-08,
    ]

test "toSignificant drops trailing zeros and the point with them" =
  expectEqual
    ["2", "0.5", "100000", "0.0001"]
    [
      toSignificant 6 2.0,
      toSignificant 6 0.5,
      toSignificant 6 100000.0,
      toSignificant 6 0.0001,
    ]

test "toSignificant uses fixed notation for exponents from -4 below the digit count" =
  expectEqual
    ["12345", "123456789012", "0.000123457"]
    [
      toSignificant 5 12345.0,
      toSignificant 12 123456789012.0,
      toSignificant 6 0.000123456789,
    ]

test "toSignificant writes exponent notation with a sign and two digits at least" =
  expectEqual
    ["1e+06", "1.23e+06", "1e-05", "1.5e-05", "1e+100", "1.23457e+11"]
    [
      toSignificant 6 1000000.0,
      toSignificant 3 1234567.0,
      toSignificant 6 1e-05,
      toSignificant 6 1.5e-05,
      toSignificant 6 1e+100,
      toSignificant 6 123456789012.0,
    ]

test "toSignificant carries a rounded-up digit into the next exponent" =
  expectEqual "1e+06" (toSignificant 6 999999.5)

test "toSignificant writes zero and negative zero" =
  expectEqual ["0", "-0"] [toSignificant 6 0.0, toSignificant 6 (-0.0)]

test "toSignificant keeps the sign of a negative value" =
  expectEqual "-123457" (toSignificant 6 (-123456.789))

test "toSignificant shows the exact binary value of 0.1 at 17 digits" =
  expectEqual "0.10000000000000001" (toSignificant 17 0.1)

test "toSignificant handles a subnormal and the largest Float" =
  expectEqual
    ["9.99989e-321", "4.94066e-324", "1.79769e+308"]
    [
      toSignificant 6 1e-320,
      toSignificant 6 5e-324,
      toSignificant 6 1.7976931348623157e+308,
    ]

test "toSignificant counts a digit count below 1 as 1" =
  expectEqual ["4", "4"] [toSignificant 0 3.7, toSignificant (-5) 3.7]

test "toSignificant clamps the digit count to 100" =
  expectEqual
    "0.1000000000000000055511151231257827021181583404541015625"
    (toSignificant 500 0.1)

test "toSignificant prints NaN and the infinities as floatToString does" =
  expectEqual
    ["nan", "inf", "-inf"]
    [
      toSignificant 6 (0.0 / 0.0),
      toSignificant 6 (1.0 / 0.0),
      toSignificant 6 (-1.0 / 0.0),
    ]

-- # toString

-- The nearest decimal of sixteen digits to each of these powers of two reads
-- back as the double below it, and the next one up reads back as the power.
test "toString gives a power of two its shortest text" =
  expectEqual
    [
      "5.758609657015292e+163",
      "-5.758609657015292e+163",
      "7.120236347223045e-307",
      "5.351097043477547e-197",
    ]
    (map toString [
      5.758609657015292e+163,
      -5.758609657015292e+163,
      7.120236347223045e-307,
      5.351097043477547e-197,
    ])
# DESUGAR
(DUse false (UseGroup ("float") ((mem "toFixed" false) (mem "toSignificant" false) (mem "toString" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "toFixed rounds the exact binary value, so 2.675 gives 2.67" (EApp (EApp (EVar "expectEqual") (ELit (LString "2.67"))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 2.675)))))
(DTest false "toFixed sends exact ties to the even digit" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0.12")) (ELit (LString "0.38")) (ELit (LString "0.62")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.125))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.375))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.625))))))
(DTest false "toFixed keeps the sign of negative zero and of a value that rounds to zero" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "-0.00")) (ELit (LString "-0")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EUnOp "-" (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 0))) (EUnOp "-" (ELit (LFloat 0.4)))))))
(DTest false "toFixed treats a negative digit count as 0" (EApp (EApp (EVar "expectEqual") (ELit (LString "2"))) (EApp (EApp (EVar "toFixed") (EUnOp "-" (ELit (LInt 1)))) (ELit (LFloat 1.5)))))
(DTest false "toFixed clamps the digit count to 100" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (ELit (LString "1.5")) (EApp (EApp (EVar "repeat") (ELit (LInt 99))) (ELit (LString "0"))))) (EApp (EApp (EVar "toFixed") (ELit (LInt 120))) (ELit (LFloat 1.5)))))
(DTest false "toFixed prints NaN and the infinities as floatToString does" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "nan")) (ELit (LString "inf")) (ELit (LString "-inf")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))))
(DTest false "toSignificant sends an exact tie to the even digit" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "2")) (ELit (LString "0.12")) (ELit (LString "489584")) (ELit (LString "1707.43")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 1))) (ELit (LFloat 2.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 2))) (ELit (LFloat 0.125))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 489583.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1707.435))))))
(DTest false "toSignificant rounds the exact binary value, not the shortest decimal" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "99999.9")) (ELit (LString "0.000999")) (ELit (LString "1.234e+04")) (ELit (LString "9.99999e-08")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 99999.95))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (ELit (LFloat 0.0009995))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 4))) (ELit (LFloat 12345.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 9.999995e-08))))))
(DTest false "toSignificant drops trailing zeros and the point with them" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "2")) (ELit (LString "0.5")) (ELit (LString "100000")) (ELit (LString "0.0001")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 2.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 100000.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.0001))))))
(DTest false "toSignificant uses fixed notation for exponents from -4 below the digit count" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "12345")) (ELit (LString "123456789012")) (ELit (LString "0.000123457")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 5))) (ELit (LFloat 12345.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 12))) (ELit (LFloat 123456789012.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.000123456789))))))
(DTest false "toSignificant writes exponent notation with a sign and two digits at least" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "1e+06")) (ELit (LString "1.23e+06")) (ELit (LString "1e-05")) (ELit (LString "1.5e-05")) (ELit (LString "1e+100")) (ELit (LString "1.23457e+11")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1000000.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (ELit (LFloat 1234567.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e-05))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1.5e-05))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e+100))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 123456789012.0))))))
(DTest false "toSignificant carries a rounded-up digit into the next exponent" (EApp (EApp (EVar "expectEqual") (ELit (LString "1e+06"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 999999.5)))))
(DTest false "toSignificant writes zero and negative zero" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "-0")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EUnOp "-" (ELit (LFloat 0.0)))))))
(DTest false "toSignificant keeps the sign of a negative value" (EApp (EApp (EVar "expectEqual") (ELit (LString "-123457"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EUnOp "-" (ELit (LFloat 123456.789))))))
(DTest false "toSignificant shows the exact binary value of 0.1 at 17 digits" (EApp (EApp (EVar "expectEqual") (ELit (LString "0.10000000000000001"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 17))) (ELit (LFloat 0.1)))))
(DTest false "toSignificant handles a subnormal and the largest Float" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "9.99989e-321")) (ELit (LString "4.94066e-324")) (ELit (LString "1.79769e+308")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e-320))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 5e-324))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1.7976931348623157e+308))))))
(DTest false "toSignificant counts a digit count below 1 as 1" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "4")) (ELit (LString "4")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 0))) (ELit (LFloat 3.7))) (EApp (EApp (EVar "toSignificant") (EUnOp "-" (ELit (LInt 5)))) (ELit (LFloat 3.7))))))
(DTest false "toSignificant clamps the digit count to 100" (EApp (EApp (EVar "expectEqual") (ELit (LString "0.1000000000000000055511151231257827021181583404541015625"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 500))) (ELit (LFloat 0.1)))))
(DTest false "toSignificant prints NaN and the infinities as floatToString does" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "nan")) (ELit (LString "inf")) (ELit (LString "-inf")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))))
(DTest false "toString gives a power of two its shortest text" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "5.758609657015292e+163")) (ELit (LString "-5.758609657015292e+163")) (ELit (LString "7.120236347223045e-307")) (ELit (LString "5.351097043477547e-197")))) (EApp (EApp (EVar "map") (EVar "toString")) (EListLit (ELit (LFloat 5.758609657015292e+163)) (EUnOp "-" (ELit (LFloat 5.758609657015292e+163))) (ELit (LFloat 7.120236347223045e-307)) (ELit (LFloat 5.351097043477547e-197))))))
# MARK
(DUse false (UseGroup ("float") ((mem "toFixed" false) (mem "toSignificant" false) (mem "toString" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "toFixed rounds the exact binary value, so 2.675 gives 2.67" (EApp (EApp (EVar "expectEqual") (ELit (LString "2.67"))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 2.675)))))
(DTest false "toFixed sends exact ties to the even digit" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0.12")) (ELit (LString "0.38")) (ELit (LString "0.62")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.125))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.375))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (ELit (LFloat 0.625))))))
(DTest false "toFixed keeps the sign of negative zero and of a value that rounds to zero" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "-0.00")) (ELit (LString "-0")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EUnOp "-" (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 0))) (EUnOp "-" (ELit (LFloat 0.4)))))))
(DTest false "toFixed treats a negative digit count as 0" (EApp (EApp (EVar "expectEqual") (ELit (LString "2"))) (EApp (EApp (EVar "toFixed") (EUnOp "-" (ELit (LInt 1)))) (ELit (LFloat 1.5)))))
(DTest false "toFixed clamps the digit count to 100" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (ELit (LString "1.5")) (EApp (EApp (EVar "repeat") (ELit (LInt 99))) (ELit (LString "0"))))) (EApp (EApp (EVar "toFixed") (ELit (LInt 120))) (ELit (LFloat 1.5)))))
(DTest false "toFixed prints NaN and the infinities as floatToString does" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "nan")) (ELit (LString "inf")) (ELit (LString "-inf")))) (EListLit (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toFixed") (ELit (LInt 2))) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))))
(DTest false "toSignificant sends an exact tie to the even digit" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "2")) (ELit (LString "0.12")) (ELit (LString "489584")) (ELit (LString "1707.43")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 1))) (ELit (LFloat 2.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 2))) (ELit (LFloat 0.125))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 489583.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1707.435))))))
(DTest false "toSignificant rounds the exact binary value, not the shortest decimal" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "99999.9")) (ELit (LString "0.000999")) (ELit (LString "1.234e+04")) (ELit (LString "9.99999e-08")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 99999.95))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (ELit (LFloat 0.0009995))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 4))) (ELit (LFloat 12345.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 9.999995e-08))))))
(DTest false "toSignificant drops trailing zeros and the point with them" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "2")) (ELit (LString "0.5")) (ELit (LString "100000")) (ELit (LString "0.0001")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 2.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 100000.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.0001))))))
(DTest false "toSignificant uses fixed notation for exponents from -4 below the digit count" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "12345")) (ELit (LString "123456789012")) (ELit (LString "0.000123457")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 5))) (ELit (LFloat 12345.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 12))) (ELit (LFloat 123456789012.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.000123456789))))))
(DTest false "toSignificant writes exponent notation with a sign and two digits at least" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "1e+06")) (ELit (LString "1.23e+06")) (ELit (LString "1e-05")) (ELit (LString "1.5e-05")) (ELit (LString "1e+100")) (ELit (LString "1.23457e+11")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1000000.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (ELit (LFloat 1234567.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e-05))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1.5e-05))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e+100))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 123456789012.0))))))
(DTest false "toSignificant carries a rounded-up digit into the next exponent" (EApp (EApp (EVar "expectEqual") (ELit (LString "1e+06"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 999999.5)))))
(DTest false "toSignificant writes zero and negative zero" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "-0")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 0.0))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EUnOp "-" (ELit (LFloat 0.0)))))))
(DTest false "toSignificant keeps the sign of a negative value" (EApp (EApp (EVar "expectEqual") (ELit (LString "-123457"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EUnOp "-" (ELit (LFloat 123456.789))))))
(DTest false "toSignificant shows the exact binary value of 0.1 at 17 digits" (EApp (EApp (EVar "expectEqual") (ELit (LString "0.10000000000000001"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 17))) (ELit (LFloat 0.1)))))
(DTest false "toSignificant handles a subnormal and the largest Float" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "9.99989e-321")) (ELit (LString "4.94066e-324")) (ELit (LString "1.79769e+308")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1e-320))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 5e-324))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (ELit (LFloat 1.7976931348623157e+308))))))
(DTest false "toSignificant counts a digit count below 1 as 1" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "4")) (ELit (LString "4")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 0))) (ELit (LFloat 3.7))) (EApp (EApp (EVar "toSignificant") (EUnOp "-" (ELit (LInt 5)))) (ELit (LFloat 3.7))))))
(DTest false "toSignificant clamps the digit count to 100" (EApp (EApp (EVar "expectEqual") (ELit (LString "0.1000000000000000055511151231257827021181583404541015625"))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 500))) (ELit (LFloat 0.1)))))
(DTest false "toSignificant prints NaN and the infinities as floatToString does" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "nan")) (ELit (LString "inf")) (ELit (LString "-inf")))) (EListLit (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 6))) (EBinOp "/" (EUnOp "-" (ELit (LFloat 1.0))) (ELit (LFloat 0.0)))))))
(DTest false "toString gives a power of two its shortest text" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "5.758609657015292e+163")) (ELit (LString "-5.758609657015292e+163")) (ELit (LString "7.120236347223045e-307")) (ELit (LString "5.351097043477547e-197")))) (EApp (EApp (EMethodRef "map") (EVar "toString")) (EListLit (ELit (LFloat 5.758609657015292e+163)) (EUnOp "-" (ELit (LFloat 5.758609657015292e+163))) (ELit (LFloat 7.120236347223045e-307)) (ELit (LFloat 5.351097043477547e-197))))))
