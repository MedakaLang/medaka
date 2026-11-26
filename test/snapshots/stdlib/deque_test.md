# META
source_lines=264
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/deque.mdk`.
--
-- Every operation is checked against a plain list, which is the reference
-- reading of a deque: the front is the head and the back is the last
-- element. A generated list of integers drives both through the same
-- pushes and pops, so the deque reaches many internal splits.
--
-- A `prop` compares deques with `eq`, not `==`: under the eval engine a
-- prop's `==` on a type with its own `Eq` compares the structure, so two
-- equal deques with different splits would fail there.

import list.{head, init, last, reverse}
import test.{expectAll, expectEqual, expectNone, expectTrue}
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
opOf n = (n % 4 + 4) % 4

-- Apply one operation to the deque and to the list model.
stepBoth : (Deque Int, List Int) -> Int -> (Deque Int, List Int)
stepBoth (d, m) n = match opOf n
  0 => (pushBack n d, m ++ [n])
  1 => (pushFront n d, n :: m)
  2 => match popFront d
    None => (d, m)
    Some (_, rest) => (rest, drop1 m)
  _ => match popBack d
    None => (d, m)
    Some (_, rest) => (rest, dropLast m)

drop1 : List Int -> List Int
drop1 [] = []
drop1 (_ :: xs) = xs

dropLast : List Int -> List Int
dropLast xs = match init xs
  None => []
  Some ys => ys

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
  let d = fold (acc x => pushBack x acc) empty [1, 2, 3, 4, 5]
  expectEqual (Some 1) (map fst (popFront d))

test "a stack pops in the reverse of the order it was pushed" =
  let d = fold (acc x => pushBack x acc) empty [1, 2, 3, 4, 5]
  expectEqual (Some 5) (map fst (popBack d))

test "popping from the back of a deque built only at the front" =
  let d = fold (acc x => pushFront x acc) empty [1, 2, 3, 4, 5]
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
    x :: alternate (not fromBack) (if fromBack then dropLast xs else drop1 xs)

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
  let atBack = fold (acc x => pushBack x acc) empty xs
  let atFront = fold (acc x => pushFront x acc) empty xs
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
    Some (x, rest) => Some x == head m && agrees (rest, drop1 m)

prop "popBack agrees with the last and init of a list" (ops : List Int) =
  let (d, m) = build ops
  match popBack d
    None => isEmpty m
    Some (x, rest) => Some x == last m && agrees (rest, dropLast m)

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
  eq d (fromList m)

prop "pushes at the back, pushes at the front and fromList build equal deques" (xs : List Int) =
  let atBack = fold (acc x => pushBack x acc) empty xs
  let atFront = foldRight (x acc => pushFront x acc) empty xs
  eq atBack (fromList xs) && eq atFront (fromList xs) && eq atBack atFront

prop "deques with different elements are not equal" (xs : List Int) (x : Int) =
  not (eq (fromList xs) (pushBack x (fromList xs)))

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
  eq (append (append da db) dc) (append da (append db dc))

prop "append puts the first deque's elements before the second's" (a : List Int) (b : List Int) =
  let (da, ma) = build a
  let (db, mb) = build b
  agrees (append da db, ma ++ mb)

prop "empty is an identity for append" (ops : List Int) =
  let (d, _) = build ops
  eq (append empty d) d && eq (append d empty) d

prop "debug and display render the elements as fromList" (xs : List Int) =
  debug (fromList xs) == "fromList \{debug xs}"
    && display (fromList xs) == "fromList \{display xs}"

prop "draining a deque from either end reads the list in either direction" (xs : List Int) =
  let atBack = fold (acc x => pushBack x acc) empty xs
  drainAll False atBack == xs
    && drainAll True atBack == reverse xs
    && drainAll False (fromList xs) == xs
    && drainAll True (fromList xs) == reverse xs
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "init" false) (mem "last" false) (mem "reverse" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("deque") ((mem "Deque" false) (mem "fromList" false) (mem "peekBack" false) (mem "peekFront" false) (mem "popBack" false) (mem "popFront" false) (mem "pushBack" false) (mem "pushFront" false) (mem "size" false))))
(DTypeSig false "opOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "opOf" ((PVar "n")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (ELit (LInt 4))) (ELit (LInt 4))) (ELit (LInt 4))))
(DTypeSig false "stepBoth" (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "stepBoth" ((PTuple (PVar "d") (PVar "m")) (PVar "n")) (EMatch (EApp (EVar "opOf") (EVar "n")) (arm (PLit (LInt 0)) () (ETuple (EApp (EApp (EVar "pushBack") (EVar "n")) (EVar "d")) (EBinOp "++" (EVar "m") (EListLit (EVar "n"))))) (arm (PLit (LInt 1)) () (ETuple (EApp (EApp (EVar "pushFront") (EVar "n")) (EVar "d")) (EBinOp "::" (EVar "n") (EVar "m")))) (arm (PLit (LInt 2)) () (EMatch (EApp (EVar "popFront") (EVar "d")) (arm (PCon "None") () (ETuple (EVar "d") (EVar "m"))) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (ETuple (EVar "rest") (EApp (EVar "drop1") (EVar "m")))))) (arm PWild () (EMatch (EApp (EVar "popBack") (EVar "d")) (arm (PCon "None") () (ETuple (EVar "d") (EVar "m"))) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (ETuple (EVar "rest") (EApp (EVar "dropLast") (EVar "m"))))))))
(DTypeSig false "drop1" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "drop1" ((PList)) (EListLit))
(DFunDef false "drop1" ((PCons PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig false "dropLast" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "dropLast" ((PVar "xs")) (EMatch (EApp (EVar "init") (EVar "xs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "ys")) () (EVar "ys"))))
(DTypeSig false "build" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "build" ((PVar "ops")) (EApp (EApp (EApp (EVar "fold") (EVar "stepBoth")) (ETuple (EApp (EVar "fromList") (EListLit)) (EListLit))) (EVar "ops")))
(DTypeSig false "agrees" (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "agrees" ((PTuple (PVar "d") (PVar "m"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "toList") (EVar "d")) (EVar "m")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EVar "length") (EVar "m")))) (EBinOp "==" (EApp (EVar "peekFront") (EVar "d")) (EApp (EVar "head") (EVar "m")))) (EBinOp "==" (EApp (EVar "peekBack") (EVar "d")) (EApp (EVar "last") (EVar "m")))) (EBinOp "==" (EApp (EVar "isEmpty") (EVar "d")) (EApp (EVar "isEmpty") (EVar "m")))))
(DTypeSig false "agreesAtEveryStep" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "agreesAtEveryStep" ((PVar "ops")) (ELetGroup ((lgb "go" (clause ((PVar "state") (PList)) (EApp (EVar "agrees") (EVar "state"))) (clause ((PVar "state") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "stepBoth") (EVar "state")) (EVar "n"))) (DoExpr (EBinOp "&&" (EApp (EVar "agrees") (EVar "next")) (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ETuple (EApp (EVar "fromList") (EListLit)) (EListLit))) (EVar "ops"))))
(DTest false "the empty deque has no ends" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectNone") (EApp (EVar "peekFront") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EVar "peekBack") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popFront") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int")))))) (EApp (EVar "expectNone") (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popBack") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectTrue") (EApp (EVar "isEmpty") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))))))
(DTest false "a queue pops in the order it was pushed" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popFront") (EVar "d")))))))
(DTest false "a stack pops in the reverse of the order it was pushed" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popBack") (EVar "d")))))))
(DTest false "popping from the back of a deque built only at the front" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EVar "toList") (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EVar "map") (EVar "fst")) (EApp (EVar "popBack") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "toList") (EVar "snd"))) (EApp (EVar "popBack") (EVar "d")))))))))
(DTest false "popping an old version again gives the same answer" (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "toList") (EVar "snd"))) (EApp (EVar "popFront") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "toList") (EVar "snd"))) (EApp (EVar "popFront") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EApp (EVar "map") (EBinOp "<<" (EVar "toList") (EVar "snd"))) (EApp (EVar "popBack") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)))) (EApp (EVar "toList") (EVar "d"))))))))
(DTest false "fold and foldRight both walk front to back" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "pushFront") (ELit (LInt 1))) (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "d"))))))))
(DTest false "map applies the function front to back" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "pushFront") (ELit (LInt 1))) (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))) (DoLet false false (PVar "mapped") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 10))))))) (EVar "d"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EUnOp "!" (EVar "seen"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)))) (EApp (EVar "toList") (EVar "mapped"))))))))
(DTest false "debug and display render fromList and the elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [1, 2]"))) (EApp (EVar "debug") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [\"a\", \"b\"]"))) (EApp (EVar "debug") (EApp (EVar "fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [a, b]"))) (EApp (EVar "display") (EApp (EVar "fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList []"))) (EApp (EVar "debug") (EAnnot (EVar "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))))))
(DTypeSig false "drain" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "drain" ((PVar "k") (PVar "fromBack") (PVar "d")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EListLit) (EMatch (EIf (EVar "fromBack") (EApp (EVar "popBack") (EVar "d")) (EApp (EVar "popFront") (EVar "d"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "drain") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "not") (EVar "fromBack"))) (EVar "rest")))))))
(DTypeSig false "alternate" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "alternate" ((PVar "fromBack") (PVar "xs")) (EMatch (EIf (EVar "fromBack") (EApp (EVar "last") (EVar "xs")) (EApp (EVar "head") (EVar "xs"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "x")) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "alternate") (EApp (EVar "not") (EVar "fromBack"))) (EIf (EVar "fromBack") (EApp (EVar "dropLast") (EVar "xs")) (EApp (EVar "drop1") (EVar "xs"))))))))
(DTest false "alternating popBack and popFront over a thousand elements matches the list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 1000)) true)) (DoLet false false (PVar "popped") (EApp (EApp (EApp (EVar "drain") (ELit (LInt 1000))) (EVar "True")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EVar "length") (EVar "popped"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "alternate") (EVar "True")) (EVar "xs"))) (EVar "popped")))))))
(DTypeSig false "drainAll" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "drainAll" ((PVar "fromBack") (PVar "d")) (EMatch (EIf (EVar "fromBack") (EApp (EVar "popBack") (EVar "d")) (EApp (EVar "popFront") (EVar "d"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "drainAll") (EVar "fromBack")) (EVar "rest"))))))
(DTest false "draining a long one-sided build from either end matches the list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 300)) true)) (DoLet false false (PVar "atBack") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs"))) (DoLet false false (PVar "atFront") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "xs")) (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atBack"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (EVar "xs"))) (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atBack"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (EVar "xs"))) (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atFront"))) (EApp (EApp (EVar "expectEqual") (EVar "xs")) (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atFront"))))))))
(DProp false "a sequence of pushes and pops agrees with the list model at every step" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "agreesAtEveryStep") (EVar "ops")))
(DProp false "pushBack agrees with appending to a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "d")) (EBinOp "++" (EVar "m") (EListLit (EVar "x"))))))))
(DProp false "pushFront agrees with consing onto a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "d")) (EBinOp "::" (EVar "x") (EVar "m")))))))
(DProp false "popFront agrees with the head and tail of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EMatch (EApp (EVar "popFront") (EVar "d")) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "head") (EVar "m"))) (EApp (EVar "agrees") (ETuple (EVar "rest") (EApp (EVar "drop1") (EVar "m"))))))))))
(DProp false "popBack agrees with the last and init of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EMatch (EApp (EVar "popBack") (EVar "d")) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "last") (EVar "m"))) (EApp (EVar "agrees") (ETuple (EVar "rest") (EApp (EVar "dropLast") (EVar "m"))))))))))
(DProp false "peekFront and peekBack agree with the ends of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "peekFront") (EVar "d")) (EApp (EVar "head") (EVar "m"))) (EBinOp "==" (EApp (EVar "peekBack") (EVar "d")) (EApp (EVar "last") (EVar "m")))))))
(DProp false "size is the length of the elements" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") PWild) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EVar "length") (EApp (EVar "toList") (EVar "d")))) (EBinOp "==" (EApp (EVar "length") (EVar "d")) (EApp (EVar "size") (EVar "d")))))))
(DProp false "fromList keeps the elements in order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "toList") (EVar "d")) (EVar "xs")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EVar "length") (EVar "xs")))))))
(DProp false "a deque equals the deque of its elements however it was built" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EApp (EVar "eq") (EVar "d")) (EApp (EVar "fromList") (EVar "m"))))))
(DProp false "pushes at the back, pushes at the front and fromList build equal deques" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "atBack") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs"))) (DoLet false false (PVar "atFront") (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "eq") (EVar "atBack")) (EApp (EVar "fromList") (EVar "xs"))) (EApp (EApp (EVar "eq") (EVar "atFront")) (EApp (EVar "fromList") (EVar "xs")))) (EApp (EApp (EVar "eq") (EVar "atBack")) (EVar "atFront"))))))
(DProp false "deques with different elements are not equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EApp (EVar "not") (EApp (EApp (EVar "eq") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EApp (EVar "pushBack") (EVar "x")) (EApp (EVar "fromList") (EVar "xs"))))))
(DProp false "map agrees with mapping over a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "==" (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "d"))) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "m"))))))
(DProp false "fold and foldRight agree with the list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "d")) (EVar "m")) (EBinOp "==" (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "d")) (EVar "m"))))))
(DProp false "append is associative" ((pp "a" (TyApp (TyCon "List") (TyCon "Int"))) (pp "b" (TyApp (TyCon "List") (TyCon "Int"))) (pp "c" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "da") PWild) (EApp (EVar "build") (EVar "a"))) (DoLet false false (PTuple (PVar "db") PWild) (EApp (EVar "build") (EVar "b"))) (DoLet false false (PTuple (PVar "dc") PWild) (EApp (EVar "build") (EVar "c"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "append") (EApp (EApp (EVar "append") (EVar "da")) (EVar "db"))) (EVar "dc"))) (EApp (EApp (EVar "append") (EVar "da")) (EApp (EApp (EVar "append") (EVar "db")) (EVar "dc")))))))
(DProp false "append puts the first deque's elements before the second's" ((pp "a" (TyApp (TyCon "List") (TyCon "Int"))) (pp "b" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "da") (PVar "ma")) (EApp (EVar "build") (EVar "a"))) (DoLet false false (PTuple (PVar "db") (PVar "mb")) (EApp (EVar "build") (EVar "b"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "append") (EVar "da")) (EVar "db")) (EBinOp "++" (EVar "ma") (EVar "mb")))))))
(DProp false "empty is an identity for append" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") PWild) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EApp (EVar "append") (EVar "empty")) (EVar "d"))) (EVar "d")) (EApp (EApp (EVar "eq") (EApp (EApp (EVar "append") (EVar "d")) (EVar "empty"))) (EVar "d"))))))
(DProp false "debug and display render the elements as fromList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "debug") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EVar "xs")))) (ELit (LString "")))) (EBinOp "==" (EApp (EVar "display") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EVar "xs")))) (ELit (LString ""))))))
(DProp false "draining a deque from either end reads the list in either direction" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "atBack") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atBack")) (EVar "xs")) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atBack")) (EApp (EVar "reverse") (EVar "xs")))) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "False")) (EApp (EVar "fromList") (EVar "xs"))) (EVar "xs"))) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "True")) (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "reverse") (EVar "xs")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "init" false) (mem "last" false) (mem "reverse" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectTrue" false))))
(DUse false (UseGroup ("deque") ((mem "Deque" false) (mem "fromList" false) (mem "peekBack" false) (mem "peekFront" false) (mem "popBack" false) (mem "popFront" false) (mem "pushBack" false) (mem "pushFront" false) (mem "size" false))))
(DTypeSig false "opOf" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "opOf" ((PVar "n")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "n") (ELit (LInt 4))) (ELit (LInt 4))) (ELit (LInt 4))))
(DTypeSig false "stepBoth" (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "stepBoth" ((PTuple (PVar "d") (PVar "m")) (PVar "n")) (EMatch (EApp (EVar "opOf") (EVar "n")) (arm (PLit (LInt 0)) () (ETuple (EApp (EApp (EVar "pushBack") (EVar "n")) (EVar "d")) (EBinOp "++" (EVar "m") (EListLit (EVar "n"))))) (arm (PLit (LInt 1)) () (ETuple (EApp (EApp (EVar "pushFront") (EVar "n")) (EVar "d")) (EBinOp "::" (EVar "n") (EVar "m")))) (arm (PLit (LInt 2)) () (EMatch (EApp (EVar "popFront") (EVar "d")) (arm (PCon "None") () (ETuple (EVar "d") (EVar "m"))) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (ETuple (EVar "rest") (EApp (EVar "drop1") (EVar "m")))))) (arm PWild () (EMatch (EApp (EVar "popBack") (EVar "d")) (arm (PCon "None") () (ETuple (EVar "d") (EVar "m"))) (arm (PCon "Some" (PTuple PWild (PVar "rest"))) () (ETuple (EVar "rest") (EApp (EVar "dropLast") (EVar "m"))))))))
(DTypeSig false "drop1" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "drop1" ((PList)) (EListLit))
(DFunDef false "drop1" ((PCons PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig false "dropLast" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))
(DFunDef false "dropLast" ((PVar "xs")) (EMatch (EApp (EVar "init") (EVar "xs")) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "ys")) () (EVar "ys"))))
(DTypeSig false "build" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "build" ((PVar "ops")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "stepBoth")) (ETuple (EApp (EVar "fromList") (EListLit)) (EListLit))) (EVar "ops")))
(DTypeSig false "agrees" (TyFun (TyTuple (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyCon "Bool")))
(DFunDef false "agrees" ((PTuple (PVar "d") (PVar "m"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "toList") (EVar "d")) (EVar "m")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EMethodRef "length") (EVar "m")))) (EBinOp "==" (EApp (EVar "peekFront") (EVar "d")) (EApp (EVar "head") (EVar "m")))) (EBinOp "==" (EApp (EVar "peekBack") (EVar "d")) (EApp (EVar "last") (EVar "m")))) (EBinOp "==" (EApp (EMethodRef "isEmpty") (EVar "d")) (EApp (EMethodRef "isEmpty") (EVar "m")))))
(DTypeSig false "agreesAtEveryStep" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "Bool")))
(DFunDef false "agreesAtEveryStep" ((PVar "ops")) (ELetGroup ((lgb "go" (clause ((PVar "state") (PList)) (EApp (EVar "agrees") (EVar "state"))) (clause ((PVar "state") (PCons (PVar "n") (PVar "rest"))) (EBlock (DoLet false false (PVar "next") (EApp (EApp (EVar "stepBoth") (EVar "state")) (EVar "n"))) (DoExpr (EBinOp "&&" (EApp (EVar "agrees") (EVar "next")) (EApp (EApp (EVar "go") (EVar "next")) (EVar "rest")))))))) (EApp (EApp (EVar "go") (ETuple (EApp (EVar "fromList") (EListLit)) (EListLit))) (EVar "ops"))))
(DTest false "the empty deque has no ends" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectNone") (EApp (EVar "peekFront") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EVar "peekBack") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectNone") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popFront") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int")))))) (EApp (EVar "expectNone") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popBack") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int")))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))) (EApp (EVar "expectTrue") (EApp (EMethodRef "isEmpty") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))))))
(DTest false "a queue pops in the order it was pushed" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popFront") (EVar "d")))))))
(DTest false "a stack pops in the reverse of the order it was pushed" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 5)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popBack") (EVar "d")))))))
(DTest false "popping from the back of a deque built only at the front" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EMethodRef "toList") (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 1)))) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EApp (EVar "popBack") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 5)) (ELit (LInt 4)) (ELit (LInt 3)) (ELit (LInt 2))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EMethodRef "toList") (EVar "snd"))) (EApp (EVar "popBack") (EVar "d")))))))))
(DTest false "popping an old version again gives the same answer" (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EMethodRef "toList") (EVar "snd"))) (EApp (EVar "popFront") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EMethodRef "toList") (EVar "snd"))) (EApp (EVar "popFront") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5))))) (EApp (EApp (EMethodRef "map") (EBinOp "<<" (EMethodRef "toList") (EVar "snd"))) (EApp (EVar "popBack") (EVar "d")))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6)))) (EApp (EMethodRef "toList") (EVar "d"))))))))
(DTest false "fold and foldRight both walk front to back" (EBlock (DoLet false false (PVar "d") (EApp (EApp (EVar "pushFront") (ELit (LInt 1))) (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "d"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "d"))))))))
(DTest false "map applies the function front to back" (EBlock (DoLet false false (PVar "seen") (EApp (EVar "Ref") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (DoLet false false (PVar "d") (EApp (EApp (EVar "pushFront") (ELit (LInt 1))) (EApp (EVar "fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3)))))) (DoLet false false (PVar "mapped") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBlock (DoExpr (EApp (EApp (EVar "setRef") (EVar "seen")) (EBinOp "::" (EVar "x") (EUnOp "!" (EVar "seen"))))) (DoExpr (EBinOp "*" (EVar "x") (ELit (LInt 10))))))) (EVar "d"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EUnOp "!" (EVar "seen"))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30)))) (EApp (EMethodRef "toList") (EVar "mapped"))))))))
(DTest false "debug and display render fromList and the elements" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [1, 2]"))) (EApp (EMethodRef "debug") (EApp (EVar "fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [\"a\", \"b\"]"))) (EApp (EMethodRef "debug") (EApp (EVar "fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [a, b]"))) (EApp (EMethodRef "display") (EApp (EVar "fromList") (EListLit (ELit (LString "a")) (ELit (LString "b")))))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList []"))) (EApp (EMethodRef "debug") (EAnnot (EMethodRef "empty") (TyApp (TyCon "Deque") (TyCon "Int"))))))))
(DTypeSig false "drain" (TyFun (TyCon "Int") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))))
(DFunDef false "drain" ((PVar "k") (PVar "fromBack") (PVar "d")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EListLit) (EMatch (EIf (EVar "fromBack") (EApp (EVar "popBack") (EVar "d")) (EApp (EVar "popFront") (EVar "d"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EApp (EVar "drain") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "not") (EVar "fromBack"))) (EVar "rest")))))))
(DTypeSig false "alternate" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "alternate" ((PVar "fromBack") (PVar "xs")) (EMatch (EIf (EVar "fromBack") (EApp (EVar "last") (EVar "xs")) (EApp (EVar "head") (EVar "xs"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PVar "x")) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "alternate") (EApp (EVar "not") (EVar "fromBack"))) (EIf (EVar "fromBack") (EApp (EVar "dropLast") (EVar "xs")) (EApp (EVar "drop1") (EVar "xs"))))))))
(DTest false "alternating popBack and popFront over a thousand elements matches the list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 1000)) true)) (DoLet false false (PVar "popped") (EApp (EApp (EApp (EVar "drain") (ELit (LInt 1000))) (EVar "True")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EMethodRef "length") (EVar "popped"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "alternate") (EVar "True")) (EVar "xs"))) (EVar "popped")))))))
(DTypeSig false "drainAll" (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "Deque") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "drainAll" ((PVar "fromBack") (PVar "d")) (EMatch (EIf (EVar "fromBack") (EApp (EVar "popBack") (EVar "d")) (EApp (EVar "popFront") (EVar "d"))) (arm (PCon "None") () (EListLit)) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "::" (EVar "x") (EApp (EApp (EVar "drainAll") (EVar "fromBack")) (EVar "rest"))))))
(DTest false "draining a long one-sided build from either end matches the list" (EBlock (DoLet false false (PVar "xs") (ERangeList (ELit (LInt 1)) (ELit (LInt 300)) true)) (DoLet false false (PVar "atBack") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs"))) (DoLet false false (PVar "atFront") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "xs")) (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atBack"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (EVar "xs"))) (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atBack"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "reverse") (EVar "xs"))) (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atFront"))) (EApp (EApp (EVar "expectEqual") (EVar "xs")) (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atFront"))))))))
(DProp false "a sequence of pushes and pops agrees with the list model at every step" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "agreesAtEveryStep") (EVar "ops")))
(DProp false "pushBack agrees with appending to a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "d")) (EBinOp "++" (EVar "m") (EListLit (EVar "x"))))))))
(DProp false "pushFront agrees with consing onto a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "d")) (EBinOp "::" (EVar "x") (EVar "m")))))))
(DProp false "popFront agrees with the head and tail of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EMatch (EApp (EVar "popFront") (EVar "d")) (arm (PCon "None") () (EApp (EMethodRef "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "head") (EVar "m"))) (EApp (EVar "agrees") (ETuple (EVar "rest") (EApp (EVar "drop1") (EVar "m"))))))))))
(DProp false "popBack agrees with the last and init of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EMatch (EApp (EVar "popBack") (EVar "d")) (arm (PCon "None") () (EApp (EMethodRef "isEmpty") (EVar "m"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EBinOp "&&" (EBinOp "==" (EApp (EVar "Some") (EVar "x")) (EApp (EVar "last") (EVar "m"))) (EApp (EVar "agrees") (ETuple (EVar "rest") (EApp (EVar "dropLast") (EVar "m"))))))))))
(DProp false "peekFront and peekBack agree with the ends of a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "peekFront") (EVar "d")) (EApp (EVar "head") (EVar "m"))) (EBinOp "==" (EApp (EVar "peekBack") (EVar "d")) (EApp (EVar "last") (EVar "m")))))))
(DProp false "size is the length of the elements" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") PWild) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EMethodRef "length") (EApp (EMethodRef "toList") (EVar "d")))) (EBinOp "==" (EApp (EMethodRef "length") (EVar "d")) (EApp (EVar "size") (EVar "d")))))))
(DProp false "fromList keeps the elements in order" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "d") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "toList") (EVar "d")) (EVar "xs")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (EApp (EMethodRef "length") (EVar "xs")))))))
(DProp false "a deque equals the deque of its elements however it was built" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EVar "d")) (EApp (EVar "fromList") (EVar "m"))))))
(DProp false "pushes at the back, pushes at the front and fromList build equal deques" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "atBack") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs"))) (DoLet false false (PVar "atFront") (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EVar "atBack")) (EApp (EVar "fromList") (EVar "xs"))) (EApp (EApp (EMethodRef "eq") (EVar "atFront")) (EApp (EVar "fromList") (EVar "xs")))) (EApp (EApp (EMethodRef "eq") (EVar "atBack")) (EVar "atFront"))))))
(DProp false "deques with different elements are not equal" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "x" (TyCon "Int"))) (EApp (EVar "not") (EApp (EApp (EMethodRef "eq") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EApp (EVar "pushBack") (EVar "x")) (EApp (EVar "fromList") (EVar "xs"))))))
(DProp false "map agrees with mapping over a list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "==" (EApp (EMethodRef "toList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "d"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EVar "m"))))))
(DProp false "fold and foldRight agree with the list" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") (PVar "m")) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "++" (EVar "acc") (EListLit (EVar "x"))))) (EListLit)) (EVar "d")) (EVar "m")) (EBinOp "==" (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EVar "d")) (EVar "m"))))))
(DProp false "append is associative" ((pp "a" (TyApp (TyCon "List") (TyCon "Int"))) (pp "b" (TyApp (TyCon "List") (TyCon "Int"))) (pp "c" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "da") PWild) (EApp (EVar "build") (EVar "a"))) (DoLet false false (PTuple (PVar "db") PWild) (EApp (EVar "build") (EVar "b"))) (DoLet false false (PTuple (PVar "dc") PWild) (EApp (EVar "build") (EVar "c"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EMethodRef "append") (EApp (EApp (EMethodRef "append") (EVar "da")) (EVar "db"))) (EVar "dc"))) (EApp (EApp (EMethodRef "append") (EVar "da")) (EApp (EApp (EMethodRef "append") (EVar "db")) (EVar "dc")))))))
(DProp false "append puts the first deque's elements before the second's" ((pp "a" (TyApp (TyCon "List") (TyCon "Int"))) (pp "b" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "da") (PVar "ma")) (EApp (EVar "build") (EVar "a"))) (DoLet false false (PTuple (PVar "db") (PVar "mb")) (EApp (EVar "build") (EVar "b"))) (DoExpr (EApp (EVar "agrees") (ETuple (EApp (EApp (EMethodRef "append") (EVar "da")) (EVar "db")) (EBinOp "++" (EVar "ma") (EVar "mb")))))))
(DProp false "empty is an identity for append" ((pp "ops" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "d") PWild) (EApp (EVar "build") (EVar "ops"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EApp (EMethodRef "append") (EMethodRef "empty")) (EVar "d"))) (EVar "d")) (EApp (EApp (EMethodRef "eq") (EApp (EApp (EMethodRef "append") (EVar "d")) (EMethodRef "empty"))) (EVar "d"))))))
(DProp false "debug and display render the elements as fromList" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "debug") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EVar "xs")))) (ELit (LString "")))) (EBinOp "==" (EApp (EMethodRef "display") (EApp (EVar "fromList") (EVar "xs"))) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EVar "xs")))) (ELit (LString ""))))))
(DProp false "draining a deque from either end reads the list in either direction" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "atBack") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EMethodRef "empty")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "False")) (EVar "atBack")) (EVar "xs")) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "True")) (EVar "atBack")) (EApp (EVar "reverse") (EVar "xs")))) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "False")) (EApp (EVar "fromList") (EVar "xs"))) (EVar "xs"))) (EBinOp "==" (EApp (EApp (EVar "drainAll") (EVar "True")) (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "reverse") (EVar "xs")))))))
