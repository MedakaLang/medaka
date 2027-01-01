# META
source_lines=78
stages=DESUGAR,MARK
# SOURCE
{- | Readings of the monotonic clock, for measuring how long something took.

   An `Instant` is a moment on a clock that only moves forward and is not
   moved when the wall clock is set. `now` reads it, `elapsed` is the
   `Duration` of `time.duration` since an earlier reading, and
   `durationBetween` is the one between two readings. `shift` moves an
   instant by a duration, which makes a deadline from the reading of now.

   An instant says nothing about the date: it compares only with other
   instants of the same run of the program. The wall clock is
   `time.date_time.now`. -}

import time.duration.{Duration, add, nanos, seconds, sub}

-- The time since the monotonic clock's origin, which the host chooses.
{- | A reading of the monotonic clock.

   Instants compare in the order they were read. -}
export data Instant = Instant Duration deriving (Eq, Ord, Debug)

-- The duration of a fractional count of seconds, cut to the nanosecond.
fromSecondsFloat : Float -> Duration
fromSecondsFloat f =
  let whole = floatToInt (floor f)
  add
    (seconds whole)
    (nanos (floatToInt ((f - intToFloat whole) * 1000000000.0)))

-- | The current reading of the monotonic clock.
export
now : Unit -> <Clock> Instant
now u = Instant (fromSecondsFloat (monotonicSec u))

{- | The time that has passed since an earlier reading.

   Time a computation with `let start = now ()`, the computation, then
   `elapsed start`.

   ```medaka
   import time.instant as Instant

   main =
     let start = Instant.now ()
     let total = sum [1..=1000000]
     println "\{total} after \{Instant.elapsed start}"
   ``` -}
export
elapsed : Instant -> <Clock> Duration
elapsed start = durationBetween start (now ())

{- | The duration from the first reading to the second, negative when the
   second is the earlier one. -}
export
durationBetween : Instant -> Instant -> Duration
durationBetween (Instant start) (Instant end) = sub end start

{- | The instant a duration later, or earlier when the duration is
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
   ``` -}
export
shift : Duration -> Instant -> Instant
shift d (Instant t) = Instant (add d t)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "add" false) (mem "nanos" false) (mem "seconds" false) (mem "sub" false))))
(DData Abstract "Instant" () ((variant "Instant" (ConPos (TyCon "Duration")))) ())
(DImpl true "Eq" ((TyCon "Instant")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Instant" (PVar "$der$a0")) (PCon "Instant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "Instant")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Instant" (PVar "$der$a0")) (PCon "Instant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Instant")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Instant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Instant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "fromSecondsFloat" (TyFun (TyCon "Float") (TyCon "Duration")))
(DFunDef false "fromSecondsFloat" ((PVar "f")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "floatToInt") (EApp (EVar "floor") (EVar "f")))) (DoExpr (EApp (EApp (EVar "add") (EApp (EVar "seconds") (EVar "whole"))) (EApp (EVar "nanos") (EApp (EVar "floatToInt") (EBinOp "*" (EBinOp "-" (EVar "f") (EApp (EVar "intToFloat") (EVar "whole"))) (ELit (LFloat 1000000000.0)))))))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Instant"))))
(DFunDef false "now" ((PVar "u")) (EApp (EVar "Instant") (EApp (EVar "fromSecondsFloat") (EApp (EVar "monotonicSec") (EVar "u")))))
(DTypeSig true "elapsed" (TyFun (TyCon "Instant") (TyEffect ("Clock") None (TyCon "Duration"))))
(DFunDef false "elapsed" ((PVar "start")) (EApp (EApp (EVar "durationBetween") (EVar "start")) (EApp (EVar "now") (ELit LUnit))))
(DTypeSig true "durationBetween" (TyFun (TyCon "Instant") (TyFun (TyCon "Instant") (TyCon "Duration"))))
(DFunDef false "durationBetween" ((PCon "Instant" (PVar "start")) (PCon "Instant" (PVar "end"))) (EApp (EApp (EVar "sub") (EVar "end")) (EVar "start")))
(DTypeSig true "shift" (TyFun (TyCon "Duration") (TyFun (TyCon "Instant") (TyCon "Instant"))))
(DFunDef false "shift" ((PVar "d") (PCon "Instant" (PVar "t"))) (EApp (EVar "Instant") (EApp (EApp (EVar "add") (EVar "d")) (EVar "t"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "add" false) (mem "nanos" false) (mem "seconds" false) (mem "sub" false))))
(DData Abstract "Instant" () ((variant "Instant" (ConPos (TyCon "Duration")))) ())
(DImpl true "Eq" ((TyCon "Instant")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Instant" (PVar "$der$a0")) (PCon "Instant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "Instant")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Instant" (PVar "$der$a0")) (PCon "Instant" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Instant")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Instant" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Instant ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig false "fromSecondsFloat" (TyFun (TyCon "Float") (TyCon "Duration")))
(DFunDef false "fromSecondsFloat" ((PVar "f")) (EBlock (DoLet false false (PVar "whole") (EApp (EVar "floatToInt") (EApp (EVar "floor") (EVar "f")))) (DoExpr (EApp (EApp (EMethodRef "add") (EApp (EVar "seconds") (EVar "whole"))) (EApp (EVar "nanos") (EApp (EVar "floatToInt") (EBinOp "*" (EBinOp "-" (EVar "f") (EApp (EVar "intToFloat") (EVar "whole"))) (ELit (LFloat 1000000000.0)))))))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Instant"))))
(DFunDef false "now" ((PVar "u")) (EApp (EVar "Instant") (EApp (EVar "fromSecondsFloat") (EApp (EVar "monotonicSec") (EVar "u")))))
(DTypeSig true "elapsed" (TyFun (TyCon "Instant") (TyEffect ("Clock") None (TyCon "Duration"))))
(DFunDef false "elapsed" ((PVar "start")) (EApp (EApp (EVar "durationBetween") (EVar "start")) (EApp (EVar "now") (ELit LUnit))))
(DTypeSig true "durationBetween" (TyFun (TyCon "Instant") (TyFun (TyCon "Instant") (TyCon "Duration"))))
(DFunDef false "durationBetween" ((PCon "Instant" (PVar "start")) (PCon "Instant" (PVar "end"))) (EApp (EApp (EMethodRef "sub") (EVar "end")) (EVar "start")))
(DTypeSig true "shift" (TyFun (TyCon "Duration") (TyFun (TyCon "Instant") (TyCon "Instant"))))
(DFunDef false "shift" ((PVar "d") (PCon "Instant" (PVar "t"))) (EApp (EVar "Instant") (EApp (EApp (EMethodRef "add") (EVar "d")) (EVar "t"))))
