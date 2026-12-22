# time.time_of_day

A time of day, to the millisecond, with no date.

A `TimeOfDay` is always a time a clock shows, from 00:00:00.000 to
23:59:59.999. `fromHms` and `fromHmsMilli` build one and answer `None`
for a field out of range; `hour`, `minute`, `second` and `millisecond`
read it back. `midnight` is the first time of the day, and
`sinceMidnight` is the `Duration` of `time.duration` since it.
`formatIso` and `parseIso` convert to and from ISO 8601 text.

The module `time.date_time` puts a date and a time of day together.

## `TimeOfDay`

```
data TimeOfDay  -- abstract: the constructors are not exported
```

A time of day, to the millisecond.

Times compare from midnight onward. There is no second 60: a leap second
is not a `TimeOfDay`.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-timeofday)

## `fromHms`

```
fromHms : Int -> Int -> Int -> Option TimeOfDay
fromHms h m s
```

The time of day at this hour, minute and second, or `None` when a field
is out of range.

The hour must be from 0 to 23, and the minute and second from 0 to 59.

```medaka
> map formatIso (fromHms 7 8 9)
Some "07:08:09"
> fromHms 24 0 0
None
```

## `fromHmsMilli`

```
fromHmsMilli : Int -> Int -> Int -> Int -> Option TimeOfDay
fromHmsMilli h m s ms
```

The time of day at this hour, minute, second and millisecond, or `None`
when a field is out of range.

The hour must be from 0 to 23, the minute and second from 0 to 59 and the
millisecond from 0 to 999.

```medaka
> map formatIso (fromHmsMilli 7 8 9 50)
Some "07:08:09.050"
> fromHmsMilli 7 8 9 1000
None
```

## `midnight`

```
midnight : TimeOfDay
```

The first time of the day, 00:00:00.

```medaka
> formatIso midnight
"00:00:00"
```

## `hour`

```
hour : TimeOfDay -> Int
hour t
```

The hour of the day, from 0 to 23.

```medaka
> map hour (fromHms 7 8 9)
Some 7
```

## `minute`

```
minute : TimeOfDay -> Int
minute t
```

The minute of the hour, from 0 to 59.

```medaka
> map minute (fromHms 7 8 9)
Some 8
```

## `second`

```
second : TimeOfDay -> Int
second t
```

The second of the minute, from 0 to 59.

```medaka
> map second (fromHms 7 8 9)
Some 9
```

## `millisecond`

```
millisecond : TimeOfDay -> Int
millisecond t
```

The millisecond of the second, from 0 to 999.

```medaka
> map millisecond (fromHmsMilli 7 8 9 50)
Some 50
```

## `sinceMidnight`

```
sinceMidnight : TimeOfDay -> Duration
sinceMidnight t
```

The time elapsed since midnight.

```medaka
> map (t => toMillis (sinceMidnight t)) (fromHmsMilli 0 1 30 500)
Some 90500
```

## `formatIso`

```
formatIso : TimeOfDay -> String
formatIso t
```

The time of day in ISO 8601 form, `hh:mm:ss`, or `hh:mm:ss.mmm` when
the millisecond is not 0.

The fraction, when present, is always three digits.

```medaka
> map formatIso (fromHms 23 59 59)
Some "23:59:59"
> map formatIso (fromHmsMilli 0 0 0 1)
Some "00:00:00.001"
```

## `parseIso`

```
parseIso : String -> Option TimeOfDay
parseIso s
```

The time of day written in ISO 8601 form, `hh:mm:ss` or `hh:mm:ss.mmm`,
or `None`.

Exactly the form `formatIso` produces is accepted, and nothing else: no
missing zero padding, no text around the time, and a fraction of a second
only as three digits that are not all zero. Hour 24 and second 60 are
refused.

```medaka
> map (t => toMillis (sinceMidnight t)) (parseIso "00:00:01.500")
Some 1500
> parseIso "24:00:00"
None
> parseIso "7:08:09"
None
> parseIso "07:08:09.000"
None
```

## Instances

### `Display TimeOfDay`

```
impl Display TimeOfDay
```

`display` renders a time of day in ISO 8601 form, like `formatIso`.

