# META
source_lines=541
stages=DESUGAR,MARK
# SOURCE
{- | A date and time in UTC, to the millisecond.

   A `DateTime` is always a date the calendar has and a time of day that
   exists. `fromComponents` builds one from its calendar fields, a
   `Components` record, and answers `None` for fields that name no date and
   time; `toComponents` reads the fields back, and `year` to `millisecond`
   read one each. `fromEpochSeconds` and `toEpochSeconds` convert a
   `DateTime` to and from Unix time, `formatIso` and `parseIso` to and from
   ISO 8601 text, and `parseRfc3339` reads the RFC 3339 timestamps other
   tools write (an offset, any fraction). `shift` and `durationBetween` do
   exact arithmetic with a `Duration` of `time.duration`, and `weekday` and
   `dayOfYear` read the calendar. `now` reads the host clock.

   There is no time zone support: every `DateTime` is UTC. -}

-- The calendar core (`fromEpochSeconds` / `toEpochSeconds`) uses Howard
-- Hinnant's days-from-civil / civil-from-days algorithm: pure Int
-- arithmetic, correct across leap years and for negative (pre-1970) epochs.
-- Medaka's `/` truncates toward zero, so the seconds→days split uses
-- `int.floorDiv`; Hinnant's own `era` adjustments already assume truncating
-- division, so they are used verbatim.

import int.{floorDiv, floorMod}
import int as Int
import string.{padLeft, sliceClamped}
import regex.{Group, Regex, compileOrPanic, find as reFind}
import time.duration.{Duration, days, millis, toMillis}

{- | The calendar fields of a date and time.

   This is the plain record a `DateTime` is built from and read back into.
   Any seven `Int`s make a `Components`; `fromComponents` decides whether
   they name a date and time. -}
public export data Components = Components {
  year : Int,
  month : Int,
  day : Int,
  hour : Int,
  minute : Int,
  second : Int,
  millisecond : Int,
} deriving (Eq, Debug)

{- | A date and time in UTC, to the millisecond.

   Every value is a date of the proleptic Gregorian calendar and a time of
   day from 00:00:00.000 to 23:59:59.999. Values compare in chronological
   order. -}
export data DateTime = DateTime {
  year : Int,
  month : Int,
  day : Int,
  hour : Int,
  minute : Int,
  second : Int,
  millisecond : Int,
} deriving (Eq, Ord, Debug)

-- Days since 1970-01-01 for a civil (y, m, d).  Hinnant's days_from_civil.
daysFromCivil : Int -> Int -> Int -> Int
daysFromCivil y0 m d =
  let y = if m <= 2 then y0 - 1 else y0
  let era = (if y >= 0 then y else y - 399) / 400
  let yoe = y - era * 400
  let mp = if m > 2 then m - 3 else m + 9
  let doy = (153 * mp + 2) / 5 + d - 1
  let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
  era * 146097 + doe - 719468

-- Civil (year, month, day) for a day count since 1970-01-01.
-- Hinnant's civil_from_days.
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

{- | The date and time with these calendar fields, or `None` when they name
   none.

   `month` must be from 1 to 12, `day` a day that month has in that year,
   `hour` from 0 to 23, `minute` and `second` from 0 to 59 and `millisecond`
   from 0 to 999. Leap years follow the proleptic Gregorian calendar, and
   year 0 is the year before year 1.

   > map formatIso (fromComponents (Components { year = 2024, month = 2, day = 29, hour = 7, minute = 8, second = 9, millisecond = 0 }))
   Some "2024-02-29T07:08:09Z"
   > fromComponents (Components { year = 2023, month = 2, day = 29, hour = 7, minute = 8, second = 9, millisecond = 0 })
   None
   > fromComponents (Components { year = 2024, month = 3, day = 5, hour = 24, minute = 0, second = 0, millisecond = 0 })
   None -}
export
fromComponents : Components -> Option DateTime
fromComponents c =
  if c.month >= 1
    && c.month <= 12
    && c.day >= 1
    && c.day <= 31
    && civilFromDays (daysFromCivil c.year c.month c.day)
      == (c.year, c.month, c.day)
    && between 0 23 c.hour
    && between 0 59 c.minute
    && between 0 59 c.second
    && between 0 999 c.millisecond then
    Some DateTime {
      year = c.year,
      month = c.month,
      day = c.day,
      hour = c.hour,
      minute = c.minute,
      second = c.second,
      millisecond = c.millisecond,
    }
  else
    None

between : Int -> Int -> Int -> Bool
between lo hi n = n >= lo && n <= hi

{- | The calendar fields of a date and time.

   `fromComponents (toComponents dt)` is `Some dt`.

   > toComponents (fromEpochSeconds 1000000000)
   Components { year = 2001, month = 9, day = 9, hour = 1, minute = 46, second = 40, millisecond = 0 } -}
export
toComponents : DateTime -> Components
toComponents dt = Components {
  year = dt.year,
  month = dt.month,
  day = dt.day,
  hour = dt.hour,
  minute = dt.minute,
  second = dt.second,
  millisecond = dt.millisecond,
}

{- | The year of the date. Year 0 is the year before year 1.

   > year (fromEpochSeconds 1000000000)
   2001 -}
export
year : DateTime -> Int
year dt = dt.year

{- | The month of the date, from 1 for January to 12.

   > month (fromEpochSeconds 1000000000)
   9 -}
export
month : DateTime -> Int
month dt = dt.month

{- | The day of the month, from 1.

   > day (fromEpochSeconds 1000000000)
   9 -}
export
day : DateTime -> Int
day dt = dt.day

{- | The hour of the day, from 0 to 23.

   > hour (fromEpochSeconds 1000000000)
   1 -}
export
hour : DateTime -> Int
hour dt = dt.hour

{- | The minute of the hour, from 0 to 59.

   > minute (fromEpochSeconds 1000000000)
   46 -}
export
minute : DateTime -> Int
minute dt = dt.minute

{- | The second of the minute, from 0 to 59.

   > second (fromEpochSeconds 1000000000)
   40 -}
export
second : DateTime -> Int
second dt = dt.second

{- | The millisecond of the second, from 0 to 999.

   > millisecond (shift (millis 1500) (fromEpochSeconds 0))
   500 -}
export
millisecond : DateTime -> Int
millisecond dt = dt.millisecond

{- | The UTC date and time at a number of seconds since the Unix epoch, with
   `millisecond` 0.

   Negative values, before 1970, work too.

   > formatIso (fromEpochSeconds 0)
   "1970-01-01T00:00:00Z"
   > formatIso (fromEpochSeconds 1000000000)
   "2001-09-09T01:46:40Z" -}
export
fromEpochSeconds : Int -> DateTime
fromEpochSeconds secs =
  let ds = floorDiv secs 86400
  let sod = secs - ds * 86400
  match civilFromDays ds
    (y, m, d) => DateTime {
      year = y,
      month = m,
      day = d,
      hour = sod / 3600,
      minute = sod / 60 % 60,
      second = sod % 60,
      millisecond = 0,
    }

-- > formatIso (fromEpochSeconds 951782400)
-- "2000-02-29T00:00:00Z"
-- > formatIso (fromEpochSeconds 1709164800)
-- "2024-02-29T00:00:00Z"
-- > formatIso (fromEpochSeconds (0 - 1))
-- "1969-12-31T23:59:59Z"

{- | The number of whole seconds since the Unix epoch at a UTC date and time.
   The inverse of `fromEpochSeconds`.

   The millisecond is ignored, so the count is rounded down to the second.

   > toEpochSeconds (fromEpochSeconds 1000000000)
   1000000000 -}
export
toEpochSeconds : DateTime -> Int
toEpochSeconds dt =
  daysFromCivil dt.year dt.month dt.day * 86400
    + dt.hour * 3600
    + dt.minute * 60
    + dt.second

-- Milliseconds since the Unix epoch, and back. `floorDiv` keeps the split
-- into seconds and milliseconds exact before 1970.
toEpochMillis : DateTime -> Int
toEpochMillis dt = toEpochSeconds dt * 1000 + dt.millisecond

fromEpochMillis : Int -> DateTime
fromEpochMillis ms =
  let secs = floorDiv ms 1000
  { fromEpochSeconds secs | millisecond = floorMod ms 1000 }

{- | The date and time a duration later, or earlier when the duration is
   negative.

   Exact to the millisecond, across month, year and leap-day boundaries.

   > formatIso (shift (millis 1500) (fromEpochSeconds 0))
   "1970-01-01T00:00:01.500Z"
   > formatIso (shift (days (0 - 1)) (fromEpochSeconds 0))
   "1969-12-31T00:00:00Z" -}
export
shift : Duration -> DateTime -> DateTime
shift d dt = fromEpochMillis (toEpochMillis dt + toMillis d)

{- | The duration from `start` to `end`, negative when `end` is earlier.

   For valid dates, `shift (durationBetween start end) start` is
   `end`.

   > durationBetween (fromEpochSeconds 0) (fromEpochSeconds 90)
   Duration 90000 -}
export
durationBetween : DateTime -> DateTime -> Duration
durationBetween start end = millis (toEpochMillis end - toEpochMillis start)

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

{- | The day of the week of the date, by the proleptic Gregorian calendar.

   The time of day does not matter.

   > weekday (fromEpochSeconds 0)
   Thursday
   > map weekday (parseIso "2000-02-29T12:00:00Z")
   Some Tuesday -}
export
weekday : DateTime -> Weekday
weekday dt = match floorMod (daysFromCivil dt.year dt.month dt.day) 7
  0 => Thursday
  1 => Friday
  2 => Saturday
  3 => Sunday
  4 => Monday
  5 => Tuesday
  _ => Wednesday

{- | The day of the year of the date, from 1 for January 1st to 365, or 366
   on December 31st of a leap year.

   > dayOfYear (fromEpochSeconds 0)
   1
   > map dayOfYear (parseIso "2024-12-31T00:00:00Z")
   Some 366 -}
export
dayOfYear : DateTime -> Int
dayOfYear dt =
  daysFromCivil dt.year dt.month dt.day - daysFromCivil dt.year 1 1 + 1

-- Zero-pad a non-negative Int to two digits.
pad2 : Int -> String
pad2 n = if n < 10 then "0" ++ intToString n else intToString n

-- Zero-pad a non-negative Int to (at least) four digits.
pad4 : Int -> String
pad4 n =
  if n < 10 then
    "000" ++ intToString n
  else if n < 100 then
    "00" ++ intToString n
  else if n < 1000 then
    "0" ++ intToString n
  else
    intToString n

-- An ISO 8601 year: four digits from 0 to 9999, and outside that range the
-- expanded form, a sign and at least four digits.
isoYear : Int -> String
isoYear y =
  if y < 0 then
    "-" ++ pad4 (0 - y)
  else if y > 9999 then
    "+" ++ intToString y
  else
    pad4 y

{- | The date and time in ISO 8601 form, `YYYY-MM-DDThh:mm:ssZ`, or
   `YYYY-MM-DDThh:mm:ss.mmmZ` when the millisecond is not 0.

   The fraction, when present, is always three digits. A year from 0 to 9999
   is four digits; any other year is written with its sign and at least four
   digits. Year 0 is the year before year 1.

   > formatIso (fromEpochSeconds 1709622489)
   "2024-03-05T07:08:09Z"
   > formatIso (shift (millis 50) (fromEpochSeconds 1709622489))
   "2024-03-05T07:08:09.050Z"
   > formatIso (fromEpochSeconds (0 - 63555753600))
   "-0044-01-01T00:00:00Z"
   > formatIso (fromEpochSeconds 253402300800)
   "+10000-01-01T00:00:00Z" -}
export
formatIso : DateTime -> String
formatIso dt =
  let frac =
    if dt.millisecond == 0 then
      ""
    else
      ".\{padLeft 3 '0' (intToString dt.millisecond)}"
  "\{isoYear dt.year}-\{pad2 dt.month}-\{pad2 dt.day}T\{pad2 dt.hour}:\{pad2 dt.minute}:\{pad2 dt.second}\{frac}Z"

{- Assemble a `DateTime` from seven already-parsed fields, rejecting any that
   is out of range.  Split out of `parseIso` so the seven `Option`s are
   destructured by ONE pattern match rather than nested `match`es. -}
isoFields : Option Int ->
  Option Int ->
  Option Int ->
  Option Int ->
  Option Int ->
  Option Int ->
  Option Int ->
  Option DateTime
isoFields (Some y) (Some mo) (Some d) (Some h) (Some mi) (Some sec) (Some ms) = fromComponents
  Components {
    year = y,
    month = mo,
    day = d,
    hour = h,
    minute = mi,
    second = sec,
    millisecond = ms,
  }
isoFields _ _ _ _ _ _ _ = None

isoRe : Regex
isoRe =
  compileOrPanic
    "^([+-]?\\d{4,9})-(\\d{2})-(\\d{2})T(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?Z$"

{- | The date and time written in ISO 8601 form, `YYYY-MM-DDThh:mm:ssZ` or
   `YYYY-MM-DDThh:mm:ss.mmmZ`, or `None`.

   Exactly the form `formatIso` produces is accepted, and nothing else: no
   other time zone, no missing zero padding, no lowercase `'t'` or `'z'`, no
   extra trailing characters, a sign on the year only where the year is
   below 0 or above 9999, and a fraction of a second only as three
   digits that are not all zero. A day the month does not have is refused,
   with leap years by the proleptic Gregorian calendar.

   > map toEpochSeconds (parseIso "1970-01-01T00:00:00Z")
   Some 0
   > parseIso "2024-13-05T07:08:09Z"
   None
   > parseIso "2024-03-05T07:08:09z"
   None
   > parseIso "2024-03-05T07:08:09Z1"
   None
   > map toComponents (parseIso "2024-03-05T07:08:09.123Z")
   Some (Components { year = 2024, month = 3, day = 5, hour = 7, minute = 8, second = 9, millisecond = 123 })
   > parseIso "2024-03-05T07:08:09.000Z"
   None
   > parseIso "2023-02-29T00:00:00Z"
   None
   > map toEpochSeconds (parseIso "-0044-01-01T00:00:00Z")
   Some (-63555753600)
   > parseIso "+2024-03-05T07:08:09Z"
   None -}
export
parseIso : String -> Option DateTime
parseIso s = do
  m <- reFind isoRe s
  match m.groups
    (Some gy) :: (Some gmo) :: (Some gd) :: (Some gh) :: (Some gmi) :: (Some gs) :: gms :: [] =>
      let y = Int.parse gy.text
      let mo = Int.parse gmo.text
      let d = Int.parse gd.text
      let h = Int.parse gh.text
      let mi = Int.parse gmi.text
      let sec = Int.parse gs.text
      let ms = match gms
        Some g => Int.parse g.text
        None => Some 0
      do
        dt <- isoFields y mo d h mi sec ms
        if formatIso dt == s then Some dt else None
    _ => None

-- > map toComponents (parseIso "2024-03-05T07:08:09Z")
-- Some (Components { year = 2024, month = 3, day = 5, hour = 7, minute = 8, second = 9, millisecond = 0 })
-- > parseIso "2024-03-05 07:08:09Z"
-- None
-- > parseIso "not a date"
-- None

rfc3339Re : Regex
rfc3339Re =
  compileOrPanic
    "^(\\d{4})-(\\d{2})-(\\d{2})[Tt ](\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d+))?(?:[Zz]|([+-])(\\d{2}):(\\d{2}))$"

-- Minutes east of UTC from the sign, hour and minute groups of the offset;
-- all three are absent for `Z`. A group is digits, so `Int.parse` always answers.
rfc3339Offset : Option Group -> Option Group -> Option Group -> Option Int
rfc3339Offset (Some gsign) (Some goh) (Some gom) = do
  oh <- Int.parse goh.text
  om <- Int.parse gom.text
  if oh <= 23 && om <= 59 then
    Some (if gsign.text == "-" then 0 - (oh * 60 + om) else oh * 60 + om)
  else
    None
rfc3339Offset _ _ _ = Some 0

{- | The instant written in an RFC 3339 timestamp, as a UTC date and time, or
   `None`.

   The text is `YYYY-MM-DD`, a separator that is `T` or one space,
   `hh:mm:ss`, an optional fraction of a second (a `.` and one or more
   digits), and the offset from UTC: `Z`, or a sign with `hh:mm`. The two
   letters are read in either case. The offset is applied, so the result is
   the same instant in UTC and can fall on another day, month or year than
   the text; `-00:00` is UTC. The fraction
   is cut to the millisecond, never rounded up. This is the form that logs,
   `git log --date=iso-strict` and JSON from other tools write; where
   `parseIso` reads only what `formatIso` writes, this reads any year from
   0000 to 9999 and every timestamp `parseIso` reads for such a year, with
   the same answer.

   Three refusals are worth knowing. A timestamp with no offset is `None`,
   because it names no instant. A leap second, `23:59:60`, is `None`:
   `DateTime` has no second 60. Text around the timestamp, blanks and a
   trailing newline included, is `None`; trim it first. A date the calendar
   does not have, an offset hour above 23 or minute above 59, and an offset
   written without its colon or its leading zero are `None` too.

   > map formatIso (parseRfc3339 "2024-03-05T09:08:09+02:00")
   Some "2024-03-05T07:08:09Z"
   > map formatIso (parseRfc3339 "2024-01-01 00:30:00.123456-01:00")
   Some "2024-01-01T01:30:00.123Z"
   > map formatIso (parseRfc3339 "2024-03-05t07:08:09.5z")
   Some "2024-03-05T07:08:09.500Z"
   > parseRfc3339 "2024-03-05T07:08:09"
   None
   > parseRfc3339 "2016-12-31T23:59:60Z"
   None -}
export
parseRfc3339 : String -> Option DateTime
parseRfc3339 s = do
  m <- reFind rfc3339Re s
  match m.groups
    (Some gy) :: (Some gmo) :: (Some gd) :: (Some gh) :: (Some gmi) :: (Some gs) :: gfrac :: gsign :: goh :: gom :: [] =>
      let ms = match gfrac
        Some g => Int.parse (sliceClamped 0 3 (g.text ++ "000"))
        None => Some 0
      do
        dt <- isoFields
          (Int.parse gy.text)
          (Int.parse gmo.text)
          (Int.parse gd.text)
          (Int.parse gh.text)
          (Int.parse gmi.text)
          (Int.parse gs.text)
          ms
        off <- rfc3339Offset gsign goh gom
        Some (shift (millis (0 - off * 60000)) dt)
    _ => None

-- Derived `Ord DateTime` is lexicographic in field order (year, month, day,
-- hour, minute, second, millisecond), so `millisecond` must stay the last
-- field: the order then agrees with epoch milliseconds.

-- | `display` renders a date and time in ISO 8601 form, like `formatIso`.
export impl Display DateTime where
  display dt = formatIso dt

-- | The current UTC date and time, to the second: `millisecond` is 0.
export
now : Unit -> <Clock> DateTime
now u = fromEpochSeconds (floatToInt (wallTimeSec u))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("int") ((mem "floorDiv" false) (mem "floorMod" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("string") ((mem "padLeft" false) (mem "sliceClamped" false))))
(DUse false (UseGroup ("regex") ((mem "Group" false) (mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind"))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "days" false) (mem "millis" false) (mem "toMillis" false))))
(DData Public "Components" () ((variant "Components" (ConNamed (field "year" (TyCon "Int")) (field "month" (TyCon "Int")) (field "day" (TyCon "Int")) (field "hour" (TyCon "Int")) (field "minute" (TyCon "Int")) (field "second" (TyCon "Int")) (field "millisecond" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Components")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Components" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) (PRec "Components" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2")) (rf "hour" (PVar "$der$b3")) (rf "minute" (PVar "$der$b4")) (rf "second" (PVar "$der$b5")) (rf "millisecond" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "Components")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Components" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Components {")) (ELit (LString " year = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", month = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", day = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", hour = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", minute = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", second = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", millisecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DData Abstract "DateTime" () ((variant "DateTime" (ConNamed (field "year" (TyCon "Int")) (field "month" (TyCon "Int")) (field "day" (TyCon "Int")) (field "hour" (TyCon "Int")) (field "minute" (TyCon "Int")) (field "second" (TyCon "Int")) (field "millisecond" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "DateTime")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DateTime" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) (PRec "DateTime" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2")) (rf "hour" (PVar "$der$b3")) (rf "minute" (PVar "$der$b4")) (rf "second" (PVar "$der$b5")) (rf "millisecond" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Ord" ((TyCon "DateTime")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DateTime" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) (PRec "DateTime" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2")) (rf "hour" (PVar "$der$b3")) (rf "minute" (PVar "$der$b4")) (rf "second" (PVar "$der$b5")) (rf "millisecond" (PVar "$der$b6"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a3")) (EVar "$der$b3")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a4")) (EVar "$der$b4")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a5")) (EVar "$der$b5")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a6")) (EVar "$der$b6"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "DateTime")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DateTime" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DateTime {")) (ELit (LString " year = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", month = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", day = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", hour = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", minute = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", second = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", millisecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DTypeSig false "daysFromCivil" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "daysFromCivil" ((PVar "y0") (PVar "m") (PVar "d")) (EBlock (DoLet false false (PVar "y") (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 2))) (EBinOp "-" (EVar "y0") (ELit (LInt 1))) (EVar "y0"))) (DoLet false false (PVar "era") (EBinOp "/" (EIf (EBinOp ">=" (EVar "y") (ELit (LInt 0))) (EVar "y") (EBinOp "-" (EVar "y") (ELit (LInt 399)))) (ELit (LInt 400)))) (DoLet false false (PVar "yoe") (EBinOp "-" (EVar "y") (EBinOp "*" (EVar "era") (ELit (LInt 400))))) (DoLet false false (PVar "mp") (EIf (EBinOp ">" (EVar "m") (ELit (LInt 2))) (EBinOp "-" (EVar "m") (ELit (LInt 3))) (EBinOp "+" (EVar "m") (ELit (LInt 9))))) (DoLet false false (PVar "doy") (EBinOp "-" (EBinOp "+" (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 153)) (EVar "mp")) (ELit (LInt 2))) (ELit (LInt 5))) (EVar "d")) (ELit (LInt 1)))) (DoLet false false (PVar "doe") (EBinOp "+" (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "yoe") (ELit (LInt 365))) (EBinOp "/" (EVar "yoe") (ELit (LInt 4)))) (EBinOp "/" (EVar "yoe") (ELit (LInt 100)))) (EVar "doy"))) (DoExpr (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "era") (ELit (LInt 146097))) (EVar "doe")) (ELit (LInt 719468))))))
(DTypeSig false "civilFromDays" (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "civilFromDays" ((PVar "z0")) (EBlock (DoLet false false (PVar "z") (EBinOp "+" (EVar "z0") (ELit (LInt 719468)))) (DoLet false false (PVar "era") (EBinOp "/" (EIf (EBinOp ">=" (EVar "z") (ELit (LInt 0))) (EVar "z") (EBinOp "-" (EVar "z") (ELit (LInt 146096)))) (ELit (LInt 146097)))) (DoLet false false (PVar "doe") (EBinOp "-" (EVar "z") (EBinOp "*" (EVar "era") (ELit (LInt 146097))))) (DoLet false false (PVar "yoe") (EBinOp "/" (EBinOp "-" (EBinOp "+" (EBinOp "-" (EVar "doe") (EBinOp "/" (EVar "doe") (ELit (LInt 1460)))) (EBinOp "/" (EVar "doe") (ELit (LInt 36524)))) (EBinOp "/" (EVar "doe") (ELit (LInt 146096)))) (ELit (LInt 365)))) (DoLet false false (PVar "y") (EBinOp "+" (EVar "yoe") (EBinOp "*" (EVar "era") (ELit (LInt 400))))) (DoLet false false (PVar "doy") (EBinOp "-" (EVar "doe") (EBinOp "-" (EBinOp "+" (EBinOp "*" (ELit (LInt 365)) (EVar "yoe")) (EBinOp "/" (EVar "yoe") (ELit (LInt 4)))) (EBinOp "/" (EVar "yoe") (ELit (LInt 100)))))) (DoLet false false (PVar "mp") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 5)) (EVar "doy")) (ELit (LInt 2))) (ELit (LInt 153)))) (DoLet false false (PVar "d") (EBinOp "+" (EBinOp "-" (EVar "doy") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 153)) (EVar "mp")) (ELit (LInt 2))) (ELit (LInt 5)))) (ELit (LInt 1)))) (DoLet false false (PVar "m") (EIf (EBinOp "<" (EVar "mp") (ELit (LInt 10))) (EBinOp "+" (EVar "mp") (ELit (LInt 3))) (EBinOp "-" (EVar "mp") (ELit (LInt 9))))) (DoExpr (ETuple (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 2))) (EBinOp "+" (EVar "y") (ELit (LInt 1))) (EVar "y")) (EVar "m") (EVar "d")))))
(DTypeSig true "fromComponents" (TyFun (TyCon "Components") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "fromComponents" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "c") "month") (ELit (LInt 1))) (EBinOp "<=" (EFieldAccess (EVar "c") "month") (ELit (LInt 12)))) (EBinOp ">=" (EFieldAccess (EVar "c") "day") (ELit (LInt 1)))) (EBinOp "<=" (EFieldAccess (EVar "c") "day") (ELit (LInt 31)))) (EBinOp "==" (EApp (EVar "civilFromDays") (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "c") "year")) (EFieldAccess (EVar "c") "month")) (EFieldAccess (EVar "c") "day"))) (ETuple (EFieldAccess (EVar "c") "year") (EFieldAccess (EVar "c") "month") (EFieldAccess (EVar "c") "day")))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 23))) (EFieldAccess (EVar "c") "hour"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 59))) (EFieldAccess (EVar "c") "minute"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 59))) (EFieldAccess (EVar "c") "second"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 999))) (EFieldAccess (EVar "c") "millisecond"))) (EApp (EVar "Some") (ERecordCreate "DateTime" ((fa "year" (EFieldAccess (EVar "c") "year")) (fa "month" (EFieldAccess (EVar "c") "month")) (fa "day" (EFieldAccess (EVar "c") "day")) (fa "hour" (EFieldAccess (EVar "c") "hour")) (fa "minute" (EFieldAccess (EVar "c") "minute")) (fa "second" (EFieldAccess (EVar "c") "second")) (fa "millisecond" (EFieldAccess (EVar "c") "millisecond"))))) (EVar "None")))
(DTypeSig false "between" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "between" ((PVar "lo") (PVar "hi") (PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (EVar "lo")) (EBinOp "<=" (EVar "n") (EVar "hi"))))
(DTypeSig true "toComponents" (TyFun (TyCon "DateTime") (TyCon "Components")))
(DFunDef false "toComponents" ((PVar "dt")) (ERecordCreate "Components" ((fa "year" (EFieldAccess (EVar "dt") "year")) (fa "month" (EFieldAccess (EVar "dt") "month")) (fa "day" (EFieldAccess (EVar "dt") "day")) (fa "hour" (EFieldAccess (EVar "dt") "hour")) (fa "minute" (EFieldAccess (EVar "dt") "minute")) (fa "second" (EFieldAccess (EVar "dt") "second")) (fa "millisecond" (EFieldAccess (EVar "dt") "millisecond")))))
(DTypeSig true "year" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "year" ((PVar "dt")) (EFieldAccess (EVar "dt") "year"))
(DTypeSig true "month" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "month" ((PVar "dt")) (EFieldAccess (EVar "dt") "month"))
(DTypeSig true "day" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "day" ((PVar "dt")) (EFieldAccess (EVar "dt") "day"))
(DTypeSig true "hour" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "hour" ((PVar "dt")) (EFieldAccess (EVar "dt") "hour"))
(DTypeSig true "minute" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "minute" ((PVar "dt")) (EFieldAccess (EVar "dt") "minute"))
(DTypeSig true "second" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "second" ((PVar "dt")) (EFieldAccess (EVar "dt") "second"))
(DTypeSig true "millisecond" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "millisecond" ((PVar "dt")) (EFieldAccess (EVar "dt") "millisecond"))
(DTypeSig true "fromEpochSeconds" (TyFun (TyCon "Int") (TyCon "DateTime")))
(DFunDef false "fromEpochSeconds" ((PVar "secs")) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EVar "floorDiv") (EVar "secs")) (ELit (LInt 86400)))) (DoLet false false (PVar "sod") (EBinOp "-" (EVar "secs") (EBinOp "*" (EVar "ds") (ELit (LInt 86400))))) (DoExpr (EMatch (EApp (EVar "civilFromDays") (EVar "ds")) (arm (PTuple (PVar "y") (PVar "m") (PVar "d")) () (ERecordCreate "DateTime" ((fa "year" (EVar "y")) (fa "month" (EVar "m")) (fa "day" (EVar "d")) (fa "hour" (EBinOp "/" (EVar "sod") (ELit (LInt 3600)))) (fa "minute" (EBinOp "%" (EBinOp "/" (EVar "sod") (ELit (LInt 60))) (ELit (LInt 60)))) (fa "second" (EBinOp "%" (EVar "sod") (ELit (LInt 60)))) (fa "millisecond" (ELit (LInt 0))))))))))
(DTypeSig true "toEpochSeconds" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "toEpochSeconds" ((PVar "dt")) (EBinOp "+" (EBinOp "+" (EBinOp "+" (EBinOp "*" (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "dt") "year")) (EFieldAccess (EVar "dt") "month")) (EFieldAccess (EVar "dt") "day")) (ELit (LInt 86400))) (EBinOp "*" (EFieldAccess (EVar "dt") "hour") (ELit (LInt 3600)))) (EBinOp "*" (EFieldAccess (EVar "dt") "minute") (ELit (LInt 60)))) (EFieldAccess (EVar "dt") "second")))
(DTypeSig false "toEpochMillis" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "toEpochMillis" ((PVar "dt")) (EBinOp "+" (EBinOp "*" (EApp (EVar "toEpochSeconds") (EVar "dt")) (ELit (LInt 1000))) (EFieldAccess (EVar "dt") "millisecond")))
(DTypeSig false "fromEpochMillis" (TyFun (TyCon "Int") (TyCon "DateTime")))
(DFunDef false "fromEpochMillis" ((PVar "ms")) (EBlock (DoLet false false (PVar "secs") (EApp (EApp (EVar "floorDiv") (EVar "ms")) (ELit (LInt 1000)))) (DoExpr (ERecordUpdate (EApp (EVar "fromEpochSeconds") (EVar "secs")) ((fa "millisecond" (EApp (EApp (EVar "floorMod") (EVar "ms")) (ELit (LInt 1000)))))))))
(DTypeSig true "shift" (TyFun (TyCon "Duration") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "shift" ((PVar "d") (PVar "dt")) (EApp (EVar "fromEpochMillis") (EBinOp "+" (EApp (EVar "toEpochMillis") (EVar "dt")) (EApp (EVar "toMillis") (EVar "d")))))
(DTypeSig true "durationBetween" (TyFun (TyCon "DateTime") (TyFun (TyCon "DateTime") (TyCon "Duration"))))
(DFunDef false "durationBetween" ((PVar "start") (PVar "end")) (EApp (EVar "millis") (EBinOp "-" (EApp (EVar "toEpochMillis") (EVar "end")) (EApp (EVar "toEpochMillis") (EVar "start")))))
(DData Public "Weekday" () ((variant "Monday" (ConPos)) (variant "Tuesday" (ConPos)) (variant "Wednesday" (ConPos)) (variant "Thursday" (ConPos)) (variant "Friday" (ConPos)) (variant "Saturday" (ConPos)) (variant "Sunday" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Weekday")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Monday") (PCon "Monday")) () (EVar "True")) (arm (PTuple (PCon "Tuesday") (PCon "Tuesday")) () (EVar "True")) (arm (PTuple (PCon "Wednesday") (PCon "Wednesday")) () (EVar "True")) (arm (PTuple (PCon "Thursday") (PCon "Thursday")) () (EVar "True")) (arm (PTuple (PCon "Friday") (PCon "Friday")) () (EVar "True")) (arm (PTuple (PCon "Saturday") (PCon "Saturday")) () (EVar "True")) (arm (PTuple (PCon "Sunday") (PCon "Sunday")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Weekday")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Monday") (PCon "Monday")) () (EVar "Eq")) (arm (PTuple (PCon "Monday") (PCon "Tuesday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Wednesday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Tuesday") (PCon "Tuesday")) () (EVar "Eq")) (arm (PTuple (PCon "Tuesday") (PCon "Wednesday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Wednesday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Wednesday") (PCon "Wednesday")) () (EVar "Eq")) (arm (PTuple (PCon "Wednesday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Thursday")) () (EVar "Eq")) (arm (PTuple (PCon "Thursday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Friday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Friday")) () (EVar "Eq")) (arm (PTuple (PCon "Friday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Friday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Saturday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Friday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Saturday")) () (EVar "Eq")) (arm (PTuple (PCon "Saturday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Sunday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Friday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Saturday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Sunday")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Weekday")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Monday") () (ELit (LString "Monday"))) (arm (PCon "Tuesday") () (ELit (LString "Tuesday"))) (arm (PCon "Wednesday") () (ELit (LString "Wednesday"))) (arm (PCon "Thursday") () (ELit (LString "Thursday"))) (arm (PCon "Friday") () (ELit (LString "Friday"))) (arm (PCon "Saturday") () (ELit (LString "Saturday"))) (arm (PCon "Sunday") () (ELit (LString "Sunday")))))))
(DTypeSig true "weekday" (TyFun (TyCon "DateTime") (TyCon "Weekday")))
(DFunDef false "weekday" ((PVar "dt")) (EMatch (EApp (EApp (EVar "floorMod") (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "dt") "year")) (EFieldAccess (EVar "dt") "month")) (EFieldAccess (EVar "dt") "day"))) (ELit (LInt 7))) (arm (PLit (LInt 0)) () (EVar "Thursday")) (arm (PLit (LInt 1)) () (EVar "Friday")) (arm (PLit (LInt 2)) () (EVar "Saturday")) (arm (PLit (LInt 3)) () (EVar "Sunday")) (arm (PLit (LInt 4)) () (EVar "Monday")) (arm (PLit (LInt 5)) () (EVar "Tuesday")) (arm PWild () (EVar "Wednesday"))))
(DTypeSig true "dayOfYear" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "dayOfYear" ((PVar "dt")) (EBinOp "+" (EBinOp "-" (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "dt") "year")) (EFieldAccess (EVar "dt") "month")) (EFieldAccess (EVar "dt") "day")) (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "dt") "year")) (ELit (LInt 1))) (ELit (LInt 1)))) (ELit (LInt 1))))
(DTypeSig false "pad2" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pad2" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "++" (ELit (LString "0")) (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "pad4" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pad4" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "++" (ELit (LString "000")) (EApp (EVar "intToString") (EVar "n"))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 100))) (EBinOp "++" (ELit (LString "00")) (EApp (EVar "intToString") (EVar "n"))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 1000))) (EBinOp "++" (ELit (LString "0")) (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "intToString") (EVar "n"))))))
(DTypeSig false "isoYear" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "isoYear" ((PVar "y")) (EIf (EBinOp "<" (EVar "y") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EApp (EVar "pad4") (EBinOp "-" (ELit (LInt 0)) (EVar "y")))) (EIf (EBinOp ">" (EVar "y") (ELit (LInt 9999))) (EBinOp "++" (ELit (LString "+")) (EApp (EVar "intToString") (EVar "y"))) (EApp (EVar "pad4") (EVar "y")))))
(DTypeSig true "formatIso" (TyFun (TyCon "DateTime") (TyCon "String")))
(DFunDef false "formatIso" ((PVar "dt")) (EBlock (DoLet false false (PVar "frac") (EIf (EBinOp "==" (EFieldAccess (EVar "dt") "millisecond") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EFieldAccess (EVar "dt") "millisecond"))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "isoYear") (EFieldAccess (EVar "dt") "year")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "month")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "day")))) (ELit (LString "T"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "hour")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "minute")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "second")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "frac"))) (ELit (LString "Z"))))))
(DTypeSig false "isoFields" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "DateTime"))))))))))
(DFunDef false "isoFields" ((PCon "Some" (PVar "y")) (PCon "Some" (PVar "mo")) (PCon "Some" (PVar "d")) (PCon "Some" (PVar "h")) (PCon "Some" (PVar "mi")) (PCon "Some" (PVar "sec")) (PCon "Some" (PVar "ms"))) (EApp (EVar "fromComponents") (ERecordCreate "Components" ((fa "year" (EVar "y")) (fa "month" (EVar "mo")) (fa "day" (EVar "d")) (fa "hour" (EVar "h")) (fa "minute" (EVar "mi")) (fa "second" (EVar "sec")) (fa "millisecond" (EVar "ms"))))))
(DFunDef false "isoFields" (PWild PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "isoRe" (TyCon "Regex"))
(DFunDef false "isoRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^([+-]?\\d{4,9})-(\\d{2})-(\\d{2})T(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?Z$"))))
(DTypeSig true "parseIso" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseIso" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "isoRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gms") (PList)))))))) () (EBlock (DoLet false false (PVar "y") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (DoLet false false (PVar "mo") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmo") "text"))) (DoLet false false (PVar "d") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (DoLet false false (PVar "h") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (DoLet false false (PVar "mi") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (DoLet false false (PVar "sec") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (DoLet false false (PVar "ms") (EMatch (EVar "gms") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EVar "y")) (EVar "mo")) (EVar "d")) (EVar "h")) (EVar "mi")) (EVar "sec")) (EVar "ms"))) (ELam ((PVar "dt")) (EIf (EBinOp "==" (EApp (EVar "formatIso") (EVar "dt")) (EVar "s")) (EApp (EVar "Some") (EVar "dt")) (EVar "None"))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "rfc3339Re" (TyCon "Regex"))
(DFunDef false "rfc3339Re" () (EApp (EVar "compileOrPanic") (ELit (LString "^(\\d{4})-(\\d{2})-(\\d{2})[Tt ](\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d+))?(?:[Zz]|([+-])(\\d{2}):(\\d{2}))$"))))
(DTypeSig false "rfc3339Offset" (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "rfc3339Offset" ((PCon "Some" (PVar "gsign")) (PCon "Some" (PVar "goh")) (PCon "Some" (PVar "gom"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "goh") "text"))) (ELam ((PVar "oh")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gom") "text"))) (ELam ((PVar "om")) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "oh") (ELit (LInt 23))) (EBinOp "<=" (EVar "om") (ELit (LInt 59)))) (EApp (EVar "Some") (EIf (EBinOp "==" (EFieldAccess (EVar "gsign") "text") (ELit (LString "-"))) (EBinOp "-" (ELit (LInt 0)) (EBinOp "+" (EBinOp "*" (EVar "oh") (ELit (LInt 60))) (EVar "om"))) (EBinOp "+" (EBinOp "*" (EVar "oh") (ELit (LInt 60))) (EVar "om")))) (EVar "None")))))))
(DFunDef false "rfc3339Offset" (PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 0))))
(DTypeSig true "parseRfc3339" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseRfc3339" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "rfc3339Re")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gfrac") (PCons (PVar "gsign") (PCons (PVar "goh") (PCons (PVar "gom") (PList))))))))))) () (EBlock (DoLet false false (PVar "ms") (EMatch (EVar "gfrac") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (ELit (LInt 3))) (EBinOp "++" (EFieldAccess (EVar "g") "text") (ELit (LString "000")))))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmo") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (EVar "ms"))) (ELam ((PVar "dt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rfc3339Offset") (EVar "gsign")) (EVar "goh")) (EVar "gom"))) (ELam ((PVar "off")) (EApp (EVar "Some") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (EBinOp "*" (EVar "off") (ELit (LInt 60000)))))) (EVar "dt")))))))))) (arm PWild () (EVar "None"))))))
(DImpl true "Display" ((TyCon "DateTime")) () ((im "display" ((PVar "dt")) (EApp (EVar "formatIso") (EVar "dt")))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "DateTime"))))
(DFunDef false "now" ((PVar "u")) (EApp (EVar "fromEpochSeconds") (EApp (EVar "floatToInt") (EApp (EVar "wallTimeSec") (EVar "u")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("int") ((mem "floorDiv" false) (mem "floorMod" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("string") ((mem "padLeft" false) (mem "sliceClamped" false))))
(DUse false (UseGroup ("regex") ((mem "Group" false) (mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind"))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "days" false) (mem "millis" false) (mem "toMillis" false))))
(DData Public "Components" () ((variant "Components" (ConNamed (field "year" (TyCon "Int")) (field "month" (TyCon "Int")) (field "day" (TyCon "Int")) (field "hour" (TyCon "Int")) (field "minute" (TyCon "Int")) (field "second" (TyCon "Int")) (field "millisecond" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Components")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Components" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) (PRec "Components" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2")) (rf "hour" (PVar "$der$b3")) (rf "minute" (PVar "$der$b4")) (rf "second" (PVar "$der$b5")) (rf "millisecond" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "Components")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Components" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Components {")) (ELit (LString " year = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", month = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", day = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", hour = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", minute = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", second = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", millisecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DData Abstract "DateTime" () ((variant "DateTime" (ConNamed (field "year" (TyCon "Int")) (field "month" (TyCon "Int")) (field "day" (TyCon "Int")) (field "hour" (TyCon "Int")) (field "minute" (TyCon "Int")) (field "second" (TyCon "Int")) (field "millisecond" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "DateTime")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DateTime" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) (PRec "DateTime" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2")) (rf "hour" (PVar "$der$b3")) (rf "minute" (PVar "$der$b4")) (rf "second" (PVar "$der$b5")) (rf "millisecond" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Ord" ((TyCon "DateTime")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DateTime" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) (PRec "DateTime" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2")) (rf "hour" (PVar "$der$b3")) (rf "minute" (PVar "$der$b4")) (rf "second" (PVar "$der$b5")) (rf "millisecond" (PVar "$der$b6"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a3")) (EVar "$der$b3")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a4")) (EVar "$der$b4")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a5")) (EVar "$der$b5")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a6")) (EVar "$der$b6"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "DateTime")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DateTime" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DateTime {")) (ELit (LString " year = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", month = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", day = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", hour = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", minute = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", second = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", millisecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DTypeSig false "daysFromCivil" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "daysFromCivil" ((PVar "y0") (PVar "m") (PVar "d")) (EBlock (DoLet false false (PVar "y") (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 2))) (EBinOp "-" (EVar "y0") (ELit (LInt 1))) (EVar "y0"))) (DoLet false false (PVar "era") (EBinOp "/" (EIf (EBinOp ">=" (EVar "y") (ELit (LInt 0))) (EVar "y") (EBinOp "-" (EVar "y") (ELit (LInt 399)))) (ELit (LInt 400)))) (DoLet false false (PVar "yoe") (EBinOp "-" (EVar "y") (EBinOp "*" (EVar "era") (ELit (LInt 400))))) (DoLet false false (PVar "mp") (EIf (EBinOp ">" (EVar "m") (ELit (LInt 2))) (EBinOp "-" (EVar "m") (ELit (LInt 3))) (EBinOp "+" (EVar "m") (ELit (LInt 9))))) (DoLet false false (PVar "doy") (EBinOp "-" (EBinOp "+" (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 153)) (EVar "mp")) (ELit (LInt 2))) (ELit (LInt 5))) (EVar "d")) (ELit (LInt 1)))) (DoLet false false (PVar "doe") (EBinOp "+" (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "yoe") (ELit (LInt 365))) (EBinOp "/" (EVar "yoe") (ELit (LInt 4)))) (EBinOp "/" (EVar "yoe") (ELit (LInt 100)))) (EVar "doy"))) (DoExpr (EBinOp "-" (EBinOp "+" (EBinOp "*" (EVar "era") (ELit (LInt 146097))) (EVar "doe")) (ELit (LInt 719468))))))
(DTypeSig false "civilFromDays" (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "civilFromDays" ((PVar "z0")) (EBlock (DoLet false false (PVar "z") (EBinOp "+" (EVar "z0") (ELit (LInt 719468)))) (DoLet false false (PVar "era") (EBinOp "/" (EIf (EBinOp ">=" (EVar "z") (ELit (LInt 0))) (EVar "z") (EBinOp "-" (EVar "z") (ELit (LInt 146096)))) (ELit (LInt 146097)))) (DoLet false false (PVar "doe") (EBinOp "-" (EVar "z") (EBinOp "*" (EVar "era") (ELit (LInt 146097))))) (DoLet false false (PVar "yoe") (EBinOp "/" (EBinOp "-" (EBinOp "+" (EBinOp "-" (EVar "doe") (EBinOp "/" (EVar "doe") (ELit (LInt 1460)))) (EBinOp "/" (EVar "doe") (ELit (LInt 36524)))) (EBinOp "/" (EVar "doe") (ELit (LInt 146096)))) (ELit (LInt 365)))) (DoLet false false (PVar "y") (EBinOp "+" (EVar "yoe") (EBinOp "*" (EVar "era") (ELit (LInt 400))))) (DoLet false false (PVar "doy") (EBinOp "-" (EVar "doe") (EBinOp "-" (EBinOp "+" (EBinOp "*" (ELit (LInt 365)) (EVar "yoe")) (EBinOp "/" (EVar "yoe") (ELit (LInt 4)))) (EBinOp "/" (EVar "yoe") (ELit (LInt 100)))))) (DoLet false false (PVar "mp") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 5)) (EVar "doy")) (ELit (LInt 2))) (ELit (LInt 153)))) (DoLet false false (PVar "d") (EBinOp "+" (EBinOp "-" (EVar "doy") (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 153)) (EVar "mp")) (ELit (LInt 2))) (ELit (LInt 5)))) (ELit (LInt 1)))) (DoLet false false (PVar "m") (EIf (EBinOp "<" (EVar "mp") (ELit (LInt 10))) (EBinOp "+" (EVar "mp") (ELit (LInt 3))) (EBinOp "-" (EVar "mp") (ELit (LInt 9))))) (DoExpr (ETuple (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 2))) (EBinOp "+" (EVar "y") (ELit (LInt 1))) (EVar "y")) (EVar "m") (EVar "d")))))
(DTypeSig true "fromComponents" (TyFun (TyCon "Components") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "fromComponents" ((PVar "c")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "c") "month") (ELit (LInt 1))) (EBinOp "<=" (EFieldAccess (EVar "c") "month") (ELit (LInt 12)))) (EBinOp ">=" (EFieldAccess (EVar "c") "day") (ELit (LInt 1)))) (EBinOp "<=" (EFieldAccess (EVar "c") "day") (ELit (LInt 31)))) (EBinOp "==" (EApp (EVar "civilFromDays") (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "c") "year")) (EFieldAccess (EVar "c") "month")) (EFieldAccess (EVar "c") "day"))) (ETuple (EFieldAccess (EVar "c") "year") (EFieldAccess (EVar "c") "month") (EFieldAccess (EVar "c") "day")))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 23))) (EFieldAccess (EVar "c") "hour"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 59))) (EFieldAccess (EVar "c") "minute"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 59))) (EFieldAccess (EVar "c") "second"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 999))) (EFieldAccess (EVar "c") "millisecond"))) (EApp (EVar "Some") (ERecordCreate "DateTime" ((fa "year" (EFieldAccess (EVar "c") "year")) (fa "month" (EFieldAccess (EVar "c") "month")) (fa "day" (EFieldAccess (EVar "c") "day")) (fa "hour" (EFieldAccess (EVar "c") "hour")) (fa "minute" (EFieldAccess (EVar "c") "minute")) (fa "second" (EFieldAccess (EVar "c") "second")) (fa "millisecond" (EFieldAccess (EVar "c") "millisecond"))))) (EVar "None")))
(DTypeSig false "between" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "between" ((PVar "lo") (PVar "hi") (PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (EVar "lo")) (EBinOp "<=" (EVar "n") (EVar "hi"))))
(DTypeSig true "toComponents" (TyFun (TyCon "DateTime") (TyCon "Components")))
(DFunDef false "toComponents" ((PVar "dt")) (ERecordCreate "Components" ((fa "year" (EFieldAccess (EVar "dt") "year")) (fa "month" (EFieldAccess (EVar "dt") "month")) (fa "day" (EFieldAccess (EVar "dt") "day")) (fa "hour" (EFieldAccess (EVar "dt") "hour")) (fa "minute" (EFieldAccess (EVar "dt") "minute")) (fa "second" (EFieldAccess (EVar "dt") "second")) (fa "millisecond" (EFieldAccess (EVar "dt") "millisecond")))))
(DTypeSig true "year" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "year" ((PVar "dt")) (EFieldAccess (EVar "dt") "year"))
(DTypeSig true "month" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "month" ((PVar "dt")) (EFieldAccess (EVar "dt") "month"))
(DTypeSig true "day" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "day" ((PVar "dt")) (EFieldAccess (EVar "dt") "day"))
(DTypeSig true "hour" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "hour" ((PVar "dt")) (EFieldAccess (EVar "dt") "hour"))
(DTypeSig true "minute" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "minute" ((PVar "dt")) (EFieldAccess (EVar "dt") "minute"))
(DTypeSig true "second" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "second" ((PVar "dt")) (EFieldAccess (EVar "dt") "second"))
(DTypeSig true "millisecond" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "millisecond" ((PVar "dt")) (EFieldAccess (EVar "dt") "millisecond"))
(DTypeSig true "fromEpochSeconds" (TyFun (TyCon "Int") (TyCon "DateTime")))
(DFunDef false "fromEpochSeconds" ((PVar "secs")) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EVar "floorDiv") (EVar "secs")) (ELit (LInt 86400)))) (DoLet false false (PVar "sod") (EBinOp "-" (EVar "secs") (EBinOp "*" (EVar "ds") (ELit (LInt 86400))))) (DoExpr (EMatch (EApp (EVar "civilFromDays") (EVar "ds")) (arm (PTuple (PVar "y") (PVar "m") (PVar "d")) () (ERecordCreate "DateTime" ((fa "year" (EVar "y")) (fa "month" (EVar "m")) (fa "day" (EVar "d")) (fa "hour" (EBinOp "/" (EVar "sod") (ELit (LInt 3600)))) (fa "minute" (EBinOp "%" (EBinOp "/" (EVar "sod") (ELit (LInt 60))) (ELit (LInt 60)))) (fa "second" (EBinOp "%" (EVar "sod") (ELit (LInt 60)))) (fa "millisecond" (ELit (LInt 0))))))))))
(DTypeSig true "toEpochSeconds" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "toEpochSeconds" ((PVar "dt")) (EBinOp "+" (EBinOp "+" (EBinOp "+" (EBinOp "*" (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "dt") "year")) (EFieldAccess (EVar "dt") "month")) (EFieldAccess (EVar "dt") "day")) (ELit (LInt 86400))) (EBinOp "*" (EFieldAccess (EVar "dt") "hour") (ELit (LInt 3600)))) (EBinOp "*" (EFieldAccess (EVar "dt") "minute") (ELit (LInt 60)))) (EFieldAccess (EVar "dt") "second")))
(DTypeSig false "toEpochMillis" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "toEpochMillis" ((PVar "dt")) (EBinOp "+" (EBinOp "*" (EApp (EVar "toEpochSeconds") (EVar "dt")) (ELit (LInt 1000))) (EFieldAccess (EVar "dt") "millisecond")))
(DTypeSig false "fromEpochMillis" (TyFun (TyCon "Int") (TyCon "DateTime")))
(DFunDef false "fromEpochMillis" ((PVar "ms")) (EBlock (DoLet false false (PVar "secs") (EApp (EApp (EVar "floorDiv") (EVar "ms")) (ELit (LInt 1000)))) (DoExpr (ERecordUpdate (EApp (EVar "fromEpochSeconds") (EVar "secs")) ((fa "millisecond" (EApp (EApp (EVar "floorMod") (EVar "ms")) (ELit (LInt 1000)))))))))
(DTypeSig true "shift" (TyFun (TyCon "Duration") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "shift" ((PVar "d") (PVar "dt")) (EApp (EVar "fromEpochMillis") (EBinOp "+" (EApp (EVar "toEpochMillis") (EVar "dt")) (EApp (EVar "toMillis") (EVar "d")))))
(DTypeSig true "durationBetween" (TyFun (TyCon "DateTime") (TyFun (TyCon "DateTime") (TyCon "Duration"))))
(DFunDef false "durationBetween" ((PVar "start") (PVar "end")) (EApp (EVar "millis") (EBinOp "-" (EApp (EVar "toEpochMillis") (EVar "end")) (EApp (EVar "toEpochMillis") (EVar "start")))))
(DData Public "Weekday" () ((variant "Monday" (ConPos)) (variant "Tuesday" (ConPos)) (variant "Wednesday" (ConPos)) (variant "Thursday" (ConPos)) (variant "Friday" (ConPos)) (variant "Saturday" (ConPos)) (variant "Sunday" (ConPos))) ())
(DImpl true "Eq" ((TyCon "Weekday")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Monday") (PCon "Monday")) () (EVar "True")) (arm (PTuple (PCon "Tuesday") (PCon "Tuesday")) () (EVar "True")) (arm (PTuple (PCon "Wednesday") (PCon "Wednesday")) () (EVar "True")) (arm (PTuple (PCon "Thursday") (PCon "Thursday")) () (EVar "True")) (arm (PTuple (PCon "Friday") (PCon "Friday")) () (EVar "True")) (arm (PTuple (PCon "Saturday") (PCon "Saturday")) () (EVar "True")) (arm (PTuple (PCon "Sunday") (PCon "Sunday")) () (EVar "True")) (arm (PTuple PWild PWild) () (EVar "False"))))))
(DImpl true "Ord" ((TyCon "Weekday")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Monday") (PCon "Monday")) () (EVar "Eq")) (arm (PTuple (PCon "Monday") (PCon "Tuesday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Wednesday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Monday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Tuesday") (PCon "Tuesday")) () (EVar "Eq")) (arm (PTuple (PCon "Tuesday") (PCon "Wednesday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Tuesday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Wednesday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Wednesday") (PCon "Wednesday")) () (EVar "Eq")) (arm (PTuple (PCon "Wednesday") (PCon "Thursday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Wednesday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Thursday") (PCon "Thursday")) () (EVar "Eq")) (arm (PTuple (PCon "Thursday") (PCon "Friday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Thursday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Friday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Friday") (PCon "Friday")) () (EVar "Eq")) (arm (PTuple (PCon "Friday") (PCon "Saturday")) () (EVar "Lt")) (arm (PTuple (PCon "Friday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Saturday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Friday")) () (EVar "Gt")) (arm (PTuple (PCon "Saturday") (PCon "Saturday")) () (EVar "Eq")) (arm (PTuple (PCon "Saturday") (PCon "Sunday")) () (EVar "Lt")) (arm (PTuple (PCon "Sunday") (PCon "Monday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Tuesday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Wednesday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Thursday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Friday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Saturday")) () (EVar "Gt")) (arm (PTuple (PCon "Sunday") (PCon "Sunday")) () (EVar "Eq"))))))
(DImpl true "Debug" ((TyCon "Weekday")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Monday") () (ELit (LString "Monday"))) (arm (PCon "Tuesday") () (ELit (LString "Tuesday"))) (arm (PCon "Wednesday") () (ELit (LString "Wednesday"))) (arm (PCon "Thursday") () (ELit (LString "Thursday"))) (arm (PCon "Friday") () (ELit (LString "Friday"))) (arm (PCon "Saturday") () (ELit (LString "Saturday"))) (arm (PCon "Sunday") () (ELit (LString "Sunday")))))))
(DTypeSig true "weekday" (TyFun (TyCon "DateTime") (TyCon "Weekday")))
(DFunDef false "weekday" ((PVar "dt")) (EMatch (EApp (EApp (EVar "floorMod") (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "dt") "year")) (EFieldAccess (EVar "dt") "month")) (EFieldAccess (EVar "dt") "day"))) (ELit (LInt 7))) (arm (PLit (LInt 0)) () (EVar "Thursday")) (arm (PLit (LInt 1)) () (EVar "Friday")) (arm (PLit (LInt 2)) () (EVar "Saturday")) (arm (PLit (LInt 3)) () (EVar "Sunday")) (arm (PLit (LInt 4)) () (EVar "Monday")) (arm (PLit (LInt 5)) () (EVar "Tuesday")) (arm PWild () (EVar "Wednesday"))))
(DTypeSig true "dayOfYear" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "dayOfYear" ((PVar "dt")) (EBinOp "+" (EBinOp "-" (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "dt") "year")) (EFieldAccess (EVar "dt") "month")) (EFieldAccess (EVar "dt") "day")) (EApp (EApp (EApp (EVar "daysFromCivil") (EFieldAccess (EVar "dt") "year")) (ELit (LInt 1))) (ELit (LInt 1)))) (ELit (LInt 1))))
(DTypeSig false "pad2" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pad2" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "++" (ELit (LString "0")) (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "pad4" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pad4" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 10))) (EBinOp "++" (ELit (LString "000")) (EApp (EVar "intToString") (EVar "n"))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 100))) (EBinOp "++" (ELit (LString "00")) (EApp (EVar "intToString") (EVar "n"))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 1000))) (EBinOp "++" (ELit (LString "0")) (EApp (EVar "intToString") (EVar "n"))) (EApp (EVar "intToString") (EVar "n"))))))
(DTypeSig false "isoYear" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "isoYear" ((PVar "y")) (EIf (EBinOp "<" (EVar "y") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EApp (EVar "pad4") (EBinOp "-" (ELit (LInt 0)) (EVar "y")))) (EIf (EBinOp ">" (EVar "y") (ELit (LInt 9999))) (EBinOp "++" (ELit (LString "+")) (EApp (EVar "intToString") (EVar "y"))) (EApp (EVar "pad4") (EVar "y")))))
(DTypeSig true "formatIso" (TyFun (TyCon "DateTime") (TyCon "String")))
(DFunDef false "formatIso" ((PVar "dt")) (EBlock (DoLet false false (PVar "frac") (EIf (EBinOp "==" (EFieldAccess (EVar "dt") "millisecond") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EFieldAccess (EVar "dt") "millisecond"))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "isoYear") (EFieldAccess (EVar "dt") "year")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "month")))) (ELit (LString "-"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "day")))) (ELit (LString "T"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "hour")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "minute")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "dt") "second")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "frac"))) (ELit (LString "Z"))))))
(DTypeSig false "isoFields" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "DateTime"))))))))))
(DFunDef false "isoFields" ((PCon "Some" (PVar "y")) (PCon "Some" (PVar "mo")) (PCon "Some" (PVar "d")) (PCon "Some" (PVar "h")) (PCon "Some" (PVar "mi")) (PCon "Some" (PVar "sec")) (PCon "Some" (PVar "ms"))) (EApp (EVar "fromComponents") (ERecordCreate "Components" ((fa "year" (EVar "y")) (fa "month" (EVar "mo")) (fa "day" (EVar "d")) (fa "hour" (EVar "h")) (fa "minute" (EVar "mi")) (fa "second" (EVar "sec")) (fa "millisecond" (EVar "ms"))))))
(DFunDef false "isoFields" (PWild PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "isoRe" (TyCon "Regex"))
(DFunDef false "isoRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^([+-]?\\d{4,9})-(\\d{2})-(\\d{2})T(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?Z$"))))
(DTypeSig true "parseIso" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseIso" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "isoRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gms") (PList)))))))) () (EBlock (DoLet false false (PVar "y") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (DoLet false false (PVar "mo") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmo") "text"))) (DoLet false false (PVar "d") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (DoLet false false (PVar "h") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (DoLet false false (PVar "mi") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (DoLet false false (PVar "sec") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (DoLet false false (PVar "ms") (EMatch (EVar "gms") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EVar "y")) (EVar "mo")) (EVar "d")) (EVar "h")) (EVar "mi")) (EVar "sec")) (EVar "ms"))) (ELam ((PVar "dt")) (EIf (EBinOp "==" (EApp (EVar "formatIso") (EVar "dt")) (EVar "s")) (EApp (EVar "Some") (EVar "dt")) (EVar "None"))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "rfc3339Re" (TyCon "Regex"))
(DFunDef false "rfc3339Re" () (EApp (EVar "compileOrPanic") (ELit (LString "^(\\d{4})-(\\d{2})-(\\d{2})[Tt ](\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d+))?(?:[Zz]|([+-])(\\d{2}):(\\d{2}))$"))))
(DTypeSig false "rfc3339Offset" (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "rfc3339Offset" ((PCon "Some" (PVar "gsign")) (PCon "Some" (PVar "goh")) (PCon "Some" (PVar "gom"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "goh") "text"))) (ELam ((PVar "oh")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gom") "text"))) (ELam ((PVar "om")) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "oh") (ELit (LInt 23))) (EBinOp "<=" (EVar "om") (ELit (LInt 59)))) (EApp (EVar "Some") (EIf (EBinOp "==" (EFieldAccess (EVar "gsign") "text") (ELit (LString "-"))) (EBinOp "-" (ELit (LInt 0)) (EBinOp "+" (EBinOp "*" (EVar "oh") (ELit (LInt 60))) (EVar "om"))) (EBinOp "+" (EBinOp "*" (EVar "oh") (ELit (LInt 60))) (EVar "om")))) (EVar "None")))))))
(DFunDef false "rfc3339Offset" (PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 0))))
(DTypeSig true "parseRfc3339" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseRfc3339" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "rfc3339Re")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gfrac") (PCons (PVar "gsign") (PCons (PVar "goh") (PCons (PVar "gom") (PList))))))))))) () (EBlock (DoLet false false (PVar "ms") (EMatch (EVar "gfrac") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (ELit (LInt 3))) (EBinOp "++" (EFieldAccess (EVar "g") "text") (ELit (LString "000")))))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmo") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (EVar "ms"))) (ELam ((PVar "dt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rfc3339Offset") (EVar "gsign")) (EVar "goh")) (EVar "gom"))) (ELam ((PVar "off")) (EApp (EVar "Some") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (EBinOp "*" (EVar "off") (ELit (LInt 60000)))))) (EVar "dt")))))))))) (arm PWild () (EVar "None"))))))
(DImpl true "Display" ((TyCon "DateTime")) () ((im "display" ((PVar "dt")) (EApp (EVar "formatIso") (EVar "dt")))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "DateTime"))))
(DFunDef false "now" ((PVar "u")) (EApp (EVar "fromEpochSeconds") (EApp (EVar "floatToInt") (EApp (EVar "wallTimeSec") (EVar "u")))))
