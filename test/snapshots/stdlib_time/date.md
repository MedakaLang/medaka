# META
source_lines=369
stages=DESUGAR,MARK
# SOURCE
{- | A calendar date, with no time of day.

   A `Date` is always a day the proleptic Gregorian calendar has, in a year
   from -999999 to 999999; year 0 is the year before year 1. `fromYmd` builds
   one from a year, a month and a day and answers `None` for a day that does
   not exist, and `year`, `month` and `day` read it back. `fromEpochDays` and
   `toEpochDays` convert to and from a count of days since 1970-01-01,
   `addDays` and `daysBetween` do arithmetic in whole days, `addMonths` and
   `addYears` in calendar months and years, and `weekday`,
   `dayOfYear`, `daysInMonth` and `isLeapYear` read the calendar. `formatIso`
   and `parseIso` convert to and from ISO 8601 text. `today` reads the host
   clock.

   The module `time.date_time` puts a date and a time of day together. -}

-- The day counts use Howard Hinnant's days-from-civil / civil-from-days
-- algorithm: pure Int arithmetic, correct across leap years and before 1970.
-- Medaka's `/` truncates toward zero, as Hinnant's `era` adjustments assume,
-- so they are used verbatim.

import int.{floorDiv, floorMod}
import int as Int
import regex.{Regex, compileOrPanic, find as reFind}
import string.{padLeft}

{- | A calendar date.

   Dates compare in chronological order. -}
export data Date = Date {
  year : Int,
  month : Int,
  day : Int,
} deriving (Eq, Ord, Debug)

-- | A day of the week, in ISO 8601 order: Monday first, Sunday last.
public export data Weekday =
  | Monday
  | Tuesday
  | Wednesday
  | Thursday
  | Friday
  | Saturday
  | Sunday
  deriving (Eq, Ord, Debug)

-- The supported years. Every day in them has a day count, a count of seconds
-- and a count of milliseconds since 1970 that fits an `Int` with room to
-- subtract two of them.
minYear : Int
minYear = 0 - 999999

maxYear : Int
maxYear = 999999

outsideYears : String
outsideYears = "time.date: the date is outside the years -999999 to 999999"

-- Days since 1970-01-01 for a year, month and day. Hinnant's days_from_civil.
daysFromCivil : Int -> Int -> Int -> Int
daysFromCivil y0 m d =
  let y = if m <= 2 then y0 - 1 else y0
  let era = (if y >= 0 then y else y - 399) / 400
  let yoe = y - era * 400
  let mp = if m > 2 then m - 3 else m + 9
  let doy = (153 * mp + 2) / 5 + d - 1
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146097 + doe - 719468

-- The year, month and day at a day count since 1970-01-01. Hinnant's
-- civil_from_days.
civilFromDays : Int -> (Int, Int, Int)
civilFromDays z0 =
  let z = z0 + 719468
  let era = (if z >= 0 then z else z - 146096) / 146097
  let doe = z - era * 146097
  let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  let y = yoe + era * 400
  let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp = (5 * doy + 2) / 153
  let d = doy - (153 * mp + 2) / 5 + 1
  let m = if mp < 10 then mp + 3 else mp - 9
  (if m <= 2 then y + 1 else y, m, d)

{- | Whether a year is a leap year of the proleptic Gregorian calendar.

   > isLeapYear 2024
   True
   > isLeapYear 1900
   False
   > isLeapYear 2000
   True -}
export
isLeapYear : Int -> Bool
isLeapYear y = y % 4 == 0 && (y % 100 /= 0 || y % 400 == 0)

-- The number of days in month `m`, from 1 to 12, of year `y`.
monthLength : Int -> Int -> Int
monthLength y m
  | m == 2 = if isLeapYear y then 29 else 28
  | m == 4 || m == 6 || m == 9 || m == 11 = 30
  | otherwise = 31

{- | The date with this year, month and day, or `None` when there is none.

   The month must be from 1 to 12 and the day a day that month has in that
   year. A year outside -999999 to 999999 is `None` too.

   > map formatIso (fromYmd 2024 2 29)
   Some "2024-02-29"
   > fromYmd 2023 2 29
   None
   > fromYmd 2024 13 1
   None -}
export
fromYmd : Int -> Int -> Int -> Option Date
fromYmd y m d =
  if y >= minYear
    && y <= maxYear
    && m >= 1
    && m <= 12
    && d >= 1
    && d <= monthLength y m then
    Some Date { year = y, month = m, day = d }
  else
    None

{- | The year of the date. Year 0 is the year before year 1.

   > year (fromEpochDays 0)
   1970 -}
export
year : Date -> Int
year d = d.year

{- | The month of the date, from 1 for January to 12.

   > month (fromEpochDays 31)
   2 -}
export
month : Date -> Int
month d = d.month

{- | The day of the month, from 1.

   > day (fromEpochDays 31)
   1 -}
export
day : Date -> Int
day d = d.day

minEpochDays : Int
minEpochDays = daysFromCivil minYear 1 1

maxEpochDays : Int
maxEpochDays = daysFromCivil maxYear 12 31

{- | The date a number of days after 1970-01-01, or before it when the
   number is negative.

   Panics when the date is outside the years -999999 to 999999.

   > formatIso (fromEpochDays 0)
   "1970-01-01"
   > formatIso (fromEpochDays 19782)
   "2024-02-29"
   > formatIso (fromEpochDays (0 - 1))
   "1969-12-31" -}
export
fromEpochDays : Int -> Date
fromEpochDays n =
  if n < minEpochDays || n > maxEpochDays then
    panic outsideYears
  else match civilFromDays n
    (y, m, d) => Date { year = y, month = m, day = d }

{- | The number of days from 1970-01-01 to the date, negative before it. The
   inverse of `fromEpochDays`.

   > map toEpochDays (fromYmd 2024 2 29)
   Some 19782 -}
export
toEpochDays : Date -> Int
toEpochDays d = daysFromCivil d.year d.month d.day

{- | The date a number of days later, or earlier when the number is
   negative.

   Panics when the result is outside the years -999999 to 999999.

   > map (d => formatIso (addDays 1 d)) (fromYmd 2024 2 28)
   Some "2024-02-29"
   > map (d => formatIso (addDays (0 - 1) d)) (fromYmd 2024 1 1)
   Some "2023-12-31" -}
export
addDays : Int -> Date -> Date
addDays n d = fromEpochDays (toEpochDays d + n)

-- A count of months since January of year 0, negative before it.
monthIndex : Date -> Int
monthIndex d = d.year * 12 + (d.month - 1)

-- The date in year `y` and month `m` with the day `d`, or the month's last
-- day when it is shorter. The year must already be in range.
clampedDate : Int -> Int -> Int -> Date
clampedDate y m d = Date { year = y, month = m, day = min d (monthLength y m) }

{- | The date a number of months later, or earlier when the number is
   negative.

   The day of the month stays the same when the new month has it, and is
   otherwise the new month's last day: January 31st plus one month is
   February 28th, or February 29th in a leap year.
   Panics when the result is outside the years -999999 to 999999.

   > map (d => formatIso (addMonths 1 d)) (fromYmd 2024 1 31)
   Some "2024-02-29"
   > map (d => formatIso (addMonths (-2) d)) (fromYmd 2024 1 15)
   Some "2023-11-15" -}
export
addMonths : Int -> Date -> Date
addMonths n d =
  let from = monthIndex d
  if n < minYear * 12 - from || n > maxYear * 12 + 11 - from then
    panic outsideYears
  else
    let to = from + n
    clampedDate (floorDiv to 12) (floorMod to 12 + 1) d.day

{- | The date a number of years later, or earlier when the number is
   negative.

   February 29th becomes February 28th in a year that is not a leap year,
   and every other date keeps its month and day. `addYears n` is
   `addMonths (12 * n)`.
   Panics when the result is outside the years -999999 to 999999.

   > map (d => formatIso (addYears 1 d)) (fromYmd 2024 2 29)
   Some "2025-02-28"
   > map (d => formatIso (addYears 4 d)) (fromYmd 2024 2 29)
   Some "2028-02-29" -}
export
addYears : Int -> Date -> Date
addYears n d =
  if n < minYear - d.year || n > maxYear - d.year then
    panic outsideYears
  else
    clampedDate (d.year + n) d.month d.day

{- | The number of days from `start` to `end`, negative when `end` is
   earlier.

   `addDays (daysBetween start end) start` is `end`.

   > daysBetween (fromEpochDays 0) (fromEpochDays 365)
   365 -}
export
daysBetween : Date -> Date -> Int
daysBetween start end = toEpochDays end - toEpochDays start

{- | The day of the week of the date.

   > weekday (fromEpochDays 0)
   Thursday
   > map weekday (fromYmd 2000 2 29)
   Some Tuesday -}
export
weekday : Date -> Weekday
weekday d = match floorMod (toEpochDays d) 7
  0 => Thursday
  1 => Friday
  2 => Saturday
  3 => Sunday
  4 => Monday
  5 => Tuesday
  _ => Wednesday

{- | The day of the year of the date, from 1 for January 1st to 365, or 366
   on December 31st of a leap year.

   > dayOfYear (fromEpochDays 0)
   1
   > map dayOfYear (fromYmd 2024 12 31)
   Some 366 -}
export
dayOfYear : Date -> Int
dayOfYear d = toEpochDays d - daysFromCivil d.year 1 1 + 1

{- | The number of days in the date's month, from 28 to 31.

   > map daysInMonth (fromYmd 2024 2 1)
   Some 29
   > map daysInMonth (fromYmd 2023 2 1)
   Some 28 -}
export
daysInMonth : Date -> Int
daysInMonth d = monthLength d.year d.month

-- An ISO 8601 year: four digits from 0 to 9999, and outside that range the
-- expanded form, a sign and at least four digits.
isoYear : Int -> String
isoYear y =
  if y < 0 then
    "-" ++ padLeft 4 '0' (intToString (0 - y))
  else if y > 9999 then
    "+" ++ intToString y
  else
    padLeft 4 '0' (intToString y)

{- | The date in ISO 8601 form, `YYYY-MM-DD`.

   A year from 0 to 9999 is four digits; any other year is written with its
   sign and at least four digits.

   > map formatIso (fromYmd 2024 3 5)
   Some "2024-03-05"
   > map formatIso (fromYmd (0 - 44) 3 15)
   Some "-0044-03-15"
   > map formatIso (fromYmd 12345 1 1)
   Some "+12345-01-01" -}
export
formatIso : Date -> String
formatIso d =
  "\{isoYear d.year}-\{padLeft 2 '0' (intToString d.month)}-\{padLeft 2 '0' (intToString d.day)}"

isoRe : Regex
isoRe = compileOrPanic "^([+-]?\\d{4,6})-(\\d{2})-(\\d{2})$"

{- | The date written in ISO 8601 form, `YYYY-MM-DD`, or `None`.

   Exactly the form `formatIso` produces is accepted, and nothing else: no
   missing zero padding, no text around the date, and a sign on the year
   only where the year is below 0 or above 9999. A day the month does not
   have is refused.

   > map toEpochDays (parseIso "1970-01-02")
   Some 1
   > parseIso "2023-02-29"
   None
   > parseIso "2024-3-5"
   None
   > parseIso "+2024-03-05"
   None -}
export
parseIso : String -> Option Date
parseIso s = do
  m <- reFind isoRe s
  match m.groups
    (Some gy) :: (Some gm) :: (Some gd) :: [] => do
      y <- Int.parse gy.text
      mo <- Int.parse gm.text
      d <- Int.parse gd.text
      date <- fromYmd y mo d
      if formatIso date == s then Some date else None
    _ => None

-- | `display` renders a date in ISO 8601 form, like `formatIso`.
export impl Display Date where
  display d = formatIso d

{- | Today's date in UTC.

   ```medaka
   import time.date.{addDays, formatIso, today}

   main = println "due on \{formatIso (addDays 14 (today ()))}"
   ``` -}
export
today : Unit -> <Clock> Date
today u = fromEpochDays (floorDiv (floatToInt (wallTimeSec u)) 86400)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("int") ((mem "floorDiv" false) (mem "floorMod" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind"))))
(DUse false (UseGroup ("string") ((mem "padLeft" false))))
(DData Abstract "Date" () ((variant "Date" (ConNamed (field "year" (TyCon "Int")) (field "month" (TyCon "Int")) (field "day" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Date")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Date" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2"))) false) (PRec "Date" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Ord" ((TyCon "Date")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Date" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2"))) false) (PRec "Date" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "Date")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Date" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Date {")) (ELit (LString " year = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", month = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", day = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "Weekday" () ((variant "Monday" (ConPos)) (variant "Tuesday" (ConPos)) (variant "Wednesday" (ConPos)) (variant "Thursday" (ConPos)) (variant "Friday" (ConPos)) (variant "Saturday" (ConPos)) (variant "Sunday" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Weekday")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Monday") (PCon "Monday")) () (EVar "True")) (arm (PTuple (PCon "Tuesday") (PCon "Tuesday")) () (EVar "True")) (arm (PTuple (PCon "Wednesday") (PCon "Wednesday")) () (EVar "True")) (arm (PTuple (PCon "Thursday") (PCon "Thursday")) () (EVar "True")) (arm (PTuple (PCon "Friday") (PCon "Friday")) () (EVar "True")) (arm (PTuple (PCon "Saturday") (PCon "Saturday")) () (EVar "True")) (arm (PTuple (PCon "Sunday") (PCon "Sunday")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Weekday")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Monday") (PCon "Monday")) () (EVar "Eq")) (arm (PTuple (PCon "Monday") (PCon "Tuesday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Wednesday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Tuesday") (PCon "Tuesday")) () (EVar "Eq")) (arm (PTuple (PCon "Tuesday") (PCon "Wednesday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Wednesday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Wednesday") (PCon "Wednesday")) () (EVar "Eq")) (arm (PTuple (PCon "Wednesday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Thursday")) () (EVar "Eq")) (arm (PTuple (PCon "Thursday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Friday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Friday")) () (EVar "Eq")) (arm (PTuple (PCon "Friday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Friday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Saturday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Friday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Saturday")) () (EVar "Eq")) (arm (PTuple (PCon "Saturday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Sunday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Friday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Saturday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Sunday")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Weekday")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Monday") () (ELit (LString "Monday"))) (arm (PCon "Tuesday") () (ELit (LString "Tuesday"))) (arm (PCon "Wednesday") () (ELit (LString "Wednesday"))) (arm (PCon "Thursday") () (ELit (LString "Thursday"))) (arm (PCon "Friday") () (ELit (LString "Friday"))) (arm (PCon "Saturday") () (ELit (LString "Saturday"))) (arm (PCon "Sunday") () (ELit (LString "Sunday")))))))
(DTypeSig false "minYear" (TyCon "Int"))
(DFunDef false "minYear" () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 999999))))
(DTypeSig false "maxYear" (TyCon "Int"))
(DFunDef false "maxYear" () (ELit (LInt 999999)))
(DTypeSig false "outsideYears" (TyCon "String"))
(DFunDef false "outsideYears" () (ELit (LString "time.date: the date is outside the years -999999 to 999999")))
(DTypeSig false "daysFromCivil" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "daysFromCivil" ((PVar "y0") (PVar "m") (PVar "d")) (EBlock (DoLet false false (PVar "y") (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 2))) (EBinOp "-" (EVar "y0") (ELit (LInt 1))) (EVar "y0"))) (DoLet false false (PVar "era") (EBinOp "/" (EIf (EBinOp ">=" (EVar "y") (ELit (LInt 0))) (EVar "y") (EBinOp "-" (EVar "y") (ELit (LInt 399)))) (ELit (LInt 400)))) (DoLet false false (PVar "yoe") (EBinOp "-" (EVar "y") (EBinOp "*" (EVar "era") (ELit (LInt 400))))) (DoLet false false (PVar "mp") (EIf (EBinOp ">" (EVar "m") (ELit (LInt 2))) (EBinOp "-" (EVar "m") (ELit (LInt 3))) (EBinOp "+" (EVar "m") (ELit (LInt 9))))) (DoLet false false (PVar "doy") (EBinOp "-" (EBinOp "+" (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 153)) (EVar "mp")) (ELit (LInt 2))) (ELit (LInt 5))) (EVar "d")) (ELit (LInt 1)))) (DoLet false false (PVar "doe") (EBinOp "+" (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "yoe") (ELit (LInt 365))) (EBinOp "/" (EVar "yoe") (ELit (LInt 4)))) (EBinOp "/" (EVar "yoe") (ELit (LInt 100)))) (EVar "doy"))) (DoExpr (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "era") (ELit (LInt 146097))) (EVar "doe")) (ELit (LInt 719468))))))
(DTypeSig false "civilFromDays" (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "civilFromDays" ((PVar "z0")) (EBlock (DoLet false false (PVar "z") (EBinOp "+" (EVar "z0") (ELit (LInt 719468)))) (DoLet false false (PVar "era") (EBinOp "/" (EIf (EBinOp ">=" (EVar "z") (ELit (LInt 0))) (EVar "z") (EBinOp "-" (EVar "z") (ELit (LInt 146096)))) (ELit (LInt 146097)))) (DoLet false false (PVar "doe") (EBinOp "-" (EVar "z") (EBinOp "*" (EVar "era") (ELit (LInt 146097))))) (DoLet false false (PVar "yoe") (EBinOp "/" (EBinOp "-" (EBinOp "+" (EBinOp "-" (EVar "doe") (EBinOp "/" (EVar "doe") (ELit (LInt 1460)))) (EBinOp "/" (EVar "doe") (ELit (LInt 36524)))) (EBinOp "/" (EVar "doe") (ELit (LInt 146096)))) (ELit (LInt 365)))) (DoLet false false (PVar "y") (EBinOp "+" (EVar "yoe") (EBinOp "*" (EVar "era") (ELit (LInt 400))))) (DoLet false false (PVar "doy") (EBinOp "-" (EVar "doe") (EBinOp "-" (EBinOp "+" (EBinOp "*" (ELit (LInt 365)) (EVar "yoe")) (EBinOp "/" (EVar "yoe") (ELit (LInt 4)))) (EBinOp "/" (EVar "yoe") (ELit (LInt 100)))))) (DoLet false false (PVar "mp") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 5)) (EVar "doy")) (ELit (LInt 2))) (ELit (LInt 153)))) (DoLet false false (PVar "d") (EBinOp "+" (EBinOp "-" (EVar "doy") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 153)) (EVar "mp")) (ELit (LInt 2))) (ELit (LInt 5)))) (ELit (LInt 1)))) (DoLet false false (PVar "m") (EIf (EBinOp "<" (EVar "mp") (ELit (LInt 10))) (EBinOp "+" (EVar "mp") (ELit (LInt 3))) (EBinOp "-" (EVar "mp") (ELit (LInt 9))))) (DoExpr (ETuple (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 2))) (EBinOp "+" (EVar "y") (ELit (LInt 1))) (EVar "y")) (EVar "m") (EVar "d")))))
(DTypeSig true "isLeapYear" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isLeapYear" ((PVar "y")) (EBinOp "&&" (EBinOp "==" (EBinOp "%" (EVar "y") (ELit (LInt 4))) (ELit (LInt 0))) (EBinOp "||" (EBinOp "/=" (EBinOp "%" (EVar "y") (ELit (LInt 100))) (ELit (LInt 0))) (EBinOp "==" (EBinOp "%" (EVar "y") (ELit (LInt 400))) (ELit (LInt 0))))))
(DTypeSig false "monthLength" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "monthLength" ((PVar "y") (PVar "m")) (EIf (EBinOp "==" (EVar "m") (ELit (LInt 2))) (EIf (EApp (EVar "isLeapYear") (EVar "y")) (ELit (LInt 29)) (ELit (LInt 28))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "m") (ELit (LInt 4))) (EBinOp "==" (EVar "m") (ELit (LInt 6)))) (EBinOp "==" (EVar "m") (ELit (LInt 9)))) (EBinOp "==" (EVar "m") (ELit (LInt 11)))) (ELit (LInt 30)) (EIf (EVar "otherwise") (ELit (LInt 31)) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fromYmd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Date"))))))
(DFunDef false "fromYmd" ((PVar "y") (PVar "m") (PVar "d")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "y") (EVar "minYear")) (EBinOp "<=" (EVar "y") (EVar "maxYear"))) (EBinOp ">=" (EVar "m") (ELit (LInt 1)))) (EBinOp "<=" (EVar "m") (ELit (LInt 12)))) (EBinOp ">=" (EVar "d") (ELit (LInt 1)))) (EBinOp "<=" (EVar "d") (EApp (EApp (EVar "monthLength") (EVar "y")) (EVar "m")))) (EApp (EVar "Some") (ERecordCreate "Date" ((fa "year" (EVar "y")) (fa "month" (EVar "m")) (fa "day" (EVar "d"))))) (EVar "None")))
(DTypeSig true "year" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "year" ((PVar "d")) (EFieldAccess (EVar "d") "year"))
(DTypeSig true "month" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "month" ((PVar "d")) (EFieldAccess (EVar "d") "month"))
(DTypeSig true "day" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "day" ((PVar "d")) (EFieldAccess (EVar "d") "day"))
(DTypeSig false "minEpochDays" (TyCon "Int"))
(DFunDef false "minEpochDays" () (EApp (EApp (EApp (EVar "daysFromCivil") (EVar "minYear")) (ELit (LInt 1))) (ELit (LInt 1))))
(DTypeSig false "maxEpochDays" (TyCon "Int"))
(DFunDef false "maxEpochDays" () (EApp (EApp (EApp (EVar "daysFromCivil") (EVar "maxYear")) (ELit (LInt 12))) (ELit (LInt 31))))
(DTypeSig true "fromEpochDays" (TyFun (TyCon "Int") (TyCon "Date")))
(DFunDef false "fromEpochDays" ((PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EVar "minEpochDays")) (EBinOp ">" (EVar "n") (EVar "maxEpochDays"))) (EApp (EVar "panic") (EVar "outsideYears")) (EMatch (EApp (EVar "civilFromDays") (EVar "n")) (arm (PTuple (PVar "y") (PVar "m") (PVar "d")) () (ERecordCreate "Date" ((fa "year" (EVar "y")) (fa "month" (EVar "m")) (fa "day" (EVar "d"))))))))
(DTypeSig true "toEpochDays" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "toEpochDays" ((PVar "d")) (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "d") "year")) (EFieldAccess (EVar "d") "month")) (EFieldAccess (EVar "d") "day")))
(DTypeSig true "addDays" (TyFun (TyCon "Int") (TyFun (TyCon "Date") (TyCon "Date"))))
(DFunDef false "addDays" ((PVar "n") (PVar "d")) (EApp (EVar "fromEpochDays") (EBinOp "+" (EApp (EVar "toEpochDays") (EVar "d")) (EVar "n"))))
(DTypeSig false "monthIndex" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "monthIndex" ((PVar "d")) (EBinOp "+" (EBinOp "*" (EFieldAccess (EVar "d") "year") (ELit (LInt 12))) (EBinOp "-" (EFieldAccess (EVar "d") "month") (ELit (LInt 1)))))
(DTypeSig false "clampedDate" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Date")))))
(DFunDef false "clampedDate" ((PVar "y") (PVar "m") (PVar "d")) (ERecordCreate "Date" ((fa "year" (EVar "y")) (fa "month" (EVar "m")) (fa "day" (EApp (EApp (EVar "min") (EVar "d")) (EApp (EApp (EVar "monthLength") (EVar "y")) (EVar "m")))))))
(DTypeSig true "addMonths" (TyFun (TyCon "Int") (TyFun (TyCon "Date") (TyCon "Date"))))
(DFunDef false "addMonths" ((PVar "n") (PVar "d")) (EBlock (DoLet false false (PVar "from") (EApp (EVar "monthIndex") (EVar "d"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EBinOp "-" (EBinOp "*" (EVar "minYear") (ELit (LInt 12))) (EVar "from"))) (EBinOp ">" (EVar "n") (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "maxYear") (ELit (LInt 12))) (ELit (LInt 11))) (EVar "from")))) (EApp (EVar "panic") (EVar "outsideYears")) (EBlock (DoLet false false (PVar "to") (EBinOp "+" (EVar "from") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "clampedDate") (EApp (EApp (EVar "floorDiv") (EVar "to")) (ELit (LInt 12)))) (EBinOp "+" (EApp (EApp (EVar "floorMod") (EVar "to")) (ELit (LInt 12))) (ELit (LInt 1)))) (EFieldAccess (EVar "d") "day"))))))))
(DTypeSig true "addYears" (TyFun (TyCon "Int") (TyFun (TyCon "Date") (TyCon "Date"))))
(DFunDef false "addYears" ((PVar "n") (PVar "d")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EBinOp "-" (EVar "minYear") (EFieldAccess (EVar "d") "year"))) (EBinOp ">" (EVar "n") (EBinOp "-" (EVar "maxYear") (EFieldAccess (EVar "d") "year")))) (EApp (EVar "panic") (EVar "outsideYears")) (EApp (EApp (EApp (EVar "clampedDate") (EBinOp "+" (EFieldAccess (EVar "d") "year") (EVar "n"))) (EFieldAccess (EVar "d") "month")) (EFieldAccess (EVar "d") "day"))))
(DTypeSig true "daysBetween" (TyFun (TyCon "Date") (TyFun (TyCon "Date") (TyCon "Int"))))
(DFunDef false "daysBetween" ((PVar "start") (PVar "end")) (EBinOp "-" (EApp (EVar "toEpochDays") (EVar "end")) (EApp (EVar "toEpochDays") (EVar "start"))))
(DTypeSig true "weekday" (TyFun (TyCon "Date") (TyCon "Weekday")))
(DFunDef false "weekday" ((PVar "d")) (EMatch (EApp (EApp (EVar "floorMod") (EApp (EVar "toEpochDays") (EVar "d"))) (ELit (LInt 7))) (arm (PLit (LInt 0)) () (EVar "Thursday")) (arm (PLit (LInt 1)) () (EVar "Friday")) (arm (PLit (LInt 2)) () (EVar "Saturday")) (arm (PLit (LInt 3)) () (EVar "Sunday")) (arm (PLit (LInt 4)) () (EVar "Monday")) (arm (PLit (LInt 5)) () (EVar "Tuesday")) (arm PWild () (EVar "Wednesday"))))
(DTypeSig true "dayOfYear" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "dayOfYear" ((PVar "d")) (EBinOp "+" (EBinOp "-" (EApp (EVar "toEpochDays") (EVar "d")) (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "d") "year")) (ELit (LInt 1))) (ELit (LInt 1)))) (ELit (LInt 1))))
(DTypeSig true "daysInMonth" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "daysInMonth" ((PVar "d")) (EApp (EApp (EVar "monthLength") (EFieldAccess (EVar "d") "year")) (EFieldAccess (EVar "d") "month")))
(DTypeSig false "isoYear" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "isoYear" ((PVar "y")) (EIf (EBinOp "<" (EVar "y") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "-" (ELit (LInt 0)) (EVar "y"))))) (EIf (EBinOp ">" (EVar "y") (ELit (LInt 9999))) (EBinOp "++" (ELit (LString "+")) (EApp (EVar "intToString") (EVar "y"))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EVar "y"))))))
(DTypeSig true "formatIso" (TyFun (TyCon "Date") (TyCon "String")))
(DFunDef false "formatIso" ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "isoYear") (EFieldAccess (EVar "d") "year")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EFieldAccess (EVar "d") "month"))))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EFieldAccess (EVar "d") "day"))))) (ELit (LString ""))))
(DTypeSig false "isoRe" (TyCon "Regex"))
(DFunDef false "isoRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^([+-]?\\d{4,6})-(\\d{2})-(\\d{2})$"))))
(DTypeSig true "parseIso" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Date"))))
(DFunDef false "parseIso" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "isoRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gm")) (PCons (PCon "Some" (PVar "gd")) (PList)))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (ELam ((PVar "y")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gm") "text"))) (ELam ((PVar "mo")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fromYmd") (EVar "y")) (EVar "mo")) (EVar "d"))) (ELam ((PVar "date")) (EIf (EBinOp "==" (EApp (EVar "formatIso") (EVar "date")) (EVar "s")) (EApp (EVar "Some") (EVar "date")) (EVar "None"))))))))))) (arm PWild () (EVar "None"))))))
(DImpl true "Display" ((TyCon "Date")) () ((im "display" ((PVar "d")) (EApp (EVar "formatIso") (EVar "d")))))
(DTypeSig true "today" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Date"))))
(DFunDef false "today" ((PVar "u")) (EApp (EVar "fromEpochDays") (EApp (EApp (EVar "floorDiv") (EApp (EVar "floatToInt") (EApp (EVar "wallTimeSec") (EVar "u")))) (ELit (LInt 86400)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("int") ((mem "floorDiv" false) (mem "floorMod" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind"))))
(DUse false (UseGroup ("string") ((mem "padLeft" false))))
(DData Abstract "Date" () ((variant "Date" (ConNamed (field "year" (TyCon "Int")) (field "month" (TyCon "Int")) (field "day" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Date")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Date" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2"))) false) (PRec "Date" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Ord" ((TyCon "Date")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Date" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2"))) false) (PRec "Date" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "Date")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Date" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Date {")) (ELit (LString " year = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", month = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", day = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DData Public "Weekday" () ((variant "Monday" (ConPos)) (variant "Tuesday" (ConPos)) (variant "Wednesday" (ConPos)) (variant "Thursday" (ConPos)) (variant "Friday" (ConPos)) (variant "Saturday" (ConPos)) (variant "Sunday" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Weekday")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Monday") (PCon "Monday")) () (EVar "True")) (arm (PTuple (PCon "Tuesday") (PCon "Tuesday")) () (EVar "True")) (arm (PTuple (PCon "Wednesday") (PCon "Wednesday")) () (EVar "True")) (arm (PTuple (PCon "Thursday") (PCon "Thursday")) () (EVar "True")) (arm (PTuple (PCon "Friday") (PCon "Friday")) () (EVar "True")) (arm (PTuple (PCon "Saturday") (PCon "Saturday")) () (EVar "True")) (arm (PTuple (PCon "Sunday") (PCon "Sunday")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Weekday")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Monday") (PCon "Monday")) () (EVar "Eq")) (arm (PTuple (PCon "Monday") (PCon "Tuesday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Wednesday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Tuesday") (PCon "Tuesday")) () (EVar "Eq")) (arm (PTuple (PCon "Tuesday") (PCon "Wednesday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Wednesday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Wednesday") (PCon "Wednesday")) () (EVar "Eq")) (arm (PTuple (PCon "Wednesday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Thursday")) () (EVar "Eq")) (arm (PTuple (PCon "Thursday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Friday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Friday")) () (EVar "Eq")) (arm (PTuple (PCon "Friday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Friday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Saturday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Friday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Saturday")) () (EVar "Eq")) (arm (PTuple (PCon "Saturday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Sunday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Friday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Saturday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Sunday")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Weekday")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Monday") () (ELit (LString "Monday"))) (arm (PCon "Tuesday") () (ELit (LString "Tuesday"))) (arm (PCon "Wednesday") () (ELit (LString "Wednesday"))) (arm (PCon "Thursday") () (ELit (LString "Thursday"))) (arm (PCon "Friday") () (ELit (LString "Friday"))) (arm (PCon "Saturday") () (ELit (LString "Saturday"))) (arm (PCon "Sunday") () (ELit (LString "Sunday")))))))
(DTypeSig false "minYear" (TyCon "Int"))
(DFunDef false "minYear" () (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 999999))))
(DTypeSig false "maxYear" (TyCon "Int"))
(DFunDef false "maxYear" () (ELit (LInt 999999)))
(DTypeSig false "outsideYears" (TyCon "String"))
(DFunDef false "outsideYears" () (ELit (LString "time.date: the date is outside the years -999999 to 999999")))
(DTypeSig false "daysFromCivil" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "daysFromCivil" ((PVar "y0") (PVar "m") (PVar "d")) (EBlock (DoLet false false (PVar "y") (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 2))) (EBinOp "-" (EVar "y0") (ELit (LInt 1))) (EVar "y0"))) (DoLet false false (PVar "era") (EBinOp "/" (EIf (EBinOp ">=" (EVar "y") (ELit (LInt 0))) (EVar "y") (EBinOp "-" (EVar "y") (ELit (LInt 399)))) (ELit (LInt 400)))) (DoLet false false (PVar "yoe") (EBinOp "-" (EVar "y") (EBinOp "*" (EVar "era") (ELit (LInt 400))))) (DoLet false false (PVar "mp") (EIf (EBinOp ">" (EVar "m") (ELit (LInt 2))) (EBinOp "-" (EVar "m") (ELit (LInt 3))) (EBinOp "+" (EVar "m") (ELit (LInt 9))))) (DoLet false false (PVar "doy") (EBinOp "-" (EBinOp "+" (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 153)) (EVar "mp")) (ELit (LInt 2))) (ELit (LInt 5))) (EVar "d")) (ELit (LInt 1)))) (DoLet false false (PVar "doe") (EBinOp "+" (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "yoe") (ELit (LInt 365))) (EBinOp "/" (EVar "yoe") (ELit (LInt 4)))) (EBinOp "/" (EVar "yoe") (ELit (LInt 100)))) (EVar "doy"))) (DoExpr (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "era") (ELit (LInt 146097))) (EVar "doe")) (ELit (LInt 719468))))))
(DTypeSig false "civilFromDays" (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "civilFromDays" ((PVar "z0")) (EBlock (DoLet false false (PVar "z") (EBinOp "+" (EVar "z0") (ELit (LInt 719468)))) (DoLet false false (PVar "era") (EBinOp "/" (EIf (EBinOp ">=" (EVar "z") (ELit (LInt 0))) (EVar "z") (EBinOp "-" (EVar "z") (ELit (LInt 146096)))) (ELit (LInt 146097)))) (DoLet false false (PVar "doe") (EBinOp "-" (EVar "z") (EBinOp "*" (EVar "era") (ELit (LInt 146097))))) (DoLet false false (PVar "yoe") (EBinOp "/" (EBinOp "-" (EBinOp "+" (EBinOp "-" (EVar "doe") (EBinOp "/" (EVar "doe") (ELit (LInt 1460)))) (EBinOp "/" (EVar "doe") (ELit (LInt 36524)))) (EBinOp "/" (EVar "doe") (ELit (LInt 146096)))) (ELit (LInt 365)))) (DoLet false false (PVar "y") (EBinOp "+" (EVar "yoe") (EBinOp "*" (EVar "era") (ELit (LInt 400))))) (DoLet false false (PVar "doy") (EBinOp "-" (EVar "doe") (EBinOp "-" (EBinOp "+" (EBinOp "*" (ELit (LInt 365)) (EVar "yoe")) (EBinOp "/" (EVar "yoe") (ELit (LInt 4)))) (EBinOp "/" (EVar "yoe") (ELit (LInt 100)))))) (DoLet false false (PVar "mp") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 5)) (EVar "doy")) (ELit (LInt 2))) (ELit (LInt 153)))) (DoLet false false (PVar "d") (EBinOp "+" (EBinOp "-" (EVar "doy") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 153)) (EVar "mp")) (ELit (LInt 2))) (ELit (LInt 5)))) (ELit (LInt 1)))) (DoLet false false (PVar "m") (EIf (EBinOp "<" (EVar "mp") (ELit (LInt 10))) (EBinOp "+" (EVar "mp") (ELit (LInt 3))) (EBinOp "-" (EVar "mp") (ELit (LInt 9))))) (DoExpr (ETuple (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 2))) (EBinOp "+" (EVar "y") (ELit (LInt 1))) (EVar "y")) (EVar "m") (EVar "d")))))
(DTypeSig true "isLeapYear" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isLeapYear" ((PVar "y")) (EBinOp "&&" (EBinOp "==" (EBinOp "%" (EVar "y") (ELit (LInt 4))) (ELit (LInt 0))) (EBinOp "||" (EBinOp "/=" (EBinOp "%" (EVar "y") (ELit (LInt 100))) (ELit (LInt 0))) (EBinOp "==" (EBinOp "%" (EVar "y") (ELit (LInt 400))) (ELit (LInt 0))))))
(DTypeSig false "monthLength" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "monthLength" ((PVar "y") (PVar "m")) (EIf (EBinOp "==" (EVar "m") (ELit (LInt 2))) (EIf (EApp (EVar "isLeapYear") (EVar "y")) (ELit (LInt 29)) (ELit (LInt 28))) (EIf (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "m") (ELit (LInt 4))) (EBinOp "==" (EVar "m") (ELit (LInt 6)))) (EBinOp "==" (EVar "m") (ELit (LInt 9)))) (EBinOp "==" (EVar "m") (ELit (LInt 11)))) (ELit (LInt 30)) (EIf (EVar "otherwise") (ELit (LInt 31)) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fromYmd" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Date"))))))
(DFunDef false "fromYmd" ((PVar "y") (PVar "m") (PVar "d")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "y") (EVar "minYear")) (EBinOp "<=" (EVar "y") (EVar "maxYear"))) (EBinOp ">=" (EVar "m") (ELit (LInt 1)))) (EBinOp "<=" (EVar "m") (ELit (LInt 12)))) (EBinOp ">=" (EVar "d") (ELit (LInt 1)))) (EBinOp "<=" (EVar "d") (EApp (EApp (EVar "monthLength") (EVar "y")) (EVar "m")))) (EApp (EVar "Some") (ERecordCreate "Date" ((fa "year" (EVar "y")) (fa "month" (EVar "m")) (fa "day" (EVar "d"))))) (EVar "None")))
(DTypeSig true "year" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "year" ((PVar "d")) (EFieldAccess (EVar "d") "year"))
(DTypeSig true "month" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "month" ((PVar "d")) (EFieldAccess (EVar "d") "month"))
(DTypeSig true "day" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "day" ((PVar "d")) (EFieldAccess (EVar "d") "day"))
(DTypeSig false "minEpochDays" (TyCon "Int"))
(DFunDef false "minEpochDays" () (EApp (EApp (EApp (EVar "daysFromCivil") (EVar "minYear")) (ELit (LInt 1))) (ELit (LInt 1))))
(DTypeSig false "maxEpochDays" (TyCon "Int"))
(DFunDef false "maxEpochDays" () (EApp (EApp (EApp (EVar "daysFromCivil") (EVar "maxYear")) (ELit (LInt 12))) (ELit (LInt 31))))
(DTypeSig true "fromEpochDays" (TyFun (TyCon "Int") (TyCon "Date")))
(DFunDef false "fromEpochDays" ((PVar "n")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EVar "minEpochDays")) (EBinOp ">" (EVar "n") (EVar "maxEpochDays"))) (EApp (EVar "panic") (EVar "outsideYears")) (EMatch (EApp (EVar "civilFromDays") (EVar "n")) (arm (PTuple (PVar "y") (PVar "m") (PVar "d")) () (ERecordCreate "Date" ((fa "year" (EVar "y")) (fa "month" (EVar "m")) (fa "day" (EVar "d"))))))))
(DTypeSig true "toEpochDays" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "toEpochDays" ((PVar "d")) (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "d") "year")) (EFieldAccess (EVar "d") "month")) (EFieldAccess (EVar "d") "day")))
(DTypeSig true "addDays" (TyFun (TyCon "Int") (TyFun (TyCon "Date") (TyCon "Date"))))
(DFunDef false "addDays" ((PVar "n") (PVar "d")) (EApp (EVar "fromEpochDays") (EBinOp "+" (EApp (EVar "toEpochDays") (EVar "d")) (EVar "n"))))
(DTypeSig false "monthIndex" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "monthIndex" ((PVar "d")) (EBinOp "+" (EBinOp "*" (EFieldAccess (EVar "d") "year") (ELit (LInt 12))) (EBinOp "-" (EFieldAccess (EVar "d") "month") (ELit (LInt 1)))))
(DTypeSig false "clampedDate" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Date")))))
(DFunDef false "clampedDate" ((PVar "y") (PVar "m") (PVar "d")) (ERecordCreate "Date" ((fa "year" (EVar "y")) (fa "month" (EVar "m")) (fa "day" (EApp (EApp (EMethodRef "min") (EVar "d")) (EApp (EApp (EVar "monthLength") (EVar "y")) (EVar "m")))))))
(DTypeSig true "addMonths" (TyFun (TyCon "Int") (TyFun (TyCon "Date") (TyCon "Date"))))
(DFunDef false "addMonths" ((PVar "n") (PVar "d")) (EBlock (DoLet false false (PVar "from") (EApp (EVar "monthIndex") (EVar "d"))) (DoExpr (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EBinOp "-" (EBinOp "*" (EVar "minYear") (ELit (LInt 12))) (EVar "from"))) (EBinOp ">" (EVar "n") (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "maxYear") (ELit (LInt 12))) (ELit (LInt 11))) (EVar "from")))) (EApp (EVar "panic") (EVar "outsideYears")) (EBlock (DoLet false false (PVar "to") (EBinOp "+" (EVar "from") (EVar "n"))) (DoExpr (EApp (EApp (EApp (EVar "clampedDate") (EApp (EApp (EVar "floorDiv") (EVar "to")) (ELit (LInt 12)))) (EBinOp "+" (EApp (EApp (EVar "floorMod") (EVar "to")) (ELit (LInt 12))) (ELit (LInt 1)))) (EFieldAccess (EVar "d") "day"))))))))
(DTypeSig true "addYears" (TyFun (TyCon "Int") (TyFun (TyCon "Date") (TyCon "Date"))))
(DFunDef false "addYears" ((PVar "n") (PVar "d")) (EIf (EBinOp "||" (EBinOp "<" (EVar "n") (EBinOp "-" (EVar "minYear") (EFieldAccess (EVar "d") "year"))) (EBinOp ">" (EVar "n") (EBinOp "-" (EVar "maxYear") (EFieldAccess (EVar "d") "year")))) (EApp (EVar "panic") (EVar "outsideYears")) (EApp (EApp (EApp (EVar "clampedDate") (EBinOp "+" (EFieldAccess (EVar "d") "year") (EVar "n"))) (EFieldAccess (EVar "d") "month")) (EFieldAccess (EVar "d") "day"))))
(DTypeSig true "daysBetween" (TyFun (TyCon "Date") (TyFun (TyCon "Date") (TyCon "Int"))))
(DFunDef false "daysBetween" ((PVar "start") (PVar "end")) (EBinOp "-" (EApp (EVar "toEpochDays") (EVar "end")) (EApp (EVar "toEpochDays") (EVar "start"))))
(DTypeSig true "weekday" (TyFun (TyCon "Date") (TyCon "Weekday")))
(DFunDef false "weekday" ((PVar "d")) (EMatch (EApp (EApp (EVar "floorMod") (EApp (EVar "toEpochDays") (EVar "d"))) (ELit (LInt 7))) (arm (PLit (LInt 0)) () (EVar "Thursday")) (arm (PLit (LInt 1)) () (EVar "Friday")) (arm (PLit (LInt 2)) () (EVar "Saturday")) (arm (PLit (LInt 3)) () (EVar "Sunday")) (arm (PLit (LInt 4)) () (EVar "Monday")) (arm (PLit (LInt 5)) () (EVar "Tuesday")) (arm PWild () (EVar "Wednesday"))))
(DTypeSig true "dayOfYear" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "dayOfYear" ((PVar "d")) (EBinOp "+" (EBinOp "-" (EApp (EVar "toEpochDays") (EVar "d")) (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "d") "year")) (ELit (LInt 1))) (ELit (LInt 1)))) (ELit (LInt 1))))
(DTypeSig true "daysInMonth" (TyFun (TyCon "Date") (TyCon "Int")))
(DFunDef false "daysInMonth" ((PVar "d")) (EApp (EApp (EVar "monthLength") (EFieldAccess (EVar "d") "year")) (EFieldAccess (EVar "d") "month")))
(DTypeSig false "isoYear" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "isoYear" ((PVar "y")) (EIf (EBinOp "<" (EVar "y") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "-" (ELit (LInt 0)) (EVar "y"))))) (EIf (EBinOp ">" (EVar "y") (ELit (LInt 9999))) (EBinOp "++" (ELit (LString "+")) (EApp (EVar "intToString") (EVar "y"))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EVar "y"))))))
(DTypeSig true "formatIso" (TyFun (TyCon "Date") (TyCon "String")))
(DFunDef false "formatIso" ((PVar "d")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "isoYear") (EFieldAccess (EVar "d") "year")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EFieldAccess (EVar "d") "month"))))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EFieldAccess (EVar "d") "day"))))) (ELit (LString ""))))
(DTypeSig false "isoRe" (TyCon "Regex"))
(DFunDef false "isoRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^([+-]?\\d{4,6})-(\\d{2})-(\\d{2})$"))))
(DTypeSig true "parseIso" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Date"))))
(DFunDef false "parseIso" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "isoRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gm")) (PCons (PCon "Some" (PVar "gd")) (PList)))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (ELam ((PVar "y")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gm") "text"))) (ELam ((PVar "mo")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fromYmd") (EVar "y")) (EVar "mo")) (EVar "d"))) (ELam ((PVar "date")) (EIf (EBinOp "==" (EApp (EVar "formatIso") (EVar "date")) (EVar "s")) (EApp (EVar "Some") (EVar "date")) (EVar "None"))))))))))) (arm PWild () (EVar "None"))))))
(DImpl true "Display" ((TyCon "Date")) () ((im "display" ((PVar "d")) (EApp (EVar "formatIso") (EVar "d")))))
(DTypeSig true "today" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Date"))))
(DFunDef false "today" ((PVar "u")) (EApp (EVar "fromEpochDays") (EApp (EApp (EVar "floorDiv") (EApp (EVar "floatToInt") (EApp (EVar "wallTimeSec") (EVar "u")))) (ELit (LInt 86400)))))
