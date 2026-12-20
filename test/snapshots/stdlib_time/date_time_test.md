# META
source_lines=780
stages=DESUGAR,MARK
# SOURCE
-- Tests for the calendar, the checked construction from `Components`, the
-- ISO 8601 and RFC 3339 text, the millisecond field and the date-time
-- arithmetic in `stdlib/time/date_time.mdk`.
--
-- `at` builds a `DateTime` from a `Date` and a `TimeOfDay` with `combine`,
-- so the expected values here do not pass through `fromComponents` or a
-- parser.
--
-- The reference for the epoch-millisecond count is computed here from the
-- public `toEpochSeconds` and the `millisecond` field, not through
-- `durationBetween`, so the order and arithmetic laws do not check the module
-- against itself. A fraction of a second in ISO text is accepted only in the
-- form `formatIso` prints (RFC 3339 `time-secfrac`, fixed at three digits and
-- never all zero), so every other fraction is pinned as `None`.

import time.date_time.{
  Components(..),
  DateTime,
  combine,
  date,
  day,
  dayOfYear,
  durationBetween,
  formatIso,
  fromComponents,
  fromEpochSeconds,
  hour,
  millisecond,
  minute,
  month,
  parseIso,
  parseRfc3339,
  second,
  shift,
  timeOfDay,
  toComponents,
  toEpochSeconds,
  weekday,
  year,
}
import time.date.{Weekday(..)}
import time.duration.{days, millis, toDays, toMillis}
import time.time_of_day.{midnight}
import int.{floorMod}
import string.{length, padLeft, sliceClamped}
import test.{expectAll, expectEqual, expectLessThan}

-- # Helpers

at : Int -> Int -> Int -> Int -> Int -> Int -> Int -> DateTime
at y mo d h mi s ms =
  optionOrPanic
    "at: not a date and time"
    (map2 combine (Date.fromYmd y mo d) (TimeOfDay.fromHmsMilli h mi s ms))

-- A civil-range epoch second, signed so pre-1970 values are generated too.
sane : Int -> Int
sane n = 1000000 + n % 3000000000

-- A generated Int reduced to a millisecond field, 0 to 999.
msOf : Int -> Int
msOf k = floorMod k 1000

withMs : Int -> Int -> DateTime
withMs secs k = shift (millis (msOf k)) (fromEpochSeconds secs)

epochMillis : DateTime -> Int
epochMillis dt = toEpochSeconds dt * 1000 + millisecond dt

-- # The civil calendar

-- Round-trip: epoch → civil → epoch is the identity. The generator is signed
-- (`%` keeps the dividend's sign), so pre-epoch seconds reach `floorDiv`'s
-- negative branch.
prop "epoch round-trips through the civil calendar" (n : Int) =
  let s = n % 3000000000
  toEpochSeconds (fromEpochSeconds s) == s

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

-- LAW: `parseIso` is the exact inverse of `formatIso`: every value
-- `formatIso` can emit parses back to the SAME `DateTime`, and nothing else
-- parses at all.
prop "parseIso inverts formatIso" (n : Int) =
  let dt = fromEpochSeconds (sane n)
  parseIso (formatIso dt) == Some dt

-- The same law over about twelve thousand years on each side of 1970, where
-- the year carries a sign.
prop "parseIso inverts formatIso for a signed year" (n : Int) =
  let dt = fromEpochSeconds (n % 400000000000)
  parseIso (formatIso dt) == Some dt

prop "parseIso rejects a corrupted separator" (n : Int) =
  let iso = formatIso (fromEpochSeconds (sane n))
  parseIso "\{sliceClamped 0 10 iso} \{sliceClamped 11 20 iso}" == None

-- # Order

prop "Ord DateTime agrees with epoch milliseconds" (a : Int) (ka : Int) (b : Int) (kb : Int) =
  let x = withMs (sane a) ka
  let y = withMs (sane b) kb
  compare x y == compare (epochMillis x) (epochMillis y)
    && x == y == (epochMillis x == epochMillis y)

prop "Ord DateTime within one second follows millisecond" (n : Int) (ka : Int) (kb : Int) =
  let x = withMs (sane n) ka
  let y = withMs (sane n) kb
  compare x y == compare (millisecond x) (millisecond y)

-- LAW: derived `Ord DateTime` must agree with `toEpochSeconds` ordering on
-- civil-range values, and must be consistent with `Eq`.
prop "Ord DateTime agrees with toEpochSeconds" (a : Int) (b : Int) =
  let x = fromEpochSeconds (sane a)
  let y = fromEpochSeconds (sane b)
  compare x y == compare (toEpochSeconds x) (toEpochSeconds y)
    && x == y == (toEpochSeconds x == toEpochSeconds y)

-- LAW: `Display DateTime` IS `formatIso`.
prop "Display DateTime is formatIso" (n : Int) =
  let dt = fromEpochSeconds (sane n)
  display dt == formatIso dt

-- # Arithmetic

test "shift crosses a month end" =
  expectEqual
    "2024-02-01T00:00:00.100Z"
    (formatIso (shift (millis 200) (at 2024 1 31 23 59 59 900)))

test "shift lands on a leap day and skips it in a common year" = expectAll [
  expectEqual
    "2024-02-29T12:00:00Z"
    (formatIso (shift (millis 86400000) (at 2024 2 28 12 0 0 0))),
  expectEqual
    "2023-03-01T12:00:00Z"
    (formatIso (shift (millis 86400000) (at 2023 2 28 12 0 0 0))),
]

test "shift crosses a year end" =
  expectEqual
    "2024-01-01T00:00:00Z"
    (formatIso (shift (millis 1) (at 2023 12 31 23 59 59 999)))

test "shift goes backwards across the epoch" =
  expectEqual
    "1969-12-31T23:59:59.999Z"
    (formatIso (shift (millis (0 - 1)) (fromEpochSeconds 0)))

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

prop "durationBetween a (shift d a) == d" (n : Int) (k : Int) (m : Int) =
  let a = withMs (sane n) k
  let d = millis (m % 10000000000000)
  durationBetween a (shift d a) == d

prop "shift yields valid fields: its result round-trips through parseIso" (n : Int) (k : Int) (m : Int) =
  let b = shift (millis (m % 10000000000000)) (withMs (sane n) k)
  parseIso (formatIso b) == Some b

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
  weekday (shift (days 1) dt) == nextDay (weekday dt)

prop "dayOfYear counts the days since January 1st" (n : Int) =
  let dt = fromEpochSeconds (n % 3000000000)
  let dayStart = combine (date dt) midnight
  dayOfYear dt
    == toDays (durationBetween (at (year dt) 1 1 0 0 0 0) dayStart) + 1

-- # parseRfc3339

-- The text a clock `off` minutes east of UTC writes for an instant: the
-- local date and time, then the offset.
offsetText : Int -> String
offsetText off =
  let a = if off < 0 then 0 - off else off
  let sign = if off < 0 then "-" else "+"
  "\{sign}\{padLeft 2 '0' (intToString (a / 60))}:\{padLeft 2 '0' (intToString (a % 60))}"

localText : Int -> DateTime -> String
localText off dt =
  let iso = formatIso (shift (millis (off * 60000)) dt)
  sliceClamped 0 (length iso - 1) iso ++ offsetText off

-- An instant from 0001-01-01T00:00:00Z to 9999-12-31T23:59:59Z, with a
-- millisecond.
anyInstant : Int -> Int -> DateTime
anyInstant n k = withMs (floorMod n 315537897600 - 62135596800) k

-- An instant at least a day inside those bounds, so that any offset below a
-- day leaves the local year within 0001 to 9999.
innerInstant : Int -> Int -> DateTime
innerInstant n k =
  withMs (floorMod n (315537897600 - 172800) - 62135596800 + 86400) k

-- `s` with one character replaced by one of a small alphabet that appears in
-- timestamps.
mutate : Int -> Int -> String -> String
mutate i j s =
  let c = sliceClamped (floorMod j 10) (floorMod j 10 + 1) "0Z:T.- +9z"
  let p = floorMod i (length s)
  sliceClamped 0 p s ++ c ++ sliceClamped (p + 1) (length s) s

-- Where `parseIso` answers, `parseRfc3339` gives the same answer.
agreesWithIso : String -> Bool
agreesWithIso s = match parseIso s
  Some dt => parseRfc3339 s == Some dt
  None => True

test "parseRfc3339 applies a positive offset" =
  expectEqual
    (Some (at 2024 3 5 7 8 9 0))
    (parseRfc3339 "2024-03-05T09:08:09+02:00")

test "parseRfc3339 applies a negative offset" =
  expectEqual
    (Some (at 2024 3 5 12 8 9 0))
    (parseRfc3339 "2024-03-05T09:08:09-03:00")

test "parseRfc3339 applies the minutes of an offset" = expectAll [
  expectEqual
    (Some (at 2024 3 5 6 30 0 0))
    (parseRfc3339 "2024-03-05T12:00:00+05:30"),
  expectEqual
    (Some (at 2024 3 5 15 30 0 0))
    (parseRfc3339 "2024-03-05T12:00:00-03:30"),
  expectEqual
    (Some (at 2024 3 5 0 1 0 0))
    (parseRfc3339 "2024-03-05T00:00:00-00:01"),
  expectEqual
    (Some (at 2024 3 6 11 59 0 0))
    (parseRfc3339 "2024-03-05T12:00:00-23:59"),
  expectEqual
    (Some (at 2024 3 4 12 1 0 0))
    (parseRfc3339 "2024-03-05T12:00:00+23:59"),
]

test "parseRfc3339 moves the date back across a day, a month and a year" = expectAll
  [
    expectEqual
      (Some (at 2024 3 4 23 0 0 0))
      (parseRfc3339 "2024-03-05T01:00:00+02:00"),
    expectEqual
      (Some (at 2024 2 29 23 0 0 0))
      (parseRfc3339 "2024-03-01T01:00:00+02:00"),
    expectEqual
      (Some (at 2023 2 28 23 0 0 0))
      (parseRfc3339 "2023-03-01T01:00:00+02:00"),
    expectEqual
      (Some (at 2023 12 31 23 30 0 0))
      (parseRfc3339 "2024-01-01T00:30:00+01:00"),
  ]

test "parseRfc3339 moves the date forward across a day, a month and a year" = expectAll
  [
    expectEqual
      (Some (at 2024 3 6 1 0 0 0))
      (parseRfc3339 "2024-03-05T23:00:00-02:00"),
    expectEqual
      (Some (at 2024 3 1 1 0 0 0))
      (parseRfc3339 "2024-02-29T23:00:00-02:00"),
    expectEqual
      (Some (at 2023 3 1 1 0 0 0))
      (parseRfc3339 "2023-02-28T23:00:00-02:00"),
    expectEqual
      (Some (at 2024 1 1 0 30 0 0))
      (parseRfc3339 "2023-12-31T23:30:00-01:00"),
  ]

test "parseRfc3339 moves the year past the four-digit range at its ends" = expectAll
  [
    expectEqual
      (Some (at (-1) 12 31 23 0 0 0))
      (parseRfc3339 "0000-01-01T00:00:00+01:00"),
    expectEqual
      (Some (at 10000 1 1 1 0 0 0))
      (parseRfc3339 "9999-12-31T23:00:00-02:00"),
  ]

test "parseRfc3339 reads -00:00 and +00:00 as UTC" = expectAll [
  expectEqual
    (Some (at 2024 3 5 7 8 9 0))
    (parseRfc3339 "2024-03-05T07:08:09-00:00"),
  expectEqual
    (Some (at 2024 3 5 7 8 9 0))
    (parseRfc3339 "2024-03-05T07:08:09+00:00"),
]

test "parseRfc3339 reads T, t and a space as the separator" = expectAll [
  expectEqual
    (Some (at 2024 3 5 7 8 9 0))
    (parseRfc3339 "2024-03-05T07:08:09Z"),
  expectEqual
    (Some (at 2024 3 5 7 8 9 0))
    (parseRfc3339 "2024-03-05t07:08:09Z"),
  expectEqual (Some (at 2024 3 5 7 8 9 0)) (parseRfc3339 "2024-03-05 07:08:09Z"),
]

test "parseRfc3339 reads Z and z as UTC" = expectAll [
  expectEqual
    (Some (at 2024 3 5 7 8 9 0))
    (parseRfc3339 "2024-03-05T07:08:09Z"),
  expectEqual (Some (at 2024 3 5 7 8 9 0)) (parseRfc3339 "2024-03-05T07:08:09z"),
]

test "parseRfc3339 reads a fraction of any length into the millisecond" = expectAll
  [
    expectEqual
      (Some (at 2024 3 5 7 8 9 500))
      (parseRfc3339 "2024-03-05T07:08:09.5Z"),
    expectEqual
      (Some (at 2024 3 5 7 8 9 50))
      (parseRfc3339 "2024-03-05T07:08:09.05Z"),
    expectEqual
      (Some (at 2024 3 5 7 8 9 5))
      (parseRfc3339 "2024-03-05T07:08:09.005Z"),
    expectEqual
      (Some (at 2024 3 5 7 8 9 123))
      (parseRfc3339 "2024-03-05T07:08:09.123Z"),
    expectEqual
      (Some (at 2024 3 5 7 8 9 123))
      (parseRfc3339 "2024-03-05T07:08:09.123456789Z"),
    expectEqual
      (Some (at 2024 3 5 7 8 9 0))
      (parseRfc3339 "2024-03-05T07:08:09.000Z"),
  ]

test "parseRfc3339 truncates a fraction and never rounds it up" = expectAll [
  expectEqual
    (Some (at 2024 3 5 7 8 9 999))
    (parseRfc3339 "2024-03-05T07:08:09.9999999Z"),
  expectEqual
    (Some (at 2024 3 5 7 8 9 0))
    (parseRfc3339 "2024-03-05T07:08:09.0009Z"),
  expectEqual
    (Some (at 2024 3 5 7 8 9 0))
    (parseRfc3339 "2024-03-05T07:08:09.000000000000000000000001Z"),
]

test "parseRfc3339 applies the offset to a fraction" =
  expectEqual
    (Some (at 2024 3 5 5 38 9 250))
    (parseRfc3339 "2024-03-05T07:08:09.25+01:30")

test "parseRfc3339 reads a leap day and refuses a day the calendar lacks" = expectAll
  [
    expectEqual
      (Some (at 2024 2 29 0 0 0 0))
      (parseRfc3339 "2024-02-29T00:00:00Z"),
    expectEqual None (parseRfc3339 "2024-02-30T00:00:00Z"),
    expectEqual None (parseRfc3339 "2023-02-29T00:00:00Z"),
    expectEqual None (parseRfc3339 "1900-02-29T00:00:00Z"),
    expectEqual None (parseRfc3339 "2024-04-31T00:00:00Z"),
    expectEqual None (parseRfc3339 "2024-00-10T00:00:00Z"),
    expectEqual None (parseRfc3339 "2024-01-00T00:00:00Z"),
  ]

test "parseRfc3339 refuses a month above 12" =
  expectEqual None (parseRfc3339 "2024-13-05T07:08:09Z")

test "parseRfc3339 refuses a text with no offset" = expectAll [
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09.123"),
  expectEqual None (parseRfc3339 "2024-03-05"),
]

test "parseRfc3339 refuses an offset not written hh:mm" = expectAll [
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+2:00"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+0200"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+02"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+02:0"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+02:000"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09 +02:00"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+"),
]

test "parseRfc3339 refuses an offset out of range" = expectAll [
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+24:00"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09-24:00"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+02:60"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09+99:99"),
]

test "parseRfc3339 refuses hour 24 and minute 60" = expectAll [
  expectEqual None (parseRfc3339 "2024-03-05T24:00:00Z"),
  expectEqual None (parseRfc3339 "2024-03-05T12:60:00Z"),
]

test "parseRfc3339 refuses a leap second" = expectAll [
  expectEqual None (parseRfc3339 "2016-12-31T23:59:60Z"),
  expectEqual None (parseRfc3339 "2016-12-31T23:59:60.5Z"),
  expectEqual None (parseRfc3339 "2016-12-31T23:59:60+00:00"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:60Z"),
]

test "parseRfc3339 refuses an empty fraction" = expectAll [
  expectEqual None (parseRfc3339 "2024-03-05T12:00:00.Z"),
  expectEqual None (parseRfc3339 "2024-03-05T12:00:00.+01:00"),
  expectEqual None (parseRfc3339 "2024-03-05T12:00:00,5Z"),
]

test "parseRfc3339 refuses text around the timestamp" = expectAll [
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09Z\n"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09Z "),
  expectEqual None (parseRfc3339 " 2024-03-05T07:08:09Z"),
  expectEqual None (parseRfc3339 "\n2024-03-05T07:08:09Z"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09ZZ"),
  expectEqual None (parseRfc3339 "2024-03-05T07:08:09Z+01:00"),
  expectEqual None (parseRfc3339 "at 2024-03-05T07:08:09Z"),
  expectEqual None (parseRfc3339 ""),
]

test "parseRfc3339 refuses a year that is not four digits" = expectAll [
  expectEqual None (parseRfc3339 "+2024-03-05T07:08:09Z"),
  expectEqual None (parseRfc3339 "-0044-01-01T00:00:00Z"),
  expectEqual None (parseRfc3339 "+10000-01-01T00:00:00Z"),
  expectEqual None (parseRfc3339 "12024-03-05T07:08:09Z"),
  expectEqual None (parseRfc3339 "024-03-05T07:08:09Z"),
  expectEqual None (parseRfc3339 "24-03-05T07:08:09Z"),
]

test "parseRfc3339 refuses fields that are not padded to two digits" = expectAll
  [
    expectEqual None (parseRfc3339 "2024-3-05T07:08:09Z"),
    expectEqual None (parseRfc3339 "2024-03-5T07:08:09Z"),
    expectEqual None (parseRfc3339 "2024-03-05T7:08:09Z"),
    expectEqual None (parseRfc3339 "2024-03-05T07:8:09Z"),
    expectEqual None (parseRfc3339 "2024-03-05T07:08:9Z"),
    expectEqual None (parseRfc3339 "2024-03-05T07:08Z"),
  ]

test "parseRfc3339 refuses a separator that is not T, t or one space" = expectAll
  [
    expectEqual None (parseRfc3339 "2024-03-05  07:08:09Z"),
    expectEqual None (parseRfc3339 "2024-03-05_07:08:09Z"),
    expectEqual None (parseRfc3339 "2024-03-0507:08:09Z"),
  ]

test "parseRfc3339 refuses digits that are not ASCII" =
  expectEqual None (parseRfc3339 "２024-03-05T07:08:09Z")

test "parseRfc3339 reads the first and last four-digit years as parseIso does" = expectAll
  [
    expectEqual
      (parseIso "0000-01-01T00:00:00Z")
      (parseRfc3339 "0000-01-01T00:00:00Z"),
    expectEqual
      (parseIso "0001-01-01T00:00:00Z")
      (parseRfc3339 "0001-01-01T00:00:00Z"),
    expectEqual
      (parseIso "9999-12-31T23:59:59.999Z")
      (parseRfc3339 "9999-12-31T23:59:59.999Z"),
    expectEqual
      (Some (at 9999 12 31 23 59 59 999))
      (parseRfc3339 "9999-12-31T23:59:59.999Z"),
  ]

prop "parseRfc3339 inverts formatIso for a year from 0001 to 9999" (n : Int) (k : Int) =
  let dt = anyInstant n k
  parseRfc3339 (formatIso dt) == Some dt

prop "parseRfc3339 undoes the offset a timestamp is written with" (n : Int) (k : Int) (o : Int) =
  let dt = innerInstant n k
  let off = floorMod o 2879 - 1439
  parseRfc3339 (localText off dt) == Some dt

prop "parseRfc3339 agrees with parseIso where parseIso answers" (n : Int) (k : Int) =
  let s = formatIso (anyInstant n k)
  parseRfc3339 s == parseIso s && agreesWithIso s

prop "parseRfc3339 agrees with parseIso on a text with one character changed" (n : Int) (k : Int) (i : Int) (j : Int) =
  agreesWithIso (mutate i j (formatIso (anyInstant n k)))

-- # Components

parts : Int -> Int -> Int -> Int -> Int -> Int -> Int -> Components
parts y mo d h mi s ms = Components {
  year = y,
  month = mo,
  day = d,
  hour = h,
  minute = mi,
  second = s,
  millisecond = ms,
}

test "fromComponents builds the date and time its fields name" = expectAll [
  expectEqual
    (Some (at 2024 3 5 7 8 9 123))
    (fromComponents (parts 2024 3 5 7 8 9 123)),
  expectEqual
    (Some (at (-44) 3 15 12 0 0 0))
    (fromComponents (parts (-44) 3 15 12 0 0 0)),
  expectEqual
    (Some (at 12345 6 7 8 9 10 11))
    (fromComponents (parts 12345 6 7 8 9 10 11)),
]

test "fromComponents accepts each field at both ends of its range" = expectAll [
  expectEqual
    (Some (at 2023 1 1 0 0 0 0))
    (fromComponents (parts 2023 1 1 0 0 0 0)),
  expectEqual
    (Some (at 2023 12 31 23 59 59 999))
    (fromComponents (parts 2023 12 31 23 59 59 999)),
  expectEqual
    (Some (at 2024 2 29 0 0 0 0))
    (fromComponents (parts 2024 2 29 0 0 0 0)),
  expectEqual
    (Some (at 2000 2 29 0 0 0 0))
    (fromComponents (parts 2000 2 29 0 0 0 0)),
  expectEqual
    (Some (at 2023 4 30 0 0 0 0))
    (fromComponents (parts 2023 4 30 0 0 0 0)),
]

test "fromComponents refuses a month outside 1 to 12" = expectAll [
  expectEqual None (fromComponents (parts 2024 0 5 7 8 9 0)),
  expectEqual None (fromComponents (parts 2024 13 5 7 8 9 0)),
  expectEqual None (fromComponents (parts 2024 (-1) 5 7 8 9 0)),
]

test "fromComponents refuses a day the month does not have" = expectAll [
  expectEqual None (fromComponents (parts 2024 3 0 7 8 9 0)),
  expectEqual None (fromComponents (parts 2024 3 32 7 8 9 0)),
  expectEqual None (fromComponents (parts 2023 4 31 7 8 9 0)),
  expectEqual None (fromComponents (parts 2023 2 29 7 8 9 0)),
  expectEqual None (fromComponents (parts 2024 2 30 7 8 9 0)),
  expectEqual None (fromComponents (parts 1900 2 29 7 8 9 0)),
  expectEqual None (fromComponents (parts 2024 3 (-1) 7 8 9 0)),
]

test "fromComponents refuses a time of day outside its range" = expectAll [
  expectEqual None (fromComponents (parts 2024 3 5 24 0 0 0)),
  expectEqual None (fromComponents (parts 2024 3 5 (-1) 0 0 0)),
  expectEqual None (fromComponents (parts 2024 3 5 7 60 0 0)),
  expectEqual None (fromComponents (parts 2024 3 5 7 (-1) 0 0)),
  expectEqual None (fromComponents (parts 2024 3 5 7 8 60 0)),
  expectEqual None (fromComponents (parts 2024 3 5 7 8 (-1) 0)),
  expectEqual None (fromComponents (parts 2024 3 5 7 8 9 1000)),
  expectEqual None (fromComponents (parts 2024 3 5 7 8 9 (-1))),
]

-- Fields a little wider than their ranges, with millisecond 0.
wide : Int -> Int -> Int -> Int -> Int -> Int -> Components
wide y mo d h mi s =
  parts
    (1900 + floorMod y 300)
    (floorMod mo 16 - 1)
    (floorMod d 35 - 1)
    (floorMod h 28 - 2)
    (floorMod mi 64 - 2)
    (floorMod s 64 - 2)
    0

-- The days in month `m` of year `y`, written out here so that validity is
-- not decided by the module's own calendar; 0 for a month that does not exist.
refLength : Int -> Int -> Int
refLength _ 1 = 31
refLength y 2 =
  if floorMod y 400 == 0 || floorMod y 4 == 0 && floorMod y 100 /= 0 then
    29
  else
    28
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

refValid : Components -> Bool
refValid c =
  c.day >= 1
    && c.day <= refLength c.year c.month
    && c.hour >= 0
    && c.hour < 24
    && c.minute >= 0
    && c.minute < 60
    && c.second >= 0
    && c.second < 60

prop "fromComponents accepts exactly the fields a calendar and a clock have" (y : Int) (mo : Int) (d : Int) (h : Int) (mi : Int) (s : Int) =
  let c = wide y mo d h mi s
  map toComponents (fromComponents c) == (if refValid c then Some c else None)

test "fromComponents accepts years from -999999 to 999999 and no others" = expectAll
  [
    expectEqual
      (Some (parts 999999 12 31 23 59 59 999))
      (map toComponents (fromComponents (parts 999999 12 31 23 59 59 999))),
    expectEqual
      (Some (parts (-999999) 1 1 0 0 0 0))
      (map toComponents (fromComponents (parts (-999999) 1 1 0 0 0 0))),
    expectEqual None (fromComponents (parts 1000000 1 1 0 0 0 0)),
    expectEqual None (fromComponents (parts (-1000000) 12 31 23 59 59 999)),
    expectEqual None (fromComponents (parts 4000000000000000000 1 1 0 0 0 0)),
    expectEqual None (fromComponents (parts (-4000000000000000000) 1 1 0 0 0 0)),
  ]

prop "fromComponents inverts toComponents" (n : Int) (k : Int) =
  let dt = withMs (sane n) k
  fromComponents (toComponents dt) == Some dt

test "toComponents reads all seven fields" =
  expectEqual (parts 2024 3 5 7 8 9 123) (toComponents (at 2024 3 5 7 8 9 123))

test "each accessor reads its own field" =
  let dt = at 2024 3 5 7 8 9 123
  expectEqual
    [2024, 3, 5, 7, 8, 9, 123]
    [year dt, month dt, day dt, hour dt, minute dt, second dt, millisecond dt]

prop "the accessors agree with toComponents" (n : Int) (k : Int) =
  let dt = withMs (sane n) k
  parts
      (year dt)
      (month dt)
      (day dt)
      (hour dt)
      (minute dt)
      (second dt)
      (millisecond dt)
    == toComponents dt

-- # A date and a time of day

test "combine puts a date and a time of day together" =
  expectEqual
    (Some (parts 2024 2 29 7 8 9 123))
    (map
      toComponents
      (map2
        combine
        (Date.fromYmd 2024 2 29)
        (TimeOfDay.fromHmsMilli 7 8 9 123)))

test "date and timeOfDay read the two halves" =
  let dt = at 2024 3 5 7 8 9 123
  expectEqual
    ("2024-03-05", "07:08:09.123")
    (Date.formatIso (date dt), TimeOfDay.formatIso (timeOfDay dt))

prop "combine (date dt) (timeOfDay dt) == dt" (n : Int) (k : Int) =
  let dt = withMs (sane n) k
  combine (date dt) (timeOfDay dt) == dt

prop "date follows the epoch day and timeOfDay the rest" (n : Int) (k : Int) =
  let dt = withMs (n % 3000000000) k
  let ms = epochMillis dt
  Date.toEpochDays (date dt) * 86400000
      + toMillis (TimeOfDay.sinceMidnight (timeOfDay dt))
    == ms

-- # The ends of the supported years

test "the text forms read and write the first and last supported instants" = expectAll
  [
    expectEqual
      (Some "+999999-12-31T23:59:59.999Z")
      (map formatIso (parseIso "+999999-12-31T23:59:59.999Z")),
    expectEqual
      (Some "-999999-01-01T00:00:00Z")
      (map formatIso (parseIso "-999999-01-01T00:00:00Z")),
    expectEqual None (parseIso "+1000000-01-01T00:00:00Z"),
    expectEqual None (parseIso "-1000000-12-31T23:59:59Z"),
    expectEqual None (parseIso "+999999999-12-31T23:59:59Z"),
  ]

test "arithmetic is exact from the first supported instant to the last" =
  let first = at (-999999) 1 1 0 0 0 0
  let last = at 999999 12 31 23 59 59 999
  expectAll [
    expectEqual last (shift (durationBetween first last) first),
    expectEqual first (shift (durationBetween last first) last),
    expectEqual (at 999999 12 31 23 59 59 998) (shift (millis (-1)) last),
    expectEqual (at (-999999) 1 1 0 0 0 1) (shift (millis 1) first),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("time" "date_time") ((mem "Components" true) (mem "DateTime" false) (mem "combine" false) (mem "date" false) (mem "day" false) (mem "dayOfYear" false) (mem "durationBetween" false) (mem "formatIso" false) (mem "fromComponents" false) (mem "fromEpochSeconds" false) (mem "hour" false) (mem "millisecond" false) (mem "minute" false) (mem "month" false) (mem "parseIso" false) (mem "parseRfc3339" false) (mem "second" false) (mem "shift" false) (mem "timeOfDay" false) (mem "toComponents" false) (mem "toEpochSeconds" false) (mem "weekday" false) (mem "year" false))))
(DUse false (UseGroup ("time" "date") ((mem "Weekday" true))))
(DUse false (UseAlias ("time" "date") "Date"))
(DUse false (UseGroup ("time" "duration") ((mem "days" false) (mem "millis" false) (mem "toDays" false) (mem "toMillis" false))))
(DUse false (UseGroup ("time" "time_of_day") ((mem "midnight" false))))
(DUse false (UseAlias ("time" "time_of_day") "TimeOfDay"))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("string") ((mem "length" false) (mem "padLeft" false) (mem "sliceClamped" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectLessThan" false))))
(DTypeSig false "at" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime")))))))))
(DFunDef false "at" ((PVar "y") (PVar "mo") (PVar "d") (PVar "h") (PVar "mi") (PVar "s") (PVar "ms")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "at: not a date and time"))) (EApp (EApp (EApp (EVar "map2") (EVar "combine")) (EApp (EApp (EApp (EVar "Date.fromYmd") (EVar "y")) (EVar "mo")) (EVar "d"))) (EApp (EApp (EApp (EApp (EVar "TimeOfDay.fromHmsMilli") (EVar "h")) (EVar "mi")) (EVar "s")) (EVar "ms")))))
(DTypeSig false "sane" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "sane" ((PVar "n")) (EBinOp "+" (ELit (LInt 1000000)) (EBinOp "%" (EVar "n") (ELit (LInt 3000000000)))))
(DTypeSig false "msOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "msOf" ((PVar "k")) (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 1000))))
(DTypeSig false "withMs" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime"))))
(DFunDef false "withMs" ((PVar "secs") (PVar "k")) (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EApp (EVar "msOf") (EVar "k")))) (EApp (EVar "fromEpochSeconds") (EVar "secs"))))
(DTypeSig false "epochMillis" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "epochMillis" ((PVar "dt")) (EBinOp "+" (EBinOp "*" (EApp (EVar "toEpochSeconds") (EVar "dt")) (ELit (LInt 1000))) (EApp (EVar "millisecond") (EVar "dt"))))
(DProp false "epoch round-trips through the civil calendar" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000)))) (DoExpr (EBinOp "==" (EApp (EVar "toEpochSeconds") (EApp (EVar "fromEpochSeconds") (EVar "s"))) (EVar "s")))))
(DTest false "parseIso reads a three-digit fraction into millisecond" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.123Z")))))
(DTest false "parseIso refuses a fraction formatIso never prints" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.000Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.5Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.12Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.1234Z")))))))
(DTest false "parseIso refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30T07:08:09.123Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-04-31T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "1900-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-06-31T00:00:00Z")))))))
(DTest false "parseIso accepts real leap days and real month ends" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2024-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2000-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 0))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "0000-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2023-12-31T23:59:59Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 1))) (ELit (LInt 31))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2023-01-31T00:00:00Z")))))))
(DTest false "formatIso prints whole seconds when millisecond is 0 and three digits otherwise" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.001Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.999Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 999))))))))
(DProp false "parseIso inverts formatIso at any millisecond" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseIso inverts formatIso" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseIso inverts formatIso for a signed year" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 400000000000))))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseIso rejects a corrupted separator" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "iso") (EApp (EVar "formatIso") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "n"))))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (ELit (LInt 10))) (EVar "iso")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 11))) (ELit (LInt 20))) (EVar "iso")))) (ELit (LString "")))) (EVar "None")))))
(DProp false "Ord DateTime agrees with epoch milliseconds" ((pp "a" (TyCon "Int")) (pp "ka" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "kb" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "a"))) (EVar "ka"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "b"))) (EVar "kb"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "compare") (EApp (EVar "epochMillis") (EVar "x"))) (EApp (EVar "epochMillis") (EVar "y")))) (EBinOp "==" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EApp (EVar "epochMillis") (EVar "x")) (EApp (EVar "epochMillis") (EVar "y"))))))))
(DProp false "Ord DateTime within one second follows millisecond" ((pp "n" (TyCon "Int")) (pp "ka" (TyCon "Int")) (pp "kb" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "ka"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "kb"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "compare") (EApp (EVar "millisecond") (EVar "x"))) (EApp (EVar "millisecond") (EVar "y")))))))
(DProp false "Ord DateTime agrees with toEpochSeconds" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "a")))) (DoLet false false (PVar "y") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "b")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "compare") (EApp (EVar "toEpochSeconds") (EVar "x"))) (EApp (EVar "toEpochSeconds") (EVar "y")))) (EBinOp "==" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EApp (EVar "toEpochSeconds") (EVar "x")) (EApp (EVar "toEpochSeconds") (EVar "y"))))))))
(DProp false "Display DateTime is formatIso" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EVar "display") (EVar "dt")) (EApp (EVar "formatIso") (EVar "dt"))))))
(DTest false "shift crosses a month end" (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-02-01T00:00:00.100Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 900)))))))
(DTest false "shift lands on a leap day and skips it in a common year" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-02-29T12:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 86400000)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2023-03-01T12:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 86400000)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))))))
(DTest false "shift crosses a year end" (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-01-01T00:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))))))
(DTest false "shift goes backwards across the epoch" (EApp (EApp (EVar "expectEqual") (ELit (LString "1969-12-31T23:59:59.999Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (EApp (EVar "fromEpochSeconds") (ELit (LInt 0)))))))
(DTest false "durationBetween is end minus start, negative when end is earlier" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 86400750)))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 500)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 250))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 86400750))))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 250)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 500))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 2)))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))))))
(DProp false "durationBetween a (shift d a) == d" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "m" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoLet false false (PVar "d") (EApp (EVar "millis") (EBinOp "%" (EVar "m") (ELit (LInt 10000000000000))))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "durationBetween") (EVar "a")) (EApp (EApp (EVar "shift") (EVar "d")) (EVar "a"))) (EVar "d")))))
(DProp false "shift yields valid fields: its result round-trips through parseIso" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "m" (TyCon "Int"))) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EBinOp "%" (EVar "m") (ELit (LInt 10000000000000))))) (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k")))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "b"))) (EApp (EVar "Some") (EVar "b"))))))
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
(DProp false "one day later is the next weekday" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000))))) (DoExpr (EBinOp "==" (EApp (EVar "weekday") (EApp (EApp (EVar "shift") (EApp (EVar "days") (ELit (LInt 1)))) (EVar "dt"))) (EApp (EVar "nextDay") (EApp (EVar "weekday") (EVar "dt")))))))
(DProp false "dayOfYear counts the days since January 1st" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000))))) (DoLet false false (PVar "dayStart") (EApp (EApp (EVar "combine") (EApp (EVar "date") (EVar "dt"))) (EVar "midnight"))) (DoExpr (EBinOp "==" (EApp (EVar "dayOfYear") (EVar "dt")) (EBinOp "+" (EApp (EVar "toDays") (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EApp (EVar "year") (EVar "dt"))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "dayStart"))) (ELit (LInt 1)))))))
(DTypeSig false "offsetText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "offsetText" ((PVar "off")) (EBlock (DoLet false false (PVar "a") (EIf (EBinOp "<" (EVar "off") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "off")) (EVar "off"))) (DoLet false false (PVar "sign") (EIf (EBinOp "<" (EVar "off") (ELit (LInt 0))) (ELit (LString "-")) (ELit (LString "+")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sign"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "/" (EVar "a") (ELit (LInt 60))))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "%" (EVar "a") (ELit (LInt 60))))))) (ELit (LString ""))))))
(DTypeSig false "localText" (TyFun (TyCon "Int") (TyFun (TyCon "DateTime") (TyCon "String"))))
(DFunDef false "localText" ((PVar "off") (PVar "dt")) (EBlock (DoLet false false (PVar "iso") (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EBinOp "*" (EVar "off") (ELit (LInt 60000))))) (EVar "dt")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "length") (EVar "iso")) (ELit (LInt 1)))) (EVar "iso")) (EApp (EVar "offsetText") (EVar "off"))))))
(DTypeSig false "anyInstant" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime"))))
(DFunDef false "anyInstant" ((PVar "n") (PVar "k")) (EApp (EApp (EVar "withMs") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 315537897600))) (ELit (LInt 62135596800)))) (EVar "k")))
(DTypeSig false "innerInstant" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime"))))
(DFunDef false "innerInstant" ((PVar "n") (PVar "k")) (EApp (EApp (EVar "withMs") (EBinOp "+" (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "n")) (EBinOp "-" (ELit (LInt 315537897600)) (ELit (LInt 172800)))) (ELit (LInt 62135596800))) (ELit (LInt 86400)))) (EVar "k")))
(DTypeSig false "mutate" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "mutate" ((PVar "i") (PVar "j") (PVar "s")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "sliceClamped") (EApp (EApp (EVar "floorMod") (EVar "j")) (ELit (LInt 10)))) (EBinOp "+" (EApp (EApp (EVar "floorMod") (EVar "j")) (ELit (LInt 10))) (ELit (LInt 1)))) (ELit (LString "0Z:T.- +9z")))) (DoLet false false (PVar "p") (EApp (EApp (EVar "floorMod") (EVar "i")) (EApp (EVar "length") (EVar "s")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EVar "p")) (EVar "s")) (EVar "c")) (EApp (EApp (EApp (EVar "sliceClamped") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EVar "length") (EVar "s"))) (EVar "s"))))))
(DTypeSig false "agreesWithIso" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "agreesWithIso" ((PVar "s")) (EMatch (EApp (EVar "parseIso") (EVar "s")) (arm (PCon "Some" (PVar "dt")) () (EBinOp "==" (EApp (EVar "parseRfc3339") (EVar "s")) (EApp (EVar "Some") (EVar "dt")))) (arm (PCon "None") () (EVar "True"))))
(DTest false "parseRfc3339 applies a positive offset" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T09:08:09+02:00")))))
(DTest false "parseRfc3339 applies a negative offset" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 12))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T09:08:09-03:00")))))
(DTest false "parseRfc3339 applies the minutes of an offset" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 6))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00+05:30")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 15))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00-03:30")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T00:00:00-00:01")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 6))) (ELit (LInt 11))) (ELit (LInt 59))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00-23:59")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 4))) (ELit (LInt 12))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00+23:59")))))))
(DTest false "parseRfc3339 moves the date back across a day, a month and a year" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 4))) (ELit (LInt 23))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T01:00:00+02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 23))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-01T01:00:00+02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2023-03-01T01:00:00+02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-01-01T00:30:00+01:00")))))))
(DTest false "parseRfc3339 moves the date forward across a day, a month and a year" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 6))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T23:00:00-02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-02-29T23:00:00-02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2023-02-28T23:00:00-02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2023-12-31T23:30:00-01:00")))))))
(DTest false "parseRfc3339 moves the year past the four-digit range at its ends" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "0000-01-01T00:00:00+01:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 10000))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "9999-12-31T23:00:00-02:00")))))))
(DTest false "parseRfc3339 reads -00:00 and +00:00 as UTC" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09-00:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+00:00")))))))
(DTest false "parseRfc3339 reads T, t and a space as the separator" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05t07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05 07:08:09Z")))))))
(DTest false "parseRfc3339 reads Z and z as UTC" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09z")))))))
(DTest false "parseRfc3339 reads a fraction of any length into the millisecond" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 500))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.5Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 50))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.05Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 5))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.005Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.123Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.123456789Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.000Z")))))))
(DTest false "parseRfc3339 truncates a fraction and never rounds it up" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 999))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.9999999Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.0009Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.000000000000000000000001Z")))))))
(DTest false "parseRfc3339 applies the offset to a fraction" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 5))) (ELit (LInt 38))) (ELit (LInt 9))) (ELit (LInt 250))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.25+01:30")))))
(DTest false "parseRfc3339 reads a leap day and refuses a day the calendar lacks" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-02-30T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2023-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "1900-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-04-31T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-00-10T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-01-00T00:00:00Z")))))))
(DTest false "parseRfc3339 refuses a month above 12" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-13-05T07:08:09Z")))))
(DTest false "parseRfc3339 refuses a text with no offset" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.123")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05")))))))
(DTest false "parseRfc3339 refuses an offset not written hh:mm" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+2:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+0200")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+02")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+02:0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+02:000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09 +02:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+")))))))
(DTest false "parseRfc3339 refuses an offset out of range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+24:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09-24:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+02:60")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+99:99")))))))
(DTest false "parseRfc3339 refuses hour 24 and minute 60" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T24:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:60:00Z")))))))
(DTest false "parseRfc3339 refuses a leap second" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2016-12-31T23:59:60Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2016-12-31T23:59:60.5Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2016-12-31T23:59:60+00:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:60Z")))))))
(DTest false "parseRfc3339 refuses an empty fraction" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00.Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00.+01:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00,5Z")))))))
(DTest false "parseRfc3339 refuses text around the timestamp" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z\n")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString " 2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "\n2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09ZZ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z+01:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "at 2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "")))))))
(DTest false "parseRfc3339 refuses a year that is not four digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "+2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "-0044-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "+10000-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "12024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "24-03-05T07:08:09Z")))))))
(DTest false "parseRfc3339 refuses fields that are not padded to two digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-3-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-5T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T7:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:8:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:9Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08Z")))))))
(DTest false "parseRfc3339 refuses a separator that is not T, t or one space" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05  07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05_07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-0507:08:09Z")))))))
(DTest false "parseRfc3339 refuses digits that are not ASCII" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "２024-03-05T07:08:09Z")))))
(DTest false "parseRfc3339 reads the first and last four-digit years as parseIso does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "parseIso") (ELit (LString "0000-01-01T00:00:00Z")))) (EApp (EVar "parseRfc3339") (ELit (LString "0000-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "parseIso") (ELit (LString "0001-01-01T00:00:00Z")))) (EApp (EVar "parseRfc3339") (ELit (LString "0001-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "parseIso") (ELit (LString "9999-12-31T23:59:59.999Z")))) (EApp (EVar "parseRfc3339") (ELit (LString "9999-12-31T23:59:59.999Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 9999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EVar "parseRfc3339") (ELit (LString "9999-12-31T23:59:59.999Z")))))))
(DProp false "parseRfc3339 inverts formatIso for a year from 0001 to 9999" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "anyInstant") (EVar "n")) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EVar "parseRfc3339") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseRfc3339 undoes the offset a timestamp is written with" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "o" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "innerInstant") (EVar "n")) (EVar "k"))) (DoLet false false (PVar "off") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "o")) (ELit (LInt 2879))) (ELit (LInt 1439)))) (DoExpr (EBinOp "==" (EApp (EVar "parseRfc3339") (EApp (EApp (EVar "localText") (EVar "off")) (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseRfc3339 agrees with parseIso where parseIso answers" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "formatIso") (EApp (EApp (EVar "anyInstant") (EVar "n")) (EVar "k")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "parseRfc3339") (EVar "s")) (EApp (EVar "parseIso") (EVar "s"))) (EApp (EVar "agreesWithIso") (EVar "s"))))))
(DProp false "parseRfc3339 agrees with parseIso on a text with one character changed" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "i" (TyCon "Int")) (pp "j" (TyCon "Int"))) (EApp (EVar "agreesWithIso") (EApp (EApp (EApp (EVar "mutate") (EVar "i")) (EVar "j")) (EApp (EVar "formatIso") (EApp (EApp (EVar "anyInstant") (EVar "n")) (EVar "k"))))))
(DTypeSig false "parts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Components")))))))))
(DFunDef false "parts" ((PVar "y") (PVar "mo") (PVar "d") (PVar "h") (PVar "mi") (PVar "s") (PVar "ms")) (ERecordCreate "Components" ((fa "year" (EVar "y")) (fa "month" (EVar "mo")) (fa "day" (EVar "d")) (fa "hour" (EVar "h")) (fa "minute" (EVar "mi")) (fa "second" (EVar "s")) (fa "millisecond" (EVar "ms")))))
(DTest false "fromComponents builds the date and time its fields name" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EUnOp "-" (ELit (LInt 44)))) (ELit (LInt 3))) (ELit (LInt 15))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 44)))) (ELit (LInt 3))) (ELit (LInt 15))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 12345))) (ELit (LInt 6))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 10))) (ELit (LInt 11))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 12345))) (ELit (LInt 6))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 10))) (ELit (LInt 11))))))))
(DTest false "fromComponents accepts each field at both ends of its range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 4))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 4))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DTest false "fromComponents refuses a month outside 1 to 12" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 0))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 13))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))))))
(DTest false "fromComponents refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 0))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 32))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 4))) (ELit (LInt 31))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 30))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 1900))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))))))
(DTest false "fromComponents refuses a time of day outside its range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 24))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 60))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 60))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1000))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (EUnOp "-" (ELit (LInt 1)))))))))
(DTypeSig false "wide" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Components"))))))))
(DFunDef false "wide" ((PVar "y") (PVar "mo") (PVar "d") (PVar "h") (PVar "mi") (PVar "s")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EBinOp "+" (ELit (LInt 1900)) (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 300))))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "mo")) (ELit (LInt 16))) (ELit (LInt 1)))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "d")) (ELit (LInt 35))) (ELit (LInt 1)))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "h")) (ELit (LInt 28))) (ELit (LInt 2)))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "mi")) (ELit (LInt 64))) (ELit (LInt 2)))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "s")) (ELit (LInt 64))) (ELit (LInt 2)))) (ELit (LInt 0))))
(DTypeSig false "refLength" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "refLength" (PWild (PLit (LInt 1))) (ELit (LInt 31)))
(DFunDef false "refLength" ((PVar "y") (PLit (LInt 2))) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 400))) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 4))) (ELit (LInt 0))) (EBinOp "/=" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 100))) (ELit (LInt 0))))) (ELit (LInt 29)) (ELit (LInt 28))))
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
(DTypeSig false "refValid" (TyFun (TyCon "Components") (TyCon "Bool")))
(DFunDef false "refValid" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "c") "day") (ELit (LInt 1))) (EBinOp "<=" (EFieldAccess (EVar "c") "day") (EApp (EApp (EVar "refLength") (EFieldAccess (EVar "c") "year")) (EFieldAccess (EVar "c") "month")))) (EBinOp ">=" (EFieldAccess (EVar "c") "hour") (ELit (LInt 0)))) (EBinOp "<" (EFieldAccess (EVar "c") "hour") (ELit (LInt 24)))) (EBinOp ">=" (EFieldAccess (EVar "c") "minute") (ELit (LInt 0)))) (EBinOp "<" (EFieldAccess (EVar "c") "minute") (ELit (LInt 60)))) (EBinOp ">=" (EFieldAccess (EVar "c") "second") (ELit (LInt 0)))) (EBinOp "<" (EFieldAccess (EVar "c") "second") (ELit (LInt 60)))))
(DProp false "fromComponents accepts exactly the fields a calendar and a clock have" ((pp "y" (TyCon "Int")) (pp "mo" (TyCon "Int")) (pp "d" (TyCon "Int")) (pp "h" (TyCon "Int")) (pp "mi" (TyCon "Int")) (pp "s" (TyCon "Int"))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wide") (EVar "y")) (EVar "mo")) (EVar "d")) (EVar "h")) (EVar "mi")) (EVar "s"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "toComponents")) (EApp (EVar "fromComponents") (EVar "c"))) (EIf (EApp (EVar "refValid") (EVar "c")) (EApp (EVar "Some") (EVar "c")) (EVar "None"))))))
(DTest false "fromComponents accepts years from -999999 to 999999 and no others" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "map") (EVar "toComponents")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "map") (EVar "toComponents")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 1000000))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 1000000)))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 4000000000000000000))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 4000000000000000000)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DProp false "fromComponents inverts toComponents" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EVar "fromComponents") (EApp (EVar "toComponents") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DTest false "toComponents reads all seven fields" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123)))) (EApp (EVar "toComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))))
(DTest false "each accessor reads its own field" (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2024)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 123)))) (EListLit (EApp (EVar "year") (EVar "dt")) (EApp (EVar "month") (EVar "dt")) (EApp (EVar "day") (EVar "dt")) (EApp (EVar "hour") (EVar "dt")) (EApp (EVar "minute") (EVar "dt")) (EApp (EVar "second") (EVar "dt")) (EApp (EVar "millisecond") (EVar "dt")))))))
(DProp false "the accessors agree with toComponents" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EApp (EVar "year") (EVar "dt"))) (EApp (EVar "month") (EVar "dt"))) (EApp (EVar "day") (EVar "dt"))) (EApp (EVar "hour") (EVar "dt"))) (EApp (EVar "minute") (EVar "dt"))) (EApp (EVar "second") (EVar "dt"))) (EApp (EVar "millisecond") (EVar "dt"))) (EApp (EVar "toComponents") (EVar "dt"))))))
(DTest false "combine puts a date and a time of day together" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EApp (EVar "map") (EVar "toComponents")) (EApp (EApp (EApp (EVar "map2") (EVar "combine")) (EApp (EApp (EApp (EVar "Date.fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29)))) (EApp (EApp (EApp (EApp (EVar "TimeOfDay.fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123)))))))
(DTest false "date and timeOfDay read the two halves" (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "2024-03-05")) (ELit (LString "07:08:09.123")))) (ETuple (EApp (EVar "Date.formatIso") (EApp (EVar "date") (EVar "dt"))) (EApp (EVar "TimeOfDay.formatIso") (EApp (EVar "timeOfDay") (EVar "dt"))))))))
(DProp false "combine (date dt) (timeOfDay dt) == dt" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "combine") (EApp (EVar "date") (EVar "dt"))) (EApp (EVar "timeOfDay") (EVar "dt"))) (EVar "dt")))))
(DProp false "date follows the epoch day and timeOfDay the rest" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000)))) (EVar "k"))) (DoLet false false (PVar "ms") (EApp (EVar "epochMillis") (EVar "dt"))) (DoExpr (EBinOp "==" (EBinOp "+" (EBinOp "*" (EApp (EVar "Date.toEpochDays") (EApp (EVar "date") (EVar "dt"))) (ELit (LInt 86400000))) (EApp (EVar "toMillis") (EApp (EVar "TimeOfDay.sinceMidnight") (EApp (EVar "timeOfDay") (EVar "dt"))))) (EVar "ms")))))
(DTest false "the text forms read and write the first and last supported instants" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+999999-12-31T23:59:59.999Z")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EVar "parseIso") (ELit (LString "+999999-12-31T23:59:59.999Z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-999999-01-01T00:00:00Z")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EVar "parseIso") (ELit (LString "-999999-01-01T00:00:00Z"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "+1000000-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "-1000000-12-31T23:59:59Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "+999999999-12-31T23:59:59Z")))))))
(DTest false "arithmetic is exact from the first supported instant to the last" (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoLet false false (PVar "last") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "last")) (EApp (EApp (EVar "shift") (EApp (EApp (EVar "durationBetween") (EVar "first")) (EVar "last"))) (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "first")) (EApp (EApp (EVar "shift") (EApp (EApp (EVar "durationBetween") (EVar "last")) (EVar "first"))) (EVar "last"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 998)))) (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1))))) (EVar "last"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1)))) (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 1)))) (EVar "first"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("time" "date_time") ((mem "Components" true) (mem "DateTime" false) (mem "combine" false) (mem "date" false) (mem "day" false) (mem "dayOfYear" false) (mem "durationBetween" false) (mem "formatIso" false) (mem "fromComponents" false) (mem "fromEpochSeconds" false) (mem "hour" false) (mem "millisecond" false) (mem "minute" false) (mem "month" false) (mem "parseIso" false) (mem "parseRfc3339" false) (mem "second" false) (mem "shift" false) (mem "timeOfDay" false) (mem "toComponents" false) (mem "toEpochSeconds" false) (mem "weekday" false) (mem "year" false))))
(DUse false (UseGroup ("time" "date") ((mem "Weekday" true))))
(DUse false (UseAlias ("time" "date") "Date"))
(DUse false (UseGroup ("time" "duration") ((mem "days" false) (mem "millis" false) (mem "toDays" false) (mem "toMillis" false))))
(DUse false (UseGroup ("time" "time_of_day") ((mem "midnight" false))))
(DUse false (UseAlias ("time" "time_of_day") "TimeOfDay"))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("string") ((mem "length" false) (mem "padLeft" false) (mem "sliceClamped" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectLessThan" false))))
(DTypeSig false "at" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime")))))))))
(DFunDef false "at" ((PVar "y") (PVar "mo") (PVar "d") (PVar "h") (PVar "mi") (PVar "s") (PVar "ms")) (EApp (EApp (EVar "optionOrPanic") (ELit (LString "at: not a date and time"))) (EApp (EApp (EApp (EDictApp "map2") (EVar "combine")) (EApp (EApp (EApp (EVar "Date.fromYmd") (EVar "y")) (EVar "mo")) (EVar "d"))) (EApp (EApp (EApp (EApp (EVar "TimeOfDay.fromHmsMilli") (EVar "h")) (EVar "mi")) (EVar "s")) (EVar "ms")))))
(DTypeSig false "sane" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "sane" ((PVar "n")) (EBinOp "+" (ELit (LInt 1000000)) (EBinOp "%" (EVar "n") (ELit (LInt 3000000000)))))
(DTypeSig false "msOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "msOf" ((PVar "k")) (EApp (EApp (EVar "floorMod") (EVar "k")) (ELit (LInt 1000))))
(DTypeSig false "withMs" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime"))))
(DFunDef false "withMs" ((PVar "secs") (PVar "k")) (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EApp (EVar "msOf") (EVar "k")))) (EApp (EVar "fromEpochSeconds") (EVar "secs"))))
(DTypeSig false "epochMillis" (TyFun (TyCon "DateTime") (TyCon "Int")))
(DFunDef false "epochMillis" ((PVar "dt")) (EBinOp "+" (EBinOp "*" (EApp (EVar "toEpochSeconds") (EVar "dt")) (ELit (LInt 1000))) (EApp (EVar "millisecond") (EVar "dt"))))
(DProp false "epoch round-trips through the civil calendar" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000)))) (DoExpr (EBinOp "==" (EApp (EVar "toEpochSeconds") (EApp (EVar "fromEpochSeconds") (EVar "s"))) (EVar "s")))))
(DTest false "parseIso reads a three-digit fraction into millisecond" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.123Z")))))
(DTest false "parseIso refuses a fraction formatIso never prints" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.000Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.5Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.12Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-03-05T07:08:09.1234Z")))))))
(DTest false "parseIso refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30T07:08:09.123Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-02-30T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2024-04-31T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "1900-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "2023-06-31T00:00:00Z")))))))
(DTest false "parseIso accepts real leap days and real month ends" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2024-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2000-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 0))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "0000-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2023-12-31T23:59:59Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 1))) (ELit (LInt 31))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseIso") (ELit (LString "2023-01-31T00:00:00Z")))))))
(DTest false "formatIso prints whole seconds when millisecond is 0 and three digits otherwise" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.001Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-03-05T07:08:09.999Z"))) (EApp (EVar "formatIso") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 999))))))))
(DProp false "parseIso inverts formatIso at any millisecond" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseIso inverts formatIso" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseIso inverts formatIso for a signed year" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 400000000000))))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseIso rejects a corrupted separator" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "iso") (EApp (EVar "formatIso") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "n"))))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (ELit (LInt 10))) (EVar "iso")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 11))) (ELit (LInt 20))) (EVar "iso")))) (ELit (LString "")))) (EVar "None")))))
(DProp false "Ord DateTime agrees with epoch milliseconds" ((pp "a" (TyCon "Int")) (pp "ka" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "kb" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "a"))) (EVar "ka"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "b"))) (EVar "kb"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "epochMillis") (EVar "x"))) (EApp (EVar "epochMillis") (EVar "y")))) (EBinOp "==" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EApp (EVar "epochMillis") (EVar "x")) (EApp (EVar "epochMillis") (EVar "y"))))))))
(DProp false "Ord DateTime within one second follows millisecond" ((pp "n" (TyCon "Int")) (pp "ka" (TyCon "Int")) (pp "kb" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "ka"))) (DoLet false false (PVar "y") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "kb"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "millisecond") (EVar "x"))) (EApp (EVar "millisecond") (EVar "y")))))))
(DProp false "Ord DateTime agrees with toEpochSeconds" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "a")))) (DoLet false false (PVar "y") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "b")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "toEpochSeconds") (EVar "x"))) (EApp (EVar "toEpochSeconds") (EVar "y")))) (EBinOp "==" (EBinOp "==" (EVar "x") (EVar "y")) (EBinOp "==" (EApp (EVar "toEpochSeconds") (EVar "x")) (EApp (EVar "toEpochSeconds") (EVar "y"))))))))
(DProp false "Display DateTime is formatIso" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EApp (EVar "sane") (EVar "n")))) (DoExpr (EBinOp "==" (EApp (EMethodRef "display") (EVar "dt")) (EApp (EVar "formatIso") (EVar "dt"))))))
(DTest false "shift crosses a month end" (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-02-01T00:00:00.100Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 200)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 900)))))))
(DTest false "shift lands on a leap day and skips it in a common year" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-02-29T12:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 86400000)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "2023-03-01T12:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 86400000)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))))))
(DTest false "shift crosses a year end" (EApp (EApp (EVar "expectEqual") (ELit (LString "2024-01-01T00:00:00Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 1)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))))))
(DTest false "shift goes backwards across the epoch" (EApp (EApp (EVar "expectEqual") (ELit (LString "1969-12-31T23:59:59.999Z"))) (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1))))) (EApp (EVar "fromEpochSeconds") (ELit (LInt 0)))))))
(DTest false "durationBetween is end minus start, negative when end is earlier" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 86400750)))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 500)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 250))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 86400750))))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 250)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 500))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "millis") (ELit (LInt 2)))) (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1969))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 1970))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))))))
(DProp false "durationBetween a (shift d a) == d" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "m" (TyCon "Int"))) (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoLet false false (PVar "d") (EApp (EVar "millis") (EBinOp "%" (EVar "m") (ELit (LInt 10000000000000))))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "durationBetween") (EVar "a")) (EApp (EApp (EVar "shift") (EVar "d")) (EVar "a"))) (EVar "d")))))
(DProp false "shift yields valid fields: its result round-trips through parseIso" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "m" (TyCon "Int"))) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EBinOp "%" (EVar "m") (ELit (LInt 10000000000000))))) (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k")))) (DoExpr (EBinOp "==" (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "b"))) (EApp (EVar "Some") (EVar "b"))))))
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
(DProp false "one day later is the next weekday" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000))))) (DoExpr (EBinOp "==" (EApp (EVar "weekday") (EApp (EApp (EVar "shift") (EApp (EVar "days") (ELit (LInt 1)))) (EVar "dt"))) (EApp (EVar "nextDay") (EApp (EVar "weekday") (EVar "dt")))))))
(DProp false "dayOfYear counts the days since January 1st" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EVar "fromEpochSeconds") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000))))) (DoLet false false (PVar "dayStart") (EApp (EApp (EVar "combine") (EApp (EVar "date") (EVar "dt"))) (EVar "midnight"))) (DoExpr (EBinOp "==" (EApp (EVar "dayOfYear") (EVar "dt")) (EBinOp "+" (EApp (EVar "toDays") (EApp (EApp (EVar "durationBetween") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EApp (EVar "year") (EVar "dt"))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EVar "dayStart"))) (ELit (LInt 1)))))))
(DTypeSig false "offsetText" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "offsetText" ((PVar "off")) (EBlock (DoLet false false (PVar "a") (EIf (EBinOp "<" (EVar "off") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "off")) (EVar "off"))) (DoLet false false (PVar "sign") (EIf (EBinOp "<" (EVar "off") (ELit (LInt 0))) (ELit (LString "-")) (ELit (LString "+")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sign"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "/" (EVar "a") (ELit (LInt 60))))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "%" (EVar "a") (ELit (LInt 60))))))) (ELit (LString ""))))))
(DTypeSig false "localText" (TyFun (TyCon "Int") (TyFun (TyCon "DateTime") (TyCon "String"))))
(DFunDef false "localText" ((PVar "off") (PVar "dt")) (EBlock (DoLet false false (PVar "iso") (EApp (EVar "formatIso") (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EBinOp "*" (EVar "off") (ELit (LInt 60000))))) (EVar "dt")))) (DoExpr (EBinOp "++" (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EBinOp "-" (EApp (EMethodRef "length") (EVar "iso")) (ELit (LInt 1)))) (EVar "iso")) (EApp (EVar "offsetText") (EVar "off"))))))
(DTypeSig false "anyInstant" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime"))))
(DFunDef false "anyInstant" ((PVar "n") (PVar "k")) (EApp (EApp (EVar "withMs") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 315537897600))) (ELit (LInt 62135596800)))) (EVar "k")))
(DTypeSig false "innerInstant" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "DateTime"))))
(DFunDef false "innerInstant" ((PVar "n") (PVar "k")) (EApp (EApp (EVar "withMs") (EBinOp "+" (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "n")) (EBinOp "-" (ELit (LInt 315537897600)) (ELit (LInt 172800)))) (ELit (LInt 62135596800))) (ELit (LInt 86400)))) (EVar "k")))
(DTypeSig false "mutate" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "mutate" ((PVar "i") (PVar "j") (PVar "s")) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EVar "sliceClamped") (EApp (EApp (EVar "floorMod") (EVar "j")) (ELit (LInt 10)))) (EBinOp "+" (EApp (EApp (EVar "floorMod") (EVar "j")) (ELit (LInt 10))) (ELit (LInt 1)))) (ELit (LString "0Z:T.- +9z")))) (DoLet false false (PVar "p") (EApp (EApp (EVar "floorMod") (EVar "i")) (EApp (EMethodRef "length") (EVar "s")))) (DoExpr (EBinOp "++" (EBinOp "++" (EApp (EApp (EApp (EVar "sliceClamped") (ELit (LInt 0))) (EVar "p")) (EVar "s")) (EVar "c")) (EApp (EApp (EApp (EVar "sliceClamped") (EBinOp "+" (EVar "p") (ELit (LInt 1)))) (EApp (EMethodRef "length") (EVar "s"))) (EVar "s"))))))
(DTypeSig false "agreesWithIso" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "agreesWithIso" ((PVar "s")) (EMatch (EApp (EVar "parseIso") (EVar "s")) (arm (PCon "Some" (PVar "dt")) () (EBinOp "==" (EApp (EVar "parseRfc3339") (EVar "s")) (EApp (EVar "Some") (EVar "dt")))) (arm (PCon "None") () (EVar "True"))))
(DTest false "parseRfc3339 applies a positive offset" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T09:08:09+02:00")))))
(DTest false "parseRfc3339 applies a negative offset" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 12))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T09:08:09-03:00")))))
(DTest false "parseRfc3339 applies the minutes of an offset" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 6))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00+05:30")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 15))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00-03:30")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T00:00:00-00:01")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 6))) (ELit (LInt 11))) (ELit (LInt 59))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00-23:59")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 4))) (ELit (LInt 12))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00+23:59")))))))
(DTest false "parseRfc3339 moves the date back across a day, a month and a year" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 4))) (ELit (LInt 23))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T01:00:00+02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 23))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-01T01:00:00+02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 28))) (ELit (LInt 23))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2023-03-01T01:00:00+02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-01-01T00:30:00+01:00")))))))
(DTest false "parseRfc3339 moves the date forward across a day, a month and a year" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 6))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T23:00:00-02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-02-29T23:00:00-02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 3))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2023-02-28T23:00:00-02:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2023-12-31T23:30:00-01:00")))))))
(DTest false "parseRfc3339 moves the year past the four-digit range at its ends" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "0000-01-01T00:00:00+01:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 10000))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "9999-12-31T23:00:00-02:00")))))))
(DTest false "parseRfc3339 reads -00:00 and +00:00 as UTC" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09-00:00")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+00:00")))))))
(DTest false "parseRfc3339 reads T, t and a space as the separator" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05t07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05 07:08:09Z")))))))
(DTest false "parseRfc3339 reads Z and z as UTC" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09z")))))))
(DTest false "parseRfc3339 reads a fraction of any length into the millisecond" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 500))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.5Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 50))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.05Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 5))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.005Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.123Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.123456789Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.000Z")))))))
(DTest false "parseRfc3339 truncates a fraction and never rounds it up" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 999))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.9999999Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.0009Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.000000000000000000000001Z")))))))
(DTest false "parseRfc3339 applies the offset to a fraction" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 5))) (ELit (LInt 38))) (ELit (LInt 9))) (ELit (LInt 250))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.25+01:30")))))
(DTest false "parseRfc3339 reads a leap day and refuses a day the calendar lacks" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "parseRfc3339") (ELit (LString "2024-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-02-30T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2023-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "1900-02-29T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-04-31T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-00-10T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-01-00T00:00:00Z")))))))
(DTest false "parseRfc3339 refuses a month above 12" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-13-05T07:08:09Z")))))
(DTest false "parseRfc3339 refuses a text with no offset" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09.123")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05")))))))
(DTest false "parseRfc3339 refuses an offset not written hh:mm" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+2:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+0200")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+02")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+02:0")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+02:000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09 +02:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+")))))))
(DTest false "parseRfc3339 refuses an offset out of range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+24:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09-24:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+02:60")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09+99:99")))))))
(DTest false "parseRfc3339 refuses hour 24 and minute 60" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T24:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:60:00Z")))))))
(DTest false "parseRfc3339 refuses a leap second" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2016-12-31T23:59:60Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2016-12-31T23:59:60.5Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2016-12-31T23:59:60+00:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:60Z")))))))
(DTest false "parseRfc3339 refuses an empty fraction" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00.Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00.+01:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T12:00:00,5Z")))))))
(DTest false "parseRfc3339 refuses text around the timestamp" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z\n")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString " 2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "\n2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09ZZ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:09Z+01:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "at 2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "")))))))
(DTest false "parseRfc3339 refuses a year that is not four digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "+2024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "-0044-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "+10000-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "12024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "024-03-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "24-03-05T07:08:09Z")))))))
(DTest false "parseRfc3339 refuses fields that are not padded to two digits" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-3-05T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-5T07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T7:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:8:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08:9Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05T07:08Z")))))))
(DTest false "parseRfc3339 refuses a separator that is not T, t or one space" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05  07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-05_07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "2024-03-0507:08:09Z")))))))
(DTest false "parseRfc3339 refuses digits that are not ASCII" (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseRfc3339") (ELit (LString "２024-03-05T07:08:09Z")))))
(DTest false "parseRfc3339 reads the first and last four-digit years as parseIso does" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "parseIso") (ELit (LString "0000-01-01T00:00:00Z")))) (EApp (EVar "parseRfc3339") (ELit (LString "0000-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "parseIso") (ELit (LString "0001-01-01T00:00:00Z")))) (EApp (EVar "parseRfc3339") (ELit (LString "0001-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "parseIso") (ELit (LString "9999-12-31T23:59:59.999Z")))) (EApp (EVar "parseRfc3339") (ELit (LString "9999-12-31T23:59:59.999Z")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 9999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EVar "parseRfc3339") (ELit (LString "9999-12-31T23:59:59.999Z")))))))
(DProp false "parseRfc3339 inverts formatIso for a year from 0001 to 9999" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "anyInstant") (EVar "n")) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EVar "parseRfc3339") (EApp (EVar "formatIso") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseRfc3339 undoes the offset a timestamp is written with" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "o" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "innerInstant") (EVar "n")) (EVar "k"))) (DoLet false false (PVar "off") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "o")) (ELit (LInt 2879))) (ELit (LInt 1439)))) (DoExpr (EBinOp "==" (EApp (EVar "parseRfc3339") (EApp (EApp (EVar "localText") (EVar "off")) (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DProp false "parseRfc3339 agrees with parseIso where parseIso answers" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "formatIso") (EApp (EApp (EVar "anyInstant") (EVar "n")) (EVar "k")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "parseRfc3339") (EVar "s")) (EApp (EVar "parseIso") (EVar "s"))) (EApp (EVar "agreesWithIso") (EVar "s"))))))
(DProp false "parseRfc3339 agrees with parseIso on a text with one character changed" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int")) (pp "i" (TyCon "Int")) (pp "j" (TyCon "Int"))) (EApp (EVar "agreesWithIso") (EApp (EApp (EApp (EVar "mutate") (EVar "i")) (EVar "j")) (EApp (EVar "formatIso") (EApp (EApp (EVar "anyInstant") (EVar "n")) (EVar "k"))))))
(DTypeSig false "parts" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Components")))))))))
(DFunDef false "parts" ((PVar "y") (PVar "mo") (PVar "d") (PVar "h") (PVar "mi") (PVar "s") (PVar "ms")) (ERecordCreate "Components" ((fa "year" (EVar "y")) (fa "month" (EVar "mo")) (fa "day" (EVar "d")) (fa "hour" (EVar "h")) (fa "minute" (EVar "mi")) (fa "second" (EVar "s")) (fa "millisecond" (EVar "ms")))))
(DTest false "fromComponents builds the date and time its fields name" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EUnOp "-" (ELit (LInt 44)))) (ELit (LInt 3))) (ELit (LInt 15))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 44)))) (ELit (LInt 3))) (ELit (LInt 15))) (ELit (LInt 12))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 12345))) (ELit (LInt 6))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 10))) (ELit (LInt 11))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 12345))) (ELit (LInt 6))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 10))) (ELit (LInt 11))))))))
(DTest false "fromComponents accepts each field at both ends of its range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2000))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2023))) (ELit (LInt 4))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 4))) (ELit (LInt 30))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DTest false "fromComponents refuses a month outside 1 to 12" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 0))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 13))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))))))
(DTest false "fromComponents refuses a day the month does not have" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 0))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 32))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 4))) (ELit (LInt 31))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2023))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 30))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 1900))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 0))))))))
(DTest false "fromComponents refuses a time of day outside its range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 24))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 60))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 60))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1000))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (EUnOp "-" (ELit (LInt 1)))))))))
(DTypeSig false "wide" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Components"))))))))
(DFunDef false "wide" ((PVar "y") (PVar "mo") (PVar "d") (PVar "h") (PVar "mi") (PVar "s")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EBinOp "+" (ELit (LInt 1900)) (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 300))))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "mo")) (ELit (LInt 16))) (ELit (LInt 1)))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "d")) (ELit (LInt 35))) (ELit (LInt 1)))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "h")) (ELit (LInt 28))) (ELit (LInt 2)))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "mi")) (ELit (LInt 64))) (ELit (LInt 2)))) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "s")) (ELit (LInt 64))) (ELit (LInt 2)))) (ELit (LInt 0))))
(DTypeSig false "refLength" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "refLength" (PWild (PLit (LInt 1))) (ELit (LInt 31)))
(DFunDef false "refLength" ((PVar "y") (PLit (LInt 2))) (EIf (EBinOp "||" (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 400))) (ELit (LInt 0))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 4))) (ELit (LInt 0))) (EBinOp "/=" (EApp (EApp (EVar "floorMod") (EVar "y")) (ELit (LInt 100))) (ELit (LInt 0))))) (ELit (LInt 29)) (ELit (LInt 28))))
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
(DTypeSig false "refValid" (TyFun (TyCon "Components") (TyCon "Bool")))
(DFunDef false "refValid" ((PVar "c")) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EFieldAccess (EVar "c") "day") (ELit (LInt 1))) (EBinOp "<=" (EFieldAccess (EVar "c") "day") (EApp (EApp (EVar "refLength") (EFieldAccess (EVar "c") "year")) (EFieldAccess (EVar "c") "month")))) (EBinOp ">=" (EFieldAccess (EVar "c") "hour") (ELit (LInt 0)))) (EBinOp "<" (EFieldAccess (EVar "c") "hour") (ELit (LInt 24)))) (EBinOp ">=" (EFieldAccess (EVar "c") "minute") (ELit (LInt 0)))) (EBinOp "<" (EFieldAccess (EVar "c") "minute") (ELit (LInt 60)))) (EBinOp ">=" (EFieldAccess (EVar "c") "second") (ELit (LInt 0)))) (EBinOp "<" (EFieldAccess (EVar "c") "second") (ELit (LInt 60)))))
(DProp false "fromComponents accepts exactly the fields a calendar and a clock have" ((pp "y" (TyCon "Int")) (pp "mo" (TyCon "Int")) (pp "d" (TyCon "Int")) (pp "h" (TyCon "Int")) (pp "mi" (TyCon "Int")) (pp "s" (TyCon "Int"))) (EBlock (DoLet false false (PVar "c") (EApp (EApp (EApp (EApp (EApp (EApp (EVar "wide") (EVar "y")) (EVar "mo")) (EVar "d")) (EVar "h")) (EVar "mi")) (EVar "s"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "toComponents")) (EApp (EVar "fromComponents") (EVar "c"))) (EIf (EApp (EVar "refValid") (EVar "c")) (EApp (EVar "Some") (EVar "c")) (EVar "None"))))))
(DTest false "fromComponents accepts years from -999999 to 999999 and no others" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EMethodRef "map") (EVar "toComponents")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EMethodRef "map") (EVar "toComponents")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 1000000))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 1000000)))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 4000000000000000000))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EUnOp "-" (ELit (LInt 4000000000000000000)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))))))
(DProp false "fromComponents inverts toComponents" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EVar "fromComponents") (EApp (EVar "toComponents") (EVar "dt"))) (EApp (EVar "Some") (EVar "dt"))))))
(DTest false "toComponents reads all seven fields" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123)))) (EApp (EVar "toComponents") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))))
(DTest false "each accessor reads its own field" (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123)))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2024)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 123)))) (EListLit (EApp (EVar "year") (EVar "dt")) (EApp (EVar "month") (EVar "dt")) (EApp (EVar "day") (EVar "dt")) (EApp (EVar "hour") (EVar "dt")) (EApp (EVar "minute") (EVar "dt")) (EApp (EVar "second") (EVar "dt")) (EApp (EVar "millisecond") (EVar "dt")))))))
(DProp false "the accessors agree with toComponents" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (EApp (EVar "year") (EVar "dt"))) (EApp (EVar "month") (EVar "dt"))) (EApp (EVar "day") (EVar "dt"))) (EApp (EVar "hour") (EVar "dt"))) (EApp (EVar "minute") (EVar "dt"))) (EApp (EVar "second") (EVar "dt"))) (EApp (EVar "millisecond") (EVar "dt"))) (EApp (EVar "toComponents") (EVar "dt"))))))
(DTest false "combine puts a date and a time of day together" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "parts") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))) (EApp (EApp (EMethodRef "map") (EVar "toComponents")) (EApp (EApp (EApp (EDictApp "map2") (EVar "combine")) (EApp (EApp (EApp (EVar "Date.fromYmd") (ELit (LInt 2024))) (ELit (LInt 2))) (ELit (LInt 29)))) (EApp (EApp (EApp (EApp (EVar "TimeOfDay.fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123)))))))
(DTest false "date and timeOfDay read the two halves" (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 2024))) (ELit (LInt 3))) (ELit (LInt 5))) (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LString "2024-03-05")) (ELit (LString "07:08:09.123")))) (ETuple (EApp (EVar "Date.formatIso") (EApp (EVar "date") (EVar "dt"))) (EApp (EVar "TimeOfDay.formatIso") (EApp (EVar "timeOfDay") (EVar "dt"))))))))
(DProp false "combine (date dt) (timeOfDay dt) == dt" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EApp (EVar "sane") (EVar "n"))) (EVar "k"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "combine") (EApp (EVar "date") (EVar "dt"))) (EApp (EVar "timeOfDay") (EVar "dt"))) (EVar "dt")))))
(DProp false "date follows the epoch day and timeOfDay the rest" ((pp "n" (TyCon "Int")) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "dt") (EApp (EApp (EVar "withMs") (EBinOp "%" (EVar "n") (ELit (LInt 3000000000)))) (EVar "k"))) (DoLet false false (PVar "ms") (EApp (EVar "epochMillis") (EVar "dt"))) (DoExpr (EBinOp "==" (EBinOp "+" (EBinOp "*" (EApp (EVar "Date.toEpochDays") (EApp (EVar "date") (EVar "dt"))) (ELit (LInt 86400000))) (EApp (EVar "toMillis") (EApp (EVar "TimeOfDay.sinceMidnight") (EApp (EVar "timeOfDay") (EVar "dt"))))) (EVar "ms")))))
(DTest false "the text forms read and write the first and last supported instants" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+999999-12-31T23:59:59.999Z")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EVar "parseIso") (ELit (LString "+999999-12-31T23:59:59.999Z"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-999999-01-01T00:00:00Z")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EVar "parseIso") (ELit (LString "-999999-01-01T00:00:00Z"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "+1000000-01-01T00:00:00Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "-1000000-12-31T23:59:59Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "+999999999-12-31T23:59:59Z")))))))
(DTest false "arithmetic is exact from the first supported instant to the last" (EBlock (DoLet false false (PVar "first") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (DoLet false false (PVar "last") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "last")) (EApp (EApp (EVar "shift") (EApp (EApp (EVar "durationBetween") (EVar "first")) (EVar "last"))) (EVar "first"))) (EApp (EApp (EVar "expectEqual") (EVar "first")) (EApp (EApp (EVar "shift") (EApp (EApp (EVar "durationBetween") (EVar "last")) (EVar "first"))) (EVar "last"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (ELit (LInt 999999))) (ELit (LInt 12))) (ELit (LInt 31))) (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 998)))) (EApp (EApp (EVar "shift") (EApp (EVar "millis") (EUnOp "-" (ELit (LInt 1))))) (EVar "last"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "at") (EUnOp "-" (ELit (LInt 999999)))) (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1)))) (EApp (EApp (EVar "shift") (EApp (EVar "millis") (ELit (LInt 1)))) (EVar "first"))))))))
