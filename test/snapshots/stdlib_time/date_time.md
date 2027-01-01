# META
source_lines=734
stages=DESUGAR,MARK
# SOURCE
{- | A date and time in UTC, to the millisecond.

   A `DateTime` is a `Date` of `time.date` and a `TimeOfDay` of
   `time.time_of_day`: `combine` puts the two together, and `date` and
   `timeOfDay` take them apart. `fromComponents` builds one from its
   calendar fields, a `Components` record, and answers `None` for fields
   that name no date and time; `toComponents` reads the fields back, and
   `year` to `millisecond` read one each. `fromEpochSeconds` and
   `toEpochSeconds` convert a `DateTime` to and from Unix time, `formatIso`
   and `parseIso` to and from ISO 8601 text, and `parseRfc3339` reads the
   RFC 3339 timestamps other tools write (an offset, any fraction). `shift`
   and `durationBetween` do exact arithmetic with a `Duration` of
   `time.duration`, `addMonths` and `addYears` move the date by calendar
   months and years and keep the time of day, and `weekday` and
   `dayOfYear` read the calendar. `now`
   reads the host clock.

   Every `DateTime` is UTC. Where a local clock matters, a function takes an
   `Offset` of `time.offset`: `formatRfc3339` and `parseRfc3339WithOffset`
   write and read text with an offset, and `toComponentsAt` and
   `fromComponentsAt` show and read the fields a clock at the offset shows.
   `formatHttp` and `parseHttp` write and read the date of an HTTP header.
   There are no named time zones. -}

import int.{floorDiv}
import int as Int
import list.{elemIndex, get}
import string.{padLeft, sliceClamped, trimLeft}
import regex.{Group, Regex, compileOrPanic, find as reFind}
import time.date.{Date, Weekday(..)}
import time.duration.{Duration, days, millis, minutes, toMillis}
import time.offset.{Offset}
import time.time_of_day.{TimeOfDay}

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

   Every value is a date of the proleptic Gregorian calendar, in a year from
   -999999 to 999999, and a time of day from 00:00:00.000 to 23:59:59.999.
   Values compare in chronological order. -}
export data DateTime = DateTime {
  date : Date,
  timeOfDay : TimeOfDay,
} deriving (Eq, Ord, Debug)

{- | The date and time at a time of day on a date.

   > map formatIso (map2 combine (Date.fromYmd 2024 2 29) (TimeOfDay.fromHms 7 8 9))
   Some "2024-02-29T07:08:09Z" -}
export
combine : Date -> TimeOfDay -> DateTime
combine d t = DateTime { date = d, timeOfDay = t }

{- | The date of a date and time.

   > Date.formatIso (date (fromEpochSeconds 1000000000))
   "2001-09-09" -}
export
date : DateTime -> Date
date dt = dt.date

{- | The time of day of a date and time.

   > TimeOfDay.formatIso (timeOfDay (fromEpochSeconds 1000000000))
   "01:46:40" -}
export
timeOfDay : DateTime -> TimeOfDay
timeOfDay dt = dt.timeOfDay

{- | The date and time with these calendar fields, or `None` when they name
   none.

   `month` must be from 1 to 12, `day` a day that month has in that year,
   `hour` from 0 to 23, `minute` and `second` from 0 to 59 and `millisecond`
   from 0 to 999. Leap years follow the proleptic Gregorian calendar, and
   year 0 is the year before year 1. A year outside -999999 to 999999 is
   `None` too.

   > map formatIso (fromComponents (Components { year = 2024, month = 2, day = 29, hour = 7, minute = 8, second = 9, millisecond = 0 }))
   Some "2024-02-29T07:08:09Z"
   > fromComponents (Components { year = 2023, month = 2, day = 29, hour = 7, minute = 8, second = 9, millisecond = 0 })
   None
   > fromComponents (Components { year = 2024, month = 3, day = 5, hour = 24, minute = 0, second = 0, millisecond = 0 })
   None -}
export
fromComponents : Components -> Option DateTime
fromComponents c = do
  d <- Date.fromYmd c.year c.month c.day
  t <- TimeOfDay.fromHmsMilli c.hour c.minute c.second c.millisecond
  Some (combine d t)

{- | The calendar fields of a date and time.

   `fromComponents (toComponents dt)` is `Some dt`.

   > toComponents (fromEpochSeconds 1000000000)
   Components { year = 2001, month = 9, day = 9, hour = 1, minute = 46, second = 40, millisecond = 0 } -}
export
toComponents : DateTime -> Components
toComponents dt = Components {
  year = year dt,
  month = month dt,
  day = day dt,
  hour = hour dt,
  minute = minute dt,
  second = second dt,
  millisecond = millisecond dt,
}

{- | The year of the date. Year 0 is the year before year 1.

   > year (fromEpochSeconds 1000000000)
   2001 -}
export
year : DateTime -> Int
year dt = Date.year dt.date

{- | The month of the date, from 1 for January to 12.

   > month (fromEpochSeconds 1000000000)
   9 -}
export
month : DateTime -> Int
month dt = Date.month dt.date

{- | The day of the month, from 1.

   > day (fromEpochSeconds 1000000000)
   9 -}
export
day : DateTime -> Int
day dt = Date.day dt.date

{- | The hour of the day, from 0 to 23.

   > hour (fromEpochSeconds 1000000000)
   1 -}
export
hour : DateTime -> Int
hour dt = TimeOfDay.hour dt.timeOfDay

{- | The minute of the hour, from 0 to 59.

   > minute (fromEpochSeconds 1000000000)
   46 -}
export
minute : DateTime -> Int
minute dt = TimeOfDay.minute dt.timeOfDay

{- | The second of the minute, from 0 to 59.

   > second (fromEpochSeconds 1000000000)
   40 -}
export
second : DateTime -> Int
second dt = TimeOfDay.second dt.timeOfDay

{- | The millisecond of the second, from 0 to 999.

   > millisecond (shift (millis 1500) (fromEpochSeconds 0))
   500 -}
export
millisecond : DateTime -> Int
millisecond dt = TimeOfDay.millisecond dt.timeOfDay

-- The time of day `ms` milliseconds after midnight. Every caller passes a
-- count it has reduced to one day, so the fields are in range.
timeAfterMidnight : Int -> TimeOfDay
timeAfterMidnight ms =
  optionOrPanic
    "time.date_time: a time of day outside one day"
    (TimeOfDay.fromHmsMilli
      (ms / 3600000)
      (ms / 60000 % 60)
      (ms / 1000 % 60)
      (ms % 1000))

{- | The UTC date and time at a number of seconds since the Unix epoch, with
   `millisecond` 0.

   Negative values, before 1970, work too. Panics when the date is outside
   the years -999999 to 999999.

   > formatIso (fromEpochSeconds 0)
   "1970-01-01T00:00:00Z"
   > formatIso (fromEpochSeconds 1000000000)
   "2001-09-09T01:46:40Z" -}
export
fromEpochSeconds : Int -> DateTime
fromEpochSeconds secs =
  let ds = floorDiv secs 86400
  combine
    (Date.fromEpochDays ds)
    (timeAfterMidnight ((secs - ds * 86400) * 1000))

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
toEpochSeconds dt = floorDiv (toEpochMillis dt) 1000

-- Milliseconds since the Unix epoch, and back. `floorDiv` keeps the split
-- into days and milliseconds exact before 1970.
toEpochMillis : DateTime -> Int
toEpochMillis dt =
  Date.toEpochDays dt.date * 86400000
    + toMillis (TimeOfDay.sinceMidnight dt.timeOfDay)

fromEpochMillis : Int -> DateTime
fromEpochMillis ms =
  let ds = floorDiv ms 86400000
  combine (Date.fromEpochDays ds) (timeAfterMidnight (ms - ds * 86400000))

{- | The date and time a duration later, or earlier when the duration is
   negative.

   Exact to the millisecond, across month, year and leap-day boundaries: a
   part of the duration finer than a millisecond is dropped.
   Panics when the result is outside the years -999999 to 999999.

   > formatIso (shift (millis 1500) (fromEpochSeconds 0))
   "1970-01-01T00:00:01.500Z"
   > formatIso (shift (days (0 - 1)) (fromEpochSeconds 0))
   "1969-12-31T00:00:00Z" -}
export
shift : Duration -> DateTime -> DateTime
shift d dt = fromEpochMillis (toEpochMillis dt + toMillis d)

{- | The duration from `start` to `end`, negative when `end` is earlier.

   `shift (durationBetween start end) start` is `end`.

   > toMillis (durationBetween (fromEpochSeconds 0) (fromEpochSeconds 90))
   90000 -}
export
durationBetween : DateTime -> DateTime -> Duration
durationBetween start end = millis (toEpochMillis end - toEpochMillis start)

{- | The date and time a number of months later, or earlier when the number
   is negative.

   The time of day stays the same, and the date moves as `addMonths` of
   `time.date` moves it: the day of the month stays the same when the new
   month has it, and is otherwise the new month's last day.
   Panics when the result is outside the years -999999 to 999999.

   > map (dt => formatIso (addMonths 1 dt)) (parseIso "2024-01-31T07:08:09Z")
   Some "2024-02-29T07:08:09Z" -}
export
addMonths : Int -> DateTime -> DateTime
addMonths n dt = combine (Date.addMonths n dt.date) dt.timeOfDay

{- | The date and time a number of years later, or earlier when the number
   is negative.

   The time of day stays the same, and February 29th becomes February 28th
   in a year that is not a leap year. `addYears n` is `addMonths (12 * n)`.
   Panics when the result is outside the years -999999 to 999999.

   > map (dt => formatIso (addYears 1 dt)) (parseIso "2024-02-29T07:08:09Z")
   Some "2025-02-28T07:08:09Z" -}
export
addYears : Int -> DateTime -> DateTime
addYears n dt = combine (Date.addYears n dt.date) dt.timeOfDay

{- | The day of the week of the date, by the proleptic Gregorian calendar.

   The time of day does not matter. `Weekday` is a type of `time.date`.

   > weekday (fromEpochSeconds 0)
   Thursday
   > map weekday (parseIso "2000-02-29T12:00:00Z")
   Some Tuesday -}
export
weekday : DateTime -> Weekday
weekday dt = Date.weekday dt.date

{- | The day of the year of the date, from 1 for January 1st to 365, or 366
   on December 31st of a leap year.

   > dayOfYear (fromEpochSeconds 0)
   1
   > map dayOfYear (parseIso "2024-12-31T00:00:00Z")
   Some 366 -}
export
dayOfYear : DateTime -> Int
dayOfYear dt = Date.dayOfYear dt.date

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
formatIso dt = "\{Date.formatIso dt.date}T\{TimeOfDay.formatIso dt.timeOfDay}Z"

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
    "^([+-]?\\d{4,6})-(\\d{2})-(\\d{2})T(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?Z$"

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
parseRfc3339 s = map fst (parseRfc3339WithOffset s)

{- | The instant written in an RFC 3339 timestamp, with the offset the text
   gave it, or `None`.

   The text is read as `parseRfc3339` reads it, and the date and time is
   the same instant in UTC. The offset is the one written; `Z`, `+00:00`
   and `-00:00` are all `Offset.utc`.

   > map (p => (formatIso (fst p), display (snd p))) (parseRfc3339WithOffset "2024-03-05T09:08:09+02:00")
   Some ("2024-03-05T07:08:09Z", "+02:00")
   > map (p => display (snd p)) (parseRfc3339WithOffset "2024-03-05T07:08:09Z")
   Some "Z"
   > map fst (parseRfc3339WithOffset "2024-03-05T07:08:09")
   None -}
export
parseRfc3339WithOffset : String -> Option (DateTime, Offset)
parseRfc3339WithOffset s = do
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
        east <- rfc3339Offset gsign goh gom
        off <- Offset.fromMinutes east
        Some (shift (minutes (0 - east)) dt, off)
    _ => None

-- The date and time whose fields are what a clock at `off` shows at `dt`.
atOffset : Offset -> DateTime -> DateTime
atOffset off dt = shift (minutes (Offset.toMinutes off)) dt

{- | The date and time in RFC 3339 form, as a clock at an offset from UTC
   shows it.

   The text is the local date and time followed by the offset: `Z` for
   `Offset.utc`, and otherwise a sign and `hh:mm`. `parseRfc3339` reads it
   back to the same `DateTime`. The fraction of a second is as `formatIso`
   writes it. RFC 3339 has the years 0000 to 9999 only; another year is
   written as `formatIso` writes it. Panics when the local date is outside
   the years -999999 to 999999.

   > formatRfc3339 Offset.utc (fromEpochSeconds 1709622489)
   "2024-03-05T07:08:09Z"
   > map (o => formatRfc3339 o (fromEpochSeconds 1709622489)) (Offset.fromMinutes 120)
   Some "2024-03-05T09:08:09+02:00"
   > map (o => formatRfc3339 o (fromEpochSeconds 0)) (Offset.fromMinutes (0 - 330))
   Some "1969-12-31T18:30:00-05:30" -}
export
formatRfc3339 : Offset -> DateTime -> String
formatRfc3339 off dt =
  let local = atOffset off dt
  "\{Date.formatIso local.date}T\{TimeOfDay.formatIso local.timeOfDay}\{display off}"

{- | The calendar fields a clock at an offset from UTC shows at a date and
   time.

   Panics when the local date is outside the years -999999 to 999999.

   > map (o => toComponentsAt o (fromEpochSeconds 0)) (Offset.fromMinutes 60)
   Some (Components { year = 1970, month = 1, day = 1, hour = 1, minute = 0, second = 0, millisecond = 0 }) -}
export
toComponentsAt : Offset -> DateTime -> Components
toComponentsAt off dt = toComponents (atOffset off dt)

-- The first and last instants a `DateTime` can hold.
firstInstant : Option DateTime
firstInstant = fromComponents Components {
  year = 0 - 999999,
  month = 1,
  day = 1,
  hour = 0,
  minute = 0,
  second = 0,
  millisecond = 0,
}

lastInstant : Option DateTime
lastInstant = fromComponents Components {
  year = 999999,
  month = 12,
  day = 31,
  hour = 23,
  minute = 59,
  second = 59,
  millisecond = 999,
}

{- | The date and time at which a clock at an offset from UTC shows these
   calendar fields, or `None`.

   The fields are checked as `fromComponents` checks them. The result is
   also `None` when the instant in UTC is outside the years -999999 to
   999999. `toComponentsAt` is the inverse.

   > map formatIso (flatMap (o => fromComponentsAt o (Components { year = 2024, month = 3, day = 5, hour = 9, minute = 8, second = 9, millisecond = 0 })) (Offset.fromMinutes 120))
   Some "2024-03-05T07:08:09Z" -}
export
fromComponentsAt : Offset -> Components -> Option DateTime
fromComponentsAt off c = do
  local <- fromComponents c
  first <- firstInstant
  last <- lastInstant
  let ms = toEpochMillis local - Offset.toMinutes off * 60000
  if ms < toEpochMillis first || ms > toEpochMillis last then
    None
  else
    Some (fromEpochMillis ms)

dayAbbreviation : Weekday -> String
dayAbbreviation Monday = "Mon"
dayAbbreviation Tuesday = "Tue"
dayAbbreviation Wednesday = "Wed"
dayAbbreviation Thursday = "Thu"
dayAbbreviation Friday = "Fri"
dayAbbreviation Saturday = "Sat"
dayAbbreviation Sunday = "Sun"

monthAbbreviations : List String
monthAbbreviations = [
  "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov",
  "Dec"
]

-- The number, from 1, of a month written as its three-letter English name.
monthNumber : String -> Option Int
monthNumber name = map (+ 1) (elemIndex name monthAbbreviations)

{- | The date and time in the form HTTP headers use,
   `Sun, 06 Nov 1994 08:49:37 GMT`.

   This is the IMF-fixdate of RFC 9110, the form of the Date, Last-Modified
   and Expires headers. The millisecond is dropped. The
   form has the years 0000 to 9999 only; another year is written with more
   digits or a sign.

   > formatHttp (fromEpochSeconds 784111777)
   "Sun, 06 Nov 1994 08:49:37 GMT"
   > formatHttp (fromEpochSeconds 0)
   "Thu, 01 Jan 1970 00:00:00 GMT" -}
export
formatHttp : DateTime -> String
formatHttp dt =
  let monthName = optionOr "" (get (month dt - 1) monthAbbreviations)
  let y = year dt
  let yearText =
    if y < 0 then
      "-" ++ padLeft 4 '0' (intToString (0 - y))
    else
      padLeft 4 '0' (intToString y)
  let dayText = padLeft 2 '0' (intToString (day dt))
  let clock = sliceClamped 0 8 (TimeOfDay.formatIso dt.timeOfDay)
  "\{dayAbbreviation (weekday dt)}, \{dayText} \{monthName} \{yearText} \{clock} GMT"

httpImfRe : Regex
httpImfRe =
  compileOrPanic
    "^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), (\\d{2}) ([A-Z][a-z]{2}) (\\d{4}) (\\d{2}):(\\d{2}):(\\d{2}) GMT$"

httpRfc850Re : Regex
httpRfc850Re =
  compileOrPanic
    "^(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday), (\\d{2})-([A-Z][a-z]{2})-(\\d{2}) (\\d{2}):(\\d{2}):(\\d{2}) GMT$"

httpAsctimeRe : Regex
httpAsctimeRe =
  compileOrPanic
    "^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) ([A-Z][a-z]{2}) ([ \\d]\\d) (\\d{2}):(\\d{2}):(\\d{2}) (\\d{4})$"

-- A two-digit year of the obsolete RFC 850 form: 70 to 99 are in the 1900s
-- and 00 to 69 in the 2000s.
twoDigitYear : Int -> Int
twoDigitYear yy = if yy >= 70 then 1900 + yy else 2000 + yy

-- The date and time of the year, month name, day and time-of-day groups of
-- an HTTP date, whichever order the form wrote them in.
httpFields : Option Int ->
  Group ->
  Group ->
  Group ->
  Group ->
  Group ->
  Option DateTime
httpFields y gmo gd gh gmi gs =
  isoFields
    y
    (monthNumber gmo.text)
    (Int.parse (trimLeft gd.text))
    (Int.parse gh.text)
    (Int.parse gmi.text)
    (Int.parse gs.text)
    (Some 0)

parseHttpImf : String -> Option DateTime
parseHttpImf s = do
  m <- reFind httpImfRe s
  match m.groups
    (Some gd) :: (Some gmo) :: (Some gy) :: (Some gh) :: (Some gmi) :: (Some gs) :: [] =>
      httpFields (Int.parse gy.text) gmo gd gh gmi gs
    _ => None

parseHttpRfc850 : String -> Option DateTime
parseHttpRfc850 s = do
  m <- reFind httpRfc850Re s
  match m.groups
    (Some gd) :: (Some gmo) :: (Some gy) :: (Some gh) :: (Some gmi) :: (Some gs) :: [] =>
      httpFields (map twoDigitYear (Int.parse gy.text)) gmo gd gh gmi gs
    _ => None

parseHttpAsctime : String -> Option DateTime
parseHttpAsctime s = do
  m <- reFind httpAsctimeRe s
  match m.groups
    (Some gmo) :: (Some gd) :: (Some gh) :: (Some gmi) :: (Some gs) :: (Some gy) :: [] =>
      httpFields (Int.parse gy.text) gmo gd gh gmi gs
    _ => None

{- | The date and time written in an HTTP header, or `None`.

   The three forms RFC 9110 requires a recipient to accept are read:
   `Sun, 06 Nov 1994 08:49:37 GMT`, the obsolete
   `Sunday, 06-Nov-94 08:49:37 GMT` and the obsolete
   `Sun Nov  6 08:49:37 1994`, whose day of the month is padded with a
   space. All three are UTC.

   Names are read in the case shown. The day name must be one of the seven
   but is not compared with the date. A two-digit year from 70 to 99 is in
   the 1900s, and one from 00 to 69 in the 2000s. A date the calendar does
   not have, a leap second and text around the date are `None`.

   > map formatIso (parseHttp "Sun, 06 Nov 1994 08:49:37 GMT")
   Some "1994-11-06T08:49:37Z"
   > map formatIso (parseHttp "Sunday, 06-Nov-94 08:49:37 GMT")
   Some "1994-11-06T08:49:37Z"
   > map formatIso (parseHttp "Sun Nov  6 08:49:37 1994")
   Some "1994-11-06T08:49:37Z"
   > parseHttp "Sun, 06 Nov 1994 08:49:37 UTC"
   None -}
export
parseHttp : String -> Option DateTime
parseHttp s =
  orElse (parseHttpImf s) (orElse (parseHttpRfc850 s) (parseHttpAsctime s))

-- | `display` renders a date and time in ISO 8601 form, like `formatIso`.
export impl Display DateTime where
  display dt = formatIso dt

{- | The current UTC date and time, to the second: `millisecond` is 0.

   ```medaka
   import time.date_time.{formatIso, now}

   main = println "started at \{formatIso (now ())}"
   ``` -}
export
now : Unit -> <Clock> DateTime
now u = fromEpochSeconds (floatToInt (wallTimeSec u))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("int") ((mem "floorDiv" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "get" false))))
(DUse false (UseGroup ("string") ((mem "padLeft" false) (mem "sliceClamped" false) (mem "trimLeft" false))))
(DUse false (UseGroup ("regex") ((mem "Group" false) (mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind"))))
(DUse false (UseGroup ("time" "date") ((mem "Date" false) (mem "Weekday" true))))
(DUse false (UseAlias ("time" "date") "Date"))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "days" false) (mem "millis" false) (mem "minutes" false) (mem "toMillis" false))))
(DUse false (UseGroup ("time" "offset") ((mem "Offset" false))))
(DUse false (UseAlias ("time" "offset") "Offset"))
(DUse false (UseGroup ("time" "time_of_day") ((mem "TimeOfDay" false))))
(DUse false (UseAlias ("time" "time_of_day") "TimeOfDay"))
(DData Public "Components" () ((variant "Components" (ConNamed (field "year" (TyCon "Int")) (field "month" (TyCon "Int")) (field "day" (TyCon "Int")) (field "hour" (TyCon "Int")) (field "minute" (TyCon "Int")) (field "second" (TyCon "Int")) (field "millisecond" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Components")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Components" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) (PRec "Components" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2")) (rf "hour" (PVar "$der$b3")) (rf "minute" (PVar "$der$b4")) (rf "second" (PVar "$der$b5")) (rf "millisecond" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "Components")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Components" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Components {")) (ELit (LString " year = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", month = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", day = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", hour = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", minute = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", second = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", millisecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DData Abstract "DateTime" () ((variant "DateTime" (ConNamed (field "date" (TyCon "Date")) (field "timeOfDay" (TyCon "TimeOfDay"))))) ())
(DImpl true "Eq" ((TyCon "DateTime")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DateTime" ((rf "date" (PVar "$der$a0")) (rf "timeOfDay" (PVar "$der$a1"))) false) (PRec "DateTime" ((rf "date" (PVar "$der$b0")) (rf "timeOfDay" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "DateTime")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DateTime" ((rf "date" (PVar "$der$a0")) (rf "timeOfDay" (PVar "$der$a1"))) false) (PRec "DateTime" ((rf "date" (PVar "$der$b0")) (rf "timeOfDay" (PVar "$der$b1"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "DateTime")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DateTime" ((rf "date" (PVar "$der$a0")) (rf "timeOfDay" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DateTime {")) (ELit (LString " date = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", timeOfDay = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "combine" (TyFun (TyCon "Date") (TyFun (TyCon "TimeOfDay") (TyCon "DateTime"))))
(DFunDef false "combine" ((PVar "d") (PVar "t")) (ERecordCreate "DateTime" ((fa "date" (EVar "d")) (fa "timeOfDay" (EVar "t")))))
(DTypeSig true "date" (TyFun (TyCon "DateTime") (TyCon "Date")))
(DFunDef false "date" ((PVar "dt")) (EFieldAccess (EVar "dt") "date"))
(DTypeSig true "timeOfDay" (TyFun (TyCon "DateTime") (TyCon "TimeOfDay")))
(DFunDef false "timeOfDay" ((PVar "dt")) (EFieldAccess (EVar "dt") "timeOfDay"))
(DTypeSig true "fromComponents" (TyFun (TyCon "Components") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "fromComponents" ((PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "Date.fromYmd") (EFieldAccess (EVar "c") "year")) (EFieldAccess (EVar "c") "month")) (EFieldAccess (EVar "c") "day"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "TimeOfDay.fromHmsMilli") (EFieldAccess (EVar "c") "hour")) (EFieldAccess (EVar "c") "minute")) (EFieldAccess (EVar "c") "second")) (EFieldAccess (EVar "c") "millisecond"))) (ELam ((PVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "combine") (EVar "d")) (EVar "t"))))))))
(DTypeSig true "toComponents" (TyFun (TyCon "DateTime") (TyCon "Components")))
(DFunDef false "toComponents" ((PVar "dt")) (ERecordCreate "Components" ((fa "year" (EApp (EVar "year") (EVar "dt"))) (fa "month" (EApp (EVar "month") (EVar "dt"))) (fa "day" (EApp (EVar "day") (EVar "dt"))) (fa "hour" (EApp (EVar "hour") (EVar "dt"))) (fa "minute" (EApp (EVar "minute") (EVar "dt"))) (fa "second" (EApp (EVar "second") (EVar "dt"))) (fa "millisecond" (EApp (EVar "millisecond") (EVar "dt"))))))
(DTypeSig true "year" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "year" ((PVar "dt")) (EApp (EVar "Date.year") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "month" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "month" ((PVar "dt")) (EApp (EVar "Date.month") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "day" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "day" ((PVar "dt")) (EApp (EVar "Date.day") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "hour" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "hour" ((PVar "dt")) (EApp (EVar "TimeOfDay.hour") (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "minute" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "minute" ((PVar "dt")) (EApp (EVar "TimeOfDay.minute") (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "second" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "second" ((PVar "dt")) (EApp (EVar "TimeOfDay.second") (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "millisecond" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "millisecond" ((PVar "dt")) (EApp (EVar "TimeOfDay.millisecond") (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig false "timeAfterMidnight" (TyFun (TyCon "Int") (TyCon "TimeOfDay")))
(DFunDef false "timeAfterMidnight" ((PVar "ms")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "time.date_time: a time of day outside one day"))) (EApp (EApp (EApp (EApp (EVar "TimeOfDay.fromHmsMilli") (EBinOp "/" (EVar "ms") (ELit (LInt 3600000)))) (EBinOp "%" (EBinOp "/" (EVar "ms") (ELit (LInt 60000))) (ELit (LInt 60)))) (EBinOp "%" (EBinOp "/" (EVar "ms") (ELit (LInt 1000))) (ELit (LInt 60)))) (EBinOp "%" (EVar "ms") (ELit (LInt 1000))))))
(DTypeSig true "fromEpochSeconds" (TyFun (TyCon "Int") (TyCon "DateTime")))
(DFunDef false "fromEpochSeconds" ((PVar "secs")) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EVar "floorDiv") (EVar "secs")) (ELit (LInt 86400)))) (DoExpr (EApp (EApp (EVar "combine") (EApp (EVar "Date.fromEpochDays") (EVar "ds"))) (EApp (EVar "timeAfterMidnight") (EBinOp "*" (EBinOp "-" (EVar "secs") (EBinOp "*" (EVar "ds") (ELit (LInt 86400)))) (ELit (LInt 1000))))))))
(DTypeSig true "toEpochSeconds" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "toEpochSeconds" ((PVar "dt")) (EApp (EApp (EVar "floorDiv") (EApp (EVar "toEpochMillis") (EVar "dt"))) (ELit (LInt 1000))))
(DTypeSig false "toEpochMillis" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "toEpochMillis" ((PVar "dt")) (EBinOp "+" (EBinOp "*" (EApp (EVar "Date.toEpochDays") (EFieldAccess (EVar "dt") "date")) (ELit (LInt 86400000))) (EApp (EVar "toMillis") (EApp (EVar "TimeOfDay.sinceMidnight") (EFieldAccess (EVar "dt") "timeOfDay")))))
(DTypeSig false "fromEpochMillis" (TyFun (TyCon "Int") (TyCon "DateTime")))
(DFunDef false "fromEpochMillis" ((PVar "ms")) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EVar "floorDiv") (EVar "ms")) (ELit (LInt 86400000)))) (DoExpr (EApp (EApp (EVar "combine") (EApp (EVar "Date.fromEpochDays") (EVar "ds"))) (EApp (EVar "timeAfterMidnight") (EBinOp "-" (EVar "ms") (EBinOp "*" (EVar "ds") (ELit (LInt 86400000)))))))))
(DTypeSig true "shift" (TyFun (TyCon "Duration") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "shift" ((PVar "d") (PVar "dt")) (EApp (EVar "fromEpochMillis") (EBinOp "+" (EApp (EVar "toEpochMillis") (EVar "dt")) (EApp (EVar "toMillis") (EVar "d")))))
(DTypeSig true "durationBetween" (TyFun (TyCon "DateTime") (TyFun (TyCon "DateTime") (TyCon "Duration"))))
(DFunDef false "durationBetween" ((PVar "start") (PVar "end")) (EApp (EVar "millis") (EBinOp "-" (EApp (EVar "toEpochMillis") (EVar "end")) (EApp (EVar "toEpochMillis") (EVar "start")))))
(DTypeSig true "addMonths" (TyFun (TyCon "Int") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "addMonths" ((PVar "n") (PVar "dt")) (EApp (EApp (EVar "combine") (EApp (EApp (EVar "Date.addMonths") (EVar "n")) (EFieldAccess (EVar "dt") "date"))) (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "addYears" (TyFun (TyCon "Int") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "addYears" ((PVar "n") (PVar "dt")) (EApp (EApp (EVar "combine") (EApp (EApp (EVar "Date.addYears") (EVar "n")) (EFieldAccess (EVar "dt") "date"))) (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "weekday" (TyFun (TyCon "DateTime") (TyCon "Weekday")))
(DFunDef false "weekday" ((PVar "dt")) (EApp (EVar "Date.weekday") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "dayOfYear" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "dayOfYear" ((PVar "dt")) (EApp (EVar "Date.dayOfYear") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "formatIso" (TyFun (TyCon "DateTime") (TyCon "String")))
(DFunDef false "formatIso" ((PVar "dt")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "Date.formatIso") (EFieldAccess (EVar "dt") "date")))) (ELit (LString "T"))) (EApp (EVar "$core.display") (EApp (EVar "TimeOfDay.formatIso") (EFieldAccess (EVar "dt") "timeOfDay")))) (ELit (LString "Z"))))
(DTypeSig false "isoFields" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "DateTime"))))))))))
(DFunDef false "isoFields" ((PCon "Some" (PVar "y")) (PCon "Some" (PVar "mo")) (PCon "Some" (PVar "d")) (PCon "Some" (PVar "h")) (PCon "Some" (PVar "mi")) (PCon "Some" (PVar "sec")) (PCon "Some" (PVar "ms"))) (EApp (EVar "fromComponents") (ERecordCreate "Components" ((fa "year" (EVar "y")) (fa "month" (EVar "mo")) (fa "day" (EVar "d")) (fa "hour" (EVar "h")) (fa "minute" (EVar "mi")) (fa "second" (EVar "sec")) (fa "millisecond" (EVar "ms"))))))
(DFunDef false "isoFields" (PWild PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "isoRe" (TyCon "Regex"))
(DFunDef false "isoRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^([+-]?\\d{4,6})-(\\d{2})-(\\d{2})T(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?Z$"))))
(DTypeSig true "parseIso" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseIso" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "isoRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gms") (PList)))))))) () (EBlock (DoLet false false (PVar "y") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (DoLet false false (PVar "mo") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmo") "text"))) (DoLet false false (PVar "d") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (DoLet false false (PVar "h") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (DoLet false false (PVar "mi") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (DoLet false false (PVar "sec") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (DoLet false false (PVar "ms") (EMatch (EVar "gms") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EVar "y")) (EVar "mo")) (EVar "d")) (EVar "h")) (EVar "mi")) (EVar "sec")) (EVar "ms"))) (ELam ((PVar "dt")) (EIf (EBinOp "==" (EApp (EVar "formatIso") (EVar "dt")) (EVar "s")) (EApp (EVar "Some") (EVar "dt")) (EVar "None"))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "rfc3339Re" (TyCon "Regex"))
(DFunDef false "rfc3339Re" () (EApp (EVar "compileOrPanic") (ELit (LString "^(\\d{4})-(\\d{2})-(\\d{2})[Tt ](\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d+))?(?:[Zz]|([+-])(\\d{2}):(\\d{2}))$"))))
(DTypeSig false "rfc3339Offset" (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "rfc3339Offset" ((PCon "Some" (PVar "gsign")) (PCon "Some" (PVar "goh")) (PCon "Some" (PVar "gom"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "goh") "text"))) (ELam ((PVar "oh")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gom") "text"))) (ELam ((PVar "om")) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "oh") (ELit (LInt 23))) (EBinOp "<=" (EVar "om") (ELit (LInt 59)))) (EApp (EVar "Some") (EIf (EBinOp "==" (EFieldAccess (EVar "gsign") "text") (ELit (LString "-"))) (EBinOp "-" (ELit (LInt 0)) (EBinOp "+" (EBinOp "*" (EVar "oh") (ELit (LInt 60))) (EVar "om"))) (EBinOp "+" (EBinOp "*" (EVar "oh") (ELit (LInt 60))) (EVar "om")))) (EVar "None")))))))
(DFunDef false "rfc3339Offset" (PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 0))))
(DTypeSig true "parseRfc3339" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseRfc3339" ((PVar "s")) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "parseRfc3339WithOffset") (EVar "s"))))
(DTypeSig true "parseRfc3339WithOffset" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "DateTime") (TyCon "Offset")))))
(DFunDef false "parseRfc3339WithOffset" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "rfc3339Re")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gfrac") (PCons (PVar "gsign") (PCons (PVar "goh") (PCons (PVar "gom") (PList))))))))))) () (EBlock (DoLet false false (PVar "ms") (EMatch (EVar "gfrac") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (ELit (LInt 3))) (EBinOp "++" (EFieldAccess (EVar "g") "text") (ELit (LString "000")))))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmo") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (EVar "ms"))) (ELam ((PVar "dt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rfc3339Offset") (EVar "gsign")) (EVar "goh")) (EVar "gom"))) (ELam ((PVar "east")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Offset.fromMinutes") (EVar "east"))) (ELam ((PVar "off")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "shift") (EApp (EVar "minutes") (EBinOp "-" (ELit (LInt 0)) (EVar "east")))) (EVar "dt")) (EVar "off")))))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "atOffset" (TyFun (TyCon "Offset") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "atOffset" ((PVar "off") (PVar "dt")) (EApp (EApp (EVar "shift") (EApp (EVar "minutes") (EApp (EVar "Offset.toMinutes") (EVar "off")))) (EVar "dt")))
(DTypeSig true "formatRfc3339" (TyFun (TyCon "Offset") (TyFun (TyCon "DateTime") (TyCon "String"))))
(DFunDef false "formatRfc3339" ((PVar "off") (PVar "dt")) (EBlock (DoLet false false (PVar "local") (EApp (EApp (EVar "atOffset") (EVar "off")) (EVar "dt"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "Date.formatIso") (EFieldAccess (EVar "local") "date")))) (ELit (LString "T"))) (EApp (EVar "$core.display") (EApp (EVar "TimeOfDay.formatIso") (EFieldAccess (EVar "local") "timeOfDay")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "off")))) (ELit (LString ""))))))
(DTypeSig true "toComponentsAt" (TyFun (TyCon "Offset") (TyFun (TyCon "DateTime") (TyCon "Components"))))
(DFunDef false "toComponentsAt" ((PVar "off") (PVar "dt")) (EApp (EVar "toComponents") (EApp (EApp (EVar "atOffset") (EVar "off")) (EVar "dt"))))
(DTypeSig false "firstInstant" (TyApp (TyCon "Option") (TyCon "DateTime")))
(DFunDef false "firstInstant" () (EApp (EVar "fromComponents") (ERecordCreate "Components" ((fa "year" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 999999)))) (fa "month" (ELit (LInt 1))) (fa "day" (ELit (LInt 1))) (fa "hour" (ELit (LInt 0))) (fa "minute" (ELit (LInt 0))) (fa "second" (ELit (LInt 0))) (fa "millisecond" (ELit (LInt 0)))))))
(DTypeSig false "lastInstant" (TyApp (TyCon "Option") (TyCon "DateTime")))
(DFunDef false "lastInstant" () (EApp (EVar "fromComponents") (ERecordCreate "Components" ((fa "year" (ELit (LInt 999999))) (fa "month" (ELit (LInt 12))) (fa "day" (ELit (LInt 31))) (fa "hour" (ELit (LInt 23))) (fa "minute" (ELit (LInt 59))) (fa "second" (ELit (LInt 59))) (fa "millisecond" (ELit (LInt 999)))))))
(DTypeSig true "fromComponentsAt" (TyFun (TyCon "Offset") (TyFun (TyCon "Components") (TyApp (TyCon "Option") (TyCon "DateTime")))))
(DFunDef false "fromComponentsAt" ((PVar "off") (PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fromComponents") (EVar "c"))) (ELam ((PVar "local")) (EApp (EApp (EVar "$core.andThen") (EVar "firstInstant")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EVar "lastInstant")) (ELam ((PVar "last")) (ELet false (PVar "ms") (EBinOp "-" (EApp (EVar "toEpochMillis") (EVar "local")) (EBinOp "*" (EApp (EVar "Offset.toMinutes") (EVar "off")) (ELit (LInt 60000)))) (EIf (EBinOp "||" (EBinOp "<" (EVar "ms") (EApp (EVar "toEpochMillis") (EVar "first"))) (EBinOp ">" (EVar "ms") (EApp (EVar "toEpochMillis") (EVar "last")))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "fromEpochMillis") (EVar "ms"))))))))))))
(DTypeSig false "dayAbbreviation" (TyFun (TyCon "Weekday") (TyCon "String")))
(DFunDef false "dayAbbreviation" ((PCon "Monday")) (ELit (LString "Mon")))
(DFunDef false "dayAbbreviation" ((PCon "Tuesday")) (ELit (LString "Tue")))
(DFunDef false "dayAbbreviation" ((PCon "Wednesday")) (ELit (LString "Wed")))
(DFunDef false "dayAbbreviation" ((PCon "Thursday")) (ELit (LString "Thu")))
(DFunDef false "dayAbbreviation" ((PCon "Friday")) (ELit (LString "Fri")))
(DFunDef false "dayAbbreviation" ((PCon "Saturday")) (ELit (LString "Sat")))
(DFunDef false "dayAbbreviation" ((PCon "Sunday")) (ELit (LString "Sun")))
(DTypeSig false "monthAbbreviations" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "monthAbbreviations" () (EListLit (ELit (LString "Jan")) (ELit (LString "Feb")) (ELit (LString "Mar")) (ELit (LString "Apr")) (ELit (LString "May")) (ELit (LString "Jun")) (ELit (LString "Jul")) (ELit (LString "Aug")) (ELit (LString "Sep")) (ELit (LString "Oct")) (ELit (LString "Nov")) (ELit (LString "Dec"))))
(DTypeSig false "monthNumber" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "monthNumber" ((PVar "name")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EApp (EVar "elemIndex") (EVar "name")) (EVar "monthAbbreviations"))))
(DTypeSig true "formatHttp" (TyFun (TyCon "DateTime") (TyCon "String")))
(DFunDef false "formatHttp" ((PVar "dt")) (EBlock (DoLet false false (PVar "monthName") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "get") (EBinOp "-" (EApp (EVar "month") (EVar "dt")) (ELit (LInt 1)))) (EVar "monthAbbreviations")))) (DoLet false false (PVar "y") (EApp (EVar "year") (EVar "dt"))) (DoLet false false (PVar "yearText") (EIf (EBinOp "<" (EVar "y") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "-" (ELit (LInt 0)) (EVar "y"))))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EVar "y"))))) (DoLet false false (PVar "dayText") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EApp (EVar "day") (EVar "dt"))))) (DoLet false false (PVar "clock") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (ELit (LInt 8))) (EApp (EVar "TimeOfDay.formatIso") (EFieldAccess (EVar "dt") "timeOfDay")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "dayAbbreviation") (EApp (EVar "weekday") (EVar "dt"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "dayText"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "monthName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "yearText"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "clock"))) (ELit (LString " GMT"))))))
(DTypeSig false "httpImfRe" (TyCon "Regex"))
(DFunDef false "httpImfRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), (\\d{2}) ([A-Z][a-z]{2}) (\\d{4}) (\\d{2}):(\\d{2}):(\\d{2}) GMT$"))))
(DTypeSig false "httpRfc850Re" (TyCon "Regex"))
(DFunDef false "httpRfc850Re" () (EApp (EVar "compileOrPanic") (ELit (LString "^(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday), (\\d{2})-([A-Z][a-z]{2})-(\\d{2}) (\\d{2}):(\\d{2}):(\\d{2}) GMT$"))))
(DTypeSig false "httpAsctimeRe" (TyCon "Regex"))
(DFunDef false "httpAsctimeRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) ([A-Z][a-z]{2}) ([ \\d]\\d) (\\d{2}):(\\d{2}):(\\d{2}) (\\d{4})$"))))
(DTypeSig false "twoDigitYear" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "twoDigitYear" ((PVar "yy")) (EIf (EBinOp ">=" (EVar "yy") (ELit (LInt 70))) (EBinOp "+" (ELit (LInt 1900)) (EVar "yy")) (EBinOp "+" (ELit (LInt 2000)) (EVar "yy"))))
(DTypeSig false "httpFields" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Group") (TyFun (TyCon "Group") (TyFun (TyCon "Group") (TyFun (TyCon "Group") (TyFun (TyCon "Group") (TyApp (TyCon "Option") (TyCon "DateTime")))))))))
(DFunDef false "httpFields" ((PVar "y") (PVar "gmo") (PVar "gd") (PVar "gh") (PVar "gmi") (PVar "gs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EVar "y")) (EApp (EVar "monthNumber") (EFieldAccess (EVar "gmo") "text"))) (EApp (EVar "Int.parse") (EApp (EVar "trimLeft") (EFieldAccess (EVar "gd") "text")))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (EApp (EVar "Some") (ELit (LInt 0)))))
(DTypeSig false "parseHttpImf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseHttpImf" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "httpImfRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PList))))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "httpFields") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (EVar "gmo")) (EVar "gd")) (EVar "gh")) (EVar "gmi")) (EVar "gs"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "parseHttpRfc850" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseHttpRfc850" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "httpRfc850Re")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PList))))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "httpFields") (EApp (EApp (EVar "map") (EVar "twoDigitYear")) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text")))) (EVar "gmo")) (EVar "gd")) (EVar "gh")) (EVar "gmi")) (EVar "gs"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "parseHttpAsctime" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseHttpAsctime" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "httpAsctimeRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PCon "Some" (PVar "gy")) (PList))))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "httpFields") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (EVar "gmo")) (EVar "gd")) (EVar "gh")) (EVar "gmi")) (EVar "gs"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "parseHttp" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseHttp" ((PVar "s")) (EApp (EApp (EVar "orElse") (EApp (EVar "parseHttpImf") (EVar "s"))) (EApp (EApp (EVar "orElse") (EApp (EVar "parseHttpRfc850") (EVar "s"))) (EApp (EVar "parseHttpAsctime") (EVar "s")))))
(DImpl true "Display" ((TyCon "DateTime")) () ((im "display" ((PVar "dt")) (EApp (EVar "formatIso") (EVar "dt")))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "DateTime"))))
(DFunDef false "now" ((PVar "u")) (EApp (EVar "fromEpochSeconds") (EApp (EVar "floatToInt") (EApp (EVar "wallTimeSec") (EVar "u")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("int") ((mem "floorDiv" false))))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("list") ((mem "elemIndex" false) (mem "get" false))))
(DUse false (UseGroup ("string") ((mem "padLeft" false) (mem "sliceClamped" false) (mem "trimLeft" false))))
(DUse false (UseGroup ("regex") ((mem "Group" false) (mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind"))))
(DUse false (UseGroup ("time" "date") ((mem "Date" false) (mem "Weekday" true))))
(DUse false (UseAlias ("time" "date") "Date"))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "days" false) (mem "millis" false) (mem "minutes" false) (mem "toMillis" false))))
(DUse false (UseGroup ("time" "offset") ((mem "Offset" false))))
(DUse false (UseAlias ("time" "offset") "Offset"))
(DUse false (UseGroup ("time" "time_of_day") ((mem "TimeOfDay" false))))
(DUse false (UseAlias ("time" "time_of_day") "TimeOfDay"))
(DData Public "Components" () ((variant "Components" (ConNamed (field "year" (TyCon "Int")) (field "month" (TyCon "Int")) (field "day" (TyCon "Int")) (field "hour" (TyCon "Int")) (field "minute" (TyCon "Int")) (field "second" (TyCon "Int")) (field "millisecond" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Components")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Components" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) (PRec "Components" ((rf "year" (PVar "$der$b0")) (rf "month" (PVar "$der$b1")) (rf "day" (PVar "$der$b2")) (rf "hour" (PVar "$der$b3")) (rf "minute" (PVar "$der$b4")) (rf "second" (PVar "$der$b5")) (rf "millisecond" (PVar "$der$b6"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))))))))
(DImpl true "Debug" ((TyCon "Components")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Components" ((rf "year" (PVar "$der$a0")) (rf "month" (PVar "$der$a1")) (rf "day" (PVar "$der$a2")) (rf "hour" (PVar "$der$a3")) (rf "minute" (PVar "$der$a4")) (rf "second" (PVar "$der$a5")) (rf "millisecond" (PVar "$der$a6"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Components {")) (ELit (LString " year = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", month = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", day = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", hour = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", minute = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", second = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", millisecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString " }"))))))))
(DData Abstract "DateTime" () ((variant "DateTime" (ConNamed (field "date" (TyCon "Date")) (field "timeOfDay" (TyCon "TimeOfDay"))))) ())
(DImpl true "Eq" ((TyCon "DateTime")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DateTime" ((rf "date" (PVar "$der$a0")) (rf "timeOfDay" (PVar "$der$a1"))) false) (PRec "DateTime" ((rf "date" (PVar "$der$b0")) (rf "timeOfDay" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "DateTime")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "DateTime" ((rf "date" (PVar "$der$a0")) (rf "timeOfDay" (PVar "$der$a1"))) false) (PRec "DateTime" ((rf "date" (PVar "$der$b0")) (rf "timeOfDay" (PVar "$der$b1"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "DateTime")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "DateTime" ((rf "date" (PVar "$der$a0")) (rf "timeOfDay" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "DateTime {")) (ELit (LString " date = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", timeOfDay = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "combine" (TyFun (TyCon "Date") (TyFun (TyCon "TimeOfDay") (TyCon "DateTime"))))
(DFunDef false "combine" ((PVar "d") (PVar "t")) (ERecordCreate "DateTime" ((fa "date" (EVar "d")) (fa "timeOfDay" (EVar "t")))))
(DTypeSig true "date" (TyFun (TyCon "DateTime") (TyCon "Date")))
(DFunDef false "date" ((PVar "dt")) (EFieldAccess (EVar "dt") "date"))
(DTypeSig true "timeOfDay" (TyFun (TyCon "DateTime") (TyCon "TimeOfDay")))
(DFunDef false "timeOfDay" ((PVar "dt")) (EFieldAccess (EVar "dt") "timeOfDay"))
(DTypeSig true "fromComponents" (TyFun (TyCon "Components") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "fromComponents" ((PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "Date.fromYmd") (EFieldAccess (EVar "c") "year")) (EFieldAccess (EVar "c") "month")) (EFieldAccess (EVar "c") "day"))) (ELam ((PVar "d")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "TimeOfDay.fromHmsMilli") (EFieldAccess (EVar "c") "hour")) (EFieldAccess (EVar "c") "minute")) (EFieldAccess (EVar "c") "second")) (EFieldAccess (EVar "c") "millisecond"))) (ELam ((PVar "t")) (EApp (EVar "Some") (EApp (EApp (EVar "combine") (EVar "d")) (EVar "t"))))))))
(DTypeSig true "toComponents" (TyFun (TyCon "DateTime") (TyCon "Components")))
(DFunDef false "toComponents" ((PVar "dt")) (ERecordCreate "Components" ((fa "year" (EApp (EVar "year") (EVar "dt"))) (fa "month" (EApp (EVar "month") (EVar "dt"))) (fa "day" (EApp (EVar "day") (EVar "dt"))) (fa "hour" (EApp (EVar "hour") (EVar "dt"))) (fa "minute" (EApp (EVar "minute") (EVar "dt"))) (fa "second" (EApp (EVar "second") (EVar "dt"))) (fa "millisecond" (EApp (EVar "millisecond") (EVar "dt"))))))
(DTypeSig true "year" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "year" ((PVar "dt")) (EApp (EVar "Date.year") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "month" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "month" ((PVar "dt")) (EApp (EVar "Date.month") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "day" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "day" ((PVar "dt")) (EApp (EVar "Date.day") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "hour" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "hour" ((PVar "dt")) (EApp (EVar "TimeOfDay.hour") (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "minute" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "minute" ((PVar "dt")) (EApp (EVar "TimeOfDay.minute") (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "second" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "second" ((PVar "dt")) (EApp (EVar "TimeOfDay.second") (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "millisecond" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "millisecond" ((PVar "dt")) (EApp (EVar "TimeOfDay.millisecond") (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig false "timeAfterMidnight" (TyFun (TyCon "Int") (TyCon "TimeOfDay")))
(DFunDef false "timeAfterMidnight" ((PVar "ms")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "time.date_time: a time of day outside one day"))) (EApp (EApp (EApp (EApp (EVar "TimeOfDay.fromHmsMilli") (EBinOp "/" (EVar "ms") (ELit (LInt 3600000)))) (EBinOp "%" (EBinOp "/" (EVar "ms") (ELit (LInt 60000))) (ELit (LInt 60)))) (EBinOp "%" (EBinOp "/" (EVar "ms") (ELit (LInt 1000))) (ELit (LInt 60)))) (EBinOp "%" (EVar "ms") (ELit (LInt 1000))))))
(DTypeSig true "fromEpochSeconds" (TyFun (TyCon "Int") (TyCon "DateTime")))
(DFunDef false "fromEpochSeconds" ((PVar "secs")) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EVar "floorDiv") (EVar "secs")) (ELit (LInt 86400)))) (DoExpr (EApp (EApp (EVar "combine") (EApp (EVar "Date.fromEpochDays") (EVar "ds"))) (EApp (EVar "timeAfterMidnight") (EBinOp "*" (EBinOp "-" (EVar "secs") (EBinOp "*" (EVar "ds") (ELit (LInt 86400)))) (ELit (LInt 1000))))))))
(DTypeSig true "toEpochSeconds" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "toEpochSeconds" ((PVar "dt")) (EApp (EApp (EVar "floorDiv") (EApp (EVar "toEpochMillis") (EVar "dt"))) (ELit (LInt 1000))))
(DTypeSig false "toEpochMillis" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "toEpochMillis" ((PVar "dt")) (EBinOp "+" (EBinOp "*" (EApp (EVar "Date.toEpochDays") (EFieldAccess (EVar "dt") "date")) (ELit (LInt 86400000))) (EApp (EVar "toMillis") (EApp (EVar "TimeOfDay.sinceMidnight") (EFieldAccess (EVar "dt") "timeOfDay")))))
(DTypeSig false "fromEpochMillis" (TyFun (TyCon "Int") (TyCon "DateTime")))
(DFunDef false "fromEpochMillis" ((PVar "ms")) (EBlock (DoLet false false (PVar "ds") (EApp (EApp (EVar "floorDiv") (EVar "ms")) (ELit (LInt 86400000)))) (DoExpr (EApp (EApp (EVar "combine") (EApp (EVar "Date.fromEpochDays") (EVar "ds"))) (EApp (EVar "timeAfterMidnight") (EBinOp "-" (EVar "ms") (EBinOp "*" (EVar "ds") (ELit (LInt 86400000)))))))))
(DTypeSig true "shift" (TyFun (TyCon "Duration") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "shift" ((PVar "d") (PVar "dt")) (EApp (EVar "fromEpochMillis") (EBinOp "+" (EApp (EVar "toEpochMillis") (EVar "dt")) (EApp (EVar "toMillis") (EVar "d")))))
(DTypeSig true "durationBetween" (TyFun (TyCon "DateTime") (TyFun (TyCon "DateTime") (TyCon "Duration"))))
(DFunDef false "durationBetween" ((PVar "start") (PVar "end")) (EApp (EVar "millis") (EBinOp "-" (EApp (EVar "toEpochMillis") (EVar "end")) (EApp (EVar "toEpochMillis") (EVar "start")))))
(DTypeSig true "addMonths" (TyFun (TyCon "Int") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "addMonths" ((PVar "n") (PVar "dt")) (EApp (EApp (EVar "combine") (EApp (EApp (EVar "Date.addMonths") (EVar "n")) (EFieldAccess (EVar "dt") "date"))) (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "addYears" (TyFun (TyCon "Int") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "addYears" ((PVar "n") (PVar "dt")) (EApp (EApp (EVar "combine") (EApp (EApp (EVar "Date.addYears") (EVar "n")) (EFieldAccess (EVar "dt") "date"))) (EFieldAccess (EVar "dt") "timeOfDay")))
(DTypeSig true "weekday" (TyFun (TyCon "DateTime") (TyCon "Weekday")))
(DFunDef false "weekday" ((PVar "dt")) (EApp (EVar "Date.weekday") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "dayOfYear" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "dayOfYear" ((PVar "dt")) (EApp (EVar "Date.dayOfYear") (EFieldAccess (EVar "dt") "date")))
(DTypeSig true "formatIso" (TyFun (TyCon "DateTime") (TyCon "String")))
(DFunDef false "formatIso" ((PVar "dt")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "Date.formatIso") (EFieldAccess (EVar "dt") "date")))) (ELit (LString "T"))) (EApp (EVar "$core.display") (EApp (EVar "TimeOfDay.formatIso") (EFieldAccess (EVar "dt") "timeOfDay")))) (ELit (LString "Z"))))
(DTypeSig false "isoFields" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "DateTime"))))))))))
(DFunDef false "isoFields" ((PCon "Some" (PVar "y")) (PCon "Some" (PVar "mo")) (PCon "Some" (PVar "d")) (PCon "Some" (PVar "h")) (PCon "Some" (PVar "mi")) (PCon "Some" (PVar "sec")) (PCon "Some" (PVar "ms"))) (EApp (EVar "fromComponents") (ERecordCreate "Components" ((fa "year" (EVar "y")) (fa "month" (EVar "mo")) (fa "day" (EVar "d")) (fa "hour" (EVar "h")) (fa "minute" (EVar "mi")) (fa "second" (EVar "sec")) (fa "millisecond" (EVar "ms"))))))
(DFunDef false "isoFields" (PWild PWild PWild PWild PWild PWild PWild) (EVar "None"))
(DTypeSig false "isoRe" (TyCon "Regex"))
(DFunDef false "isoRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^([+-]?\\d{4,6})-(\\d{2})-(\\d{2})T(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?Z$"))))
(DTypeSig true "parseIso" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseIso" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "isoRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gms") (PList)))))))) () (EBlock (DoLet false false (PVar "y") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (DoLet false false (PVar "mo") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmo") "text"))) (DoLet false false (PVar "d") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (DoLet false false (PVar "h") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (DoLet false false (PVar "mi") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (DoLet false false (PVar "sec") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (DoLet false false (PVar "ms") (EMatch (EVar "gms") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EVar "y")) (EVar "mo")) (EVar "d")) (EVar "h")) (EVar "mi")) (EVar "sec")) (EVar "ms"))) (ELam ((PVar "dt")) (EIf (EBinOp "==" (EApp (EVar "formatIso") (EVar "dt")) (EVar "s")) (EApp (EVar "Some") (EVar "dt")) (EVar "None"))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "rfc3339Re" (TyCon "Regex"))
(DFunDef false "rfc3339Re" () (EApp (EVar "compileOrPanic") (ELit (LString "^(\\d{4})-(\\d{2})-(\\d{2})[Tt ](\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d+))?(?:[Zz]|([+-])(\\d{2}):(\\d{2}))$"))))
(DTypeSig false "rfc3339Offset" (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyFun (TyApp (TyCon "Option") (TyCon "Group")) (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "rfc3339Offset" ((PCon "Some" (PVar "gsign")) (PCon "Some" (PVar "goh")) (PCon "Some" (PVar "gom"))) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "goh") "text"))) (ELam ((PVar "oh")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gom") "text"))) (ELam ((PVar "om")) (EIf (EBinOp "&&" (EBinOp "<=" (EVar "oh") (ELit (LInt 23))) (EBinOp "<=" (EVar "om") (ELit (LInt 59)))) (EApp (EVar "Some") (EIf (EBinOp "==" (EFieldAccess (EVar "gsign") "text") (ELit (LString "-"))) (EBinOp "-" (ELit (LInt 0)) (EBinOp "+" (EBinOp "*" (EVar "oh") (ELit (LInt 60))) (EVar "om"))) (EBinOp "+" (EBinOp "*" (EVar "oh") (ELit (LInt 60))) (EVar "om")))) (EVar "None")))))))
(DFunDef false "rfc3339Offset" (PWild PWild PWild) (EApp (EVar "Some") (ELit (LInt 0))))
(DTypeSig true "parseRfc3339" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseRfc3339" ((PVar "s")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "parseRfc3339WithOffset") (EVar "s"))))
(DTypeSig true "parseRfc3339WithOffset" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyTuple (TyCon "DateTime") (TyCon "Offset")))))
(DFunDef false "parseRfc3339WithOffset" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "rfc3339Re")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gfrac") (PCons (PVar "gsign") (PCons (PVar "goh") (PCons (PVar "gom") (PList))))))))))) () (EBlock (DoLet false false (PVar "ms") (EMatch (EVar "gfrac") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (ELit (LInt 3))) (EBinOp "++" (EFieldAccess (EVar "g") "text") (ELit (LString "000")))))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (DoExpr (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmo") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gd") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (EVar "ms"))) (ELam ((PVar "dt")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "rfc3339Offset") (EVar "gsign")) (EVar "goh")) (EVar "gom"))) (ELam ((PVar "east")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Offset.fromMinutes") (EVar "east"))) (ELam ((PVar "off")) (EApp (EVar "Some") (ETuple (EApp (EApp (EVar "shift") (EApp (EVar "minutes") (EBinOp "-" (ELit (LInt 0)) (EVar "east")))) (EVar "dt")) (EVar "off")))))))))))) (arm PWild () (EVar "None"))))))
(DTypeSig false "atOffset" (TyFun (TyCon "Offset") (TyFun (TyCon "DateTime") (TyCon "DateTime"))))
(DFunDef false "atOffset" ((PVar "off") (PVar "dt")) (EApp (EApp (EVar "shift") (EApp (EVar "minutes") (EApp (EVar "Offset.toMinutes") (EVar "off")))) (EVar "dt")))
(DTypeSig true "formatRfc3339" (TyFun (TyCon "Offset") (TyFun (TyCon "DateTime") (TyCon "String"))))
(DFunDef false "formatRfc3339" ((PVar "off") (PVar "dt")) (EBlock (DoLet false false (PVar "local") (EApp (EApp (EVar "atOffset") (EVar "off")) (EVar "dt"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "Date.formatIso") (EFieldAccess (EVar "local") "date")))) (ELit (LString "T"))) (EApp (EVar "$core.display") (EApp (EVar "TimeOfDay.formatIso") (EFieldAccess (EVar "local") "timeOfDay")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "off")))) (ELit (LString ""))))))
(DTypeSig true "toComponentsAt" (TyFun (TyCon "Offset") (TyFun (TyCon "DateTime") (TyCon "Components"))))
(DFunDef false "toComponentsAt" ((PVar "off") (PVar "dt")) (EApp (EVar "toComponents") (EApp (EApp (EVar "atOffset") (EVar "off")) (EVar "dt"))))
(DTypeSig false "firstInstant" (TyApp (TyCon "Option") (TyCon "DateTime")))
(DFunDef false "firstInstant" () (EApp (EVar "fromComponents") (ERecordCreate "Components" ((fa "year" (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 999999)))) (fa "month" (ELit (LInt 1))) (fa "day" (ELit (LInt 1))) (fa "hour" (ELit (LInt 0))) (fa "minute" (ELit (LInt 0))) (fa "second" (ELit (LInt 0))) (fa "millisecond" (ELit (LInt 0)))))))
(DTypeSig false "lastInstant" (TyApp (TyCon "Option") (TyCon "DateTime")))
(DFunDef false "lastInstant" () (EApp (EVar "fromComponents") (ERecordCreate "Components" ((fa "year" (ELit (LInt 999999))) (fa "month" (ELit (LInt 12))) (fa "day" (ELit (LInt 31))) (fa "hour" (ELit (LInt 23))) (fa "minute" (ELit (LInt 59))) (fa "second" (ELit (LInt 59))) (fa "millisecond" (ELit (LInt 999)))))))
(DTypeSig true "fromComponentsAt" (TyFun (TyCon "Offset") (TyFun (TyCon "Components") (TyApp (TyCon "Option") (TyCon "DateTime")))))
(DFunDef false "fromComponentsAt" ((PVar "off") (PVar "c")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fromComponents") (EVar "c"))) (ELam ((PVar "local")) (EApp (EApp (EVar "$core.andThen") (EVar "firstInstant")) (ELam ((PVar "first")) (EApp (EApp (EVar "$core.andThen") (EVar "lastInstant")) (ELam ((PVar "last")) (ELet false (PVar "ms") (EBinOp "-" (EApp (EVar "toEpochMillis") (EVar "local")) (EBinOp "*" (EApp (EVar "Offset.toMinutes") (EVar "off")) (ELit (LInt 60000)))) (EIf (EBinOp "||" (EBinOp "<" (EVar "ms") (EApp (EVar "toEpochMillis") (EVar "first"))) (EBinOp ">" (EVar "ms") (EApp (EVar "toEpochMillis") (EVar "last")))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "fromEpochMillis") (EVar "ms"))))))))))))
(DTypeSig false "dayAbbreviation" (TyFun (TyCon "Weekday") (TyCon "String")))
(DFunDef false "dayAbbreviation" ((PCon "Monday")) (ELit (LString "Mon")))
(DFunDef false "dayAbbreviation" ((PCon "Tuesday")) (ELit (LString "Tue")))
(DFunDef false "dayAbbreviation" ((PCon "Wednesday")) (ELit (LString "Wed")))
(DFunDef false "dayAbbreviation" ((PCon "Thursday")) (ELit (LString "Thu")))
(DFunDef false "dayAbbreviation" ((PCon "Friday")) (ELit (LString "Fri")))
(DFunDef false "dayAbbreviation" ((PCon "Saturday")) (ELit (LString "Sat")))
(DFunDef false "dayAbbreviation" ((PCon "Sunday")) (ELit (LString "Sun")))
(DTypeSig false "monthAbbreviations" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "monthAbbreviations" () (EListLit (ELit (LString "Jan")) (ELit (LString "Feb")) (ELit (LString "Mar")) (ELit (LString "Apr")) (ELit (LString "May")) (ELit (LString "Jun")) (ELit (LString "Jul")) (ELit (LString "Aug")) (ELit (LString "Sep")) (ELit (LString "Oct")) (ELit (LString "Nov")) (ELit (LString "Dec"))))
(DTypeSig false "monthNumber" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "monthNumber" ((PVar "name")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EApp (EVar "elemIndex") (EVar "name")) (EVar "monthAbbreviations"))))
(DTypeSig true "formatHttp" (TyFun (TyCon "DateTime") (TyCon "String")))
(DFunDef false "formatHttp" ((PVar "dt")) (EBlock (DoLet false false (PVar "monthName") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "get") (EBinOp "-" (EApp (EVar "month") (EVar "dt")) (ELit (LInt 1)))) (EVar "monthAbbreviations")))) (DoLet false false (PVar "y") (EApp (EVar "year") (EVar "dt"))) (DoLet false false (PVar "yearText") (EIf (EBinOp "<" (EVar "y") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "-" (ELit (LInt 0)) (EVar "y"))))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 4))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EVar "y"))))) (DoLet false false (PVar "dayText") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EApp (EVar "day") (EVar "dt"))))) (DoLet false false (PVar "clock") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (ELit (LInt 8))) (EApp (EVar "TimeOfDay.formatIso") (EFieldAccess (EVar "dt") "timeOfDay")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "dayAbbreviation") (EApp (EVar "weekday") (EVar "dt"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EVar "dayText"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "monthName"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "yearText"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "clock"))) (ELit (LString " GMT"))))))
(DTypeSig false "httpImfRe" (TyCon "Regex"))
(DFunDef false "httpImfRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), (\\d{2}) ([A-Z][a-z]{2}) (\\d{4}) (\\d{2}):(\\d{2}):(\\d{2}) GMT$"))))
(DTypeSig false "httpRfc850Re" (TyCon "Regex"))
(DFunDef false "httpRfc850Re" () (EApp (EVar "compileOrPanic") (ELit (LString "^(?:Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday), (\\d{2})-([A-Z][a-z]{2})-(\\d{2}) (\\d{2}):(\\d{2}):(\\d{2}) GMT$"))))
(DTypeSig false "httpAsctimeRe" (TyCon "Regex"))
(DFunDef false "httpAsctimeRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) ([A-Z][a-z]{2}) ([ \\d]\\d) (\\d{2}):(\\d{2}):(\\d{2}) (\\d{4})$"))))
(DTypeSig false "twoDigitYear" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "twoDigitYear" ((PVar "yy")) (EIf (EBinOp ">=" (EVar "yy") (ELit (LInt 70))) (EBinOp "+" (ELit (LInt 1900)) (EVar "yy")) (EBinOp "+" (ELit (LInt 2000)) (EVar "yy"))))
(DTypeSig false "httpFields" (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Group") (TyFun (TyCon "Group") (TyFun (TyCon "Group") (TyFun (TyCon "Group") (TyFun (TyCon "Group") (TyApp (TyCon "Option") (TyCon "DateTime")))))))))
(DFunDef false "httpFields" ((PVar "y") (PVar "gmo") (PVar "gd") (PVar "gh") (PVar "gmi") (PVar "gs")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "isoFields") (EVar "y")) (EApp (EVar "monthNumber") (EFieldAccess (EVar "gmo") "text"))) (EApp (EVar "Int.parse") (EApp (EVar "trimLeft") (EFieldAccess (EVar "gd") "text")))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gmi") "text"))) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (EApp (EVar "Some") (ELit (LInt 0)))))
(DTypeSig false "parseHttpImf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseHttpImf" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "httpImfRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PList))))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "httpFields") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (EVar "gmo")) (EVar "gd")) (EVar "gh")) (EVar "gmi")) (EVar "gs"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "parseHttpRfc850" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseHttpRfc850" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "httpRfc850Re")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gy")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PList))))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "httpFields") (EApp (EApp (EMethodRef "map") (EVar "twoDigitYear")) (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text")))) (EVar "gmo")) (EVar "gd")) (EVar "gh")) (EVar "gmi")) (EVar "gs"))) (arm PWild () (EVar "None"))))))
(DTypeSig false "parseHttpAsctime" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseHttpAsctime" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "httpAsctimeRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gmo")) (PCons (PCon "Some" (PVar "gd")) (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gmi")) (PCons (PCon "Some" (PVar "gs")) (PCons (PCon "Some" (PVar "gy")) (PList))))))) () (EApp (EApp (EApp (EApp (EApp (EApp (EVar "httpFields") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gy") "text"))) (EVar "gmo")) (EVar "gd")) (EVar "gh")) (EVar "gmi")) (EVar "gs"))) (arm PWild () (EVar "None"))))))
(DTypeSig true "parseHttp" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "DateTime"))))
(DFunDef false "parseHttp" ((PVar "s")) (EApp (EApp (EMethodRef "orElse") (EApp (EVar "parseHttpImf") (EVar "s"))) (EApp (EApp (EMethodRef "orElse") (EApp (EVar "parseHttpRfc850") (EVar "s"))) (EApp (EVar "parseHttpAsctime") (EVar "s")))))
(DImpl true "Display" ((TyCon "DateTime")) () ((im "display" ((PVar "dt")) (EApp (EVar "formatIso") (EVar "dt")))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "DateTime"))))
(DFunDef false "now" ((PVar "u")) (EApp (EVar "fromEpochSeconds") (EApp (EVar "floatToInt") (EApp (EVar "wallTimeSec") (EVar "u")))))
