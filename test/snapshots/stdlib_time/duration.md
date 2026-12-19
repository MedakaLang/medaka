# META
source_lines=140
stages=DESUGAR,MARK
# SOURCE
{- | Spans of time, in whole milliseconds.

   A `Duration` is built from a count of a unit with `millis`, `seconds`,
   `minutes`, `hours` or `days`, and read back in a unit with `toMillis`,
   `toSeconds`, `toMinutes`, `toHours` or `toDays`, which round towards
   zero. `add`, `sub`, `scale` and `negate` are exact, and `++` is `add`.
   A duration may be negative.

   `time.sleep` waits for a duration, and `time.date_time` moves a date
   and time by one. -}

-- | A span of time, in whole milliseconds.
export data Duration = Duration Int deriving (Eq, Ord, Debug)

{- | A duration of `n` milliseconds.

   > toMillis (millis 250)
   250 -}
export
millis : Int -> Duration
millis n = Duration n

{- | A duration of `n` seconds.

   > toMillis (seconds 5)
   5000 -}
export
seconds : Int -> Duration
seconds n = Duration (n * 1000)

{- | A duration of `n` minutes.

   > toSeconds (minutes 2)
   120 -}
export
minutes : Int -> Duration
minutes n = Duration (n * 60000)

{- | A duration of `n` hours.

   > toSeconds (hours 1)
   3600 -}
export
hours : Int -> Duration
hours n = Duration (n * 3600000)

{- | A duration of `n` days.

   > toSeconds (days 1)
   86400 -}
export
days : Int -> Duration
days n = Duration (n * 86400000)

-- | The duration in whole milliseconds.
export
toMillis : Duration -> Int
toMillis (Duration ms) = ms

{- | The duration in whole seconds, rounded towards zero.

   > toSeconds (millis 2500)
   2 -}
export
toSeconds : Duration -> Int
toSeconds (Duration ms) = ms / 1000

{- | The duration in whole minutes, rounded towards zero.

   > toMinutes (seconds 150)
   2 -}
export
toMinutes : Duration -> Int
toMinutes (Duration ms) = ms / 60000

{- | The duration in whole hours, rounded towards zero.

   > toHours (minutes 150)
   2 -}
export
toHours : Duration -> Int
toHours (Duration ms) = ms / 3600000

{- | The duration in whole days, rounded towards zero.

   > toDays (hours 50)
   2 -}
export
toDays : Duration -> Int
toDays (Duration ms) = ms / 86400000

{- | The sum of two durations.

   `++` on durations is the same operation.

   > toMillis (add (seconds 1) (millis 500))
   1500 -}
export
add : Duration -> Duration -> Duration
add (Duration a) (Duration b) = Duration (a + b)

{- | The first duration less the second.

   > toMillis (sub (seconds 2) (millis 500))
   1500 -}
export
sub : Duration -> Duration -> Duration
sub (Duration a) (Duration b) = Duration (a - b)

{- | The duration multiplied by `k`.

   > toMillis (scale 3 (millis 250))
   750 -}
export
scale : Int -> Duration -> Duration
scale k (Duration ms) = Duration (k * ms)

{- | The duration with its sign flipped.

   > toMillis (negate (seconds 2))
   -2000 -}
export
negate : Duration -> Duration
negate (Duration ms) = Duration (0 - ms)

-- Derived `Ord Duration` compares the stored millisecond count, so it agrees
-- with `toMillis`.

-- | `display` renders a duration as its millisecond count with an `"ms"`
-- suffix.
export impl Display Duration where
  display (Duration ms) = "\{intToString ms}ms"

-- | `++` on durations is `add`.
export impl Semigroup Duration where
  append a b = add a b

-- | The zero duration.
export impl Monoid Duration where
  empty = Duration 0
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DData Abstract "Duration" () ((variant "Duration" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Duration")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Duration" (PVar "$der$a0")) (PCon "Duration" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "Duration")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Duration" (PVar "$der$a0")) (PCon "Duration" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Duration")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Duration" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Duration ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "millis" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "millis" ((PVar "n")) (EApp (EVar "Duration") (EVar "n")))
(DTypeSig true "seconds" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "seconds" ((PVar "n")) (EApp (EVar "Duration") (EBinOp "*" (EVar "n") (ELit (LInt 1000)))))
(DTypeSig true "minutes" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "minutes" ((PVar "n")) (EApp (EVar "Duration") (EBinOp "*" (EVar "n") (ELit (LInt 60000)))))
(DTypeSig true "hours" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "hours" ((PVar "n")) (EApp (EVar "Duration") (EBinOp "*" (EVar "n") (ELit (LInt 3600000)))))
(DTypeSig true "days" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "days" ((PVar "n")) (EApp (EVar "Duration") (EBinOp "*" (EVar "n") (ELit (LInt 86400000)))))
(DTypeSig true "toMillis" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMillis" ((PCon "Duration" (PVar "ms"))) (EVar "ms"))
(DTypeSig true "toSeconds" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toSeconds" ((PCon "Duration" (PVar "ms"))) (EBinOp "/" (EVar "ms") (ELit (LInt 1000))))
(DTypeSig true "toMinutes" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMinutes" ((PCon "Duration" (PVar "ms"))) (EBinOp "/" (EVar "ms") (ELit (LInt 60000))))
(DTypeSig true "toHours" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toHours" ((PCon "Duration" (PVar "ms"))) (EBinOp "/" (EVar "ms") (ELit (LInt 3600000))))
(DTypeSig true "toDays" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toDays" ((PCon "Duration" (PVar "ms"))) (EBinOp "/" (EVar "ms") (ELit (LInt 86400000))))
(DTypeSig true "add" (TyFun (TyCon "Duration") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "add" ((PCon "Duration" (PVar "a")) (PCon "Duration" (PVar "b"))) (EApp (EVar "Duration") (EBinOp "+" (EVar "a") (EVar "b"))))
(DTypeSig true "sub" (TyFun (TyCon "Duration") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "sub" ((PCon "Duration" (PVar "a")) (PCon "Duration" (PVar "b"))) (EApp (EVar "Duration") (EBinOp "-" (EVar "a") (EVar "b"))))
(DTypeSig true "scale" (TyFun (TyCon "Int") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "scale" ((PVar "k") (PCon "Duration" (PVar "ms"))) (EApp (EVar "Duration") (EBinOp "*" (EVar "k") (EVar "ms"))))
(DTypeSig true "negate" (TyFun (TyCon "Duration") (TyCon "Duration")))
(DFunDef false "negate" ((PCon "Duration" (PVar "ms"))) (EApp (EVar "Duration") (EBinOp "-" (ELit (LInt 0)) (EVar "ms"))))
(DImpl true "Display" ((TyCon "Duration")) () ((im "display" ((PCon "Duration" (PVar "ms"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString "ms"))))))
(DImpl true "Semigroup" ((TyCon "Duration")) () ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "add") (EVar "a")) (EVar "b")))))
(DImpl true "Monoid" ((TyCon "Duration")) () ((im "empty" () (EApp (EVar "Duration") (ELit (LInt 0))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DData Abstract "Duration" () ((variant "Duration" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Duration")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Duration" (PVar "$der$a0")) (PCon "Duration" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "Duration")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Duration" (PVar "$der$a0")) (PCon "Duration" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Duration")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Duration" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Duration ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "millis" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "millis" ((PVar "n")) (EApp (EVar "Duration") (EVar "n")))
(DTypeSig true "seconds" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "seconds" ((PVar "n")) (EApp (EVar "Duration") (EBinOp "*" (EVar "n") (ELit (LInt 1000)))))
(DTypeSig true "minutes" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "minutes" ((PVar "n")) (EApp (EVar "Duration") (EBinOp "*" (EVar "n") (ELit (LInt 60000)))))
(DTypeSig true "hours" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "hours" ((PVar "n")) (EApp (EVar "Duration") (EBinOp "*" (EVar "n") (ELit (LInt 3600000)))))
(DTypeSig true "days" (TyFun (TyCon "Int") (TyCon "Duration")))
(DFunDef false "days" ((PVar "n")) (EApp (EVar "Duration") (EBinOp "*" (EVar "n") (ELit (LInt 86400000)))))
(DTypeSig true "toMillis" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMillis" ((PCon "Duration" (PVar "ms"))) (EVar "ms"))
(DTypeSig true "toSeconds" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toSeconds" ((PCon "Duration" (PVar "ms"))) (EBinOp "/" (EVar "ms") (ELit (LInt 1000))))
(DTypeSig true "toMinutes" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toMinutes" ((PCon "Duration" (PVar "ms"))) (EBinOp "/" (EVar "ms") (ELit (LInt 60000))))
(DTypeSig true "toHours" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toHours" ((PCon "Duration" (PVar "ms"))) (EBinOp "/" (EVar "ms") (ELit (LInt 3600000))))
(DTypeSig true "toDays" (TyFun (TyCon "Duration") (TyCon "Int")))
(DFunDef false "toDays" ((PCon "Duration" (PVar "ms"))) (EBinOp "/" (EVar "ms") (ELit (LInt 86400000))))
(DTypeSig true "add#shadow" (TyFun (TyCon "Duration") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "add#shadow" ((PCon "Duration" (PVar "a")) (PCon "Duration" (PVar "b"))) (EApp (EVar "Duration") (EBinOp "+" (EVar "a") (EVar "b"))))
(DTypeSig true "sub#shadow" (TyFun (TyCon "Duration") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "sub#shadow" ((PCon "Duration" (PVar "a")) (PCon "Duration" (PVar "b"))) (EApp (EVar "Duration") (EBinOp "-" (EVar "a") (EVar "b"))))
(DTypeSig true "scale" (TyFun (TyCon "Int") (TyFun (TyCon "Duration") (TyCon "Duration"))))
(DFunDef false "scale" ((PVar "k") (PCon "Duration" (PVar "ms"))) (EApp (EVar "Duration") (EBinOp "*" (EVar "k") (EVar "ms"))))
(DTypeSig true "negate#shadow" (TyFun (TyCon "Duration") (TyCon "Duration")))
(DFunDef false "negate#shadow" ((PCon "Duration" (PVar "ms"))) (EApp (EVar "Duration") (EBinOp "-" (ELit (LInt 0)) (EVar "ms"))))
(DImpl true "Display" ((TyCon "Duration")) () ((im "display" ((PCon "Duration" (PVar "ms"))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ms")))) (ELit (LString "ms"))))))
(DImpl true "Semigroup" ((TyCon "Duration")) () ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "add#shadow") (EVar "a")) (EVar "b")))))
(DImpl true "Monoid" ((TyCon "Duration")) () ((im "empty" () (EApp (EVar "Duration") (ELit (LInt 0))))))
