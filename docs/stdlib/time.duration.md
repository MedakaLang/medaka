# time.duration

Spans of time, to the nanosecond.

Import it in either form:

```
import time.duration                      -- Duration.seconds
import time.duration.{Duration, seconds}  -- seconds
```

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

[Source of `Duration`](../../stdlib/time/duration.mdk#L25)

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

[Source of `nanos`](../../stdlib/time/duration.mdk#L52)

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

[Source of `micros`](../../stdlib/time/duration.mdk#L60)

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

[Source of `millis`](../../stdlib/time/duration.mdk#L68)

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

[Source of `seconds`](../../stdlib/time/duration.mdk#L76)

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

[Source of `minutes`](../../stdlib/time/duration.mdk#L84)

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

[Source of `hours`](../../stdlib/time/duration.mdk#L92)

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

[Source of `days`](../../stdlib/time/duration.mdk#L100)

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

[Source of `toNanos`](../../stdlib/time/duration.mdk#L126)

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

[Source of `toMicros`](../../stdlib/time/duration.mdk#L134)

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

[Source of `toMillis`](../../stdlib/time/duration.mdk#L142)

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

[Source of `toSeconds`](../../stdlib/time/duration.mdk#L152)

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

[Source of `toMinutes`](../../stdlib/time/duration.mdk#L160)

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

[Source of `toHours`](../../stdlib/time/duration.mdk#L168)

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

[Source of `toDays`](../../stdlib/time/duration.mdk#L176)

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

[Source of `toSecondsFloat`](../../stdlib/time/duration.mdk#L189)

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

[Source of `add`](../../stdlib/time/duration.mdk#L200)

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

[Source of `sub`](../../stdlib/time/duration.mdk#L208)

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

[Source of `scale`](../../stdlib/time/duration.mdk#L216)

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

[Source of `negate`](../../stdlib/time/duration.mdk#L229)

## Instances

### `Display Duration`

```
impl Display Duration
```

Types: [`Display`](core.md#display)

`display` renders a duration as its millisecond count with an `"ms"`
suffix: `1500ms`. A duration that is not whole milliseconds has a
fraction with no trailing zeros: `0.25ms`.

[Source of `Display Duration`](../../stdlib/time/duration.mdk#L236)

### `Debug Duration`

```
impl Debug Duration
```

Types: [`Debug`](core.md#debug)

`debug` renders a duration as `Duration` and its `display` text.

[Source of `Debug Duration`](../../stdlib/time/duration.mdk#L255)

### `Semigroup Duration`

```
impl Semigroup Duration
```

Types: [`Semigroup`](core.md#semigroup)

`++` on durations is `add`.

[Source of `Semigroup Duration`](../../stdlib/time/duration.mdk#L259)

### `Monoid Duration`

```
impl Monoid Duration
```

Types: [`Monoid`](core.md#monoid)

The zero duration.

[Source of `Monoid Duration`](../../stdlib/time/duration.mdk#L263)

