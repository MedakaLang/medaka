# META
source_lines=147
stages=DESUGAR,MARK
# SOURCE
-- Tests for the time of day in `stdlib/time/time_of_day.mdk`.

import time.time_of_day.{
  TimeOfDay,
  formatIso,
  fromHms,
  fromHmsMilli,
  hour,
  midnight,
  millisecond,
  minute,
  parseIso,
  second,
  sinceMidnight,
}
import time.duration.{toMillis}
import int.{floorMod}
import test.{expectAll, expectEqual}

-- # Helpers

fields : TimeOfDay -> List Int
fields t = [hour t, minute t, second t, millisecond t]

-- A time of day from four generated Ints, each reduced to its range.
someTime : Int -> Int -> Int -> Int -> Option TimeOfDay
someTime h m s ms =
  fromHmsMilli
    (floorMod h 24)
    (floorMod m 60)
    (floorMod s 60)
    (floorMod ms 1000)

msOfDay : TimeOfDay -> Int
msOfDay t = toMillis (sinceMidnight t)

-- # Construction

test "fromHmsMilli builds the time its arguments name" =
  expectEqual (Some [7, 8, 9, 123]) (map fields (fromHmsMilli 7 8 9 123))

test "fromHms leaves the millisecond at 0" =
  expectEqual (Some [7, 8, 9, 0]) (map fields (fromHms 7 8 9))

test "fromHmsMilli accepts each field at both ends of its range" = expectAll [
  expectEqual (Some [0, 0, 0, 0]) (map fields (fromHmsMilli 0 0 0 0)),
  expectEqual (Some [23, 59, 59, 999]) (map fields (fromHmsMilli 23 59 59 999)),
]

test "fromHmsMilli refuses each field one step outside its range" = expectAll [
  expectEqual None (fromHmsMilli 24 0 0 0),
  expectEqual None (fromHmsMilli (-1) 0 0 0),
  expectEqual None (fromHmsMilli 7 60 0 0),
  expectEqual None (fromHmsMilli 7 (-1) 0 0),
  expectEqual None (fromHmsMilli 7 8 60 0),
  expectEqual None (fromHmsMilli 7 8 (-1) 0),
  expectEqual None (fromHmsMilli 7 8 9 1000),
  expectEqual None (fromHmsMilli 7 8 9 (-1)),
]

test "fromHms refuses hour 24, minute 60 and a leap second" = expectAll [
  expectEqual None (fromHms 24 0 0),
  expectEqual None (fromHms 7 60 0),
  expectEqual None (fromHms 23 59 60),
]

prop "fromHmsMilli answers exactly for fields in range" (h : Int) (m : Int) (s : Int) (ms : Int) =
  let hh = floorMod h 28 - 2
  let mm = floorMod m 64 - 2
  let ss = floorMod s 64 - 2
  let mmss = floorMod ms 1004 - 2
  let inRange =
    hh >= 0
      && hh < 24
      && mm >= 0
      && mm < 60
      && ss >= 0
      && ss < 60
      && mmss >= 0
      && mmss < 1000
  map fields (fromHmsMilli hh mm ss mmss)
    == (if inRange then Some [hh, mm, ss, mmss] else None)

test "midnight is 00:00:00.000" = expectEqual [0, 0, 0, 0] (fields midnight)

-- # sinceMidnight and order

test "sinceMidnight counts hours, minutes, seconds and milliseconds" = expectAll
  [
    expectEqual 0 (msOfDay midnight),
    expectEqual (Some 3600000) (map msOfDay (fromHms 1 0 0)),
    expectEqual (Some 60000) (map msOfDay (fromHms 0 1 0)),
    expectEqual (Some 1000) (map msOfDay (fromHms 0 0 1)),
    expectEqual (Some 1) (map msOfDay (fromHmsMilli 0 0 0 1)),
    expectEqual (Some 86399999) (map msOfDay (fromHmsMilli 23 59 59 999)),
  ]

prop "Ord TimeOfDay agrees with the time since midnight" (a : Int) (b : Int) (c : Int) (d : Int) =
  let x = someTime a b c d
  let y = someTime d c b a
  map2 compare x y == map2 (p q => compare (msOfDay p) (msOfDay q)) x y

-- # ISO 8601 text

test "formatIso prints whole seconds when the millisecond is 0 and three digits otherwise" = expectAll
  [
    expectEqual (Some "07:08:09") (map formatIso (fromHms 7 8 9)),
    expectEqual (Some "00:00:00") (map formatIso (fromHms 0 0 0)),
    expectEqual
      (Some "23:59:59.999")
      (map formatIso (fromHmsMilli 23 59 59 999)),
    expectEqual (Some "07:08:09.001") (map formatIso (fromHmsMilli 7 8 9 1)),
    expectEqual (Some "07:08:09.050") (map formatIso (fromHmsMilli 7 8 9 50)),
  ]

test "parseIso reads what formatIso writes" = expectAll [
  expectEqual (Some [7, 8, 9, 0]) (map fields (parseIso "07:08:09")),
  expectEqual (Some [7, 8, 9, 123]) (map fields (parseIso "07:08:09.123")),
  expectEqual (Some [0, 0, 0, 0]) (map fields (parseIso "00:00:00")),
  expectEqual (Some [23, 59, 59, 999]) (map fields (parseIso "23:59:59.999")),
]

test "parseIso refuses a field out of range" = expectAll [
  expectEqual None (parseIso "24:00:00"),
  expectEqual None (parseIso "07:60:00"),
  expectEqual None (parseIso "23:59:60"),
]

test "parseIso refuses text formatIso never writes" = expectAll [
  expectEqual None (parseIso "7:08:09"),
  expectEqual None (parseIso "07:08"),
  expectEqual None (parseIso "07:08:09.000"),
  expectEqual None (parseIso "07:08:09.5"),
  expectEqual None (parseIso "07:08:09.1234"),
  expectEqual None (parseIso "07:08:09Z"),
  expectEqual None (parseIso "07:08:09 "),
  expectEqual None (parseIso "T07:08:09"),
  expectEqual None (parseIso "07.08.09"),
  expectEqual None (parseIso ""),
]

prop "parseIso inverts formatIso" (h : Int) (m : Int) (s : Int) (ms : Int) =
  let t = someTime h m s ms
  map (x => parseIso (formatIso x)) t == map Some t

prop "Display TimeOfDay is formatIso" (h : Int) (m : Int) (s : Int) (ms : Int) =
  map display (someTime h m s ms) == map formatIso (someTime h m s ms)
# DESUGAR
(DUse false (UseGroup ("time" "time_of_day") ((mem "TimeOfDay" false) (mem "formatIso" false) (mem "fromHms" false) (mem "fromHmsMilli" false) (mem "hour" false) (mem "midnight" false) (mem "millisecond" false) (mem "minute" false) (mem "parseIso" false) (mem "second" false) (mem "sinceMidnight" false))))
(DUse false (UseGroup ("time" "duration") ((mem "toMillis" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "fields" (TyFun (TyCon "TimeOfDay") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "fields" ((PVar "t")) (EListLit (EApp (EVar "hour") (EVar "t")) (EApp (EVar "minute") (EVar "t")) (EApp (EVar "second") (EVar "t")) (EApp (EVar "millisecond") (EVar "t"))))
(DTypeSig false "someTime" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "TimeOfDay")))))))
(DFunDef false "someTime" ((PVar "h") (PVar "m") (PVar "s") (PVar "ms")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EApp (EApp (EVar "floorMod") (EVar "h")) (ELit (LInt 24)))) (EApp (EApp (EVar "floorMod") (EVar "m")) (ELit (LInt 60)))) (EApp (EApp (EVar "floorMod") (EVar "s")) (ELit (LInt 60)))) (EApp (EApp (EVar "floorMod") (EVar "ms")) (ELit (LInt 1000)))))
(DTypeSig false "msOfDay" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "msOfDay" ((PVar "t")) (EApp (EVar "toMillis") (EApp (EVar "sinceMidnight") (EVar "t"))))
(DTest false "fromHmsMilli builds the time its arguments name" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 123))))) (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))))
(DTest false "fromHms leaves the millisecond at 0" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 0))))) (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))))))
(DTest false "fromHmsMilli accepts each field at both ends of its range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 23)) (ELit (LInt 59)) (ELit (LInt 59)) (ELit (LInt 999))))) (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))))))
(DTest false "fromHmsMilli refuses each field one step outside its range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 24))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 60))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 60))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1000)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "fromHms refuses hour 24, minute 60 and a leap second" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 24))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 7))) (ELit (LInt 60))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 60)))))))
(DProp false "fromHmsMilli answers exactly for fields in range" ((pp "h" (TyCon "Int")) (pp "m" (TyCon "Int")) (pp "s" (TyCon "Int")) (pp "ms" (TyCon "Int"))) (EBlock (DoLet false false (PVar "hh") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "h")) (ELit (LInt 28))) (ELit (LInt 2)))) (DoLet false false (PVar "mm") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "m")) (ELit (LInt 64))) (ELit (LInt 2)))) (DoLet false false (PVar "ss") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "s")) (ELit (LInt 64))) (ELit (LInt 2)))) (DoLet false false (PVar "mmss") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "ms")) (ELit (LInt 1004))) (ELit (LInt 2)))) (DoLet false false (PVar "inRange") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "hh") (ELit (LInt 0))) (EBinOp "<" (EVar "hh") (ELit (LInt 24)))) (EBinOp ">=" (EVar "mm") (ELit (LInt 0)))) (EBinOp "<" (EVar "mm") (ELit (LInt 60)))) (EBinOp ">=" (EVar "ss") (ELit (LInt 0)))) (EBinOp "<" (EVar "ss") (ELit (LInt 60)))) (EBinOp ">=" (EVar "mmss") (ELit (LInt 0)))) (EBinOp "<" (EVar "mmss") (ELit (LInt 1000))))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EVar "hh")) (EVar "mm")) (EVar "ss")) (EVar "mmss"))) (EIf (EVar "inRange") (EApp (EVar "Some") (EListLit (EVar "hh") (EVar "mm") (EVar "ss") (EVar "mmss"))) (EVar "None"))))))
(DTest false "midnight is 00:00:00.000" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "fields") (EVar "midnight"))))
(DTest false "sinceMidnight counts hours, minutes, seconds and milliseconds" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "msOfDay") (EVar "midnight"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3600000)))) (EApp (EApp (EVar "map") (EVar "msOfDay")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 60000)))) (EApp (EApp (EVar "map") (EVar "msOfDay")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1000)))) (EApp (EApp (EVar "map") (EVar "msOfDay")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "msOfDay")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 86399999)))) (EApp (EApp (EVar "map") (EVar "msOfDay")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))))))
(DProp false "Ord TimeOfDay agrees with the time since midnight" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "c" (TyCon "Int")) (pp "d" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d"))) (DoLet false false (PVar "y") (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "d")) (EVar "c")) (EVar "b")) (EVar "a"))) (DoExpr (EBinOp "==" (EApp (EApp (EApp (EVar "map2") (EVar "compare")) (EVar "x")) (EVar "y")) (EApp (EApp (EApp (EVar "map2") (ELam ((PVar "p") (PVar "q")) (EApp (EApp (EVar "compare") (EApp (EVar "msOfDay") (EVar "p"))) (EApp (EVar "msOfDay") (EVar "q"))))) (EVar "x")) (EVar "y"))))))
(DTest false "formatIso prints whole seconds when the millisecond is 0 and three digits otherwise" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "07:08:09")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "00:00:00")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "23:59:59.999")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "07:08:09.001")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "07:08:09.050")))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 50))))))))
(DTest false "parseIso reads what formatIso writes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 0))))) (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EVar "parseIso") (ELit (LString "07:08:09"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 123))))) (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EVar "parseIso") (ELit (LString "07:08:09.123"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EVar "parseIso") (ELit (LString "00:00:00"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 23)) (ELit (LInt 59)) (ELit (LInt 59)) (ELit (LInt 999))))) (EApp (EApp (EVar "map") (EVar "fields")) (EApp (EVar "parseIso") (ELit (LString "23:59:59.999"))))))))
(DTest false "parseIso refuses a field out of range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "24:00:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:60:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "23:59:60")))))))
(DTest false "parseIso refuses text formatIso never writes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "7:08:09")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09.000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09.5")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09.1234")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09 ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "T07:08:09")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07.08.09")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "")))))))
(DProp false "parseIso inverts formatIso" ((pp "h" (TyCon "Int")) (pp "m" (TyCon "Int")) (pp "s" (TyCon "Int")) (pp "ms" (TyCon "Int"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "h")) (EVar "m")) (EVar "s")) (EVar "ms"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "x"))))) (EVar "t")) (EApp (EApp (EVar "map") (EVar "Some")) (EVar "t"))))))
(DProp false "Display TimeOfDay is formatIso" ((pp "h" (TyCon "Int")) (pp "m" (TyCon "Int")) (pp "s" (TyCon "Int")) (pp "ms" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "display")) (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "h")) (EVar "m")) (EVar "s")) (EVar "ms"))) (EApp (EApp (EVar "map") (EVar "formatIso")) (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "h")) (EVar "m")) (EVar "s")) (EVar "ms")))))
# MARK
(DUse false (UseGroup ("time" "time_of_day") ((mem "TimeOfDay" false) (mem "formatIso" false) (mem "fromHms" false) (mem "fromHmsMilli" false) (mem "hour" false) (mem "midnight" false) (mem "millisecond" false) (mem "minute" false) (mem "parseIso" false) (mem "second" false) (mem "sinceMidnight" false))))
(DUse false (UseGroup ("time" "duration") ((mem "toMillis" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "fields" (TyFun (TyCon "TimeOfDay") (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "fields" ((PVar "t")) (EListLit (EApp (EVar "hour") (EVar "t")) (EApp (EVar "minute") (EVar "t")) (EApp (EVar "second") (EVar "t")) (EApp (EVar "millisecond") (EVar "t"))))
(DTypeSig false "someTime" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Option") (TyCon "TimeOfDay")))))))
(DFunDef false "someTime" ((PVar "h") (PVar "m") (PVar "s") (PVar "ms")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EApp (EApp (EVar "floorMod") (EVar "h")) (ELit (LInt 24)))) (EApp (EApp (EVar "floorMod") (EVar "m")) (ELit (LInt 60)))) (EApp (EApp (EVar "floorMod") (EVar "s")) (ELit (LInt 60)))) (EApp (EApp (EVar "floorMod") (EVar "ms")) (ELit (LInt 1000)))))
(DTypeSig false "msOfDay" (TyFun (TyCon "TimeOfDay") (TyCon "Int")))
(DFunDef false "msOfDay" ((PVar "t")) (EApp (EVar "toMillis") (EApp (EVar "sinceMidnight") (EVar "t"))))
(DTest false "fromHmsMilli builds the time its arguments name" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 123))))) (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 123))))))
(DTest false "fromHms leaves the millisecond at 0" (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 0))))) (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))))))
(DTest false "fromHmsMilli accepts each field at both ends of its range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 23)) (ELit (LInt 59)) (ELit (LInt 59)) (ELit (LInt 999))))) (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))))))
(DTest false "fromHmsMilli refuses each field one step outside its range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 24))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 60))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 60))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (EUnOp "-" (ELit (LInt 1)))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1000)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (EUnOp "-" (ELit (LInt 1))))))))
(DTest false "fromHms refuses hour 24, minute 60 and a leap second" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 24))) (ELit (LInt 0))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 7))) (ELit (LInt 60))) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 60)))))))
(DProp false "fromHmsMilli answers exactly for fields in range" ((pp "h" (TyCon "Int")) (pp "m" (TyCon "Int")) (pp "s" (TyCon "Int")) (pp "ms" (TyCon "Int"))) (EBlock (DoLet false false (PVar "hh") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "h")) (ELit (LInt 28))) (ELit (LInt 2)))) (DoLet false false (PVar "mm") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "m")) (ELit (LInt 64))) (ELit (LInt 2)))) (DoLet false false (PVar "ss") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "s")) (ELit (LInt 64))) (ELit (LInt 2)))) (DoLet false false (PVar "mmss") (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "ms")) (ELit (LInt 1004))) (ELit (LInt 2)))) (DoLet false false (PVar "inRange") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "hh") (ELit (LInt 0))) (EBinOp "<" (EVar "hh") (ELit (LInt 24)))) (EBinOp ">=" (EVar "mm") (ELit (LInt 0)))) (EBinOp "<" (EVar "mm") (ELit (LInt 60)))) (EBinOp ">=" (EVar "ss") (ELit (LInt 0)))) (EBinOp "<" (EVar "ss") (ELit (LInt 60)))) (EBinOp ">=" (EVar "mmss") (ELit (LInt 0)))) (EBinOp "<" (EVar "mmss") (ELit (LInt 1000))))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (EVar "hh")) (EVar "mm")) (EVar "ss")) (EVar "mmss"))) (EIf (EVar "inRange") (EApp (EVar "Some") (EListLit (EVar "hh") (EVar "mm") (EVar "ss") (EVar "mmss"))) (EVar "None"))))))
(DTest false "midnight is 00:00:00.000" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (EApp (EVar "fields") (EVar "midnight"))))
(DTest false "sinceMidnight counts hours, minutes, seconds and milliseconds" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "msOfDay") (EVar "midnight"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3600000)))) (EApp (EApp (EMethodRef "map") (EVar "msOfDay")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 1))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 60000)))) (EApp (EApp (EMethodRef "map") (EVar "msOfDay")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 0))) (ELit (LInt 1))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1000)))) (EApp (EApp (EMethodRef "map") (EVar "msOfDay")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "msOfDay")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 86399999)))) (EApp (EApp (EMethodRef "map") (EVar "msOfDay")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))))))
(DProp false "Ord TimeOfDay agrees with the time since midnight" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int")) (pp "c" (TyCon "Int")) (pp "d" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "a")) (EVar "b")) (EVar "c")) (EVar "d"))) (DoLet false false (PVar "y") (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "d")) (EVar "c")) (EVar "b")) (EVar "a"))) (DoExpr (EBinOp "==" (EApp (EApp (EApp (EDictApp "map2") (EMethodRef "compare")) (EVar "x")) (EVar "y")) (EApp (EApp (EApp (EDictApp "map2") (ELam ((PVar "p") (PVar "q")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "msOfDay") (EVar "p"))) (EApp (EVar "msOfDay") (EVar "q"))))) (EVar "x")) (EVar "y"))))))
(DTest false "formatIso prints whole seconds when the millisecond is 0 and three digits otherwise" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "07:08:09")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "00:00:00")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EVar "fromHms") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "23:59:59.999")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 23))) (ELit (LInt 59))) (ELit (LInt 59))) (ELit (LInt 999))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "07:08:09.001")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "07:08:09.050")))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EApp (EVar "fromHmsMilli") (ELit (LInt 7))) (ELit (LInt 8))) (ELit (LInt 9))) (ELit (LInt 50))))))))
(DTest false "parseIso reads what formatIso writes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 0))))) (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EVar "parseIso") (ELit (LString "07:08:09"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 7)) (ELit (LInt 8)) (ELit (LInt 9)) (ELit (LInt 123))))) (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EVar "parseIso") (ELit (LString "07:08:09.123"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EVar "parseIso") (ELit (LString "00:00:00"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 23)) (ELit (LInt 59)) (ELit (LInt 59)) (ELit (LInt 999))))) (EApp (EApp (EMethodRef "map") (EVar "fields")) (EApp (EVar "parseIso") (ELit (LString "23:59:59.999"))))))))
(DTest false "parseIso refuses a field out of range" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "24:00:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:60:00")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "23:59:60")))))))
(DTest false "parseIso refuses text formatIso never writes" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "7:08:09")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09.000")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09.5")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09.1234")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09Z")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07:08:09 ")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "T07:08:09")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "07.08.09")))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "parseIso") (ELit (LString "")))))))
(DProp false "parseIso inverts formatIso" ((pp "h" (TyCon "Int")) (pp "m" (TyCon "Int")) (pp "s" (TyCon "Int")) (pp "ms" (TyCon "Int"))) (EBlock (DoLet false false (PVar "t") (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "h")) (EVar "m")) (EVar "s")) (EVar "ms"))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EVar "parseIso") (EApp (EVar "formatIso") (EVar "x"))))) (EVar "t")) (EApp (EApp (EMethodRef "map") (EVar "Some")) (EVar "t"))))))
(DProp false "Display TimeOfDay is formatIso" ((pp "h" (TyCon "Int")) (pp "m" (TyCon "Int")) (pp "s" (TyCon "Int")) (pp "ms" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "h")) (EVar "m")) (EVar "s")) (EVar "ms"))) (EApp (EApp (EMethodRef "map") (EVar "formatIso")) (EApp (EApp (EApp (EApp (EVar "someTime") (EVar "h")) (EVar "m")) (EVar "s")) (EVar "ms")))))
