# META
source_lines=304
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `int` module.

import int.{gcd, lcm, groupThousands, floorMod}
import int as Int
import string.{repeat}
import test.{expectAll, expectEach, expectEqual, expectTrue}

prop "gcd is commutative" (a : Int) (b : Int) = eq (gcd a b) (gcd b a)

prop "gcd divides both arguments (when nonzero)" (a : Int) (b : Int) =
  let g = gcd a b
  eq g 0 || a % g == 0 && b % g == 0

prop "lcm is commutative" (a : Int) (b : Int) = eq (lcm a b) (lcm b a)

prop "pow b 2 equals b * b" (b : Int) = eq (Int.pow b 2) (b * b)

prop "pow b 1 equals b" (b : Int) = eq (Int.pow b 1) b

prop "pow b 0 equals 1" (b : Int) = eq (Int.pow b 0) 1

-- # Native Int.parse

test "Int.parse reads a signed decimal" =
  expectEqual
    (Some 42, Some (-7), Some 7)
    (Int.parse "42", Int.parse "-7", Int.parse "+7")

test "Int.parse of an empty or sign-only string is None" =
  expectEqual (None, None, None) (Int.parse "", Int.parse "-", Int.parse "+")

test "Int.parse rejects trailing and leading junk" =
  expectEqual
    (None, None, None, None)
    (Int.parse "12x", Int.parse "x12", Int.parse "--1", Int.parse " 1")

test "Int.parse rejects a non-ASCII digit" =
  expectEqual (None, None) (Int.parse "1é", Int.parse "٣")

test "Int.parse accepts leading zeros and negative zero" =
  expectEqual
    (Some 7, Some 0, Some 0)
    (Int.parse "007", Int.parse "-0", Int.parse "+0")

test "Int.parse holds the Int bounds" =
  expectEqual
    (Some 4611686018427387903, Some -4611686018427387904)
    (Int.parse "4611686018427387903", Int.parse "-4611686018427387904")

test "Int.parse rejects one past either Int bound" =
  expectEqual
    (None, None)
    (Int.parse "4611686018427387904", Int.parse "-4611686018427387905")

test "Int.parse rejects a value far outside the Int range" =
  expectEqual
    (None, None, None)
    (
      Int.parse "99999999999999999999",
      Int.parse "-99999999999999999999",
      Int.parse "9223372036854775807",
    )

-- Reference definitions for Int.parse: the Medaka code the native extern
-- replaced, kept so the differential below pins the new behaviour to it.  They
-- walk Arrays of Char, one codepoint at a time.

refIsDigit : Char -> Bool
-- Oracle: the digit test the Medaka parser used, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refIsDigit c = c >= '0' && c <= '9'

refToInt : String -> Option Int
-- Oracle: the Medaka parser the native stringToInt replaced, kept on purpose.
-- lint-disable-next-line rule-stdlib-reimpl
refToInt s =
  let a = stringToChars s
  refParseInt a (arrayLength a)

data Sign = Plus | Minus

refParseInt : Array Char -> Int -> Option Int
refParseInt a n = if n == 0 then None else refParseSign a n (arrayGetUnsafe 0 a)

refParseSign : Array Char -> Int -> Char -> Option Int
refParseSign a n c
  | c == '-' = refParseDigits a n 1 0 False Minus
  | c == '+' = refParseDigits a n 1 0 False Plus
  | otherwise = refParseDigits a n 0 0 False Plus

refParseDigits : Array Char -> Int -> Int -> Int -> Bool -> Sign -> Option Int
refParseDigits a n i acc seen sign
  | i >= n = refFinishInt seen acc sign
  | otherwise = refParseDigitStep a n i acc seen sign (arrayGetUnsafe i a)

refParseDigitStep : Array Char ->
  Int ->
  Int ->
  Int ->
  Bool ->
  Sign ->
  Char ->
  Option Int
refParseDigitStep a n i acc _seen sign c =
  if refIsDigit c then
    let d = charCode c - 48
    let limit = match sign
      Minus => intMinBound
      Plus => 0 - intMaxBound
    let multMin = limit / 10
    if acc < multMin then
      None
    else
      let acc2 = acc * 10
      if acc2 < limit + d then
        None
      else
        refParseDigits a n (i + 1) (acc2 - d) True sign
  else
    None

refFinishInt : Bool -> Int -> Sign -> Option Int
refFinishInt seen acc sign =
  if not seen then
    None
  else match sign
    Minus => Some acc
    Plus => Some (0 - acc)

intTextEdges : List String
intTextEdges = [
  "",
  "-",
  "+",
  "0",
  "-0",
  "+0",
  "007",
  "-7",
  "+7",
  "42",
  "12x",
  "x12",
  "--1",
  "+-1",
  "-+1",
  " 1",
  "1 ",
  "1é",
  "é1",
  "٣",
  "1\n",
  "00000000000000000000001",
  "4611686018427387903",
  "4611686018427387904",
  "-4611686018427387904",
  "-4611686018427387905",
  "461168601842738790",
  "-461168601842738790",
  "4611686018427387900",
  "9223372036854775807",
  "-9223372036854775808",
  "99999999999999999999",
  "-99999999999999999999",
  "1234567890",
]

test "Int.parse agrees with the Medaka reference on edge inputs" =
  expectEqual
    (refPairs2 refToInt intTextEdges)
    (refPairs2 Int.parse intTextEdges)

refPairs2 : (String -> a) -> List String -> List a
refPairs2 f xs = map f xs

prop "Int.parse reads back every decimal Int" (n : Int) =
  Int.parse (intToString n) == Some n

-- # Digit grouping

test "groupThousands groups the digits in threes from the right" =
  expectEqual "1,234,567" (groupThousands 1234567)

test "groupThousands leaves values under 1000 in magnitude unchanged" =
  expectEqual
    ["0", "999", "-999"]
    [groupThousands 0, groupThousands 999, groupThousands (-999)]

test "groupThousands keeps the minus sign in front of the groups" =
  expectEqual "-1,234,567" (groupThousands (-1234567))

test "groupThousands puts a comma at each group boundary" =
  expectEqual
    ["1,000,000", "10,000"]
    [groupThousands 1000000, groupThousands 10000]

test "groupThousands writes the most negative Int from its digits" =
  expectEqual "-4,611,686,018,427,387,904" (groupThousands intMinBound)

-- # Radix conversion

test "Int.toStringRadix writes the digits of a value in the radix" = expectAll [
  expectEqual (Some "ff") (Int.toStringRadix 16 255),
  expectEqual (Some "-101") (Int.toStringRadix 2 (-5)),
  expectEqual (Some "z") (Int.toStringRadix 36 35),
  expectEqual (Some "0") (Int.toStringRadix 10 0),
  expectEqual (Some "0") (Int.toStringRadix 2 0),
  expectEqual (Some "-1") (Int.toStringRadix 36 (-1)),
]

test "Int.toStringRadix refuses a radix outside 2 to 36" = expectAll [
  expectEqual None (Int.toStringRadix 1 5),
  expectEqual None (Int.toStringRadix 37 5),
  expectEqual None (Int.toStringRadix 0 5),
  expectEqual None (Int.toStringRadix (-2) 5),
]

test "Int.parseRadix reads either case of a letter digit" = expectAll [
  expectEqual (Some 255) (Int.parseRadix 16 "FF"),
  expectEqual (Some 255) (Int.parseRadix 16 "ff"),
  expectEqual (Some 255) (Int.parseRadix 16 "fF"),
  expectEqual (Some (-255)) (Int.parseRadix 16 "-Ff"),
]

test "Int.parseRadix allows a negative zero and leading zeros" = expectAll [
  expectEqual (Some 0) (Int.parseRadix 10 "-0"),
  expectEqual (Some 7) (Int.parseRadix 10 "007"),
  expectEqual (Some (-7)) (Int.parseRadix 10 "-007"),
]

test "Int.parseRadix refuses text that is not a plain signed number" = expectAll
  [
    expectEqual None (Int.parseRadix 10 ""),
    expectEqual None (Int.parseRadix 10 "-"),
    expectEqual None (Int.parseRadix 10 "+1"),
    expectEqual None (Int.parseRadix 16 "0x1f"),
    expectEqual None (Int.parseRadix 10 "1_000"),
    expectEqual None (Int.parseRadix 10 " 1"),
    expectEqual None (Int.parseRadix 10 "1 "),
    expectEqual None (Int.parseRadix 10 "--1"),
    expectEqual None (Int.parseRadix 36 "é"),
  ]

test "Int.parseRadix refuses a digit outside the radix" = expectAll [
  expectEqual None (Int.parseRadix 2 "12"),
  expectEqual None (Int.parseRadix 16 "g"),
  expectEqual None (Int.parseRadix 10 "1a"),
  expectEqual (Some 35) (Int.parseRadix 36 "Z"),
]

test "Int.parseRadix refuses a radix outside 2 to 36" = expectAll [
  expectEqual None (Int.parseRadix 1 "0"),
  expectEqual None (Int.parseRadix 37 "0"),
  expectEqual None (Int.parseRadix 0 "0"),
  expectEqual None (Int.parseRadix (-10) "0"),
]

-- The text one past the largest `Int` is a one with zeros after it in
-- radix 2 and a 4 with zeros after it in radix 16; one past the smallest has
-- a final digit one higher.
test "the largest and smallest Int round-trip, and one past either is refused" = expectAll
  [
    expectEqual (Some intMaxBound) (Int.parseRadix 10 "4611686018427387903"),
    expectEqual (Some intMinBound) (Int.parseRadix 10 "-4611686018427387904"),
    expectEqual None (Int.parseRadix 10 "4611686018427387904"),
    expectEqual None (Int.parseRadix 10 "-4611686018427387905"),
    expectEqual (Some intMaxBound) (Int.parseRadix 2 (repeat 62 "1")),
    expectEqual (Some intMinBound) (Int.parseRadix 2 ("-1" ++ repeat 62 "0")),
    expectEqual None (Int.parseRadix 2 ("1" ++ repeat 62 "0")),
    expectEqual None (Int.parseRadix 2 ("-1" ++ repeat 61 "0" ++ "1")),
    expectEqual (Some intMaxBound) (Int.parseRadix 16 "3fffffffffffffff"),
    expectEqual (Some intMinBound) (Int.parseRadix 16 "-4000000000000000"),
    expectEqual None (Int.parseRadix 16 "4000000000000000"),
    expectEqual None (Int.parseRadix 16 "-4000000000000001"),
    expectEqual (Some intMaxBound) (Int.parseRadix 36 "z1ci99jj7473"),
    expectEqual (Some intMinBound) (Int.parseRadix 36 "-z1ci99jj7474"),
    expectEqual None (Int.parseRadix 36 "z1ci99jj7474"),
    expectEqual None (Int.parseRadix 36 "-z1ci99jj7475"),
    expectEqual None (Int.parseRadix 10 "99999999999999999999"),
    expectEqual None (Int.parseRadix 36 "zzzzzzzzzzzzzzzzzzzz"),
  ]

test "Int.toStringRadix writes the largest and smallest Int" = expectAll [
  expectEqual (Some "4611686018427387903") (Int.toStringRadix 10 intMaxBound),
  expectEqual (Some "-4611686018427387904") (Int.toStringRadix 10 intMinBound),
  expectEqual (Some ("-1" ++ repeat 62 "0")) (Int.toStringRadix 2 intMinBound),
  expectEqual (Some "-4000000000000000") (Int.toStringRadix 16 intMinBound),
  expectEqual (Some "-z1ci99jj7474") (Int.toStringRadix 36 intMinBound),
  expectEqual (Some "z1ci99jj7473") (Int.toStringRadix 36 intMaxBound),
]

roundTrips : Int -> Int -> Bool
roundTrips radix n = match Int.toStringRadix radix n
  None => False
  Some text => eq (Int.parseRadix radix text) (Some n)

prop "Int.parseRadix reads back Int.toStringRadix in a radix drawn from 2 to 36" (r : Int) (n : Int) =
  roundTrips (floorMod r 35 + 2) n

test "every radix round-trips the extremes and zero" = expectEach [
  ("max", expectTrue (all (r => roundTrips r intMaxBound) [2..=36])),
  ("min", expectTrue (all (r => roundTrips r intMinBound) [2..=36])),
  ("zero", expectTrue (all (r => roundTrips r 0) [2..=36])),
]
# DESUGAR
(DUse false (UseGroup ("int") ((mem "gcd" false) (mem "lcm" false) (mem "groupThousands" false) (mem "floorMod" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DProp false "gcd is commutative" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "gcd") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "gcd") (EVar "b")) (EVar "a"))))
(DProp false "gcd divides both arguments (when nonzero)" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "gcd") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "||" (EApp (EApp (EVar "eq") (EVar "g")) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EBinOp "%" (EVar "a") (EVar "g")) (ELit (LInt 0))) (EBinOp "==" (EBinOp "%" (EVar "b") (EVar "g")) (ELit (LInt 0))))))))
(DProp false "lcm is commutative" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "lcm") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "lcm") (EVar "b")) (EVar "a"))))
(DProp false "pow b 2 equals b * b" ((pp "b" (TyCon "Int"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "Int.pow") (EVar "b")) (ELit (LInt 2)))) (EBinOp "*" (EVar "b") (EVar "b"))))
(DProp false "pow b 1 equals b" ((pp "b" (TyCon "Int"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "Int.pow") (EVar "b")) (ELit (LInt 1)))) (EVar "b")))
(DProp false "pow b 0 equals 1" ((pp "b" (TyCon "Int"))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "Int.pow") (EVar "b")) (ELit (LInt 0)))) (ELit (LInt 1))))
(DTest false "Int.parse reads a signed decimal" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 42))) (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 7)))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "42"))) (EApp (EVar "Int.parse") (ELit (LString "-7"))) (EApp (EVar "Int.parse") (ELit (LString "+7"))))))
(DTest false "Int.parse of an empty or sign-only string is None" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString ""))) (EApp (EVar "Int.parse") (ELit (LString "-"))) (EApp (EVar "Int.parse") (ELit (LString "+"))))))
(DTest false "Int.parse rejects trailing and leading junk" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "12x"))) (EApp (EVar "Int.parse") (ELit (LString "x12"))) (EApp (EVar "Int.parse") (ELit (LString "--1"))) (EApp (EVar "Int.parse") (ELit (LString " 1"))))))
(DTest false "Int.parse rejects a non-ASCII digit" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "1é"))) (EApp (EVar "Int.parse") (ELit (LString "٣"))))))
(DTest false "Int.parse accepts leading zeros and negative zero" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "007"))) (EApp (EVar "Int.parse") (ELit (LString "-0"))) (EApp (EVar "Int.parse") (ELit (LString "+0"))))))
(DTest false "Int.parse holds the Int bounds" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 4611686018427387903))) (EApp (EVar "Some") (ELit (LInt -4611686018427387904))))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "4611686018427387903"))) (EApp (EVar "Int.parse") (ELit (LString "-4611686018427387904"))))))
(DTest false "Int.parse rejects one past either Int bound" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "4611686018427387904"))) (EApp (EVar "Int.parse") (ELit (LString "-4611686018427387905"))))))
(DTest false "Int.parse rejects a value far outside the Int range" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "99999999999999999999"))) (EApp (EVar "Int.parse") (ELit (LString "-99999999999999999999"))) (EApp (EVar "Int.parse") (ELit (LString "9223372036854775807"))))))
(DTypeSig false "refIsDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "refIsDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))))
(DTypeSig false "refToInt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "refToInt" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EVar "refParseInt") (EVar "a")) (EApp (EVar "arrayLength") (EVar "a"))))))
(DData Private "Sign" () ((variant "Plus" (ConPos)) (variant "Minus" (ConPos))) ())
(DTypeSig false "refParseInt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "refParseInt" ((PVar "a") (PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "refParseSign") (EVar "a")) (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "a")))))
(DTypeSig false "refParseSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "refParseSign" ((PVar "a") (PVar "n") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "False")) (EVar "Minus")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "+"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "False")) (EVar "Plus")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "False")) (EVar "Plus")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "refParseDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Sign") (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "refParseDigits" ((PVar "a") (PVar "n") (PVar "i") (PVar "acc") (PVar "seen") (PVar "sign")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EApp (EVar "refFinishInt") (EVar "seen")) (EVar "acc")) (EVar "sign")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigitStep") (EVar "a")) (EVar "n")) (EVar "i")) (EVar "acc")) (EVar "seen")) (EVar "sign")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refParseDigitStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Sign") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))))))))
(DFunDef false "refParseDigitStep" ((PVar "a") (PVar "n") (PVar "i") (PVar "acc") (PVar "_seen") (PVar "sign") (PVar "c")) (EIf (EApp (EVar "refIsDigit") (EVar "c")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48)))) (DoLet false false (PVar "limit") (EMatch (EVar "sign") (arm (PCon "Minus") () (EVar "intMinBound")) (arm (PCon "Plus") () (EBinOp "-" (ELit (LInt 0)) (EVar "intMaxBound"))))) (DoLet false false (PVar "multMin") (EBinOp "/" (EVar "limit") (ELit (LInt 10)))) (DoExpr (EIf (EBinOp "<" (EVar "acc") (EVar "multMin")) (EVar "None") (EBlock (DoLet false false (PVar "acc2") (EBinOp "*" (EVar "acc") (ELit (LInt 10)))) (DoExpr (EIf (EBinOp "<" (EVar "acc2") (EBinOp "+" (EVar "limit") (EVar "d"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "acc2") (EVar "d"))) (EVar "True")) (EVar "sign")))))))) (EVar "None")))
(DTypeSig false "refFinishInt" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Sign") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "refFinishInt" ((PVar "seen") (PVar "acc") (PVar "sign")) (EIf (EApp (EVar "not") (EVar "seen")) (EVar "None") (EMatch (EVar "sign") (arm (PCon "Minus") () (EApp (EVar "Some") (EVar "acc"))) (arm (PCon "Plus") () (EApp (EVar "Some") (EBinOp "-" (ELit (LInt 0)) (EVar "acc")))))))
(DTypeSig false "intTextEdges" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "intTextEdges" () (EListLit (ELit (LString "")) (ELit (LString "-")) (ELit (LString "+")) (ELit (LString "0")) (ELit (LString "-0")) (ELit (LString "+0")) (ELit (LString "007")) (ELit (LString "-7")) (ELit (LString "+7")) (ELit (LString "42")) (ELit (LString "12x")) (ELit (LString "x12")) (ELit (LString "--1")) (ELit (LString "+-1")) (ELit (LString "-+1")) (ELit (LString " 1")) (ELit (LString "1 ")) (ELit (LString "1é")) (ELit (LString "é1")) (ELit (LString "٣")) (ELit (LString "1\n")) (ELit (LString "00000000000000000000001")) (ELit (LString "4611686018427387903")) (ELit (LString "4611686018427387904")) (ELit (LString "-4611686018427387904")) (ELit (LString "-4611686018427387905")) (ELit (LString "461168601842738790")) (ELit (LString "-461168601842738790")) (ELit (LString "4611686018427387900")) (ELit (LString "9223372036854775807")) (ELit (LString "-9223372036854775808")) (ELit (LString "99999999999999999999")) (ELit (LString "-99999999999999999999")) (ELit (LString "1234567890"))))
(DTest false "Int.parse agrees with the Medaka reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs2") (EVar "refToInt")) (EVar "intTextEdges"))) (EApp (EApp (EVar "refPairs2") (EVar "Int.parse")) (EVar "intTextEdges"))))
(DTypeSig false "refPairs2" (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "refPairs2" ((PVar "f") (PVar "xs")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "xs")))
(DProp false "Int.parse reads back every decimal Int" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "Int.parse") (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "Some") (EVar "n"))))
(DTest false "groupThousands groups the digits in threes from the right" (EApp (EApp (EVar "expectEqual") (ELit (LString "1,234,567"))) (EApp (EVar "groupThousands") (ELit (LInt 1234567)))))
(DTest false "groupThousands leaves values under 1000 in magnitude unchanged" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "999")) (ELit (LString "-999")))) (EListLit (EApp (EVar "groupThousands") (ELit (LInt 0))) (EApp (EVar "groupThousands") (ELit (LInt 999))) (EApp (EVar "groupThousands") (EUnOp "-" (ELit (LInt 999)))))))
(DTest false "groupThousands keeps the minus sign in front of the groups" (EApp (EApp (EVar "expectEqual") (ELit (LString "-1,234,567"))) (EApp (EVar "groupThousands") (EUnOp "-" (ELit (LInt 1234567))))))
(DTest false "groupThousands puts a comma at each group boundary" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "1,000,000")) (ELit (LString "10,000")))) (EListLit (EApp (EVar "groupThousands") (ELit (LInt 1000000))) (EApp (EVar "groupThousands") (ELit (LInt 10000))))))
(DTest false "groupThousands writes the most negative Int from its digits" (EApp (EApp (EVar "expectEqual") (ELit (LString "-4,611,686,018,427,387,904"))) (EApp (EVar "groupThousands") (EVar "intMinBound"))))
(DTest false "Int.toStringRadix writes the digits of a value in the radix" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "ff")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 16))) (ELit (LInt 255)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-101")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 2))) (EUnOp "-" (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "z")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 36))) (ELit (LInt 35)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 10))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 2))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-1")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 36))) (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "Int.toStringRadix refuses a radix outside 2 to 36" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 1))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 37))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 0))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.toStringRadix") (EUnOp "-" (ELit (LInt 2)))) (ELit (LInt 5)))))))
(DTest false "Int.parseRadix reads either case of a letter digit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "FF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "ff")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "fF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 255))))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "-Ff")))))))
(DTest false "Int.parseRadix allows a negative zero and leading zeros" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "007")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 7))))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-007")))))))
(DTest false "Int.parseRadix refuses text that is not a plain signed number" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "+1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "0x1f")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "1_000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString " 1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "1 ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "--1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "é")))))))
(DTest false "Int.parseRadix refuses a digit outside the radix" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (ELit (LString "12")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "g")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "1a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 35)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "Z")))))))
(DTest false "Int.parseRadix refuses a radix outside 2 to 36" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 1))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 37))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 0))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (EUnOp "-" (ELit (LInt 10)))) (ELit (LString "0")))))))
(DTest false "the largest and smallest Int round-trip, and one past either is refused" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-4611686018427387905")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (EBinOp "++" (ELit (LString "1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 61))) (ELit (LString "0")))) (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "3fffffffffffffff")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "-4000000000000000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "4000000000000000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "-4000000000000001")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "z1ci99jj7473")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "-z1ci99jj7474")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "z1ci99jj7474")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "-z1ci99jj7475")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "99999999999999999999")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "zzzzzzzzzzzzzzzzzzzz")))))))
(DTest false "Int.toStringRadix writes the largest and smallest Int" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 10))) (EVar "intMaxBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 10))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 2))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-4000000000000000")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 16))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-z1ci99jj7474")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 36))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "z1ci99jj7473")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 36))) (EVar "intMaxBound"))))))
(DTypeSig false "roundTrips" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "roundTrips" ((PVar "radix") (PVar "n")) (EMatch (EApp (EApp (EVar "Int.toStringRadix") (EVar "radix")) (EVar "n")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EVar "eq") (EApp (EApp (EVar "Int.parseRadix") (EVar "radix")) (EVar "text"))) (EApp (EVar "Some") (EVar "n"))))))
(DProp false "Int.parseRadix reads back Int.toStringRadix in a radix drawn from 2 to 36" ((pp "r" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EApp (EApp (EVar "roundTrips") (EBinOp "+" (EApp (EApp (EVar "floorMod") (EVar "r")) (ELit (LInt 35))) (ELit (LInt 2)))) (EVar "n")))
(DTest false "every radix round-trips the extremes and zero" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "max")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (EVar "intMaxBound")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))) (ETuple (ELit (LString "min")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (EVar "intMinBound")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))) (ETuple (ELit (LString "zero")) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (ELit (LInt 0))))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))))))
# MARK
(DUse false (UseGroup ("int") ((mem "gcd" false) (mem "lcm" false) (mem "groupThousands" false) (mem "floorMod" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectTrue" false))))
(DProp false "gcd is commutative" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "gcd") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "gcd") (EVar "b")) (EVar "a"))))
(DProp false "gcd divides both arguments (when nonzero)" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "g") (EApp (EApp (EVar "gcd") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "||" (EApp (EApp (EMethodRef "eq") (EVar "g")) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EBinOp "%" (EVar "a") (EVar "g")) (ELit (LInt 0))) (EBinOp "==" (EBinOp "%" (EVar "b") (EVar "g")) (ELit (LInt 0))))))))
(DProp false "lcm is commutative" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "lcm") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "lcm") (EVar "b")) (EVar "a"))))
(DProp false "pow b 2 equals b * b" ((pp "b" (TyCon "Int"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "Int.pow") (EVar "b")) (ELit (LInt 2)))) (EBinOp "*" (EVar "b") (EVar "b"))))
(DProp false "pow b 1 equals b" ((pp "b" (TyCon "Int"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "Int.pow") (EVar "b")) (ELit (LInt 1)))) (EVar "b")))
(DProp false "pow b 0 equals 1" ((pp "b" (TyCon "Int"))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "Int.pow") (EVar "b")) (ELit (LInt 0)))) (ELit (LInt 1))))
(DTest false "Int.parse reads a signed decimal" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 42))) (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 7)))) (EApp (EVar "Some") (ELit (LInt 7))))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "42"))) (EApp (EVar "Int.parse") (ELit (LString "-7"))) (EApp (EVar "Int.parse") (ELit (LString "+7"))))))
(DTest false "Int.parse of an empty or sign-only string is None" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString ""))) (EApp (EVar "Int.parse") (ELit (LString "-"))) (EApp (EVar "Int.parse") (ELit (LString "+"))))))
(DTest false "Int.parse rejects trailing and leading junk" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "12x"))) (EApp (EVar "Int.parse") (ELit (LString "x12"))) (EApp (EVar "Int.parse") (ELit (LString "--1"))) (EApp (EVar "Int.parse") (ELit (LString " 1"))))))
(DTest false "Int.parse rejects a non-ASCII digit" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "1é"))) (EApp (EVar "Int.parse") (ELit (LString "٣"))))))
(DTest false "Int.parse accepts leading zeros and negative zero" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 7))) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 0))))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "007"))) (EApp (EVar "Int.parse") (ELit (LString "-0"))) (EApp (EVar "Int.parse") (ELit (LString "+0"))))))
(DTest false "Int.parse holds the Int bounds" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 4611686018427387903))) (EApp (EVar "Some") (ELit (LInt -4611686018427387904))))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "4611686018427387903"))) (EApp (EVar "Int.parse") (ELit (LString "-4611686018427387904"))))))
(DTest false "Int.parse rejects one past either Int bound" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "4611686018427387904"))) (EApp (EVar "Int.parse") (ELit (LString "-4611686018427387905"))))))
(DTest false "Int.parse rejects a value far outside the Int range" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "None") (EVar "None"))) (ETuple (EApp (EVar "Int.parse") (ELit (LString "99999999999999999999"))) (EApp (EVar "Int.parse") (ELit (LString "-99999999999999999999"))) (EApp (EVar "Int.parse") (ELit (LString "9223372036854775807"))))))
(DTypeSig false "refIsDigit" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "refIsDigit" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9")))))
(DTypeSig false "refToInt" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "refToInt" ((PVar "s")) (EBlock (DoLet false false (PVar "a") (EApp (EVar "stringToChars") (EVar "s"))) (DoExpr (EApp (EApp (EVar "refParseInt") (EVar "a")) (EApp (EVar "arrayLength") (EVar "a"))))))
(DData Private "Sign" () ((variant "Plus" (ConPos)) (variant "Minus" (ConPos))) ())
(DTypeSig false "refParseInt" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int")))))
(DFunDef false "refParseInt" ((PVar "a") (PVar "n")) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "None") (EApp (EApp (EApp (EVar "refParseSign") (EVar "a")) (EVar "n")) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "a")))))
(DTypeSig false "refParseSign" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "refParseSign" ((PVar "a") (PVar "n") (PVar "c")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "-"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "False")) (EVar "Minus")) (EIf (EBinOp "==" (EVar "c") (ELit (LChar "+"))) (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 1))) (ELit (LInt 0))) (EVar "False")) (EVar "Plus")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (ELit (LInt 0))) (ELit (LInt 0))) (EVar "False")) (EVar "Plus")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "refParseDigits" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Sign") (TyApp (TyCon "Option") (TyCon "Int")))))))))
(DFunDef false "refParseDigits" ((PVar "a") (PVar "n") (PVar "i") (PVar "acc") (PVar "seen") (PVar "sign")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EApp (EApp (EApp (EVar "refFinishInt") (EVar "seen")) (EVar "acc")) (EVar "sign")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigitStep") (EVar "a")) (EVar "n")) (EVar "i")) (EVar "acc")) (EVar "seen")) (EVar "sign")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refParseDigitStep" (TyFun (TyApp (TyCon "Array") (TyCon "Char")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyCon "Sign") (TyFun (TyCon "Char") (TyApp (TyCon "Option") (TyCon "Int"))))))))))
(DFunDef false "refParseDigitStep" ((PVar "a") (PVar "n") (PVar "i") (PVar "acc") (PVar "_seen") (PVar "sign") (PVar "c")) (EIf (EApp (EVar "refIsDigit") (EVar "c")) (EBlock (DoLet false false (PVar "d") (EBinOp "-" (EApp (EVar "charCode") (EVar "c")) (ELit (LInt 48)))) (DoLet false false (PVar "limit") (EMatch (EVar "sign") (arm (PCon "Minus") () (EVar "intMinBound")) (arm (PCon "Plus") () (EBinOp "-" (ELit (LInt 0)) (EVar "intMaxBound"))))) (DoLet false false (PVar "multMin") (EBinOp "/" (EVar "limit") (ELit (LInt 10)))) (DoExpr (EIf (EBinOp "<" (EVar "acc") (EVar "multMin")) (EVar "None") (EBlock (DoLet false false (PVar "acc2") (EBinOp "*" (EVar "acc") (ELit (LInt 10)))) (DoExpr (EIf (EBinOp "<" (EVar "acc2") (EBinOp "+" (EVar "limit") (EVar "d"))) (EVar "None") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "refParseDigits") (EVar "a")) (EVar "n")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "-" (EVar "acc2") (EVar "d"))) (EVar "True")) (EVar "sign")))))))) (EVar "None")))
(DTypeSig false "refFinishInt" (TyFun (TyCon "Bool") (TyFun (TyCon "Int") (TyFun (TyCon "Sign") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "refFinishInt" ((PVar "seen") (PVar "acc") (PVar "sign")) (EIf (EApp (EVar "not") (EVar "seen")) (EVar "None") (EMatch (EVar "sign") (arm (PCon "Minus") () (EApp (EVar "Some") (EVar "acc"))) (arm (PCon "Plus") () (EApp (EVar "Some") (EBinOp "-" (ELit (LInt 0)) (EVar "acc")))))))
(DTypeSig false "intTextEdges" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "intTextEdges" () (EListLit (ELit (LString "")) (ELit (LString "-")) (ELit (LString "+")) (ELit (LString "0")) (ELit (LString "-0")) (ELit (LString "+0")) (ELit (LString "007")) (ELit (LString "-7")) (ELit (LString "+7")) (ELit (LString "42")) (ELit (LString "12x")) (ELit (LString "x12")) (ELit (LString "--1")) (ELit (LString "+-1")) (ELit (LString "-+1")) (ELit (LString " 1")) (ELit (LString "1 ")) (ELit (LString "1é")) (ELit (LString "é1")) (ELit (LString "٣")) (ELit (LString "1\n")) (ELit (LString "00000000000000000000001")) (ELit (LString "4611686018427387903")) (ELit (LString "4611686018427387904")) (ELit (LString "-4611686018427387904")) (ELit (LString "-4611686018427387905")) (ELit (LString "461168601842738790")) (ELit (LString "-461168601842738790")) (ELit (LString "4611686018427387900")) (ELit (LString "9223372036854775807")) (ELit (LString "-9223372036854775808")) (ELit (LString "99999999999999999999")) (ELit (LString "-99999999999999999999")) (ELit (LString "1234567890"))))
(DTest false "Int.parse agrees with the Medaka reference on edge inputs" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "refPairs2") (EVar "refToInt")) (EVar "intTextEdges"))) (EApp (EApp (EVar "refPairs2") (EVar "Int.parse")) (EVar "intTextEdges"))))
(DTypeSig false "refPairs2" (TyFun (TyFun (TyCon "String") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "refPairs2" ((PVar "f") (PVar "xs")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "xs")))
(DProp false "Int.parse reads back every decimal Int" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "Int.parse") (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "Some") (EVar "n"))))
(DTest false "groupThousands groups the digits in threes from the right" (EApp (EApp (EVar "expectEqual") (ELit (LString "1,234,567"))) (EApp (EVar "groupThousands") (ELit (LInt 1234567)))))
(DTest false "groupThousands leaves values under 1000 in magnitude unchanged" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "0")) (ELit (LString "999")) (ELit (LString "-999")))) (EListLit (EApp (EVar "groupThousands") (ELit (LInt 0))) (EApp (EVar "groupThousands") (ELit (LInt 999))) (EApp (EVar "groupThousands") (EUnOp "-" (ELit (LInt 999)))))))
(DTest false "groupThousands keeps the minus sign in front of the groups" (EApp (EApp (EVar "expectEqual") (ELit (LString "-1,234,567"))) (EApp (EVar "groupThousands") (EUnOp "-" (ELit (LInt 1234567))))))
(DTest false "groupThousands puts a comma at each group boundary" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "1,000,000")) (ELit (LString "10,000")))) (EListLit (EApp (EVar "groupThousands") (ELit (LInt 1000000))) (EApp (EVar "groupThousands") (ELit (LInt 10000))))))
(DTest false "groupThousands writes the most negative Int from its digits" (EApp (EApp (EVar "expectEqual") (ELit (LString "-4,611,686,018,427,387,904"))) (EApp (EVar "groupThousands") (EVar "intMinBound"))))
(DTest false "Int.toStringRadix writes the digits of a value in the radix" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "ff")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 16))) (ELit (LInt 255)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-101")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 2))) (EUnOp "-" (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "z")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 36))) (ELit (LInt 35)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 10))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 2))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-1")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 36))) (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "Int.toStringRadix refuses a radix outside 2 to 36" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 1))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 37))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 0))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.toStringRadix") (EUnOp "-" (ELit (LInt 2)))) (ELit (LInt 5)))))))
(DTest false "Int.parseRadix reads either case of a letter digit" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "FF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "ff")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 255)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "fF")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 255))))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "-Ff")))))))
(DTest false "Int.parseRadix allows a negative zero and leading zeros" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-0")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "007")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 7))))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-007")))))))
(DTest false "Int.parseRadix refuses text that is not a plain signed number" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "+1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "0x1f")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "1_000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString " 1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "1 ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "--1")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "é")))))))
(DTest false "Int.parseRadix refuses a digit outside the radix" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (ELit (LString "12")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "g")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "1a")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 35)))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "Z")))))))
(DTest false "Int.parseRadix refuses a radix outside 2 to 36" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 1))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 37))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 0))) (ELit (LString "0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (EUnOp "-" (ELit (LInt 10)))) (ELit (LString "0")))))))
(DTest false "the largest and smallest Int round-trip, and one past either is refused" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "4611686018427387904")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "-4611686018427387905")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (EBinOp "++" (ELit (LString "1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 2))) (EBinOp "++" (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 61))) (ELit (LString "0")))) (ELit (LString "1"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "3fffffffffffffff")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "-4000000000000000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "4000000000000000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 16))) (ELit (LString "-4000000000000001")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMaxBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "z1ci99jj7473")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "intMinBound"))) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "-z1ci99jj7474")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "z1ci99jj7474")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "-z1ci99jj7475")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 10))) (ELit (LString "99999999999999999999")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "Int.parseRadix") (ELit (LInt 36))) (ELit (LString "zzzzzzzzzzzzzzzzzzzz")))))))
(DTest false "Int.toStringRadix writes the largest and smallest Int" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "4611686018427387903")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 10))) (EVar "intMaxBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-4611686018427387904")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 10))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "++" (ELit (LString "-1")) (EApp (EApp (EVar "repeat") (ELit (LInt 62))) (ELit (LString "0")))))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 2))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-4000000000000000")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 16))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-z1ci99jj7474")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 36))) (EVar "intMinBound"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "z1ci99jj7473")))) (EApp (EApp (EVar "Int.toStringRadix") (ELit (LInt 36))) (EVar "intMaxBound"))))))
(DTypeSig false "roundTrips" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool"))))
(DFunDef false "roundTrips" ((PVar "radix") (PVar "n")) (EMatch (EApp (EApp (EVar "Int.toStringRadix") (EVar "radix")) (EVar "n")) (arm (PCon "None") () (EVar "False")) (arm (PCon "Some" (PVar "text")) () (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "Int.parseRadix") (EVar "radix")) (EVar "text"))) (EApp (EVar "Some") (EVar "n"))))))
(DProp false "Int.parseRadix reads back Int.toStringRadix in a radix drawn from 2 to 36" ((pp "r" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EApp (EApp (EVar "roundTrips") (EBinOp "+" (EApp (EApp (EVar "floorMod") (EVar "r")) (ELit (LInt 35))) (ELit (LInt 2)))) (EVar "n")))
(DTest false "every radix round-trips the extremes and zero" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "max")) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (EVar "intMaxBound")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))) (ETuple (ELit (LString "min")) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (EVar "intMinBound")))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))) (ETuple (ELit (LString "zero")) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "r")) (EApp (EApp (EVar "roundTrips") (EVar "r")) (ELit (LInt 0))))) (ERangeList (ELit (LInt 2)) (ELit (LInt 36)) true)))))))
