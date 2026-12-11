# time

Durations, a UTC calendar, and the clock.

`Duration` is a span of time in whole milliseconds, built with `millis`,
`seconds`, `minutes`, `hours`, and `days`. `DateTime` is a civil date
and time in UTC, to the millisecond; `fromEpochSeconds` and
`toEpochSeconds` convert to and from Unix time, `formatIso` and
`parseIso` convert to and from ISO 8601 text, `parseRfc3339` reads the
RFC 3339 timestamps other tools write (an offset, any fraction),
`shiftDateTime` and `durationBetween` do exact arithmetic with
durations, and `weekday` and `dayOfYear` read the calendar. There is no
time zone support: every `DateTime` is UTC.

`now`, `nowEpochSeconds`, `nowEpochMillis`, `monotonic`, `elapsedSince`,
and `sleep` read and wait on the host clock. `medaka run`, `medaka repl`,
`medaka test` and a built program read the real clock and really `sleep`. Only
`medaka test --engines eval` and `medaka repl --engine eval` differ: there `sleep`
returns at once without waiting.
The [ENGINES](ENGINES.md) page lists what each way of running a program
does with the clock.

## Durations

### `Duration`

```
data Duration
  = Duration Int
```

A span of time, in whole milliseconds.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-duration), [`Semigroup`](#semigroup-duration), [`Monoid`](#monoid-duration)

### `millis`

```
millis : Int -> Duration
millis n
```

A duration of `n` milliseconds.

```medaka
> toMillis (millis 250)
250
```

### `seconds`

```
seconds : Int -> Duration
seconds n
```

A duration of `n` seconds.

```medaka
> toMillis (seconds 5)
5000
```

### `minutes`

```
minutes : Int -> Duration
minutes n
```

A duration of `n` minutes.

```medaka
> toSeconds (minutes 2)
120
```

### `hours`

```
hours : Int -> Duration
hours n
```

A duration of `n` hours.

```medaka
> toSeconds (hours 1)
3600
```

### `days`

```
days : Int -> Duration
days n
```

A duration of `n` days.

```medaka
> toSeconds (days 1)
86400
```

### `toMillis`

```
toMillis : Duration -> Int
```

The duration in whole milliseconds.

### `toSeconds`

```
toSeconds : Duration -> Int
```

The duration in whole seconds, rounded towards zero.

```medaka
> toSeconds (millis 2500)
2
```

### `toMinutes`

```
toMinutes : Duration -> Int
```

The duration in whole minutes, rounded towards zero.

```medaka
> toMinutes (seconds 150)
2
```

### `toHours`

```
toHours : Duration -> Int
```

The duration in whole hours, rounded towards zero.

```medaka
> toHours (minutes 150)
2
```

### `toDays`

```
toDays : Duration -> Int
```

The duration in whole days, rounded towards zero.

```medaka
> toDays (hours 50)
2
```

### `addDuration`

```
addDuration : Duration -> Duration -> Duration
```

The sum of two durations.

`++` on durations is the same operation.

```medaka
> toMillis (addDuration (seconds 1) (millis 500))
1500
```

### `subDuration`

```
subDuration : Duration -> Duration -> Duration
```

The first duration less the second.

```medaka
> toMillis (subDuration (seconds 2) (millis 500))
1500
```

### `scaleDuration`

```
scaleDuration : Int -> Duration -> Duration
scaleDuration k _
```

The duration multiplied by `k`.

```medaka
> toMillis (scaleDuration 3 (millis 250))
750
```

### `negateDuration`

```
negateDuration : Duration -> Duration
```

The duration with its sign flipped.

```medaka
> toMillis (negateDuration (seconds 2))
-2000
```

## Dates and times

### `DateTime`

```
data DateTime
  = DateTime { year : Int, month : Int, day : Int, hour : Int, minute : Int, second : Int, millisecond : Int }
```

A civil date and time in UTC.

`month` runs from 1 to 12, `day` from 1 to 31 and `millisecond` from 0
to 999. Values compare in field order, which is chronological order for
valid dates.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-datetime)

### `fromEpochSeconds`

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

### `toEpochSeconds`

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

### `shiftDateTime`

```
shiftDateTime : Duration -> DateTime -> DateTime
shiftDateTime d dt
```

The date and time a duration later, or earlier when the duration is
negative.

Exact to the millisecond, across month, year and leap-day boundaries.

```medaka
> formatIso (shiftDateTime (millis 1500) (fromEpochSeconds 0))
"1970-01-01T00:00:01.500Z"
> formatIso (shiftDateTime (days (0 - 1)) (fromEpochSeconds 0))
"1969-12-31T00:00:00Z"
```

### `durationBetween`

```
durationBetween : DateTime -> DateTime -> Duration
durationBetween start end
```

The duration from `start` to `end`, negative when `end` is earlier.

For valid dates, `shiftDateTime (durationBetween start end) start` is
`end`.

```medaka
> durationBetween (fromEpochSeconds 0) (fromEpochSeconds 90)
Duration 90000
```

### `Weekday`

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

### `weekday`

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

### `dayOfYear`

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

### `formatIso`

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

### `parseIso`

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

### `parseRfc3339`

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

## The clock

### `now`

```
now : Unit -> <Clock> Float
now u
```

The current wall-clock time in seconds since the Unix epoch.

### `nowEpochSeconds`

```
nowEpochSeconds : Unit -> <Clock> Int
nowEpochSeconds u
```

The current wall-clock time in whole seconds since the Unix epoch.

### `nowEpochMillis`

```
nowEpochMillis : Unit -> <Clock> Int
nowEpochMillis u
```

The current wall-clock time in whole milliseconds since the Unix epoch.

### `nowDateTime`

```
nowDateTime : Unit -> <Clock> DateTime
nowDateTime u
```

The current UTC date and time, to the second: `millisecond` is 0.

### `monotonic`

```
monotonic : Unit -> <Clock> Float
monotonic u
```

A reading of the monotonic clock, in seconds.

The monotonic clock is unaffected by adjustments to the wall clock, so
two readings measure an interval. See `elapsedSince`.

### `elapsedSince`

```
elapsedSince : Float -> <Clock> Float
elapsedSince start
```

The seconds elapsed since an earlier `monotonic` reading.

Time a computation with `let t0 = monotonic ()`, the computation, then
`elapsedSince t0`.

### `sleep`

```
sleep : Duration -> <Clock> Unit
sleep d
```

Pauses the program for a duration.

`sleep (seconds 5)` and `sleep (millis 5)` say their unit.

## Instances

### `Display Duration`

```
impl Display Duration
```

`display` renders a duration as its millisecond count with an `"ms"`
suffix.

### `Display DateTime`

```
impl Display DateTime
```

`display` renders a date and time in ISO 8601 form, like `formatIso`.

### `Semigroup Duration`

```
impl Semigroup Duration
```

`++` on durations is `addDuration`.

### `Monoid Duration`

```
impl Monoid Duration
```

The zero duration.

