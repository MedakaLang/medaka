# META
source_lines=364
stages=DESUGAR,MARK
# SOURCE
-- Tests for the array primitives under `stdlib/array.mdk`: the literal and
-- range forms, `arrayMake`, `arrayFromList`, `arrayCopy`, and the
-- internal-only `arrayGetUnsafe` and `arraySetUnsafe`; and for `binarySearch`,
-- `binarySearchOn`, `binarySearchBy`, `elemIndex`, `chunks`, `partition`, `splitAt`,
-- `takeWhile`, `dropWhile`, `indexed`, `reverseInPlace`, `mapInPlace` and
-- `adjustInPlace`.
--
-- The internal-only primitives are tested here, under the stdlib, because only
-- a trusted module may name them: `medaka test` refuses them elsewhere, as
-- `medaka check` does. Array has no `Eq` instance, so results are compared as
-- lists.

import array as A
import list as L
import test.{expectEqual, expectNone}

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

-- # binarySearch and binarySearchOn

test "binarySearch finds an element and misses an absent one" =
  let arr = A.fromList [1, 3, 5, 7]
  expectEqual
    [Some 0, Some 1, Some 3, None, None, None]
    (map (x => A.binarySearch x arr) [1, 3, 7, 4, 0, 9])

test "binarySearch of an empty and a one-element array" =
  expectEqual
    (None, Some 0, None)
    (
      A.binarySearch 1 (A.fromList []),
      A.binarySearch 1 (A.fromList [1]),
      A.binarySearch 2 (A.fromList [1]),
    )

test "binarySearch returns the first of several equal elements" =
  expectEqual
    (Some 1, Some 0, Some 2)
    (
      A.binarySearch 2 (A.fromList [1, 2, 2, 2, 3]),
      A.binarySearch 4 (A.fromList [4, 4, 4]),
      A.binarySearch 5 (A.fromList [1, 3, 5, 5]),
    )

prop "binarySearch finds the first index of x in a sorted array, or None" (xs : List Int) (x : Int) =
  let arr = A.sort (A.fromList xs)
  eq (A.binarySearch x arr) (A.elemIndex x arr)

prop "binarySearchOn a key agrees with binarySearch on the keys" (xs : List Int) (k : Int) =
  let arr = A.sort (A.fromList xs)
  eq
    (A.binarySearchOn (/ 2) (k / 2) arr)
    (A.findIndex (x => x / 2 == k / 2) arr)

test "binarySearchOn finds by a key and misses an absent key" =
  let words = A.fromList ["a", "bb", "ccc", "dd"]
  expectEqual
    (Some 0, Some 1, Some 2, None, None)
    (
      A.binarySearchOn stringLength 1 words,
      A.binarySearchOn stringLength 2 (A.fromList ["a", "bb", "ccc"]),
      A.binarySearchOn stringLength 3 (A.fromList ["a", "bb", "ccc"]),
      A.binarySearchOn stringLength 4 (A.fromList ["a", "bb", "ccc"]),
      A.binarySearchOn stringLength 0 (A.fromList ["a", "bb", "ccc"]),
    )

test "binarySearchOn of an empty array is None" =
  expectNone (A.binarySearchOn (x => x) 1 (A.fromList ([] : List Int)))

test "binarySearchOn calls the key a handful of times, not once per element" =
  let calls : Ref Int = Ref 0
  let key x =
    calls := !calls + 1
    x
  let found = A.binarySearchOn key 500 (A.range 0 1000)
  expectEqual (Some 500, True) (found, !calls <= 12)

-- # binarySearchBy

descending : Int -> Int -> Ordering
descending a b = compare b a

test "binarySearchBy searches an array sorted by the comparison" =
  let arr = A.fromList [9, 7, 5, 3, 1]
  expectEqual
    [Some 0, Some 2, Some 4, None, None, None]
    (map (x => A.binarySearchBy descending x arr) [9, 5, 1, 4, 10, 0])

test "binarySearchBy returns the first of several equal elements" =
  expectEqual
    (Some 1, Some 0, None)
    (
      A.binarySearchBy descending 2 (A.fromList [3, 2, 2, 2, 1]),
      A.binarySearchBy descending 4 (A.fromList [4, 4, 4]),
      A.binarySearchBy descending 1 (A.fromList []),
    )

test "binarySearchBy compares what the comparison compares, not the whole element" =
  let byLength a b = compare (stringLength a) (stringLength b)
  expectEqual
    (Some 1, None)
    (
      A.binarySearchBy byLength "zz" (A.fromList ["a", "bb", "ccc"]),
      A.binarySearchBy byLength "zzzz" (A.fromList ["a", "bb", "ccc"]),
    )

prop "binarySearchBy compare agrees with binarySearch" (xs : List Int) (x : Int) =
  let arr = A.sort (A.fromList xs)
  eq (A.binarySearchBy compare x arr) (A.binarySearch x arr)

test "binarySearchBy calls the comparison a handful of times, not once per element" =
  let calls : Ref Int = Ref 0
  let counting a b =
    calls := !calls + 1
    compare a b
  let found = A.binarySearchBy counting 500 (A.range 0 1000)
  expectEqual (Some 500, True) (found, !calls <= 12)

-- # elemIndex

test "elemIndex gives the first index or None" =
  expectEqual
    (Some 1, None, None)
    (
      A.elemIndex 3 (A.fromList [1, 3, 2, 3]),
      A.elemIndex 9 (A.fromList [1, 3, 2, 3]),
      A.elemIndex 1 (A.fromList []),
    )

prop "elemIndex agrees with list.elemIndex" (x : Int) (xs : List Int) =
  eq (A.elemIndex x (A.fromList xs)) (L.elemIndex x xs)

-- # chunks

test "chunks splits into arrays of n with a shorter last one" =
  expectEqual
    ([[1, 2], [3, 4], [5]], [[1, 2, 3, 4]], [[1], [2], [3]], [[1, 2]])
    (
      toList (map toList (A.chunks 2 (A.fromList [1, 2, 3, 4, 5]))),
      toList (map toList (A.chunks 4 (A.fromList [1, 2, 3, 4]))),
      toList (map toList (A.chunks 1 (A.fromList [1, 2, 3]))),
      toList (map toList (A.chunks 9 (A.fromList [1, 2]))),
    )

test "chunks with n of zero or below, or of an empty array, is empty" =
  expectEqual
    (0, 0, 0)
    (
      length (A.chunks 0 (A.fromList [1, 2])),
      length (A.chunks (0 - 2) (A.fromList [1, 2])),
      length (A.chunks 3 (A.fromList ([] : List Int))),
    )

test "chunks with the largest Int does not overflow" =
  expectEqual
    [[1, 2]]
    (toList (map toList (A.chunks maxBound (A.fromList [1, 2]))))

prop "chunks agrees with list.chunks" (n : Int) (xs : List Int) =
  let k = n % 7
  eq (toList (map toList (A.chunks k (A.fromList xs)))) (L.chunks k xs)

-- # partition

-- Both parts of a pair of arrays, as lists.
bothLists : (Array a, Array a) -> (List a, List a)
bothLists (a, b) = (toList a, toList b)

test "partition keeps both parts in order" =
  expectEqual
    ([3, 4], [1, 2])
    (bothLists (A.partition (> 2) (A.fromList [1, 3, 2, 4])))

test "partition of an empty array and of all-or-none matches" =
  expectEqual
    (([], []), ([1, 2], []), ([], [1, 2]))
    (
      bothLists (A.partition (> 0) (A.fromList ([] : List Int))),
      bothLists (A.partition (> 0) (A.fromList [1, 2])),
      bothLists (A.partition (> 5) (A.fromList [1, 2])),
    )

test "partition calls the predicate once per element, in order" =
  let seen : Ref (List Int) = Ref []
  let p x =
    seen := x :: !seen
    isEven x
  let (a, b) = A.partition p (A.fromList [1, 2, 3, 4])
  expectEqual
    ([2, 4], [1, 3], [1, 2, 3, 4])
    (toList a, toList b, L.reverse !seen)

prop "partition agrees with list.partition" (xs : List Int) =
  eq
    (bothLists (A.partition (x => x % 3 == 0) (A.fromList xs)))
    (L.partition (x => x % 3 == 0) xs)

-- # splitAt

test "splitAt splits at an index and clamps outside the array" =
  expectEqual
    (([1, 2], [3, 4]), ([1, 2], []), ([], [1, 2]), ([], []))
    (
      bothLists (A.splitAt 2 (A.fromList [1, 2, 3, 4])),
      bothLists (A.splitAt 9 (A.fromList [1, 2])),
      bothLists (A.splitAt (0 - 1) (A.fromList [1, 2])),
      bothLists (A.splitAt 1 (A.fromList ([] : List Int))),
    )

prop "splitAt agrees with list.splitAt" (n : Int) (xs : List Int) =
  eq (bothLists (A.splitAt n (A.fromList xs))) (L.splitAt n xs)

-- # takeWhile and dropWhile

test "takeWhile and dropWhile split at the first failing element" =
  expectEqual
    ([1, 2], [3, 1])
    (
      toList (A.takeWhile (< 3) (A.fromList [1, 2, 3, 1])),
      toList (A.dropWhile (< 3) (A.fromList [1, 2, 3, 1])),
    )

test "takeWhile and dropWhile when all, none or no elements match" =
  let arr = A.fromList [1, 2]
  let none = A.fromList ([] : List Int)
  expectEqual
    [[1, 2], [], [], [1, 2], [], []]
    [
      toList (A.takeWhile (< 9) arr),
      toList (A.dropWhile (< 9) arr),
      toList (A.takeWhile (< 0) arr),
      toList (A.dropWhile (< 0) arr),
      toList (A.takeWhile (< 0) none),
      toList (A.dropWhile (< 0) none),
    ]

test "takeWhile stops calling the predicate at the first failure" =
  let calls : Ref Int = Ref 0
  let p x =
    calls := !calls + 1
    x < 3
  let taken = A.takeWhile p (A.fromList [1, 2, 3, 4, 5])
  expectEqual ([1, 2], 3) (toList taken, !calls)

prop "takeWhile and dropWhile agree with the list versions" (xs : List Int) =
  let arr = A.fromList xs
  eq (toList (A.takeWhile (< 5) arr)) (L.takeWhile (< 5) xs)
    && eq (toList (A.dropWhile (< 5) arr)) (L.dropWhile (< 5) xs)

-- # indexed

test "indexed pairs each element with its index" =
  expectEqual
    ([(0, "a"), (1, "b"), (2, "c")], [] : List (Int, String))
    (
      toList (A.indexed (A.fromList ["a", "b", "c"])),
      toList (A.indexed (A.fromList [])),
    )

prop "indexed agrees with list.indexed" (xs : List Int) =
  eq (toList (A.indexed (A.fromList xs))) (L.indexed xs)

-- # reverseInPlace, mapInPlace and adjustInPlace

test "reverseInPlace reverses even, odd, empty and one-element arrays" =
  let reversed xs =
    let arr = A.fromList xs
    A.reverseInPlace arr
    toList arr
  expectEqual
    ([4, 3, 2, 1], [3, 2, 1], [], [7])
    (
      reversed [1, 2, 3, 4],
      reversed [1, 2, 3],
      reversed ([] : List Int),
      reversed [7],
    )

prop "reverseInPlace agrees with reverse and twice is the identity" (xs : List Int) =
  let arr = A.fromList xs
  let copy = A.copy arr
  A.reverseInPlace arr
  let once = toList arr
  A.reverseInPlace arr
  eq once (toList (A.reverse copy)) && eq (toList arr) xs

test "mapInPlace changes every element and leaves an empty array alone" =
  let arr = A.fromList [1, 2, 3]
  A.mapInPlace (* 10) arr
  let none = A.fromList ([] : List Int)
  A.mapInPlace (+ 1) none
  expectEqual ([10, 20, 30], []) (toList arr, toList none)

test "mapInPlace calls the function once per element, in order" =
  let seen : Ref (List Int) = Ref []
  let f x =
    seen := x :: !seen
    x + 1
  let arr = A.fromList [5, 6, 7]
  A.mapInPlace f arr
  expectEqual ([6, 7, 8], [5, 6, 7]) (toList arr, L.reverse !seen)

prop "mapInPlace agrees with map" (xs : List Int) =
  let arr = A.fromList xs
  A.mapInPlace (+ 3) arr
  eq (toList arr) (map (+ 3) xs)

test "adjustInPlace changes only the element at the index" =
  let arr = A.fromList [1, 2, 3]
  A.adjustInPlace (* 10) 0 arr
  A.adjustInPlace (* 10) 2 arr
  expectEqual [10, 2, 30] (toList arr)

test "adjustInPlace calls the function once" =
  let calls : Ref Int = Ref 0
  let f x =
    calls := !calls + 1
    x + 1
  let arr = A.fromList [1, 2, 3]
  A.adjustInPlace f 1 arr
  expectEqual ([1, 3, 3], 1) (toList arr, !calls)

prop "adjustInPlace agrees with list.adjustAt for an index in range" (i : Int) (xs : List Int) =
  match xs
    [] => True
    _ =>
      let k = abs i % length xs
      let arr = A.fromList xs
      A.adjustInPlace (+ 7) k arr
      eq (toList arr) (L.adjustAt (+ 7) k xs)
# DESUGAR
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectNone" false))))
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
(DTest false "binarySearch finds an element and misses an absent one" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None") (EVar "None") (EVar "None"))) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EVar "A.binarySearch") (EVar "x")) (EVar "arr")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 7)) (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 9))))))))
(DTest false "binarySearch of an empty and a one-element array" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None"))) (ETuple (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit))) (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1))))))))
(DTest false "binarySearch returns the first of several equal elements" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))))) (ETuple (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 4))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 4)) (ELit (LInt 4))))) (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 5))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 5))))))))
(DProp false "binarySearch finds the first index of x in a sorted array, or None" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.sort") (EApp (EVar "A.fromList") (EVar "xs")))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "A.binarySearch") (EVar "x")) (EVar "arr"))) (EApp (EApp (EVar "A.elemIndex") (EVar "x")) (EVar "arr"))))))
(DProp false "binarySearchOn a key agrees with binarySearch on the keys" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.sort") (EApp (EVar "A.fromList") (EVar "xs")))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EApp (EVar "A.binarySearchOn") (ELam ((PVar "$sec$s")) (EBinOp "/" (EVar "$sec$s") (ELit (LInt 2))))) (EBinOp "/" (EVar "k") (ELit (LInt 2)))) (EVar "arr"))) (EApp (EApp (EVar "A.findIndex") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "/" (EVar "x") (ELit (LInt 2))) (EBinOp "/" (EVar "k") (ELit (LInt 2)))))) (EVar "arr"))))))
(DTest false "binarySearchOn finds by a key and misses an absent key" (EBlock (DoLet false false (PVar "words") (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc")) (ELit (LString "dd"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 1))) (EVar "words")) (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))) (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 3))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))) (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 4))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))) (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 0))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))))))))
(DTest false "binarySearchOn of an empty array is None" (EApp (EVar "expectNone") (EApp (EApp (EApp (EVar "A.binarySearchOn") (ELam ((PVar "x")) (EVar "x"))) (ELit (LInt 1))) (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "binarySearchOn calls the key a handful of times, not once per element" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "key")) (ELit (LInt 500))) (EApp (EApp (EVar "A.range") (ELit (LInt 0))) (ELit (LInt 1000))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 500))) (EVar "True"))) (ETuple (EVar "found") (EBinOp "<=" (EUnOp "!" (EVar "calls")) (ELit (LInt 12))))))))
(DTypeSig false "descending" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Ordering"))))
(DFunDef false "descending" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")))
(DTest false "binarySearchBy searches an array sorted by the comparison" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 9)) (ELit (LInt 7)) (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 4))) (EVar "None") (EVar "None") (EVar "None"))) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "descending")) (EVar "x")) (EVar "arr")))) (EListLit (ELit (LInt 9)) (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 10)) (ELit (LInt 0))))))))
(DTest false "binarySearchBy returns the first of several equal elements" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None"))) (ETuple (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "descending")) (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "descending")) (ELit (LInt 4))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 4)) (ELit (LInt 4))))) (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "descending")) (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit))))))
(DTest false "binarySearchBy compares what the comparison compares, not the whole element" (EBlock (DoLet false true (PVar "byLength") (ELam ((PVar "a")) (ELam ((PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "stringLength") (EVar "a"))) (EApp (EVar "stringLength") (EVar "b")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None"))) (ETuple (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "byLength")) (ELit (LString "zz"))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))) (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "byLength")) (ELit (LString "zzzz"))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))))))))
(DProp false "binarySearchBy compare agrees with binarySearch" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.sort") (EApp (EVar "A.fromList") (EVar "xs")))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "compare")) (EVar "x")) (EVar "arr"))) (EApp (EApp (EVar "A.binarySearch") (EVar "x")) (EVar "arr"))))))
(DTest false "binarySearchBy calls the comparison a handful of times, not once per element" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "counting") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b"))))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "counting")) (ELit (LInt 500))) (EApp (EApp (EVar "A.range") (ELit (LInt 0))) (ELit (LInt 1000))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 500))) (EVar "True"))) (ETuple (EVar "found") (EBinOp "<=" (EUnOp "!" (EVar "calls")) (ELit (LInt 12))))))))
(DTest false "elemIndex gives the first index or None" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EVar "A.elemIndex") (ELit (LInt 3))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "A.elemIndex") (ELit (LInt 9))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "A.elemIndex") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit))))))
(DProp false "elemIndex agrees with list.elemIndex" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "A.elemIndex") (EVar "x")) (EApp (EVar "A.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.elemIndex") (EVar "x")) (EVar "xs"))))
(DTest false "chunks splits into arrays of n with a shorter last one" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 5)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EApp (EVar "A.chunks") (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))))) (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EApp (EVar "A.chunks") (ELit (LInt 4))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))) (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EApp (EVar "A.chunks") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))) (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EApp (EVar "A.chunks") (ELit (LInt 9))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))))))
(DTest false "chunks with n of zero or below, or of an empty array, is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (EApp (EVar "length") (EApp (EApp (EVar "A.chunks") (ELit (LInt 0))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "length") (EApp (EApp (EVar "A.chunks") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2)))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "length") (EApp (EApp (EVar "A.chunks") (ELit (LInt 3))) (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DTest false "chunks with the largest Int does not overflow" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EApp (EVar "A.chunks") (EVar "maxBound")) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))))
(DProp false "chunks agrees with list.chunks" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EVar "n") (ELit (LInt 7)))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "map") (EVar "toList")) (EApp (EApp (EVar "A.chunks") (EVar "k")) (EApp (EVar "A.fromList") (EVar "xs")))))) (EApp (EApp (EVar "L.chunks") (EVar "k")) (EVar "xs"))))))
(DTypeSig false "bothLists" (TyFun (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "bothLists" ((PTuple (PVar "a") (PVar "b"))) (ETuple (EApp (EVar "toList") (EVar "a")) (EApp (EVar "toList") (EVar "b"))))
(DTest false "partition keeps both parts in order" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 2))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 4))))))))
(DTest false "partition of an empty array and of all-or-none matches" (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit) (EListLit)) (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit)) (ETuple (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 5))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))))
(DTest false "partition calls the predicate once per element, in order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "isEven") (EVar "x")))))) (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "A.partition") (EVar "p")) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EApp (EVar "toList") (EVar "a")) (EApp (EVar "toList") (EVar "b")) (EApp (EVar "L.reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "partition agrees with list.partition" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "A.fromList") (EVar "xs"))))) (EApp (EApp (EVar "L.partition") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "xs"))))
(DTest false "splitAt splits at an index and clamps outside the array" (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 4)))) (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit)) (ETuple (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (EListLit) (EListLit)))) (ETuple (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (ELit (LInt 9))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DProp false "splitAt agrees with list.splitAt" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (EVar "n")) (EApp (EVar "A.fromList") (EVar "xs"))))) (EApp (EApp (EVar "L.splitAt") (EVar "n")) (EVar "xs"))))
(DTest false "takeWhile and dropWhile split at the first failing element" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 1))))) (ETuple (EApp (EVar "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1)))))) (EApp (EVar "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1)))))))))
(DTest false "takeWhile and dropWhile when all, none or no elements match" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "none") (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit))) (EListLit (EApp (EVar "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 9))))) (EVar "arr"))) (EApp (EVar "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 9))))) (EVar "arr"))) (EApp (EVar "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "arr"))) (EApp (EVar "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "arr"))) (EApp (EVar "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "none"))) (EApp (EVar "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "none"))))))))
(DTest false "takeWhile stops calling the predicate at the first failure" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "p") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "<" (EVar "x") (ELit (LInt 3))))))) (DoLet false false (PVar "taken") (EApp (EApp (EVar "A.takeWhile") (EVar "p")) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (ELit (LInt 3)))) (ETuple (EApp (EVar "toList") (EVar "taken")) (EUnOp "!" (EVar "calls")))))))
(DProp false "takeWhile and dropWhile agree with the list versions" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "arr")))) (EApp (EApp (EVar "L.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs"))) (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "arr")))) (EApp (EApp (EVar "L.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs")))))))
(DTest false "indexed pairs each element with its index" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "a"))) (ETuple (ELit (LInt 1)) (ELit (LString "b"))) (ETuple (ELit (LInt 2)) (ELit (LString "c")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))) (ETuple (EApp (EVar "toList") (EApp (EVar "A.indexed") (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))))) (EApp (EVar "toList") (EApp (EVar "A.indexed") (EApp (EVar "A.fromList") (EListLit)))))))
(DProp false "indexed agrees with list.indexed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EVar "A.indexed") (EApp (EVar "A.fromList") (EVar "xs"))))) (EApp (EVar "L.indexed") (EVar "xs"))))
(DTest false "reverseInPlace reverses even, odd, empty and one-element arrays" (EBlock (DoLet false true (PVar "reversed") (ELam ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoExpr (EApp (EVar "A.reverseInPlace") (EVar "arr"))) (DoExpr (EApp (EVar "toList") (EVar "arr")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))) (EListLit) (EListLit (ELit (LInt 7))))) (ETuple (EApp (EVar "reversed") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "reversed") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "reversed") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "reversed") (EListLit (ELit (LInt 7)))))))))
(DProp false "reverseInPlace agrees with reverse and twice is the identity" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoLet false false (PVar "copy") (EApp (EVar "A.copy") (EVar "arr"))) (DoExpr (EApp (EVar "A.reverseInPlace") (EVar "arr"))) (DoLet false false (PVar "once") (EApp (EVar "toList") (EVar "arr"))) (DoExpr (EApp (EVar "A.reverseInPlace") (EVar "arr"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EVar "once")) (EApp (EVar "toList") (EApp (EVar "A.reverse") (EVar "copy")))) (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "arr"))) (EVar "xs"))))))
(DTest false "mapInPlace changes every element and leaves an empty array alone" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "A.mapInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (EVar "arr"))) (DoLet false false (PVar "none") (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "A.mapInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "none"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30))) (EListLit))) (ETuple (EApp (EVar "toList") (EVar "arr")) (EApp (EVar "toList") (EVar "none")))))))
(DTest false "mapInPlace calls the function once per element, in order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "f") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "x") (ELit (LInt 1))))))) (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7))))) (DoExpr (EApp (EApp (EVar "A.mapInPlace") (EVar "f")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8))) (EListLit (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7))))) (ETuple (EApp (EVar "toList") (EVar "arr")) (EApp (EVar "L.reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "mapInPlace agrees with map" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "A.mapInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "arr"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "xs"))))))
(DTest false "adjustInPlace changes only the element at the index" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "A.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 0))) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "A.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 2))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 10)) (ELit (LInt 2)) (ELit (LInt 30)))) (EApp (EVar "toList") (EVar "arr"))))))
(DTest false "adjustInPlace calls the function once" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "f") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "+" (EVar "x") (ELit (LInt 1))))))) (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "A.adjustInPlace") (EVar "f")) (ELit (LInt 1))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 3))) (ELit (LInt 1)))) (ETuple (EApp (EVar "toList") (EVar "arr")) (EUnOp "!" (EVar "calls")))))))
(DProp false "adjustInPlace agrees with list.adjustAt for an index in range" ((pp "i" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EVar "xs") (arm (PList) () (EVar "True")) (arm PWild () (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EApp (EVar "abs") (EVar "i")) (EApp (EVar "length") (EVar "xs")))) (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "A.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 7))))) (EVar "k")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "arr"))) (EApp (EApp (EApp (EVar "L.adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 7))))) (EVar "k")) (EVar "xs"))))))))
# MARK
(DUse false (UseAlias ("array") "A"))
(DUse false (UseAlias ("list") "L"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectNone" false))))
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
(DTest false "binarySearch finds an element and misses an absent one" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 7))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 3))) (EVar "None") (EVar "None") (EVar "None"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EVar "A.binarySearch") (EVar "x")) (EVar "arr")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 7)) (ELit (LInt 4)) (ELit (LInt 0)) (ELit (LInt 9))))))))
(DTest false "binarySearch of an empty and a one-element array" (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None"))) (ETuple (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit))) (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1))))))))
(DTest false "binarySearch returns the first of several equal elements" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))))) (ETuple (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 4))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 4)) (ELit (LInt 4))))) (EApp (EApp (EVar "A.binarySearch") (ELit (LInt 5))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5)) (ELit (LInt 5))))))))
(DProp false "binarySearch finds the first index of x in a sorted array, or None" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.sort") (EApp (EVar "A.fromList") (EVar "xs")))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "A.binarySearch") (EVar "x")) (EVar "arr"))) (EApp (EApp (EVar "A.elemIndex") (EVar "x")) (EVar "arr"))))))
(DProp false "binarySearchOn a key agrees with binarySearch on the keys" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.sort") (EApp (EVar "A.fromList") (EVar "xs")))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EApp (EVar "A.binarySearchOn") (ELam ((PVar "$sec$s")) (EBinOp "/" (EVar "$sec$s") (ELit (LInt 2))))) (EBinOp "/" (EVar "k") (ELit (LInt 2)))) (EVar "arr"))) (EApp (EApp (EVar "A.findIndex") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "/" (EVar "x") (ELit (LInt 2))) (EBinOp "/" (EVar "k") (ELit (LInt 2)))))) (EVar "arr"))))))
(DTest false "binarySearchOn finds by a key and misses an absent key" (EBlock (DoLet false false (PVar "words") (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc")) (ELit (LString "dd"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 2))) (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 1))) (EVar "words")) (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))) (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 3))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))) (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 4))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))) (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "stringLength")) (ELit (LInt 0))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))))))))
(DTest false "binarySearchOn of an empty array is None" (EApp (EVar "expectNone") (EApp (EApp (EApp (EVar "A.binarySearchOn") (ELam ((PVar "x")) (EVar "x"))) (ELit (LInt 1))) (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))
(DTest false "binarySearchOn calls the key a handful of times, not once per element" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "key") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EVar "x"))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "A.binarySearchOn") (EVar "key")) (ELit (LInt 500))) (EApp (EApp (EVar "A.range") (ELit (LInt 0))) (ELit (LInt 1000))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 500))) (EVar "True"))) (ETuple (EVar "found") (EBinOp "<=" (EUnOp "!" (EVar "calls")) (ELit (LInt 12))))))))
(DTypeSig false "descending" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Ordering"))))
(DFunDef false "descending" ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")))
(DTest false "binarySearchBy searches an array sorted by the comparison" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 9)) (ELit (LInt 7)) (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Some") (ELit (LInt 0))) (EApp (EVar "Some") (ELit (LInt 2))) (EApp (EVar "Some") (ELit (LInt 4))) (EVar "None") (EVar "None") (EVar "None"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "descending")) (EVar "x")) (EVar "arr")))) (EListLit (ELit (LInt 9)) (ELit (LInt 5)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 10)) (ELit (LInt 0))))))))
(DTest false "binarySearchBy returns the first of several equal elements" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EApp (EVar "Some") (ELit (LInt 0))) (EVar "None"))) (ETuple (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "descending")) (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "descending")) (ELit (LInt 4))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 4)) (ELit (LInt 4))))) (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "descending")) (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit))))))
(DTest false "binarySearchBy compares what the comparison compares, not the whole element" (EBlock (DoLet false true (PVar "byLength") (ELam ((PVar "a")) (ELam ((PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "stringLength") (EVar "a"))) (EApp (EVar "stringLength") (EVar "b")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None"))) (ETuple (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "byLength")) (ELit (LString "zz"))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))) (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "byLength")) (ELit (LString "zzzz"))) (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "bb")) (ELit (LString "ccc"))))))))))
(DProp false "binarySearchBy compare agrees with binarySearch" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.sort") (EApp (EVar "A.fromList") (EVar "xs")))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EApp (EVar "A.binarySearchBy") (EMethodRef "compare")) (EVar "x")) (EVar "arr"))) (EApp (EApp (EVar "A.binarySearch") (EVar "x")) (EVar "arr"))))))
(DTest false "binarySearchBy calls the comparison a handful of times, not once per element" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "counting") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b"))))))) (DoLet false false (PVar "found") (EApp (EApp (EApp (EVar "A.binarySearchBy") (EVar "counting")) (ELit (LInt 500))) (EApp (EApp (EVar "A.range") (ELit (LInt 0))) (ELit (LInt 1000))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 500))) (EVar "True"))) (ETuple (EVar "found") (EBinOp "<=" (EUnOp "!" (EVar "calls")) (ELit (LInt 12))))))))
(DTest false "elemIndex gives the first index or None" (EApp (EApp (EVar "expectEqual") (ETuple (EApp (EVar "Some") (ELit (LInt 1))) (EVar "None") (EVar "None"))) (ETuple (EApp (EApp (EVar "A.elemIndex") (ELit (LInt 3))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "A.elemIndex") (ELit (LInt 9))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "A.elemIndex") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit))))))
(DProp false "elemIndex agrees with list.elemIndex" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EVar "A.elemIndex") (EVar "x")) (EApp (EVar "A.fromList") (EVar "xs")))) (EApp (EApp (EVar "L.elemIndex") (EVar "x")) (EVar "xs"))))
(DTest false "chunks splits into arrays of n with a shorter last one" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 5)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3)))) (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EApp (EVar "A.chunks") (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))))) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EApp (EVar "A.chunks") (ELit (LInt 4))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))))) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EApp (EVar "A.chunks") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))))) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EApp (EVar "A.chunks") (ELit (LInt 9))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))))))
(DTest false "chunks with n of zero or below, or of an empty array, is empty" (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (EApp (EMethodRef "length") (EApp (EApp (EVar "A.chunks") (ELit (LInt 0))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EMethodRef "length") (EApp (EApp (EVar "A.chunks") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 2)))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EMethodRef "length") (EApp (EApp (EVar "A.chunks") (ELit (LInt 3))) (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DTest false "chunks with the largest Int does not overflow" (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EApp (EVar "A.chunks") (EMethodRef "maxBound")) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))))
(DProp false "chunks agrees with list.chunks" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EVar "n") (ELit (LInt 7)))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (EMethodRef "toList")) (EApp (EApp (EVar "A.chunks") (EVar "k")) (EApp (EVar "A.fromList") (EVar "xs")))))) (EApp (EApp (EVar "L.chunks") (EVar "k")) (EVar "xs"))))))
(DTypeSig false "bothLists" (TyFun (TyTuple (TyApp (TyCon "Array") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "bothLists" ((PTuple (PVar "a") (PVar "b"))) (ETuple (EApp (EMethodRef "toList") (EVar "a")) (EApp (EMethodRef "toList") (EVar "b"))))
(DTest false "partition keeps both parts in order" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 2))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 4))))))))
(DTest false "partition of an empty array and of all-or-none matches" (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit) (EListLit)) (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit)) (ETuple (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (ETuple (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 5))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))))))
(DTest false "partition calls the predicate once per element, in order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "p") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EApp (EVar "isEven") (EVar "x")))))) (DoLet false false (PTuple (PVar "a") (PVar "b")) (EApp (EApp (EVar "A.partition") (EVar "p")) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 2)) (ELit (LInt 4))) (EListLit (ELit (LInt 1)) (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (ETuple (EApp (EMethodRef "toList") (EVar "a")) (EApp (EMethodRef "toList") (EVar "b")) (EApp (EVar "L.reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "partition agrees with list.partition" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "bothLists") (EApp (EApp (EVar "A.partition") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EApp (EVar "A.fromList") (EVar "xs"))))) (EApp (EApp (EVar "L.partition") (ELam ((PVar "x")) (EBinOp "==" (EBinOp "%" (EVar "x") (ELit (LInt 3))) (ELit (LInt 0))))) (EVar "xs"))))
(DTest false "splitAt splits at an index and clamps outside the array" (EApp (EApp (EVar "expectEqual") (ETuple (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 4)))) (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit)) (ETuple (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (EListLit) (EListLit)))) (ETuple (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (ELit (LInt 2))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (ELit (LInt 9))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (EBinOp "-" (ELit (LInt 0)) (ELit (LInt 1)))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (ELit (LInt 1))) (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))))))))
(DProp false "splitAt agrees with list.splitAt" ((pp "n" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "bothLists") (EApp (EApp (EVar "A.splitAt") (EVar "n")) (EApp (EVar "A.fromList") (EVar "xs"))))) (EApp (EApp (EVar "L.splitAt") (EVar "n")) (EVar "xs"))))
(DTest false "takeWhile and dropWhile split at the first failing element" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 1))))) (ETuple (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1)))))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 3))))) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1)))))))))
(DTest false "takeWhile and dropWhile when all, none or no elements match" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (DoLet false false (PVar "none") (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit) (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit) (EListLit))) (EListLit (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 9))))) (EVar "arr"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 9))))) (EVar "arr"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "arr"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "arr"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "none"))) (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "none"))))))))
(DTest false "takeWhile stops calling the predicate at the first failure" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "p") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "<" (EVar "x") (ELit (LInt 3))))))) (DoLet false false (PVar "taken") (EApp (EApp (EVar "A.takeWhile") (EVar "p")) (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (ELit (LInt 3)))) (ETuple (EApp (EMethodRef "toList") (EVar "taken")) (EUnOp "!" (EVar "calls")))))))
(DProp false "takeWhile and dropWhile agree with the list versions" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "arr")))) (EApp (EApp (EVar "L.takeWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs"))) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EVar "A.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "arr")))) (EApp (EApp (EVar "L.dropWhile") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 5))))) (EVar "xs")))))))
(DTest false "indexed pairs each element with its index" (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ETuple (ELit (LInt 0)) (ELit (LString "a"))) (ETuple (ELit (LInt 1)) (ELit (LString "b"))) (ETuple (ELit (LInt 2)) (ELit (LString "c")))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "String")))))) (ETuple (EApp (EMethodRef "toList") (EApp (EVar "A.indexed") (EApp (EVar "A.fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")))))) (EApp (EMethodRef "toList") (EApp (EVar "A.indexed") (EApp (EVar "A.fromList") (EListLit)))))))
(DProp false "indexed agrees with list.indexed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EVar "A.indexed") (EApp (EVar "A.fromList") (EVar "xs"))))) (EApp (EVar "L.indexed") (EVar "xs"))))
(DTest false "reverseInPlace reverses even, odd, empty and one-element arrays" (EBlock (DoLet false true (PVar "reversed") (ELam ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoExpr (EApp (EVar "A.reverseInPlace") (EVar "arr"))) (DoExpr (EApp (EMethodRef "toList") (EVar "arr")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))) (EListLit) (EListLit (ELit (LInt 7))))) (ETuple (EApp (EVar "reversed") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "reversed") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "reversed") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "reversed") (EListLit (ELit (LInt 7)))))))))
(DProp false "reverseInPlace agrees with reverse and twice is the identity" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoLet false false (PVar "copy") (EApp (EVar "A.copy") (EVar "arr"))) (DoExpr (EApp (EVar "A.reverseInPlace") (EVar "arr"))) (DoLet false false (PVar "once") (EApp (EMethodRef "toList") (EVar "arr"))) (DoExpr (EApp (EVar "A.reverseInPlace") (EVar "arr"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EVar "once")) (EApp (EMethodRef "toList") (EApp (EVar "A.reverse") (EVar "copy")))) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "arr"))) (EVar "xs"))))))
(DTest false "mapInPlace changes every element and leaves an empty array alone" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "A.mapInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (EVar "arr"))) (DoLet false false (PVar "none") (EApp (EVar "A.fromList") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EApp (EVar "A.mapInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "none"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30))) (EListLit))) (ETuple (EApp (EMethodRef "toList") (EVar "arr")) (EApp (EMethodRef "toList") (EVar "none")))))))
(DTest false "mapInPlace calls the function once per element, in order" (EBlock (DoLet false false (PVar "seen") (EAnnot (EApp (EVar "Ref") (EListLit)) (TyApp (TyCon "Ref") (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false true (PVar "f") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "+" (EVar "x") (ELit (LInt 1))))))) (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7))))) (DoExpr (EApp (EApp (EVar "A.mapInPlace") (EVar "f")) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 6)) (ELit (LInt 7)) (ELit (LInt 8))) (EListLit (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 7))))) (ETuple (EApp (EMethodRef "toList") (EVar "arr")) (EApp (EVar "L.reverse") (EUnOp "!" (EVar "seen"))))))))
(DProp false "mapInPlace agrees with map" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "A.mapInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "arr"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "arr"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 3))))) (EVar "xs"))))))
(DTest false "adjustInPlace changes only the element at the index" (EBlock (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "A.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 0))) (EVar "arr"))) (DoExpr (EApp (EApp (EApp (EVar "A.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (ELit (LInt 2))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 10)) (ELit (LInt 2)) (ELit (LInt 30)))) (EApp (EMethodRef "toList") (EVar "arr"))))))
(DTest false "adjustInPlace calls the function once" (EBlock (DoLet false false (PVar "calls") (EAnnot (EApp (EVar "Ref") (ELit (LInt 0))) (TyApp (TyCon "Ref") (TyCon "Int")))) (DoLet false true (PVar "f") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EBinOp "+" (EVar "x") (ELit (LInt 1))))))) (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (DoExpr (EApp (EApp (EApp (EVar "A.adjustInPlace") (EVar "f")) (ELit (LInt 1))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 3))) (ELit (LInt 1)))) (ETuple (EApp (EMethodRef "toList") (EVar "arr")) (EUnOp "!" (EVar "calls")))))))
(DProp false "adjustInPlace agrees with list.adjustAt for an index in range" ((pp "i" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EVar "xs") (arm (PList) () (EVar "True")) (arm PWild () (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EApp (EMethodRef "abs") (EVar "i")) (EApp (EMethodRef "length") (EVar "xs")))) (DoLet false false (PVar "arr") (EApp (EVar "A.fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EVar "A.adjustInPlace") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 7))))) (EVar "k")) (EVar "arr"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "arr"))) (EApp (EApp (EApp (EVar "L.adjustAt") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 7))))) (EVar "k")) (EVar "xs"))))))))
