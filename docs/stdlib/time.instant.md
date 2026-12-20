# time.instant

Readings of the monotonic clock, for measuring how long something took.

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

## `now`

```
now : Unit -> <Clock> Instant
now u
```

The current reading of the monotonic clock.

## `elapsed`

```
elapsed : Instant -> <Clock> Duration
elapsed start
```

The time that has passed since an earlier reading.

Time a computation with `let start = now ()`, the computation, then
`elapsed start`.

## `durationBetween`

```
durationBetween : Instant -> Instant -> Duration
```

The duration from the first reading to the second, negative when the
second is the earlier one.

## `shift`

```
shift : Duration -> Instant -> Instant
shift d _
```

The instant a duration later, or earlier when the duration is
negative.

`durationBetween i (shift d i)` is `d`.

