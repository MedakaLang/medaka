# time.date_time

A date and time in UTC, to the millisecond.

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
`time.duration`, and `weekday` and `dayOfYear` read the calendar. `now`
reads the host clock.

There is no time zone support: every `DateTime` is UTC.

## `Components`

```
data Components
  = Components { year : Int, month : Int, day : Int, hour : Int, minute : Int, second : Int, millisecond : Int }
```

The calendar fields of a date and time.

This is the plain record a `DateTime` is built from and read back into.
Any seven `Int`s make a `Components`; `fromComponents` decides whether
they name a date and time.

Instances: `Eq`, `Debug`

## `DateTime`

```
data DateTime  -- abstract: the constructors are not exported
```

A date and time in UTC, to the millisecond.

Every value is a date of the proleptic Gregorian calendar, in a year from
-999999 to 999999, and a time of day from 00:00:00.000 to 23:59:59.999.
Values compare in chronological order.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-datetime)

## `combine`

```
combine : Date -> TimeOfDay -> DateTime
combine d t
```

The date and time at a time of day on a date.

```medaka
> map formatIso (map2 combine (Date.fromYmd 2024 2 29) (TimeOfDay.fromHms 7 8 9))
Some "2024-02-29T07:08:09Z"
```

## `date`

```
date : DateTime -> Date
date dt
```

The date of a date and time.

```medaka
> Date.formatIso (date (fromEpochSeconds 1000000000))
"2001-09-09"
```

## `timeOfDay`

```
timeOfDay : DateTime -> TimeOfDay
timeOfDay dt
```

The time of day of a date and time.

```medaka
> TimeOfDay.formatIso (timeOfDay (fromEpochSeconds 1000000000))
"01:46:40"
```

## `fromComponents`

```
fromComponents : Components -> Option DateTime
fromComponents c
```

The date and time with these calendar fields, or `None` when they name
none.

`month` must be from 1 to 12, `day` a day that month has in that year,
`hour` from 0 to 23, `minute` and `second` from 0 to 59 and `millisecond`
from 0 to 999. Leap years follow the proleptic Gregorian calendar, and
year 0 is the year before year 1. A year outside -999999 to 999999 is
`None` too.

```medaka
> map formatIso (fromComponents (Components { year = 2024, month = 2, day = 29, hour = 7, minute = 8, second = 9, millisecond = 0 }))
Some "2024-02-29T07:08:09Z"
> fromComponents (Components { year = 2023, month = 2, day = 29, hour = 7, minute = 8, second = 9, millisecond = 0 })
None
> fromComponents (Components { year = 2024, month = 3, day = 5, hour = 24, minute = 0, second = 0, millisecond = 0 })
None
```

## `toComponents`

```
toComponents : DateTime -> Components
toComponents dt
```

The calendar fields of a date and time.

`fromComponents (toComponents dt)` is `Some dt`.

```medaka
> toComponents (fromEpochSeconds 1000000000)
Components { year = 2001, month = 9, day = 9, hour = 1, minute = 46, second = 40, millisecond = 0 }
```

## `year`

```
year : DateTime -> Int
year dt
```

The year of the date. Year 0 is the year before year 1.

```medaka
> year (fromEpochSeconds 1000000000)
2001
```

## `month`

```
month : DateTime -> Int
month dt
```

The month of the date, from 1 for January to 12.

```medaka
> month (fromEpochSeconds 1000000000)
9
```

## `day`

```
day : DateTime -> Int
day dt
```

The day of the month, from 1.

```medaka
> day (fromEpochSeconds 1000000000)
9
```

## `hour`

```
hour : DateTime -> Int
hour dt
```

The hour of the day, from 0 to 23.

```medaka
> hour (fromEpochSeconds 1000000000)
1
```

## `minute`

```
minute : DateTime -> Int
minute dt
```

The minute of the hour, from 0 to 59.

```medaka
> minute (fromEpochSeconds 1000000000)
46
```

## `second`

```
second : DateTime -> Int
second dt
```

The second of the minute, from 0 to 59.

```medaka
> second (fromEpochSeconds 1000000000)
40
```

## `millisecond`

```
millisecond : DateTime -> Int
millisecond dt
```

The millisecond of the second, from 0 to 999.

```medaka
> millisecond (shift (millis 1500) (fromEpochSeconds 0))
500
```

## `fromEpochSeconds`

```
fromEpochSeconds : Int -> DateTime
fromEpochSeconds secs
```

The UTC date and time at a number of seconds since the Unix epoch, with
`millisecond` 0.

Negative values, before 1970, work too. Panics when the date is outside
the years -999999 to 999999.

```medaka
> formatIso (fromEpochSeconds 0)
"1970-01-01T00:00:00Z"
> formatIso (fromEpochSeconds 1000000000)
"2001-09-09T01:46:40Z"
```

## `toEpochSeconds`

```
toEpochSeconds : DateTime -> Int
toEpochSeconds dt
```

The number of whole seconds since the Unix epoch at a UTC date and time.
The inverse of `fromEpochSeconds`.

The millisecond is ignored, so the count is rounded down to the second.

```medaka
> toEpochSeconds (fromEpochSeconds 1000000000)
1000000000
```

## `shift`

```
shift : Duration -> DateTime -> DateTime
shift d dt
```

The date and time a duration later, or earlier when the duration is
negative.

Exact to the millisecond, across month, year and leap-day boundaries.
Panics when the result is outside the years -999999 to 999999.

```medaka
> formatIso (shift (millis 1500) (fromEpochSeconds 0))
"1970-01-01T00:00:01.500Z"
> formatIso (shift (days (0 - 1)) (fromEpochSeconds 0))
"1969-12-31T00:00:00Z"
```

## `durationBetween`

```
durationBetween : DateTime -> DateTime -> Duration
durationBetween start end
```

The duration from `start` to `end`, negative when `end` is earlier.

`shift (durationBetween start end) start` is `end`.

```medaka
> durationBetween (fromEpochSeconds 0) (fromEpochSeconds 90)
Duration 90000
```

## `weekday`

```
weekday : DateTime -> Weekday
weekday dt
```

The day of the week of the date, by the proleptic Gregorian calendar.

The time of day does not matter. `Weekday` is a type of `time.date`.

```medaka
> weekday (fromEpochSeconds 0)
Thursday
> map weekday (parseIso "2000-02-29T12:00:00Z")
Some Tuesday
```

## `dayOfYear`

```
dayOfYear : DateTime -> Int
dayOfYear dt
```

The day of the year of the date, from 1 for January 1st to 365, or 366
on December 31st of a leap year.

```medaka
> dayOfYear (fromEpochSeconds 0)
1
> map dayOfYear (parseIso "2024-12-31T00:00:00Z")
Some 366
```

## `formatIso`

```
formatIso : DateTime -> String
formatIso dt
```

The date and time in ISO 8601 form, `YYYY-MM-DDThh:mm:ssZ`, or
`YYYY-MM-DDThh:mm:ss.mmmZ` when the millisecond is not 0.

The fraction, when present, is always three digits. A year from 0 to 9999
is four digits; any other year is written with its sign and at least four
digits. Year 0 is the year before year 1.

```medaka
> formatIso (fromEpochSeconds 1709622489)
"2024-03-05T07:08:09Z"
> formatIso (shift (millis 50) (fromEpochSeconds 1709622489))
"2024-03-05T07:08:09.050Z"
> formatIso (fromEpochSeconds (0 - 63555753600))
"-0044-01-01T00:00:00Z"
> formatIso (fromEpochSeconds 253402300800)
"+10000-01-01T00:00:00Z"
```

## `parseIso`

```
parseIso : String -> Option DateTime
parseIso s
```

The date and time written in ISO 8601 form, `YYYY-MM-DDThh:mm:ssZ` or
`YYYY-MM-DDThh:mm:ss.mmmZ`, or `None`.

Exactly the form `formatIso` produces is accepted, and nothing else: no
other time zone, no missing zero padding, no lowercase `'t'` or `'z'`, no
extra trailing characters, a sign on the year only where the year is
below 0 or above 9999, and a fraction of a second only as three
digits that are not all zero. A day the month does not have is refused,
with leap years by the proleptic Gregorian calendar.

```medaka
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
None
```

## `parseRfc3339`

```
parseRfc3339 : String -> Option DateTime
parseRfc3339 s
```

The instant written in an RFC 3339 timestamp, as a UTC date and time, or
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

```medaka
> map formatIso (parseRfc3339 "2024-03-05T09:08:09+02:00")
Some "2024-03-05T07:08:09Z"
> map formatIso (parseRfc3339 "2024-01-01 00:30:00.123456-01:00")
Some "2024-01-01T01:30:00.123Z"
> map formatIso (parseRfc3339 "2024-03-05t07:08:09.5z")
Some "2024-03-05T07:08:09.500Z"
> parseRfc3339 "2024-03-05T07:08:09"
None
> parseRfc3339 "2016-12-31T23:59:60Z"
None
```

## `now`

```
now : Unit -> <Clock> DateTime
now u
```

The current UTC date and time, to the second: `millisecond` is 0.

## Instances

### `Display DateTime`

```
impl Display DateTime
```

`display` renders a date and time in ISO 8601 form, like `formatIso`.

