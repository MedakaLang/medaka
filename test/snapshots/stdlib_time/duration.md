# META
source_lines=264
stages=DESUGAR,MARK
# SOURCE
{- | Spans of time, to the nanosecond.

   A `Duration` is built from a count of a unit with `nanos`, `micros`,
   `millis`, `seconds`, `minutes`, `hours` or `days`, and read back in a
   unit with `toNanos`, `toMicros`, `toMillis`, `toSeconds`, `toMinutes`,
   `toHours` or `toDays`, which round towards zero. `toSecondsFloat` reads
   it as a fractional number of seconds. `add`, `sub`, `scale` and `negate`
   are exact, and `++` is `add`. A duration may be negative.

   `time.sleep` waits for a duration, `time.date_time` moves a date and time
   by one, and `time.instant` measures one on the monotonic clock. -}

import int.{floorDiv, floorMod}
import string.{dropWhileEnd, padLeft}

-- A duration is `seconds` whole seconds plus `nanos` nanoseconds, with
-- `nanos` from 0 to 999999999 whatever the sign of the whole: one and a half
-- seconds before zero is -2 seconds plus 500000000 nanoseconds. One `Int`
-- of nanoseconds would hold only 146 years either way. With `nanos` in that
-- range each duration has one representation, so the derived `Eq` and `Ord`
-- compare durations by length.
{- | A span of time, to the nanosecond.

   Durations compare by length, a negative one below zero. -}
export data Duration = Duration {
  seconds : Int,
  nanos : Int,
} deriving (Eq, Ord)

nanosPerSecond : Int
nanosPerSecond = 1000000000

-- The duration of `s` seconds plus `n` nanoseconds, for any `n`.
normalized : Int -> Int -> Duration
normalized s n = Duration {
  seconds = s + floorDiv n nanosPerSecond,
  nanos = floorMod n nanosPerSecond,
}

-- The duration of `count` units of which `perSecond` make a second;
-- `perSecond` divides a billion.
ofUnit : Int -> Int -> Duration
ofUnit perSecond count = Duration {
  seconds = floorDiv count perSecond,
  nanos = floorMod count perSecond * (nanosPerSecond / perSecond),
}

{- | A duration of `n` nanoseconds.

   > toNanos (nanos 1500)
   1500 -}
export
nanos : Int -> Duration
nanos n = ofUnit nanosPerSecond n

{- | A duration of `n` microseconds.

   > toNanos (micros 250)
   250000 -}
export
micros : Int -> Duration
micros n = ofUnit 1000000 n

{- | A duration of `n` milliseconds.

   > toMillis (millis 250)
   250 -}
export
millis : Int -> Duration
millis n = ofUnit 1000 n

{- | A duration of `n` seconds.

   > toMillis (seconds 5)
   5000 -}
export
seconds : Int -> Duration
seconds n = Duration { seconds = n, nanos = 0 }

{- | A duration of `n` minutes.

   > toSeconds (minutes 2)
   120 -}
export
minutes : Int -> Duration
minutes n = seconds (n * 60)

{- | A duration of `n` hours.

   > toSeconds (hours 1)
   3600 -}
export
hours : Int -> Duration
hours n = seconds (n * 3600)

{- | A duration of `n` days.

   > toSeconds (days 1)
   86400 -}
export
days : Int -> Duration
days n = seconds (n * 86400)

-- The whole seconds and the nanoseconds left over, both with the sign of the
-- duration, so that dividing either rounds towards zero.
signed : Duration -> (Int, Int)
signed d =
  if d.seconds < 0 && d.nanos > 0 then
    (d.seconds + 1, d.nanos - nanosPerSecond)
  else
    (d.seconds, d.nanos)

-- The duration in units of which `perSecond` make a second, rounded towards
-- zero; `perSecond` divides a billion.
inUnit : Int -> Duration -> Int
inUnit perSecond d = match signed d
  (s, n) => s * perSecond + n / (nanosPerSecond / perSecond)

{- | The duration in whole nanoseconds.

   Panics when the count does not fit an `Int`, which is beyond about 146
   years.

   > toNanos (micros 3)
   3000 -}
export
toNanos : Duration -> Int
toNanos d = inUnit nanosPerSecond d

{- | The duration in whole microseconds, rounded towards zero.

   > toMicros (nanos 2500)
   2 -}
export
toMicros : Duration -> Int
toMicros d = inUnit 1000000 d

{- | The duration in whole milliseconds, rounded towards zero.

   > toMillis (micros 2500)
   2 -}
export
toMillis : Duration -> Int
toMillis d = inUnit 1000 d

{- | The duration in whole seconds, rounded towards zero.

   > toSeconds (millis 2500)
   2
   > toSeconds (millis (0 - 2500))
   -2 -}
export
toSeconds : Duration -> Int
toSeconds d = fst (signed d)

{- | The duration in whole minutes, rounded towards zero.

   > toMinutes (seconds 150)
   2 -}
export
toMinutes : Duration -> Int
toMinutes d = toSeconds d / 60

{- | The duration in whole hours, rounded towards zero.

   > toHours (minutes 150)
   2 -}
export
toHours : Duration -> Int
toHours d = toSeconds d / 3600

{- | The duration in whole days, rounded towards zero.

   > toDays (hours 50)
   2 -}
export
toDays : Duration -> Int
toDays d = toSeconds d / 86400

{- | The duration in seconds, with its fraction.

   A `Float` holds about 15 significant digits, so a long duration loses its
   last nanoseconds.

   > toSecondsFloat (millis 1500)
   1.5
   > toSecondsFloat (micros (0 - 250))
   -0.00025 -}
export
toSecondsFloat : Duration -> Float
toSecondsFloat d = match signed d
  (s, n) => intToFloat s + intToFloat n / 1000000000.0

{- | The sum of two durations.

   `++` on durations is the same operation.

   > toMillis (add (seconds 1) (millis 500))
   1500 -}
export
add : Duration -> Duration -> Duration
add a b = normalized (a.seconds + b.seconds) (a.nanos + b.nanos)

{- | The first duration less the second.

   > toMillis (sub (seconds 2) (millis 500))
   1500 -}
export
sub : Duration -> Duration -> Duration
sub a b = normalized (a.seconds - b.seconds) (a.nanos - b.nanos)

{- | The duration multiplied by `k`.

   > toMillis (scale 3 (millis 250))
   750 -}
export
scale : Int -> Duration -> Duration
scale k d =
  -- `d.nanos * k` can pass an `Int`, so `k` is split into billions and a
  -- remainder below a billion: the billions carry straight into seconds.
  let billions = floorDiv k nanosPerSecond
  let rest = floorMod k nanosPerSecond
  normalized (d.seconds * k + d.nanos * billions) (d.nanos * rest)

{- | The duration with its sign flipped.

   > toMillis (negate (seconds 2))
   -2000 -}
export
negate : Duration -> Duration
negate d = normalized (0 - d.seconds) (0 - d.nanos)

{- | `display` renders a duration as its millisecond count with an `"ms"`
   suffix: `1500ms`. A duration that is not whole milliseconds has a
   fraction with no trailing zeros: `0.25ms`. -}
export impl Display Duration where
  display d = match signed d
    (s, n) =>
      -- Built from digits, so that no count of seconds overflows.
      let ms = intToString (abs n / 1000000)
      let whole =
        if s /= 0 then
          intToString s ++ padLeft 3 '0' ms
        else if n < 0 then
          "-" ++ ms
        else
          ms
      let part = abs n % 1000000
      if part == 0 then
        "\{whole}ms"
      else
        "\{whole}.\{dropWhileEnd (== '0') (padLeft 6 '0' (intToString part))}ms"

-- | `debug` renders a duration as `Duration` and its `display` text.
export impl Debug Duration where
  debug d = "Duration \{display d}"

-- | `++` on durations is `add`.
export impl Semigroup Duration where
  append a b = add a b

-- | The zero duration.
export impl Monoid Duration where
  empty = seconds 0
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("int") ((mem "floorDiv" false) (mem "floorMod" false))))
(DUse false (UseGroup ("string") ((mem "dropWhileEnd" false) (mem "padLeft" false))))
(DData Abstract "Duration" () ((variant "Duration" (ConNamed (field "seconds" (TyCon "Int")) (field "nanos" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Duration")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Duration" ((rf "seconds" (PVar "$der$a0")) (rf "nanos" (PVar "$der$a1"))) false) (PRec "Duration" ((rf "seconds" (PVar "$der$b0")) (rf "nanos" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "Duration")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Duration" ((rf "seconds" (PVar "$der$a0")) (rf "nanos" (PVar "$der$a1"))) false) (PRec "Duration" ((rf "seconds" (PVar "$der$b0")) (rf "nanos" (PVar "$der$b1"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DTypeSig false "nanosPerSecond" (TyCon "Int"))
(DFunDef false "nanosPerSecond" () (ELit (LInt 1000000000)))
(DTypeSig false "normalized" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Duration"))))
(DFunDef false "normalized" ((PVar "s") (PVar "n")) (ERecordCreate "Duration" ((fa "seconds" (EBinOp "+" (EVar "s") (EApp (EApp (EVar "floorDiv") (EVar "n")) (EVar "nanosPerSecond")))) (fa "nanos" (EApp (EApp (EVar "floorMod") (EVar "n")) (EVar "nanosPerSecond"))))))
(DTypeSig false "ofUnit" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Duration"))))
(DFunDef false "ofUnit" ((PVar "perSecond") (PVar "count")) (ERecordCreate "Duration" ((fa "seconds" (EApp (EApp (EVar "floorDiv") (EVar "count")) (EVar "perSecond"))) (fa "nanos" (EBinOp "*" (EApp (EApp (EVar "floorMod") (EVar "count")) (EVar "perSecond")) (EBinOp "/" (EVar "nanosPerSecond") (EVar "perSecond")))))))
(DTypeSig true "nanos" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "nanos" ((PVar "n")) (EApp (EApp (EVar "ofUnit") (EVar "nanosPerSecond")) (EVar "n")))
(DTypeSig true "micros" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "micros" ((PVar "n")) (EApp (EApp (EVar "ofUnit") (ELit (LInt 1000000))) (EVar "n")))
(DTypeSig true "millis" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "millis" ((PVar "n")) (EApp (EApp (EVar "ofUnit") (ELit (LInt 1000))) (EVar "n")))
(DTypeSig true "seconds" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "seconds" ((PVar "n")) (ERecordCreate "Duration" ((fa "seconds" (EVar "n")) (fa "nanos" (ELit (LInt 0))))))
(DTypeSig true "minutes" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "minutes" ((PVar "n")) (EApp (EVar "seconds") (EBinOp "*" (EVar "n") (ELit (LInt 60)))))
(DTypeSig true "hours" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "hours" ((PVar "n")) (EApp (EVar "seconds") (EBinOp "*" (EVar "n") (ELit (LInt 3600)))))
(DTypeSig true "days" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "days" ((PVar "n")) (EApp (EVar "seconds") (EBinOp "*" (EVar "n") (ELit (LInt 86400)))))
(DTypeSig false "signed" (TyFun (TyCon "Duration") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "signed" ((PVar "d")) (EIf (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "d") "seconds") (ELit (LInt 0))) (EBinOp ">" (EFieldAccess (EVar "d") "nanos") (ELit (LInt 0)))) (ETuple (EBinOp "+" (EFieldAccess (EVar "d") "seconds") (ELit (LInt 1))) (EBinOp "-" (EFieldAccess (EVar "d") "nanos") (EVar "nanosPerSecond"))) (ETuple (EFieldAccess (EVar "d") "seconds") (EFieldAccess (EVar "d") "nanos"))))
(DTypeSig false "inUnit" (TyFun (TyCon "Int") (TyFun (TyCon "Duration") (TyCon "Int"))))
(DFunDef false "inUnit" ((PVar "perSecond") (PVar "d")) (EMatch (EApp (EVar "signed") (EVar "d")) (arm (PTuple (PVar "s") (PVar "n")) () (EBinOp "+" (EBinOp "*" (EVar "s") (EVar "perSecond")) (EBinOp "/" (EVar "n") (EBinOp "/" (EVar "nanosPerSecond") (EVar "perSecond")))))))
(DTypeSig true "toNanos" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toNanos" ((PVar "d")) (EApp (EApp (EVar "inUnit") (EVar "nanosPerSecond")) (EVar "d")))
(DTypeSig true "toMicros" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMicros" ((PVar "d")) (EApp (EApp (EVar "inUnit") (ELit (LInt 1000000))) (EVar "d")))
(DTypeSig true "toMillis" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMillis" ((PVar "d")) (EApp (EApp (EVar "inUnit") (ELit (LInt 1000))) (EVar "d")))
(DTypeSig true "toSeconds" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toSeconds" ((PVar "d")) (EApp (EVar "fst") (EApp (EVar "signed") (EVar "d"))))
(DTypeSig true "toMinutes" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMinutes" ((PVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 60))))
(DTypeSig true "toHours" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toHours" ((PVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 3600))))
(DTypeSig true "toDays" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toDays" ((PVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 86400))))
(DTypeSig true "toSecondsFloat" (TyFun (TyCon "Duration") (TyCon "Float")))
(DFunDef false "toSecondsFloat" ((PVar "d")) (EMatch (EApp (EVar "signed") (EVar "d")) (arm (PTuple (PVar "s") (PVar "n")) () (EBinOp "+" (EApp (EVar "intToFloat") (EVar "s")) (EBinOp "/" (EApp (EVar "intToFloat") (EVar "n")) (ELit (LFloat 1000000000.0)))))))
(DTypeSig true "add" (TyFun (TyCon "Duration") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "add" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "normalized") (EBinOp "+" (EFieldAccess (EVar "a") "seconds") (EFieldAccess (EVar "b") "seconds"))) (EBinOp "+" (EFieldAccess (EVar "a") "nanos") (EFieldAccess (EVar "b") "nanos"))))
(DTypeSig true "sub" (TyFun (TyCon "Duration") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "sub" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "normalized") (EBinOp "-" (EFieldAccess (EVar "a") "seconds") (EFieldAccess (EVar "b") "seconds"))) (EBinOp "-" (EFieldAccess (EVar "a") "nanos") (EFieldAccess (EVar "b") "nanos"))))
(DTypeSig true "scale" (TyFun (TyCon "Int") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "scale" ((PVar "k") (PVar "d")) (EBlock (DoLet false false (PVar "billions") (EApp (EApp (EVar "floorDiv") (EVar "k")) (EVar "nanosPerSecond"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "floorMod") (EVar "k")) (EVar "nanosPerSecond"))) (DoExpr (EApp (EApp (EVar "normalized") (EBinOp "+" (EBinOp "*" (EFieldAccess (EVar "d") "seconds") (EVar "k")) (EBinOp "*" (EFieldAccess (EVar "d") "nanos") (EVar "billions")))) (EBinOp "*" (EFieldAccess (EVar "d") "nanos") (EVar "rest"))))))
(DTypeSig true "negate" (TyFun (TyCon "Duration") (TyCon "Duration")))
(DFunDef false "negate" ((PVar "d")) (EApp (EApp (EVar "normalized") (EBinOp "-" (ELit (LInt 0)) (EFieldAccess (EVar "d") "seconds"))) (EBinOp "-" (ELit (LInt 0)) (EFieldAccess (EVar "d") "nanos"))))
(DImpl true "Display" ((TyCon "Duration")) () ((im "display" ((PVar "d")) (EMatch (EApp (EVar "signed") (EVar "d")) (arm (PTuple (PVar "s") (PVar "n")) () (EBlock (DoLet false false (PVar "ms") (EApp (EVar "intToString") (EBinOp "/" (EApp (EVar "abs") (EVar "n")) (ELit (LInt 1000000))))) (DoLet false false (PVar "whole") (EIf (EBinOp "/=" (EVar "s") (ELit (LInt 0))) (EBinOp "++" (EApp (EVar "intToString") (EVar "s")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "0"))) (EVar "ms"))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EVar "ms")) (EVar "ms")))) (DoLet false false (PVar "part") (EBinOp "%" (EApp (EVar "abs") (EVar "n")) (ELit (LInt 1000000)))) (DoExpr (EIf (EBinOp "==" (EVar "part") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "ms"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "0"))))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 6))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EVar "part")))))) (ELit (LString "ms")))))))))))
(DImpl true "Debug" ((TyCon "Duration")) () ((im "debug" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "Duration ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "d")))) (ELit (LString ""))))))
(DImpl true "Semigroup" ((TyCon "Duration")) () ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "add") (EVar "a")) (EVar "b")))))
(DImpl true "Monoid" ((TyCon "Duration")) () ((im "empty" () (EApp (EVar "seconds") (ELit (LInt 0))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("int") ((mem "floorDiv" false) (mem "floorMod" false))))
(DUse false (UseGroup ("string") ((mem "dropWhileEnd" false) (mem "padLeft" false))))
(DData Abstract "Duration" () ((variant "Duration" (ConNamed (field "seconds" (TyCon "Int")) (field "nanos" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "Duration")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Duration" ((rf "seconds" (PVar "$der$a0")) (rf "nanos" (PVar "$der$a1"))) false) (PRec "Duration" ((rf "seconds" (PVar "$der$b0")) (rf "nanos" (PVar "$der$b1"))) false)) () (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))))))))
(DImpl true "Ord" ((TyCon "Duration")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Duration" ((rf "seconds" (PVar "$der$a0")) (rf "nanos" (PVar "$der$a1"))) false) (PRec "Duration" ((rf "seconds" (PVar "$der$b0")) (rf "nanos" (PVar "$der$b1"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1"))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DTypeSig false "nanosPerSecond" (TyCon "Int"))
(DFunDef false "nanosPerSecond" () (ELit (LInt 1000000000)))
(DTypeSig false "normalized" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Duration"))))
(DFunDef false "normalized" ((PVar "s") (PVar "n")) (ERecordCreate "Duration" ((fa "seconds" (EBinOp "+" (EVar "s") (EApp (EApp (EVar "floorDiv") (EVar "n")) (EVar "nanosPerSecond")))) (fa "nanos" (EApp (EApp (EVar "floorMod") (EVar "n")) (EVar "nanosPerSecond"))))))
(DTypeSig false "ofUnit" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Duration"))))
(DFunDef false "ofUnit" ((PVar "perSecond") (PVar "count")) (ERecordCreate "Duration" ((fa "seconds" (EApp (EApp (EVar "floorDiv") (EDictApp "count")) (EVar "perSecond"))) (fa "nanos" (EBinOp "*" (EApp (EApp (EVar "floorMod") (EDictApp "count")) (EVar "perSecond")) (EBinOp "/" (EVar "nanosPerSecond") (EVar "perSecond")))))))
(DTypeSig true "nanos" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "nanos" ((PVar "n")) (EApp (EApp (EVar "ofUnit") (EVar "nanosPerSecond")) (EVar "n")))
(DTypeSig true "micros" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "micros" ((PVar "n")) (EApp (EApp (EVar "ofUnit") (ELit (LInt 1000000))) (EVar "n")))
(DTypeSig true "millis" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "millis" ((PVar "n")) (EApp (EApp (EVar "ofUnit") (ELit (LInt 1000))) (EVar "n")))
(DTypeSig true "seconds" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "seconds" ((PVar "n")) (ERecordCreate "Duration" ((fa "seconds" (EVar "n")) (fa "nanos" (ELit (LInt 0))))))
(DTypeSig true "minutes" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "minutes" ((PVar "n")) (EApp (EVar "seconds") (EBinOp "*" (EVar "n") (ELit (LInt 60)))))
(DTypeSig true "hours" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "hours" ((PVar "n")) (EApp (EVar "seconds") (EBinOp "*" (EVar "n") (ELit (LInt 3600)))))
(DTypeSig true "days" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "days" ((PVar "n")) (EApp (EVar "seconds") (EBinOp "*" (EVar "n") (ELit (LInt 86400)))))
(DTypeSig false "signed" (TyFun (TyCon "Duration") (TyTuple (TyCon "Int") (TyCon "Int"))))
(DFunDef false "signed" ((PVar "d")) (EIf (EBinOp "&&" (EBinOp "<" (EFieldAccess (EVar "d") "seconds") (ELit (LInt 0))) (EBinOp ">" (EFieldAccess (EVar "d") "nanos") (ELit (LInt 0)))) (ETuple (EBinOp "+" (EFieldAccess (EVar "d") "seconds") (ELit (LInt 1))) (EBinOp "-" (EFieldAccess (EVar "d") "nanos") (EVar "nanosPerSecond"))) (ETuple (EFieldAccess (EVar "d") "seconds") (EFieldAccess (EVar "d") "nanos"))))
(DTypeSig false "inUnit" (TyFun (TyCon "Int") (TyFun (TyCon "Duration") (TyCon "Int"))))
(DFunDef false "inUnit" ((PVar "perSecond") (PVar "d")) (EMatch (EApp (EVar "signed") (EVar "d")) (arm (PTuple (PVar "s") (PVar "n")) () (EBinOp "+" (EBinOp "*" (EVar "s") (EVar "perSecond")) (EBinOp "/" (EVar "n") (EBinOp "/" (EVar "nanosPerSecond") (EVar "perSecond")))))))
(DTypeSig true "toNanos" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toNanos" ((PVar "d")) (EApp (EApp (EVar "inUnit") (EVar "nanosPerSecond")) (EVar "d")))
(DTypeSig true "toMicros" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMicros" ((PVar "d")) (EApp (EApp (EVar "inUnit") (ELit (LInt 1000000))) (EVar "d")))
(DTypeSig true "toMillis" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMillis" ((PVar "d")) (EApp (EApp (EVar "inUnit") (ELit (LInt 1000))) (EVar "d")))
(DTypeSig true "toSeconds" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toSeconds" ((PVar "d")) (EApp (EVar "fst") (EApp (EVar "signed") (EVar "d"))))
(DTypeSig true "toMinutes" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMinutes" ((PVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 60))))
(DTypeSig true "toHours" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toHours" ((PVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 3600))))
(DTypeSig true "toDays" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toDays" ((PVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 86400))))
(DTypeSig true "toSecondsFloat" (TyFun (TyCon "Duration") (TyCon "Float")))
(DFunDef false "toSecondsFloat" ((PVar "d")) (EMatch (EApp (EVar "signed") (EVar "d")) (arm (PTuple (PVar "s") (PVar "n")) () (EBinOp "+" (EApp (EVar "intToFloat") (EVar "s")) (EBinOp "/" (EApp (EVar "intToFloat") (EVar "n")) (ELit (LFloat 1000000000.0)))))))
(DTypeSig true "add#shadow" (TyFun (TyCon "Duration") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "add#shadow" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "normalized") (EBinOp "+" (EFieldAccess (EVar "a") "seconds") (EFieldAccess (EVar "b") "seconds"))) (EBinOp "+" (EFieldAccess (EVar "a") "nanos") (EFieldAccess (EVar "b") "nanos"))))
(DTypeSig true "sub#shadow" (TyFun (TyCon "Duration") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "sub#shadow" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "normalized") (EBinOp "-" (EFieldAccess (EVar "a") "seconds") (EFieldAccess (EVar "b") "seconds"))) (EBinOp "-" (EFieldAccess (EVar "a") "nanos") (EFieldAccess (EVar "b") "nanos"))))
(DTypeSig true "scale" (TyFun (TyCon "Int") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "scale" ((PVar "k") (PVar "d")) (EBlock (DoLet false false (PVar "billions") (EApp (EApp (EVar "floorDiv") (EVar "k")) (EVar "nanosPerSecond"))) (DoLet false false (PVar "rest") (EApp (EApp (EVar "floorMod") (EVar "k")) (EVar "nanosPerSecond"))) (DoExpr (EApp (EApp (EVar "normalized") (EBinOp "+" (EBinOp "*" (EFieldAccess (EVar "d") "seconds") (EVar "k")) (EBinOp "*" (EFieldAccess (EVar "d") "nanos") (EVar "billions")))) (EBinOp "*" (EFieldAccess (EVar "d") "nanos") (EVar "rest"))))))
(DTypeSig true "negate#shadow" (TyFun (TyCon "Duration") (TyCon "Duration")))
(DFunDef false "negate#shadow" ((PVar "d")) (EApp (EApp (EVar "normalized") (EBinOp "-" (ELit (LInt 0)) (EFieldAccess (EVar "d") "seconds"))) (EBinOp "-" (ELit (LInt 0)) (EFieldAccess (EVar "d") "nanos"))))
(DImpl true "Display" ((TyCon "Duration")) () ((im "display" ((PVar "d")) (EMatch (EApp (EVar "signed") (EVar "d")) (arm (PTuple (PVar "s") (PVar "n")) () (EBlock (DoLet false false (PVar "ms") (EApp (EVar "intToString") (EBinOp "/" (EApp (EMethodRef "abs") (EVar "n")) (ELit (LInt 1000000))))) (DoLet false false (PVar "whole") (EIf (EBinOp "/=" (EVar "s") (ELit (LInt 0))) (EBinOp "++" (EApp (EVar "intToString") (EVar "s")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "0"))) (EVar "ms"))) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (ELit (LString "-")) (EVar "ms")) (EVar "ms")))) (DoLet false false (PVar "part") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "n")) (ELit (LInt 1000000)))) (DoExpr (EIf (EBinOp "==" (EVar "part") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "ms"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "whole"))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EApp (EVar "dropWhileEnd") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LChar "0"))))) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 6))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EVar "part")))))) (ELit (LString "ms")))))))))))
(DImpl true "Debug" ((TyCon "Duration")) () ((im "debug" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "Duration ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "d")))) (ELit (LString ""))))))
(DImpl true "Semigroup" ((TyCon "Duration")) () ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "add#shadow") (EVar "a")) (EVar "b")))))
(DImpl true "Monoid" ((TyCon "Duration")) () ((im "empty" () (EApp (EVar "seconds") (ELit (LInt 0))))))
