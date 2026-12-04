# META
source_lines=237
stages=DESUGAR,MARK
# SOURCE
-- Tests for the millisecond field, the date-time arithmetic and the integer
-- clock in `stdlib/time.mdk`.
--
-- The reference for the epoch-millisecond count is computed here from the
-- public `toEpochSeconds` and the `millisecond` field, not through
-- `durationBetween`, so the order and arithmetic laws do not check the module
-- against itself. A fraction of a second in ISO text is accepted only in the
-- form `formatIso` prints (RFC 3339 `time-secfrac`, fixed at three digits and
-- never all zero), so every other fraction is pinned as `None`.

import time.{
  DateTime(..),
  Weekday(..),
  addDuration,
  dayOfYear,
  days,
  durationBetween,
  formatIso,
  fromEpochSeconds,
  millis,
  negateDuration,
  nowEpochMillis,
  nowEpochSeconds,
  parseIso,
  scaleDuration,
  shiftDateTime,
  toDays,
  toEpochSeconds,
  weekday,
}
import math.{floorMod}
import test.{expectAll, expectAtMost, expectEqual, expectLessThan}

-- # Helpers

at : Int -> Int -> Int -> Int -> Int -> Int -> Int -> DateTime
at y mo d h mi s ms = DateTime {
  year = y,
  month = mo,
  day = d,
  hour = h,
  minute = mi,
  second = s,
  millisecond = ms,
}

-- A civil-range epoch second, signed so pre-1970 values are generated too.
sane : Int -> Int
sane n = 1000000 + n % 3000000000

-- A generated Int reduced to a millisecond field, 0 to 999.
msOf : Int -> Int
msOf k = floorMod k 1000

withMs : Int -> Int -> DateTime
withMs secs k = { fromEpochSeconds secs | millisecond = msOf k }

epochMillis : DateTime -> Int
epochMillis dt = toEpochSeconds dt * 1000 + dt.millisecond

-- # Parsing and formatting a fraction of a second

test "parseIso reads a three-digit fraction into millisecond" =
  expectEqual
    (Some (at 2024 3 5 7 8 9 123))
    (parseIso "2024-03-05T07:08:09.123Z")

test "parseIso refuses a fraction formatIso never prints" = expectAll [
  expectEqual None (parseIso "2024-03-05T07:08:09.000Z"),
  expectEqual None (parseIso "2024-03-05T07:08:09.5Z"),
  expectEqual None (parseIso "2024-03-05T07:08:09.12Z"),
  expectEqual None (parseIso "2024-03-05T07:08:09.1234Z"),
]

test "parseIso refuses a day the month does not have" = expectAll [
  expectEqual None (parseIso "2024-02-30T07:08:09.123Z"),
  expectEqual None (parseIso "2024-02-30T07:08:09Z"),
  expectEqual None (parseIso "2023-02-29T00:00:00Z"),
  expectEqual None (parseIso "2024-04-31T00:00:00Z"),
  expectEqual None (parseIso "1900-02-29T00:00:00Z"),
  expectEqual None (parseIso "2023-06-31T00:00:00Z"),
]

test "parseIso accepts real leap days and real month ends" = expectAll [
  expectEqual (Some (at 2024 2 29 0 0 0 0)) (parseIso "2024-02-29T00:00:00Z"),
  expectEqual (Some (at 2000 2 29 0 0 0 0)) (parseIso "2000-02-29T00:00:00Z"),
  expectEqual (Some (at 0 2 29 0 0 0 0)) (parseIso "0000-02-29T00:00:00Z"),
  expectEqual
    (Some (at 2023 12 31 23 59 59 0))
    (parseIso "2023-12-31T23:59:59Z"),
  expectEqual (Some (at 2023 1 31 0 0 0 0)) (parseIso "2023-01-31T00:00:00Z"),
]

test "formatIso prints whole seconds when millisecond is 0 and three digits otherwise" = expectAll
  [
    expectEqual "2024-03-05T07:08:09Z" (formatIso (at 2024 3 5 7 8 9 0)),
    expectEqual "2024-03-05T07:08:09.001Z" (formatIso (at 2024 3 5 7 8 9 1)),
    expectEqual "2024-03-05T07:08:09.999Z" (formatIso (at 2024 3 5 7 8 9 999)),
  ]

prop "parseIso inverts formatIso at any millisecond" (n : Int) (k : Int) =
  let dt = withMs (sane n) k
  parseIso (formatIso dt) == Some dt

-- # Order

prop "Ord DateTime agrees with epoch milliseconds" (a : Int) (ka : Int) (b : Int) (kb : Int) =
  let x = withMs (sane a) ka
  let y = withMs (sane b) kb
  compare x y == compare (epochMillis x) (epochMillis y)
    && x == y == (epochMillis x == epochMillis y)

prop "Ord DateTime within one second follows millisecond" (n : Int) (ka : Int) (kb : Int) =
  let x = withMs (sane n) ka
  let y = withMs (sane n) kb
  compare x y == compare x.millisecond y.millisecond

-- # Arithmetic

test "shiftDateTime crosses a month end" =
  expectEqual
    "2024-02-01T00:00:00.100Z"
    (formatIso (shiftDateTime (millis 200) (at 2024 1 31 23 59 59 900)))

test "shiftDateTime lands on a leap day and skips it in a common year" = expectAll
  [
    expectEqual
      "2024-02-29T12:00:00Z"
      (formatIso (shiftDateTime (millis 86400000) (at 2024 2 28 12 0 0 0))),
    expectEqual
      "2023-03-01T12:00:00Z"
      (formatIso (shiftDateTime (millis 86400000) (at 2023 2 28 12 0 0 0))),
  ]

test "shiftDateTime crosses a year end" =
  expectEqual
    "2024-01-01T00:00:00Z"
    (formatIso (shiftDateTime (millis 1) (at 2023 12 31 23 59 59 999)))

test "shiftDateTime goes backwards across the epoch" =
  expectEqual
    "1969-12-31T23:59:59.999Z"
    (formatIso (shiftDateTime (millis (0 - 1)) (fromEpochSeconds 0)))

test "durationBetween is end minus start, negative when end is earlier" = expectAll
  [
    expectEqual
      (millis 86400750)
      (durationBetween (at 2024 2 28 23 59 59 500) (at 2024 3 1 0 0 0 250)),
    expectEqual
      (millis (0 - 86400750))
      (durationBetween (at 2024 3 1 0 0 0 250) (at 2024 2 28 23 59 59 500)),
    expectEqual
      (millis 2)
      (durationBetween (at 1969 12 31 23 59 59 999) (at 1970 1 1 0 0 0 1)),
  ]

prop "durationBetween a (shiftDateTime d a) == d" (n : Int) (k : Int) (m : Int) =
  let a = withMs (sane n) k
  let d = millis (m % 10000000000000)
  durationBetween a (shiftDateTime d a) == d

prop "shiftDateTime yields valid fields: its result round-trips through parseIso" (n : Int) (k : Int) (m : Int) =
  let b = shiftDateTime (millis (m % 10000000000000)) (withMs (sane n) k)
  parseIso (formatIso b) == Some b

prop "negateDuration is an involution" (n : Int) =
  negateDuration (negateDuration (millis n)) == millis n

prop "a duration plus its negation is zero" (n : Int) =
  addDuration (millis n) (negateDuration (millis n)) == millis 0

prop "scaleDuration 1 is the identity" (n : Int) =
  scaleDuration 1 (millis n) == millis n

prop "scaleDuration (0 - 1) is negateDuration" (n : Int) =
  scaleDuration (0 - 1) (millis n) == negateDuration (millis n)

-- # The clock

test "nowEpochMillis agrees with nowEpochSeconds to within one second" =
  let secs = nowEpochSeconds ()
  let ms = nowEpochMillis ()
  let diff = ms / 1000 - secs
  expectAll [expectAtMost 1 diff, expectAtMost 1 (0 - diff)]

-- # Weekday and day of the year

wd : DateTime -> (Weekday, Int)
wd dt = (weekday dt, dayOfYear dt)

-- Expected values are the calendar's: 1970-01-01 and 2026-01-01 are
-- Thursdays, 2000-01-01 and 1600-01-01 Saturdays, 0001-01-01 a Monday, 1900
-- and 2100 are common years and 0, 2000 and 2024 leap years.
test "weekday and dayOfYear on dates the calendar fixes" = expectAll [
  expectEqual (Thursday, 1) (wd (at 1970 1 1 0 0 0 0)),
  expectEqual (Wednesday, 365) (wd (at 1969 12 31 23 59 59 0)),
  expectEqual (Tuesday, 60) (wd (at 2000 2 29 12 0 0 0)),
  expectEqual (Sunday, 366) (wd (at 2000 12 31 0 0 0 0)),
  expectEqual (Thursday, 60) (wd (at 1900 3 1 0 0 0 0)),
  expectEqual (Tuesday, 366) (wd (at 2024 12 31 23 59 59 999)),
  expectEqual (Thursday, 337) (wd (at 2026 12 3 8 0 0 0)),
  expectEqual (Monday, 1) (wd (at 1 1 1 0 0 0 0)),
  expectEqual (Saturday, 1) (wd (at 1600 1 1 0 0 0 0)),
  expectEqual (Monday, 60) (wd (at 2100 3 1 0 0 0 0)),
  expectEqual (Sunday, 201) (wd (at 1969 7 20 20 17 0 0)),
  expectEqual (Tuesday, 254) (wd (at 2001 9 11 0 0 0 0)),
  expectEqual (Wednesday, 61) (wd (at 0 3 1 0 0 0 0)),
  expectEqual (Sunday, 365) (wd (at 2023 12 31 0 0 0 0)),
  expectEqual (Monday, 1) (wd (at 2024 1 1 0 0 0 0)),
  expectEqual (Friday, 288) (wd (at 1582 10 15 0 0 0 0)),
]

test "Weekday runs Monday to Sunday in Ord" = expectAll [
  expectLessThan Tuesday Monday,
  expectLessThan Sunday Saturday,
  expectEqual "Wednesday" (debug Wednesday),
]

-- The next day of the week, Sunday wrapping to Monday.
nextDay : Weekday -> Weekday
nextDay Monday = Tuesday
nextDay Tuesday = Wednesday
nextDay Wednesday = Thursday
nextDay Thursday = Friday
nextDay Friday = Saturday
nextDay Saturday = Sunday
nextDay Sunday = Monday

prop "one day later is the next weekday" (n : Int) =
  let dt = fromEpochSeconds (n % 3000000000)
  weekday (shiftDateTime (days 1) dt) == nextDay (weekday dt)

prop "dayOfYear counts the days since January 1st" (n : Int) =
  let dt = fromEpochSeconds (n % 3000000000)
  let midnight = { dt | hour = 0, minute = 0, second = 0 }
  dayOfYear dt == toDays (durationBetween (at dt.year 1 1 0 0 0 0) midnight) + 1
# DESUGAR
(DUse false (UseGroup ("time") ((mem "DateTime" true) (mem "Weekday" true) (mem "addDuration" false) (mem "dayOfYear" false) (mem "days" false) (mem "durationBetween" false) (mem "formatIso" false) (mem "fromEpochSeconds" false) (mem "millis" false) (mem "negateDuration" false) (mem "nowEpochMillis" false) (mem "nowEpochSeconds" false) (mem "parseIso" false) (mem "scaleDuration" false) (mem "shiftDateTime" false) (mem "toDays" false) (mem "toEpochSeconds" false) (mem "weekday" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectLessThan" false))))
(DTypeSig false "at" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime")))))))))
(DFunDef false "at" ((PVar "y") (PVar "mo") (PVar "d") (PVar "h") (PVar "mi") (PVar "s") (PVar "ms")) (ERecordCreate "DateTime" ((fa "year" (EVar "y")) (fa "month" (EVar "mo")) (fa "day" (EVar "d")) (fa "hour" (EVar "h")) (fa "minute" (EVar "mi")) (fa "second" (EVar "s")) (fa "millisecond" (EVar "ms")))))
(DTypeSig false "sane" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "sane" ((PVar "n")) (EBinOp "+" (ELit (LInt 1000000)) (EBinOp "%" (EVar "n") (ELit (LInt 3000000000)))))
(DTypeSig false "msOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "msOf" ((PVar "k")) (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 1000))))
(DTypeSig false "withMs" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime"))))
(DFunDef false "withMs" ((PVar "secs") (PVar "k")) (ERecordUpdate (EApp (EVar "fromEpochSeconds") (EVar "secs")) ((fa "millisecond" (EApp (EVar "msOf") (EVar "k"))))))
(DTypeSig false "epochMillis" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "epochMillis" ((PVar "dt")) (EBinOp "+" (EBinOp "*" (EApp (EVar "toEpochSeconds") (EVar "dt")) (ELit (LInt 1000))) (EFieldAccess (EVar "dt") "millisecond")))
(DTest false "parseIso reads a three-digit fraction into millisecond" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.123Z")))))
(DTest false "parseIso refuses a fraction formatIso never prints" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.000Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.5Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.12Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.1234Z")))))))
(DTest false "parseIso refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30T07:08:09.123Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-04-31T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "1900-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-06-31T00:00:00Z")))))))
(DTest false "parseIso accepts real leap days and real month ends" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2024-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2000-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 0))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "0000-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2023-12-31T23:59:59Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 1))) (ELit (LInt 31))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2023-01-31T00:00:00Z")))))))
(DTest false "formatIso prints whole seconds when millisecond is 0 and three digits otherwise" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.001Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.999Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 999))))))))
(DProp false "parseIso inverts formatIso at any millisecond" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "Ord DateTime agrees with epoch milliseconds" ((pp "a" (TyCon "Int")) (pp "ka" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "kb" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "a"))) (EVar "ka"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "b"))) (EVar "kb"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "compare") (EApp (EVar "epochMillis") (EVar "x"))) (EApp (EVar "epochMillis") (EVar "y")))) (EBinOp "==" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EApp (EVar "epochMillis") (EVar "x")) (EApp (EVar "epochMillis") (EVar "y"))))))))
(DProp false "Ord DateTime within one second follows millisecond" ((pp "n" (TyCon "Int")) (pp "ka" (TyCon "Int")) (pp "kb" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "ka"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "kb"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "compare") (EFieldAccess (EVar "x") "millisecond")) (EFieldAccess (EVar "y") "millisecond"))))))
(DTest false "shiftDateTime crosses a month end" (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-02-01T00:00:00.100Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 900)))))))
(DTest false "shiftDateTime lands on a leap day and skips it in a common year" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-02-29T12:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (ELit (LInt 86400000)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2023-03-01T12:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (ELit (LInt 86400000)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))))))
(DTest false "shiftDateTime crosses a year end" (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-01-01T00:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))))))
(DTest false "shiftDateTime goes backwards across the epoch" (EApp (EApp (EVar "expectEqual") (ELit (LString "1969-12-31T23:59:59.999Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (EApp (EVar "fromEpochSeconds") (ELit (LInt 0)))))))
(DTest false "durationBetween is end minus start, negative when end is earlier" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 86400750)))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 500)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 250))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 86400750))))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 250)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 500))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 2)))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))))))
(DProp false "durationBetween a (shiftDateTime d a) == d" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "m" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoLet false false (PVar "d") (EApp (EVar "millis") (EBinOp "%" (EVar "m") (ELit (LInt 10000000000000))))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "durationBetween") (EVar "a")) (EApp (EApp (EVar "shiftDateTime") (EVar "d")) (EVar "a"))) (EVar "d")))))
(DProp false "shiftDateTime yields valid fields: its result round-trips through parseIso" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "m" (TyCon "Int"))) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (EBinOp "%" (EVar "m") (ELit (LInt 10000000000000))))) (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k")))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "b"))) (EApp (EVar "Some") (EVar "b"))))))
(DProp false "negateDuration is an involution" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "negateDuration") (EApp (EVar "negateDuration") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "a duration plus its negation is zero" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "addDuration") (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "negateDuration") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (ELit (LInt 0)))))
(DProp false "scaleDuration 1 is the identity" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scaleDuration") (ELit (LInt 1))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "scaleDuration (0 - 1) is negateDuration" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scaleDuration") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "negateDuration") (EApp (EVar "millis") (EVar "n")))))
(DTest false "nowEpochMillis agrees with nowEpochSeconds to within one second" (EBlock (DoLet false false (PVar "secs") (EApp (EVar "nowEpochSeconds") (ELit LUnit))) (DoLet false false (PVar "ms") (EApp (EVar "nowEpochMillis") (ELit LUnit))) (DoLet false false (PVar "diff") (EBinOp "-" (EBinOp "/" (EVar "ms") (ELit (LInt 1000))) (EVar "secs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (ELit (LInt 1))) (EVar "diff")) (EApp (EApp (EVar "expectAtMost") (ELit (LInt 1))) (EBinOp "-" (ELit (LInt 0)) (EVar "diff"))))))))
(DTypeSig false "wd" (TyFun (TyCon "DateTime") (TyTuple (TyCon "Weekday") (TyCon "Int"))))
(DFunDef false "wd" ((PVar "dt")) (ETuple (EApp (EVar "weekday") (EVar "dt")) (EApp (EVar "dayOfYear") (EVar "dt"))))
(DTest false "weekday and dayOfYear on dates the calendar fixes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Thursday") (ELit (LInt 1)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Wednesday") (ELit (LInt 365)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Tuesday") (ELit (LInt 60)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Sunday") (ELit (LInt 366)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Thursday") (ELit (LInt 60)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1900))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Tuesday") (ELit (LInt 366)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Thursday") (ELit (LInt 337)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2026))) (ELit (LInt 12))) (ELit (LInt 3))) (ELit (LInt 8))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Monday") (ELit (LInt 1)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Saturday") (ELit (LInt 1)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1600))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Monday") (ELit (LInt 60)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2100))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Sunday") (ELit (LInt 201)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1969))) (ELit (LInt 7))) (ELit (LInt 20))) (ELit (LInt 20))) (ELit (LInt 17))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Tuesday") (ELit (LInt 254)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2001))) (ELit (LInt 9))) (ELit (LInt 11))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Wednesday") (ELit (LInt 61)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 0))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Sunday") (ELit (LInt 365)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Monday") (ELit (LInt 1)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Friday") (ELit (LInt 288)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1582))) (ELit (LInt 10))) (ELit (LInt 15))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DTest false "Weekday runs Monday to Sunday in Ord" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectLessThan") (EVar "Tuesday")) (EVar "Monday")) (EApp (EApp (EVar "expectLessThan") (EVar "Sunday")) (EVar "Saturday")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Wednesday"))) (EApp (EVar "debug") (EVar "Wednesday"))))))
(DTypeSig false "nextDay" (TyFun (TyCon "Weekday") (TyCon "Weekday")))
(DFunDef false "nextDay" ((PCon "Monday")) (EVar "Tuesday"))
(DFunDef false "nextDay" ((PCon "Tuesday")) (EVar "Wednesday"))
(DFunDef false "nextDay" ((PCon "Wednesday")) (EVar "Thursday"))
(DFunDef false "nextDay" ((PCon "Thursday")) (EVar "Friday"))
(DFunDef false "nextDay" ((PCon "Friday")) (EVar "Saturday"))
(DFunDef false "nextDay" ((PCon "Saturday")) (EVar "Sunday"))
(DFunDef false "nextDay" ((PCon "Sunday")) (EVar "Monday"))
(DProp false "one day later is the next weekday" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000))))) (DoExpr (EBinOp "==" (EApp (EVar "weekday") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "days") (ELit (LInt 1)))) (EVar "dt"))) (EApp (EVar "nextDay") (EApp (EVar "weekday") (EVar "dt")))))))
(DProp false "dayOfYear counts the days since January 1st" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000))))) (DoLet false false (PVar "midnight") (ERecordUpdate (EVar "dt") ((fa "hour" (ELit (LInt 0))) (fa "minute" (ELit (LInt 0))) (fa "second" (ELit (LInt 0)))))) (DoExpr (EBinOp "==" (EApp (EVar "dayOfYear") (EVar "dt")) (EBinOp "+" (EApp (EVar "toDays") (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EFieldAccess (EVar "dt") "year")) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "midnight"))) (ELit (LInt 1)))))))
# MARK
(DUse false (UseGroup ("time") ((mem "DateTime" true) (mem "Weekday" true) (mem "addDuration" false) (mem "dayOfYear" false) (mem "days" false) (mem "durationBetween" false) (mem "formatIso" false) (mem "fromEpochSeconds" false) (mem "millis" false) (mem "negateDuration" false) (mem "nowEpochMillis" false) (mem "nowEpochSeconds" false) (mem "parseIso" false) (mem "scaleDuration" false) (mem "shiftDateTime" false) (mem "toDays" false) (mem "toEpochSeconds" false) (mem "weekday" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false) (mem "expectEqual" false) (mem "expectLessThan" false))))
(DTypeSig false "at" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime")))))))))
(DFunDef false "at" ((PVar "y") (PVar "mo") (PVar "d") (PVar "h") (PVar "mi") (PVar "s") (PVar "ms")) (ERecordCreate "DateTime" ((fa "year" (EVar "y")) (fa "month" (EVar "mo")) (fa "day" (EVar "d")) (fa "hour" (EVar "h")) (fa "minute" (EVar "mi")) (fa "second" (EVar "s")) (fa "millisecond" (EVar "ms")))))
(DTypeSig false "sane" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "sane" ((PVar "n")) (EBinOp "+" (ELit (LInt 1000000)) (EBinOp "%" (EVar "n") (ELit (LInt 3000000000)))))
(DTypeSig false "msOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "msOf" ((PVar "k")) (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 1000))))
(DTypeSig false "withMs" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime"))))
(DFunDef false "withMs" ((PVar "secs") (PVar "k")) (ERecordUpdate (EApp (EVar "fromEpochSeconds") (EVar "secs")) ((fa "millisecond" (EApp (EVar "msOf") (EVar "k"))))))
(DTypeSig false "epochMillis" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "epochMillis" ((PVar "dt")) (EBinOp "+" (EBinOp "*" (EApp (EVar "toEpochSeconds") (EVar "dt")) (ELit (LInt 1000))) (EFieldAccess (EVar "dt") "millisecond")))
(DTest false "parseIso reads a three-digit fraction into millisecond" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.123Z")))))
(DTest false "parseIso refuses a fraction formatIso never prints" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.000Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.5Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.12Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.1234Z")))))))
(DTest false "parseIso refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30T07:08:09.123Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-04-31T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "1900-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-06-31T00:00:00Z")))))))
(DTest false "parseIso accepts real leap days and real month ends" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2024-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2000-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 0))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "0000-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2023-12-31T23:59:59Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 1))) (ELit (LInt 31))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2023-01-31T00:00:00Z")))))))
(DTest false "formatIso prints whole seconds when millisecond is 0 and three digits otherwise" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.001Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.999Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 999))))))))
(DProp false "parseIso inverts formatIso at any millisecond" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "Ord DateTime agrees with epoch milliseconds" ((pp "a" (TyCon "Int")) (pp "ka" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "kb" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "a"))) (EVar "ka"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "b"))) (EVar "kb"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "epochMillis") (EVar "x"))) (EApp (EVar "epochMillis") (EVar "y")))) (EBinOp "==" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EApp (EVar "epochMillis") (EVar "x")) (EApp (EVar "epochMillis") (EVar "y"))))))))
(DProp false "Ord DateTime within one second follows millisecond" ((pp "n" (TyCon "Int")) (pp "ka" (TyCon "Int")) (pp "kb" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "ka"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "kb"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EMethodRef "compare") (EFieldAccess (EVar "x") "millisecond")) (EFieldAccess (EVar "y") "millisecond"))))))
(DTest false "shiftDateTime crosses a month end" (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-02-01T00:00:00.100Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 900)))))))
(DTest false "shiftDateTime lands on a leap day and skips it in a common year" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-02-29T12:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (ELit (LInt 86400000)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2023-03-01T12:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (ELit (LInt 86400000)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))))))
(DTest false "shiftDateTime crosses a year end" (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-01-01T00:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))))))
(DTest false "shiftDateTime goes backwards across the epoch" (EApp (EApp (EVar "expectEqual") (ELit (LString "1969-12-31T23:59:59.999Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (EApp (EVar "fromEpochSeconds") (ELit (LInt 0)))))))
(DTest false "durationBetween is end minus start, negative when end is earlier" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 86400750)))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 500)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 250))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 86400750))))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 250)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 500))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 2)))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))))))
(DProp false "durationBetween a (shiftDateTime d a) == d" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "m" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoLet false false (PVar "d") (EApp (EVar "millis") (EBinOp "%" (EVar "m") (ELit (LInt 10000000000000))))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "durationBetween") (EVar "a")) (EApp (EApp (EVar "shiftDateTime") (EVar "d")) (EVar "a"))) (EVar "d")))))
(DProp false "shiftDateTime yields valid fields: its result round-trips through parseIso" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "m" (TyCon "Int"))) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "millis") (EBinOp "%" (EVar "m") (ELit (LInt 10000000000000))))) (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k")))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "b"))) (EApp (EVar "Some") (EVar "b"))))))
(DProp false "negateDuration is an involution" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "negateDuration") (EApp (EVar "negateDuration") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "a duration plus its negation is zero" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "addDuration") (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "negateDuration") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (ELit (LInt 0)))))
(DProp false "scaleDuration 1 is the identity" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scaleDuration") (ELit (LInt 1))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "scaleDuration (0 - 1) is negateDuration" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scaleDuration") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "negateDuration") (EApp (EVar "millis") (EVar "n")))))
(DTest false "nowEpochMillis agrees with nowEpochSeconds to within one second" (EBlock (DoLet false false (PVar "secs") (EApp (EVar "nowEpochSeconds") (ELit LUnit))) (DoLet false false (PVar "ms") (EApp (EVar "nowEpochMillis") (ELit LUnit))) (DoLet false false (PVar "diff") (EBinOp "-" (EBinOp "/" (EVar "ms") (ELit (LInt 1000))) (EVar "secs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (ELit (LInt 1))) (EVar "diff")) (EApp (EApp (EVar "expectAtMost") (ELit (LInt 1))) (EBinOp "-" (ELit (LInt 0)) (EVar "diff"))))))))
(DTypeSig false "wd" (TyFun (TyCon "DateTime") (TyTuple (TyCon "Weekday") (TyCon "Int"))))
(DFunDef false "wd" ((PVar "dt")) (ETuple (EApp (EVar "weekday") (EVar "dt")) (EApp (EVar "dayOfYear") (EVar "dt"))))
(DTest false "weekday and dayOfYear on dates the calendar fixes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Thursday") (ELit (LInt 1)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Wednesday") (ELit (LInt 365)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Tuesday") (ELit (LInt 60)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Sunday") (ELit (LInt 366)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Thursday") (ELit (LInt 60)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1900))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Tuesday") (ELit (LInt 366)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Thursday") (ELit (LInt 337)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2026))) (ELit (LInt 12))) (ELit (LInt 3))) (ELit (LInt 8))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Monday") (ELit (LInt 1)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Saturday") (ELit (LInt 1)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1600))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Monday") (ELit (LInt 60)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2100))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Sunday") (ELit (LInt 201)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1969))) (ELit (LInt 7))) (ELit (LInt 20))) (ELit (LInt 20))) (ELit (LInt 17))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Tuesday") (ELit (LInt 254)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2001))) (ELit (LInt 9))) (ELit (LInt 11))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Wednesday") (ELit (LInt 61)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 0))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Sunday") (ELit (LInt 365)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Monday") (ELit (LInt 1)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "Friday") (ELit (LInt 288)))) (EApp (EVar "wd") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1582))) (ELit (LInt 10))) (ELit (LInt 15))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DTest false "Weekday runs Monday to Sunday in Ord" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectLessThan") (EVar "Tuesday")) (EVar "Monday")) (EApp (EApp (EVar "expectLessThan") (EVar "Sunday")) (EVar "Saturday")) (EApp (EApp (EVar "expectEqual") (ELit (LString "Wednesday"))) (EApp (EMethodRef "debug") (EVar "Wednesday"))))))
(DTypeSig false "nextDay" (TyFun (TyCon "Weekday") (TyCon "Weekday")))
(DFunDef false "nextDay" ((PCon "Monday")) (EVar "Tuesday"))
(DFunDef false "nextDay" ((PCon "Tuesday")) (EVar "Wednesday"))
(DFunDef false "nextDay" ((PCon "Wednesday")) (EVar "Thursday"))
(DFunDef false "nextDay" ((PCon "Thursday")) (EVar "Friday"))
(DFunDef false "nextDay" ((PCon "Friday")) (EVar "Saturday"))
(DFunDef false "nextDay" ((PCon "Saturday")) (EVar "Sunday"))
(DFunDef false "nextDay" ((PCon "Sunday")) (EVar "Monday"))
(DProp false "one day later is the next weekday" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000))))) (DoExpr (EBinOp "==" (EApp (EVar "weekday") (EApp (EApp (EVar "shiftDateTime") (EApp (EVar "days") (ELit (LInt 1)))) (EVar "dt"))) (EApp (EVar "nextDay") (EApp (EVar "weekday") (EVar "dt")))))))
(DProp false "dayOfYear counts the days since January 1st" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000))))) (DoLet false false (PVar "midnight") (ERecordUpdate (EVar "dt") ((fa "hour" (ELit (LInt 0))) (fa "minute" (ELit (LInt 0))) (fa "second" (ELit (LInt 0)))))) (DoExpr (EBinOp "==" (EApp (EVar "dayOfYear") (EVar "dt")) (EBinOp "+" (EApp (EVar "toDays") (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EFieldAccess (EVar "dt") "year")) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "midnight"))) (ELit (LInt 1)))))))
