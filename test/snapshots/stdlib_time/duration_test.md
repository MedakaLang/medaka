# META
source_lines=77
stages=DESUGAR,MARK
# SOURCE
-- Tests for the arithmetic, the conversions and the instances of `Duration`
-- in `stdlib/time/duration.mdk`.

import time.duration.{
  add,
  days,
  hours,
  millis,
  minutes,
  negate,
  scale,
  seconds,
  toDays,
  toHours,
  toMillis,
  toMinutes,
  toSeconds,
}

-- # Conversions

-- LAW: the five `Duration` constructors and the five projections are inverse
-- at their own unit, and each projection truncates toward zero.
prop "Duration projections invert their constructors" (n : Int) =
  let k = (if n < 0 then 0 - n else n) % 100000
  toMillis (millis k) == k
    && toSeconds (seconds k) == k
    && toMinutes (minutes k) == k
    && toHours (hours k) == k
    && toDays (days k) == k

prop "Duration projections are the coarser unit's floor" (n : Int) =
  let k = (if n < 0 then 0 - n else n) % 100000000
  let d = millis k
  toSeconds d == toMillis d / 1000
    && toMinutes d == toSeconds d / 60
    && toHours d == toMinutes d / 60
    && toDays d == toHours d / 24

-- # Order and display

-- LAW: derived `Ord Duration` must agree with `toMillis` ordering, and must
-- be consistent with `Eq`.
prop "Ord Duration agrees with toMillis" (a : Int) (b : Int) =
  compare (millis a) (millis b) == compare a b
    && millis a == millis b == (a == b)

-- LAW: `Display Duration` renders the millisecond count, so it round-trips
-- through `toMillis`.
prop "Display Duration renders the millisecond count" (n : Int) =
  display (millis n) == intToString n ++ "ms"

-- # Arithmetic

prop "negate is an involution" (n : Int) =
  negate (negate (millis n)) == millis n

prop "a duration plus its negation is zero" (n : Int) =
  add (millis n) (negate (millis n)) == millis 0

prop "scale 1 is the identity" (n : Int) = scale 1 (millis n) == millis n

prop "scale (0 - 1) is negate" (n : Int) =
  scale (0 - 1) (millis n) == negate (millis n)

-- # Semigroup and Monoid

-- LAW: `Semigroup`/`Monoid Duration`: associativity plus a two-sided
-- identity.  These are the laws that license the instances at all.
prop "Semigroup Duration is associative" (a : Int) (b : Int) (c : Int) =
  let l = append (append (millis a) (millis b)) (millis c)
  let r = append (millis a) (append (millis b) (millis c))
  l == r

prop "Monoid Duration: empty is a two-sided identity" (n : Int) =
  let d = millis n
  append d empty == d && append empty d == d
# DESUGAR
(DUse false (UseGroup ("time" "duration") ((mem "add" false) (mem "days" false) (mem "hours" false) (mem "millis" false) (mem "minutes" false) (mem "negate" false) (mem "scale" false) (mem "seconds" false) (mem "toDays" false) (mem "toHours" false) (mem "toMillis" false) (mem "toMinutes" false) (mem "toSeconds" false))))
(DProp false "Duration projections invert their constructors" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")) (ELit (LInt 100000)))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toMillis") (EApp (EVar "millis") (EVar "k"))) (EVar "k")) (EBinOp "==" (EApp (EVar "toSeconds") (EApp (EVar "seconds") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toMinutes") (EApp (EVar "minutes") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toHours") (EApp (EVar "hours") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toDays") (EApp (EVar "days") (EVar "k"))) (EVar "k"))))))
(DProp false "Duration projections are the coarser unit's floor" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")) (ELit (LInt 100000000)))) (DoLet false false (PVar "d") (EApp (EVar "millis") (EVar "k"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toSeconds") (EVar "d")) (EBinOp "/" (EApp (EVar "toMillis") (EVar "d")) (ELit (LInt 1000)))) (EBinOp "==" (EApp (EVar "toMinutes") (EVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 60))))) (EBinOp "==" (EApp (EVar "toHours") (EVar "d")) (EBinOp "/" (EApp (EVar "toMinutes") (EVar "d")) (ELit (LInt 60))))) (EBinOp "==" (EApp (EVar "toDays") (EVar "d")) (EBinOp "/" (EApp (EVar "toHours") (EVar "d")) (ELit (LInt 24))))))))
(DProp false "Ord Duration agrees with toMillis" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "compare") (EApp (EVar "millis") (EVar "a"))) (EApp (EVar "millis") (EVar "b"))) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))) (EBinOp "==" (EBinOp "==" (EApp (EVar "millis") (EVar "a")) (EApp (EVar "millis") (EVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DProp false "Display Duration renders the millisecond count" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "display") (EApp (EVar "millis") (EVar "n"))) (EBinOp "++" (EApp (EVar "intToString") (EVar "n")) (ELit (LString "ms")))))
(DProp false "negate is an involution" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "negate") (EApp (EVar "negate") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "a duration plus its negation is zero" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "add") (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "negate") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (ELit (LInt 0)))))
(DProp false "scale 1 is the identity" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scale") (ELit (LInt 1))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "scale (0 - 1) is negate" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scale") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "negate") (EApp (EVar "millis") (EVar "n")))))
(DProp false "Semigroup Duration is associative" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "c" (TyCon "Int"))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EVar "append") (EApp (EApp (EVar "append") (EApp (EVar "millis") (EVar "a"))) (EApp (EVar "millis") (EVar "b")))) (EApp (EVar "millis") (EVar "c")))) (DoLet false false (PVar "r") (EApp (EApp (EVar "append") (EApp (EVar "millis") (EVar "a"))) (EApp (EApp (EVar "append") (EApp (EVar "millis") (EVar "b"))) (EApp (EVar "millis") (EVar "c"))))) (DoExpr (EBinOp "==" (EVar "l") (EVar "r")))))
(DProp false "Monoid Duration: empty is a two-sided identity" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "millis") (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "append") (EVar "d")) (EVar "empty")) (EVar "d")) (EBinOp "==" (EApp (EApp (EVar "append") (EVar "empty")) (EVar "d")) (EVar "d"))))))
# MARK
(DUse false (UseGroup ("time" "duration") ((mem "add" false) (mem "days" false) (mem "hours" false) (mem "millis" false) (mem "minutes" false) (mem "negate" false) (mem "scale" false) (mem "seconds" false) (mem "toDays" false) (mem "toHours" false) (mem "toMillis" false) (mem "toMinutes" false) (mem "toSeconds" false))))
(DProp false "Duration projections invert their constructors" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")) (ELit (LInt 100000)))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toMillis") (EApp (EVar "millis") (EVar "k"))) (EVar "k")) (EBinOp "==" (EApp (EVar "toSeconds") (EApp (EVar "seconds") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toMinutes") (EApp (EVar "minutes") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toHours") (EApp (EVar "hours") (EVar "k"))) (EVar "k"))) (EBinOp "==" (EApp (EVar "toDays") (EApp (EVar "days") (EVar "k"))) (EVar "k"))))))
(DProp false "Duration projections are the coarser unit's floor" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "-" (ELit (LInt 0)) (EVar "n")) (EVar "n")) (ELit (LInt 100000000)))) (DoLet false false (PVar "d") (EApp (EVar "millis") (EVar "k"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toSeconds") (EVar "d")) (EBinOp "/" (EApp (EVar "toMillis") (EVar "d")) (ELit (LInt 1000)))) (EBinOp "==" (EApp (EVar "toMinutes") (EVar "d")) (EBinOp "/" (EApp (EVar "toSeconds") (EVar "d")) (ELit (LInt 60))))) (EBinOp "==" (EApp (EVar "toHours") (EVar "d")) (EBinOp "/" (EApp (EVar "toMinutes") (EVar "d")) (ELit (LInt 60))))) (EBinOp "==" (EApp (EVar "toDays") (EVar "d")) (EBinOp "/" (EApp (EVar "toHours") (EVar "d")) (ELit (LInt 24))))))))
(DProp false "Ord Duration agrees with toMillis" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "compare") (EApp (EVar "millis") (EVar "a"))) (EApp (EVar "millis") (EVar "b"))) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))) (EBinOp "==" (EBinOp "==" (EApp (EVar "millis") (EVar "a")) (EApp (EVar "millis") (EVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DProp false "Display Duration renders the millisecond count" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EMethodRef "display") (EApp (EVar "millis") (EVar "n"))) (EBinOp "++" (EApp (EVar "intToString") (EVar "n")) (ELit (LString "ms")))))
(DProp false "negate is an involution" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EMethodRef "negate") (EApp (EMethodRef "negate") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "a duration plus its negation is zero" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EMethodRef "add") (EApp (EVar "millis") (EVar "n"))) (EApp (EMethodRef "negate") (EApp (EVar "millis") (EVar "n")))) (EApp (EVar "millis") (ELit (LInt 0)))))
(DProp false "scale 1 is the identity" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scale") (ELit (LInt 1))) (EApp (EVar "millis") (EVar "n"))) (EApp (EVar "millis") (EVar "n"))))
(DProp false "scale (0 - 1) is negate" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "scale") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "millis") (EVar "n"))) (EApp (EMethodRef "negate") (EApp (EVar "millis") (EVar "n")))))
(DProp false "Semigroup Duration is associative" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "c" (TyCon "Int"))) (EBlock (DoLet false false (PVar "l") (EApp (EApp (EMethodRef "append") (EApp (EApp (EMethodRef "append") (EApp (EVar "millis") (EVar "a"))) (EApp (EVar "millis") (EVar "b")))) (EApp (EVar "millis") (EVar "c")))) (DoLet false false (PVar "r") (EApp (EApp (EMethodRef "append") (EApp (EVar "millis") (EVar "a"))) (EApp (EApp (EMethodRef "append") (EApp (EVar "millis") (EVar "b"))) (EApp (EVar "millis") (EVar "c"))))) (DoExpr (EBinOp "==" (EVar "l") (EVar "r")))))
(DProp false "Monoid Duration: empty is a two-sided identity" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "millis") (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "append") (EVar "d")) (EMethodRef "empty")) (EVar "d")) (EBinOp "==" (EApp (EApp (EMethodRef "append") (EMethodRef "empty")) (EVar "d")) (EVar "d"))))))
