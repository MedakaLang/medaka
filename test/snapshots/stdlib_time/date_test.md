# META
source_lines=320
stages=DESUGAR,MARK
# SOURCE
-- Tests for the calendar date in `stdlib/time/date.mdk`.
--
-- Which days exist, and which day follows which, are decided here by a month
-- table written out in this file, so the day-count algorithm is not checked
-- against itself.

import time.date.{
  Date,
  Weekday(..),
  addDays,
  day,
  dayOfYear,
  daysBetween,
  daysInMonth,
  formatIso,
  fromEpochDays,
  fromYmd,
  isLeapYear,
  month,
  parseIso,
  toEpochDays,
  today,
  weekday,
  year,
}
import int.{floorMod}
import test.{expectAll, expectAtLeast, expectEqual}

-- # Helpers

ymd : Date -> (Int, Int, Int)
ymd d = (year d, month d, day d)

-- A leap year by the rule as the calendar states it.
refLeap : Int -> Bool
refLeap y = floorMod y 400 == 0 || floorMod y 4 == 0 && floorMod y 100 /= 0

-- The days in month `m` of year `y`, or 0 for a month that does not exist.
refLength : Int -> Int -> Int
refLength _ 1 = 31
refLength y 2 = if refLeap y then 29 else 28
refLength _ 3 = 31
refLength _ 4 = 30
refLength _ 5 = 31
refLength _ 6 = 30
refLength _ 7 = 31
refLength _ 8 = 31
refLength _ 9 = 30
refLength _ 10 = 31
refLength _ 11 = 30
refLength _ 12 = 31
refLength _ _ = 0

-- The day after a real year, month and day.
refNext : (Int, Int, Int) -> (Int, Int, Int)
refNext (y, m, d)
  | d < refLength y m = (y, m, d + 1)
  | m < 12 = (y, m + 1, 1)
  | otherwise = (y + 1, 1, 1)

-- A day count within about 800,000 years of 1970, on both sides.
someDays : Int -> Int
someDays n = n % 300000000

-- # fromYmd

test "fromYmd builds the date its arguments name" = expectAll [
  expectEqual (Some (2024, 3, 5)) (map ymd (fromYmd 2024 3 5)),
  expectEqual (Some (-44, 3, 15)) (map ymd (fromYmd (-44) 3 15)),
  expectEqual (Some (0, 1, 1)) (map ymd (fromYmd 0 1 1)),
]

test "fromYmd accepts the first and last day of each month of a leap year" =
  expectAll
    (map
      (m =>
        expectEqual
          (Some (2024, m, 1), Some (2024, m, refLength 2024 m))
          (
            map ymd (fromYmd 2024 m 1),
            map ymd (fromYmd 2024 m (refLength 2024 m)),
          ))
      [1..=12])

test "fromYmd refuses a month outside 1 to 12" = expectAll [
  expectEqual None (fromYmd 2024 0 5),
  expectEqual None (fromYmd 2024 13 5),
  expectEqual None (fromYmd 2024 (-1) 5),
]

test "fromYmd refuses a day the month does not have" = expectAll [
  expectEqual None (fromYmd 2024 3 0),
  expectEqual None (fromYmd 2024 3 32),
  expectEqual None (fromYmd 2023 4 31),
  expectEqual None (fromYmd 2023 2 29),
  expectEqual None (fromYmd 2024 2 30),
  expectEqual None (fromYmd 1900 2 29),
  expectEqual None (fromYmd 2024 3 (-1)),
]

test "fromYmd keeps February 29th in a year divisible by 400" =
  expectEqual (Some (2000, 2, 29)) (map ymd (fromYmd 2000 2 29))

test "fromYmd accepts years from -999999 to 999999 and no others" = expectAll [
  expectEqual (Some (999999, 12, 31)) (map ymd (fromYmd 999999 12 31)),
  expectEqual (Some (-999999, 1, 1)) (map ymd (fromYmd (-999999) 1 1)),
  expectEqual None (fromYmd 1000000 1 1),
  expectEqual None (fromYmd (-1000000) 12 31),
  expectEqual None (fromYmd 4000000000000000000 1 1),
  expectEqual None (fromYmd (-4000000000000000000) 1 1),
]

prop "fromYmd accepts exactly the days the month table has" (y : Int) (m : Int) (d : Int) =
  let yy = 1600 + floorMod y 900
  let mm = floorMod m 16 - 1
  let dd = floorMod d 35 - 1
  map ymd (fromYmd yy mm dd)
    == (if dd >= 1 && dd <= refLength yy mm then Some (yy, mm, dd) else None)

-- # Day counts

test "toEpochDays counts from 1970-01-01" = expectAll [
  expectEqual (Some 0) (map toEpochDays (fromYmd 1970 1 1)),
  expectEqual (Some (-1)) (map toEpochDays (fromYmd 1969 12 31)),
  expectEqual (Some 19782) (map toEpochDays (fromYmd 2024 2 29)),
  expectEqual (Some 11016) (map toEpochDays (fromYmd 2000 2 29)),
  expectEqual (Some (-719468)) (map toEpochDays (fromYmd 0 3 1)),
  expectEqual (Some (-141427)) (map toEpochDays (fromYmd 1582 10 15)),
]

test "fromEpochDays reads the same anchors back" = expectAll [
  expectEqual (1970, 1, 1) (ymd (fromEpochDays 0)),
  expectEqual (1969, 12, 31) (ymd (fromEpochDays (-1))),
  expectEqual (2024, 2, 29) (ymd (fromEpochDays 19782)),
  expectEqual (0, 3, 1) (ymd (fromEpochDays (-719468))),
]

prop "toEpochDays inverts fromEpochDays" (n : Int) =
  toEpochDays (fromEpochDays (someDays n)) == someDays n

prop "the next day count is the next day of the month table" (n : Int) =
  ymd (fromEpochDays (someDays n + 1))
    == refNext (ymd (fromEpochDays (someDays n)))

test "the first and last supported days round-trip through their day counts" =
  expectAll
    (map
      (d =>
        expectEqual
          (map ymd d)
          (map (x => ymd (fromEpochDays (toEpochDays x))) d))
      [fromYmd (-999999) 1 1, fromYmd 999999 12 31])

-- # addDays and daysBetween

test "addDays crosses a month end, a leap day and a year end" = expectAll [
  expectEqual
    (Some (2024, 2, 1))
    (map (d => ymd (addDays 1 d)) (fromYmd 2024 1 31)),
  expectEqual
    (Some (2024, 2, 29))
    (map (d => ymd (addDays 1 d)) (fromYmd 2024 2 28)),
  expectEqual
    (Some (2023, 3, 1))
    (map (d => ymd (addDays 1 d)) (fromYmd 2023 2 28)),
  expectEqual
    (Some (2024, 1, 1))
    (map (d => ymd (addDays 1 d)) (fromYmd 2023 12 31)),
  expectEqual
    (Some (2023, 12, 31))
    (map (d => ymd (addDays (-1) d)) (fromYmd 2024 1 1)),
  expectEqual
    (Some (2025, 2, 28))
    (map (d => ymd (addDays 365 d)) (fromYmd 2024 2 29)),
  expectEqual
    (Some (2024, 3, 5))
    (map (d => ymd (addDays 0 d)) (fromYmd 2024 3 5)),
]

test "daysBetween is end minus start, negative when end is earlier" = expectAll
  [
    expectEqual
      (Some 366)
      (map2 daysBetween (fromYmd 2024 1 1) (fromYmd 2025 1 1)),
    expectEqual
      (Some (-366))
      (map2 daysBetween (fromYmd 2025 1 1) (fromYmd 2024 1 1)),
    expectEqual
      (Some 0)
      (map2 daysBetween (fromYmd 2024 3 5) (fromYmd 2024 3 5)),
    expectEqual
      (Some 2)
      (map2 daysBetween (fromYmd 1969 12 31) (fromYmd 1970 1 2)),
  ]

prop "addDays (daysBetween a b) a == b" (a : Int) (b : Int) =
  let start = fromEpochDays (someDays a)
  let end = fromEpochDays (someDays b)
  addDays (daysBetween start end) start == end

prop "daysBetween a (addDays n a) == n" (a : Int) (n : Int) =
  let start = fromEpochDays (someDays a)
  daysBetween start (addDays (n % 1000000) start) == n % 1000000

-- # Reading the calendar

wd : Int -> Int -> Int -> Option (Weekday, Int)
wd y m d = map (x => (weekday x, dayOfYear x)) (fromYmd y m d)

test "weekday and dayOfYear on dates the calendar fixes" = expectAll [
  expectEqual (Some (Thursday, 1)) (wd 1970 1 1),
  expectEqual (Some (Wednesday, 365)) (wd 1969 12 31),
  expectEqual (Some (Tuesday, 60)) (wd 2000 2 29),
  expectEqual (Some (Sunday, 366)) (wd 2000 12 31),
  expectEqual (Some (Thursday, 60)) (wd 1900 3 1),
  expectEqual (Some (Tuesday, 366)) (wd 2024 12 31),
  expectEqual (Some (Monday, 1)) (wd 1 1 1),
  expectEqual (Some (Sunday, 201)) (wd 1969 7 20),
  expectEqual (Some (Wednesday, 61)) (wd 0 3 1),
  expectEqual (Some (Friday, 288)) (wd 1582 10 15),
]

prop "one day later is the next weekday" (n : Int) =
  let d = fromEpochDays (someDays n)
  let next = match weekday d
    Monday => Tuesday
    Tuesday => Wednesday
    Wednesday => Thursday
    Thursday => Friday
    Friday => Saturday
    Saturday => Sunday
    Sunday => Monday
  weekday (addDays 1 d) == next

prop "dayOfYear counts the days since January 1st" (n : Int) =
  let d = fromEpochDays (someDays n)
  map (jan1 => daysBetween jan1 d + 1) (fromYmd (year d) 1 1)
    == Some (dayOfYear d)

test "daysInMonth follows the month table in a common year and a leap year" =
  expectEqual
    (map (m => Some (refLength 2023 m)) [1..=12]
      ++ map (m => Some (refLength 2024 m)) [1..=12])
    (map (m => map daysInMonth (fromYmd 2023 m 1)) [1..=12]
      ++ map (m => map daysInMonth (fromYmd 2024 m 15)) [1..=12])

test "isLeapYear follows the 4, 100 and 400 rule on both sides of year 0" =
  expectEqual
    [True, False, True, False, True, True, False, True, False]
    (map isLeapYear [2024, 2023, 2000, 1900, 0, -4, -100, -400, -1])

prop "isLeapYear agrees with the rule as the calendar states it" (y : Int) =
  isLeapYear (y % 1000000) == refLeap (y % 1000000)

-- # ISO 8601 text

test "formatIso pads the month and the day and signs a year outside 0 to 9999" = expectAll
  [
    expectEqual (Some "2024-03-05") (map formatIso (fromYmd 2024 3 5)),
    expectEqual (Some "0001-01-01") (map formatIso (fromYmd 1 1 1)),
    expectEqual (Some "0000-12-31") (map formatIso (fromYmd 0 12 31)),
    expectEqual (Some "9999-12-31") (map formatIso (fromYmd 9999 12 31)),
    expectEqual (Some "+10000-01-01") (map formatIso (fromYmd 10000 1 1)),
    expectEqual (Some "-0001-12-31") (map formatIso (fromYmd (-1) 12 31)),
    expectEqual (Some "-0044-03-15") (map formatIso (fromYmd (-44) 3 15)),
    expectEqual (Some "+999999-12-31") (map formatIso (fromYmd 999999 12 31)),
    expectEqual (Some "-999999-01-01") (map formatIso (fromYmd (-999999) 1 1)),
  ]

test "parseIso reads what formatIso writes" = expectAll [
  expectEqual (Some (2024, 3, 5)) (map ymd (parseIso "2024-03-05")),
  expectEqual (Some (2024, 2, 29)) (map ymd (parseIso "2024-02-29")),
  expectEqual (Some (0, 1, 1)) (map ymd (parseIso "0000-01-01")),
  expectEqual (Some (10000, 1, 1)) (map ymd (parseIso "+10000-01-01")),
  expectEqual (Some (-44, 3, 15)) (map ymd (parseIso "-0044-03-15")),
  expectEqual (Some (999999, 12, 31)) (map ymd (parseIso "+999999-12-31")),
]

test "parseIso refuses a day the month does not have" = expectAll [
  expectEqual None (parseIso "2023-02-29"),
  expectEqual None (parseIso "2024-02-30"),
  expectEqual None (parseIso "2024-04-31"),
  expectEqual None (parseIso "2024-13-01"),
  expectEqual None (parseIso "2024-00-10"),
  expectEqual None (parseIso "2024-01-00"),
]

test "parseIso refuses text formatIso never writes" = expectAll [
  expectEqual None (parseIso "2024-3-5"),
  expectEqual None (parseIso "24-03-05"),
  expectEqual None (parseIso "2024-03-05 "),
  expectEqual None (parseIso " 2024-03-05"),
  expectEqual None (parseIso "2024-03-05T00:00:00Z"),
  expectEqual None (parseIso "2024/03/05"),
  expectEqual None (parseIso "20240305"),
  expectEqual None (parseIso "+2024-03-05"),
  expectEqual None (parseIso "-0000-01-01"),
  expectEqual None (parseIso "10000-01-01"),
  expectEqual None (parseIso "+1000000-01-01"),
  expectEqual None (parseIso ""),
]

prop "parseIso inverts formatIso" (n : Int) =
  let d = fromEpochDays (someDays n)
  parseIso (formatIso d) == Some d

prop "Display Date is formatIso" (n : Int) =
  let d = fromEpochDays (someDays n)
  display d == formatIso d

-- # Order

prop "Ord Date agrees with the day count" (a : Int) (b : Int) =
  compare (fromEpochDays (someDays a)) (fromEpochDays (someDays b))
    == compare (someDays a) (someDays b)

-- # The clock

test "today is a date after this module was written" =
  expectAtLeast 2026 (year (today ()))
# DESUGAR
(DUse false (UseGroup ("time" "date") ((mem "Date" false) (mem "Weekday" true) (mem "addDays" false) (mem "day" false) (mem "dayOfYear" false) (mem "daysBetween" false) (mem "daysInMonth" false) (mem "formatIso" false) (mem "fromEpochDays" false) (mem "fromYmd" false) (mem "isLeapYear" false) (mem "month" false) (mem "parseIso" false) (mem "toEpochDays" false) (mem "today" false) (mem "weekday" false) (mem "year" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectEqual" false))))
(DTypeSig false "ymd" (TyFun (TyCon "Date") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "ymd" ((PVar "d")) (ETuple (EApp (EVar "year") (EVar "d")) (EApp (EVar "month") (EVar "d")) (EApp (EVar "day") (EVar "d"))))
(DTypeSig false "refLeap" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "refLeap" ((PVar "y")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 400))) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 4))) (ELit (LInt 0))) (EBinOp "/=" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 100))) (ELit (LInt 0))))))
(DTypeSig false "refLength" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "refLength" (PWild (PLit (LInt 1))) (ELit (LInt 31)))
(DFunDef false "refLength" ((PVar "y") (PLit (LInt 2))) (EIf (EApp (EVar "refLeap") (EVar "y")) (ELit (LInt 29)) (ELit (LInt 28))))
(DFunDef false "refLength" (PWild (PLit (LInt 3))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 4))) (ELit (LInt 30)))
(DFunDef false "refLength" (PWild (PLit (LInt 5))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 6))) (ELit (LInt 30)))
(DFunDef false "refLength" (PWild (PLit (LInt 7))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 8))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 9))) (ELit (LInt 30)))
(DFunDef false "refLength" (PWild (PLit (LInt 10))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 11))) (ELit (LInt 30)))
(DFunDef false "refLength" (PWild (PLit (LInt 12))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild PWild) (ELit (LInt 0)))
(DTypeSig false "refNext" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "refNext" ((PTuple (PVar "y") (PVar "m") (PVar "d"))) (EIf (EBinOp "<" (EVar "d") (EApp (EApp (EVar "refLength") (EVar "y")) (EVar "m"))) (ETuple (EVar "y") (EVar "m") (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EIf (EBinOp "<" (EVar "m") (ELit (LInt 12))) (ETuple (EVar "y") (EBinOp "+" (EVar "m") (ELit (LInt 1))) (ELit (LInt 1))) (EIf (EVar "otherwise") (ETuple (EBinOp "+" (EVar "y") (ELit (LInt 1))) (ELit (LInt 1)) (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "someDays" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "someDays" ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 300000000))))
(DTest false "fromYmd builds the date its arguments name" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 3)) (ELit (LInt 5))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EUnOp "-" (ELit (LInt 44))) (ELit (LInt 3)) (ELit (LInt 15))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 44)))) (ELit (LInt 3))) (ELit (LInt 15))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 1))))))))
(DTest false "fromYmd accepts the first and last day of each month of a leap year" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (EVar "m") (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (EVar "m") (EApp (EApp (EVar "refLength") (ELit (LInt 2024))) (EVar "m")))))) (ETuple (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (EVar "m")) (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (EVar "m")) (EApp (EApp (EVar "refLength") (ELit (LInt 2024))) (EVar "m")))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true))))
(DTest false "fromYmd refuses a month outside 1 to 12" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 0))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 13))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 5)))))))
(DTest false "fromYmd refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 32)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (ELit (LInt 4))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 29)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 30)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1900))) (ELit (LInt 2))) (ELit (LInt 29)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "fromYmd keeps February 29th in a year divisible by 400" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2000)) (ELit (LInt 2)) (ELit (LInt 29))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))))))
(DTest false "fromYmd accepts years from -999999 to 999999 and no others" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 999999)) (ELit (LInt 12)) (ELit (LInt 31))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EUnOp "-" (ELit (LInt 999999))) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1000000))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 1000000)))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 4000000000000000000))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 4000000000000000000)))) (ELit (LInt 1))) (ELit (LInt 1)))))))
(DProp false "fromYmd accepts exactly the days the month table has" ((pp "y" (TyCon "Int")) (pp "m" (TyCon "Int")) (pp "d" (TyCon "Int"))) (EBlock (DoLet false false (PVar "yy") (EBinOp "+" (ELit (LInt 1600)) (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 900))))) (DoLet false false (PVar "mm") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "m")) (ELit (LInt 16))) (ELit (LInt 1)))) (DoLet false false (PVar "dd") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "d")) (ELit (LInt 35))) (ELit (LInt 1)))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (EVar "yy")) (EVar "mm")) (EVar "dd"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "dd") (ELit (LInt 1))) (EBinOp "<=" (EVar "dd") (EApp (EApp (EVar "refLength") (EVar "yy")) (EVar "mm")))) (EApp (EVar "Some") (ETuple (EVar "yy") (EVar "mm") (EVar "dd"))) (EVar "None"))))))
(DTest false "toEpochDays counts from 1970-01-01" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 1))))) (EApp (EApp (EVar "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 19782)))) (EApp (EApp (EVar "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 11016)))) (EApp (EApp (EVar "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 719468))))) (EApp (EApp (EVar "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 0))) (ELit (LInt 3))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 141427))))) (EApp (EApp (EVar "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1582))) (ELit (LInt 10))) (ELit (LInt 15))))))))
(DTest false "fromEpochDays reads the same anchors back" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1970)) (ELit (LInt 1)) (ELit (LInt 1)))) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1969)) (ELit (LInt 12)) (ELit (LInt 31)))) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2024)) (ELit (LInt 2)) (ELit (LInt 29)))) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (ELit (LInt 19782))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 3)) (ELit (LInt 1)))) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EUnOp "-" (ELit (LInt 719468)))))))))
(DProp false "toEpochDays inverts fromEpochDays" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "toEpochDays") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (EApp (EVar "someDays") (EVar "n"))))
(DProp false "the next day count is the next day of the month table" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EBinOp "+" (EApp (EVar "someDays") (EVar "n")) (ELit (LInt 1))))) (EApp (EVar "refNext") (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))))))
(DTest false "the first and last supported days round-trip through their day counts" (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (EVar "ymd")) (EVar "d"))) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EApp (EVar "toEpochDays") (EVar "x")))))) (EVar "d"))))) (EListLit (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31)))))))
(DTest false "addDays crosses a month end, a leap day and a year end" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 2)) (ELit (LInt 29))))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2023)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 28))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2023)) (ELit (LInt 12)) (ELit (LInt 31))))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (EUnOp "-" (ELit (LInt 1)))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2025)) (ELit (LInt 2)) (ELit (LInt 28))))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 365))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 3)) (ELit (LInt 5))))) (EApp (EApp (EVar "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 0))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))))))))
(DTest false "daysBetween is end minus start, negative when end is earlier" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 366)))) (EApp (EApp (EApp (EVar "map2") (EVar "daysBetween")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2025))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 366))))) (EApp (EApp (EApp (EVar "map2") (EVar "daysBetween")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2025))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EApp (EVar "map2") (EVar "daysBetween")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5)))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EApp (EApp (EVar "map2") (EVar "daysBetween")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 2))))))))
(DProp false "addDays (daysBetween a b) a == b" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "start") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "a")))) (DoLet false false (PVar "end") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "b")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "addDays") (EApp (EApp (EVar "daysBetween") (EVar "start")) (EVar "end"))) (EVar "start")) (EVar "end")))))
(DProp false "daysBetween a (addDays n a) == n" ((pp "a" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "start") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "a")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "daysBetween") (EVar "start")) (EApp (EApp (EVar "addDays") (EBinOp "%" (EVar "n") (ELit (LInt 1000000)))) (EVar "start"))) (EBinOp "%" (EVar "n") (ELit (LInt 1000000)))))))
(DTypeSig false "wd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Weekday") (TyCon "Int")))))))
(DFunDef false "wd" ((PVar "y") (PVar "m") (PVar "d")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EApp (EVar "weekday") (EVar "x")) (EApp (EVar "dayOfYear") (EVar "x"))))) (EApp (EApp (EApp (EVar "fromYmd") (EVar "y")) (EVar "m")) (EVar "d"))))
(DTest false "weekday and dayOfYear on dates the calendar fixes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Thursday") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Wednesday") (ELit (LInt 365))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Tuesday") (ELit (LInt 60))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Sunday") (ELit (LInt 366))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 2000))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Thursday") (ELit (LInt 60))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1900))) (ELit (LInt 3))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Tuesday") (ELit (LInt 366))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 2024))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Monday") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Sunday") (ELit (LInt 201))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1969))) (ELit (LInt 7))) (ELit (LInt 20)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Wednesday") (ELit (LInt 61))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 0))) (ELit (LInt 3))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Friday") (ELit (LInt 288))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1582))) (ELit (LInt 10))) (ELit (LInt 15)))))))
(DProp false "one day later is the next weekday" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (DoLet false false (PVar "next") (EMatch (EApp (EVar "weekday") (EVar "d")) (arm (PCon "Monday") () (EVar "Tuesday")) (arm (PCon "Tuesday") () (EVar "Wednesday")) (arm (PCon "Wednesday") () (EVar "Thursday")) (arm (PCon "Thursday") () (EVar "Friday")) (arm (PCon "Friday") () (EVar "Saturday")) (arm (PCon "Saturday") () (EVar "Sunday")) (arm (PCon "Sunday") () (EVar "Monday")))) (DoExpr (EBinOp "==" (EApp (EVar "weekday") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))) (EVar "next")))))
(DProp false "dayOfYear counts the days since January 1st" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (ELam ((PVar "jan1")) (EBinOp "+" (EApp (EApp (EVar "daysBetween") (EVar "jan1")) (EVar "d")) (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "fromYmd") (EApp (EVar "year") (EVar "d"))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EVar "Some") (EApp (EVar "dayOfYear") (EVar "d")))))))
(DTest false "daysInMonth follows the month table in a common year and a leap year" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EVar "Some") (EApp (EApp (EVar "refLength") (ELit (LInt 2023))) (EVar "m"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true)) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EVar "Some") (EApp (EApp (EVar "refLength") (ELit (LInt 2024))) (EVar "m"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true)))) (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (EVar "daysInMonth")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (EVar "m")) (ELit (LInt 1)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true)) (EApp (EApp (EVar "map") (ELam ((PVar "m")) (EApp (EApp (EVar "map") (EVar "daysInMonth")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (EVar "m")) (ELit (LInt 15)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true)))))
(DTest false "isLeapYear follows the 4, 100 and 400 rule on both sides of year 0" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "False") (EVar "True") (EVar "False") (EVar "True") (EVar "True") (EVar "False") (EVar "True") (EVar "False"))) (EApp (EApp (EVar "map") (EVar "isLeapYear")) (EListLit (ELit (LInt 2024)) (ELit (LInt 2023)) (ELit (LInt 2000)) (ELit (LInt 1900)) (ELit (LInt 0)) (EUnOp "-" (ELit (LInt 4))) (EUnOp "-" (ELit (LInt 100))) (EUnOp "-" (ELit (LInt 400))) (EUnOp "-" (ELit (LInt 1)))))))
(DProp false "isLeapYear agrees with the rule as the calendar states it" ((pp "y" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "isLeapYear") (EBinOp "%" (EVar "y") (ELit (LInt 1000000)))) (EApp (EVar "refLeap") (EBinOp "%" (EVar "y") (ELit (LInt 1000000))))))
(DTest false "formatIso pads the month and the day and signs a year outside 0 to 9999" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "2024-03-05")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0001-01-01")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0000-12-31")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 0))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "9999-12-31")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 9999))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+10000-01-01")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 10000))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-0001-12-31")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-0044-03-15")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 44)))) (ELit (LInt 3))) (ELit (LInt 15))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+999999-12-31")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-999999-01-01")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))))))))
(DTest false "parseIso reads what formatIso writes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 3)) (ELit (LInt 5))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 2)) (ELit (LInt 29))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "2024-02-29"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "0000-01-01"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 10000)) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "+10000-01-01"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EUnOp "-" (ELit (LInt 44))) (ELit (LInt 3)) (ELit (LInt 15))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "-0044-03-15"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 999999)) (ELit (LInt 12)) (ELit (LInt 31))))) (EApp (EApp (EVar "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "+999999-12-31"))))))))
(DTest false "parseIso refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-02-29")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-04-31")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-13-01")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-00-10")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-01-00")))))))
(DTest false "parseIso refuses text formatIso never writes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-3-5")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "24-03-05")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05 ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString " 2024-03-05")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024/03/05")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "20240305")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "+2024-03-05")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "-0000-01-01")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "10000-01-01")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "+1000000-01-01")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "")))))))
(DProp false "parseIso inverts formatIso" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "d"))) (EApp (EVar "Some") (EVar "d"))))))
(DProp false "Display Date is formatIso" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EVar "display") (EVar "d")) (EApp (EVar "formatIso") (EVar "d"))))))
(DProp false "Ord Date agrees with the day count" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "compare") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "a")))) (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "b")))) (EApp (EApp (EVar "compare") (EApp (EVar "someDays") (EVar "a"))) (EApp (EVar "someDays") (EVar "b")))))
(DTest false "today is a date after this module was written" (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 2026))) (EApp (EVar "year") (EApp (EVar "today") (ELit LUnit)))))
# MARK
(DUse false (UseGroup ("time" "date") ((mem "Date" false) (mem "Weekday" true) (mem "addDays" false) (mem "day" false) (mem "dayOfYear" false) (mem "daysBetween" false) (mem "daysInMonth" false) (mem "formatIso" false) (mem "fromEpochDays" false) (mem "fromYmd" false) (mem "isLeapYear" false) (mem "month" false) (mem "parseIso" false) (mem "toEpochDays" false) (mem "today" false) (mem "weekday" false) (mem "year" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectEqual" false))))
(DTypeSig false "ymd" (TyFun (TyCon "Date") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "ymd" ((PVar "d")) (ETuple (EApp (EVar "year") (EVar "d")) (EApp (EVar "month") (EVar "d")) (EApp (EVar "day") (EVar "d"))))
(DTypeSig false "refLeap" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "refLeap" ((PVar "y")) (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 400))) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 4))) (ELit (LInt 0))) (EBinOp "/=" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 100))) (ELit (LInt 0))))))
(DTypeSig false "refLength" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "refLength" (PWild (PLit (LInt 1))) (ELit (LInt 31)))
(DFunDef false "refLength" ((PVar "y") (PLit (LInt 2))) (EIf (EApp (EVar "refLeap") (EVar "y")) (ELit (LInt 29)) (ELit (LInt 28))))
(DFunDef false "refLength" (PWild (PLit (LInt 3))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 4))) (ELit (LInt 30)))
(DFunDef false "refLength" (PWild (PLit (LInt 5))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 6))) (ELit (LInt 30)))
(DFunDef false "refLength" (PWild (PLit (LInt 7))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 8))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 9))) (ELit (LInt 30)))
(DFunDef false "refLength" (PWild (PLit (LInt 10))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild (PLit (LInt 11))) (ELit (LInt 30)))
(DFunDef false "refLength" (PWild (PLit (LInt 12))) (ELit (LInt 31)))
(DFunDef false "refLength" (PWild PWild) (ELit (LInt 0)))
(DTypeSig false "refNext" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "refNext" ((PTuple (PVar "y") (PVar "m") (PVar "d"))) (EIf (EBinOp "<" (EVar "d") (EApp (EApp (EVar "refLength") (EVar "y")) (EVar "m"))) (ETuple (EVar "y") (EVar "m") (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EIf (EBinOp "<" (EVar "m") (ELit (LInt 12))) (ETuple (EVar "y") (EBinOp "+" (EVar "m") (ELit (LInt 1))) (ELit (LInt 1))) (EIf (EVar "otherwise") (ETuple (EBinOp "+" (EVar "y") (ELit (LInt 1))) (ELit (LInt 1)) (ELit (LInt 1))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "someDays" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "someDays" ((PVar "n")) (EBinOp "%" (EVar "n") (ELit (LInt 300000000))))
(DTest false "fromYmd builds the date its arguments name" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 3)) (ELit (LInt 5))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EUnOp "-" (ELit (LInt 44))) (ELit (LInt 3)) (ELit (LInt 15))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 44)))) (ELit (LInt 3))) (ELit (LInt 15))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 1))))))))
(DTest false "fromYmd accepts the first and last day of each month of a leap year" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (EVar "m") (ELit (LInt 1)))) (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (EVar "m") (EApp (EApp (EVar "refLength") (ELit (LInt 2024))) (EVar "m")))))) (ETuple (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (EVar "m")) (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (EVar "m")) (EApp (EApp (EVar "refLength") (ELit (LInt 2024))) (EVar "m")))))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true))))
(DTest false "fromYmd refuses a month outside 1 to 12" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 0))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 13))) (ELit (LInt 5)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 5)))))))
(DTest false "fromYmd refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 32)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (ELit (LInt 4))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 29)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 30)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1900))) (ELit (LInt 2))) (ELit (LInt 29)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "fromYmd keeps February 29th in a year divisible by 400" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2000)) (ELit (LInt 2)) (ELit (LInt 29))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))))))
(DTest false "fromYmd accepts years from -999999 to 999999 and no others" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 999999)) (ELit (LInt 12)) (ELit (LInt 31))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EUnOp "-" (ELit (LInt 999999))) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1000000))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 1000000)))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 4000000000000000000))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 4000000000000000000)))) (ELit (LInt 1))) (ELit (LInt 1)))))))
(DProp false "fromYmd accepts exactly the days the month table has" ((pp "y" (TyCon "Int")) (pp "m" (TyCon "Int")) (pp "d" (TyCon "Int"))) (EBlock (DoLet false false (PVar "yy") (EBinOp "+" (ELit (LInt 1600)) (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 900))))) (DoLet false false (PVar "mm") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "m")) (ELit (LInt 16))) (ELit (LInt 1)))) (DoLet false false (PVar "dd") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "d")) (ELit (LInt 35))) (ELit (LInt 1)))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EApp (EApp (EVar "fromYmd") (EVar "yy")) (EVar "mm")) (EVar "dd"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "dd") (ELit (LInt 1))) (EBinOp "<=" (EVar "dd") (EApp (EApp (EVar "refLength") (EVar "yy")) (EVar "mm")))) (EApp (EVar "Some") (ETuple (EVar "yy") (EVar "mm") (EVar "dd"))) (EVar "None"))))))
(DTest false "toEpochDays counts from 1970-01-01" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 19782)))) (EApp (EApp (EMethodRef "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 11016)))) (EApp (EApp (EMethodRef "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 719468))))) (EApp (EApp (EMethodRef "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 0))) (ELit (LInt 3))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 141427))))) (EApp (EApp (EMethodRef "map") (EVar "toEpochDays")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1582))) (ELit (LInt 10))) (ELit (LInt 15))))))))
(DTest false "fromEpochDays reads the same anchors back" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1970)) (ELit (LInt 1)) (ELit (LInt 1)))) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 1969)) (ELit (LInt 12)) (ELit (LInt 31)))) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 2024)) (ELit (LInt 2)) (ELit (LInt 29)))) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (ELit (LInt 19782))))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 3)) (ELit (LInt 1)))) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EUnOp "-" (ELit (LInt 719468)))))))))
(DProp false "toEpochDays inverts fromEpochDays" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "toEpochDays") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (EApp (EVar "someDays") (EVar "n"))))
(DProp false "the next day count is the next day of the month table" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EBinOp "+" (EApp (EVar "someDays") (EVar "n")) (ELit (LInt 1))))) (EApp (EVar "refNext") (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))))))
(DTest false "the first and last supported days round-trip through their day counts" (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EVar "d"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EVar "ymd") (EApp (EVar "fromEpochDays") (EApp (EVar "toEpochDays") (EVar "x")))))) (EVar "d"))))) (EListLit (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31)))))))
(DTest false "addDays crosses a month end, a leap day and a year end" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 2)) (ELit (LInt 29))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2023)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 28))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2023)) (ELit (LInt 12)) (ELit (LInt 31))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (EUnOp "-" (ELit (LInt 1)))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2025)) (ELit (LInt 2)) (ELit (LInt 28))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 365))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 3)) (ELit (LInt 5))))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (EApp (EVar "ymd") (EApp (EApp (EVar "addDays") (ELit (LInt 0))) (EVar "d"))))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))))))))
(DTest false "daysBetween is end minus start, negative when end is earlier" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 366)))) (EApp (EApp (EApp (EDictApp "map2") (EVar "daysBetween")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2025))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 366))))) (EApp (EApp (EApp (EDictApp "map2") (EVar "daysBetween")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2025))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EApp (EDictApp "map2") (EVar "daysBetween")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5)))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EApp (EApp (EDictApp "map2") (EVar "daysBetween")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 2))))))))
(DProp false "addDays (daysBetween a b) a == b" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "start") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "a")))) (DoLet false false (PVar "end") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "b")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "addDays") (EApp (EApp (EVar "daysBetween") (EVar "start")) (EVar "end"))) (EVar "start")) (EVar "end")))))
(DProp false "daysBetween a (addDays n a) == n" ((pp "a" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "start") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "a")))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "daysBetween") (EVar "start")) (EApp (EApp (EVar "addDays") (EBinOp "%" (EVar "n") (ELit (LInt 1000000)))) (EVar "start"))) (EBinOp "%" (EVar "n") (ELit (LInt 1000000)))))))
(DTypeSig false "wd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyTuple (TyCon "Weekday") (TyCon "Int")))))))
(DFunDef false "wd" ((PVar "y") (PVar "m") (PVar "d")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EApp (EVar "weekday") (EVar "x")) (EApp (EVar "dayOfYear") (EVar "x"))))) (EApp (EApp (EApp (EVar "fromYmd") (EVar "y")) (EVar "m")) (EVar "d"))))
(DTest false "weekday and dayOfYear on dates the calendar fixes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Thursday") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Wednesday") (ELit (LInt 365))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Tuesday") (ELit (LInt 60))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Sunday") (ELit (LInt 366))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 2000))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Thursday") (ELit (LInt 60))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1900))) (ELit (LInt 3))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Tuesday") (ELit (LInt 366))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 2024))) (ELit (LInt 12))) (ELit (LInt 31)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Monday") (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Sunday") (ELit (LInt 201))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1969))) (ELit (LInt 7))) (ELit (LInt 20)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Wednesday") (ELit (LInt 61))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 0))) (ELit (LInt 3))) (ELit (LInt 1)))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EVar "Friday") (ELit (LInt 288))))) (EApp (EApp (EApp (EVar "wd") (ELit (LInt 1582))) (ELit (LInt 10))) (ELit (LInt 15)))))))
(DProp false "one day later is the next weekday" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (DoLet false false (PVar "next") (EMatch (EApp (EVar "weekday") (EVar "d")) (arm (PCon "Monday") () (EVar "Tuesday")) (arm (PCon "Tuesday") () (EVar "Wednesday")) (arm (PCon "Wednesday") () (EVar "Thursday")) (arm (PCon "Thursday") () (EVar "Friday")) (arm (PCon "Friday") () (EVar "Saturday")) (arm (PCon "Saturday") () (EVar "Sunday")) (arm (PCon "Sunday") () (EVar "Monday")))) (DoExpr (EBinOp "==" (EApp (EVar "weekday") (EApp (EApp (EVar "addDays") (ELit (LInt 1))) (EVar "d"))) (EVar "next")))))
(DProp false "dayOfYear counts the days since January 1st" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (ELam ((PVar "jan1")) (EBinOp "+" (EApp (EApp (EVar "daysBetween") (EVar "jan1")) (EVar "d")) (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "fromYmd") (EApp (EVar "year") (EVar "d"))) (ELit (LInt 1))) (ELit (LInt 1)))) (EApp (EVar "Some") (EApp (EVar "dayOfYear") (EVar "d")))))))
(DTest false "daysInMonth follows the month table in a common year and a leap year" (EApp (EApp (EVar "expectEqual") (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EVar "Some") (EApp (EApp (EVar "refLength") (ELit (LInt 2023))) (EVar "m"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EVar "Some") (EApp (EApp (EVar "refLength") (ELit (LInt 2024))) (EVar "m"))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true)))) (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (EVar "daysInMonth")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2023))) (EVar "m")) (ELit (LInt 1)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true)) (EApp (EApp (EMethodRef "map") (ELam ((PVar "m")) (EApp (EApp (EMethodRef "map") (EVar "daysInMonth")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (EVar "m")) (ELit (LInt 15)))))) (ERangeList (ELit (LInt 1)) (ELit (LInt 12)) true)))))
(DTest false "isLeapYear follows the 4, 100 and 400 rule on both sides of year 0" (EApp (EApp (EVar "expectEqual") (EListLit (EVar "True") (EVar "False") (EVar "True") (EVar "False") (EVar "True") (EVar "True") (EVar "False") (EVar "True") (EVar "False"))) (EApp (EApp (EMethodRef "map") (EVar "isLeapYear")) (EListLit (ELit (LInt 2024)) (ELit (LInt 2023)) (ELit (LInt 2000)) (ELit (LInt 1900)) (ELit (LInt 0)) (EUnOp "-" (ELit (LInt 4))) (EUnOp "-" (ELit (LInt 100))) (EUnOp "-" (ELit (LInt 400))) (EUnOp "-" (ELit (LInt 1)))))))
(DProp false "isLeapYear agrees with the rule as the calendar states it" ((pp "y" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "isLeapYear") (EBinOp "%" (EVar "y") (ELit (LInt 1000000)))) (EApp (EVar "refLeap") (EBinOp "%" (EVar "y") (ELit (LInt 1000000))))))
(DTest false "formatIso pads the month and the day and signs a year outside 0 to 9999" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "2024-03-05")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0001-01-01")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "0000-12-31")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 0))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "9999-12-31")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 9999))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+10000-01-01")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 10000))) (ELit (LInt 1))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-0001-12-31")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-0044-03-15")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 44)))) (ELit (LInt 3))) (ELit (LInt 15))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+999999-12-31")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-999999-01-01")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromYmd") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))))))))
(DTest false "parseIso reads what formatIso writes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 3)) (ELit (LInt 5))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2024)) (ELit (LInt 2)) (ELit (LInt 29))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "2024-02-29"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "0000-01-01"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 10000)) (ELit (LInt 1)) (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "+10000-01-01"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (EUnOp "-" (ELit (LInt 44))) (ELit (LInt 3)) (ELit (LInt 15))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "-0044-03-15"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 999999)) (ELit (LInt 12)) (ELit (LInt 31))))) (EApp (EApp (EMethodRef "map") (EVar "ymd")) (EApp (EVar "parseIso") (ELit (LString "+999999-12-31"))))))))
(DTest false "parseIso refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-02-29")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-04-31")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-13-01")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-00-10")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-01-00")))))))
(DTest false "parseIso refuses text formatIso never writes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-3-5")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "24-03-05")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05 ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString " 2024-03-05")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024/03/05")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "20240305")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "+2024-03-05")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "-0000-01-01")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "10000-01-01")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "+1000000-01-01")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "")))))))
(DProp false "parseIso inverts formatIso" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "d"))) (EApp (EVar "Some") (EVar "d"))))))
(DProp false "Display Date is formatIso" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EMethodRef "display") (EVar "d")) (EApp (EVar "formatIso") (EVar "d"))))))
(DProp false "Ord Date agrees with the day count" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "a")))) (EApp (EVar "fromEpochDays") (EApp (EVar "someDays") (EVar "b")))) (EApp (EApp (EMethodRef "compare") (EApp (EVar "someDays") (EVar "a"))) (EApp (EVar "someDays") (EVar "b")))))
(DTest false "today is a date after this module was written" (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 2026))) (EApp (EVar "year") (EApp (EVar "today") (ELit LUnit)))))
