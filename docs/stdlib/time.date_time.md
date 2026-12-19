# time.date_time

A civil date and time in UTC, to the millisecond.

`fromEpochSeconds` and `toEpochSeconds` convert a `DateTime` to and from
Unix time, `formatIso` and `parseIso` to and from ISO 8601 text, and
`parseRfc3339` reads the RFC 3339 timestamps other tools write (an
offset, any fraction). `shift` and `durationBetween` do exact arithmetic
with a `Duration` of `time.duration`, and `weekday` and `dayOfYear` read
the calendar. `now` reads the host clock.

There is no time zone support: every `DateTime` is UTC.

## `DateTime`

```
data DateTime
  = DateTime { year : Int, month : Int, day : Int, hour : Int, minute : Int, second : Int, millisecond : Int }
```

A civil date and time in UTC.

`month` runs from 1 to 12, `day` from 1 to 31 and `millisecond` from 0
to 999. Values compare in field order, which is chronological order for
valid dates.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-datetime)

## `fromEpochSeconds`

```
fromEpochSeconds : Int -> DateTime
fromEpochSeconds secs
```

The UTC date and time at a number of seconds since the Unix epoch, with
`millisecond` 0.

Negative values, before 1970, work too.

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

`millisecond` is ignored, so the count is rounded down to the second.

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

For valid dates, `shift (durationBetween start end) start` is
`end`.

```medaka
> durationBetween (fromEpochSeconds 0) (fromEpochSeconds 90)
Duration 90000
```

## `Weekday`

```
data Weekday
  = Monday
  | Tuesday
  | Wednesday
  | Thursday
  | Friday
  | Saturday
  | Sunday
```

A day of the week, in ISO 8601 order: Monday first, Sunday last.

Instances: `Eq`, `Ord`, `Debug`

## `weekday`

```
weekday : DateTime -> Weekday
weekday dt
```

The day of the week of the date, by the proleptic Gregorian calendar.

The time of day does not matter.

```medaka
> weekday (fromEpochSeconds 0)
Thursday
> weekday (DateTime { year = 2000, month = 2, day = 29, hour = 12, minute = 0, second = 0, millisecond = 0 })
Tuesday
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
> dayOfYear (DateTime { year = 2024, month = 12, day = 31, hour = 0, minute = 0, second = 0, millisecond = 0 })
366
```

## `formatIso`

```
formatIso : DateTime -> String
formatIso dt
```

The date and time in ISO 8601 form, `YYYY-MM-DDThh:mm:ssZ`, or
`YYYY-MM-DDThh:mm:ss.mmmZ` when `millisecond` is not 0.

The fraction, when present, is always three digits. A year from 0 to 9999
is four digits; any other year is written with its sign and at least four
digits. Year 0 is the year before year 1.

```medaka
> formatIso (DateTime { year = 2024, month = 3, day = 5, hour = 7, minute = 8, second = 9, millisecond = 0 })
"2024-03-05T07:08:09Z"
> formatIso (DateTime { year = 2024, month = 3, day = 5, hour = 7, minute = 8, second = 9, millisecond = 50 })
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
> parseIso "2024-03-05T07:08:09.123Z"
Some (DateTime { year = 2024, month = 3, day = 5, hour = 7, minute = 8, second = 9, millisecond = 123 })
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
> parseRfc3339 "2024-03-05T09:08:09+02:00"
Some (DateTime { year = 2024, month = 3, day = 5, hour = 7, minute = 8, second = 9, millisecond = 0 })
> parseRfc3339 "2024-01-01 00:30:00.123456-01:00"
Some (DateTime { year = 2024, month = 1, day = 1, hour = 1, minute = 30, second = 0, millisecond = 123 })
> parseRfc3339 "2024-03-05t07:08:09.5z"
Some (DateTime { year = 2024, month = 3, day = 5, hour = 7, minute = 8, second = 9, millisecond = 500 })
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

