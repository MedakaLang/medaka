# time

The host clock: the time now, intervals, and waiting.

Import it in either form:

```
import time        -- Time.now
import time.{now}  -- now
```

`now`, `nowEpochSeconds` and `nowEpochMillis` read the wall clock, and
`sleep` waits for a `Duration`. Durations are in `time.duration`, the
calendar is in `time.date_time`, and `time.instant` measures an interval
on the monotonic clock.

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

The modification time in `fs.FileStat` is on the same scale, so the
difference of the two is the age of a file:

```medaka
import fs.{stat}
import time as Time

main = match stat "backup.tar"
  Ok found =>
    println "\{floatToInt (Time.now () - found.mtime) / 3600} hours old"
  Err e => println "no backup: \{e}"
```

[Source of `now`](../../stdlib/time.mdk#L34)

## `nowEpochSeconds`

```
nowEpochSeconds : Unit -> <Clock> Int
nowEpochSeconds u
```

The current wall-clock time in whole seconds since the Unix epoch.

[Source of `nowEpochSeconds`](../../stdlib/time.mdk#L39)

## `nowEpochMillis`

```
nowEpochMillis : Unit -> <Clock> Int
nowEpochMillis u
```

The current wall-clock time in whole milliseconds since the Unix epoch.

[Source of `nowEpochMillis`](../../stdlib/time.mdk#L44)

## `sleep`

```
sleep : Duration -> <Clock> Unit
sleep d
```

Types: [`Duration`](time.duration.md#duration)

Pauses the program for a duration.

`sleep (seconds 5)` and `sleep (millis 5)` say their unit. The wait is in
whole milliseconds: a finer part of the duration is dropped.

```medaka
import time.{sleep}
import time.duration.{seconds}

-- Calls `attempt` until it succeeds, with a pause between two calls.
retry : Int -> (Unit -> <e> Result err a) -> <Clock | e> Result err a
retry tries attempt = match attempt ()
  Err _ if tries > 1 =>
    sleep (seconds 1)
    retry (tries - 1) attempt
  result => result
```

[Source of `sleep`](../../stdlib/time.mdk#L65)

