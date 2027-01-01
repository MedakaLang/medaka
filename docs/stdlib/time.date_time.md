# time.date_time

A date and time in UTC, to the millisecond.

Import it in either form:

```
import time.date_time                       -- DateTime.parseIso
import time.date_time.{DateTime, parseIso}  -- parseIso
```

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
There are no named time zones.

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

[Source of `Components`](../../stdlib/time/date_time.mdk#L40)

## `DateTime`

```
data DateTime  -- abstract: the constructors are not exported
```

A date and time in UTC, to the millisecond.

Every value is a date of the proleptic Gregorian calendar, in a year from
-999999 to 999999, and a time of day from 00:00:00.000 to 23:59:59.999.
Values compare in chronological order.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-datetime)

[Source of `DateTime`](../../stdlib/time/date_time.mdk#L55)

## `combine`

```
combine : Date -> TimeOfDay -> DateTime
combine d t
```

Types: [`Date`](time.date.md#date), [`TimeOfDay`](time.time_of_day.md#timeofday)

The date and time at a time of day on a date.

```medaka
> map formatIso (map2 combine (Date.fromYmd 2024 2 29) (TimeOfDay.fromHms 7 8 9))
Some "2024-02-29T07:08:09Z"
```

[Source of `combine`](../../stdlib/time/date_time.mdk#L64)

## `date`

```
date : DateTime -> Date
date dt
```

Types: [`Date`](time.date.md#date)

The date of a date and time.

```medaka
> Date.formatIso (date (fromEpochSeconds 1000000000))
"2001-09-09"
```

[Source of `date`](../../stdlib/time/date_time.mdk#L72)

## `timeOfDay`

```
timeOfDay : DateTime -> TimeOfDay
timeOfDay dt
```

Types: [`TimeOfDay`](time.time_of_day.md#timeofday)

The time of day of a date and time.

```medaka
> TimeOfDay.formatIso (timeOfDay (fromEpochSeconds 1000000000))
"01:46:40"
```

[Source of `timeOfDay`](../../stdlib/time/date_time.mdk#L80)

## `fromComponents`

```
fromComponents : Components -> Option DateTime
fromComponents c
```

Types: [`Components`](#components), [`Option`](core.md#option)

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

[Source of `fromComponents`](../../stdlib/time/date_time.mdk#L99)

## `toComponents`

```
toComponents : DateTime -> Components
toComponents dt
```

Types: [`Components`](#components)

The calendar fields of a date and time.

`fromComponents (toComponents dt)` is `Some dt`.

```medaka
> toComponents (fromEpochSeconds 1000000000)
Components { year = 2001, month = 9, day = 9, hour = 1, minute = 46, second = 40, millisecond = 0 }
```

[Source of `toComponents`](../../stdlib/time/date_time.mdk#L112)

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

[Source of `year`](../../stdlib/time/date_time.mdk#L128)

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

[Source of `month`](../../stdlib/time/date_time.mdk#L136)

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

[Source of `day`](../../stdlib/time/date_time.mdk#L144)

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

[Source of `hour`](../../stdlib/time/date_time.mdk#L152)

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

[Source of `minute`](../../stdlib/time/date_time.mdk#L160)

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

[Source of `second`](../../stdlib/time/date_time.mdk#L168)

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

[Source of `millisecond`](../../stdlib/time/date_time.mdk#L176)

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

[Source of `fromEpochSeconds`](../../stdlib/time/date_time.mdk#L202)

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

[Source of `toEpochSeconds`](../../stdlib/time/date_time.mdk#L224)

## `shift`

```
shift : Duration -> DateTime -> DateTime
shift d dt
```

Types: [`Duration`](time.duration.md#duration)

The date and time a duration later, or earlier when the duration is
negative.

Exact to the millisecond, across month, year and leap-day boundaries: a
part of the duration finer than a millisecond is dropped.
Panics when the result is outside the years -999999 to 999999.

```medaka
> formatIso (shift (millis 1500) (fromEpochSeconds 0))
"1970-01-01T00:00:01.500Z"
> formatIso (shift (days (0 - 1)) (fromEpochSeconds 0))
"1969-12-31T00:00:00Z"
```

[Source of `shift`](../../stdlib/time/date_time.mdk#L251)

## `durationBetween`

```
durationBetween : DateTime -> DateTime -> Duration
durationBetween start end
```

Types: [`Duration`](time.duration.md#duration)

The duration from `start` to `end`, negative when `end` is earlier.

`shift (durationBetween start end) start` is `end`.

```medaka
> toMillis (durationBetween (fromEpochSeconds 0) (fromEpochSeconds 90))
90000
```

[Source of `durationBetween`](../../stdlib/time/date_time.mdk#L261)

## `addMonths`

```
addMonths : Int -> DateTime -> DateTime
addMonths n dt
```

The date and time a number of months later, or earlier when the number
is negative.

The time of day stays the same, and the date moves as `addMonths` of
`time.date` moves it: the day of the month stays the same when the new
month has it, and is otherwise the new month's last day.
Panics when the result is outside the years -999999 to 999999.

```medaka
> map (dt => formatIso (addMonths 1 dt)) (parseIso "2024-01-31T07:08:09Z")
Some "2024-02-29T07:08:09Z"
```

[Source of `addMonths`](../../stdlib/time/date_time.mdk#L275)

## `addYears`

```
addYears : Int -> DateTime -> DateTime
addYears n dt
```

The date and time a number of years later, or earlier when the number
is negative.

The time of day stays the same, and February 29th becomes February 28th
in a year that is not a leap year. `addYears n` is `addMonths (12 * n)`.
Panics when the result is outside the years -999999 to 999999.

```medaka
> map (dt => formatIso (addYears 1 dt)) (parseIso "2024-02-29T07:08:09Z")
Some "2025-02-28T07:08:09Z"
```

[Source of `addYears`](../../stdlib/time/date_time.mdk#L288)

## `weekday`

```
weekday : DateTime -> Weekday
weekday dt
```

Types: [`Weekday`](time.date.md#weekday)

The day of the week of the date, by the proleptic Gregorian calendar.

The time of day does not matter. `Weekday` is a type of `time.date`.

```medaka
> weekday (fromEpochSeconds 0)
Thursday
> map weekday (parseIso "2000-02-29T12:00:00Z")
Some Tuesday
```

[Source of `weekday`](../../stdlib/time/date_time.mdk#L300)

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

[Source of `dayOfYear`](../../stdlib/time/date_time.mdk#L311)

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

[Source of `formatIso`](../../stdlib/time/date_time.mdk#L330)

## `parseIso`

```
parseIso : String -> Option DateTime
parseIso s
```

Types: [`Option`](core.md#option)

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

[Source of `parseIso`](../../stdlib/time/date_time.mdk#L390)

## `parseRfc3339`

```
parseRfc3339 : String -> Option DateTime
parseRfc3339 s
```

Types: [`Option`](core.md#option)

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

[Source of `parseRfc3339`](../../stdlib/time/date_time.mdk#L466)

## `parseRfc3339WithOffset`

```
parseRfc3339WithOffset : String -> Option (DateTime, Offset)
parseRfc3339WithOffset s
```

Types: [`Option`](core.md#option), [`Offset`](time.offset.md#offset)

The instant written in an RFC 3339 timestamp, with the offset the text
gave it, or `None`.

The text is read as `parseRfc3339` reads it, and the date and time is
the same instant in UTC. The offset is the one written; `Z`, `+00:00`
and `-00:00` are all `Offset.utc`.

```medaka
> map (p => (formatIso (fst p), display (snd p))) (parseRfc3339WithOffset "2024-03-05T09:08:09+02:00")
Some ("2024-03-05T07:08:09Z", "+02:00")
> map (p => display (snd p)) (parseRfc3339WithOffset "2024-03-05T07:08:09Z")
Some "Z"
> map fst (parseRfc3339WithOffset "2024-03-05T07:08:09")
None
```

[Source of `parseRfc3339WithOffset`](../../stdlib/time/date_time.mdk#L483)

## `formatRfc3339`

```
formatRfc3339 : Offset -> DateTime -> String
formatRfc3339 off dt
```

Types: [`Offset`](time.offset.md#offset)

The date and time in RFC 3339 form, as a clock at an offset from UTC
shows it.

The text is the local date and time followed by the offset: `Z` for
`Offset.utc`, and otherwise a sign and `hh:mm`. `parseRfc3339` reads it
back to the same `DateTime`. The fraction of a second is as `formatIso`
writes it. RFC 3339 has the years 0000 to 9999 only; another year is
written as `formatIso` writes it. Panics when the local date is outside
the years -999999 to 999999.

```medaka
> formatRfc3339 Offset.utc (fromEpochSeconds 1709622489)
"2024-03-05T07:08:09Z"
> map (o => formatRfc3339 o (fromEpochSeconds 1709622489)) (Offset.fromMinutes 120)
Some "2024-03-05T09:08:09+02:00"
> map (o => formatRfc3339 o (fromEpochSeconds 0)) (Offset.fromMinutes (0 - 330))
Some "1969-12-31T18:30:00-05:30"
```

[Source of `formatRfc3339`](../../stdlib/time/date_time.mdk#L526)

## `toComponentsAt`

```
toComponentsAt : Offset -> DateTime -> Components
toComponentsAt off dt
```

Types: [`Offset`](time.offset.md#offset), [`Components`](#components)

The calendar fields a clock at an offset from UTC shows at a date and
time.

Panics when the local date is outside the years -999999 to 999999.

```medaka
> map (o => toComponentsAt o (fromEpochSeconds 0)) (Offset.fromMinutes 60)
Some (Components { year = 1970, month = 1, day = 1, hour = 1, minute = 0, second = 0, millisecond = 0 })
```

[Source of `toComponentsAt`](../../stdlib/time/date_time.mdk#L539)

## `fromComponentsAt`

```
fromComponentsAt : Offset -> Components -> Option DateTime
fromComponentsAt off c
```

Types: [`Offset`](time.offset.md#offset), [`Components`](#components), [`Option`](core.md#option)

The date and time at which a clock at an offset from UTC shows these
calendar fields, or `None`.

The fields are checked as `fromComponents` checks them. The result is
also `None` when the instant in UTC is outside the years -999999 to
999999. `toComponentsAt` is the inverse.

```medaka
> map formatIso (flatMap (o => fromComponentsAt o (Components { year = 2024, month = 3, day = 5, hour = 9, minute = 8, second = 9, millisecond = 0 })) (Offset.fromMinutes 120))
Some "2024-03-05T07:08:09Z"
```

[Source of `fromComponentsAt`](../../stdlib/time/date_time.mdk#L575)

## `formatHttp`

```
formatHttp : DateTime -> String
formatHttp dt
```

The date and time in the form HTTP headers use,
`Sun, 06 Nov 1994 08:49:37 GMT`.

This is the IMF-fixdate of RFC 9110, the form of the Date, Last-Modified
and Expires headers. The millisecond is dropped. The
form has the years 0000 to 9999 only; another year is written with more
digits or a sign.

```medaka
> formatHttp (fromEpochSeconds 784111777)
"Sun, 06 Nov 1994 08:49:37 GMT"
> formatHttp (fromEpochSeconds 0)
"Thu, 01 Jan 1970 00:00:00 GMT"
```

[Source of `formatHttp`](../../stdlib/time/date_time.mdk#L618)

## `parseHttp`

```
parseHttp : String -> Option DateTime
parseHttp s
```

Types: [`Option`](core.md#option)

The date and time written in an HTTP header, or `None`.

The three forms RFC 9110 requires a recipient to accept are read:
`Sun, 06 Nov 1994 08:49:37 GMT`, the obsolete
`Sunday, 06-Nov-94 08:49:37 GMT` and the obsolete
`Sun Nov  6 08:49:37 1994`, whose day of the month is padded with a
space. All three are UTC.

Names are read in the case shown. The day name must be one of the seven
but is not compared with the date. A two-digit year from 70 to 99 is in
the 1900s, and one from 00 to 69 in the 2000s. A date the calendar does
not have, a leap second and text around the date are `None`.

```medaka
> map formatIso (parseHttp "Sun, 06 Nov 1994 08:49:37 GMT")
Some "1994-11-06T08:49:37Z"
> map formatIso (parseHttp "Sunday, 06-Nov-94 08:49:37 GMT")
Some "1994-11-06T08:49:37Z"
> map formatIso (parseHttp "Sun Nov  6 08:49:37 1994")
Some "1994-11-06T08:49:37Z"
> parseHttp "Sun, 06 Nov 1994 08:49:37 UTC"
None
```

[Source of `parseHttp`](../../stdlib/time/date_time.mdk#L716)

## `now`

```
now : Unit -> <Clock> DateTime
now u
```

The current UTC date and time, to the second: `millisecond` is 0.

```medaka
import time.date_time.{formatIso, now}

main = println "started at \{formatIso (now ())}"
```

[Source of `now`](../../stdlib/time/date_time.mdk#L732)

## Instances

### `Display DateTime`

```
impl Display DateTime
```

Types: [`Display`](core.md#display)

`display` renders a date and time in ISO 8601 form, like `formatIso`.

[Source of `Display DateTime`](../../stdlib/time/date_time.mdk#L722)

