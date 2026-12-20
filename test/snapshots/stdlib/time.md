# META
source_lines=58
stages=DESUGAR,MARK
# SOURCE
{- | The host clock: the time now, intervals, and waiting.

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
   does with the clock. -}

-- The three externs all carry the `<Clock>` effect.  `sleepMs` reuses
-- `<Clock>` for cohesion with the time domain; there is no `<Sleep>` label.

import time.duration.{Duration, toMillis}

-- | The current wall-clock time in seconds since the Unix epoch.
export
now : Unit -> <Clock> Float
now u = wallTimeSec u

-- | The current wall-clock time in whole seconds since the Unix epoch.
export
nowEpochSeconds : Unit -> <Clock> Int
nowEpochSeconds u = floatToInt (wallTimeSec u)

-- | The current wall-clock time in whole milliseconds since the Unix epoch.
export
nowEpochMillis : Unit -> <Clock> Int
nowEpochMillis u = floatToInt (wallTimeSec u * 1000.0)

{- | A reading of the monotonic clock, in seconds.

   The monotonic clock is unaffected by adjustments to the wall clock, so
   two readings measure an interval. See `elapsedSince`. -}
export
monotonic : Unit -> <Clock> Float
monotonic u = monotonicSec u

{- | The seconds elapsed since an earlier `monotonic` reading.

   Time a computation with `let t0 = monotonic ()`, the computation, then
   `elapsedSince t0`. -}
export
elapsedSince : Float -> <Clock> Float
elapsedSince start = monotonicSec () - start

{- | Pauses the program for a duration.

   `sleep (seconds 5)` and `sleep (millis 5)` say their unit. The wait is in
   whole milliseconds: a finer part of the duration is dropped. -}
export
sleep : Duration -> <Clock> Unit
sleep d = sleepMs (toMillis d)
# DESUGAR
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "toMillis" false))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Float"))))
(DFunDef false "now" ((PVar "u")) (EApp (EVar "wallTimeSec") (EVar "u")))
(DTypeSig true "nowEpochSeconds" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Int"))))
(DFunDef false "nowEpochSeconds" ((PVar "u")) (EApp (EVar "floatToInt") (EApp (EVar "wallTimeSec") (EVar "u"))))
(DTypeSig true "nowEpochMillis" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Int"))))
(DFunDef false "nowEpochMillis" ((PVar "u")) (EApp (EVar "floatToInt") (EBinOp "*" (EApp (EVar "wallTimeSec") (EVar "u")) (ELit (LFloat 1000.0)))))
(DTypeSig true "monotonic" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Float"))))
(DFunDef false "monotonic" ((PVar "u")) (EApp (EVar "monotonicSec") (EVar "u")))
(DTypeSig true "elapsedSince" (TyFun (TyCon "Float") (TyEffect ("Clock") None (TyCon "Float"))))
(DFunDef false "elapsedSince" ((PVar "start")) (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "start")))
(DTypeSig true "sleep" (TyFun (TyCon "Duration") (TyEffect ("Clock") None (TyCon "Unit"))))
(DFunDef false "sleep" ((PVar "d")) (EApp (EVar "sleepMs") (EApp (EVar "toMillis") (EVar "d"))))
# MARK
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "toMillis" false))))
(DTypeSig true "now" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Float"))))
(DFunDef false "now" ((PVar "u")) (EApp (EVar "wallTimeSec") (EVar "u")))
(DTypeSig true "nowEpochSeconds" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Int"))))
(DFunDef false "nowEpochSeconds" ((PVar "u")) (EApp (EVar "floatToInt") (EApp (EVar "wallTimeSec") (EVar "u"))))
(DTypeSig true "nowEpochMillis" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Int"))))
(DFunDef false "nowEpochMillis" ((PVar "u")) (EApp (EVar "floatToInt") (EBinOp "*" (EApp (EVar "wallTimeSec") (EVar "u")) (ELit (LFloat 1000.0)))))
(DTypeSig true "monotonic" (TyFun (TyCon "Unit") (TyEffect ("Clock") None (TyCon "Float"))))
(DFunDef false "monotonic" ((PVar "u")) (EApp (EVar "monotonicSec") (EVar "u")))
(DTypeSig true "elapsedSince" (TyFun (TyCon "Float") (TyEffect ("Clock") None (TyCon "Float"))))
(DFunDef false "elapsedSince" ((PVar "start")) (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "start")))
(DTypeSig true "sleep" (TyFun (TyCon "Duration") (TyEffect ("Clock") None (TyCon "Unit"))))
(DFunDef false "sleep" ((PVar "d")) (EApp (EVar "sleepMs") (EApp (EVar "toMillis") (EVar "d"))))
