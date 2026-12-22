# META
source_lines=233
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/benchmark.mdk`.
--
-- No assertion reads a wall-clock figure. The timed rows check the shape of
-- a measurement under a 20 ms budget; the allocation rows compare bands and
-- ratios over windows of hundreds of kilobytes, since a small window can
-- read 0; the rendering rows use measurements built by hand. The
-- allocation counter has no WebAssembly lowering, so this file stays off
-- the Wasm suite.

import benchmark.{
  Measurement(..), Options(..), allocated, json, nextRuns, options, runWith,
  table
}
import json.{render}
import string.{lines}
import test.{
  expectAll, expectAtLeast, expectAtMost, expectEach, expectEqual,
  expectSatisfies
}
import time.duration.{millis, seconds}

quick : Options
quick = { options | budget = millis 20, samples = 3 }

-- A measurement with the given time per run, samples and bytes per run.
measured : String -> Float -> List Float -> Float -> Measurement
measured label ns samples bytes = Measurement {
  name = label,
  runs = 100,
  nanosPerRun = ns,
  sampleNanos = samples,
  bytesPerRun = bytes,
}

-- The time column of a measurement whose every figure is `ns`.
timeOf : Float -> String
timeOf ns = display (measured "x" ns [ns] 0.0)

-- Counts a call, then waits 30 ms on the clock. It waits by reading the
-- clock, since the interpreter's test runner does not sleep.
slowCall : Ref Int -> Unit -> <Clock> Unit
slowCall calls _ =
  calls := !calls + 1
  waitUntil (monotonicSec () + 0.03)

-- Polls in bursts of at most 1000, so the call depth stays small on the
-- tree evaluator, which has no tail calls.
waitUntil : Float -> <Clock> Unit
waitUntil t = wait ()
  where
    wait _ = if poll 1000 then () else wait ()
    poll k = monotonicSec () >= t || k > 0 && poll (k - 1)

-- # Measuring

test "the default options are one second in ten samples" =
  expectEqual Options { budget = seconds 1, samples = 10 } options

test "a measurement of an empty function has the shape the options ask for" =
  let m = runWith quick "empty" (_ => ())
  let count = length m.sampleNanos
  expectEach [
    ("name", expectEqual "empty" m.name),
    ("at least one run", expectAtLeast 1 m.runs),
    ("at least one sample", expectAtLeast 1 count),
    ("at most three samples", expectAtMost 3 count),
    ("runs split evenly over the samples", expectEqual 0 (m.runs % count)),
    (
      "no negative sample",
      expectSatisfies "every sample >= 0" (all (>= 0.0)) m.sampleNanos,
    ),
    (
      "median at least the fastest sample",
      expectAtLeast (optionOr 0.0 (minimum m.sampleNanos)) m.nanosPerRun,
    ),
    (
      "median at most the slowest sample",
      expectAtMost (optionOr 0.0 (maximum m.sampleNanos)) m.nanosPerRun,
    ),
  ]

test "the function runs more often than the timed runs count" =
  let calls = Ref 0
  let m = runWith quick "count" (_ => calls := !calls + 1)
  expectAtLeast (m.runs + 1) !calls

test "a function slower than the whole budget runs once, as the only sample" =
  let calls = Ref 0
  let m = runWith { quick | budget = millis 5 } "slow" (slowCall calls)
  expectEach [
    ("one run", expectEqual 1 m.runs),
    ("one sample", expectEqual 1 (length m.sampleNanos)),
    ("called once", expectEqual 1 !calls),
  ]

test "a sample count below one counts as one" =
  let m = runWith { quick | samples = 0 } "zero" (_ => ())
  expectEqual 1 (length m.sampleNanos)

-- # Choosing the run count

test "the run count grows by the prediction, within its bounds" = expectEach [
  ("the prediction plus a fifth", expectEqual 240 (nextRuns 1.0 100 0.5)),
  ("at least one more run", expectEqual 6 (nextRuns 1.0 5 10.0)),
  ("at most a hundredfold", expectEqual 1000 (nextRuns 1.0 10 1e-06)),
  (
    "never past a billion",
    expectEqual 1000000000 (nextRuns 1.0 50000000 0.0001),
  ),
  ("a hundredfold after a zero reading", expectEqual 700 (nextRuns 1.0 7 0.0)),
]

-- # Allocation

test "allocation grows with the work and is near zero for no work" =
  let small = [1..=2000]
  let large = [1..=20000]
  let smallBytes = allocated 10 (_ => map (+ 1) small)
  let largeBytes = allocated 10 (_ => map (+ 1) large)
  let noBytes = allocated 10 (_ => ())
  expectEach [
    ("two words a cons cell at least", expectAtLeast 32000.0 smallBytes),
    (
      "ten times the list, five times the bytes",
      expectAtLeast (5.0 * smallBytes) largeBytes,
    ),
    ("no work, a hundredth at most", expectAtMost (largeBytes / 100.0) noBytes),
  ]

test "a count below one counts as one" =
  expectAtLeast 0.0 (allocated 0 (_ => ()))

test "a hundred thousand runs stay within the tree evaluator's call depth" =
  let calls = Ref 0
  let bytes = allocated 100000 (_ => calls := !calls + 1)
  expectAll [expectEqual 100001 !calls, expectAtLeast 0.0 bytes]

test "a measurement reports the bytes each run allocates" =
  let xs = [1..=10000]
  let m = runWith quick "map" (_ => map (+ 1) xs)
  expectAtLeast 160000.0 m.bytesPerRun

-- # Rendering

test "times take the unit that keeps three digits below 1000" = expectEach [
  (
    "below a nanosecond",
    expectEqual
      "x   100 runs   0.25 ns/run (0.25 ns to 0.25 ns)   0 B/run"
      (timeOf 0.25),
  ),
  (
    "nanoseconds",
    expectEqual
      "x   100 runs   76.8 ns/run (76.8 ns to 76.8 ns)   0 B/run"
      (timeOf 76.84),
  ),
  (
    "just under a microsecond",
    expectEqual
      "x   100 runs   999 ns/run (999 ns to 999 ns)   0 B/run"
      (timeOf 999.4),
  ),
  (
    "rounds up to a microsecond",
    expectEqual
      "x   100 runs   1 µs/run (1 µs to 1 µs)   0 B/run"
      (timeOf 999.6),
  ),
  (
    "microseconds",
    expectEqual
      "x   100 runs   29.8 µs/run (29.8 µs to 29.8 µs)   0 B/run"
      (timeOf 29800.0),
  ),
  (
    "milliseconds",
    expectEqual
      "x   100 runs   1.23 ms/run (1.23 ms to 1.23 ms)   0 B/run"
      (timeOf 1234567.0),
  ),
  (
    "seconds",
    expectEqual
      "x   100 runs   2.5 s/run (2.5 s to 2.5 s)   0 B/run"
      (timeOf 2500000000.0),
  ),
  (
    "whole seconds from 1000 up",
    expectEqual
      "x   100 runs   1500 s/run (1500 s to 1500 s)   0 B/run"
      (timeOf 1.5e+12),
  ),
]

test "a line shows the sample range and whole bytes per run" = expectEach [
  (
    "fastest to slowest, half a byte rounded up",
    expectEqual
      "sum   100 runs   29.8 µs/run (24.9 µs to 31 µs)   64 B/run"
      (display (measured "sum" 29800.0 [31000.0, 24900.0, 29800.0] 63.5)),
  ),
  (
    "no samples",
    expectEqual
      "none   100 runs   0 ns/run (no samples)   0 B/run"
      (display (measured "none" 0.0 [] 0.4)),
  ),
]

test "a table has a header and one aligned row per measurement" =
  let t = table [
    measured "empty" 76.8 [71.6, 80.2] 0.0,
    measured "build 10,000 cons" 658000.0 [564000.0, 700000.0] 320037.0,
  ]
  expectAll [
    expectEqual
      [
        "name               runs  time/run  fastest to slowest   B/run",
        "empty               100   76.8 ns  71.6 ns to 80.2 ns       0",
        "build 10,000 cons   100    658 µs  564 µs to 700 µs    320037",
      ]
      (lines t),
    expectEqual [61, 61, 61] (map stringLength (lines t)),
  ]

test "a table of no measurements is its header" =
  expectEqual "name  runs  time/run  fastest to slowest  B/run" (table [])

test "the JSON object carries the record's fields" =
  expectEqual
    "{\"name\":\"fib 20\",\"runs\":100,\"nanosPerRun\":565000.5,\"sampleNanos\":[543000.0,590000.25],\"bytesPerRun\":0.0}"
    (render (json (measured "fib 20" 565000.5 [543000.0, 590000.25] 0.0)))
# DESUGAR
(DUse false (UseGroup ("benchmark") ((mem "Measurement" true) (mem "Options" true) (mem "allocated" false) (mem "json" false) (mem "nextRuns" false) (mem "options" false) (mem "runWith" false) (mem "table" false))))
(DUse false (UseGroup ("json") ((mem "render" false))))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectSatisfies" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false) (mem "seconds" false))))
(DTypeSig false "quick" (TyCon "Options"))
(DFunDef false "quick" () (ERecordUpdate (EVar "options") ((fa "budget" (EApp (EVar "millis") (ELit (LInt 20)))) (fa "samples" (ELit (LInt 3))))))
(DTypeSig false "measured" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyApp (TyCon "List") (TyCon "Float")) (TyFun (TyCon "Float") (TyCon "Measurement"))))))
(DFunDef false "measured" ((PVar "label") (PVar "ns") (PVar "samples") (PVar "bytes")) (ERecordCreate "Measurement" ((fa "name" (EVar "label")) (fa "runs" (ELit (LInt 100))) (fa "nanosPerRun" (EVar "ns")) (fa "sampleNanos" (EVar "samples")) (fa "bytesPerRun" (EVar "bytes")))))
(DTypeSig false "timeOf" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "timeOf" ((PVar "ns")) (EApp (EVar "display") (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "x"))) (EVar "ns")) (EListLit (EVar "ns"))) (ELit (LFloat 0.0)))))
(DTypeSig false "slowCall" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Unit")))))
(DFunDef false "slowCall" ((PVar "calls") PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "waitUntil") (EBinOp "+" (EApp (EVar "monotonicSec") (ELit LUnit)) (ELit (LFloat 0.03)))))))
(DTypeSig false "waitUntil" (TyFun (TyCon "Float") (TyEffect ("Clock") None (TyCon "Unit"))))
(DFunDef false "waitUntil" ((PVar "t")) (ELetGroup ((lgb "wait" (clause (PWild) (EIf (EApp (EVar "poll") (ELit (LInt 1000))) (ELit LUnit) (EApp (EVar "wait") (ELit LUnit))))) (lgb "poll" (clause ((PVar "k")) (EBinOp "||" (EBinOp ">=" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "t")) (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EApp (EVar "poll") (EBinOp "-" (EVar "k") (ELit (LInt 1))))))))) (EApp (EVar "wait") (ELit LUnit))))
(DTest false "the default options are one second in ten samples" (EApp (EApp (EVar "expectEqual") (ERecordCreate "Options" ((fa "budget" (EApp (EVar "seconds") (ELit (LInt 1)))) (fa "samples" (ELit (LInt 10)))))) (EVar "options")))
(DTest false "a measurement of an empty function has the shape the options ask for" (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (EVar "quick")) (ELit (LString "empty"))) (ELam (PWild) (ELit LUnit)))) (DoLet false false (PVar "count") (EApp (EVar "length") (EFieldAccess (EVar "m") "sampleNanos"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "name")) (EApp (EApp (EVar "expectEqual") (ELit (LString "empty"))) (EFieldAccess (EVar "m") "name"))) (ETuple (ELit (LString "at least one run")) (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 1))) (EFieldAccess (EVar "m") "runs"))) (ETuple (ELit (LString "at least one sample")) (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 1))) (EVar "count"))) (ETuple (ELit (LString "at most three samples")) (EApp (EApp (EVar "expectAtMost") (ELit (LInt 3))) (EVar "count"))) (ETuple (ELit (LString "runs split evenly over the samples")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EBinOp "%" (EFieldAccess (EVar "m") "runs") (EVar "count")))) (ETuple (ELit (LString "no negative sample")) (EApp (EApp (EApp (EVar "expectSatisfies") (ELit (LString "every sample >= 0"))) (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LFloat 0.0)))))) (EFieldAccess (EVar "m") "sampleNanos"))) (ETuple (ELit (LString "median at least the fastest sample")) (EApp (EApp (EVar "expectAtLeast") (EApp (EApp (EVar "optionOr") (ELit (LFloat 0.0))) (EApp (EVar "minimum") (EFieldAccess (EVar "m") "sampleNanos")))) (EFieldAccess (EVar "m") "nanosPerRun"))) (ETuple (ELit (LString "median at most the slowest sample")) (EApp (EApp (EVar "expectAtMost") (EApp (EApp (EVar "optionOr") (ELit (LFloat 0.0))) (EApp (EVar "maximum") (EFieldAccess (EVar "m") "sampleNanos")))) (EFieldAccess (EVar "m") "nanosPerRun"))))))))
(DTest false "the function runs more often than the timed runs count" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (EVar "quick")) (ELit (LString "count"))) (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))))) (DoExpr (EApp (EApp (EVar "expectAtLeast") (EBinOp "+" (EFieldAccess (EVar "m") "runs") (ELit (LInt 1)))) (EUnOp "!" (EVar "calls"))))))
(DTest false "a function slower than the whole budget runs once, as the only sample" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (ERecordUpdate (EVar "quick") ((fa "budget" (EApp (EVar "millis") (ELit (LInt 5))))))) (ELit (LString "slow"))) (EApp (EVar "slowCall") (EVar "calls")))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "one run")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EFieldAccess (EVar "m") "runs"))) (ETuple (ELit (LString "one sample")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "length") (EFieldAccess (EVar "m") "sampleNanos")))) (ETuple (ELit (LString "called once")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EUnOp "!" (EVar "calls")))))))))
(DTest false "a sample count below one counts as one" (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (ERecordUpdate (EVar "quick") ((fa "samples" (ELit (LInt 0)))))) (ELit (LString "zero"))) (ELam (PWild) (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "length") (EFieldAccess (EVar "m") "sampleNanos"))))))
(DTest false "the run count grows by the prediction, within its bounds" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "the prediction plus a fifth")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 240))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 100))) (ELit (LFloat 0.5))))) (ETuple (ELit (LString "at least one more run")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 6))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 5))) (ELit (LFloat 10.0))))) (ETuple (ELit (LString "at most a hundredfold")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 10))) (ELit (LFloat 1e-06))))) (ETuple (ELit (LString "never past a billion")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000000))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 50000000))) (ELit (LFloat 0.0001))))) (ETuple (ELit (LString "a hundredfold after a zero reading")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 700))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 7))) (ELit (LFloat 0.0))))))))
(DTest false "allocation grows with the work and is near zero for no work" (EBlock (DoLet false false (PVar "small") (ERangeList (ELit (LInt 1)) (ELit (LInt 2000)) true)) (DoLet false false (PVar "large") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoLet false false (PVar "smallBytes") (EApp (EApp (EVar "allocated") (ELit (LInt 10))) (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "small"))))) (DoLet false false (PVar "largeBytes") (EApp (EApp (EVar "allocated") (ELit (LInt 10))) (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "large"))))) (DoLet false false (PVar "noBytes") (EApp (EApp (EVar "allocated") (ELit (LInt 10))) (ELam (PWild) (ELit LUnit)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two words a cons cell at least")) (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 32000.0))) (EVar "smallBytes"))) (ETuple (ELit (LString "ten times the list, five times the bytes")) (EApp (EApp (EVar "expectAtLeast") (EBinOp "*" (ELit (LFloat 5.0)) (EVar "smallBytes"))) (EVar "largeBytes"))) (ETuple (ELit (LString "no work, a hundredth at most")) (EApp (EApp (EVar "expectAtMost") (EBinOp "/" (EVar "largeBytes") (ELit (LFloat 100.0)))) (EVar "noBytes"))))))))
(DTest false "a count below one counts as one" (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 0.0))) (EApp (EApp (EVar "allocated") (ELit (LInt 0))) (ELam (PWild) (ELit LUnit)))))
(DTest false "a hundred thousand runs stay within the tree evaluator's call depth" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "bytes") (EApp (EApp (EVar "allocated") (ELit (LInt 100000))) (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 100001))) (EUnOp "!" (EVar "calls"))) (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 0.0))) (EVar "bytes")))))))
(DTest false "a measurement reports the bytes each run allocates" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 10000)) true)) (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (EVar "quick")) (ELit (LString "map"))) (ELam (PWild) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "xs"))))) (DoExpr (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 160000.0))) (EFieldAccess (EVar "m") "bytesPerRun")))))
(DTest false "times take the unit that keeps three digits below 1000" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "below a nanosecond")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   0.25 ns/run (0.25 ns to 0.25 ns)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 0.25))))) (ETuple (ELit (LString "nanoseconds")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   76.8 ns/run (76.8 ns to 76.8 ns)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 76.84))))) (ETuple (ELit (LString "just under a microsecond")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   999 ns/run (999 ns to 999 ns)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 999.4))))) (ETuple (ELit (LString "rounds up to a microsecond")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   1 µs/run (1 µs to 1 µs)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 999.6))))) (ETuple (ELit (LString "microseconds")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   29.8 µs/run (29.8 µs to 29.8 µs)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 29800.0))))) (ETuple (ELit (LString "milliseconds")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   1.23 ms/run (1.23 ms to 1.23 ms)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 1234567.0))))) (ETuple (ELit (LString "seconds")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   2.5 s/run (2.5 s to 2.5 s)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 2500000000.0))))) (ETuple (ELit (LString "whole seconds from 1000 up")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   1500 s/run (1500 s to 1500 s)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 1.5e+12))))))))
(DTest false "a line shows the sample range and whole bytes per run" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "fastest to slowest, half a byte rounded up")) (EApp (EApp (EVar "expectEqual") (ELit (LString "sum   100 runs   29.8 µs/run (24.9 µs to 31 µs)   64 B/run"))) (EApp (EVar "display") (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "sum"))) (ELit (LFloat 29800.0))) (EListLit (ELit (LFloat 31000.0)) (ELit (LFloat 24900.0)) (ELit (LFloat 29800.0)))) (ELit (LFloat 63.5)))))) (ETuple (ELit (LString "no samples")) (EApp (EApp (EVar "expectEqual") (ELit (LString "none   100 runs   0 ns/run (no samples)   0 B/run"))) (EApp (EVar "display") (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "none"))) (ELit (LFloat 0.0))) (EListLit)) (ELit (LFloat 0.4)))))))))
(DTest false "a table has a header and one aligned row per measurement" (EBlock (DoLet false false (PVar "t") (EApp (EVar "table") (EListLit (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "empty"))) (ELit (LFloat 76.8))) (EListLit (ELit (LFloat 71.6)) (ELit (LFloat 80.2)))) (ELit (LFloat 0.0))) (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "build 10,000 cons"))) (ELit (LFloat 658000.0))) (EListLit (ELit (LFloat 564000.0)) (ELit (LFloat 700000.0)))) (ELit (LFloat 320037.0)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "name               runs  time/run  fastest to slowest   B/run")) (ELit (LString "empty               100   76.8 ns  71.6 ns to 80.2 ns       0")) (ELit (LString "build 10,000 cons   100    658 µs  564 µs to 700 µs    320037")))) (EApp (EVar "lines") (EVar "t"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 61)) (ELit (LInt 61)) (ELit (LInt 61)))) (EApp (EApp (EVar "map") (EVar "stringLength")) (EApp (EVar "lines") (EVar "t")))))))))
(DTest false "a table of no measurements is its header" (EApp (EApp (EVar "expectEqual") (ELit (LString "name  runs  time/run  fastest to slowest  B/run"))) (EApp (EVar "table") (EListLit))))
(DTest false "the JSON object carries the record's fields" (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"name\":\"fib 20\",\"runs\":100,\"nanosPerRun\":565000.5,\"sampleNanos\":[543000.0,590000.25],\"bytesPerRun\":0.0}"))) (EApp (EVar "render") (EApp (EVar "json") (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "fib 20"))) (ELit (LFloat 565000.5))) (EListLit (ELit (LFloat 543000.0)) (ELit (LFloat 590000.25)))) (ELit (LFloat 0.0)))))))
# MARK
(DUse false (UseGroup ("benchmark") ((mem "Measurement" true) (mem "Options" true) (mem "allocated" false) (mem "json" false) (mem "nextRuns" false) (mem "options" false) (mem "runWith" false) (mem "table" false))))
(DUse false (UseGroup ("json") ((mem "render" false))))
(DUse false (UseGroup ("string") ((mem "lines" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectSatisfies" false))))
(DUse false (UseGroup ("time" "duration") ((mem "millis" false) (mem "seconds" false))))
(DTypeSig false "quick" (TyCon "Options"))
(DFunDef false "quick" () (ERecordUpdate (EVar "options") ((fa "budget" (EApp (EVar "millis") (ELit (LInt 20)))) (fa "samples" (ELit (LInt 3))))))
(DTypeSig false "measured" (TyFun (TyCon "String") (TyFun (TyCon "Float") (TyFun (TyApp (TyCon "List") (TyCon "Float")) (TyFun (TyCon "Float") (TyCon "Measurement"))))))
(DFunDef false "measured" ((PVar "label") (PVar "ns") (PVar "samples") (PVar "bytes")) (ERecordCreate "Measurement" ((fa "name" (EVar "label")) (fa "runs" (ELit (LInt 100))) (fa "nanosPerRun" (EVar "ns")) (fa "sampleNanos" (EVar "samples")) (fa "bytesPerRun" (EVar "bytes")))))
(DTypeSig false "timeOf" (TyFun (TyCon "Float") (TyCon "String")))
(DFunDef false "timeOf" ((PVar "ns")) (EApp (EMethodRef "display") (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "x"))) (EVar "ns")) (EListLit (EVar "ns"))) (ELit (LFloat 0.0)))))
(DTypeSig false "slowCall" (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Unit")))))
(DFunDef false "slowCall" ((PVar "calls") PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "waitUntil") (EBinOp "+" (EApp (EVar "monotonicSec") (ELit LUnit)) (ELit (LFloat 0.03)))))))
(DTypeSig false "waitUntil" (TyFun (TyCon "Float") (TyEffect ("Clock") None (TyCon "Unit"))))
(DFunDef false "waitUntil" ((PVar "t")) (ELetGroup ((lgb "wait" (clause (PWild) (EIf (EApp (EVar "poll") (ELit (LInt 1000))) (ELit LUnit) (EApp (EVar "wait") (ELit LUnit))))) (lgb "poll" (clause ((PVar "k")) (EBinOp "||" (EBinOp ">=" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "t")) (EBinOp "&&" (EBinOp ">" (EVar "k") (ELit (LInt 0))) (EApp (EVar "poll") (EBinOp "-" (EVar "k") (ELit (LInt 1))))))))) (EApp (EVar "wait") (ELit LUnit))))
(DTest false "the default options are one second in ten samples" (EApp (EApp (EVar "expectEqual") (ERecordCreate "Options" ((fa "budget" (EApp (EVar "seconds") (ELit (LInt 1)))) (fa "samples" (ELit (LInt 10)))))) (EVar "options")))
(DTest false "a measurement of an empty function has the shape the options ask for" (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (EVar "quick")) (ELit (LString "empty"))) (ELam (PWild) (ELit LUnit)))) (DoLet false false (PVar "count") (EApp (EMethodRef "length") (EFieldAccess (EVar "m") "sampleNanos"))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "name")) (EApp (EApp (EVar "expectEqual") (ELit (LString "empty"))) (EFieldAccess (EVar "m") "name"))) (ETuple (ELit (LString "at least one run")) (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 1))) (EFieldAccess (EVar "m") "runs"))) (ETuple (ELit (LString "at least one sample")) (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 1))) (EDictApp "count"))) (ETuple (ELit (LString "at most three samples")) (EApp (EApp (EVar "expectAtMost") (ELit (LInt 3))) (EDictApp "count"))) (ETuple (ELit (LString "runs split evenly over the samples")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EBinOp "%" (EFieldAccess (EVar "m") "runs") (EDictApp "count")))) (ETuple (ELit (LString "no negative sample")) (EApp (EApp (EApp (EVar "expectSatisfies") (ELit (LString "every sample >= 0"))) (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">=" (EVar "$sec$s") (ELit (LFloat 0.0)))))) (EFieldAccess (EVar "m") "sampleNanos"))) (ETuple (ELit (LString "median at least the fastest sample")) (EApp (EApp (EVar "expectAtLeast") (EApp (EApp (EVar "optionOr") (ELit (LFloat 0.0))) (EApp (EDictApp "minimum") (EFieldAccess (EVar "m") "sampleNanos")))) (EFieldAccess (EVar "m") "nanosPerRun"))) (ETuple (ELit (LString "median at most the slowest sample")) (EApp (EApp (EVar "expectAtMost") (EApp (EApp (EVar "optionOr") (ELit (LFloat 0.0))) (EApp (EDictApp "maximum") (EFieldAccess (EVar "m") "sampleNanos")))) (EFieldAccess (EVar "m") "nanosPerRun"))))))))
(DTest false "the function runs more often than the timed runs count" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (EVar "quick")) (ELit (LString "count"))) (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))))) (DoExpr (EApp (EApp (EVar "expectAtLeast") (EBinOp "+" (EFieldAccess (EVar "m") "runs") (ELit (LInt 1)))) (EUnOp "!" (EVar "calls"))))))
(DTest false "a function slower than the whole budget runs once, as the only sample" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (ERecordUpdate (EVar "quick") ((fa "budget" (EApp (EVar "millis") (ELit (LInt 5))))))) (ELit (LString "slow"))) (EApp (EVar "slowCall") (EVar "calls")))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "one run")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EFieldAccess (EVar "m") "runs"))) (ETuple (ELit (LString "one sample")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EMethodRef "length") (EFieldAccess (EVar "m") "sampleNanos")))) (ETuple (ELit (LString "called once")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EUnOp "!" (EVar "calls")))))))))
(DTest false "a sample count below one counts as one" (EBlock (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (ERecordUpdate (EVar "quick") ((fa "samples" (ELit (LInt 0)))))) (ELit (LString "zero"))) (ELam (PWild) (ELit LUnit)))) (DoExpr (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EMethodRef "length") (EFieldAccess (EVar "m") "sampleNanos"))))))
(DTest false "the run count grows by the prediction, within its bounds" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "the prediction plus a fifth")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 240))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 100))) (ELit (LFloat 0.5))))) (ETuple (ELit (LString "at least one more run")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 6))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 5))) (ELit (LFloat 10.0))))) (ETuple (ELit (LString "at most a hundredfold")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 10))) (ELit (LFloat 1e-06))))) (ETuple (ELit (LString "never past a billion")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000000000))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 50000000))) (ELit (LFloat 0.0001))))) (ETuple (ELit (LString "a hundredfold after a zero reading")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 700))) (EApp (EApp (EApp (EVar "nextRuns") (ELit (LFloat 1.0))) (ELit (LInt 7))) (ELit (LFloat 0.0))))))))
(DTest false "allocation grows with the work and is near zero for no work" (EBlock (DoLet false false (PVar "small") (ERangeList (ELit (LInt 1)) (ELit (LInt 2000)) true)) (DoLet false false (PVar "large") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (DoLet false false (PVar "smallBytes") (EApp (EApp (EVar "allocated") (ELit (LInt 10))) (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "small"))))) (DoLet false false (PVar "largeBytes") (EApp (EApp (EVar "allocated") (ELit (LInt 10))) (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "large"))))) (DoLet false false (PVar "noBytes") (EApp (EApp (EVar "allocated") (ELit (LInt 10))) (ELam (PWild) (ELit LUnit)))) (DoExpr (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "two words a cons cell at least")) (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 32000.0))) (EVar "smallBytes"))) (ETuple (ELit (LString "ten times the list, five times the bytes")) (EApp (EApp (EVar "expectAtLeast") (EBinOp "*" (ELit (LFloat 5.0)) (EVar "smallBytes"))) (EVar "largeBytes"))) (ETuple (ELit (LString "no work, a hundredth at most")) (EApp (EApp (EVar "expectAtMost") (EBinOp "/" (EVar "largeBytes") (ELit (LFloat 100.0)))) (EVar "noBytes"))))))))
(DTest false "a count below one counts as one" (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 0.0))) (EApp (EApp (EVar "allocated") (ELit (LInt 0))) (ELam (PWild) (ELit LUnit)))))
(DTest false "a hundred thousand runs stay within the tree evaluator's call depth" (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "bytes") (EApp (EApp (EVar "allocated") (ELit (LInt 100000))) (ELam (PWild) (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 100001))) (EUnOp "!" (EVar "calls"))) (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 0.0))) (EVar "bytes")))))))
(DTest false "a measurement reports the bytes each run allocates" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 10000)) true)) (DoLet false false (PVar "m") (EApp (EApp (EApp (EVar "runWith") (EVar "quick")) (ELit (LString "map"))) (ELam (PWild) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "xs"))))) (DoExpr (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 160000.0))) (EFieldAccess (EVar "m") "bytesPerRun")))))
(DTest false "times take the unit that keeps three digits below 1000" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "below a nanosecond")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   0.25 ns/run (0.25 ns to 0.25 ns)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 0.25))))) (ETuple (ELit (LString "nanoseconds")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   76.8 ns/run (76.8 ns to 76.8 ns)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 76.84))))) (ETuple (ELit (LString "just under a microsecond")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   999 ns/run (999 ns to 999 ns)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 999.4))))) (ETuple (ELit (LString "rounds up to a microsecond")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   1 µs/run (1 µs to 1 µs)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 999.6))))) (ETuple (ELit (LString "microseconds")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   29.8 µs/run (29.8 µs to 29.8 µs)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 29800.0))))) (ETuple (ELit (LString "milliseconds")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   1.23 ms/run (1.23 ms to 1.23 ms)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 1234567.0))))) (ETuple (ELit (LString "seconds")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   2.5 s/run (2.5 s to 2.5 s)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 2500000000.0))))) (ETuple (ELit (LString "whole seconds from 1000 up")) (EApp (EApp (EVar "expectEqual") (ELit (LString "x   100 runs   1500 s/run (1500 s to 1500 s)   0 B/run"))) (EApp (EVar "timeOf") (ELit (LFloat 1.5e+12))))))))
(DTest false "a line shows the sample range and whole bytes per run" (EApp (EVar "expectEach") (EListLit (ETuple (ELit (LString "fastest to slowest, half a byte rounded up")) (EApp (EApp (EVar "expectEqual") (ELit (LString "sum   100 runs   29.8 µs/run (24.9 µs to 31 µs)   64 B/run"))) (EApp (EMethodRef "display") (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "sum"))) (ELit (LFloat 29800.0))) (EListLit (ELit (LFloat 31000.0)) (ELit (LFloat 24900.0)) (ELit (LFloat 29800.0)))) (ELit (LFloat 63.5)))))) (ETuple (ELit (LString "no samples")) (EApp (EApp (EVar "expectEqual") (ELit (LString "none   100 runs   0 ns/run (no samples)   0 B/run"))) (EApp (EMethodRef "display") (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "none"))) (ELit (LFloat 0.0))) (EListLit)) (ELit (LFloat 0.4)))))))))
(DTest false "a table has a header and one aligned row per measurement" (EBlock (DoLet false false (PVar "t") (EApp (EVar "table") (EListLit (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "empty"))) (ELit (LFloat 76.8))) (EListLit (ELit (LFloat 71.6)) (ELit (LFloat 80.2)))) (ELit (LFloat 0.0))) (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "build 10,000 cons"))) (ELit (LFloat 658000.0))) (EListLit (ELit (LFloat 564000.0)) (ELit (LFloat 700000.0)))) (ELit (LFloat 320037.0)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LString "name               runs  time/run  fastest to slowest   B/run")) (ELit (LString "empty               100   76.8 ns  71.6 ns to 80.2 ns       0")) (ELit (LString "build 10,000 cons   100    658 µs  564 µs to 700 µs    320037")))) (EApp (EVar "lines") (EVar "t"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 61)) (ELit (LInt 61)) (ELit (LInt 61)))) (EApp (EApp (EMethodRef "map") (EVar "stringLength")) (EApp (EVar "lines") (EVar "t")))))))))
(DTest false "a table of no measurements is its header" (EApp (EApp (EVar "expectEqual") (ELit (LString "name  runs  time/run  fastest to slowest  B/run"))) (EApp (EVar "table") (EListLit))))
(DTest false "the JSON object carries the record's fields" (EApp (EApp (EVar "expectEqual") (ELit (LString "{\"name\":\"fib 20\",\"runs\":100,\"nanosPerRun\":565000.5,\"sampleNanos\":[543000.0,590000.25],\"bytesPerRun\":0.0}"))) (EApp (EVar "render") (EApp (EVar "json") (EApp (EApp (EApp (EApp (EVar "measured") (ELit (LString "fib 20"))) (ELit (LFloat 565000.5))) (EListLit (ELit (LFloat 543000.0)) (ELit (LFloat 590000.25)))) (ELit (LFloat 0.0)))))))
