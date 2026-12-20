# time

The host clock: the time now, intervals, and waiting.

`now`, `nowEpochSeconds` and `nowEpochMillis` read the wall clock.
`monotonic` and `elapsedSince` measure an interval in seconds, and
`sleep` waits for a `Duration`. Durations are in `time.duration`, the
calendar is in `time.date_time`, and `time.instant` measures an interval
as a `Duration`.

`medaka run`, `medaka repl`, `medaka test` and a built program read the real
clock and really `sleep`. Only `medaka test --engines eval` and
`medaka repl --engine eval` differ: there `sleep` returns at once without
waiting.
The [ENGINES](ENGINES.md) page lists what each way of running a program
does with the clock.

## `now`

```
now : Unit -> <Clock> Float
now u
```

The current wall-clock time in seconds since the Unix epoch.

## `nowEpochSeconds`

```
nowEpochSeconds : Unit -> <Clock> Int
nowEpochSeconds u
```

The current wall-clock time in whole seconds since the Unix epoch.

## `nowEpochMillis`

```
nowEpochMillis : Unit -> <Clock> Int
nowEpochMillis u
```

The current wall-clock time in whole milliseconds since the Unix epoch.

## `monotonic`

```
monotonic : Unit -> <Clock> Float
monotonic u
```

A reading of the monotonic clock, in seconds.

The monotonic clock is unaffected by adjustments to the wall clock, so
two readings measure an interval. See `elapsedSince`.

## `elapsedSince`

```
elapsedSince : Float -> <Clock> Float
elapsedSince start
```

The seconds elapsed since an earlier `monotonic` reading.

Time a computation with `let t0 = monotonic ()`, the computation, then
`elapsedSince t0`.

## `sleep`

```
sleep : Duration -> <Clock> Unit
sleep d
```

Pauses the program for a duration.

`sleep (seconds 5)` and `sleep (millis 5)` say their unit. The wait is in
whole milliseconds: a finer part of the duration is dropped.

