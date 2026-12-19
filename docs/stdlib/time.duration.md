# time.duration

Spans of time, in whole milliseconds.

A `Duration` is built from a count of a unit with `millis`, `seconds`,
`minutes`, `hours` or `days`, and read back in a unit with `toMillis`,
`toSeconds`, `toMinutes`, `toHours` or `toDays`, which round towards
zero. `add`, `sub`, `scale` and `negate` are exact, and `++` is `add`.
A duration may be negative.

`time.sleep` waits for a duration, and `time.date_time` moves a date
and time by one.

## `Duration`

```
data Duration  -- abstract: the constructors are not exported
```

A span of time, in whole milliseconds.

Instances: `Eq`, `Ord`, `Debug`, [`Display`](#display-duration), [`Semigroup`](#semigroup-duration), [`Monoid`](#monoid-duration)

## `millis`

```
millis : Int -> Duration
millis n
```

A duration of `n` milliseconds.

```medaka
> toMillis (millis 250)
250
```

## `seconds`

```
seconds : Int -> Duration
seconds n
```

A duration of `n` seconds.

```medaka
> toMillis (seconds 5)
5000
```

## `minutes`

```
minutes : Int -> Duration
minutes n
```

A duration of `n` minutes.

```medaka
> toSeconds (minutes 2)
120
```

## `hours`

```
hours : Int -> Duration
hours n
```

A duration of `n` hours.

```medaka
> toSeconds (hours 1)
3600
```

## `days`

```
days : Int -> Duration
days n
```

A duration of `n` days.

```medaka
> toSeconds (days 1)
86400
```

## `toMillis`

```
toMillis : Duration -> Int
```

The duration in whole milliseconds.

## `toSeconds`

```
toSeconds : Duration -> Int
```

The duration in whole seconds, rounded towards zero.

```medaka
> toSeconds (millis 2500)
2
```

## `toMinutes`

```
toMinutes : Duration -> Int
```

The duration in whole minutes, rounded towards zero.

```medaka
> toMinutes (seconds 150)
2
```

## `toHours`

```
toHours : Duration -> Int
```

The duration in whole hours, rounded towards zero.

```medaka
> toHours (minutes 150)
2
```

## `toDays`

```
toDays : Duration -> Int
```

The duration in whole days, rounded towards zero.

```medaka
> toDays (hours 50)
2
```

## `add`

```
add : Duration -> Duration -> Duration
```

The sum of two durations.

`++` on durations is the same operation.

```medaka
> toMillis (add (seconds 1) (millis 500))
1500
```

## `sub`

```
sub : Duration -> Duration -> Duration
```

The first duration less the second.

```medaka
> toMillis (sub (seconds 2) (millis 500))
1500
```

## `scale`

```
scale : Int -> Duration -> Duration
scale k _
```

The duration multiplied by `k`.

```medaka
> toMillis (scale 3 (millis 250))
750
```

## `negate`

```
negate : Duration -> Duration
```

The duration with its sign flipped.

```medaka
> toMillis (negate (seconds 2))
-2000
```

## Instances

### `Display Duration`

```
impl Display Duration
```

`display` renders a duration as its millisecond count with an `"ms"`
suffix.

### `Semigroup Duration`

```
impl Semigroup Duration
```

`++` on durations is `add`.

### `Monoid Duration`

```
impl Monoid Duration
```

The zero duration.

