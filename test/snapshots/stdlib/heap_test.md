# META
source_lines=402
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/heap.mdk`.
--
-- Every operation is checked against a sorted list, which is the reference
-- reading of a heap: the elements in ascending order. The rows at the end
-- run each operation on 100,000 elements, the size the module promises to
-- handle under `medaka run`. The evaluator's call depth is limited, so those
-- rows build their inputs in chunks and consume results with `fold` and
-- `size` rather than with core walks over the whole list.

import list.{Down(..), drop, head, replicate, sort, sortBy, unfold}
import test.{
  expectAll, expectEqual, expectFalse, expectNone, expectNotEqual, expectSome,
  expectTrue
}
import heap.{Heap, emptyBy, fromList, fromListBy, merge, peek, pop, push, size}

-- # The reference reading

-- The elements popped one at a time, in the order popped.
drain : Heap Int -> List Int
drain = unfold pop

-- The heap reached by pushing the elements one at a time.
pushedAll : List Int -> Heap Int
pushedAll xs = fold (acc x => push x acc) empty xs

-- # Fixed cases

test "the empty heap has no smallest element" = expectAll [
  expectNone (peek (empty : Heap Int)),
  expectNone (map fst (pop (empty : Heap Int))),
  expectEqual 0 (size (empty : Heap Int)),
  expectTrue (isEmpty (empty : Heap Int)),
  expectEqual [] (toList (empty : Heap Int)),
]

test "a heap of one element" =
  let h = fromList [7]
  expectAll [
    expectEqual (Some 7) (peek h),
    expectEqual (Some 7) (map fst (pop h)),
    expectEqual (Some 0) (map (size << snd) (pop h)),
    expectEqual 1 (size h),
  ]

test "pops come out smallest first" =
  expectEqual
    [1, 1, 2, 3, 4, 5, 5, 6, 9]
    (drain (fromList [3, 1, 4, 1, 5, 9, 2, 6, 5]))

test "a heap built by pushes holds the same elements as one built by fromList" = expectAll
  [
    expectEqual [1, 2, 3, 4, 5] (toList (pushedAll [5, 3, 1, 4, 2])),
    expectEqual (fromList [5, 3, 1, 4, 2]) (pushedAll [2, 4, 1, 3, 5]),
  ]

test "popping an old version again gives the same answer" =
  let h = fromList [4, 2, 6, 1, 3]
  let again = match pop h
    None => []
    Some (_, rest) => toList rest
  expectAll [
    expectEqual (Some 1) (map fst (pop h)),
    expectEqual [2, 3, 4, 6] again,
    expectEqual (Some 1) (map fst (pop h)),
    expectEqual [2, 3, 4, 6] again,
    expectEqual [1, 2, 3, 4, 6] (toList h),
    expectEqual 5 (size h),
  ]

test "pushing and merging leave their arguments alone" =
  let a = fromList [3, 1]
  let b = fromList [4, 2]
  let pushed = push 0 a
  let merged = merge a b
  expectAll [
    expectEqual [1, 3] (toList a),
    expectEqual [2, 4] (toList b),
    expectEqual [0, 1, 3] (toList pushed),
    expectEqual [1, 2, 3, 4] (toList merged),
  ]

test "fold and foldRight walk smallest to largest" =
  let h = fromList [3, 1, 2]
  expectAll [
    expectEqual [1, 2, 3] (fold (acc x => acc ++ [x]) [] h),
    expectEqual [1, 2, 3] (foldRight (::) [] h),
    expectEqual 123 (fold (acc x => acc * 10 + x) 0 h),
    expectEqual 321 (foldRight (x acc => acc * 10 + x) 0 h),
    expectEqual 3 (length h),
    expectEqual 6 (sum h),
    expectTrue (elem 2 h),
  ]

test "debug and display render fromList and the elements, smallest first" = expectAll
  [
    expectEqual "fromList [1, 2]" (debug (fromList [2, 1])),
    expectEqual "fromList [\"a\", \"b\"]" (debug (fromList ["b", "a"])),
    expectEqual "fromList [a, b]" (display (fromList ["b", "a"])),
    expectEqual "fromList []" (debug (empty : Heap Int)),
  ]

test "equal heaps are equal whatever the insertion order" = expectAll [
  expectEqual (fromList [1, 2, 3]) (fromList [3, 1, 2]),
  expectEqual (fromList [1, 2, 3]) (pushedAll [2, 3, 1]),
  expectEqual (empty : Heap Int) (fromList []),
]

test "heaps with different contents are not equal" = expectAll [
  expectNotEqual (fromList [1, 2, 3]) (fromList [1, 2, 4]),
  expectNotEqual (fromList [1, 2, 3]) (fromList [1, 2]),
  expectNotEqual (fromList [1, 2, 3]) empty,
  expectNotEqual (fromList [1, 1, 2]) (fromList [1, 2, 2]),
]

test "a heap of Down pops the largest first" =
  let h = fromList (map Down [3, 1, 4, 1, 5])
  expectAll [
    expectEqual (Some (Down 5)) (peek h),
    expectEqual [Down 5, Down 4, Down 3, Down 1, Down 1] (toList h),
    expectSome (pop h),
  ]

test "append merges and empty is its identity" =
  let a = fromList [5, 1]
  let b = fromList [4, 2]
  expectAll [
    expectEqual [1, 2, 4, 5] (toList (a ++ b)),
    expectEqual a (empty ++ a),
    expectEqual a (a ++ empty),
  ]

-- # A caller's comparison

-- Largest first, and by distance from 10: two orders no `Ord` impl gives.
downward : Int -> Int -> Ordering
downward a b = compare b a

nearTen : Int -> Int -> Ordering
nearTen a b = compare (abs (a - 10)) (abs (b - 10))

test "a heap built with a comparison keeps it through push and pop" =
  let h = push 7 (push 0 (fromListBy downward [3, 9, 1]))
  expectAll [
    expectEqual [9, 7, 3, 1, 0] (drain h),
    expectEqual (Some 9) (peek h),
    expectEqual [9, 7, 3, 1, 0] (toList h),
    expectEqual [3, 1] (drain (push 1 (push 3 (emptyBy downward)))),
  ]

test "merging heaps of different orders follows the first" = expectAll [
  expectEqual
    [9, 5, 4, 2, 1]
    (drain (merge (fromListBy downward [1, 9]) (fromList [5, 2, 4]))),
  expectEqual
    [1, 2, 4, 5, 9]
    (drain (merge (fromList [5, 2, 4]) (fromListBy downward [1, 9]))),
  expectEqual
    [11, 7, 14, 3]
    (drain (merge (fromListBy nearTen [14, 3]) (fromListBy downward [11, 7]))),
]

test "an empty first heap gives the second heap's order" = expectAll [
  expectEqual [9, 1] (drain (merge (fromList []) (fromListBy downward [1, 9]))),
  expectEqual [9, 1] (drain (merge (fromListBy downward [1, 9]) (fromList []))),
  expectEqual [9, 1] (drain (append empty (fromListBy downward [1, 9]))),
]

-- # Properties

prop "toList is the sorted list" (xs : List Int) =
  toList (fromList xs) == sort xs

prop "repeated pops give the sorted list" (xs : List Int) =
  drain (fromList xs) == sort xs

prop "a comparison heap pops in that comparison's order" (xs : List Int) =
  drain (fromListBy downward xs) == sortBy downward xs

prop "merge keeps every element, in the nonempty first heap's order" (x : Int) (xs : List Int) (ys : List Int) =
  drain (merge (fromListBy downward (x :: xs)) (fromList ys))
    == sortBy downward (x :: xs ++ ys)

prop "a heap built by pushes pops the sorted list" (xs : List Int) =
  drain (pushedAll xs) == sort xs

prop "push adds one element" (xs : List Int) (x : Int) =
  let h = push x (fromList xs)
  toList h == sort (x :: xs) && size h == length xs + 1

prop "merge is the sorted concatenation" (xs : List Int) (ys : List Int) =
  let h = merge (fromList xs) (fromList ys)
  toList h == sort (xs ++ ys) && size h == length xs + length ys

prop "peek is the minimum" (xs : List Int) =
  peek (fromList xs) == head (sort xs)

prop "size is the length" (xs : List Int) = size (fromList xs) == length xs

prop "pop returns the minimum and the rest" (xs : List Int) =
  match pop (fromList xs)
    None => isEmpty xs
    Some (x, rest) =>
      Some x == head (sort xs) && toList rest == drop 1 (sort xs)

prop "equality does not depend on insertion order" (xs : List Int) =
  fromList xs == pushedAll xs && fromList xs == fromList (sort xs)

prop "equality notices a different element" (xs : List Int) (x : Int) =
  push x (fromList xs) /= fromList xs

prop "popping an old version again gives the same answer" (xs : List Int) =
  let h = fromList xs
  map fst (pop h) == map fst (pop h) && toList h == sort xs

prop "append is associative" (xs : List Int) (ys : List Int) (zs : List Int) =
  let a = fromList xs
  let b = fromList ys
  let c = fromList zs
  a ++ b ++ c == a ++ (b ++ c)

prop "empty is the identity for append" (xs : List Int) =
  let a = fromList xs
  empty ++ a == a && a ++ empty == a

prop "a heap of Down pops the maximum first" (xs : List Int) =
  toList (fromList (map Down xs)) == sort (map Down xs)

-- # One hundred thousand elements

-- The chunk size of `tabulate`, which is also in `map_test.mdk` and
-- `list_test.mdk` with a chunk size of its own.
chunk : Int
chunk = 200

-- The list `[f 0, ..., f (n - 1)]`, built in chunks so no call goes deeper
-- than one chunk and the chunk loop. Identical to `map_test.mdk`'s copy apart
-- from the chunk size: one shared copy would need a new stdlib export, because
-- no module both test files import can hold it.
tabulate : Int -> (Int -> a) -> List a
-- lint-disable-next-line rule-duplicate-body
tabulate n f = chunksFrom ((n - 1) / chunk * chunk) []
  where
    chunksFrom lo acc
      | lo < 0 = acc
      | otherwise =
        chunksFrom (lo - chunk) (fillDown lo (min n (lo + chunk)) acc)
    fillDown lo hi acc =
      if hi <= lo then acc else fillDown lo (hi - 1) (f (hi - 1) :: acc)

big : Int
big = 100000

-- The sum of 1..=big.
bigSum : Int
bigSum = big * (big + 1) / 2

-- The four heaps share their elements 1..=big, except `allSeven`. `scrambled`
-- lists them in an order unrelated to their size (7919 is prime and does not
-- divide 100000, so the multiples are distinct).
ascending : Heap Int
ascending = fromList [1..=big]

descending : Heap Int
descending = fromList (tabulate big (big - _))

scrambled : Heap Int
scrambled = fromList (tabulate big (i => i * 7919 % big + 1))

allSeven : Heap Int
allSeven = fromList (replicate big 7)

-- One step of `walked`: the previous element, whether the order held so far,
-- and the running sum.
walkStep : (Int, Bool, Int) -> Int -> (Int, Bool, Int)
walkStep (prev, ok, total) x = (x, ok && prev <= x, total + x)

-- Whether the elements come out in non-decreasing order, and their sum, from
-- one walk.
walked : Heap Int -> (Bool, Int)
walked h = match fold walkStep (intMinBound, True, 0) h
  (_, ordered, total) => (ordered, total)

test "fromList of 100000 elements in ascending, descending and scrambled order" = expectAll
  [
    expectEqual big (size ascending),
    expectEqual (Some 1) (peek ascending),
    expectEqual (True, bigSum) (walked ascending),
    expectEqual big (size descending),
    expectEqual (Some 1) (peek descending),
    expectEqual big (size scrambled),
    expectEqual (Some 1) (peek scrambled),
    expectEqual (True, bigSum) (walked scrambled),
  ]

test "fromList of 100000 equal elements" = expectAll [
  expectEqual big (size allSeven),
  expectEqual (Some 7) (peek allSeven),
  expectEqual (True, big * 7) (walked allSeven),
]

test "push onto 100000 elements" =
  let pushed = push 0 scrambled
  expectAll [
    expectEqual (big + 1) (size pushed),
    expectEqual (Some 0) (peek pushed),
    expectEqual (Some 1) (peek scrambled),
    expectEqual (Some 1) (peek (push 1 allSeven)),
    expectEqual (Some 7) (peek (push 9 allSeven)),
  ]

-- The element a heap shows after its smallest is popped.
secondSmallest : Heap Int -> Option Int
secondSmallest h = do
  (_, rest) <- pop h
  peek rest

test "pop from 100000 elements" = expectAll [
  expectEqual (Some 1) (map fst (pop scrambled)),
  expectEqual (Some (big - 1)) (map (size << snd) (pop scrambled)),
  expectEqual (Some 2) (secondSmallest scrambled),
  expectEqual (Some 2) (secondSmallest descending),
  expectEqual (Some 7) (secondSmallest allSeven),
  expectEqual big (size scrambled),
]

test "merge of two heaps of 100000 elements" =
  let both = merge ascending ascending
  expectAll [
    expectEqual (2 * big) (size both),
    expectEqual (Some 1) (peek both),
    expectEqual (Some 1) (secondSmallest both),
    expectEqual (2 * bigSum) (fold (+) 0 both),
    expectEqual (2 * big) (size (ascending ++ scrambled)),
  ]

test "toList, foldRight and length of 100000 elements" =
  let listed = arrayFromList (toList scrambled)
  let backwards = arrayFromList (foldRight (::) [] descending)
  expectAll [
    expectEqual big (length scrambled),
    expectEqual big (arrayLength listed),
    expectEqual 1 listed[0],
    expectEqual big listed[big - 1],
    expectEqual big (arrayLength backwards),
    expectEqual 1 backwards[0],
    expectEqual big backwards[big - 1],
    expectEqual bigSum (foldRight (+) 0 ascending),
  ]

test "foldUntil, foldMap, any, all and elem over 100000 elements" =
  let mapped = arrayFromList (foldMap (x => [x]) scrambled)
  expectAll [
    expectEqual
      3
      (foldUntil
        (n x => if x > 3 then Break n else Continue (n + 1))
        0
        descending),
    expectEqual bigSum (foldUntil (acc x => Continue (acc + x)) 0 scrambled),
    expectEqual big (arrayLength mapped),
    expectEqual 1 mapped[0],
    expectEqual big mapped[big - 1],
    expectTrue (any (big == _) ascending),
    expectFalse (any (big < _) ascending),
    expectTrue (all (0 < _) scrambled),
    expectFalse (all (big > _) scrambled),
    expectTrue (elem big scrambled),
    expectFalse (elem (big + 1) scrambled),
  ]

-- `expectTrue (a == b)` and `expectEqual True (a == b)` are rejected by
-- `rule-test-bool-literal-equal` and `rule-test-equal-in-true`, and
-- `expectEqual a b` would render two 100000-element heaps on a failure, so
-- these report whether two heaps are equal as a word.
sameness : Heap Int -> Heap Int -> String
sameness a b = if a == b then "equal" else "different"

test "equality of heaps of 100000 elements" = expectAll [
  expectEqual "equal" (sameness ascending descending),
  expectEqual "equal" (sameness ascending ascending),
  expectEqual "different" (sameness ascending (push 1 descending)),
  expectEqual
    "different"
    (sameness ascending (fromList (tabulate big (i => i)))),
  expectEqual "different" (sameness allSeven ascending),
  expectEqual "equal" (sameness (empty : Heap Int) (fromList [])),
]

-- The text is 488895 digits for 1..=100000, a two-character separator after
-- all but the last, and `fromList [` and `]` around them.
test "debug and display of 100000 elements return" = expectAll [
  expectEqual 688904 (stringLength (debug ascending)),
  expectEqual 688904 (stringLength (display ascending)),
]

test "a heap of Down of 100000 elements pops the largest first" =
  let h = fromList (tabulate big (i => Down (i + 1)))
  expectAll [
    expectEqual (Some (Down big)) (peek h),
    expectEqual big (size h),
  ]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "Down" true) (mem "drop" false) (mem "head" false) (mem "replicate" false) (mem "sort" false) (mem "sortBy" false) (mem "unfold" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectNotEqual" false) (mem "expectSome" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("heap") ((mem "Heap" false) (mem "emptyBy" false) (mem "fromList" false) (mem "fromListBy" false) (mem "merge" false) (mem "peek" false) (mem "pop" false) (mem "push" false) (mem "size" false))))
(DTypeSig false "drain" (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "drain" () (EApp (EVar "unfold") (EVar "pop")))
(DTypeSig false "pushedAll" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Heap") (TyCon "Int"))))
(DFunDef false "pushedAll" ((PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "push") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs")))
(DTest false "the empty heap has no smallest element" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectNone") (EApp (EVar "peek") (EAnnot (EVar "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pop") (EAnnot (EVar "empty") (TyApp (TyCon "Heap") (TyCon "Int")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EAnnot (EVar "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))) (EApp (EVar "expectTrue") (EApp (EVar "isEmpty") (EAnnot (EVar "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "toList") (EAnnot (EVar "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))))))
(DTest false "a heap of one element" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EListLit (ELit (LInt 7))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "peek") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "size") (EVar "snd"))) (EApp (EVar "pop") (EVar "h")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "size") (EVar "h"))))))))
(DTest false "pops come out smallest first" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 9)))) (EApp (EVar "drain") (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LInt 9)) (ELit (LInt 2)) (ELit (LInt 6)) (ELit (LInt 5)))))))
(DTest false "a heap built by pushes holds the same elements as one built by fromList" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "toList") (EApp (EVar "pushedAll") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 2))))) (EApp (EVar "pushedAll") (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5))))))))
(DTest false "popping an old version again gives the same answer" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 6)) (ELit (LInt 1)) (ELit (LInt 3))))) (DoLet false false (PVar "again") (EMatch (EApp (EVar "pop") (EVar "h")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (EApp (EVar "toList") (EVar "rest"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 6)))) (EVar "again")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 6)))) (EVar "again")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 6)))) (EApp (EVar "toList") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "size") (EVar "h"))))))))
(DTest false "pushing and merging leave their arguments alone" (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1))))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 2))))) (DoLet false false (PVar "pushed") (EApp (EApp (EVar "push") (ELit (LInt 0))) (EVar "a"))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "merge") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))) (EApp (EVar "toList") (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 4)))) (EApp (EVar "toList") (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 3)))) (EApp (EVar "toList") (EVar "pushed"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EVar "toList") (EVar "merged"))))))))
(DTest false "fold and foldRight walk smallest to largest" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 123))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "x")))) (ELit (LInt 0))) (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 321))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "x")))) (ELit (LInt 0))) (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "length") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 6))) (EApp (EVar "sum") (EVar "h"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "elem") (ELit (LInt 2))) (EVar "h"))))))))
(DTest false "debug and display render fromList and the elements, smallest first" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [1, 2]"))) (EApp (EVar "debug") (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [\"a\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "fromList") (EListLit (ELit (LString "b")) (ELit (LString "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [a, b]"))) (EApp (EVar "display") (EApp (EVar "fromList") (EListLit (ELit (LString "b")) (ELit (LString "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList []"))) (EApp (EVar "debug") (EAnnot (EVar "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))))))
(DTest false "equal heaps are equal whatever the insertion order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "pushedAll") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "empty") (TyApp (TyCon "Heap") (TyCon "Int")))) (EApp (EVar "fromList") (EListLit))))))
(DTest false "heaps with different contents are not equal" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4))))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EVar "empty")) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2))))))))
(DTest false "a heap of Down pops the largest first" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (EVar "Down")) (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 5)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Down") (ELit (LInt 5))))) (EApp (EVar "peek") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Down") (ELit (LInt 5))) (EApp (EVar "Down") (ELit (LInt 4))) (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 1))))) (EApp (EVar "toList") (EVar "h"))) (EApp (EVar "expectSome") (EApp (EVar "pop") (EVar "h"))))))))
(DTest false "append merges and empty is its identity" (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 1))))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 2))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EVar "toList") (EBinOp "++" (EVar "a") (EVar "b")))) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EBinOp "++" (EVar "empty") (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EBinOp "++" (EVar "a") (EVar "empty"))))))))
(DTypeSig false "downward" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Ordering"))))
(DFunDef false "downward" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EVar "b")) (EVar "a")))
(DTypeSig false "nearTen" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Ordering"))))
(DFunDef false "nearTen" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "abs") (EBinOp "-" (EVar "a") (ELit (LInt 10))))) (EApp (EVar "abs") (EBinOp "-" (EVar "b") (ELit (LInt 10))))))
(DTest false "a heap built with a comparison keeps it through push and pop" (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "push") (ELit (LInt 7))) (EApp (EApp (EVar "push") (ELit (LInt 0))) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 7)) (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EVar "drain") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 9)))) (EApp (EVar "peek") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 7)) (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EVar "toList") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "push") (ELit (LInt 1))) (EApp (EApp (EVar "push") (ELit (LInt 3))) (EApp (EVar "emptyBy") (EVar "downward")))))))))))
(DTest false "merging heaps of different orders follows the first" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 2)) (ELit (LInt 4))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 9)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EVar "fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 2)) (ELit (LInt 4))))) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 11)) (ELit (LInt 7)) (ELit (LInt 14)) (ELit (LInt 3)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EApp (EVar "fromListBy") (EVar "nearTen")) (EListLit (ELit (LInt 14)) (ELit (LInt 3))))) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 11)) (ELit (LInt 7))))))))))
(DTest false "an empty first heap gives the second heap's order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EVar "fromList") (EListLit))) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))) (EApp (EVar "fromList") (EListLit))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "append") (EVar "empty")) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))))))))
(DProp false "toList is the sorted list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "sort") (EVar "xs"))))
(DProp false "repeated pops give the sorted list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "drain") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "sort") (EVar "xs"))))
(DProp false "a comparison heap pops in that comparison's order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "drain") (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EVar "downward")) (EVar "xs"))))
(DProp false "merge keeps every element, in the nonempty first heap's order" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EBinOp "::" (EVar "x") (EVar "xs")))) (EApp (EVar "fromList") (EVar "ys")))) (EApp (EApp (EVar "sortBy") (EVar "downward")) (EBinOp "::" (EVar "x") (EBinOp "++" (EVar "xs") (EVar "ys"))))))
(DProp false "a heap built by pushes pops the sorted list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "drain") (EApp (EVar "pushedAll") (EVar "xs"))) (EApp (EVar "sort") (EVar "xs"))))
(DProp false "push adds one element" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "push") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "toList") (EVar "h")) (EApp (EVar "sort") (EBinOp "::" (EVar "x") (EVar "xs")))) (EBinOp "==" (EApp (EVar "size") (EVar "h")) (EBinOp "+" (EApp (EVar "length") (EVar "xs")) (ELit (LInt 1))))))))
(DProp false "merge is the sorted concatenation" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "merge") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "ys")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "toList") (EVar "h")) (EApp (EVar "sort") (EBinOp "++" (EVar "xs") (EVar "ys")))) (EBinOp "==" (EApp (EVar "size") (EVar "h")) (EBinOp "+" (EApp (EVar "length") (EVar "xs")) (EApp (EVar "length") (EVar "ys"))))))))
(DProp false "peek is the minimum" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "peek") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "head") (EApp (EVar "sort") (EVar "xs")))))
(DProp false "size is the length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "size") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "length") (EVar "xs"))))
(DProp false "pop returns the minimum and the rest" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EApp (EVar "pop") (EApp (EVar "fromList") (EVar "xs"))) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "xs"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "head") (EApp (EVar "sort") (EVar "xs")))) (EBinOp "==" (EApp (EVar "toList") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "sort") (EVar "xs"))))))))
(DProp false "equality does not depend on insertion order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fromList") (EVar "xs")) (EApp (EVar "pushedAll") (EVar "xs"))) (EBinOp "==" (EApp (EVar "fromList") (EVar "xs")) (EApp (EVar "fromList") (EApp (EVar "sort") (EVar "xs"))))))
(DProp false "equality notices a different element" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBinOp "/=" (EApp (EApp (EVar "push") (EVar "x")) (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "xs"))))
(DProp false "popping an old version again gives the same answer" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h"))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h")))) (EBinOp "==" (EApp (EVar "toList") (EVar "h")) (EApp (EVar "sort") (EVar "xs")))))))
(DProp false "append is associative" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int"))) (pp "zs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "c") (EApp (EVar "fromList") (EVar "zs"))) (DoExpr (EBinOp "==" (EBinOp "++" (EBinOp "++" (EVar "a") (EVar "b")) (EVar "c")) (EBinOp "++" (EVar "a") (EBinOp "++" (EVar "b") (EVar "c")))))))
(DProp false "empty is the identity for append" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EBinOp "++" (EVar "empty") (EVar "a")) (EVar "a")) (EBinOp "==" (EBinOp "++" (EVar "a") (EVar "empty")) (EVar "a"))))))
(DProp false "a heap of Down pops the maximum first" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "fromList") (EApp (EApp (EVar "map") (EVar "Down")) (EVar "xs")))) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "Down")) (EVar "xs")))))
(DTypeSig false "chunk" (TyCon "Int"))
(DFunDef false "chunk" () (ELit (LInt 200)))
(DTypeSig false "tabulate" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tabulate" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "chunksFrom" (clause ((PVar "lo") (PVar "acc")) (EIf (EBinOp "<" (EVar "lo") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "chunksFrom") (EBinOp "-" (EVar "lo") (EVar "chunk"))) (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "fillDown" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "f") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "acc"))))))) (EApp (EApp (EVar "chunksFrom") (EBinOp "*" (EBinOp "/" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "chunk")) (EVar "chunk"))) (EListLit))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "bigSum" (TyCon "Int"))
(DFunDef false "bigSum" () (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2))))
(DTypeSig false "ascending" (TyApp (TyCon "Heap") (TyCon "Int")))
(DFunDef false "ascending" () (EApp (EVar "fromList") (ERangeList (ELit (LInt 1)) (EVar "big") true)))
(DTypeSig false "descending" (TyApp (TyCon "Heap") (TyCon "Int")))
(DFunDef false "descending" () (EApp (EVar "fromList") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "$sec$s")) (EBinOp "-" (EVar "big") (EVar "$sec$s"))))))
(DTypeSig false "scrambled" (TyApp (TyCon "Heap") (TyCon "Int")))
(DFunDef false "scrambled" () (EApp (EVar "fromList") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EBinOp "+" (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7919))) (EVar "big")) (ELit (LInt 1)))))))
(DTypeSig false "allSeven" (TyApp (TyCon "Heap") (TyCon "Int")))
(DFunDef false "allSeven" () (EApp (EVar "fromList") (EApp (EApp (EVar "replicate") (EVar "big")) (ELit (LInt 7)))))
(DTypeSig false "walkStep" (TyFun (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "walkStep" ((PTuple (PVar "prev") (PVar "ok") (PVar "total")) (PVar "x")) (ETuple (EVar "x") (EBinOp "&&" (EVar "ok") (EBinOp "<=" (EVar "prev") (EVar "x"))) (EBinOp "+" (EVar "total") (EVar "x"))))
(DTypeSig false "walked" (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyTuple (TyCon "Bool") (TyCon "Int"))))
(DFunDef false "walked" ((PVar "h")) (EMatch (EApp (EApp (EApp (EVar "fold") (EVar "walkStep")) (ETuple (EVar "intMinBound") (EVar "True") (ELit (LInt 0)))) (EVar "h")) (arm (PTuple PWild (PVar "ordered") (PVar "total")) () (ETuple (EVar "ordered") (EVar "total")))))
(DTest false "fromList of 100000 elements in ascending, descending and scrambled order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "bigSum"))) (EApp (EVar "walked") (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "bigSum"))) (EApp (EVar "walked") (EVar "scrambled"))))))
(DTest false "fromList of 100000 equal elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "allSeven"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "peek") (EVar "allSeven"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EBinOp "*" (EVar "big") (ELit (LInt 7))))) (EApp (EVar "walked") (EVar "allSeven"))))))
(DTest false "push onto 100000 elements" (EBlock (DoLet false false (PVar "pushed") (EApp (EApp (EVar "push") (ELit (LInt 0))) (EVar "scrambled"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (EApp (EVar "size") (EVar "pushed"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "peek") (EVar "pushed"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EApp (EApp (EVar "push") (ELit (LInt 1))) (EVar "allSeven")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "peek") (EApp (EApp (EVar "push") (ELit (LInt 9))) (EVar "allSeven")))))))))
(DTypeSig false "secondSmallest" (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "secondSmallest" ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pop") (EVar "h"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "rest")) () (EApp (EVar "peek") (EVar "rest")))))))
(DTest false "pop from 100000 elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pop") (EVar "scrambled")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "size") (EVar "snd"))) (EApp (EVar "pop") (EVar "scrambled")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EVar "secondSmallest") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EVar "secondSmallest") (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "secondSmallest") (EVar "allSeven"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "scrambled"))))))
(DTest false "merge of two heaps of 100000 elements" (EBlock (DoLet false false (PVar "both") (EApp (EApp (EVar "merge") (EVar "ascending")) (EVar "ascending"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "big"))) (EApp (EVar "size") (EVar "both"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "both"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "secondSmallest") (EVar "both"))) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "bigSum"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "both"))) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "big"))) (EApp (EVar "size") (EBinOp "++" (EVar "ascending") (EVar "scrambled")))))))))
(DTest false "toList, foldRight and length of 100000 elements" (EBlock (DoLet false false (PVar "listed") (EApp (EVar "arrayFromList") (EApp (EVar "toList") (EVar "scrambled")))) (DoLet false false (PVar "backwards") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "descending")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "length") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "arrayLength") (EVar "listed"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "$core.index") (EVar "listed")) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EApp (EVar "$core.index") (EVar "listed")) (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "arrayLength") (EVar "backwards"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "$core.index") (EVar "backwards")) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EApp (EVar "$core.index") (EVar "backwards")) (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "ascending"))))))))
(DTest false "foldUntil, foldMap, any, all and elem over 100000 elements" (EBlock (DoLet false false (PVar "mapped") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EVar "scrambled")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "n") (PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 3))) (EApp (EVar "Break") (EVar "n")) (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (ELit (LInt 0))) (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "arrayLength") (EVar "mapped"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "$core.index") (EVar "mapped")) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EApp (EVar "$core.index") (EVar "mapped")) (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "big") (EVar "$sec$s")))) (EVar "ascending"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "big") (EVar "$sec$s")))) (EVar "ascending"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (ELit (LInt 0)) (EVar "$sec$s")))) (EVar "scrambled"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "big") (EVar "$sec$s")))) (EVar "scrambled"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "elem") (EVar "big")) (EVar "scrambled"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "elem") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (EVar "scrambled"))))))))
(DTypeSig false "sameness" (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "sameness" ((PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit (LString "equal")) (ELit (LString "different"))))
(DTest false "equality of heaps of 100000 elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "ascending")) (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "ascending")) (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "ascending")) (EApp (EApp (EVar "push") (ELit (LInt 1))) (EVar "descending")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "ascending")) (EApp (EVar "fromList") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "allSeven")) (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EAnnot (EVar "empty") (TyApp (TyCon "Heap") (TyCon "Int")))) (EApp (EVar "fromList") (EListLit)))))))
(DTest false "debug and display of 100000 elements return" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 688904))) (EApp (EVar "stringLength") (EApp (EVar "debug") (EVar "ascending")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 688904))) (EApp (EVar "stringLength") (EApp (EVar "display") (EVar "ascending")))))))
(DTest false "a heap of Down of 100000 elements pops the largest first" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EVar "Down") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Down") (EVar "big")))) (EApp (EVar "peek") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "h"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "Down" true) (mem "drop" false) (mem "head" false) (mem "replicate" false) (mem "sort" false) (mem "sortBy" false) (mem "unfold" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectNotEqual" false) (mem "expectSome" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("heap") ((mem "Heap" false) (mem "emptyBy" false) (mem "fromList" false) (mem "fromListBy" false) (mem "merge" false) (mem "peek" false) (mem "pop" false) (mem "push" false) (mem "size" false))))
(DTypeSig false "drain" (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "drain" () (EApp (EVar "unfold") (EVar "pop")))
(DTypeSig false "pushedAll" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Heap") (TyCon "Int"))))
(DFunDef false "pushedAll" ((PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "push") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs")))
(DTest false "the empty heap has no smallest element" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectNone") (EApp (EVar "peek") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pop") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Heap") (TyCon "Int")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))) (EApp (EVar "expectTrue") (EApp (EMethodRef "isEmpty") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EMethodRef "toList") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))))))
(DTest false "a heap of one element" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EListLit (ELit (LInt 7))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "peek") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "size") (EVar "snd"))) (EApp (EVar "pop") (EVar "h")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "size") (EVar "h"))))))))
(DTest false "pops come out smallest first" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 5)) (ELit (LInt 6)) (ELit (LInt 9)))) (EApp (EVar "drain") (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LInt 9)) (ELit (LInt 2)) (ELit (LInt 6)) (ELit (LInt 5)))))))
(DTest false "a heap built by pushes holds the same elements as one built by fromList" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EMethodRef "toList") (EApp (EVar "pushedAll") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 2))))) (EApp (EVar "pushedAll") (EListLit (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 5))))))))
(DTest false "popping an old version again gives the same answer" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 6)) (ELit (LInt 1)) (ELit (LInt 3))))) (DoLet false false (PVar "again") (EMatch (EApp (EVar "pop") (EVar "h")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (EApp (EMethodRef "toList") (EVar "rest"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 6)))) (EVar "again")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 6)))) (EVar "again")) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 6)))) (EApp (EMethodRef "toList") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 5))) (EApp (EVar "size") (EVar "h"))))))))
(DTest false "pushing and merging leave their arguments alone" (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1))))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 2))))) (DoLet false false (PVar "pushed") (EApp (EApp (EVar "push") (ELit (LInt 0))) (EVar "a"))) (DoLet false false (PVar "merged") (EApp (EApp (EVar "merge") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))) (EApp (EMethodRef "toList") (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 4)))) (EApp (EMethodRef "toList") (EVar "b"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 3)))) (EApp (EMethodRef "toList") (EVar "pushed"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)))) (EApp (EMethodRef "toList") (EVar "merged"))))))))
(DTest false "fold and foldRight walk smallest to largest" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 123))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "x")))) (ELit (LInt 0))) (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 321))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "x")))) (ELit (LInt 0))) (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EMethodRef "length") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 6))) (EApp (EDictApp "sum") (EVar "h"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "elem") (ELit (LInt 2))) (EVar "h"))))))))
(DTest false "debug and display render fromList and the elements, smallest first" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [1, 2]"))) (EApp (EMethodRef "debug") (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [\"a\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "fromList") (EListLit (ELit (LString "b")) (ELit (LString "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [a, b]"))) (EApp (EMethodRef "display") (EApp (EVar "fromList") (EListLit (ELit (LString "b")) (ELit (LString "a")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList []"))) (EApp (EMethodRef "debug") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Heap") (TyCon "Int"))))))))
(DTest false "equal heaps are equal whatever the insertion order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "pushedAll") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Heap") (TyCon "Int")))) (EApp (EVar "fromList") (EListLit))))))
(DTest false "heaps with different contents are not equal" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4))))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EMethodRef "empty")) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2))))))))
(DTest false "a heap of Down pops the largest first" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (EVar "Down")) (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 5)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Down") (ELit (LInt 5))))) (EApp (EVar "peek") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EListLit (EApp (EVar "Down") (ELit (LInt 5))) (EApp (EVar "Down") (ELit (LInt 4))) (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 1))))) (EApp (EMethodRef "toList") (EVar "h"))) (EApp (EVar "expectSome") (EApp (EVar "pop") (EVar "h"))))))))
(DTest false "append merges and empty is its identity" (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 1))))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EListLit (ELit (LInt 4)) (ELit (LInt 2))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 5)))) (EApp (EMethodRef "toList") (EBinOp "++" (EVar "a") (EVar "b")))) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EBinOp "++" (EMethodRef "empty") (EVar "a"))) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EBinOp "++" (EVar "a") (EMethodRef "empty"))))))))
(DTypeSig false "downward" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Ordering"))))
(DFunDef false "downward" ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EVar "b")) (EVar "a")))
(DTypeSig false "nearTen" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Ordering"))))
(DFunDef false "nearTen" ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EMethodRef "abs") (EBinOp "-" (EVar "a") (ELit (LInt 10))))) (EApp (EMethodRef "abs") (EBinOp "-" (EVar "b") (ELit (LInt 10))))))
(DTest false "a heap built with a comparison keeps it through push and pop" (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "push") (ELit (LInt 7))) (EApp (EApp (EVar "push") (ELit (LInt 0))) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 3)) (ELit (LInt 9)) (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 7)) (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EVar "drain") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 9)))) (EApp (EVar "peek") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 7)) (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 0)))) (EApp (EMethodRef "toList") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "push") (ELit (LInt 1))) (EApp (EApp (EVar "push") (ELit (LInt 3))) (EApp (EVar "emptyBy") (EVar "downward")))))))))))
(DTest false "merging heaps of different orders follows the first" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))) (EApp (EVar "fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 2)) (ELit (LInt 4))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 9)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EVar "fromList") (EListLit (ELit (LInt 5)) (ELit (LInt 2)) (ELit (LInt 4))))) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 11)) (ELit (LInt 7)) (ELit (LInt 14)) (ELit (LInt 3)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EApp (EVar "fromListBy") (EVar "nearTen")) (EListLit (ELit (LInt 14)) (ELit (LInt 3))))) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 11)) (ELit (LInt 7))))))))))
(DTest false "an empty first heap gives the second heap's order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EVar "fromList") (EListLit))) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))) (EApp (EVar "fromList") (EListLit))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 9)) (ELit (LInt 1)))) (EApp (EVar "drain") (EApp (EApp (EMethodRef "append") (EMethodRef "empty")) (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EListLit (ELit (LInt 1)) (ELit (LInt 9))))))))))
(DProp false "toList is the sorted list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "sort") (EVar "xs"))))
(DProp false "repeated pops give the sorted list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "drain") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "sort") (EVar "xs"))))
(DProp false "a comparison heap pops in that comparison's order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "drain") (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EVar "xs"))) (EApp (EApp (EVar "sortBy") (EVar "downward")) (EVar "xs"))))
(DProp false "merge keeps every element, in the nonempty first heap's order" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "drain") (EApp (EApp (EVar "merge") (EApp (EApp (EVar "fromListBy") (EVar "downward")) (EBinOp "::" (EVar "x") (EVar "xs")))) (EApp (EVar "fromList") (EVar "ys")))) (EApp (EApp (EVar "sortBy") (EVar "downward")) (EBinOp "::" (EVar "x") (EBinOp "++" (EVar "xs") (EVar "ys"))))))
(DProp false "a heap built by pushes pops the sorted list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "drain") (EApp (EVar "pushedAll") (EVar "xs"))) (EApp (EVar "sort") (EVar "xs"))))
(DProp false "push adds one element" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "push") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "toList") (EVar "h")) (EApp (EVar "sort") (EBinOp "::" (EVar "x") (EVar "xs")))) (EBinOp "==" (EApp (EVar "size") (EVar "h")) (EBinOp "+" (EApp (EMethodRef "length") (EVar "xs")) (ELit (LInt 1))))))))
(DProp false "merge is the sorted concatenation" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "h") (EApp (EApp (EVar "merge") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "ys")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "toList") (EVar "h")) (EApp (EVar "sort") (EBinOp "++" (EVar "xs") (EVar "ys")))) (EBinOp "==" (EApp (EVar "size") (EVar "h")) (EBinOp "+" (EApp (EMethodRef "length") (EVar "xs")) (EApp (EMethodRef "length") (EVar "ys"))))))))
(DProp false "peek is the minimum" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "peek") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "head") (EApp (EVar "sort") (EVar "xs")))))
(DProp false "size is the length" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "size") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EMethodRef "length") (EVar "xs"))))
(DProp false "pop returns the minimum and the rest" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EApp (EVar "pop") (EApp (EVar "fromList") (EVar "xs"))) (arm (PCon "None") () (EApp (EMethodRef "isEmpty") (EVar "xs"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "head") (EApp (EVar "sort") (EVar "xs")))) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "rest")) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EApp (EVar "sort") (EVar "xs"))))))))
(DProp false "equality does not depend on insertion order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "fromList") (EVar "xs")) (EApp (EVar "pushedAll") (EVar "xs"))) (EBinOp "==" (EApp (EVar "fromList") (EVar "xs")) (EApp (EVar "fromList") (EApp (EVar "sort") (EVar "xs"))))))
(DProp false "equality notices a different element" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBinOp "/=" (EApp (EApp (EVar "push") (EVar "x")) (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "xs"))))
(DProp false "popping an old version again gives the same answer" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h"))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pop") (EVar "h")))) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "h")) (EApp (EVar "sort") (EVar "xs")))))))
(DProp false "append is associative" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int"))) (pp "zs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "c") (EApp (EVar "fromList") (EVar "zs"))) (DoExpr (EBinOp "==" (EBinOp "++" (EBinOp "++" (EVar "a") (EVar "b")) (EVar "c")) (EBinOp "++" (EVar "a") (EBinOp "++" (EVar "b") (EVar "c")))))))
(DProp false "empty is the identity for append" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EBinOp "++" (EMethodRef "empty") (EVar "a")) (EVar "a")) (EBinOp "==" (EBinOp "++" (EVar "a") (EMethodRef "empty")) (EVar "a"))))))
(DProp false "a heap of Down pops the maximum first" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (EVar "Down")) (EVar "xs")))) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "Down")) (EVar "xs")))))
(DTypeSig false "chunk" (TyCon "Int"))
(DFunDef false "chunk" () (ELit (LInt 200)))
(DTypeSig false "tabulate" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tabulate" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "chunksFrom" (clause ((PVar "lo") (PVar "acc")) (EIf (EBinOp "<" (EVar "lo") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "chunksFrom") (EBinOp "-" (EVar "lo") (EVar "chunk"))) (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "fillDown" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "f") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "acc"))))))) (EApp (EApp (EVar "chunksFrom") (EBinOp "*" (EBinOp "/" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "chunk")) (EVar "chunk"))) (EListLit))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "bigSum" (TyCon "Int"))
(DFunDef false "bigSum" () (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2))))
(DTypeSig false "ascending" (TyApp (TyCon "Heap") (TyCon "Int")))
(DFunDef false "ascending" () (EApp (EVar "fromList") (ERangeList (ELit (LInt 1)) (EVar "big") true)))
(DTypeSig false "descending" (TyApp (TyCon "Heap") (TyCon "Int")))
(DFunDef false "descending" () (EApp (EVar "fromList") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "$sec$s")) (EBinOp "-" (EVar "big") (EVar "$sec$s"))))))
(DTypeSig false "scrambled" (TyApp (TyCon "Heap") (TyCon "Int")))
(DFunDef false "scrambled" () (EApp (EVar "fromList") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EBinOp "+" (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7919))) (EVar "big")) (ELit (LInt 1)))))))
(DTypeSig false "allSeven" (TyApp (TyCon "Heap") (TyCon "Int")))
(DFunDef false "allSeven" () (EApp (EVar "fromList") (EApp (EApp (EVar "replicate") (EVar "big")) (ELit (LInt 7)))))
(DTypeSig false "walkStep" (TyFun (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Int")))))
(DFunDef false "walkStep" ((PTuple (PVar "prev") (PVar "ok") (PVar "total")) (PVar "x")) (ETuple (EVar "x") (EBinOp "&&" (EVar "ok") (EBinOp "<=" (EVar "prev") (EVar "x"))) (EBinOp "+" (EVar "total") (EVar "x"))))
(DTypeSig false "walked" (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyTuple (TyCon "Bool") (TyCon "Int"))))
(DFunDef false "walked" ((PVar "h")) (EMatch (EApp (EApp (EApp (EMethodRef "fold") (EVar "walkStep")) (ETuple (EVar "intMinBound") (EVar "True") (ELit (LInt 0)))) (EVar "h")) (arm (PTuple PWild (PVar "ordered") (PVar "total")) () (ETuple (EVar "ordered") (EVar "total")))))
(DTest false "fromList of 100000 elements in ascending, descending and scrambled order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "bigSum"))) (EApp (EVar "walked") (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EVar "bigSum"))) (EApp (EVar "walked") (EVar "scrambled"))))))
(DTest false "fromList of 100000 equal elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "allSeven"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "peek") (EVar "allSeven"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (EBinOp "*" (EVar "big") (ELit (LInt 7))))) (EApp (EVar "walked") (EVar "allSeven"))))))
(DTest false "push onto 100000 elements" (EBlock (DoLet false false (PVar "pushed") (EApp (EApp (EVar "push") (ELit (LInt 0))) (EVar "scrambled"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (EApp (EVar "size") (EVar "pushed"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "peek") (EVar "pushed"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EApp (EApp (EVar "push") (ELit (LInt 1))) (EVar "allSeven")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "peek") (EApp (EApp (EVar "push") (ELit (LInt 9))) (EVar "allSeven")))))))))
(DTypeSig false "secondSmallest" (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyApp (TyCon "Option") (TyCon "Int"))))
(DFunDef false "secondSmallest" ((PVar "h")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "pop") (EVar "h"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple PWild (PVar "rest")) () (EApp (EVar "peek") (EVar "rest")))))))
(DTest false "pop from 100000 elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pop") (EVar "scrambled")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EVar "size") (EVar "snd"))) (EApp (EVar "pop") (EVar "scrambled")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EVar "secondSmallest") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 2)))) (EApp (EVar "secondSmallest") (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "secondSmallest") (EVar "allSeven"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "scrambled"))))))
(DTest false "merge of two heaps of 100000 elements" (EBlock (DoLet false false (PVar "both") (EApp (EApp (EVar "merge") (EVar "ascending")) (EVar "ascending"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "big"))) (EApp (EVar "size") (EVar "both"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "peek") (EVar "both"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EVar "secondSmallest") (EVar "both"))) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "bigSum"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "both"))) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "big"))) (EApp (EVar "size") (EBinOp "++" (EVar "ascending") (EVar "scrambled")))))))))
(DTest false "toList, foldRight and length of 100000 elements" (EBlock (DoLet false false (PVar "listed") (EApp (EVar "arrayFromList") (EApp (EMethodRef "toList") (EVar "scrambled")))) (DoLet false false (PVar "backwards") (EApp (EVar "arrayFromList") (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "descending")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EMethodRef "length") (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "arrayLength") (EVar "listed"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "$core.index") (EVar "listed")) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EApp (EVar "$core.index") (EVar "listed")) (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "arrayLength") (EVar "backwards"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "$core.index") (EVar "backwards")) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EApp (EVar "$core.index") (EVar "backwards")) (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "ascending"))))))))
(DTest false "foldUntil, foldMap, any, all and elem over 100000 elements" (EBlock (DoLet false false (PVar "mapped") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EVar "scrambled")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "n") (PVar "x")) (EIf (EBinOp ">" (EVar "x") (ELit (LInt 3))) (EApp (EVar "Break") (EVar "n")) (EApp (EVar "Continue") (EBinOp "+" (EVar "n") (ELit (LInt 1))))))) (ELit (LInt 0))) (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "x")) (EApp (EVar "Continue") (EBinOp "+" (EVar "acc") (EVar "x"))))) (ELit (LInt 0))) (EVar "scrambled"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "arrayLength") (EVar "mapped"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EVar "$core.index") (EVar "mapped")) (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EApp (EVar "$core.index") (EVar "mapped")) (EBinOp "-" (EVar "big") (ELit (LInt 1))))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "big") (EVar "$sec$s")))) (EVar "ascending"))) (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "big") (EVar "$sec$s")))) (EVar "ascending"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (ELit (LInt 0)) (EVar "$sec$s")))) (EVar "scrambled"))) (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "big") (EVar "$sec$s")))) (EVar "scrambled"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "elem") (EVar "big")) (EVar "scrambled"))) (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "elem") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (EVar "scrambled"))))))))
(DTypeSig false "sameness" (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyFun (TyApp (TyCon "Heap") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "sameness" ((PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit (LString "equal")) (ELit (LString "different"))))
(DTest false "equality of heaps of 100000 elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "ascending")) (EVar "descending"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "ascending")) (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "ascending")) (EApp (EApp (EVar "push") (ELit (LInt 1))) (EVar "descending")))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "ascending")) (EApp (EVar "fromList") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "allSeven")) (EVar "ascending"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Heap") (TyCon "Int")))) (EApp (EVar "fromList") (EListLit)))))))
(DTest false "debug and display of 100000 elements return" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 688904))) (EApp (EVar "stringLength") (EApp (EMethodRef "debug") (EVar "ascending")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 688904))) (EApp (EVar "stringLength") (EApp (EMethodRef "display") (EVar "ascending")))))))
(DTest false "a heap of Down of 100000 elements pops the largest first" (EBlock (DoLet false false (PVar "h") (EApp (EVar "fromList") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EVar "Down") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EApp (EVar "Down") (EVar "big")))) (EApp (EVar "peek") (EVar "h"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EVar "h"))))))))
