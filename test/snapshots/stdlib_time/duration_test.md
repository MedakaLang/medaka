# META
source_lines=180
stages=DESUGAR,MARK
# SOURCE
-- Tests for the arithmetic, the conversions and the instances of `Duration`
-- in `stdlib/time/duration.mdk`.

import time.duration.{
  add,
  days,
  hours,
  micros,
  millis,
  minutes,
  nanos,
  negate,
  scale,
  seconds,
  sub,
  toDays,
  toHours,
  toMicros,
  toMillis,
  toMinutes,
  toNanos,
  toSeconds,
  toSecondsFloat,
}
import test.{expectAll, expectEqual, expectWithin}

-- # Conversions

-- LAW: the five `Duration` constructors and the five projections are inverse
-- at their own unit, and each projection truncates toward zero.
prop "Duration projections invert their constructors" (n : Int) =
  let k = (if n < 0 then 0 - n else n) % 100000
  toMillis (millis k) == k
    && toSeconds (seconds k) == k
    && toMinutes (minutes k) == k
    && toHours (hours k) == k
    && toDays (days k) == k

prop "Duration projections are the coarser unit's floor" (n : Int) =
  let k = (if n < 0 then 0 - n else n) % 100000000
  let d = millis k
  toSeconds d == toMillis d / 1000
    && toMinutes d == toSeconds d / 60
    && toHours d == toMinutes d / 60
    && toDays d == toHours d / 24

-- # Order and display

-- LAW: derived `Ord Duration` must agree with `toMillis` ordering, and must
-- be consistent with `Eq`.
prop "Ord Duration agrees with toMillis" (a : Int) (b : Int) =
  compare (millis a) (millis b) == compare a b
    && millis a == millis b == (a == b)

-- LAW: `Display Duration` renders the millisecond count, so it round-trips
-- through `toMillis`.
prop "Display Duration renders the millisecond count" (n : Int) =
  display (millis n) == intToString n ++ "ms"

-- # Arithmetic

prop "negate is an involution" (n : Int) =
  negate (negate (millis n)) == millis n

prop "a duration plus its negation is zero" (n : Int) =
  add (millis n) (negate (millis n)) == millis 0

prop "scale 1 is the identity" (n : Int) = scale 1 (millis n) == millis n

prop "scale (0 - 1) is negate" (n : Int) =
  scale (0 - 1) (millis n) == negate (millis n)

-- # Semigroup and Monoid

-- LAW: `Semigroup`/`Monoid Duration`: associativity plus a two-sided
-- identity.  These are the laws that license the instances at all.
prop "Semigroup Duration is associative" (a : Int) (b : Int) (c : Int) =
  let l = append (append (millis a) (millis b)) (millis c)
  let r = append (millis a) (append (millis b) (millis c))
  l == r

prop "Monoid Duration: empty is a two-sided identity" (n : Int) =
  let d = millis n
  append d empty == d && append empty d == d

-- # Nanoseconds

-- A generated Int reduced to a count of nanoseconds that spans several
-- seconds on each side of zero.
someNanos : Int -> Int
someNanos n = n % 5000000000

test "each unit is a thousand of the next finer one" = expectAll [
  expectEqual (nanos 1000) (micros 1),
  expectEqual (micros 1000) (millis 1),
  expectEqual (millis 1000) (seconds 1),
  expectEqual (nanos 1000000000) (seconds 1),
  expectEqual (nanos (-1000000000)) (seconds (-1)),
]

prop "toNanos inverts nanos and toMicros inverts micros" (n : Int) =
  toNanos (nanos (someNanos n)) == someNanos n
    && toMicros (micros (someNanos n)) == someNanos n

prop "the coarser projections divide the nanosecond count towards zero" (n : Int) =
  let k = someNanos n
  let d = nanos k
  toMicros d == k / 1000
    && toMillis d == k / 1000000
    && toSeconds d == k / 1000000000

test "the projections round a negative duration towards zero" = expectAll [
  expectEqual (-1) (toMicros (nanos (-1500))),
  expectEqual (-1) (toMillis (micros (-1500))),
  expectEqual (-1) (toSeconds (millis (-1500))),
  expectEqual 0 (toSeconds (nanos (-1))),
  expectEqual 0 (toMillis (nanos (-999999))),
  expectEqual (-2) (toSeconds (seconds (-2))),
  expectEqual (-1) (toMinutes (seconds (-119))),
]

prop "add, sub, negate and scale agree with the nanosecond count" (a : Int) (b : Int) (k : Int) =
  let x = someNanos a
  let y = someNanos b
  let m = k % 1000
  toNanos (add (nanos x) (nanos y)) == x + y
    && toNanos (sub (nanos x) (nanos y)) == x - y
    && toNanos (negate (nanos x)) == 0 - x
    && toNanos (scale m (nanos x)) == m * x

prop "Ord Duration agrees with the nanosecond count" (a : Int) (b : Int) =
  compare (nanos (someNanos a)) (nanos (someNanos b))
      == compare (someNanos a) (someNanos b)
    && nanos (someNanos a)
      == nanos (someNanos b)
      == (someNanos a == someNanos b)

test "a duration holds more than one Int of nanoseconds" = expectAll [
  expectEqual 4000000000000000000 (toSeconds (seconds 4000000000000000000)),
  expectEqual
    (add (seconds 4000000000000000000) (nanos 5))
    (add (nanos 5) (seconds 4000000000000000000)),
  expectEqual 3650000000 (toDays (add (days 3650000000) (nanos 1))),
  expectEqual (seconds 1000000000) (scale 2000000000 (nanos 500000000)),
  expectEqual (seconds 3000000000) (scale 3000000000 (seconds 1)),
  expectEqual (-4500000000) (toNanos (scale (-3) (nanos 1500000000))),
  expectEqual (nanos (-3000000001)) (scale (-3000000001) (nanos 1)),
]

test "toSecondsFloat reads the fraction" = expectAll [
  expectWithin 1.5 (toSecondsFloat (millis 1500)) 1e-12,
  expectWithin (-1.5) (toSecondsFloat (millis (-1500))) 1e-12,
  expectWithin 1e-09 (toSecondsFloat (nanos 1)) 1e-12,
  expectWithin (-0.00025) (toSecondsFloat (micros (-250))) 1e-12,
  expectWithin 0.0 (toSecondsFloat (seconds 0)) 1e-12,
]

test "display writes whole milliseconds, with a fraction for a finer part" = expectAll
  [
    expectEqual "0ms" (display (seconds 0)),
    expectEqual "1500ms" (display (millis 1500)),
    expectEqual "-1500ms" (display (millis (-1500))),
    expectEqual "-500ms" (display (millis (-500))),
    expectEqual "1000ms" (display (seconds 1)),
    expectEqual "0.25ms" (display (micros 250)),
    expectEqual "-0.25ms" (display (micros (-250))),
    expectEqual "0.000001ms" (display (nanos 1)),
    expectEqual "-0.000001ms" (display (nanos (-1))),
    expectEqual "1.000001ms" (display (nanos 1000001)),
    expectEqual "1000.5ms" (display (micros 1000500)),
    expectEqual "-1000.5ms" (display (micros (-1000500))),
    expectEqual
      "4000000000000000000000ms"
      (display (seconds 4000000000000000000)),
  ]

test "debug is Duration and the display text" = expectAll [
  expectEqual "Duration 1500ms" (debug (millis 1500)),
  expectEqual "Duration -0.25ms" (debug (micros (-250))),
]
# DESUGAR
(DUse false (UseGroup ("time" "duration") ((mem "add" false) (mem "days" false) (mem "hours" false) (mem "micros" false) (mem "millis" false) (mem "minutes" false) (mem "nanos" false) (mem "negate" false) (mem "scale" false) (mem "seconds" false) (mem "sub" false) (mem "toDays" false) (mem "toHours" false) (mem "toMicros" false) (mem "toMillis" false) (mem "toMinutes" false) (mem "toNanos" false) (mem "toSeconds" false) (mem "toSecondsFloat" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectWithin" false))))
(DProp false "Duration projections invert their constructors" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")) (ELit (LInt 100000)))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toMillis") (EApp (EVar "millis") (EVar "k"))) (EVar "k")) (EBinOp "==" (EApp (EVar "toSeconds") (EApp (EVar "seconds") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toMinutes") (EApp (EVar "minutes") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toHours") (EApp (EVar "hours") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toDays") (EApp (EVar "days") (EVar "k"))) (EVar "k"))))))
(DProp false "Duration projections are the coarser unit's floor" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")) (ELit (LInt 100000000)))) (DoLet false false (PVar "d") (EApp (EVar "millis") (EVar "k"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toSeconds") (EVar "d")) (EBinOp "/" (EApp (EVar "toMillis") (EVar "d")) (ELit (LInt 1000)))) (EBinOp "==" (EApp (EVar "toMinutes") (EVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 60))))) (EBinOp "==" (EApp (EVar "toHours") (EVar "d")) (EBinOp "/" (EApp (EVar "toMinutes") (EVar "d")) (ELit (LInt 60))))) (EBinOp "==" (EApp (EVar "toDays") (EVar "d")) (EBinOp "/" (EApp (EVar "toHours") (EVar "d")) (ELit (LInt 24))))))))
(DProp false "Ord Duration agrees with toMillis" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "compare") (EApp (EVar "millis") (EVar "a"))) (EApp (EVar "millis") (EVar "b"))) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))) (EBinOp "==" (EBinOp "==" (EApp (EVar "millis") (EVar "a")) (EApp (EVar "millis") (EVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DProp false "Display Duration renders the millisecond count" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "display") (EApp (EVar "millis") (EVar "n"))) (EBinOp "++" (EApp (EVar "intToString") (EVar "n")) (ELit (LString "ms")))))
(DProp false "negate is an involution" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "negate") (EApp (EVar "negate") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "a duration plus its negation is zero" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "add") (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "negate") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (ELit (LInt 0)))))
(DProp false "scale 1 is the identity" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scale") (ELit (LInt 1))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "scale (0 - 1) is negate" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scale") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "negate") (EApp (EVar "millis") (EVar "n")))))
(DProp false "Semigroup Duration is associative" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "c" (TyCon "Int"))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "append") (EApp (EApp (EVar "append") (EApp (EVar "millis") (EVar "a"))) (EApp (EVar "millis") (EVar "b")))) (EApp (EVar "millis") (EVar "c")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "append") (EApp (EVar "millis") (EVar "a"))) (EApp (EApp (EVar "append") (EApp (EVar "millis") (EVar "b"))) (EApp (EVar "millis") (EVar "c"))))) (DoExpr (EBinOp "==" (EVar "l") (EVar "r")))))
(DProp false "Monoid Duration: empty is a two-sided identity" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "millis") (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "append") (EVar "d")) (EVar "empty")) (EVar "d")) (EBinOp "==" (EApp (EApp (EVar "append") (EVar "empty")) (EVar "d")) (EVar "d"))))))
(DTypeSig false "someNanos" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "someNanos" ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 5000000000))))
(DTest false "each unit is a thousand of the next finer one" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "nanos") (ELit (LInt 1000)))) (EApp (EVar "micros") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "micros") (ELit (LInt 1000)))) (EApp (EVar "millis") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 1000)))) (EApp (EVar "seconds") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "nanos") (ELit (LInt 1000000000)))) (EApp (EVar "seconds") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1000000000))))) (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 1))))))))
(DProp false "toNanos inverts nanos and toMicros inverts micros" ((pp "n" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "toNanos") (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "n")))) (EApp (EVar "someNanos") (EVar "n"))) (EBinOp "==" (EApp (EVar "toMicros") (EApp (EVar "micros") (EApp (EVar "someNanos") (EVar "n")))) (EApp (EVar "someNanos") (EVar "n")))))
(DProp false "the coarser projections divide the nanosecond count towards zero" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "someNanos") (EVar "n"))) (DoLet false false (PVar "d") (EApp (EVar "nanos") (EVar "k"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toMicros") (EVar "d")) (EBinOp "/" (EVar "k") (ELit (LInt 1000)))) (EBinOp "==" (EApp (EVar "toMillis") (EVar "d")) (EBinOp "/" (EVar "k") (ELit (LInt 1000000))))) (EBinOp "==" (EApp (EVar "toSeconds") (EVar "d")) (EBinOp "/" (EVar "k") (ELit (LInt 1000000000))))))))
(DTest false "the projections round a negative duration towards zero" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "toMicros") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1500)))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "toMillis") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 1500)))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "toSeconds") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1500)))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "toSeconds") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "toMillis") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 999999)))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 2)))) (EApp (EVar "toSeconds") (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "toMinutes") (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 119)))))))))
(DProp false "add, sub, negate and scale agree with the nanosecond count" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EVar "someNanos") (EVar "a"))) (DoLet false false (PVar "y") (EApp (EVar "someNanos") (EVar "b"))) (DoLet false false (PVar "m") (EBinOp "%" (EVar "k") (ELit (LInt 1000)))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toNanos") (EApp (EApp (EVar "add") (EApp (EVar "nanos") (EVar "x"))) (EApp (EVar "nanos") (EVar "y")))) (EBinOp "+" (EVar "x") (EVar "y"))) (EBinOp "==" (EApp (EVar "toNanos") (EApp (EApp (EVar "sub") (EApp (EVar "nanos") (EVar "x"))) (EApp (EVar "nanos") (EVar "y")))) (EBinOp "-" (EVar "x") (EVar "y")))) (EBinOp "==" (EApp (EVar "toNanos") (EApp (EVar "negate") (EApp (EVar "nanos") (EVar "x")))) (EBinOp "-" (ELit (LInt 0)) (EVar "x")))) (EBinOp "==" (EApp (EVar "toNanos") (EApp (EApp (EVar "scale") (EVar "m")) (EApp (EVar "nanos") (EVar "x")))) (EBinOp "*" (EVar "m") (EVar "x")))))))
(DProp false "Ord Duration agrees with the nanosecond count" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "compare") (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "a")))) (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "b")))) (EApp (EApp (EVar "compare") (EApp (EVar "someNanos") (EVar "a"))) (EApp (EVar "someNanos") (EVar "b")))) (EBinOp "==" (EBinOp "==" (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "a"))) (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "b")))) (EBinOp "==" (EApp (EVar "someNanos") (EVar "a")) (EApp (EVar "someNanos") (EVar "b"))))))
(DTest false "a duration holds more than one Int of nanoseconds" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 4000000000000000000))) (EApp (EVar "toSeconds") (EApp (EVar "seconds") (ELit (LInt 4000000000000000000))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "add") (EApp (EVar "seconds") (ELit (LInt 4000000000000000000)))) (EApp (EVar "nanos") (ELit (LInt 5))))) (EApp (EApp (EVar "add") (EApp (EVar "nanos") (ELit (LInt 5)))) (EApp (EVar "seconds") (ELit (LInt 4000000000000000000))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3650000000))) (EApp (EVar "toDays") (EApp (EApp (EVar "add") (EApp (EVar "days") (ELit (LInt 3650000000)))) (EApp (EVar "nanos") (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "seconds") (ELit (LInt 1000000000)))) (EApp (EApp (EVar "scale") (ELit (LInt 2000000000))) (EApp (EVar "nanos") (ELit (LInt 500000000))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "seconds") (ELit (LInt 3000000000)))) (EApp (EApp (EVar "scale") (ELit (LInt 3000000000))) (EApp (EVar "seconds") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 4500000000)))) (EApp (EVar "toNanos") (EApp (EApp (EVar "scale") (EUnOp "-" (ELit (LInt 3)))) (EApp (EVar "nanos") (ELit (LInt 1500000000)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 3000000001))))) (EApp (EApp (EVar "scale") (EUnOp "-" (ELit (LInt 3000000001)))) (EApp (EVar "nanos") (ELit (LInt 1))))))))
(DTest false "toSecondsFloat reads the fraction" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1.5))) (EApp (EVar "toSecondsFloat") (EApp (EVar "millis") (ELit (LInt 1500))))) (ELit (LFloat 1e-12))) (EApp (EApp (EApp (EVar "expectWithin") (EUnOp "-" (ELit (LFloat 1.5)))) (EApp (EVar "toSecondsFloat") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1500)))))) (ELit (LFloat 1e-12))) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1e-09))) (EApp (EVar "toSecondsFloat") (EApp (EVar "nanos") (ELit (LInt 1))))) (ELit (LFloat 1e-12))) (EApp (EApp (EApp (EVar "expectWithin") (EUnOp "-" (ELit (LFloat 0.00025)))) (EApp (EVar "toSecondsFloat") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 250)))))) (ELit (LFloat 1e-12))) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 0.0))) (EApp (EVar "toSecondsFloat") (EApp (EVar "seconds") (ELit (LInt 0))))) (ELit (LFloat 1e-12))))))
(DTest false "display writes whole milliseconds, with a fraction for a finer part" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "0ms"))) (EApp (EVar "display") (EApp (EVar "seconds") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1500ms"))) (EApp (EVar "display") (EApp (EVar "millis") (ELit (LInt 1500))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-1500ms"))) (EApp (EVar "display") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1500)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-500ms"))) (EApp (EVar "display") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 500)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1000ms"))) (EApp (EVar "display") (EApp (EVar "seconds") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "0.25ms"))) (EApp (EVar "display") (EApp (EVar "micros") (ELit (LInt 250))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-0.25ms"))) (EApp (EVar "display") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 250)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "0.000001ms"))) (EApp (EVar "display") (EApp (EVar "nanos") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-0.000001ms"))) (EApp (EVar "display") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1.000001ms"))) (EApp (EVar "display") (EApp (EVar "nanos") (ELit (LInt 1000001))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1000.5ms"))) (EApp (EVar "display") (EApp (EVar "micros") (ELit (LInt 1000500))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-1000.5ms"))) (EApp (EVar "display") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 1000500)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "4000000000000000000000ms"))) (EApp (EVar "display") (EApp (EVar "seconds") (ELit (LInt 4000000000000000000))))))))
(DTest false "debug is Duration and the display text" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Duration 1500ms"))) (EApp (EVar "debug") (EApp (EVar "millis") (ELit (LInt 1500))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Duration -0.25ms"))) (EApp (EVar "debug") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 250)))))))))
# MARK
(DUse false (UseGroup ("time" "duration") ((mem "add" false) (mem "days" false) (mem "hours" false) (mem "micros" false) (mem "millis" false) (mem "minutes" false) (mem "nanos" false) (mem "negate" false) (mem "scale" false) (mem "seconds" false) (mem "sub" false) (mem "toDays" false) (mem "toHours" false) (mem "toMicros" false) (mem "toMillis" false) (mem "toMinutes" false) (mem "toNanos" false) (mem "toSeconds" false) (mem "toSecondsFloat" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectWithin" false))))
(DProp false "Duration projections invert their constructors" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")) (ELit (LInt 100000)))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toMillis") (EApp (EVar "millis") (EVar "k"))) (EVar "k")) (EBinOp "==" (EApp (EVar "toSeconds") (EApp (EVar "seconds") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toMinutes") (EApp (EVar "minutes") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toHours") (EApp (EVar "hours") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toDays") (EApp (EVar "days") (EVar "k"))) (EVar "k"))))))
(DProp false "Duration projections are the coarser unit's floor" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")) (ELit (LInt 100000000)))) (DoLet false false (PVar "d") (EApp (EVar "millis") (EVar "k"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toSeconds") (EVar "d")) (EBinOp "/" (EApp (EVar "toMillis") (EVar "d")) (ELit (LInt 1000)))) (EBinOp "==" (EApp (EVar "toMinutes") (EVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 60))))) (EBinOp "==" (EApp (EVar "toHours") (EVar "d")) (EBinOp "/" (EApp (EVar "toMinutes") (EVar "d")) (ELit (LInt 60))))) (EBinOp "==" (EApp (EVar "toDays") (EVar "d")) (EBinOp "/" (EApp (EVar "toHours") (EVar "d")) (ELit (LInt 24))))))))
(DProp false "Ord Duration agrees with toMillis" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EApp (EVar "millis") (EVar "a"))) (EApp (EVar "millis") (EVar "b"))) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))) (EBinOp "==" (EBinOp "==" (EApp (EVar "millis") (EVar "a")) (EApp (EVar "millis") (EVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DProp false "Display Duration renders the millisecond count" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EMethodRef "display") (EApp (EVar "millis") (EVar "n"))) (EBinOp "++" (EApp (EVar "intToString") (EVar "n")) (ELit (LString "ms")))))
(DProp false "negate is an involution" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EMethodRef "negate") (EApp (EMethodRef "negate") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "a duration plus its negation is zero" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EMethodRef "add") (EApp (EVar "millis") (EVar "n"))) (EApp (EMethodRef "negate") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (ELit (LInt 0)))))
(DProp false "scale 1 is the identity" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scale") (ELit (LInt 1))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "scale (0 - 1) is negate" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scale") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "millis") (EVar "n"))) (EApp (EMethodRef "negate") (EApp (EVar "millis") (EVar "n")))))
(DProp false "Semigroup Duration is associative" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "c" (TyCon "Int"))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EMethodRef "append") (EApp (EApp (EMethodRef "append") (EApp (EVar "millis") (EVar "a"))) (EApp (EVar "millis") (EVar "b")))) (EApp (EVar "millis") (EVar "c")))) (DoLet false false (PVar "r") (EApp (EApp (EMethodRef "append") (EApp (EVar "millis") (EVar "a"))) (EApp (EApp (EMethodRef "append") (EApp (EVar "millis") (EVar "b"))) (EApp (EVar "millis") (EVar "c"))))) (DoExpr (EBinOp "==" (EVar "l") (EVar "r")))))
(DProp false "Monoid Duration: empty is a two-sided identity" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "millis") (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "append") (EVar "d")) (EMethodRef "empty")) (EVar "d")) (EBinOp "==" (EApp (EApp (EMethodRef "append") (EMethodRef "empty")) (EVar "d")) (EVar "d"))))))
(DTypeSig false "someNanos" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "someNanos" ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 5000000000))))
(DTest false "each unit is a thousand of the next finer one" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "nanos") (ELit (LInt 1000)))) (EApp (EVar "micros") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "micros") (ELit (LInt 1000)))) (EApp (EVar "millis") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 1000)))) (EApp (EVar "seconds") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "nanos") (ELit (LInt 1000000000)))) (EApp (EVar "seconds") (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1000000000))))) (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 1))))))))
(DProp false "toNanos inverts nanos and toMicros inverts micros" ((pp "n" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "toNanos") (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "n")))) (EApp (EVar "someNanos") (EVar "n"))) (EBinOp "==" (EApp (EVar "toMicros") (EApp (EVar "micros") (EApp (EVar "someNanos") (EVar "n")))) (EApp (EVar "someNanos") (EVar "n")))))
(DProp false "the coarser projections divide the nanosecond count towards zero" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EApp (EVar "someNanos") (EVar "n"))) (DoLet false false (PVar "d") (EApp (EVar "nanos") (EVar "k"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toMicros") (EVar "d")) (EBinOp "/" (EVar "k") (ELit (LInt 1000)))) (EBinOp "==" (EApp (EVar "toMillis") (EVar "d")) (EBinOp "/" (EVar "k") (ELit (LInt 1000000))))) (EBinOp "==" (EApp (EVar "toSeconds") (EVar "d")) (EBinOp "/" (EVar "k") (ELit (LInt 1000000000))))))))
(DTest false "the projections round a negative duration towards zero" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "toMicros") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1500)))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "toMillis") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 1500)))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "toSeconds") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1500)))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "toSeconds") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "toMillis") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 999999)))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 2)))) (EApp (EVar "toSeconds") (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "toMinutes") (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 119)))))))))
(DProp false "add, sub, negate and scale agree with the nanosecond count" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EVar "someNanos") (EVar "a"))) (DoLet false false (PVar "y") (EApp (EVar "someNanos") (EVar "b"))) (DoLet false false (PVar "m") (EBinOp "%" (EVar "k") (ELit (LInt 1000)))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toNanos") (EApp (EApp (EMethodRef "add") (EApp (EVar "nanos") (EVar "x"))) (EApp (EVar "nanos") (EVar "y")))) (EBinOp "+" (EVar "x") (EVar "y"))) (EBinOp "==" (EApp (EVar "toNanos") (EApp (EApp (EMethodRef "sub") (EApp (EVar "nanos") (EVar "x"))) (EApp (EVar "nanos") (EVar "y")))) (EBinOp "-" (EVar "x") (EVar "y")))) (EBinOp "==" (EApp (EVar "toNanos") (EApp (EMethodRef "negate") (EApp (EVar "nanos") (EVar "x")))) (EBinOp "-" (ELit (LInt 0)) (EVar "x")))) (EBinOp "==" (EApp (EVar "toNanos") (EApp (EApp (EVar "scale") (EVar "m")) (EApp (EVar "nanos") (EVar "x")))) (EBinOp "*" (EVar "m") (EVar "x")))))))
(DProp false "Ord Duration agrees with the nanosecond count" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "a")))) (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "b")))) (EApp (EApp (EMethodRef "compare") (EApp (EVar "someNanos") (EVar "a"))) (EApp (EVar "someNanos") (EVar "b")))) (EBinOp "==" (EBinOp "==" (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "a"))) (EApp (EVar "nanos") (EApp (EVar "someNanos") (EVar "b")))) (EBinOp "==" (EApp (EVar "someNanos") (EVar "a")) (EApp (EVar "someNanos") (EVar "b"))))))
(DTest false "a duration holds more than one Int of nanoseconds" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 4000000000000000000))) (EApp (EVar "toSeconds") (EApp (EVar "seconds") (ELit (LInt 4000000000000000000))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "add") (EApp (EVar "seconds") (ELit (LInt 4000000000000000000)))) (EApp (EVar "nanos") (ELit (LInt 5))))) (EApp (EApp (EMethodRef "add") (EApp (EVar "nanos") (ELit (LInt 5)))) (EApp (EVar "seconds") (ELit (LInt 4000000000000000000))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3650000000))) (EApp (EVar "toDays") (EApp (EApp (EMethodRef "add") (EApp (EVar "days") (ELit (LInt 3650000000)))) (EApp (EVar "nanos") (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "seconds") (ELit (LInt 1000000000)))) (EApp (EApp (EVar "scale") (ELit (LInt 2000000000))) (EApp (EVar "nanos") (ELit (LInt 500000000))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "seconds") (ELit (LInt 3000000000)))) (EApp (EApp (EVar "scale") (ELit (LInt 3000000000))) (EApp (EVar "seconds") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EUnOp "-" (ELit (LInt 4500000000)))) (EApp (EVar "toNanos") (EApp (EApp (EVar "scale") (EUnOp "-" (ELit (LInt 3)))) (EApp (EVar "nanos") (ELit (LInt 1500000000)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 3000000001))))) (EApp (EApp (EVar "scale") (EUnOp "-" (ELit (LInt 3000000001)))) (EApp (EVar "nanos") (ELit (LInt 1))))))))
(DTest false "toSecondsFloat reads the fraction" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1.5))) (EApp (EVar "toSecondsFloat") (EApp (EVar "millis") (ELit (LInt 1500))))) (ELit (LFloat 1e-12))) (EApp (EApp (EApp (EVar "expectWithin") (EUnOp "-" (ELit (LFloat 1.5)))) (EApp (EVar "toSecondsFloat") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1500)))))) (ELit (LFloat 1e-12))) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 1e-09))) (EApp (EVar "toSecondsFloat") (EApp (EVar "nanos") (ELit (LInt 1))))) (ELit (LFloat 1e-12))) (EApp (EApp (EApp (EVar "expectWithin") (EUnOp "-" (ELit (LFloat 0.00025)))) (EApp (EVar "toSecondsFloat") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 250)))))) (ELit (LFloat 1e-12))) (EApp (EApp (EApp (EVar "expectWithin") (ELit (LFloat 0.0))) (EApp (EVar "toSecondsFloat") (EApp (EVar "seconds") (ELit (LInt 0))))) (ELit (LFloat 1e-12))))))
(DTest false "display writes whole milliseconds, with a fraction for a finer part" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "0ms"))) (EApp (EMethodRef "display") (EApp (EVar "seconds") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1500ms"))) (EApp (EMethodRef "display") (EApp (EVar "millis") (ELit (LInt 1500))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-1500ms"))) (EApp (EMethodRef "display") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1500)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-500ms"))) (EApp (EMethodRef "display") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 500)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1000ms"))) (EApp (EMethodRef "display") (EApp (EVar "seconds") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "0.25ms"))) (EApp (EMethodRef "display") (EApp (EVar "micros") (ELit (LInt 250))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-0.25ms"))) (EApp (EMethodRef "display") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 250)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "0.000001ms"))) (EApp (EMethodRef "display") (EApp (EVar "nanos") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-0.000001ms"))) (EApp (EMethodRef "display") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1.000001ms"))) (EApp (EMethodRef "display") (EApp (EVar "nanos") (ELit (LInt 1000001))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "1000.5ms"))) (EApp (EMethodRef "display") (EApp (EVar "micros") (ELit (LInt 1000500))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "-1000.5ms"))) (EApp (EMethodRef "display") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 1000500)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "4000000000000000000000ms"))) (EApp (EMethodRef "display") (EApp (EVar "seconds") (ELit (LInt 4000000000000000000))))))))
(DTest false "debug is Duration and the display text" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Duration 1500ms"))) (EApp (EMethodRef "debug") (EApp (EVar "millis") (ELit (LInt 1500))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "Duration -0.25ms"))) (EApp (EMethodRef "debug") (EApp (EVar "micros") (EUnOp "-" (ELit (LInt 250)))))))))
