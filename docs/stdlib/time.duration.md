# time.duration

Spans of time, to the nanosecond.

A `Duration` is built from a count of a unit with `nanos`, `micros`,
`millis`, `seconds`, `minutes`, `hours` or `days`, and read back in a
unit with `toNanos`, `toMicros`, `toMillis`, `toSeconds`, `toMinutes`,
`toHours` or `toDays`, which round towards zero. `toSecondsFloat` reads
it as a fractional number of seconds. `add`, `sub`, `scale` and `negate`
are exact, and `++` is `add`. A duration may be negative.

`time.sleep` waits for a duration, `time.date_time` moves a date and time
by one, and `time.instant` measures one on the monotonic clock.

## `Duration`

```
data Duration  -- abstract: the constructors are not exported
```

A span of time, to the nanosecond.

Durations compare by length, a negative one below zero.

Instances: `Eq`, `Ord`, [`Display`](#display-duration), [`Debug`](#debug-duration), [`Semigroup`](#semigroup-duration), [`Monoid`](#monoid-duration)

## `nanos`

```
nanos : Int -> Duration
nanos n
```

A duration of `n` nanoseconds.

```medaka
> toNanos (nanos 1500)
1500
```

## `micros`

```
micros : Int -> Duration
micros n
```

A duration of `n` microseconds.

```medaka
> toNanos (micros 250)
250000
```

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

## `toNanos`

```
toNanos : Duration -> Int
toNanos d
```

The duration in whole nanoseconds.

Panics when the count does not fit an `Int`, which is beyond about 146
years.

```medaka
> toNanos (micros 3)
3000
```

## `toMicros`

```
toMicros : Duration -> Int
toMicros d
```

The duration in whole microseconds, rounded towards zero.

```medaka
> toMicros (nanos 2500)
2
```

## `toMillis`

```
toMillis : Duration -> Int
toMillis d
```

The duration in whole milliseconds, rounded towards zero.

```medaka
> toMillis (micros 2500)
2
```

## `toSeconds`

```
toSeconds : Duration -> Int
toSeconds d
```

The duration in whole seconds, rounded towards zero.

```medaka
> toSeconds (millis 2500)
2
> toSeconds (millis (0 - 2500))
-2
```

## `toMinutes`

```
toMinutes : Duration -> Int
toMinutes d
```

The duration in whole minutes, rounded towards zero.

```medaka
> toMinutes (seconds 150)
2
```

## `toHours`

```
toHours : Duration -> Int
toHours d
```

The duration in whole hours, rounded towards zero.

```medaka
> toHours (minutes 150)
2
```

## `toDays`

```
toDays : Duration -> Int
toDays d
```

The duration in whole days, rounded towards zero.

```medaka
> toDays (hours 50)
2
```

## `toSecondsFloat`

```
toSecondsFloat : Duration -> Float
toSecondsFloat d
```

The duration in seconds, with its fraction.

A `Float` holds about 15 significant digits, so a long duration loses its
last nanoseconds.

```medaka
> toSecondsFloat (millis 1500)
1.5
> toSecondsFloat (micros (0 - 250))
-0.00025
```

## `add`

```
add : Duration -> Duration -> Duration
add a b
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
sub a b
```

The first duration less the second.

```medaka
> toMillis (sub (seconds 2) (millis 500))
1500
```

## `scale`

```
scale : Int -> Duration -> Duration
scale k d
```

The duration multiplied by `k`.

```medaka
> toMillis (scale 3 (millis 250))
750
```

## `negate`

```
negate : Duration -> Duration
negate d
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
suffix: `1500ms`. A duration that is not whole milliseconds has a
fraction with no trailing zeros: `0.25ms`.

### `Debug Duration`

```
impl Debug Duration
```

`debug` renders a duration as `Duration` and its `display` text.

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

