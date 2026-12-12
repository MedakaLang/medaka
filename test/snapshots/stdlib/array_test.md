# META
source_lines=46
stages=DESUGAR,MARK
# SOURCE
-- Tests for the array primitives under `stdlib/array.mdk`: the literal and
-- range forms, `arrayMake`, `arrayFromList`, `arrayCopy`, and the
-- internal-only `arrayGetUnsafe` and `arraySetUnsafe`.
--
-- The internal-only primitives are tested here, under the stdlib, because only
-- a trusted module may name them: `medaka test` refuses them elsewhere, as
-- `medaka check` does. Array has no `Eq` instance, so results are compared as
-- lists.

import test.{expectEqual}

test "array length" = expectEqual 3 (arrayLength [|10, 20, 30|])

test "array length empty" = expectEqual 0 (arrayLength ([||] : Array Int))

test "array range half-open" = expectEqual [0, 1, 2] (toList [|0..3|])

test "array range inclusive" = expectEqual [1, 2, 3] (toList [|1..=3|])

test "array make" = expectEqual [7, 7, 7, 7] (toList (arrayMake 4 7))

test "array get unsafe" =
  expectEqual 30 (arrayGetUnsafe 2 ([|10, 20, 30, 40|] : Array Int))

arraySetResult : Int
arraySetResult =
  let a = [|1, 2, 3|]
  arraySetUnsafe 1 99 a
  arrayGetUnsafe 1 a

test "array set unsafe" = expectEqual 99 arraySetResult

arrayCopyResult : Int
arrayCopyResult =
  let a = [|1, 2, 3|]
  let b = arrayCopy a
  arraySetUnsafe 0 999 b
  arrayGetUnsafe 0 a

test "array copy is independent" = expectEqual 1 arrayCopyResult

test "array from list" =
  expectEqual [10, 20, 30] (toList (arrayFromList [10, 20, 30]))

test "array from list empty" =
  expectEqual ([] : List Int) (toList (arrayFromList []))
# DESUGAR
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "array length" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "arrayLength") (EArrayLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30))))))
(DTest false "array length empty" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DTest false "array range half-open" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EVar "toList") (ERangeArray (ELit (LInt 0)) (ELit (LInt 3)) false))))
(DTest false "array range inclusive" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "toList") (ERangeArray (ELit (LInt 1)) (ELit (LInt 3)) true))))
(DTest false "array make" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)) (ELit (LInt 7)) (ELit (LInt 7)) (ELit (LInt 7)))) (EApp (EVar "toList") (EApp (EApp (EVar "arrayMake") (ELit (LInt 4))) (ELit (LInt 7))))))
(DTest false "array get unsafe" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 2))) (EAnnot (EArrayLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)) (ELit (LInt 40))) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DTypeSig false "arraySetResult" (TyCon "Int"))
(DFunDef false "arraySetResult" () (EBlock (DoLet false false (PVar "a") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (ELit (LInt 1))) (ELit (LInt 99))) (EVar "a"))) (DoExpr (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 1))) (EVar "a")))))
(DTest false "array set unsafe" (EApp (EApp (EVar "expectEqual") (ELit (LInt 99))) (EVar "arraySetResult")))
(DTypeSig false "arrayCopyResult" (TyCon "Int"))
(DFunDef false "arrayCopyResult" () (EBlock (DoLet false false (PVar "a") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (DoLet false false (PVar "b") (EApp (EVar "arrayCopy") (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (ELit (LInt 0))) (ELit (LInt 999))) (EVar "b"))) (DoExpr (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "a")))))
(DTest false "array copy is independent" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EVar "arrayCopyResult")))
(DTest false "array from list" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)))) (EApp (EVar "toList") (EApp (EVar "arrayFromList") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)))))))
(DTest false "array from list empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "toList") (EApp (EVar "arrayFromList") (EListLit)))))
# MARK
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "array length" (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "arrayLength") (EArrayLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30))))))
(DTest false "array length empty" (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "arrayLength") (EAnnot (EArrayLit) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DTest false "array range half-open" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 2)))) (EApp (EMethodRef "toList") (ERangeArray (ELit (LInt 0)) (ELit (LInt 3)) false))))
(DTest false "array range inclusive" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EMethodRef "toList") (ERangeArray (ELit (LInt 1)) (ELit (LInt 3)) true))))
(DTest false "array make" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)) (ELit (LInt 7)) (ELit (LInt 7)) (ELit (LInt 7)))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "arrayMake") (ELit (LInt 4))) (ELit (LInt 7))))))
(DTest false "array get unsafe" (EApp (EApp (EVar "expectEqual") (ELit (LInt 30))) (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 2))) (EAnnot (EArrayLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)) (ELit (LInt 40))) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DTypeSig false "arraySetResult" (TyCon "Int"))
(DFunDef false "arraySetResult" () (EBlock (DoLet false false (PVar "a") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (ELit (LInt 1))) (ELit (LInt 99))) (EVar "a"))) (DoExpr (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 1))) (EVar "a")))))
(DTest false "array set unsafe" (EApp (EApp (EVar "expectEqual") (ELit (LInt 99))) (EVar "arraySetResult")))
(DTypeSig false "arrayCopyResult" (TyCon "Int"))
(DFunDef false "arrayCopyResult" () (EBlock (DoLet false false (PVar "a") (EArrayLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (DoLet false false (PVar "b") (EApp (EVar "arrayCopy") (EVar "a"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (ELit (LInt 0))) (ELit (LInt 999))) (EVar "b"))) (DoExpr (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "a")))))
(DTest false "array copy is independent" (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EVar "arrayCopyResult")))
(DTest false "array from list" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)))) (EApp (EMethodRef "toList") (EApp (EVar "arrayFromList") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)))))))
(DTest false "array from list empty" (EApp (EApp (EVar "expectEqual") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EMethodRef "toList") (EApp (EVar "arrayFromList") (EListLit)))))
