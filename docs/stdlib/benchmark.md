# benchmark

Measures how long a function takes to run and how much it allocates.

Import it in either form:

```
import benchmark        -- Benchmark.run
import benchmark.{run}  -- run
```

`run` takes a name and a function of `Unit`, runs the function many times
and returns a `Measurement`: the median time per run over several samples,
the time per run of each sample, the number of timed runs, and the bytes
allocated per run. The library picks the number of runs itself, so that
the measurement lasts about the time budget in `options`, one second by
default. `runWith` takes other `Options`. Nothing is printed: show one
measurement as a line of text with its `Display` instance, several as a
`table`, or turn one into JSON with `json`.

Build the function's input before the call and let the function capture
it, so that only the work inside the function is timed:

```medaka
import benchmark

main =
  let xs = [1..=10000]
  [
    Benchmark.run "sum" (_ => sum xs),
    Benchmark.run "map" (_ => map (+ 1) xs),
  ]
    |> Benchmark.table
    |> println
```

The function's result is discarded. A native build may skip work whose
result is unused, so return something that depends on all of it. A time
per run includes the cost of calling the function once, around ten
nanoseconds on a native build and more on the interpreters. Bytes are as
counted by the engine running the program: the tree evaluator counts its
own allocation too.

The allocation counter is not available on WebAssembly, so a program that
calls `run`, `runWith` or `allocated` is refused for that target.

## Measuring

### `Options`

```
data Options
  = Options { budget : Duration, samples : Int }
```

Types: [`Duration`](time.duration.md#duration)

How long to measure, and into how many samples to divide that time.

A `samples` below `1` counts as `1`.

Instances: `Eq`, `Debug`

[Source of `Options`](../../stdlib/benchmark.mdk#L50)

### `options`

```
options : Options
```

Types: [`Options`](#options)

One second in ten samples.

Change a field with a record update, as in
`{ Benchmark.options | budget = Duration.millis 200 }`.

[Source of `options`](../../stdlib/benchmark.mdk#L59)

### `Measurement`

```
data Measurement
  = Measurement { name : String, runs : Int, nanosPerRun : Float, sampleNanos : List Float, bytesPerRun : Float }
```

The result of a benchmark.

`name` is the name the caller gave. `runs` counts the timed runs, which
leave out the runs that chose the run count. `nanosPerRun` is the median
of `sampleNanos`, which holds each sample's time per run in nanoseconds,
in the order taken. `bytesPerRun` is the bytes allocated per timed run.

Instances: `Eq`, `Debug`, [`Display`](#display-measurement)

[Source of `Measurement`](../../stdlib/benchmark.mdk#L69)

### `run`

```
run : String -> (Unit -> <e> a) -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Measurement
run label f
```

Types: [`Measurement`](#measurement)

Times `f` under the default `options`.

See `runWith` for how the runs are chosen.

```medaka
import benchmark as Benchmark
import list.{reverse, sort}

main =
  let input = reverse [1..=10000]
  println (Benchmark.run "sort" (_ => sort input))
```

[Source of `run`](../../stdlib/benchmark.mdk#L89)

### `runWith`

```
runWith : Options -> String -> (Unit -> <e> a) -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Measurement
runWith opts label f
```

Types: [`Options`](#options), [`Measurement`](#measurement)

Times `f` under the options `opts`.

The run count grows from one until one batch of runs lasts the budget
divided by the number of samples. The function then runs that many times
per sample, for the given number of samples. Sampling stops early, after
at least one sample, once it has taken twice the budget. When a single
run already takes the whole budget, that run is the only sample.

```medaka
import benchmark as Benchmark
import time.duration.{millis}

main =
  let quick = { Benchmark.options | budget = millis 200, samples = 5 }
  println (Benchmark.runWith quick "sum" (_ => sum [1..=10000]))
```

[Source of `runWith`](../../stdlib/benchmark.mdk#L111)

### `allocated`

```
allocated : Int -> (Unit -> <e> a) -> <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Float
allocated n f
```

The bytes `f` allocates per run, averaged over `n` runs.

The function runs once more before the `n` counted runs, to warm up. An
`n` below `1` counts as `1`. Nothing is timed. Measure over hundreds of
kilobytes at least: the counter moves a block at a time, so a small
allocation can read as `0.0`.

[Source of `allocated`](../../stdlib/benchmark.mdk#L132)

## Rendering

### `table`

```
table : List Measurement -> String
table ms
```

Types: [`Measurement`](#measurement)

The measurements as an aligned table, one row each under a header row.

The columns are the name, the number of runs, the median time per run,
the fastest and slowest samples, and the bytes per run. Times have three
significant digits, in ns, µs, ms or s. Lines are separated by a
newline, with none after the last.

```medaka
> lines (table [Measurement { name = "fib 20", runs = 480, nanosPerRun = 565000.0, sampleNanos = [543000.0, 590000.0], bytesPerRun = 0.0 }, Measurement { name = "sum", runs = 9390, nanosPerRun = 29800.0, sampleNanos = [24900.0, 31000.0], bytesPerRun = 64.0 }])
["name    runs  time/run  fastest to slowest  B/run", "fib 20   480    565 µs  543 µs to 590 µs        0", "sum     9390   29.8 µs  24.9 µs to 31 µs       64"]
```

[Source of `table`](../../stdlib/benchmark.mdk#L247)

### `json`

```
json : Measurement -> Json
json m
```

Types: [`Measurement`](#measurement), [`Json`](json.md#json-1)

The measurement as a JSON object whose members are the record's fields,
with `sampleNanos` as an array.

```medaka
import benchmark as Benchmark
import fs.{writeFile}
import json.{render}

main =
  let found = Benchmark.run "sum" (_ => sum [1..=10000])
  resultOrPanic
    "sum.json"
    (writeFile "sum.json" (render (Benchmark.json found)))
```

[Source of `json`](../../stdlib/benchmark.mdk#L269)

## Instances

### `Display Measurement`

```
impl Display Measurement
```

Types: [`Display`](core.md#display), [`Measurement`](#measurement)

One line with the columns of a `table` row.

```medaka
> display (Measurement { name = "fib 20", runs = 480, nanosPerRun = 565000.0, sampleNanos = [543000.0, 590000.0], bytesPerRun = 0.0 })
"fib 20   480 runs   565 µs/run (543 µs to 590 µs)   0 B/run"
```

[Source of `Display Measurement`](../../stdlib/benchmark.mdk#L283)

