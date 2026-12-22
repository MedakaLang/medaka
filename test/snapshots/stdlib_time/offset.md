# META
source_lines=58
stages=DESUGAR,MARK
# SOURCE
{- | A fixed offset from UTC.

   An `Offset` says how far a local clock is ahead of UTC, or behind it, in
   whole minutes: `+02:00` is 120 and `-05:30` is -330. `fromMinutes` builds
   one, `toMinutes` reads it back and `utc` is the offset of 0.

   The module `time.date_time` keeps every date and time in UTC and takes an
   offset where a local clock matters: to write or read RFC 3339 text, and
   to show or read the fields a clock at the offset shows.

   An offset is not a time zone: it does not change with the season. -}

import string.{padLeft}

{- | A fixed offset from UTC, in whole minutes, from -23:59 to +23:59.

   East of Greenwich is positive. -}
export data Offset = Offset Int deriving (Eq, Ord, Debug)

{- | The offset of UTC itself, 0 minutes.

   > toMinutes utc
   0 -}
export
utc : Offset
utc = Offset 0

{- | The offset a number of minutes east of UTC, west when the number is
   negative, or `None` when it is beyond 23 hours and 59 minutes.

   > map toMinutes (fromMinutes 120)
   Some 120
   > map display (fromMinutes (0 - 330))
   Some "-05:30"
   > fromMinutes 1440
   None -}
export
fromMinutes : Int -> Option Offset
fromMinutes n = if n >= 0 - 1439 && n <= 1439 then Some (Offset n) else None

{- | The minutes the offset is east of UTC, negative when it is west.

   > toMinutes utc
   0 -}
export
toMinutes : Offset -> Int
toMinutes (Offset n) = n

{- | `display` renders an offset as RFC 3339 writes it: `Z` for `utc`, and
   otherwise a sign, two digits of hours, a colon and two digits of minutes. -}
export impl Display Offset where
  display (Offset n) =
    if n == 0 then
      "Z"
    else
      let sign = if n < 0 then "-" else "+"
      let m = abs n
      "\{sign}\{padLeft 2 '0' (intToString (m / 60))}:\{padLeft 2 '0' (intToString (m % 60))}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "padLeft" false))))
(DData Abstract "Offset" () ((variant "Offset" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Offset")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Offset" (PVar "$der$a0")) (PCon "Offset" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "Offset")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Offset" (PVar "$der$a0")) (PCon "Offset" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Offset")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Offset" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Offset ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "utc" (TyCon "Offset"))
(DFunDef false "utc" () (EApp (EVar "Offset") (ELit (LInt 0))))
(DTypeSig true "fromMinutes" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Offset"))))
(DFunDef false "fromMinutes" ((PVar "n")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1439)))) (EBinOp "<=" (EVar "n") (ELit (LInt 1439)))) (EApp (EVar "Some") (EApp (EVar "Offset") (EVar "n"))) (EVar "None")))
(DTypeSig true "toMinutes" (TyFun (TyCon "Offset") (TyCon "Int")))
(DFunDef false "toMinutes" ((PCon "Offset" (PVar "n"))) (EVar "n"))
(DImpl true "Display" ((TyCon "Offset")) () ((im "display" ((PCon "Offset" (PVar "n"))) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (ELit (LString "Z")) (EBlock (DoLet false false (PVar "sign") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (ELit (LString "-")) (ELit (LString "+")))) (DoLet false false (PVar "m") (EApp (EVar "abs") (EVar "n"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sign"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "/" (EVar "m") (ELit (LInt 60))))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "%" (EVar "m") (ELit (LInt 60))))))) (ELit (LString "")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "padLeft" false))))
(DData Abstract "Offset" () ((variant "Offset" (ConPos (TyCon "Int")))) ())
(DImpl true "Eq" ((TyCon "Offset")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Offset" (PVar "$der$a0")) (PCon "Offset" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Ord" ((TyCon "Offset")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Offset" (PVar "$der$a0")) (PCon "Offset" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Offset")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Offset" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Offset ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "utc" (TyCon "Offset"))
(DFunDef false "utc" () (EApp (EVar "Offset") (ELit (LInt 0))))
(DTypeSig true "fromMinutes" (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Offset"))))
(DFunDef false "fromMinutes" ((PVar "n")) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "n") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1439)))) (EBinOp "<=" (EVar "n") (ELit (LInt 1439)))) (EApp (EVar "Some") (EApp (EVar "Offset") (EVar "n"))) (EVar "None")))
(DTypeSig true "toMinutes" (TyFun (TyCon "Offset") (TyCon "Int")))
(DFunDef false "toMinutes" ((PCon "Offset" (PVar "n"))) (EVar "n"))
(DImpl true "Display" ((TyCon "Offset")) () ((im "display" ((PCon "Offset" (PVar "n"))) (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (ELit (LString "Z")) (EBlock (DoLet false false (PVar "sign") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (ELit (LString "-")) (ELit (LString "+")))) (DoLet false false (PVar "m") (EApp (EMethodRef "abs") (EVar "n"))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "sign"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "/" (EVar "m") (ELit (LInt 60))))))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EBinOp "%" (EVar "m") (ELit (LInt 60))))))) (ELit (LString "")))))))))
