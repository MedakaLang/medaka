# META
source_lines=423
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/deque.mdk`.
--
-- Every operation is checked against a plain list, which is the reference
-- reading of a deque: the front is the head and the back is the last
-- element. A generated list of integers drives both through the same
-- pushes and pops, so the deque reaches many internal splits. The rows at
-- the end run every operation on 100,000 elements.

import list.{drop, head, init, last, reverse}
import math.{floorMod}
import seq as S
import test.{
  Expectation,
  expectAll,
  expectEqual,
  expectFalse,
  expectNone,
  expectTrue,
}
import deque.{
  Deque,
  fromList,
  peekBack,
  peekFront,
  popBack,
  popFront,
  pushBack,
  pushFront,
  size,
}

-- # The reference reading

-- The operation an integer selects: push back, push front, pop front, pop
-- back. The integer is also the pushed value.
opOf : Int -> Int
opOf n = floorMod n 4

-- Apply one operation to the deque and to the list model.
stepBoth : (Deque Int, List Int) -> Int -> (Deque Int, List Int)
stepBoth (d, m) n = match opOf n
  0 => (pushBack n d, m ++ [n])
  1 => (pushFront n d, n :: m)
  2 => match popFront d
    None => (d, m)
    Some (_, rest) => (rest, drop 1 m)
  _ => match popBack d
    None => (d, m)
    Some (_, rest) => (rest, optionOr [] (init m))

-- The deque reached by pushing the elements one at a time, at the back or at
-- the front.
pushedBack : List Int -> Deque Int
pushedBack xs = fold (acc x => pushBack x acc) empty xs

pushedFront : List Int -> Deque Int
pushedFront xs = fold (acc x => pushFront x acc) empty xs

-- The deque and the list reached by a sequence of operations.
build : List Int -> (Deque Int, List Int)
build ops = fold stepBoth (fromList [], []) ops

-- The deque and the model agree on every observation.
agrees : (Deque Int, List Int) -> Bool
agrees (d, m) =
  toList d == m
    && size d == length m
    && peekFront d == head m
    && peekBack d == last m
    && isEmpty d == isEmpty m

-- Every prefix of a sequence leaves the deque and the model in agreement.
agreesAtEveryStep : List Int -> Bool
agreesAtEveryStep ops = go (fromList [], []) ops
  where
    go state [] = agrees state
    go state (n :: rest) =
      let next = stepBoth state n
      agrees next && go next rest

-- # Fixed cases

test "the empty deque has no ends" = expectAll [
  expectNone (peekFront (empty : Deque Int)),
  expectNone (peekBack (empty : Deque Int)),
  expectNone (map fst (popFront (empty : Deque Int))),
  expectNone (map fst (popBack (empty : Deque Int))),
  expectEqual 0 (size (empty : Deque Int)),
  expectTrue (isEmpty (empty : Deque Int)),
]

test "a queue pops in the order it was pushed" =
  let d = pushedBack [1, 2, 3, 4, 5]
  expectEqual (Some 1) (map fst (popFront d))

test "a stack pops in the reverse of the order it was pushed" =
  let d = pushedBack [1, 2, 3, 4, 5]
  expectEqual (Some 5) (map fst (popBack d))

test "popping from the back of a deque built only at the front" =
  let d = pushedFront [1, 2, 3, 4, 5]
  expectAll [
    expectEqual [5, 4, 3, 2, 1] (toList d),
    expectEqual (Some 1) (map fst (popBack d)),
    expectEqual (Some [5, 4, 3, 2]) (map (toList << snd) (popBack d)),
  ]

test "popping an old version again gives the same answer" =
  let d = fromList [1, 2, 3, 4, 5, 6]
  expectAll [
    expectEqual (Some [2, 3, 4, 5, 6]) (map (toList << snd) (popFront d)),
    expectEqual (Some [2, 3, 4, 5, 6]) (map (toList << snd) (popFront d)),
    expectEqual (Some [1, 2, 3, 4, 5]) (map (toList << snd) (popBack d)),
    expectEqual [1, 2, 3, 4, 5, 6] (toList d),
  ]

test "fold and foldRight both walk front to back" =
  let d = pushFront 1 (fromList [2, 3])
  expectAll [
    expectEqual [1, 2, 3] (fold (acc x => acc ++ [x]) [] d),
    expectEqual [1, 2, 3] (foldRight (::) [] d),
  ]

test "map applies the function front to back" =
  let seen = Ref ([] : List Int)
  let d = pushFront 1 (fromList [2, 3])
  let mapped =
    map
      (x =>
        seen := x :: !seen
        x * 10)
      d
  expectAll [
    expectEqual [3, 2, 1] !seen,
    expectEqual [10, 20, 30] (toList mapped),
  ]

test "debug and display render fromList and the elements" = expectAll [
  expectEqual "fromList [1, 2]" (debug (fromList [1, 2])),
  expectEqual "fromList [\"a\", \"b\"]" (debug (fromList ["a", "b"])),
  expectEqual "fromList [a, b]" (display (fromList ["a", "b"])),
  expectEqual "fromList []" (debug (empty : Deque Int)),
]

-- Pop `k` elements, taking from the back first and then alternating, and
-- return them in the order popped.
drain : Int -> Bool -> Deque Int -> List Int
drain k fromBack d =
  if k <= 0 then
    []
  else match if fromBack then popBack d else popFront d
    None => []
    Some (x, rest) => x :: drain (k - 1) (not fromBack) rest

-- The list model of the same alternation.
alternate : Bool -> List Int -> List Int
alternate fromBack xs = match if fromBack then last xs else head xs
  None => []
  Some x =>
    x
      :: alternate (not fromBack) (if fromBack then
        optionOr [] (init xs)
      else
        drop 1 xs)

test "alternating popBack and popFront over a thousand elements matches the list" =
  let xs = [1..=1000]
  let popped = drain 1000 True (fromList xs)
  expectAll [
    expectEqual 1000 (length popped),
    expectEqual (alternate True xs) popped,
  ]

-- Pop every element, front first or back first, returning them in the order
-- popped.
drainAll : Bool -> Deque Int -> List Int
drainAll fromBack d = match if fromBack then popBack d else popFront d
  None => []
  Some (x, rest) => x :: drainAll fromBack rest

test "draining a long one-sided build from either end matches the list" =
  let xs = [1..=300]
  let atBack = pushedBack xs
  let atFront = pushedFront xs
  expectAll [
    expectEqual xs (drainAll False atBack),
    expectEqual (reverse xs) (drainAll True atBack),
    expectEqual (reverse xs) (drainAll False atFront),
    expectEqual xs (drainAll True atFront),
  ]

-- # Properties

prop "a sequence of pushes and pops agrees with the list model at every step" (ops : List Int) =
  agreesAtEveryStep ops

prop "pushBack agrees with appending to a list" (ops : List Int) (x : Int) =
  let (d, m) = build ops
  agrees (pushBack x d, m ++ [x])

prop "pushFront agrees with consing onto a list" (ops : List Int) (x : Int) =
  let (d, m) = build ops
  agrees (pushFront x d, x :: m)

prop "popFront agrees with the head and tail of a list" (ops : List Int) =
  let (d, m) = build ops
  match popFront d
    None => isEmpty m
    Some (x, rest) => Some x == head m && agrees (rest, drop 1 m)

prop "popBack agrees with the last and init of a list" (ops : List Int) =
  let (d, m) = build ops
  match popBack d
    None => isEmpty m
    Some (x, rest) => Some x == last m && agrees (rest, optionOr [] (init m))

prop "peekFront and peekBack agree with the ends of a list" (ops : List Int) =
  let (d, m) = build ops
  peekFront d == head m && peekBack d == last m

prop "size is the length of the elements" (ops : List Int) =
  let (d, _) = build ops
  size d == length (toList d) && length d == size d

prop "fromList keeps the elements in order" (xs : List Int) =
  let d = fromList xs
  toList d == xs && size d == length xs

prop "a deque equals the deque of its elements however it was built" (ops : List Int) =
  let (d, m) = build ops
  d == fromList m

prop "pushes at the back, pushes at the front and fromList build equal deques" (xs : List Int) =
  let atBack = pushedBack xs
  let atFront = foldRight (x acc => pushFront x acc) empty xs
  atBack == fromList xs && atFront == fromList xs && atBack == atFront

prop "deques with different elements are not equal" (xs : List Int) (x : Int) =
  fromList xs /= pushBack x (fromList xs)

prop "map agrees with mapping over a list" (ops : List Int) =
  let (d, m) = build ops
  toList (map (+ 1) d) == map (+ 1) m

prop "fold and foldRight agree with the list" (ops : List Int) =
  let (d, m) = build ops
  fold (acc x => acc ++ [x]) [] d == m && foldRight (::) [] d == m

prop "append is associative" (a : List Int) (b : List Int) (c : List Int) =
  let (da, _) = build a
  let (db, _) = build b
  let (dc, _) = build c
  da ++ db ++ dc == da ++ (db ++ dc)

prop "append puts the first deque's elements before the second's" (a : List Int) (b : List Int) =
  let (da, ma) = build a
  let (db, mb) = build b
  agrees (da ++ db, ma ++ mb)

prop "empty is an identity for append" (ops : List Int) =
  let (d, _) = build ops
  empty ++ d == d && d ++ empty == d

prop "debug and display render the elements as fromList" (xs : List Int) =
  debug (fromList xs) == "fromList \{debug xs}"
    && display (fromList xs) == "fromList \{display xs}"

prop "draining a deque from either end reads the list in either direction" (xs : List Int) =
  let atBack = pushedBack xs
  drainAll False atBack == xs
    && drainAll True atBack == reverse xs
    && drainAll False (fromList xs) == xs
    && drainAll True (fromList xs) == reverse xs

-- # One hundred thousand elements

-- These rows run every operation on 100,000 elements, four times the 25,000
-- frames at which a call chain stops under `medaka run`. The inputs come
-- from the list literal `[1..=big]` and from `seq` folds, and the results
-- are read with `fold`, `size`, `==` and `debug`, which are chunked, rather
-- than with list walks over the whole result.

big : Int
big = 100000

-- The sum of 1..=big.
bigSum : Int
bigSum = big * (big + 1) / 2

-- The same elements 1..=big three ways: almost all in the back list, half in
-- each list, almost all in the front list.
byPushBack : Deque Int
byPushBack = S.fold (acc x => pushBack x acc) empty (S.range 1 (big + 1))

byFromList : Deque Int
byFromList = fromList [1..=big]

byPushFront : Deque Int
byPushFront =
  S.fold (acc x => pushFront (big + 1 - x) acc) empty (S.range 1 (big + 1))

builds : List (Deque Int)
builds = [byPushBack, byFromList, byPushFront]

-- One step of a fold that checks the order: the previous element, and the
-- first element that was not one more than the one before it.
orderStep : (Int, Option Int) -> Int -> (Int, Option Int)
orderStep (prev, bad) x = match bad
  Some _ => (x, bad)
  None => (x, if x == prev + 1 then None else Some x)

-- `expectTrue (a == b)` is rejected by `rule-test-equal-in-true`, and
-- `expectEqual a b` would render two 100000-element deques on a failure, so
-- these report whether two deques are equal as a word.
sameness : Deque Int -> Deque Int -> String
sameness a b = if a == b then "equal" else "different"

-- Pops `n` elements with `pop` and checks each against `next`, which gives
-- the expected element from the previous one. A failure names the first
-- (expected, popped) pair that differ, the number popped and the size left.
drainChecked : (Deque Int -> Option (Int, Deque Int)) ->
  (Int -> Int) ->
  Int ->
  Int ->
  Deque Int ->
  Expectation
drainChecked pop next first n d0 =
  match (S.fold
    (st _ => drainStep pop next st)
    (d0, None, first, 0)
    (S.range 0 n))
    (d, bad, _, popped) => expectAll [
      expectEqual None bad,
      expectEqual n popped,
      expectEqual 0 (size d),
      expectNone (map fst (pop d)),
    ]

-- One pop of `drainChecked`: the deque left, the first (expected, popped)
-- pair that differ, the element expected next and the number popped.
drainStep : (Deque Int -> Option (Int, Deque Int)) ->
  (Int -> Int) ->
  (Deque Int, Option (Int, Int), Int, Int) ->
  (Deque Int, Option (Int, Int), Int, Int)
drainStep pop next (d, bad, want, popped) = match pop d
  Some (x, rest) =>
    let miss = match bad
      Some _ => bad
      None => if x == want then None else Some (want, x)
    (rest, miss, next want, popped + 1)
  None => (d, bad, want, popped)

test "fold, foldRight, sum and length over 100000 elements" =
  expectAll
    (flatMap
      (d => [
        expectEqual bigSum (fold (+) 0 d),
        expectEqual 1 (foldRight (x _ => x) 0 d),
        expectEqual big (fold (_ x => x) 0 d),
        expectEqual bigSum (sum d),
        expectEqual big (length d),
        expectFalse (isEmpty d),
        expectEqual (big, None) (fold orderStep (0, None) d),
      ])
      builds)

test "find, any, all and elem stop early over 100000 elements" =
  expectAll
    (flatMap
      (d => [
        expectEqual (Some 1) (find (== 1) d),
        expectEqual (Some (big / 2 + 1)) (find (== big / 2 + 1) d),
        expectEqual (Some big) (find (== big) d),
        expectEqual None (find (> big) d),
        expectTrue (any (== big) d),
        expectTrue (all (> 0) d),
        expectFalse (all (< big) d),
        expectTrue (elem big d),
      ])
      builds)

test "toList, foldMap and fromList round-trip 100000 elements" =
  expectAll
    (flatMap
      (d => [
        expectEqual "equal" (sameness d (fromList (toList d))),
        expectEqual "equal" (sameness d (fromList (foldMap (x => [x]) d))),
        expectEqual big (size (fromList (toList d))),
      ])
      builds)

test "equality of deques of 100000 elements split differently" = expectAll [
  expectEqual "equal" (sameness byPushBack byFromList),
  expectEqual "equal" (sameness byFromList byPushFront),
  expectEqual
    "different"
    (sameness byPushBack (pushFront 0 (fromList [2..=big]))),
  expectEqual
    "different"
    (sameness byPushBack (pushBack 0 (fromList [1..=big - 1]))),
  expectEqual "different" (sameness byPushBack (fromList [1..=big - 1])),
]

test "map, append, debug and display of 100000 elements" =
  expectAll
    (flatMap
      (d => [
        expectEqual (bigSum + big) (sum (map (+ 1) d)),
        expectEqual (2 * big) (size (d ++ d)),
        expectEqual (2 * bigSum) (sum (d ++ d)),
        expectEqual 688904 (stringLength (debug d)),
        expectEqual 688904 (stringLength (display d)),
      ])
      builds)

test "draining 100000 elements from either end" =
  expectAll
    (flatMap
      (d => [
        drainChecked popFront (+ 1) 1 big d,
        drainChecked popBack (x => x - 1) big big d,
      ])
      builds)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "init" false) (mem "last" false) (mem "reverse" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseAlias ("seq") "S"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("deque") ((mem "Deque" false) (mem "fromList" false) (mem "peekBack" false) (mem "peekFront" false) (mem "popBack" false) (mem "popFront" false) (mem "pushBack" false) (mem "pushFront" false) (mem "size" false))))
(DTypeSig false "opOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "opOf" ((PVar "n")) (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 4))))
(DTypeSig false "stepBoth" (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "stepBoth" ((PTuple (PVar "d") (PVar "m")) (PVar "n")) (EMatch (EApp (EVar "opOf") (EVar "n")) (arm (PLit (LInt 0)) () (ETuple (EApp (EApp (EVar "pushBack") (EVar "n")) (EVar "d")) (EBinOp "++" (EVar "m") (EListLit (EVar "n"))))) (arm (PLit (LInt 1)) () (ETuple (EApp (EApp (EVar "pushFront") (EVar "n")) (EVar "d")) (EBinOp "::" (EVar "n") (EVar "m")))) (arm (PLit (LInt 2)) () (EMatch (EApp (EVar "popFront") (EVar "d")) (arm (PCon "None") () (ETuple (EVar "d") (EVar "m"))) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (ETuple (EVar "rest") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "m")))))) (arm PWild () (EMatch (EApp (EVar "popBack") (EVar "d")) (arm (PCon "None") () (ETuple (EVar "d") (EVar "m"))) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (ETuple (EVar "rest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EVar "m")))))))))
(DTypeSig false "pushedBack" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Deque") (TyCon "Int"))))
(DFunDef false "pushedBack" ((PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs")))
(DTypeSig false "pushedFront" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Deque") (TyCon "Int"))))
(DFunDef false "pushedFront" ((PVar "xs")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs")))
(DTypeSig false "build" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "build" ((PVar "ops")) (EApp (EApp (EApp (EVar "fold") (EVar "stepBoth")) (ETuple (EApp (EVar "fromList") (EListLit)) (EListLit))) (EVar "ops")))
(DTypeSig false "agrees" (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "agrees" ((PTuple (PVar "d") (PVar "m"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toList") (EVar "d")) (EVar "m")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EVar "length") (EVar "m")))) (EBinOp "==" (EApp (EVar "peekFront") (EVar "d")) (EApp (EVar "head") (EVar "m")))) (EBinOp "==" (EApp (EVar "peekBack") (EVar "d")) (EApp (EVar "last") (EVar "m")))) (EBinOp "==" (EApp (EVar "isEmpty") (EVar "d")) (EApp (EVar "isEmpty") (EVar "m")))))
(DTypeSig false "agreesAtEveryStep" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "agreesAtEveryStep" ((PVar "ops")) (ELetGroup ((lgb "go" (clause ((PVar "state") (PList)) (EApp (EVar "agrees") (EVar "state"))) (clause ((PVar "state") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "stepBoth") (EVar "state")) (EVar "n"))) (DoExpr (EBinOp "&&" (EApp (EVar "agrees") (EVar "next")) (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ETuple (EApp (EVar "fromList") (EListLit)) (EListLit))) (EVar "ops"))))
(DTest false "the empty deque has no ends" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectNone") (EApp (EVar "peekFront") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EVar "peekBack") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popFront") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int")))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popBack") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectTrue") (EApp (EVar "isEmpty") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))))))
(DTest false "a queue pops in the order it was pushed" (EBlock (DoLet false false (PVar "d") (EApp (EVar "pushedBack") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popFront") (EVar "d")))))))
(DTest false "a stack pops in the reverse of the order it was pushed" (EBlock (DoLet false false (PVar "d") (EApp (EVar "pushedBack") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popBack") (EVar "d")))))))
(DTest false "popping from the back of a deque built only at the front" (EBlock (DoLet false false (PVar "d") (EApp (EVar "pushedFront") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EVar "toList") (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popBack") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "toList") (EVar "snd"))) (EApp (EVar "popBack") (EVar "d")))))))))
(DTest false "popping an old version again gives the same answer" (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "toList") (EVar "snd"))) (EApp (EVar "popFront") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "toList") (EVar "snd"))) (EApp (EVar "popFront") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "toList") (EVar "snd"))) (EApp (EVar "popBack") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)))) (EApp (EVar "toList") (EVar "d"))))))))
(DTest false "fold and foldRight both walk front to back" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "pushFront") (ELit (LInt 1))) (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "d"))))))))
(DTest false "map applies the function front to back" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "pushFront") (ELit (LInt 1))) (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))) (DoLet false false (PVar "mapped") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 10))))))) (EVar "d"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EUnOp "!" (EVar "seen"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)))) (EApp (EVar "toList") (EVar "mapped"))))))))
(DTest false "debug and display render fromList and the elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [1, 2]"))) (EApp (EVar "debug") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [\"a\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [a, b]"))) (EApp (EVar "display") (EApp (EVar "fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList []"))) (EApp (EVar "debug") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))))))
(DTypeSig false "drain" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "drain" ((PVar "k") (PVar "fromBack") (PVar "d")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EListLit) (EMatch (EIf (EVar "fromBack") (EApp (EVar "popBack") (EVar "d")) (EApp (EVar "popFront") (EVar "d"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "drain") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "not") (EVar "fromBack"))) (EVar "rest")))))))
(DTypeSig false "alternate" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "alternate" ((PVar "fromBack") (PVar "xs")) (EMatch (EIf (EVar "fromBack") (EApp (EVar "last") (EVar "xs")) (EApp (EVar "head") (EVar "xs"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "x")) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "alternate") (EApp (EVar "not") (EVar "fromBack"))) (EIf (EVar "fromBack") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EVar "xs"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "xs"))))))))
(DTest false "alternating popBack and popFront over a thousand elements matches the list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 1000)) true)) (DoLet false false (PVar "popped") (EApp (EApp (EApp (EVar "drain") (ELit (LInt 1000))) (EVar "True")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EVar "length") (EVar "popped"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "alternate") (EVar "True")) (EVar "xs"))) (EVar "popped")))))))
(DTypeSig false "drainAll" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "drainAll" ((PVar "fromBack") (PVar "d")) (EMatch (EIf (EVar "fromBack") (EApp (EVar "popBack") (EVar "d")) (EApp (EVar "popFront") (EVar "d"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "drainAll") (EVar "fromBack")) (EVar "rest"))))))
(DTest false "draining a long one-sided build from either end matches the list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 300)) true)) (DoLet false false (PVar "atBack") (EApp (EVar "pushedBack") (EVar "xs"))) (DoLet false false (PVar "atFront") (EApp (EVar "pushedFront") (EVar "xs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "xs")) (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atBack"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (EVar "xs"))) (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atBack"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (EVar "xs"))) (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atFront"))) (EApp (EApp (EVar "expectEqual") (EVar "xs")) (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atFront"))))))))
(DProp false "a sequence of pushes and pops agrees with the list model at every step" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "agreesAtEveryStep") (EVar "ops")))
(DProp false "pushBack agrees with appending to a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "d")) (EBinOp "++" (EVar "m") (EListLit (EVar "x"))))))))
(DProp false "pushFront agrees with consing onto a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "d")) (EBinOp "::" (EVar "x") (EVar "m")))))))
(DProp false "popFront agrees with the head and tail of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EMatch (EApp (EVar "popFront") (EVar "d")) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "head") (EVar "m"))) (EApp (EVar "agrees") (ETuple (EVar "rest") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "m"))))))))))
(DProp false "popBack agrees with the last and init of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EMatch (EApp (EVar "popBack") (EVar "d")) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "last") (EVar "m"))) (EApp (EVar "agrees") (ETuple (EVar "rest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EVar "m")))))))))))
(DProp false "peekFront and peekBack agree with the ends of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "peekFront") (EVar "d")) (EApp (EVar "head") (EVar "m"))) (EBinOp "==" (EApp (EVar "peekBack") (EVar "d")) (EApp (EVar "last") (EVar "m")))))))
(DProp false "size is the length of the elements" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") PWild) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EVar "length") (EApp (EVar "toList") (EVar "d")))) (EBinOp "==" (EApp (EVar "length") (EVar "d")) (EApp (EVar "size") (EVar "d")))))))
(DProp false "fromList keeps the elements in order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "toList") (EVar "d")) (EVar "xs")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EVar "length") (EVar "xs")))))))
(DProp false "a deque equals the deque of its elements however it was built" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "==" (EVar "d") (EApp (EVar "fromList") (EVar "m"))))))
(DProp false "pushes at the back, pushes at the front and fromList build equal deques" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "atBack") (EApp (EVar "pushedBack") (EVar "xs"))) (DoLet false false (PVar "atFront") (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "atBack") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "==" (EVar "atFront") (EApp (EVar "fromList") (EVar "xs")))) (EBinOp "==" (EVar "atBack") (EVar "atFront"))))))
(DProp false "deques with different elements are not equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBinOp "/=" (EApp (EVar "fromList") (EVar "xs")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "map agrees with mapping over a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "d"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "m"))))))
(DProp false "fold and foldRight agree with the list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "d")) (EVar "m")) (EBinOp "==" (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "d")) (EVar "m"))))))
(DProp false "append is associative" ((pp "a" (TyApp (TyCon "List") (TyCon "Int"))) (pp "b" (TyApp (TyCon "List") (TyCon "Int"))) (pp "c" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "da") PWild) (EApp (EVar "build") (EVar "a"))) (DoLet false false (PTuple (PVar "db") PWild) (EApp (EVar "build") (EVar "b"))) (DoLet false false (PTuple (PVar "dc") PWild) (EApp (EVar "build") (EVar "c"))) (DoExpr (EBinOp "==" (EBinOp "++" (EBinOp "++" (EVar "da") (EVar "db")) (EVar "dc")) (EBinOp "++" (EVar "da") (EBinOp "++" (EVar "db") (EVar "dc")))))))
(DProp false "append puts the first deque's elements before the second's" ((pp "a" (TyApp (TyCon "List") (TyCon "Int"))) (pp "b" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "da") (PVar "ma")) (EApp (EVar "build") (EVar "a"))) (DoLet false false (PTuple (PVar "db") (PVar "mb")) (EApp (EVar "build") (EVar "b"))) (DoExpr (EApp (EVar "agrees") (ETuple (EBinOp "++" (EVar "da") (EVar "db")) (EBinOp "++" (EVar "ma") (EVar "mb")))))))
(DProp false "empty is an identity for append" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") PWild) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EBinOp "++" (EVar "empty") (EVar "d")) (EVar "d")) (EBinOp "==" (EBinOp "++" (EVar "d") (EVar "empty")) (EVar "d"))))))
(DProp false "debug and display render the elements as fromList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "debug") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "xs")))) (ELit (LString "")))) (EBinOp "==" (EApp (EVar "display") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "xs")))) (ELit (LString ""))))))
(DProp false "draining a deque from either end reads the list in either direction" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "atBack") (EApp (EVar "pushedBack") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atBack")) (EVar "xs")) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atBack")) (EApp (EVar "reverse") (EVar "xs")))) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "False")) (EApp (EVar "fromList") (EVar "xs"))) (EVar "xs"))) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "True")) (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "reverse") (EVar "xs")))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "bigSum" (TyCon "Int"))
(DFunDef false "bigSum" () (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2))))
(DTypeSig false "byPushBack" (TyApp (TyCon "Deque") (TyCon "Int")))
(DFunDef false "byPushBack" () (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EApp (EApp (EVar "S.range") (ELit (LInt 1))) (EBinOp "+" (EVar "big") (ELit (LInt 1))))))
(DTypeSig false "byFromList" (TyApp (TyCon "Deque") (TyCon "Int")))
(DFunDef false "byFromList" () (EApp (EVar "fromList") (ERangeList (ELit (LInt 1)) (EVar "big") true)))
(DTypeSig false "byPushFront" (TyApp (TyCon "Deque") (TyCon "Int")))
(DFunDef false "byPushFront" () (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EBinOp "-" (EBinOp "+" (EVar "big") (ELit (LInt 1))) (EVar "x"))) (EVar "acc")))) (EVar "empty")) (EApp (EApp (EVar "S.range") (ELit (LInt 1))) (EBinOp "+" (EVar "big") (ELit (LInt 1))))))
(DTypeSig false "builds" (TyApp (TyCon "List") (TyApp (TyCon "Deque") (TyCon "Int"))))
(DFunDef false "builds" () (EListLit (EVar "byPushBack") (EVar "byFromList") (EVar "byPushFront")))
(DTypeSig false "orderStep" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "orderStep" ((PTuple (PVar "prev") (PVar "bad")) (PVar "x")) (EMatch (EVar "bad") (arm (PCon "Some" PWild) () (ETuple (EVar "x") (EVar "bad"))) (arm (PCon "None") () (ETuple (EVar "x") (EIf (EBinOp "==" (EVar "x") (EBinOp "+" (EVar "prev") (ELit (LInt 1)))) (EVar "None") (EApp (EVar "Some") (EVar "x")))))))
(DTypeSig false "sameness" (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "sameness" ((PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit (LString "equal")) (ELit (LString "different"))))
(DTypeSig false "drainChecked" (TyFun (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "Deque") (TyCon "Int"))))) (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyCon "Expectation")))))))
(DFunDef false "drainChecked" ((PVar "pop") (PVar "next") (PVar "first") (PVar "n") (PVar "d0")) (EMatch (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "st") PWild) (EApp (EApp (EApp (EVar "drainStep") (EVar "pop")) (EVar "next")) (EVar "st")))) (ETuple (EVar "d0") (EVar "None") (EVar "first") (ELit (LInt 0)))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "n"))) (arm (PTuple (PVar "d") (PVar "bad") PWild (PVar "popped")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "bad")) (EApp (EApp (EVar "expectEqual") (EVar "n")) (EVar "popped")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EVar "d"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "pop") (EVar "d")))))))))
(DTypeSig false "drainStep" (TyFun (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "Deque") (TyCon "Int"))))) (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Int") (TyCon "Int")) (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "drainStep" ((PVar "pop") (PVar "next") (PTuple (PVar "d") (PVar "bad") (PVar "want") (PVar "popped"))) (EMatch (EApp (EVar "pop") (EVar "d")) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBlock (DoLet false false (PVar "miss") (EMatch (EVar "bad") (arm (PCon "Some" PWild) () (EVar "bad")) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "x") (EVar "want")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "want") (EVar "x"))))))) (DoExpr (ETuple (EVar "rest") (EVar "miss") (EApp (EVar "next") (EVar "want")) (EBinOp "+" (EVar "popped") (ELit (LInt 1))))))) (arm (PCon "None") () (ETuple (EVar "d") (EVar "bad") (EVar "want") (EVar "popped")))))
(DTest false "fold, foldRight, sum and length over 100000 elements" (EApp (EVar "expectAll") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") PWild) (EVar "x"))) (ELit (LInt 0))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EApp (EApp (EVar "fold") (ELam (PWild (PVar "x")) (EVar "x"))) (ELit (LInt 0))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EApp (EVar "sum") (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "length") (EVar "d"))) (EApp (EVar "expectFalse") (EApp (EVar "isEmpty") (EVar "d"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EVar "None"))) (EApp (EApp (EApp (EVar "fold") (EVar "orderStep")) (ETuple (ELit (LInt 0)) (EVar "None"))) (EVar "d")))))) (EVar "builds"))))
(DTest false "find, any, all and elem stop early over 100000 elements" (EApp (EVar "expectAll") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1))))) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1)))))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "big"))) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "big")))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EVar "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "big")))) (EVar "d"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "big")))) (EVar "d"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "d"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "big")))) (EVar "d"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "elem") (EVar "big")) (EVar "d")))))) (EVar "builds"))))
(DTest false "toList, foldMap and fromList round-trip 100000 elements" (EApp (EVar "expectAll") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "d")) (EApp (EVar "fromList") (EApp (EVar "toList") (EVar "d"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "d")) (EApp (EVar "fromList") (EApp (EApp (EVar "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EVar "d"))))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EApp (EVar "fromList") (EApp (EVar "toList") (EVar "d")))))))) (EVar "builds"))))
(DTest false "equality of deques of 100000 elements split differently" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "byPushBack")) (EVar "byFromList"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "byFromList")) (EVar "byPushFront"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "byPushBack")) (EApp (EApp (EVar "pushFront") (ELit (LInt 0))) (EApp (EVar "fromList") (ERangeList (ELit (LInt 2)) (EVar "big") true))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "byPushBack")) (EApp (EApp (EVar "pushBack") (ELit (LInt 0))) (EApp (EVar "fromList") (ERangeList (ELit (LInt 1)) (EBinOp "-" (EVar "big") (ELit (LInt 1))) true))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "byPushBack")) (EApp (EVar "fromList") (ERangeList (ELit (LInt 1)) (EBinOp "-" (EVar "big") (ELit (LInt 1))) true)))))))
(DTest false "map, append, debug and display of 100000 elements" (EApp (EVar "expectAll") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "+" (EVar "bigSum") (EVar "big"))) (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "big"))) (EApp (EVar "size") (EBinOp "++" (EVar "d") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "bigSum"))) (EApp (EVar "sum") (EBinOp "++" (EVar "d") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 688904))) (EApp (EVar "stringLength") (EApp (EVar "debug") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 688904))) (EApp (EVar "stringLength") (EApp (EVar "display") (EVar "d"))))))) (EVar "builds"))))
(DTest false "draining 100000 elements from either end" (EApp (EVar "expectAll") (EApp (EApp (EVar "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "drainChecked") (EVar "popFront")) (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 1))) (EVar "big")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EVar "drainChecked") (EVar "popBack")) (ELam ((PVar "x")) (EBinOp "-" (EVar "x") (ELit (LInt 1))))) (EVar "big")) (EVar "big")) (EVar "d"))))) (EVar "builds"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "head" false) (mem "init" false) (mem "last" false) (mem "reverse" false))))
(DUse false (UseGroup ("math") ((mem "floorMod" false))))
(DUse false (UseAlias ("seq") "S"))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("deque") ((mem "Deque" false) (mem "fromList" false) (mem "peekBack" false) (mem "peekFront" false) (mem "popBack" false) (mem "popFront" false) (mem "pushBack" false) (mem "pushFront" false) (mem "size" false))))
(DTypeSig false "opOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "opOf" ((PVar "n")) (EApp (EApp (EVar "floorMod") (EVar "n")) (ELit (LInt 4))))
(DTypeSig false "stepBoth" (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "stepBoth" ((PTuple (PVar "d") (PVar "m")) (PVar "n")) (EMatch (EApp (EVar "opOf") (EVar "n")) (arm (PLit (LInt 0)) () (ETuple (EApp (EApp (EVar "pushBack") (EVar "n")) (EVar "d")) (EBinOp "++" (EVar "m") (EListLit (EVar "n"))))) (arm (PLit (LInt 1)) () (ETuple (EApp (EApp (EVar "pushFront") (EVar "n")) (EVar "d")) (EBinOp "::" (EVar "n") (EVar "m")))) (arm (PLit (LInt 2)) () (EMatch (EApp (EVar "popFront") (EVar "d")) (arm (PCon "None") () (ETuple (EVar "d") (EVar "m"))) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (ETuple (EVar "rest") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "m")))))) (arm PWild () (EMatch (EApp (EVar "popBack") (EVar "d")) (arm (PCon "None") () (ETuple (EVar "d") (EVar "m"))) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (ETuple (EVar "rest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EVar "m")))))))))
(DTypeSig false "pushedBack" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Deque") (TyCon "Int"))))
(DFunDef false "pushedBack" ((PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs")))
(DTypeSig false "pushedFront" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Deque") (TyCon "Int"))))
(DFunDef false "pushedFront" ((PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs")))
(DTypeSig false "build" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "build" ((PVar "ops")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "stepBoth")) (ETuple (EApp (EVar "fromList") (EListLit)) (EListLit))) (EVar "ops")))
(DTypeSig false "agrees" (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "agrees" ((PTuple (PVar "d") (PVar "m"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "toList") (EVar "d")) (EVar "m")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EMethodRef "length") (EVar "m")))) (EBinOp "==" (EApp (EVar "peekFront") (EVar "d")) (EApp (EVar "head") (EVar "m")))) (EBinOp "==" (EApp (EVar "peekBack") (EVar "d")) (EApp (EVar "last") (EVar "m")))) (EBinOp "==" (EApp (EMethodRef "isEmpty") (EVar "d")) (EApp (EMethodRef "isEmpty") (EVar "m")))))
(DTypeSig false "agreesAtEveryStep" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "agreesAtEveryStep" ((PVar "ops")) (ELetGroup ((lgb "go" (clause ((PVar "state") (PList)) (EApp (EVar "agrees") (EVar "state"))) (clause ((PVar "state") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "stepBoth") (EVar "state")) (EVar "n"))) (DoExpr (EBinOp "&&" (EApp (EVar "agrees") (EVar "next")) (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ETuple (EApp (EVar "fromList") (EListLit)) (EListLit))) (EVar "ops"))))
(DTest false "the empty deque has no ends" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectNone") (EApp (EVar "peekFront") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EVar "peekBack") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popFront") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int")))))) (EApp (EVar "expectNone") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popBack") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectTrue") (EApp (EMethodRef "isEmpty") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))))))
(DTest false "a queue pops in the order it was pushed" (EBlock (DoLet false false (PVar "d") (EApp (EVar "pushedBack") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popFront") (EVar "d")))))))
(DTest false "a stack pops in the reverse of the order it was pushed" (EBlock (DoLet false false (PVar "d") (EApp (EVar "pushedBack") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popBack") (EVar "d")))))))
(DTest false "popping from the back of a deque built only at the front" (EBlock (DoLet false false (PVar "d") (EApp (EVar "pushedFront") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EMethodRef "toList") (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popBack") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EMethodRef "toList") (EVar "snd"))) (EApp (EVar "popBack") (EVar "d")))))))))
(DTest false "popping an old version again gives the same answer" (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EMethodRef "toList") (EVar "snd"))) (EApp (EVar "popFront") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EMethodRef "toList") (EVar "snd"))) (EApp (EVar "popFront") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EMethodRef "toList") (EVar "snd"))) (EApp (EVar "popBack") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)))) (EApp (EMethodRef "toList") (EVar "d"))))))))
(DTest false "fold and foldRight both walk front to back" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "pushFront") (ELit (LInt 1))) (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "d"))))))))
(DTest false "map applies the function front to back" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "pushFront") (ELit (LInt 1))) (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))) (DoLet false false (PVar "mapped") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 10))))))) (EVar "d"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EUnOp "!" (EVar "seen"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)))) (EApp (EMethodRef "toList") (EVar "mapped"))))))))
(DTest false "debug and display render fromList and the elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [1, 2]"))) (EApp (EMethodRef "debug") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [\"a\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [a, b]"))) (EApp (EMethodRef "display") (EApp (EVar "fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList []"))) (EApp (EMethodRef "debug") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))))))
(DTypeSig false "drain" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "drain" ((PVar "k") (PVar "fromBack") (PVar "d")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EListLit) (EMatch (EIf (EVar "fromBack") (EApp (EVar "popBack") (EVar "d")) (EApp (EVar "popFront") (EVar "d"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "drain") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "not") (EVar "fromBack"))) (EVar "rest")))))))
(DTypeSig false "alternate" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "alternate" ((PVar "fromBack") (PVar "xs")) (EMatch (EIf (EVar "fromBack") (EApp (EVar "last") (EVar "xs")) (EApp (EVar "head") (EVar "xs"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "x")) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "alternate") (EApp (EVar "not") (EVar "fromBack"))) (EIf (EVar "fromBack") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EVar "xs"))) (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "xs"))))))))
(DTest false "alternating popBack and popFront over a thousand elements matches the list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 1000)) true)) (DoLet false false (PVar "popped") (EApp (EApp (EApp (EVar "drain") (ELit (LInt 1000))) (EVar "True")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EMethodRef "length") (EVar "popped"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "alternate") (EVar "True")) (EVar "xs"))) (EVar "popped")))))))
(DTypeSig false "drainAll" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "drainAll" ((PVar "fromBack") (PVar "d")) (EMatch (EIf (EVar "fromBack") (EApp (EVar "popBack") (EVar "d")) (EApp (EVar "popFront") (EVar "d"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "drainAll") (EVar "fromBack")) (EVar "rest"))))))
(DTest false "draining a long one-sided build from either end matches the list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 300)) true)) (DoLet false false (PVar "atBack") (EApp (EVar "pushedBack") (EVar "xs"))) (DoLet false false (PVar "atFront") (EApp (EVar "pushedFront") (EVar "xs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "xs")) (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atBack"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (EVar "xs"))) (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atBack"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (EVar "xs"))) (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atFront"))) (EApp (EApp (EVar "expectEqual") (EVar "xs")) (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atFront"))))))))
(DProp false "a sequence of pushes and pops agrees with the list model at every step" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "agreesAtEveryStep") (EVar "ops")))
(DProp false "pushBack agrees with appending to a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "d")) (EBinOp "++" (EVar "m") (EListLit (EVar "x"))))))))
(DProp false "pushFront agrees with consing onto a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "d")) (EBinOp "::" (EVar "x") (EVar "m")))))))
(DProp false "popFront agrees with the head and tail of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EMatch (EApp (EVar "popFront") (EVar "d")) (arm (PCon "None") () (EApp (EMethodRef "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "head") (EVar "m"))) (EApp (EVar "agrees") (ETuple (EVar "rest") (EApp (EApp (EVar "drop") (ELit (LInt 1))) (EVar "m"))))))))))
(DProp false "popBack agrees with the last and init of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EMatch (EApp (EVar "popBack") (EVar "d")) (arm (PCon "None") () (EApp (EMethodRef "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "last") (EVar "m"))) (EApp (EVar "agrees") (ETuple (EVar "rest") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "init") (EVar "m")))))))))))
(DProp false "peekFront and peekBack agree with the ends of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "peekFront") (EVar "d")) (EApp (EVar "head") (EVar "m"))) (EBinOp "==" (EApp (EVar "peekBack") (EVar "d")) (EApp (EVar "last") (EVar "m")))))))
(DProp false "size is the length of the elements" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") PWild) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EMethodRef "length") (EApp (EMethodRef "toList") (EVar "d")))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "d")) (EApp (EVar "size") (EVar "d")))))))
(DProp false "fromList keeps the elements in order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "toList") (EVar "d")) (EVar "xs")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EMethodRef "length") (EVar "xs")))))))
(DProp false "a deque equals the deque of its elements however it was built" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "==" (EVar "d") (EApp (EVar "fromList") (EVar "m"))))))
(DProp false "pushes at the back, pushes at the front and fromList build equal deques" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "atBack") (EApp (EVar "pushedBack") (EVar "xs"))) (DoLet false false (PVar "atFront") (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "atBack") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "==" (EVar "atFront") (EApp (EVar "fromList") (EVar "xs")))) (EBinOp "==" (EVar "atBack") (EVar "atFront"))))))
(DProp false "deques with different elements are not equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBinOp "/=" (EApp (EVar "fromList") (EVar "xs")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "map agrees with mapping over a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "d"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "m"))))))
(DProp false "fold and foldRight agree with the list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "d")) (EVar "m")) (EBinOp "==" (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "d")) (EVar "m"))))))
(DProp false "append is associative" ((pp "a" (TyApp (TyCon "List") (TyCon "Int"))) (pp "b" (TyApp (TyCon "List") (TyCon "Int"))) (pp "c" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "da") PWild) (EApp (EVar "build") (EVar "a"))) (DoLet false false (PTuple (PVar "db") PWild) (EApp (EVar "build") (EVar "b"))) (DoLet false false (PTuple (PVar "dc") PWild) (EApp (EVar "build") (EVar "c"))) (DoExpr (EBinOp "==" (EBinOp "++" (EBinOp "++" (EVar "da") (EVar "db")) (EVar "dc")) (EBinOp "++" (EVar "da") (EBinOp "++" (EVar "db") (EVar "dc")))))))
(DProp false "append puts the first deque's elements before the second's" ((pp "a" (TyApp (TyCon "List") (TyCon "Int"))) (pp "b" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "da") (PVar "ma")) (EApp (EVar "build") (EVar "a"))) (DoLet false false (PTuple (PVar "db") (PVar "mb")) (EApp (EVar "build") (EVar "b"))) (DoExpr (EApp (EVar "agrees") (ETuple (EBinOp "++" (EVar "da") (EVar "db")) (EBinOp "++" (EVar "ma") (EVar "mb")))))))
(DProp false "empty is an identity for append" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") PWild) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EBinOp "++" (EMethodRef "empty") (EVar "d")) (EVar "d")) (EBinOp "==" (EBinOp "++" (EVar "d") (EMethodRef "empty")) (EVar "d"))))))
(DProp false "debug and display render the elements as fromList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "debug") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "xs")))) (ELit (LString "")))) (EBinOp "==" (EApp (EMethodRef "display") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "xs")))) (ELit (LString ""))))))
(DProp false "draining a deque from either end reads the list in either direction" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "atBack") (EApp (EVar "pushedBack") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atBack")) (EVar "xs")) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atBack")) (EApp (EVar "reverse") (EVar "xs")))) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "False")) (EApp (EVar "fromList") (EVar "xs"))) (EVar "xs"))) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "True")) (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "reverse") (EVar "xs")))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "bigSum" (TyCon "Int"))
(DFunDef false "bigSum" () (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2))))
(DTypeSig false "byPushBack" (TyApp (TyCon "Deque") (TyCon "Int")))
(DFunDef false "byPushBack" () (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EApp (EApp (EVar "S.range") (ELit (LInt 1))) (EBinOp "+" (EVar "big") (ELit (LInt 1))))))
(DTypeSig false "byFromList" (TyApp (TyCon "Deque") (TyCon "Int")))
(DFunDef false "byFromList" () (EApp (EVar "fromList") (ERangeList (ELit (LInt 1)) (EVar "big") true)))
(DTypeSig false "byPushFront" (TyApp (TyCon "Deque") (TyCon "Int")))
(DFunDef false "byPushFront" () (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EBinOp "-" (EBinOp "+" (EVar "big") (ELit (LInt 1))) (EVar "x"))) (EVar "acc")))) (EMethodRef "empty")) (EApp (EApp (EVar "S.range") (ELit (LInt 1))) (EBinOp "+" (EVar "big") (ELit (LInt 1))))))
(DTypeSig false "builds" (TyApp (TyCon "List") (TyApp (TyCon "Deque") (TyCon "Int"))))
(DFunDef false "builds" () (EListLit (EVar "byPushBack") (EVar "byFromList") (EVar "byPushFront")))
(DTypeSig false "orderStep" (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyApp (TyCon "Option") (TyCon "Int"))))))
(DFunDef false "orderStep" ((PTuple (PVar "prev") (PVar "bad")) (PVar "x")) (EMatch (EVar "bad") (arm (PCon "Some" PWild) () (ETuple (EVar "x") (EVar "bad"))) (arm (PCon "None") () (ETuple (EVar "x") (EIf (EBinOp "==" (EVar "x") (EBinOp "+" (EVar "prev") (ELit (LInt 1)))) (EVar "None") (EApp (EVar "Some") (EVar "x")))))))
(DTypeSig false "sameness" (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyCon "String"))))
(DFunDef false "sameness" ((PVar "a") (PVar "b")) (EIf (EBinOp "==" (EVar "a") (EVar "b")) (ELit (LString "equal")) (ELit (LString "different"))))
(DTypeSig false "drainChecked" (TyFun (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "Deque") (TyCon "Int"))))) (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyCon "Expectation")))))))
(DFunDef false "drainChecked" ((PVar "pop") (PVar "next") (PVar "first") (PVar "n") (PVar "d0")) (EMatch (EApp (EApp (EApp (EVar "S.fold") (ELam ((PVar "st") PWild) (EApp (EApp (EApp (EVar "drainStep") (EVar "pop")) (EVar "next")) (EVar "st")))) (ETuple (EVar "d0") (EVar "None") (EVar "first") (ELit (LInt 0)))) (EApp (EApp (EVar "S.range") (ELit (LInt 0))) (EVar "n"))) (arm (PTuple (PVar "d") (PVar "bad") PWild (PVar "popped")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "None")) (EVar "bad")) (EApp (EApp (EVar "expectEqual") (EVar "n")) (EVar "popped")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EVar "d"))) (EApp (EVar "expectNone") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "pop") (EVar "d")))))))))
(DTypeSig false "drainStep" (TyFun (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyApp (TyCon "Deque") (TyCon "Int"))))) (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Int") (TyCon "Int")) (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "drainStep" ((PVar "pop") (PVar "next") (PTuple (PVar "d") (PVar "bad") (PVar "want") (PVar "popped"))) (EMatch (EApp (EVar "pop") (EVar "d")) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBlock (DoLet false false (PVar "miss") (EMatch (EVar "bad") (arm (PCon "Some" PWild) () (EVar "bad")) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "x") (EVar "want")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "want") (EVar "x"))))))) (DoExpr (ETuple (EVar "rest") (EVar "miss") (EApp (EVar "next") (EVar "want")) (EBinOp "+" (EVar "popped") (ELit (LInt 1))))))) (arm (PCon "None") () (ETuple (EVar "d") (EVar "bad") (EVar "want") (EVar "popped")))))
(DTest false "fold, foldRight, sum and length over 100000 elements" (EApp (EVar "expectAll") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "+" (EVar "$sec$a") (EVar "$sec$b")))) (ELit (LInt 0))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") PWild) (EVar "x"))) (ELit (LInt 0))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EApp (EApp (EMethodRef "fold") (ELam (PWild (PVar "x")) (EVar "x"))) (ELit (LInt 0))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EApp (EDictApp "sum") (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EMethodRef "length") (EVar "d"))) (EApp (EVar "expectFalse") (EApp (EMethodRef "isEmpty") (EVar "d"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "big") (EVar "None"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "orderStep")) (ETuple (ELit (LInt 0)) (EVar "None"))) (EVar "d")))))) (EVar "builds"))))
(DTest false "find, any, all and elem stop early over 100000 elements" (EApp (EVar "expectAll") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1))))) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EBinOp "+" (EBinOp "/" (EVar "big") (ELit (LInt 2))) (ELit (LInt 1)))))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EVar "big"))) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "big")))) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EApp (EDictApp "find") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (EVar "big")))) (EVar "d"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "big")))) (EVar "d"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp ">" (EVar "$sec$s") (ELit (LInt 0))))) (EVar "d"))) (EApp (EVar "expectFalse") (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (EVar "big")))) (EVar "d"))) (EApp (EVar "expectTrue") (EApp (EApp (EDictApp "elem") (EVar "big")) (EVar "d")))))) (EVar "builds"))))
(DTest false "toList, foldMap and fromList round-trip 100000 elements" (EApp (EVar "expectAll") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "d")) (EApp (EVar "fromList") (EApp (EMethodRef "toList") (EVar "d"))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "d")) (EApp (EVar "fromList") (EApp (EApp (EMethodRef "foldMap") (ELam ((PVar "x")) (EListLit (EVar "x")))) (EVar "d"))))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "size") (EApp (EVar "fromList") (EApp (EMethodRef "toList") (EVar "d")))))))) (EVar "builds"))))
(DTest false "equality of deques of 100000 elements split differently" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "byPushBack")) (EVar "byFromList"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "equal"))) (EApp (EApp (EVar "sameness") (EVar "byFromList")) (EVar "byPushFront"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "byPushBack")) (EApp (EApp (EVar "pushFront") (ELit (LInt 0))) (EApp (EVar "fromList") (ERangeList (ELit (LInt 2)) (EVar "big") true))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "byPushBack")) (EApp (EApp (EVar "pushBack") (ELit (LInt 0))) (EApp (EVar "fromList") (ERangeList (ELit (LInt 1)) (EBinOp "-" (EVar "big") (ELit (LInt 1))) true))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "different"))) (EApp (EApp (EVar "sameness") (EVar "byPushBack")) (EApp (EVar "fromList") (ERangeList (ELit (LInt 1)) (EBinOp "-" (EVar "big") (ELit (LInt 1))) true)))))))
(DTest false "map, append, debug and display of 100000 elements" (EApp (EVar "expectAll") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "+" (EVar "bigSum") (EVar "big"))) (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "big"))) (EApp (EVar "size") (EBinOp "++" (EVar "d") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EBinOp "*" (ELit (LInt 2)) (EVar "bigSum"))) (EApp (EDictApp "sum") (EBinOp "++" (EVar "d") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 688904))) (EApp (EVar "stringLength") (EApp (EMethodRef "debug") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 688904))) (EApp (EVar "stringLength") (EApp (EMethodRef "display") (EVar "d"))))))) (EVar "builds"))))
(DTest false "draining 100000 elements from either end" (EApp (EVar "expectAll") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "d")) (EListLit (EApp (EApp (EApp (EApp (EApp (EVar "drainChecked") (EVar "popFront")) (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (ELit (LInt 1))) (EVar "big")) (EVar "d")) (EApp (EApp (EApp (EApp (EApp (EVar "drainChecked") (EVar "popBack")) (ELam ((PVar "x")) (EBinOp "-" (EVar "x") (ELit (LInt 1))))) (EVar "big")) (EVar "big")) (EVar "d"))))) (EVar "builds"))))
