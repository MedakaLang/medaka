# META
source_lines=57
stages=DESUGAR,MARK
# SOURCE
-- Tests for the monotonic clock readings in `stdlib/time/instant.mdk`.

import time.instant.{durationBetween, elapsed, fromSecondsFloat, now, shift}
import time.duration.{add, micros, millis, nanos, negate, seconds}
import test.{expectAll, expectAtLeast, expectAtMost, expectEqual}

test "a later reading is not before an earlier one" =
  let first = now ()
  let second = now ()
  expectAll [
    expectAtMost second first,
    expectAtLeast (seconds 0) (durationBetween first second),
  ]

test "elapsed is not negative and does not shrink" =
  let start = now ()
  let sooner = elapsed start
  let later = elapsed start
  expectAll [expectAtLeast (seconds 0) sooner, expectAtLeast sooner later]

test "durationBetween in the other order is the negation" =
  let first = now ()
  let second = shift (micros 1500) first
  expectAll [
    expectEqual (micros 1500) (durationBetween first second),
    expectEqual (negate (micros 1500)) (durationBetween second first),
    expectEqual (seconds 0) (durationBetween first first),
  ]

test "shift moves an instant by exactly the duration" =
  let start = now ()
  expectEqual
    [nanos 1, nanos (-1), millis 250, seconds (-3), seconds 86400, seconds 0]
    (map
      (d => durationBetween start (shift d start))
      [nanos 1, nanos (-1), millis 250, seconds (-3), seconds 86400, seconds 0])

test "shift orders instants and composes" =
  let start = now ()
  expectAll [
    expectEqual start (shift (seconds 0) start),
    expectEqual Lt (compare start (shift (nanos 1) start)),
    expectEqual Gt (compare start (shift (nanos (-1)) start)),
    expectEqual
      (shift (add (millis 5) (nanos 7)) start)
      (shift (millis 5) (shift (nanos 7) start)),
  ]

test "a reading in fractional seconds becomes a duration cut to the nanosecond" = expectAll
  [
    expectEqual (millis 1500) (fromSecondsFloat 1.5),
    expectEqual (seconds 0) (fromSecondsFloat 0.0),
    expectEqual (millis (-500)) (fromSecondsFloat (-0.5)),
    expectEqual
      (add (seconds 5529600) (millis 250))
      (fromSecondsFloat 5529600.25),
  ]
# DESUGAR
(DUse false (UseGroup ("time" "instant") ((mem "durationBetween" false) (mem "elapsed" false) (mem "fromSecondsFloat" false) (mem "now" false) (mem "shift" false))))
(DUse false (UseGroup ("time" "duration") ((mem "add" false) (mem "micros" false) (mem "millis" false) (mem "nanos" false) (mem "negate" false) (mem "seconds" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEqual" false))))
(DTest false "a later reading is not before an earlier one" (EBlock (DoLet false false (PVar "first") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "second") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (EVar "second")) (EVar "first")) (EApp (EApp (EVar "expectAtLeast") (EApp (EVar "seconds") (ELit (LInt 0)))) (EApp (EApp (EVar "durationBetween") (EVar "first")) (EVar "second"))))))))
(DTest false "elapsed is not negative and does not shrink" (EBlock (DoLet false false (PVar "start") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "sooner") (EApp (EVar "elapsed") (EVar "start"))) (DoLet false false (PVar "later") (EApp (EVar "elapsed") (EVar "start"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (EApp (EVar "seconds") (ELit (LInt 0)))) (EVar "sooner")) (EApp (EApp (EVar "expectAtLeast") (EVar "sooner")) (EVar "later")))))))
(DTest false "durationBetween in the other order is the negation" (EBlock (DoLet false false (PVar "first") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "second") (EApp (EApp (EVar "shift") (EApp (EVar "micros") (ELit (LInt 1500)))) (EVar "first"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "micros") (ELit (LInt 1500)))) (EApp (EApp (EVar "durationBetween") (EVar "first")) (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "negate") (EApp (EVar "micros") (ELit (LInt 1500))))) (EApp (EApp (EVar "durationBetween") (EVar "second")) (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "seconds") (ELit (LInt 0)))) (EApp (EApp (EVar "durationBetween") (EVar "first")) (EVar "first"))))))))
(DTest false "shift moves an instant by exactly the duration" (EBlock (DoLet false false (PVar "start") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "nanos") (ELit (LInt 1))) (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "millis") (ELit (LInt 250))) (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 3)))) (EApp (EVar "seconds") (ELit (LInt 86400))) (EApp (EVar "seconds") (ELit (LInt 0))))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EVar "durationBetween") (EVar "start")) (EApp (EApp (EVar "shift") (EVar "d")) (EVar "start"))))) (EListLit (EApp (EVar "nanos") (ELit (LInt 1))) (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "millis") (ELit (LInt 250))) (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 3)))) (EApp (EVar "seconds") (ELit (LInt 86400))) (EApp (EVar "seconds") (ELit (LInt 0)))))))))
(DTest false "shift orders instants and composes" (EBlock (DoLet false false (PVar "start") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "start")) (EApp (EApp (EVar "shift") (EApp (EVar "seconds") (ELit (LInt 0)))) (EVar "start"))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EVar "compare") (EVar "start")) (EApp (EApp (EVar "shift") (EApp (EVar "nanos") (ELit (LInt 1)))) (EVar "start")))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EVar "compare") (EVar "start")) (EApp (EApp (EVar "shift") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1))))) (EVar "start")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "shift") (EApp (EApp (EVar "add") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EVar "nanos") (ELit (LInt 7))))) (EVar "start"))) (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EVar "shift") (EApp (EVar "nanos") (ELit (LInt 7)))) (EVar "start")))))))))
(DTest false "a reading in fractional seconds becomes a duration cut to the nanosecond" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 1500)))) (EApp (EVar "fromSecondsFloat") (ELit (LFloat 1.5)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "seconds") (ELit (LInt 0)))) (EApp (EVar "fromSecondsFloat") (ELit (LFloat 0.0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 500))))) (EApp (EVar "fromSecondsFloat") (EUnOp "-" (ELit (LFloat 0.5))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "add") (EApp (EVar "seconds") (ELit (LInt 5529600)))) (EApp (EVar "millis") (ELit (LInt 250))))) (EApp (EVar "fromSecondsFloat") (ELit (LFloat 5529600.25)))))))
# MARK
(DUse false (UseGroup ("time" "instant") ((mem "durationBetween" false) (mem "elapsed" false) (mem "fromSecondsFloat" false) (mem "now" false) (mem "shift" false))))
(DUse false (UseGroup ("time" "duration") ((mem "add" false) (mem "micros" false) (mem "millis" false) (mem "nanos" false) (mem "negate" false) (mem "seconds" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEqual" false))))
(DTest false "a later reading is not before an earlier one" (EBlock (DoLet false false (PVar "first") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "second") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (EVar "second")) (EVar "first")) (EApp (EApp (EVar "expectAtLeast") (EApp (EVar "seconds") (ELit (LInt 0)))) (EApp (EApp (EVar "durationBetween") (EVar "first")) (EVar "second"))))))))
(DTest false "elapsed is not negative and does not shrink" (EBlock (DoLet false false (PVar "start") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "sooner") (EApp (EVar "elapsed") (EVar "start"))) (DoLet false false (PVar "later") (EApp (EVar "elapsed") (EVar "start"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (EApp (EVar "seconds") (ELit (LInt 0)))) (EVar "sooner")) (EApp (EApp (EVar "expectAtLeast") (EVar "sooner")) (EVar "later")))))))
(DTest false "durationBetween in the other order is the negation" (EBlock (DoLet false false (PVar "first") (EApp (EVar "now") (ELit LUnit))) (DoLet false false (PVar "second") (EApp (EApp (EVar "shift") (EApp (EVar "micros") (ELit (LInt 1500)))) (EVar "first"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "micros") (ELit (LInt 1500)))) (EApp (EApp (EVar "durationBetween") (EVar "first")) (EVar "second"))) (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "negate") (EApp (EVar "micros") (ELit (LInt 1500))))) (EApp (EApp (EVar "durationBetween") (EVar "second")) (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "seconds") (ELit (LInt 0)))) (EApp (EApp (EVar "durationBetween") (EVar "first")) (EVar "first"))))))))
(DTest false "shift moves an instant by exactly the duration" (EBlock (DoLet false false (PVar "start") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "nanos") (ELit (LInt 1))) (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "millis") (ELit (LInt 250))) (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 3)))) (EApp (EVar "seconds") (ELit (LInt 86400))) (EApp (EVar "seconds") (ELit (LInt 0))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EVar "durationBetween") (EVar "start")) (EApp (EApp (EVar "shift") (EVar "d")) (EVar "start"))))) (EListLit (EApp (EVar "nanos") (ELit (LInt 1))) (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1)))) (EApp (EVar "millis") (ELit (LInt 250))) (EApp (EVar "seconds") (EUnOp "-" (ELit (LInt 3)))) (EApp (EVar "seconds") (ELit (LInt 86400))) (EApp (EVar "seconds") (ELit (LInt 0)))))))))
(DTest false "shift orders instants and composes" (EBlock (DoLet false false (PVar "start") (EApp (EVar "now") (ELit LUnit))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "start")) (EApp (EApp (EVar "shift") (EApp (EVar "seconds") (ELit (LInt 0)))) (EVar "start"))) (EApp (EApp (EVar "expectEqual") (EVar "Lt")) (EApp (EApp (EMethodRef "compare") (EVar "start")) (EApp (EApp (EVar "shift") (EApp (EVar "nanos") (ELit (LInt 1)))) (EVar "start")))) (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EMethodRef "compare") (EVar "start")) (EApp (EApp (EVar "shift") (EApp (EVar "nanos") (EUnOp "-" (ELit (LInt 1))))) (EVar "start")))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "shift") (EApp (EApp (EMethodRef "add") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EVar "nanos") (ELit (LInt 7))))) (EVar "start"))) (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 5)))) (EApp (EApp (EVar "shift") (EApp (EVar "nanos") (ELit (LInt 7)))) (EVar "start")))))))))
(DTest false "a reading in fractional seconds becomes a duration cut to the nanosecond" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 1500)))) (EApp (EVar "fromSecondsFloat") (ELit (LFloat 1.5)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "seconds") (ELit (LInt 0)))) (EApp (EVar "fromSecondsFloat") (ELit (LFloat 0.0)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 500))))) (EApp (EVar "fromSecondsFloat") (EUnOp "-" (ELit (LFloat 0.5))))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "add") (EApp (EVar "seconds") (ELit (LInt 5529600)))) (EApp (EVar "millis") (ELit (LInt 250))))) (EApp (EVar "fromSecondsFloat") (ELit (LFloat 5529600.25)))))))
