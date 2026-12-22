# META
source_lines=170
stages=DESUGAR,MARK
# SOURCE
{- | A time of day, to the millisecond, with no date.

   A `TimeOfDay` is always a time a clock shows, from 00:00:00.000 to
   23:59:59.999. `fromHms` and `fromHmsMilli` build one and answer `None`
   for a field out of range; `hour`, `minute`, `second` and `millisecond`
   read it back. `midnight` is the first time of the day, and
   `sinceMidnight` is the `Duration` of `time.duration` since it.
   `formatIso` and `parseIso` convert to and from ISO 8601 text.

   The module `time.date_time` puts a date and a time of day together. -}

import int as Int
import regex.{Regex, compileOrPanic, find as reFind}
import string.{padLeft}
import time.duration.{Duration, millis, toMillis}

{- | A time of day, to the millisecond.

   Times compare from midnight onward. There is no second 60: a leap second
   is not a `TimeOfDay`. -}
export data TimeOfDay = TimeOfDay {
  hour : Int,
  minute : Int,
  second : Int,
  millisecond : Int,
} deriving (Eq, Ord, Debug)

{- | The time of day at this hour, minute and second, or `None` when a field
   is out of range.

   The hour must be from 0 to 23, and the minute and second from 0 to 59.

   > map formatIso (fromHms 7 8 9)
   Some "07:08:09"
   > fromHms 24 0 0
   None -}
export
fromHms : Int -> Int -> Int -> Option TimeOfDay
fromHms h m s = fromHmsMilli h m s 0

{- | The time of day at this hour, minute, second and millisecond, or `None`
   when a field is out of range.

   The hour must be from 0 to 23, the minute and second from 0 to 59 and the
   millisecond from 0 to 999.

   > map formatIso (fromHmsMilli 7 8 9 50)
   Some "07:08:09.050"
   > fromHmsMilli 7 8 9 1000
   None -}
export
fromHmsMilli : Int -> Int -> Int -> Int -> Option TimeOfDay
fromHmsMilli h m s ms =
  if between 0 23 h && between 0 59 m && between 0 59 s && between 0 999 ms then
    Some TimeOfDay { hour = h, minute = m, second = s, millisecond = ms }
  else
    None

between : Int -> Int -> Int -> Bool
between lo hi n = n >= lo && n <= hi

{- | The first time of the day, 00:00:00.

   > formatIso midnight
   "00:00:00" -}
export
midnight : TimeOfDay
midnight = TimeOfDay { hour = 0, minute = 0, second = 0, millisecond = 0 }

{- | The hour of the day, from 0 to 23.

   > map hour (fromHms 7 8 9)
   Some 7 -}
export
hour : TimeOfDay -> Int
hour t = t.hour

{- | The minute of the hour, from 0 to 59.

   > map minute (fromHms 7 8 9)
   Some 8 -}
export
minute : TimeOfDay -> Int
minute t = t.minute

{- | The second of the minute, from 0 to 59.

   > map second (fromHms 7 8 9)
   Some 9 -}
export
second : TimeOfDay -> Int
second t = t.second

{- | The millisecond of the second, from 0 to 999.

   > map millisecond (fromHmsMilli 7 8 9 50)
   Some 50 -}
export
millisecond : TimeOfDay -> Int
millisecond t = t.millisecond

{- | The time elapsed since midnight.

   > map (t => toMillis (sinceMidnight t)) (fromHmsMilli 0 1 30 500)
   Some 90500 -}
export
sinceMidnight : TimeOfDay -> Duration
sinceMidnight t =
  millis (((t.hour * 60 + t.minute) * 60 + t.second) * 1000 + t.millisecond)

pad2 : Int -> String
pad2 n = padLeft 2 '0' (intToString n)

{- | The time of day in ISO 8601 form, `hh:mm:ss`, or `hh:mm:ss.mmm` when
   the millisecond is not 0.

   The fraction, when present, is always three digits.

   > map formatIso (fromHms 23 59 59)
   Some "23:59:59"
   > map formatIso (fromHmsMilli 0 0 0 1)
   Some "00:00:00.001" -}
export
formatIso : TimeOfDay -> String
formatIso t =
  let frac =
    if t.millisecond == 0 then
      ""
    else
      ".\{padLeft 3 '0' (intToString t.millisecond)}"
  "\{pad2 t.hour}:\{pad2 t.minute}:\{pad2 t.second}\{frac}"

isoRe : Regex
isoRe = compileOrPanic "^(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?$"

{- | The time of day written in ISO 8601 form, `hh:mm:ss` or `hh:mm:ss.mmm`,
   or `None`.

   Exactly the form `formatIso` produces is accepted, and nothing else: no
   missing zero padding, no text around the time, and a fraction of a second
   only as three digits that are not all zero. Hour 24 and second 60 are
   refused.

   > map (t => toMillis (sinceMidnight t)) (parseIso "00:00:01.500")
   Some 1500
   > parseIso "24:00:00"
   None
   > parseIso "7:08:09"
   None
   > parseIso "07:08:09.000"
   None -}
export
parseIso : String -> Option TimeOfDay
parseIso s = do
  m <- reFind isoRe s
  match m.groups
    (Some gh) :: (Some gm) :: (Some gs) :: gms :: [] => do
      h <- Int.parse gh.text
      mi <- Int.parse gm.text
      sec <- Int.parse gs.text
      ms <- match gms
        Some g => Int.parse g.text
        None => Some 0
      t <- fromHmsMilli h mi sec ms
      if formatIso t == s then Some t else None
    _ => None

-- | `display` renders a time of day in ISO 8601 form, like `formatIso`.
export impl Display TimeOfDay where
  display t = formatIso t
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind"))))
(DUse false (UseGroup ("string") ((mem "padLeft" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "millis" false) (mem "toMillis" false))))
(DData Abstract "TimeOfDay" () ((variant "TimeOfDay" (ConNamed (field "hour" (TyCon "Int")) (field "minute" (TyCon "Int")) (field "second" (TyCon "Int")) (field "millisecond" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "TimeOfDay")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TimeOfDay" ((rf "hour" (PVar "$der$a0")) (rf "minute" (PVar "$der$a1")) (rf "second" (PVar "$der$a2")) (rf "millisecond" (PVar "$der$a3"))) false) (PRec "TimeOfDay" ((rf "hour" (PVar "$der$b0")) (rf "minute" (PVar "$der$b1")) (rf "second" (PVar "$der$b2")) (rf "millisecond" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Ord" ((TyCon "TimeOfDay")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TimeOfDay" ((rf "hour" (PVar "$der$a0")) (rf "minute" (PVar "$der$a1")) (rf "second" (PVar "$der$a2")) (rf "millisecond" (PVar "$der$a3"))) false) (PRec "TimeOfDay" ((rf "hour" (PVar "$der$b0")) (rf "minute" (PVar "$der$b1")) (rf "second" (PVar "$der$b2")) (rf "millisecond" (PVar "$der$b3"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a3")) (EVar "$der$b3"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "TimeOfDay")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "TimeOfDay" ((rf "hour" (PVar "$der$a0")) (rf "minute" (PVar "$der$a1")) (rf "second" (PVar "$der$a2")) (rf "millisecond" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TimeOfDay {")) (ELit (LString " hour = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", minute = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", second = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", millisecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "fromHms" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "TimeOfDay"))))))
(DFunDef false "fromHms" ((PVar "h") (PVar "m") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EVar "h")) (EVar "m")) (EVar "s")) (ELit (LInt 0))))
(DTypeSig true "fromHmsMilli" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "TimeOfDay")))))))
(DFunDef false "fromHmsMilli" ((PVar "h") (PVar "m") (PVar "s") (PVar "ms")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 23))) (EVar "h")) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 59))) (EVar "m"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 59))) (EVar "s"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 999))) (EVar "ms"))) (EApp (EVar "Some") (ERecordCreate "TimeOfDay" ((fa "hour" (EVar "h")) (fa "minute" (EVar "m")) (fa "second" (EVar "s")) (fa "millisecond" (EVar "ms"))))) (EVar "None")))
(DTypeSig false "between" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "between" ((PVar "lo") (PVar "hi") (PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (EVar "lo")) (EBinOp "<=" (EVar "n") (EVar "hi"))))
(DTypeSig true "midnight" (TyCon "TimeOfDay"))
(DFunDef false "midnight" () (ERecordCreate "TimeOfDay" ((fa "hour" (ELit (LInt 0))) (fa "minute" (ELit (LInt 0))) (fa "second" (ELit (LInt 0))) (fa "millisecond" (ELit (LInt 0))))))
(DTypeSig true "hour" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "hour" ((PVar "t")) (EFieldAccess (EVar "t") "hour"))
(DTypeSig true "minute" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "minute" ((PVar "t")) (EFieldAccess (EVar "t") "minute"))
(DTypeSig true "second" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "second" ((PVar "t")) (EFieldAccess (EVar "t") "second"))
(DTypeSig true "millisecond" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "millisecond" ((PVar "t")) (EFieldAccess (EVar "t") "millisecond"))
(DTypeSig true "sinceMidnight" (TyFun (TyCon "TimeOfDay") (TyCon "Duration")))
(DFunDef false "sinceMidnight" ((PVar "t")) (EApp (EVar "millis") (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EFieldAccess (EVar "t") "hour") (ELit (LInt 60))) (EFieldAccess (EVar "t") "minute")) (ELit (LInt 60))) (EFieldAccess (EVar "t") "second")) (ELit (LInt 1000))) (EFieldAccess (EVar "t") "millisecond"))))
(DTypeSig false "pad2" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pad2" ((PVar "n")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig true "formatIso" (TyFun (TyCon "TimeOfDay") (TyCon "String")))
(DFunDef false "formatIso" ((PVar "t")) (EBlock (DoLet false false (PVar "frac") (EIf (EBinOp "==" (EFieldAccess (EVar "t") "millisecond") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EFieldAccess (EVar "t") "millisecond"))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "t") "hour")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "t") "minute")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "t") "second")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "frac"))) (ELit (LString ""))))))
(DTypeSig false "isoRe" (TyCon "Regex"))
(DFunDef false "isoRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?$"))))
(DTypeSig true "parseIso" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "TimeOfDay"))))
(DFunDef false "parseIso" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "isoRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gm")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gms") (PList))))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gm") "text"))) (ELam ((PVar "mi")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (ELam ((PVar "sec")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "gms") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EVar "h")) (EVar "mi")) (EVar "sec")) (EVar "ms"))) (ELam ((PVar "t")) (EIf (EBinOp "==" (EApp (EVar "formatIso") (EVar "t")) (EVar "s")) (EApp (EVar "Some") (EVar "t")) (EVar "None"))))))))))))) (arm PWild () (EVar "None"))))))
(DImpl true "Display" ((TyCon "TimeOfDay")) () ((im "display" ((PVar "t")) (EApp (EVar "formatIso") (EVar "t")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("int") "Int"))
(DUse false (UseGroup ("regex") ((mem "Regex" false) (mem "compileOrPanic" false) (mem "find" false "reFind"))))
(DUse false (UseGroup ("string") ((mem "padLeft" false))))
(DUse false (UseGroup ("time" "duration") ((mem "Duration" false) (mem "millis" false) (mem "toMillis" false))))
(DData Abstract "TimeOfDay" () ((variant "TimeOfDay" (ConNamed (field "hour" (TyCon "Int")) (field "minute" (TyCon "Int")) (field "second" (TyCon "Int")) (field "millisecond" (TyCon "Int"))))) ())
(DImpl true "Eq" ((TyCon "TimeOfDay")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TimeOfDay" ((rf "hour" (PVar "$der$a0")) (rf "minute" (PVar "$der$a1")) (rf "second" (PVar "$der$a2")) (rf "millisecond" (PVar "$der$a3"))) false) (PRec "TimeOfDay" ((rf "hour" (PVar "$der$b0")) (rf "minute" (PVar "$der$b1")) (rf "second" (PVar "$der$b2")) (rf "millisecond" (PVar "$der$b3"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))))))))
(DImpl true "Ord" ((TyCon "TimeOfDay")) () ((im "compare" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "TimeOfDay" ((rf "hour" (PVar "$der$a0")) (rf "minute" (PVar "$der$a1")) (rf "second" (PVar "$der$a2")) (rf "millisecond" (PVar "$der$a3"))) false) (PRec "TimeOfDay" ((rf "hour" (PVar "$der$b0")) (rf "minute" (PVar "$der$b1")) (rf "second" (PVar "$der$b2")) (rf "millisecond" (PVar "$der$b3"))) false)) () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a0")) (EVar "$der$b0")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a1")) (EVar "$der$b1")) (arm (PCon "Eq") () (EMatch (EApp (EApp (EVar "$core.compare") (EVar "$der$a2")) (EVar "$der$b2")) (arm (PCon "Eq") () (EApp (EApp (EVar "$core.compare") (EVar "$der$a3")) (EVar "$der$b3"))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c")))) (arm (PVar "$der$c") () (EVar "$der$c"))))))))
(DImpl true "Debug" ((TyCon "TimeOfDay")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "TimeOfDay" ((rf "hour" (PVar "$der$a0")) (rf "minute" (PVar "$der$a1")) (rf "second" (PVar "$der$a2")) (rf "millisecond" (PVar "$der$a3"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "TimeOfDay {")) (ELit (LString " hour = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", minute = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", second = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", millisecond = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString " }"))))))))
(DTypeSig true "fromHms" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "TimeOfDay"))))))
(DFunDef false "fromHms" ((PVar "h") (PVar "m") (PVar "s")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EVar "h")) (EVar "m")) (EVar "s")) (ELit (LInt 0))))
(DTypeSig true "fromHmsMilli" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "TimeOfDay")))))))
(DFunDef false "fromHmsMilli" ((PVar "h") (PVar "m") (PVar "s") (PVar "ms")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 23))) (EVar "h")) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 59))) (EVar "m"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 59))) (EVar "s"))) (EApp (EApp (EApp (EVar "between") (ELit (LInt 0))) (ELit (LInt 999))) (EVar "ms"))) (EApp (EVar "Some") (ERecordCreate "TimeOfDay" ((fa "hour" (EVar "h")) (fa "minute" (EVar "m")) (fa "second" (EVar "s")) (fa "millisecond" (EVar "ms"))))) (EVar "None")))
(DTypeSig false "between" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "between" ((PVar "lo") (PVar "hi") (PVar "n")) (EBinOp "&&" (EBinOp ">=" (EVar "n") (EVar "lo")) (EBinOp "<=" (EVar "n") (EVar "hi"))))
(DTypeSig true "midnight" (TyCon "TimeOfDay"))
(DFunDef false "midnight" () (ERecordCreate "TimeOfDay" ((fa "hour" (ELit (LInt 0))) (fa "minute" (ELit (LInt 0))) (fa "second" (ELit (LInt 0))) (fa "millisecond" (ELit (LInt 0))))))
(DTypeSig true "hour" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "hour" ((PVar "t")) (EFieldAccess (EVar "t") "hour"))
(DTypeSig true "minute" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "minute" ((PVar "t")) (EFieldAccess (EVar "t") "minute"))
(DTypeSig true "second" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "second" ((PVar "t")) (EFieldAccess (EVar "t") "second"))
(DTypeSig true "millisecond" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "millisecond" ((PVar "t")) (EFieldAccess (EVar "t") "millisecond"))
(DTypeSig true "sinceMidnight" (TyFun (TyCon "TimeOfDay") (TyCon "Duration")))
(DFunDef false "sinceMidnight" ((PVar "t")) (EApp (EVar "millis") (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EBinOp "+" (EBinOp "*" (EFieldAccess (EVar "t") "hour") (ELit (LInt 60))) (EFieldAccess (EVar "t") "minute")) (ELit (LInt 60))) (EFieldAccess (EVar "t") "second")) (ELit (LInt 1000))) (EFieldAccess (EVar "t") "millisecond"))))
(DTypeSig false "pad2" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "pad2" ((PVar "n")) (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 2))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig true "formatIso" (TyFun (TyCon "TimeOfDay") (TyCon "String")))
(DFunDef false "formatIso" ((PVar "t")) (EBlock (DoLet false false (PVar "frac") (EIf (EBinOp "==" (EFieldAccess (EVar "t") "millisecond") (ELit (LInt 0))) (ELit (LString "")) (EBinOp "++" (EBinOp "++" (ELit (LString ".")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "padLeft") (ELit (LInt 3))) (ELit (LChar "0"))) (EApp (EVar "intToString") (EFieldAccess (EVar "t") "millisecond"))))) (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "t") "hour")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "t") "minute")))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "pad2") (EFieldAccess (EVar "t") "second")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "frac"))) (ELit (LString ""))))))
(DTypeSig false "isoRe" (TyCon "Regex"))
(DFunDef false "isoRe" () (EApp (EVar "compileOrPanic") (ELit (LString "^(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d{3}))?$"))))
(DTypeSig true "parseIso" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "TimeOfDay"))))
(DFunDef false "parseIso" ((PVar "s")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "reFind") (EVar "isoRe")) (EVar "s"))) (ELam ((PVar "m")) (EMatch (EFieldAccess (EVar "m") "groups") (arm (PCons (PCon "Some" (PVar "gh")) (PCons (PCon "Some" (PVar "gm")) (PCons (PCon "Some" (PVar "gs")) (PCons (PVar "gms") (PList))))) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gh") "text"))) (ELam ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gm") "text"))) (ELam ((PVar "mi")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "Int.parse") (EFieldAccess (EVar "gs") "text"))) (ELam ((PVar "sec")) (EApp (EApp (EVar "$core.andThen") (EMatch (EVar "gms") (arm (PCon "Some" (PVar "g")) () (EApp (EVar "Int.parse") (EFieldAccess (EVar "g") "text"))) (arm (PCon "None") () (EApp (EVar "Some") (ELit (LInt 0)))))) (ELam ((PVar "ms")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EVar "h")) (EVar "mi")) (EVar "sec")) (EVar "ms"))) (ELam ((PVar "t")) (EIf (EBinOp "==" (EApp (EVar "formatIso") (EVar "t")) (EVar "s")) (EApp (EVar "Some") (EVar "t")) (EVar "None"))))))))))))) (arm PWild () (EVar "None"))))))
(DImpl true "Display" ((TyCon "TimeOfDay")) () ((im "display" ((PVar "t")) (EApp (EVar "formatIso") (EVar "t")))))
