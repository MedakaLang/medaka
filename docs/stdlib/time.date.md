# time.date

A calendar date, with no time of day.

Import it in either form:

```
import time.date                   -- Date.parseIso
import time.date.{Date, parseIso}  -- parseIso
```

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

The module `time.date_time` puts a date and a time of day together.

## `Date`

```
data Date  -- abstract: the constructors are not exported
```

A calendar date.

Dates compare in chronological order.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-date)

[Source of `Date`](../../stdlib/time/date.mdk#L29)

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

[Source of `Weekday`](../../stdlib/time/date.mdk#L36)

## `isLeapYear`

```
isLeapYear : Int -> Bool
isLeapYear y
```

Whether a year is a leap year of the proleptic Gregorian calendar.

```medaka
> isLeapYear 2024
True
> isLeapYear 1900
False
> isLeapYear 2000
True
```

[Source of `isLeapYear`](../../stdlib/time/date.mdk#L92)

## `fromYmd`

```
fromYmd : Int -> Int -> Int -> Option Date
fromYmd y m d
```

Types: [`Option`](core.md#option)

The date with this year, month and day, or `None` when there is none.

The month must be from 1 to 12 and the day a day that month has in that
year. A year outside -999999 to 999999 is `None` too.

```medaka
> map formatIso (fromYmd 2024 2 29)
Some "2024-02-29"
> fromYmd 2023 2 29
None
> fromYmd 2024 13 1
None
```

[Source of `fromYmd`](../../stdlib/time/date.mdk#L114)

## `year`

```
year : Date -> Int
year d
```

The year of the date. Year 0 is the year before year 1.

```medaka
> year (fromEpochDays 0)
1970
```

[Source of `year`](../../stdlib/time/date.mdk#L131)

## `month`

```
month : Date -> Int
month d
```

The month of the date, from 1 for January to 12.

```medaka
> month (fromEpochDays 31)
2
```

[Source of `month`](../../stdlib/time/date.mdk#L139)

## `day`

```
day : Date -> Int
day d
```

The day of the month, from 1.

```medaka
> day (fromEpochDays 31)
1
```

[Source of `day`](../../stdlib/time/date.mdk#L147)

## `fromEpochDays`

```
fromEpochDays : Int -> Date
fromEpochDays n
```

The date a number of days after 1970-01-01, or before it when the
number is negative.

Panics when the date is outside the years -999999 to 999999.

```medaka
> formatIso (fromEpochDays 0)
"1970-01-01"
> formatIso (fromEpochDays 19782)
"2024-02-29"
> formatIso (fromEpochDays (0 - 1))
"1969-12-31"
```

[Source of `fromEpochDays`](../../stdlib/time/date.mdk#L168)

## `toEpochDays`

```
toEpochDays : Date -> Int
toEpochDays d
```

The number of days from 1970-01-01 to the date, negative before it. The
inverse of `fromEpochDays`.

```medaka
> map toEpochDays (fromYmd 2024 2 29)
Some 19782
```

[Source of `toEpochDays`](../../stdlib/time/date.mdk#L181)

## `addDays`

```
addDays : Int -> Date -> Date
addDays n d
```

The date a number of days later, or earlier when the number is
negative.

Panics when the result is outside the years -999999 to 999999.

```medaka
> map (d => formatIso (addDays 1 d)) (fromYmd 2024 2 28)
Some "2024-02-29"
> map (d => formatIso (addDays (0 - 1) d)) (fromYmd 2024 1 1)
Some "2023-12-31"
```

[Source of `addDays`](../../stdlib/time/date.mdk#L194)

## `addMonths`

```
addMonths : Int -> Date -> Date
addMonths n d
```

The date a number of months later, or earlier when the number is
negative.

The day of the month stays the same when the new month has it, and is
otherwise the new month's last day: January 31st plus one month is
February 28th, or February 29th in a leap year.
Panics when the result is outside the years -999999 to 999999.

```medaka
> map (d => formatIso (addMonths 1 d)) (fromYmd 2024 1 31)
Some "2024-02-29"
> map (d => formatIso (addMonths (-2) d)) (fromYmd 2024 1 15)
Some "2023-11-15"
```

[Source of `addMonths`](../../stdlib/time/date.mdk#L219)

## `addYears`

```
addYears : Int -> Date -> Date
addYears n d
```

The date a number of years later, or earlier when the number is
negative.

February 29th becomes February 28th in a year that is not a leap year,
and every other date keeps its month and day. `addYears n` is
`addMonths (12 * n)`.
Panics when the result is outside the years -999999 to 999999.

```medaka
> map (d => formatIso (addYears 1 d)) (fromYmd 2024 2 29)
Some "2025-02-28"
> map (d => formatIso (addYears 4 d)) (fromYmd 2024 2 29)
Some "2028-02-29"
```

[Source of `addYears`](../../stdlib/time/date.mdk#L241)

## `daysBetween`

```
daysBetween : Date -> Date -> Int
daysBetween start end
```

The number of days from `start` to `end`, negative when `end` is
earlier.

`addDays (daysBetween start end) start` is `end`.

```medaka
> daysBetween (fromEpochDays 0) (fromEpochDays 365)
365
```

[Source of `daysBetween`](../../stdlib/time/date.mdk#L256)

## `weekday`

```
weekday : Date -> Weekday
weekday d
```

Types: [`Weekday`](#weekday)

The day of the week of the date.

```medaka
> weekday (fromEpochDays 0)
Thursday
> map weekday (fromYmd 2000 2 29)
Some Tuesday
```

[Source of `weekday`](../../stdlib/time/date.mdk#L266)

## `dayOfYear`

```
dayOfYear : Date -> Int
dayOfYear d
```

The day of the year of the date, from 1 for January 1st to 365, or 366
on December 31st of a leap year.

```medaka
> dayOfYear (fromEpochDays 0)
1
> map dayOfYear (fromYmd 2024 12 31)
Some 366
```

[Source of `dayOfYear`](../../stdlib/time/date.mdk#L284)

## `daysInMonth`

```
daysInMonth : Date -> Int
daysInMonth d
```

The number of days in the date's month, from 28 to 31.

```medaka
> map daysInMonth (fromYmd 2024 2 1)
Some 29
> map daysInMonth (fromYmd 2023 2 1)
Some 28
```

[Source of `daysInMonth`](../../stdlib/time/date.mdk#L294)

## `formatIso`

```
formatIso : Date -> String
formatIso d
```

The date in ISO 8601 form, `YYYY-MM-DD`.

A year from 0 to 9999 is four digits; any other year is written with its
sign and at least four digits.

```medaka
> map formatIso (fromYmd 2024 3 5)
Some "2024-03-05"
> map formatIso (fromYmd (0 - 44) 3 15)
Some "-0044-03-15"
> map formatIso (fromYmd 12345 1 1)
Some "+12345-01-01"
```

[Source of `formatIso`](../../stdlib/time/date.mdk#L320)

## `parseIso`

```
parseIso : String -> Option Date
parseIso s
```

Types: [`Option`](core.md#option)

The date written in ISO 8601 form, `YYYY-MM-DD`, or `None`.

Exactly the form `formatIso` produces is accepted, and nothing else: no
missing zero padding, no text around the date, and a sign on the year
only where the year is below 0 or above 9999. A day the month does not
have is refused.

```medaka
> map toEpochDays (parseIso "1970-01-02")
Some 1
> parseIso "2023-02-29"
None
> parseIso "2024-3-5"
None
> parseIso "+2024-03-05"
None
```

[Source of `parseIso`](../../stdlib/time/date.mdk#L343)

## `today`

```
today : Unit -> <Clock> Date
today u
```

Today's date in UTC.

```medaka
import time.date.{addDays, formatIso, today}

main = println "due on \{formatIso (addDays 14 (today ()))}"
```

[Source of `today`](../../stdlib/time/date.mdk#L367)

## Instances

### `Display Date`

```
impl Display Date
```

Types: [`Display`](core.md#display)

`display` renders a date in ISO 8601 form, like `formatIso`.

[Source of `Display Date`](../../stdlib/time/date.mdk#L357)

