# time.offset

A fixed offset from UTC.

An `Offset` says how far a local clock is ahead of UTC, or behind it, in
whole minutes: `+02:00` is 120 and `-05:30` is -330. `fromMinutes` builds
one, `toMinutes` reads it back and `utc` is the offset of 0.

The module `time.date_time` keeps every date and time in UTC and takes an
offset where a local clock matters: to write or read RFC 3339 text, and
to show or read the fields a clock at the offset shows.

An offset is not a time zone: it does not change with the season.

## `Offset`

```
data Offset  -- abstract: the constructors are not exported
```

A fixed offset from UTC, in whole minutes, from -23:59 to +23:59.

East of Greenwich is positive.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-offset)

## `utc`

```
utc : Offset
```

The offset of UTC itself, 0 minutes.

```medaka
> toMinutes utc
0
```

## `fromMinutes`

```
fromMinutes : Int -> Option Offset
fromMinutes n
```

The offset a number of minutes east of UTC, west when the number is
negative, or `None` when it is beyond 23 hours and 59 minutes.

```medaka
> map toMinutes (fromMinutes 120)
Some 120
> map display (fromMinutes (0 - 330))
Some "-05:30"
> fromMinutes 1440
None
```

## `toMinutes`

```
toMinutes : Offset -> Int
```

The minutes the offset is east of UTC, negative when it is west.

```medaka
> toMinutes utc
0
```

## Instances

### `Display Offset`

```
impl Display Offset
```

`display` renders an offset as RFC 3339 writes it: `Z` for `utc`, and
otherwise a sign, two digits of hours, a colon and two digits of minutes.

