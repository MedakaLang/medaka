# META
source_lines=341
stages=DESUGAR,MARK
# SOURCE
{- | Measures how long a function takes to run and how much it allocates.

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
   calls `run`, `runWith` or `allocated` is refused for that target. -}

import float.{roundInt, toSignificant}
import json.{Json(..), jArray, jObject}
import list.{reverse}
import math.{median}
import string.{join, lines, padLeft, padRight}
import time.duration.{Duration, seconds, toSecondsFloat}

-- # Measuring

{- | How long to measure, and into how many samples to divide that time.

   A `samples` below `1` counts as `1`. -}
public export data Options = Options {
  budget : Duration,
  samples : Int,
} deriving (Eq, Debug)

{- | One second in ten samples.

   Change a field with a record update, as in
   `{ Benchmark.options | budget = Duration.millis 200 }`. -}
export
options : Options
options = Options { budget = seconds 1, samples = 10 }

{- | The result of a benchmark.

   `name` is the name the caller gave. `runs` counts the timed runs, which
   leave out the runs that chose the run count. `nanosPerRun` is the median
   of `sampleNanos`, which holds each sample's time per run in nanoseconds,
   in the order taken. `bytesPerRun` is the bytes allocated per timed run. -}
public export data Measurement = Measurement {
  name : String,
  runs : Int,
  nanosPerRun : Float,
  sampleNanos : List Float,
  bytesPerRun : Float,
} deriving (Eq, Debug)

{- | Times `f` under the default `options`.

   See `runWith` for how the runs are chosen.

   ```medaka
   import benchmark as Benchmark
   import list.{reverse, sort}

   main =
     let input = reverse [1..=10000]
     println (Benchmark.run "sort" (_ => sort input))
   ``` -}
export
run : String ->
  (Unit -> <e> a) ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Measurement
run label f = runWith options label f

{- | Times `f` under the options `opts`.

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
   ``` -}
export
runWith : Options ->
  String ->
  (Unit -> <e> a) ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Measurement
runWith opts label f =
  let budget = toSecondsFloat opts.budget
  let k = max 1 opts.samples
  let first = calibrate (budget / intToFloat k) f
  if first.batchSeconds >= budget then
    fromBatches label [first]
  else
    let deadline = monotonicSec () + 2.0 * budget
    fromBatches label (takeSamples f first.batchRuns k deadline)

{- | The bytes `f` allocates per run, averaged over `n` runs.

   The function runs once more before the `n` counted runs, to warm up. An
   `n` below `1` counts as `1`. Nothing is timed. Measure over hundreds of
   kilobytes at least: the counter moves a block at a time, so a small
   allocation can read as `0.0`. -}
export
allocated : Int ->
  (Unit -> <e> a) ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Float
allocated n f =
  let count = max 1 n
  let _ = f ()
  let before = allocBytes ()
  repeatRuns f count
  (allocBytes () - before) / intToFloat count

-- The run count never grows past this.
maxRuns : Int
maxRuns = 1000000000

-- One timed batch of runs. The clock reads sit outside the allocation
-- readings, so the bytes count only the batch's runs.
data Batch = Batch { batchRuns : Int, batchSeconds : Float, batchBytes : Float }

-- Runs `f` `n` times. Up to 1000 runs are one loop; more are split in
-- halves, so the call depth stays below 1000 plus twice the logarithm of
-- `n` on an engine without tail calls (the tree evaluator).
repeatRuns : (Unit -> <e> a) -> Int -> <e> Unit
repeatRuns f n = split n
  where
    split k =
      if k <= 1000 then
        loop k
      else
        split (k / 2)
        split (k - k / 2)
    loop k =
      if k <= 0 then
        ()
      else
        let _ = f ()
        loop (k - 1)

batch : (Unit -> <e> a) ->
  Int ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Batch
batch f n =
  let t0 = monotonicSec ()
  let a0 = allocBytes ()
  repeatRuns f n
  let a1 = allocBytes ()
  let t1 = monotonicSec ()
  Batch { batchRuns = n, batchSeconds = t1 - t0, batchBytes = a1 - a0 }

-- The next run count, after `n` runs took `took` seconds against a target
-- of `target` seconds: the linear prediction plus a fifth, at least one
-- more run, at most a hundred times as many, and never past `maxRuns`. A
-- batch that read no time at all grows a hundredfold.
nextRuns : Float -> Int -> Float -> Int
nextRuns target n took =
  let predicted =
    if took <= 0.0 then
      n * 100
    else
      floatToInt (target * intToFloat n / took * 1.2)
  max (n + 1) (min (n * 100) (min predicted maxRuns))

-- Grows the run count from one until a batch lasts `target` seconds, and
-- returns that batch.
calibrate : Float ->
  (Unit -> <e> a) ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> Batch
calibrate target f = go 1
  where
    go n =
      let b = batch f n
      if b.batchSeconds >= target || n >= maxRuns then
        b
      else
        go (nextRuns target n b.batchSeconds)

-- Up to `k` batches of `n` runs, in the order taken, stopping once the
-- clock passes `deadline` with at least one batch taken.
takeSamples : (Unit -> <e> a) ->
  Int ->
  Int ->
  Float ->
  <Clock, Env, Exec, FileLink, FileRead, FileWrite, Net, Rand, Signal, Stderr, Stdin, Stdout | e> List Batch
takeSamples f n k deadline = go k []
  where
    go left acc =
      if left <= 0 || left < k && monotonicSec () >= deadline then
        reverse acc
      else
        go (left - 1) (batch f n :: acc)

fromBatches : String -> List Batch -> Measurement
fromBatches label bs =
  let total = sum (map (b => b.batchRuns) bs)
  let perRun =
    map (b => b.batchSeconds * 1000000000.0 / intToFloat b.batchRuns) bs
  Measurement {
    name = label,
    runs = total,
    nanosPerRun = optionOr 0.0 (median perRun),
    sampleNanos = perRun,
    bytesPerRun = sum (map (b => b.batchBytes) bs) / intToFloat (max 1 total),
  }

-- # Rendering

{- | The measurements as an aligned table, one row each under a header row.

   The columns are the name, the number of runs, the median time per run,
   the fastest and slowest samples, and the bytes per run. Times have three
   significant digits, in ns, µs, ms or s. Lines are separated by a
   newline, with none after the last.

   > lines (table [Measurement { name = "fib 20", runs = 480, nanosPerRun = 565000.0, sampleNanos = [543000.0, 590000.0], bytesPerRun = 0.0 }, Measurement { name = "sum", runs = 9390, nanosPerRun = 29800.0, sampleNanos = [24900.0, 31000.0], bytesPerRun = 64.0 }])
   ["name    runs  time/run  fastest to slowest  B/run", "fib 20   480    565 µs  543 µs to 590 µs        0", "sum     9390   29.8 µs  24.9 µs to 31 µs       64"] -}
export
table : List Measurement -> String
table ms =
  let rows =
    ("name", "runs", "time/run", "fastest to slowest", "B/run") :: map cells ms
  let widths = fold widen (0, 0, 0, 0, 0) rows
  join "\n" (map (row widths) rows)

{- | The measurement as a JSON object whose members are the record's fields,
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
   ``` -}
export
json : Measurement -> Json
json m = jObject [
  ("name", JString m.name),
  ("runs", JInt m.runs),
  ("nanosPerRun", JFloat m.nanosPerRun),
  ("sampleNanos", jArray (map JFloat m.sampleNanos)),
  ("bytesPerRun", JFloat m.bytesPerRun),
]

{- | One line with the columns of a `table` row.

   > display (Measurement { name = "fib 20", runs = 480, nanosPerRun = 565000.0, sampleNanos = [543000.0, 590000.0], bytesPerRun = 0.0 })
   "fib 20   480 runs   565 µs/run (543 µs to 590 µs)   0 B/run" -}
export impl Display Measurement where
  display m =
    let (label, count, time, range, bytes) = cells m
    "\{label}   \{count} runs   \{time}/run (\{range})   \{bytes} B/run"

-- The name, run count, median time, sample range and bytes, as text.
cells : Measurement -> (String, String, String, String, String)
cells m = (
  m.name,
  intToString m.runs,
  timeText m.nanosPerRun,
  rangeText m.sampleNanos,
  intToString (roundInt m.bytesPerRun),
)

rangeText : List Float -> String
rangeText xs = match (minimum xs, maximum xs)
  (Some lo, Some hi) => "\{timeText lo} to \{timeText hi}"
  _ => "no samples"

-- A time in nanoseconds in the largest unit that keeps it below 1000 once
-- rounded to three significant digits.
timeText : Float -> String
timeText ns =
  if ns < 999.5 then
    "\{digits ns} ns"
  else if ns < 999500.0 then
    "\{digits (ns / 1000.0)} µs"
  else if ns < 999500000.0 then
    "\{digits (ns / 1000000.0)} ms"
  else
    "\{digits (ns / 1000000000.0)} s"

-- Three significant digits, or a whole number from 1000 up.
digits : Float -> String
digits x = if x < 999.5 then toSignificant 3 x else intToString (roundInt x)

widen : (Int, Int, Int, Int, Int) ->
  (String, String, String, String, String) ->
  (Int, Int, Int, Int, Int)
widen (w1, w2, w3, w4, w5) (a, b, c, d, e) = (
  max w1 (stringLength a),
  max w2 (stringLength b),
  max w3 (stringLength c),
  max w4 (stringLength d),
  max w5 (stringLength e),
)

-- The name and the range are aligned left, the numbers right.
row : (Int, Int, Int, Int, Int) ->
  (String, String, String, String, String) ->
  String
row (w1, w2, w3, w4, w5) (a, b, c, d, e) = join "  " [
  padRight w1 ' ' a,
  padLeft w2 ' ' b,
  padLeft w3 ' ' c,
  padRight w4 ' ' d,
  padLeft w5 ' ' e,
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("float") ((mem "roundInt" false) (mem "toSignificant" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("math") ((mem "median" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "lines" false) (mem "padLeft" false) (mem "padRight" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "seconds" false) (mem "toSecondsFloat" false))))
(DData Public "Options" () ((variant "Options" (ConNamed (field "budget" (TyCon "Duration")) (field "samples" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Options")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Options" ((rf "budget" (PVar "$der$a0")) (rf "samples" (PVar "$der$a1"))) false) (PRec "Options" ((rf "budget" (PVar "$der$b0")) (rf "samples" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Options")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Options" ((rf "budget" (PVar "$der$a0")) (rf "samples" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Options {")) (ELit (LString " budget = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", samples = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "options" (TyCon "Options"))
(DFunDef false "options" () (ERecordCreate "Options" ((fa "budget" (EApp (EVar "seconds") (ELit (LInt 1)))) (fa "samples" (ELit (LInt 10))))))
(DData Public "Measurement" () ((variant "Measurement" (ConNamed (field "name" (TyCon "String")) (field "runs" (TyCon "Int")) (field "nanosPerRun" (TyCon "Float")) (field "sampleNanos" (TyApp (TyCon "List") (TyCon "Float"))) (field "bytesPerRun" (TyCon "Float"))))) ())
(DImpl true "Eq" ((TyCon "Measurement")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Measurement" ((rf "name" (PVar "$der$a0")) (rf "runs" (PVar "$der$a1")) (rf "nanosPerRun" (PVar "$der$a2")) (rf "sampleNanos" (PVar "$der$a3")) (rf "bytesPerRun" (PVar "$der$a4"))) false) (PRec "Measurement" ((rf "name" (PVar "$der$b0")) (rf "runs" (PVar "$der$b1")) (rf "nanosPerRun" (PVar "$der$b2")) (rf "sampleNanos" (PVar "$der$b3")) (rf "bytesPerRun" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "Measurement")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Measurement" ((rf "name" (PVar "$der$a0")) (rf "runs" (PVar "$der$a1")) (rf "nanosPerRun" (PVar "$der$a2")) (rf "sampleNanos" (PVar "$der$a3")) (rf "bytesPerRun" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Measurement {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", runs = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", nanosPerRun = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", sampleNanos = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", bytesPerRun = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DTypeSig true "run" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Measurement")))))
(DFunDef false "run" ((PVar "label") (PVar "f")) (EApp (EApp (EApp (EVar "runWith") (EVar "options")) (EVar "label")) (EVar "f")))
(DTypeSig true "runWith" (TyFun (TyCon "Options") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Measurement"))))))
(DFunDef false "runWith" ((PVar "opts") (PVar "label") (PVar "f")) (EBlock (DoLet false false (PVar "budget") (EApp (EVar "toSecondsFloat") (EFieldAccess (EVar "opts") "budget"))) (DoLet false false (PVar "k") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EFieldAccess (EVar "opts") "samples"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "calibrate") (EBinOp "/" (EVar "budget") (EApp (EVar "intToFloat") (EVar "k")))) (EVar "f"))) (DoExpr (EIf (EBinOp ">=" (EFieldAccess (EVar "first") "batchSeconds") (EVar "budget")) (EApp (EApp (EVar "fromBatches") (EVar "label")) (EListLit (EVar "first"))) (EBlock (DoLet false false (PVar "deadline") (EBinOp "+" (EApp (EVar "monotonicSec") (ELit LUnit)) (EBinOp "*" (ELit (LFloat 2.0)) (EVar "budget")))) (DoExpr (EApp (EApp (EVar "fromBatches") (EVar "label")) (EApp (EApp (EApp (EApp (EVar "takeSamples") (EVar "f")) (EFieldAccess (EVar "first") "batchRuns")) (EVar "k")) (EVar "deadline")))))))))
(DTypeSig true "allocated" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Float")))))
(DFunDef false "allocated" ((PVar "n") (PVar "f")) (EBlock (DoLet false false (PVar "count") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "n"))) (DoLet false false PWild (EApp (EVar "f") (ELit LUnit))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "repeatRuns") (EVar "f")) (EVar "count"))) (DoExpr (EBinOp "/" (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before")) (EApp (EVar "intToFloat") (EVar "count"))))))
(DTypeSig false "maxRuns" (TyCon "Int"))
(DFunDef false "maxRuns" () (ELit (LInt 1000000000)))
(DData Private "Batch" () ((variant "Batch" (ConNamed (field "batchRuns" (TyCon "Int")) (field "batchSeconds" (TyCon "Float")) (field "batchBytes" (TyCon "Float"))))) ())
(DTypeSig false "repeatRuns" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "repeatRuns" ((PVar "f") (PVar "n")) (ELetGroup ((lgb "split" (clause ((PVar "k")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 1000))) (EApp (EVar "loop") (EVar "k")) (EBlock (DoExpr (EApp (EVar "split") (EBinOp "/" (EVar "k") (ELit (LInt 2))))) (DoExpr (EApp (EVar "split") (EBinOp "-" (EVar "k") (EBinOp "/" (EVar "k") (ELit (LInt 2)))))))))) (lgb "loop" (clause ((PVar "k")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false PWild (EApp (EVar "f") (ELit LUnit))) (DoExpr (EApp (EVar "loop") (EBinOp "-" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EVar "split") (EVar "n"))))
(DTypeSig false "batch" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Batch")))))
(DFunDef false "batch" ((PVar "f") (PVar "n")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "a0") (EApp (EVar "allocBytes") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "repeatRuns") (EVar "f")) (EVar "n"))) (DoLet false false (PVar "a1") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "t1") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoExpr (ERecordCreate "Batch" ((fa "batchRuns" (EVar "n")) (fa "batchSeconds" (EBinOp "-" (EVar "t1") (EVar "t0"))) (fa "batchBytes" (EBinOp "-" (EVar "a1") (EVar "a0"))))))))
(DTypeSig false "nextRuns" (TyFun (TyCon "Float") (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "Int")))))
(DFunDef false "nextRuns" ((PVar "target") (PVar "n") (PVar "took")) (EBlock (DoLet false false (PVar "predicted") (EIf (EBinOp "<=" (EVar "took") (ELit (LFloat 0.0))) (EBinOp "*" (EVar "n") (ELit (LInt 100))) (EApp (EVar "floatToInt") (EBinOp "*" (EBinOp "/" (EBinOp "*" (EVar "target") (EApp (EVar "intToFloat") (EVar "n"))) (EVar "took")) (ELit (LFloat 1.2)))))) (DoExpr (EApp (EApp (EVar "max") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EVar "min") (EBinOp "*" (EVar "n") (ELit (LInt 100)))) (EApp (EApp (EVar "min") (EVar "predicted")) (EVar "maxRuns")))))))
(DTypeSig false "calibrate" (TyFun (TyCon "Float") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Batch")))))
(DFunDef false "calibrate" ((PVar "target") (PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "batch") (EVar "f")) (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EFieldAccess (EVar "b") "batchSeconds") (EVar "target")) (EBinOp ">=" (EVar "n") (EVar "maxRuns"))) (EVar "b") (EApp (EVar "go") (EApp (EApp (EApp (EVar "nextRuns") (EVar "target")) (EVar "n")) (EFieldAccess (EVar "b") "batchSeconds"))))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "takeSamples" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyApp (TyCon "List") (TyCon "Batch"))))))))
(DFunDef false "takeSamples" ((PVar "f") (PVar "n") (PVar "k") (PVar "deadline")) (ELetGroup ((lgb "go" (clause ((PVar "left") (PVar "acc")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "<" (EVar "left") (EVar "k")) (EBinOp ">=" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "deadline")))) (EApp (EVar "reverse") (EVar "acc")) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "batch") (EVar "f")) (EVar "n")) (EVar "acc"))))))) (EApp (EApp (EVar "go") (EVar "k")) (EListLit))))
(DTypeSig false "fromBatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Batch")) (TyCon "Measurement"))))
(DFunDef false "fromBatches" ((PVar "label") (PVar "bs")) (EBlock (DoLet false false (PVar "total") (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "batchRuns"))) (EVar "bs")))) (DoLet false false (PVar "perRun") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EBinOp "/" (EBinOp "*" (EFieldAccess (EVar "b") "batchSeconds") (ELit (LFloat 1000000000.0))) (EApp (EVar "intToFloat") (EFieldAccess (EVar "b") "batchRuns"))))) (EVar "bs"))) (DoExpr (ERecordCreate "Measurement" ((fa "name" (EVar "label")) (fa "runs" (EVar "total")) (fa "nanosPerRun" (EApp (EApp (EVar "optionOr") (ELit (LFloat 0.0))) (EApp (EVar "median") (EVar "perRun")))) (fa "sampleNanos" (EVar "perRun")) (fa "bytesPerRun" (EBinOp "/" (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "batchBytes"))) (EVar "bs"))) (EApp (EVar "intToFloat") (EApp (EApp (EVar "max") (ELit (LInt 1))) (EVar "total"))))))))))
(DTypeSig true "table" (TyFun (TyApp (TyCon "List") (TyCon "Measurement")) (TyCon "String")))
(DFunDef false "table" ((PVar "ms")) (EBlock (DoLet false false (PVar "rows") (EBinOp "::" (ETuple (ELit (LString "name")) (ELit (LString "runs")) (ELit (LString "time/run")) (ELit (LString "fastest to slowest")) (ELit (LString "B/run"))) (EApp (EApp (EVar "map") (EVar "cells")) (EVar "ms")))) (DoLet false false (PVar "widths") (EApp (EApp (EApp (EVar "fold") (EVar "widen")) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EVar "map") (EApp (EVar "row") (EVar "widths"))) (EVar "rows"))))))
(DTypeSig true "json" (TyFun (TyCon "Measurement") (TyCon "Json")))
(DFunDef false "json" ((PVar "m")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "m") "name"))) (ETuple (ELit (LString "runs")) (EApp (EVar "JInt") (EFieldAccess (EVar "m") "runs"))) (ETuple (ELit (LString "nanosPerRun")) (EApp (EVar "JFloat") (EFieldAccess (EVar "m") "nanosPerRun"))) (ETuple (ELit (LString "sampleNanos")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JFloat")) (EFieldAccess (EVar "m") "sampleNanos")))) (ETuple (ELit (LString "bytesPerRun")) (EApp (EVar "JFloat") (EFieldAccess (EVar "m") "bytesPerRun"))))))
(DImpl true "Display" ((TyCon "Measurement")) () ((im "display" ((PVar "m")) (EBlock (DoLet false false (PTuple (PVar "label") (PVar "count") (PVar "time") (PVar "range") (PVar "bytes")) (EApp (EVar "cells") (EVar "m"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EVar "count"))) (ELit (LString " runs   "))) (EApp (EVar "$core.display") (EVar "time"))) (ELit (LString "/run ("))) (EApp (EVar "$core.display") (EVar "range"))) (ELit (LString ")   "))) (EApp (EVar "$core.display") (EVar "bytes"))) (ELit (LString " B/run"))))))))
(DTypeSig false "cells" (TyFun (TyCon "Measurement") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String"))))
(DFunDef false "cells" ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "name") (EApp (EVar "intToString") (EFieldAccess (EVar "m") "runs")) (EApp (EVar "timeText") (EFieldAccess (EVar "m") "nanosPerRun")) (EApp (EVar "rangeText") (EFieldAccess (EVar "m") "sampleNanos")) (EApp (EVar "intToString") (EApp (EVar "roundInt") (EFieldAccess (EVar "m") "bytesPerRun")))))
(DTypeSig false "rangeText" (TyFun (TyApp (TyCon "List") (TyCon "Float")) (TyCon "String")))
(DFunDef false "rangeText" ((PVar "xs")) (EMatch (ETuple (EApp (EVar "minimum") (EVar "xs")) (EApp (EVar "maximum") (EVar "xs"))) (arm (PTuple (PCon "Some" (PVar "lo")) (PCon "Some" (PVar "hi"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "timeText") (EVar "lo")))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EApp (EVar "timeText") (EVar "hi")))) (ELit (LString "")))) (arm PWild () (ELit (LString "no samples")))))
(DTypeSig false "timeText" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "timeText" ((PVar "ns")) (EIf (EBinOp "<" (EVar "ns") (ELit (LFloat 999.5))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "digits") (EVar "ns")))) (ELit (LString " ns"))) (EIf (EBinOp "<" (EVar "ns") (ELit (LFloat 999500.0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "digits") (EBinOp "/" (EVar "ns") (ELit (LFloat 1000.0)))))) (ELit (LString " µs"))) (EIf (EBinOp "<" (EVar "ns") (ELit (LFloat 999500000.0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "digits") (EBinOp "/" (EVar "ns") (ELit (LFloat 1000000.0)))))) (ELit (LString " ms"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "digits") (EBinOp "/" (EVar "ns") (ELit (LFloat 1000000000.0)))))) (ELit (LString " s")))))))
(DTypeSig false "digits" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "digits" ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (ELit (LFloat 999.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (EVar "x")) (EApp (EVar "intToString") (EApp (EVar "roundInt") (EVar "x")))))
(DTypeSig false "widen" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "widen" ((PTuple (PVar "w1") (PVar "w2") (PVar "w3") (PVar "w4") (PVar "w5")) (PTuple (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e"))) (ETuple (EApp (EApp (EVar "max") (EVar "w1")) (EApp (EVar "stringLength") (EVar "a"))) (EApp (EApp (EVar "max") (EVar "w2")) (EApp (EVar "stringLength") (EVar "b"))) (EApp (EApp (EVar "max") (EVar "w3")) (EApp (EVar "stringLength") (EVar "c"))) (EApp (EApp (EVar "max") (EVar "w4")) (EApp (EVar "stringLength") (EVar "d"))) (EApp (EApp (EVar "max") (EVar "w5")) (EApp (EVar "stringLength") (EVar "e")))))
(DTypeSig false "row" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "row" ((PTuple (PVar "w1") (PVar "w2") (PVar "w3") (PVar "w4") (PVar "w5")) (PTuple (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e"))) (EApp (EApp (EVar "join") (ELit (LString "  "))) (EListLit (EApp (EApp (EApp (EVar "padRight") (EVar "w1")) (ELit (LChar " "))) (EVar "a")) (EApp (EApp (EApp (EVar "padLeft") (EVar "w2")) (ELit (LChar " "))) (EVar "b")) (EApp (EApp (EApp (EVar "padLeft") (EVar "w3")) (ELit (LChar " "))) (EVar "c")) (EApp (EApp (EApp (EVar "padRight") (EVar "w4")) (ELit (LChar " "))) (EVar "d")) (EApp (EApp (EApp (EVar "padLeft") (EVar "w5")) (ELit (LChar " "))) (EVar "e")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("float") ((mem "roundInt" false) (mem "toSignificant" false))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("list") ((mem "reverse" false))))
(DUse false (UseGroup ("math") ((mem "median" false))))
(DUse false (UseGroup ("string") ((mem "join" false) (mem "lines" false) (mem "padLeft" false) (mem "padRight" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "seconds" false) (mem "toSecondsFloat" false))))
(DData Public "Options" () ((variant "Options" (ConNamed (field "budget" (TyCon "Duration")) (field "samples" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Options")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Options" ((rf "budget" (PVar "$der$a0")) (rf "samples" (PVar "$der$a1"))) false) (PRec "Options" ((rf "budget" (PVar "$der$b0")) (rf "samples" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Debug" ((TyCon "Options")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Options" ((rf "budget" (PVar "$der$a0")) (rf "samples" (PVar "$der$a1"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Options {")) (ELit (LString " budget = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", samples = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString " }"))))))))
(DTypeSig true "options" (TyCon "Options"))
(DFunDef false "options" () (ERecordCreate "Options" ((fa "budget" (EApp (EVar "seconds") (ELit (LInt 1)))) (fa "samples" (ELit (LInt 10))))))
(DData Public "Measurement" () ((variant "Measurement" (ConNamed (field "name" (TyCon "String")) (field "runs" (TyCon "Int")) (field "nanosPerRun" (TyCon "Float")) (field "sampleNanos" (TyApp (TyCon "List") (TyCon "Float"))) (field "bytesPerRun" (TyCon "Float"))))) ())
(DImpl true "Eq" ((TyCon "Measurement")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Measurement" ((rf "name" (PVar "$der$a0")) (rf "runs" (PVar "$der$a1")) (rf "nanosPerRun" (PVar "$der$a2")) (rf "sampleNanos" (PVar "$der$a3")) (rf "bytesPerRun" (PVar "$der$a4"))) false) (PRec "Measurement" ((rf "name" (PVar "$der$b0")) (rf "runs" (PVar "$der$b1")) (rf "nanosPerRun" (PVar "$der$b2")) (rf "sampleNanos" (PVar "$der$b3")) (rf "bytesPerRun" (PVar "$der$b4"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))))))))
(DImpl true "Debug" ((TyCon "Measurement")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Measurement" ((rf "name" (PVar "$der$a0")) (rf "runs" (PVar "$der$a1")) (rf "nanosPerRun" (PVar "$der$a2")) (rf "sampleNanos" (PVar "$der$a3")) (rf "bytesPerRun" (PVar "$der$a4"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Measurement {")) (ELit (LString " name = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", runs = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", nanosPerRun = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", sampleNanos = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", bytesPerRun = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString " }"))))))))
(DTypeSig true "run" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Measurement")))))
(DFunDef false "run" ((PVar "label") (PVar "f")) (EApp (EApp (EApp (EVar "runWith") (EVar "options")) (EVar "label")) (EVar "f")))
(DTypeSig true "runWith" (TyFun (TyCon "Options") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Measurement"))))))
(DFunDef false "runWith" ((PVar "opts") (PVar "label") (PVar "f")) (EBlock (DoLet false false (PVar "budget") (EApp (EVar "toSecondsFloat") (EFieldAccess (EVar "opts") "budget"))) (DoLet false false (PVar "k") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EFieldAccess (EVar "opts") "samples"))) (DoLet false false (PVar "first") (EApp (EApp (EVar "calibrate") (EBinOp "/" (EVar "budget") (EApp (EVar "intToFloat") (EVar "k")))) (EVar "f"))) (DoExpr (EIf (EBinOp ">=" (EFieldAccess (EVar "first") "batchSeconds") (EVar "budget")) (EApp (EApp (EVar "fromBatches") (EVar "label")) (EListLit (EVar "first"))) (EBlock (DoLet false false (PVar "deadline") (EBinOp "+" (EApp (EVar "monotonicSec") (ELit LUnit)) (EBinOp "*" (ELit (LFloat 2.0)) (EVar "budget")))) (DoExpr (EApp (EApp (EVar "fromBatches") (EVar "label")) (EApp (EApp (EApp (EApp (EVar "takeSamples") (EVar "f")) (EFieldAccess (EVar "first") "batchRuns")) (EVar "k")) (EVar "deadline")))))))))
(DTypeSig true "allocated" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Float")))))
(DFunDef false "allocated" ((PVar "n") (PVar "f")) (EBlock (DoLet false false (PVar "count") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "n"))) (DoLet false false PWild (EApp (EVar "f") (ELit LUnit))) (DoLet false false (PVar "before") (EApp (EVar "allocBytes") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "repeatRuns") (EVar "f")) (EDictApp "count"))) (DoExpr (EBinOp "/" (EBinOp "-" (EApp (EVar "allocBytes") (ELit LUnit)) (EVar "before")) (EApp (EVar "intToFloat") (EDictApp "count"))))))
(DTypeSig false "maxRuns" (TyCon "Int"))
(DFunDef false "maxRuns" () (ELit (LInt 1000000000)))
(DData Private "Batch" () ((variant "Batch" (ConNamed (field "batchRuns" (TyCon "Int")) (field "batchSeconds" (TyCon "Float")) (field "batchBytes" (TyCon "Float"))))) ())
(DTypeSig false "repeatRuns" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit")))))
(DFunDef false "repeatRuns" ((PVar "f") (PVar "n")) (ELetGroup ((lgb "split" (clause ((PVar "k")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 1000))) (EApp (EVar "loop") (EVar "k")) (EBlock (DoExpr (EApp (EVar "split") (EBinOp "/" (EVar "k") (ELit (LInt 2))))) (DoExpr (EApp (EVar "split") (EBinOp "-" (EVar "k") (EBinOp "/" (EVar "k") (ELit (LInt 2)))))))))) (lgb "loop" (clause ((PVar "k")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false PWild (EApp (EVar "f") (ELit LUnit))) (DoExpr (EApp (EVar "loop") (EBinOp "-" (EVar "k") (ELit (LInt 1)))))))))) (EApp (EVar "split") (EVar "n"))))
(DTypeSig false "batch" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Batch")))))
(DFunDef false "batch" ((PVar "f") (PVar "n")) (EBlock (DoLet false false (PVar "t0") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false false (PVar "a0") (EApp (EVar "allocBytes") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "repeatRuns") (EVar "f")) (EVar "n"))) (DoLet false false (PVar "a1") (EApp (EVar "allocBytes") (ELit LUnit))) (DoLet false false (PVar "t1") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoExpr (ERecordCreate "Batch" ((fa "batchRuns" (EVar "n")) (fa "batchSeconds" (EBinOp "-" (EVar "t1") (EVar "t0"))) (fa "batchBytes" (EBinOp "-" (EVar "a1") (EVar "a0"))))))))
(DTypeSig false "nextRuns" (TyFun (TyCon "Float") (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyCon "Int")))))
(DFunDef false "nextRuns" ((PVar "target") (PVar "n") (PVar "took")) (EBlock (DoLet false false (PVar "predicted") (EIf (EBinOp "<=" (EVar "took") (ELit (LFloat 0.0))) (EBinOp "*" (EVar "n") (ELit (LInt 100))) (EApp (EVar "floatToInt") (EBinOp "*" (EBinOp "/" (EBinOp "*" (EVar "target") (EApp (EVar "intToFloat") (EVar "n"))) (EVar "took")) (ELit (LFloat 1.2)))))) (DoExpr (EApp (EApp (EMethodRef "max") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "min") (EBinOp "*" (EVar "n") (ELit (LInt 100)))) (EApp (EApp (EMethodRef "min") (EVar "predicted")) (EVar "maxRuns")))))))
(DTypeSig false "calibrate" (TyFun (TyCon "Float") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyCon "Batch")))))
(DFunDef false "calibrate" ((PVar "target") (PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "b") (EApp (EApp (EVar "batch") (EVar "f")) (EVar "n"))) (DoExpr (EIf (EBinOp "||" (EBinOp ">=" (EFieldAccess (EVar "b") "batchSeconds") (EVar "target")) (EBinOp ">=" (EVar "n") (EVar "maxRuns"))) (EVar "b") (EApp (EVar "go") (EApp (EApp (EApp (EVar "nextRuns") (EVar "target")) (EVar "n")) (EFieldAccess (EVar "b") "batchSeconds"))))))))) (EApp (EVar "go") (ELit (LInt 1)))))
(DTypeSig false "takeSamples" (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Float") (TyEffect ("Clock" "Env" "Exec" "FileLink" "FileRead" "FileWrite" "Net" "Rand" "Signal" "Stderr" "Stdin" "Stdout") (Some "e") (TyApp (TyCon "List") (TyCon "Batch"))))))))
(DFunDef false "takeSamples" ((PVar "f") (PVar "n") (PVar "k") (PVar "deadline")) (ELetGroup ((lgb "go" (clause ((PVar "left") (PVar "acc")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "left") (ELit (LInt 0))) (EBinOp "&&" (EBinOp "<" (EVar "left") (EVar "k")) (EBinOp ">=" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "deadline")))) (EApp (EVar "reverse") (EVar "acc")) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "left") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "batch") (EVar "f")) (EVar "n")) (EVar "acc"))))))) (EApp (EApp (EVar "go") (EVar "k")) (EListLit))))
(DTypeSig false "fromBatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "Batch")) (TyCon "Measurement"))))
(DFunDef false "fromBatches" ((PVar "label") (PVar "bs")) (EBlock (DoLet false false (PVar "total") (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "batchRuns"))) (EVar "bs")))) (DoLet false false (PVar "perRun") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EBinOp "/" (EBinOp "*" (EFieldAccess (EVar "b") "batchSeconds") (ELit (LFloat 1000000000.0))) (EApp (EVar "intToFloat") (EFieldAccess (EVar "b") "batchRuns"))))) (EVar "bs"))) (DoExpr (ERecordCreate "Measurement" ((fa "name" (EVar "label")) (fa "runs" (EVar "total")) (fa "nanosPerRun" (EApp (EApp (EVar "optionOr") (ELit (LFloat 0.0))) (EApp (EVar "median") (EVar "perRun")))) (fa "sampleNanos" (EVar "perRun")) (fa "bytesPerRun" (EBinOp "/" (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (EFieldAccess (EVar "b") "batchBytes"))) (EVar "bs"))) (EApp (EVar "intToFloat") (EApp (EApp (EMethodRef "max") (ELit (LInt 1))) (EVar "total"))))))))))
(DTypeSig true "table" (TyFun (TyApp (TyCon "List") (TyCon "Measurement")) (TyCon "String")))
(DFunDef false "table" ((PVar "ms")) (EBlock (DoLet false false (PVar "rows") (EBinOp "::" (ETuple (ELit (LString "name")) (ELit (LString "runs")) (ELit (LString "time/run")) (ELit (LString "fastest to slowest")) (ELit (LString "B/run"))) (EApp (EApp (EMethodRef "map") (EVar "cells")) (EVar "ms")))) (DoLet false false (PVar "widths") (EApp (EApp (EApp (EMethodRef "fold") (EVar "widen")) (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EVar "rows"))) (DoExpr (EApp (EApp (EVar "join") (ELit (LString "\n"))) (EApp (EApp (EMethodRef "map") (EApp (EVar "row") (EVar "widths"))) (EVar "rows"))))))
(DTypeSig true "json" (TyFun (TyCon "Measurement") (TyCon "Json")))
(DFunDef false "json" ((PVar "m")) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "name")) (EApp (EVar "JString") (EFieldAccess (EVar "m") "name"))) (ETuple (ELit (LString "runs")) (EApp (EVar "JInt") (EFieldAccess (EVar "m") "runs"))) (ETuple (ELit (LString "nanosPerRun")) (EApp (EVar "JFloat") (EFieldAccess (EVar "m") "nanosPerRun"))) (ETuple (ELit (LString "sampleNanos")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JFloat")) (EFieldAccess (EVar "m") "sampleNanos")))) (ETuple (ELit (LString "bytesPerRun")) (EApp (EVar "JFloat") (EFieldAccess (EVar "m") "bytesPerRun"))))))
(DImpl true "Display" ((TyCon "Measurement")) () ((im "display" ((PVar "m")) (EBlock (DoLet false false (PTuple (PVar "label") (PVar "count") (PVar "time") (PVar "range") (PVar "bytes")) (EApp (EVar "cells") (EVar "m"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "label"))) (ELit (LString "   "))) (EApp (EVar "$core.display") (EDictApp "count"))) (ELit (LString " runs   "))) (EApp (EVar "$core.display") (EVar "time"))) (ELit (LString "/run ("))) (EApp (EVar "$core.display") (EVar "range"))) (ELit (LString ")   "))) (EApp (EVar "$core.display") (EVar "bytes"))) (ELit (LString " B/run"))))))))
(DTypeSig false "cells" (TyFun (TyCon "Measurement") (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String"))))
(DFunDef false "cells" ((PVar "m")) (ETuple (EFieldAccess (EVar "m") "name") (EApp (EVar "intToString") (EFieldAccess (EVar "m") "runs")) (EApp (EVar "timeText") (EFieldAccess (EVar "m") "nanosPerRun")) (EApp (EVar "rangeText") (EFieldAccess (EVar "m") "sampleNanos")) (EApp (EVar "intToString") (EApp (EVar "roundInt") (EFieldAccess (EVar "m") "bytesPerRun")))))
(DTypeSig false "rangeText" (TyFun (TyApp (TyCon "List") (TyCon "Float")) (TyCon "String")))
(DFunDef false "rangeText" ((PVar "xs")) (EMatch (ETuple (EApp (EDictApp "minimum") (EVar "xs")) (EApp (EDictApp "maximum") (EVar "xs"))) (arm (PTuple (PCon "Some" (PVar "lo")) (PCon "Some" (PVar "hi"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "timeText") (EVar "lo")))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EApp (EVar "timeText") (EVar "hi")))) (ELit (LString "")))) (arm PWild () (ELit (LString "no samples")))))
(DTypeSig false "timeText" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "timeText" ((PVar "ns")) (EIf (EBinOp "<" (EVar "ns") (ELit (LFloat 999.5))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "digits") (EVar "ns")))) (ELit (LString " ns"))) (EIf (EBinOp "<" (EVar "ns") (ELit (LFloat 999500.0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "digits") (EBinOp "/" (EVar "ns") (ELit (LFloat 1000.0)))))) (ELit (LString " µs"))) (EIf (EBinOp "<" (EVar "ns") (ELit (LFloat 999500000.0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "digits") (EBinOp "/" (EVar "ns") (ELit (LFloat 1000000.0)))))) (ELit (LString " ms"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "digits") (EBinOp "/" (EVar "ns") (ELit (LFloat 1000000000.0)))))) (ELit (LString " s")))))))
(DTypeSig false "digits" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "digits" ((PVar "x")) (EIf (EBinOp "<" (EVar "x") (ELit (LFloat 999.5))) (EApp (EApp (EVar "toSignificant") (ELit (LInt 3))) (EVar "x")) (EApp (EVar "intToString") (EApp (EVar "roundInt") (EVar "x")))))
(DTypeSig false "widen" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "widen" ((PTuple (PVar "w1") (PVar "w2") (PVar "w3") (PVar "w4") (PVar "w5")) (PTuple (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e"))) (ETuple (EApp (EApp (EMethodRef "max") (EVar "w1")) (EApp (EVar "stringLength") (EVar "a"))) (EApp (EApp (EMethodRef "max") (EVar "w2")) (EApp (EVar "stringLength") (EVar "b"))) (EApp (EApp (EMethodRef "max") (EVar "w3")) (EApp (EVar "stringLength") (EVar "c"))) (EApp (EApp (EMethodRef "max") (EVar "w4")) (EApp (EVar "stringLength") (EVar "d"))) (EApp (EApp (EMethodRef "max") (EVar "w5")) (EApp (EVar "stringLength") (EVar "e")))))
(DTypeSig false "row" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String") (TyCon "String")) (TyCon "String"))))
(DFunDef false "row" ((PTuple (PVar "w1") (PVar "w2") (PVar "w3") (PVar "w4") (PVar "w5")) (PTuple (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e"))) (EApp (EApp (EVar "join") (ELit (LString "  "))) (EListLit (EApp (EApp (EApp (EVar "padRight") (EVar "w1")) (ELit (LChar " "))) (EVar "a")) (EApp (EApp (EApp (EVar "padLeft") (EVar "w2")) (ELit (LChar " "))) (EVar "b")) (EApp (EApp (EApp (EVar "padLeft") (EVar "w3")) (ELit (LChar " "))) (EVar "c")) (EApp (EApp (EApp (EVar "padRight") (EVar "w4")) (ELit (LChar " "))) (EVar "d")) (EApp (EApp (EApp (EVar "padLeft") (EVar "w5")) (ELit (LChar " "))) (EVar "e")))))
