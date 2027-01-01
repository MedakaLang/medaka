# time.instant

Readings of the monotonic clock, for measuring how long something took.

Import it in either form:

```
import time.instant            -- Instant.elapsed
import time.instant.{elapsed}  -- elapsed
```

An `Instant` is a moment on a clock that only moves forward and is not
moved when the wall clock is set. `now` reads it, `elapsed` is the
`Duration` of `time.duration` since an earlier reading, and
`durationBetween` is the one between two readings. `shift` moves an
instant by a duration, which makes a deadline from the reading of now.

An instant says nothing about the date: it compares only with other
instants of the same run of the program. The wall clock is
`time.date_time.now`.

## `Instant`

```
data Instant  -- abstract: the constructors are not exported
```

A reading of the monotonic clock.

Instants compare in the order they were read.

Instances: `Eq`, `Ord`, `Debug`

[Source of `Instant`](../../stdlib/time/instant.mdk#L19)

## `now`

```
now : Unit -> <Clock> Instant
now u
```

The current reading of the monotonic clock.

[Source of `now`](../../stdlib/time/instant.mdk#L30)

## `elapsed`

```
elapsed : Instant -> <Clock> Duration
elapsed start
```

Types: [`Duration`](time.duration.md#duration)

The time that has passed since an earlier reading.

Time a computation with `let start = now ()`, the computation, then
`elapsed start`.

```medaka
import time.instant as Instant

main =
  let start = Instant.now ()
  let total = sum [1..=1000000]
  println "\{total} after \{Instant.elapsed start}"
```

[Source of `elapsed`](../../stdlib/time/instant.mdk#L47)

## `durationBetween`

```
durationBetween : Instant -> Instant -> Duration
```

Types: [`Duration`](time.duration.md#duration)

The duration from the first reading to the second, negative when the
second is the earlier one.

[Source of `durationBetween`](../../stdlib/time/instant.mdk#L53)

## `shift`

```
shift : Duration -> Instant -> Instant
shift d _
```

Types: [`Duration`](time.duration.md#duration)

The instant a duration later, or earlier when the duration is
negative.

`durationBetween i (shift d i)` is `d`.

A deadline is an instant some time from now:

```medaka
import time.duration.{Duration, seconds}
import time.instant as Instant
import time.instant.{Instant}

deadline : Unit -> <Clock> Instant
deadline () = Instant.shift (seconds 30) (Instant.now ())

-- The time left, negative once the deadline has passed.
remaining : Instant -> <Clock> Duration
remaining end = Instant.durationBetween (Instant.now ()) end
```

[Source of `shift`](../../stdlib/time/instant.mdk#L76)

