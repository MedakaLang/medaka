# META
source_lines=45
stages=DESUGAR,MARK
# SOURCE
-- Tests for the fixed offset from UTC in `stdlib/time/offset.mdk`.

import time.offset.{fromMinutes, toMinutes, utc}
import int.{floorMod}
import test.{expectAll, expectEqual}

-- A generated Int reduced to the minutes an offset can hold.
someMinutes : Int -> Int
someMinutes n = floorMod n 2879 - 1439

test "fromMinutes accepts up to 23 hours and 59 minutes on each side" = expectAll
  [
    expectEqual (Some 1439) (map toMinutes (fromMinutes 1439)),
    expectEqual (Some (-1439)) (map toMinutes (fromMinutes (-1439))),
    expectEqual (Some 0) (map toMinutes (fromMinutes 0)),
    expectEqual None (fromMinutes 1440),
    expectEqual None (fromMinutes (-1440)),
    expectEqual None (fromMinutes 4000000000000000000),
  ]

test "utc is the offset of 0 minutes" =
  expectEqual (0, Some utc) (toMinutes utc, fromMinutes 0)

prop "toMinutes inverts fromMinutes" (n : Int) =
  map toMinutes (fromMinutes (someMinutes n)) == Some (someMinutes n)

prop "fromMinutes answers exactly within 23:59" (n : Int) =
  let m = n % 3000
  map toMinutes (fromMinutes m)
    == (if m >= -1439 && m <= 1439 then Some m else None)

test "display writes Z for utc and a sign with hh:mm otherwise" = expectAll [
  expectEqual "Z" (display utc),
  expectEqual (Some "+02:00") (map display (fromMinutes 120)),
  expectEqual (Some "-05:30") (map display (fromMinutes (-330))),
  expectEqual (Some "+00:01") (map display (fromMinutes 1)),
  expectEqual (Some "-00:01") (map display (fromMinutes (-1))),
  expectEqual (Some "+23:59") (map display (fromMinutes 1439)),
  expectEqual (Some "-23:59") (map display (fromMinutes (-1439))),
  expectEqual (Some "+10:00") (map display (fromMinutes 600)),
]

prop "Ord Offset runs from west to east" (a : Int) (b : Int) =
  map2 compare (fromMinutes (someMinutes a)) (fromMinutes (someMinutes b))
    == Some (compare (someMinutes a) (someMinutes b))
# DESUGAR
(DUse false (UseGroup ("time" "offset") ((mem "fromMinutes" false) (mem "toMinutes" false) (mem "utc" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "someMinutes" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "someMinutes" ((PVar "n")) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 2879))) (ELit (LInt 1439))))
(DTest false "fromMinutes accepts up to 23 hours and 59 minutes on each side" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1439)))) (EApp (EApp (EVar "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (ELit (LInt 1439))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 1439))))) (EApp (EApp (EVar "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 1439)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromMinutes") (ELit (LInt 1440)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 1440))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromMinutes") (ELit (LInt 4000000000000000000)))))))
(DTest false "utc is the offset of 0 minutes" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EApp (EVar "Some") (EVar "utc")))) (ETuple (EApp (EVar "toMinutes") (EVar "utc")) (EApp (EVar "fromMinutes") (ELit (LInt 0))))))
(DProp false "toMinutes inverts fromMinutes" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EVar "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (EApp (EVar "someMinutes") (EVar "n")))) (EApp (EVar "Some") (EApp (EVar "someMinutes") (EVar "n")))))
(DProp false "fromMinutes answers exactly within 23:59" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EBinOp "%" (EVar "n") (ELit (LInt 3000)))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (EVar "m"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "m") (EUnOp "-" (ELit (LInt 1439)))) (EBinOp "<=" (EVar "m") (ELit (LInt 1439)))) (EApp (EVar "Some") (EVar "m")) (EVar "None"))))))
(DTest false "display writes Z for utc and a sign with hh:mm otherwise" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Z"))) (EApp (EVar "display") (EVar "utc"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+02:00")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "fromMinutes") (ELit (LInt 120))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-05:30")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 330)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+00:01")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "fromMinutes") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-00:01")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+23:59")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "fromMinutes") (ELit (LInt 1439))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-23:59")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 1439)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+10:00")))) (EApp (EApp (EVar "map") (EVar "display")) (EApp (EVar "fromMinutes") (ELit (LInt 600))))))))
(DProp false "Ord Offset runs from west to east" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EApp (EVar "map2") (EVar "compare")) (EApp (EVar "fromMinutes") (EApp (EVar "someMinutes") (EVar "a")))) (EApp (EVar "fromMinutes") (EApp (EVar "someMinutes") (EVar "b")))) (EApp (EVar "Some") (EApp (EApp (EVar "compare") (EApp (EVar "someMinutes") (EVar "a"))) (EApp (EVar "someMinutes") (EVar "b"))))))
# MARK
(DUse false (UseGroup ("time" "offset") ((mem "fromMinutes" false) (mem "toMinutes" false) (mem "utc" false))))
(DUse false (UseGroup ("int") ((mem "floorMod" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "someMinutes" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "someMinutes" ((PVar "n")) (EBinOp "-" (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 2879))) (ELit (LInt 1439))))
(DTest false "fromMinutes accepts up to 23 hours and 59 minutes on each side" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1439)))) (EApp (EApp (EMethodRef "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (ELit (LInt 1439))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EUnOp "-" (ELit (LInt 1439))))) (EApp (EApp (EMethodRef "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 1439)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromMinutes") (ELit (LInt 1440)))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 1440))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "fromMinutes") (ELit (LInt 4000000000000000000)))))))
(DTest false "utc is the offset of 0 minutes" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EApp (EVar "Some") (EVar "utc")))) (ETuple (EApp (EVar "toMinutes") (EVar "utc")) (EApp (EVar "fromMinutes") (ELit (LInt 0))))))
(DProp false "toMinutes inverts fromMinutes" ((pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (EApp (EVar "someMinutes") (EVar "n")))) (EApp (EVar "Some") (EApp (EVar "someMinutes") (EVar "n")))))
(DProp false "fromMinutes answers exactly within 23:59" ((pp "n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "m") (EBinOp "%" (EVar "n") (ELit (LInt 3000)))) (DoExpr (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "toMinutes")) (EApp (EVar "fromMinutes") (EVar "m"))) (EIf (EBinOp "&&" (EBinOp ">=" (EVar "m") (EUnOp "-" (ELit (LInt 1439)))) (EBinOp "<=" (EVar "m") (ELit (LInt 1439)))) (EApp (EVar "Some") (EVar "m")) (EVar "None"))))))
(DTest false "display writes Z for utc and a sign with hh:mm otherwise" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "Z"))) (EApp (EMethodRef "display") (EVar "utc"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+02:00")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "fromMinutes") (ELit (LInt 120))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-05:30")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 330)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+00:01")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "fromMinutes") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-00:01")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+23:59")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "fromMinutes") (ELit (LInt 1439))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "-23:59")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "fromMinutes") (EUnOp "-" (ELit (LInt 1439)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "+10:00")))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EApp (EVar "fromMinutes") (ELit (LInt 600))))))))
(DProp false "Ord Offset runs from west to east" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBinOp "==" (EApp (EApp (EApp (EDictApp "map2") (EMethodRef "compare")) (EApp (EVar "fromMinutes") (EApp (EVar "someMinutes") (EVar "a")))) (EApp (EVar "fromMinutes") (EApp (EVar "someMinutes") (EVar "b")))) (EApp (EVar "Some") (EApp (EApp (EMethodRef "compare") (EApp (EVar "someMinutes") (EVar "a"))) (EApp (EVar "someMinutes") (EVar "b"))))))
