# META
source_lines=194
stages=DESUGAR,MARK
# SOURCE
{- | A persistent FIFO and double-ended queue.

   `Deque a` holds its elements in order from front to back. Pushing and
   popping at either end take amortized `O(1)` time, `peekFront` and
   `peekBack` take `O(1)`, and `size` is `O(1)`. The `Foldable` instance
   folds front to back, so `toList`, `sum` and `elem` work on a deque, and
   `isEmpty` and `empty` come from `Foldable` and `Monoid`.

   A deque is a value: every operation returns a new deque and leaves its
   argument alone. The amortized bound holds when each version is used once,
   as a queue or a stack is. Popping an old version again can repeat a
   rebalance, so a program that keeps several versions and pops them all
   pays that cost each time. -}

-- Representation: `Deque frontCount front backCount back`. `front` holds the
-- first elements in order; `back` holds the last elements REVERSED, so the
-- last element is its head. The sequence is `front ++ reverse back`.
-- Invariant: when one list is empty the other holds at most one element, so
-- both ends are always reachable in `O(1)`.
-- A pop that empties its side splits the other side in half rather than
-- reversing it whole; reversing whole would let alternating `popFront` and
-- `popBack` pay for the whole deque on every call.

import list.{reverse, splitAt}

{- | The deque type. Build one with `fromList`, `empty` or the push
   operations. -}
export data Deque a = Deque Int (List a) Int (List a)

-- The elements, front to back.
elems : Deque a -> List a
elems (Deque _ front _ back) = front ++ reverse back

-- Restore the invariant after an operation changed one side by one element.
-- The side that is empty while the other holds two or more takes the half of
-- the elements nearest its own end.
rebalance : Deque a -> Deque a
rebalance (d@(Deque fn front bn back))
  | fn == 0 && bn > 1 =
    let keep = bn - bn / 2
    let (back2, moved) = splitAt keep back
    Deque (bn - keep) (reverse moved) keep back2
  | bn == 0 && fn > 1 =
    let keep = fn - fn / 2
    let (front2, moved) = splitAt keep front
    Deque keep front2 (fn - keep) (reverse moved)
  | otherwise = d

{- | A deque holding the elements of a list, in order.

   > toList (fromList [1, 2, 3])
   [1, 2, 3] -}
export
fromList : List a -> Deque a
fromList xs =
  let n = length xs
  let (front, rest) = splitAt (n - n / 2) xs
  Deque (n - n / 2) front (n / 2) (reverse rest)

{- | Add an element at the back.

   > toList (pushBack 3 (fromList [1, 2]))
   [1, 2, 3] -}
export
pushBack : a -> Deque a -> Deque a
pushBack x (Deque fn front bn back) =
  rebalance (Deque fn front (bn + 1) (x :: back))

{- | Add an element at the front.

   > toList (pushFront 0 (fromList [1, 2]))
   [0, 1, 2] -}
export
pushFront : a -> Deque a -> Deque a
pushFront x (Deque fn front bn back) =
  rebalance (Deque (fn + 1) (x :: front) bn back)

{- | The front element and the deque without it, or `None` when empty.

   > map fst (popFront (fromList [1, 2, 3]))
   Some 1
   > map (toList << snd) (popFront (fromList [1, 2, 3]))
   Some [2, 3] -}
export
popFront : Deque a -> Option (a, Deque a)
popFront (Deque fn front bn back) = match front
  x :: rest => Some (x, rebalance (Deque (fn - 1) rest bn back))
  [] => match reverse back
    [] => None
    x :: rest => Some (x, fromList rest)

{- | The back element and the deque without it, or `None` when empty.

   > map fst (popBack (fromList [1, 2, 3]))
   Some 3
   > map (toList << snd) (popBack (fromList [1, 2, 3]))
   Some [1, 2] -}
export
popBack : Deque a -> Option (a, Deque a)
popBack (Deque fn front bn back) = match back
  x :: rest => Some (x, rebalance (Deque fn front (bn - 1) rest))
  [] => match reverse front
    [] => None
    x :: rest => Some (x, fromList (reverse rest))

{- | The front element, or `None` when empty.

   > peekFront (fromList [1, 2, 3])
   Some 1 -}
export
peekFront : Deque a -> Option a
peekFront (Deque _ front _ back) = match front
  x :: _ => Some x
  [] => match back
    x :: _ => Some x
    [] => None

{- | The back element, or `None` when empty.

   > peekBack (fromList [1, 2, 3])
   Some 3 -}
export
peekBack : Deque a -> Option a
peekBack (Deque _ front _ back) = match back
  x :: _ => Some x
  [] => match front
    x :: _ => Some x
    [] => None

{- | The number of elements, in `O(1)`.

   > size (pushBack 4 (fromList [1, 2, 3]))
   4 -}
export
size : Deque a -> Int
size (Deque fn _ bn _) = fn + bn

{- | `fold`, `foldRight` and `toList` visit the elements from front to back.
   `length` is `size`.

   > fold (acc x => acc * 10 + x) 0 (fromList [1, 2, 3])
   123
   > foldRight (x acc => acc * 10 + x) 0 (fromList [1, 2, 3])
   321 -}
export impl Foldable Deque where
  fold f z d = fold f z (elems d)
  foldRight f z d = foldRight f z (elems d)
  toList d = elems d
  isEmpty d = size d == 0
  length d = size d

{- | `map` applies the function front to back.

   > toList (map (+ 1) (fromList [1, 2, 3]))
   [2, 3, 4] -}
export impl Mappable Deque where
  map f d = fromList (map f (elems d))

{- | Two deques are equal when they hold equal elements in the same order,
   however the elements are split between the two ends.

   > eq (pushFront 1 (fromList [2, 3])) (pushBack 3 (fromList [1, 2]))
   True -}
export impl Eq (Deque a) requires Eq a where
  eq a b = size a == size b && eq (elems a) (elems b)

{- | `debug` renders a deque as `fromList [x, ...]`.

   > debug (fromList [1, 2, 3])
   "fromList [1, 2, 3]" -}
export impl Debug (Deque a) requires Debug a where
  debug d = "fromList \{debug (elems d)}"

{- | `display` renders a deque as `fromList [x, ...]`, with the elements in
   their own `display` form.

   > display (fromList ["a", "b"])
   "fromList [a, b]" -}
export impl Display (Deque a) requires Display a where
  display d = "fromList \{display (elems d)}"

{- | `append` puts the elements of the second deque after those of the first.

   > toList (append (fromList [1, 2]) (fromList [3]))
   [1, 2, 3] -}
export impl Semigroup (Deque a) where
  append a b = fromList (elems a ++ elems b)

{- | The empty deque is the identity for `append`.

   > size (empty : Deque Int)
   0 -}
export impl Monoid (Deque a) where
  empty = Deque 0 [] 0 []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "splitAt" false))))
(DData Abstract "Deque" ("a") ((variant "Deque" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int") (TyApp (TyCon "List") (TyVar "a"))))) ())
(DTypeSig false "elems" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "elems" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EBinOp "++" (EVar "front") (EApp (EVar "reverse") (EVar "back"))))
(DTypeSig false "rebalance" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a"))))
(DFunDef false "rebalance" ((PAs "d" (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "fn") (ELit (LInt 0))) (EBinOp ">" (EVar "bn") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EVar "bn") (EBinOp "/" (EVar "bn") (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "back2") (PVar "moved")) (EApp (EApp (EVar "splitAt") (EVar "keep")) (EVar "back"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "bn") (EVar "keep"))) (EApp (EVar "reverse") (EVar "moved"))) (EVar "keep")) (EVar "back2")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "bn") (ELit (LInt 0))) (EBinOp ">" (EVar "fn") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EVar "fn") (EBinOp "/" (EVar "fn") (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "front2") (PVar "moved")) (EApp (EApp (EVar "splitAt") (EVar "keep")) (EVar "front"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "keep")) (EVar "front2")) (EBinOp "-" (EVar "fn") (EVar "keep"))) (EApp (EVar "reverse") (EVar "moved"))))) (EIf (EVar "otherwise") (EVar "d") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a"))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "length") (EVar "xs"))) (DoLet false false (PTuple (PVar "front") (PVar "rest")) (EApp (EApp (EVar "splitAt") (EBinOp "-" (EVar "n") (EBinOp "/" (EVar "n") (ELit (LInt 2))))) (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "n") (EBinOp "/" (EVar "n") (ELit (LInt 2))))) (EVar "front")) (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EApp (EVar "reverse") (EVar "rest"))))))
(DTypeSig true "pushBack" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a")))))
(DFunDef false "pushBack" ((PVar "x") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front")) (EBinOp "+" (EVar "bn") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "back")))))
(DTypeSig true "pushFront" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a")))))
(DFunDef false "pushFront" ((PVar "x") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "+" (EVar "fn") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "front"))) (EVar "bn")) (EVar "back"))))
(DTypeSig true "popFront" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Deque") (TyVar "a"))))))
(DFunDef false "popFront" ((PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EMatch (EVar "front") (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "fn") (ELit (LInt 1)))) (EVar "rest")) (EVar "bn")) (EVar "back")))))) (arm (PList) () (EMatch (EApp (EVar "reverse") (EVar "back")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "fromList") (EVar "rest")))))))))
(DTypeSig true "popBack" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Deque") (TyVar "a"))))))
(DFunDef false "popBack" ((PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EMatch (EVar "back") (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front")) (EBinOp "-" (EVar "bn") (ELit (LInt 1)))) (EVar "rest")))))) (arm (PList) () (EMatch (EApp (EVar "reverse") (EVar "front")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "fromList") (EApp (EVar "reverse") (EVar "rest"))))))))))
(DTypeSig true "peekFront" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peekFront" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EVar "front") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EMatch (EVar "back") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EVar "None"))))))
(DTypeSig true "peekBack" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peekBack" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EVar "back") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EMatch (EVar "front") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EVar "None"))))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Deque" (PVar "fn") PWild (PVar "bn") PWild)) (EBinOp "+" (EVar "fn") (EVar "bn")))
(DImpl true "Foldable" ((TyCon "Deque")) () ((im "fold" ((PVar "f") (PVar "z") (PVar "d")) (EApp (EApp (EApp (EVar "fold") (EVar "f")) (EVar "z")) (EApp (EVar "elems") (EVar "d")))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "d")) (EApp (EApp (EApp (EVar "foldRight") (EVar "f")) (EVar "z")) (EApp (EVar "elems") (EVar "d")))) (im "toList" ((PVar "d")) (EApp (EVar "elems") (EVar "d"))) (im "isEmpty" ((PVar "d")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (ELit (LInt 0)))) (im "length" ((PVar "d")) (EApp (EVar "size") (EVar "d")))))
(DImpl true "Mappable" ((TyCon "Deque")) () ((im "map" ((PVar "f") (PVar "d")) (EApp (EVar "fromList") (EApp (EApp (EVar "map") (EVar "f")) (EApp (EVar "elems") (EVar "d")))))))
(DImpl true "Eq" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EVar "eq") (EApp (EVar "elems") (EVar "a"))) (EApp (EVar "elems") (EVar "b")))))))
(DImpl true "Debug" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "elems") (EVar "d"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "elems") (EVar "d"))))) (ELit (LString ""))))))
(DImpl true "Semigroup" ((TyApp (TyCon "Deque") (TyVar "a"))) () ((im "append" ((PVar "a") (PVar "b")) (EApp (EVar "fromList") (EBinOp "++" (EApp (EVar "elems") (EVar "a")) (EApp (EVar "elems") (EVar "b")))))))
(DImpl true "Monoid" ((TyApp (TyCon "Deque") (TyVar "a"))) () ((im "empty" () (EApp (EApp (EApp (EApp (EVar "Deque") (ELit (LInt 0))) (EListLit)) (ELit (LInt 0))) (EListLit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "splitAt" false))))
(DData Abstract "Deque" ("a") ((variant "Deque" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int") (TyApp (TyCon "List") (TyVar "a"))))) ())
(DTypeSig false "elems" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "elems" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EBinOp "++" (EVar "front") (EApp (EVar "reverse") (EVar "back"))))
(DTypeSig false "rebalance" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a"))))
(DFunDef false "rebalance" ((PAs "d" (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "fn") (ELit (LInt 0))) (EBinOp ">" (EVar "bn") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EVar "bn") (EBinOp "/" (EVar "bn") (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "back2") (PVar "moved")) (EApp (EApp (EVar "splitAt") (EVar "keep")) (EVar "back"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "bn") (EVar "keep"))) (EApp (EVar "reverse") (EVar "moved"))) (EVar "keep")) (EVar "back2")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "bn") (ELit (LInt 0))) (EBinOp ">" (EVar "fn") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EVar "fn") (EBinOp "/" (EVar "fn") (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "front2") (PVar "moved")) (EApp (EApp (EVar "splitAt") (EVar "keep")) (EVar "front"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "keep")) (EVar "front2")) (EBinOp "-" (EVar "fn") (EVar "keep"))) (EApp (EVar "reverse") (EVar "moved"))))) (EIf (EVar "otherwise") (EVar "d") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a"))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EMethodRef "length") (EVar "xs"))) (DoLet false false (PTuple (PVar "front") (PVar "rest")) (EApp (EApp (EVar "splitAt") (EBinOp "-" (EVar "n") (EBinOp "/" (EVar "n") (ELit (LInt 2))))) (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "n") (EBinOp "/" (EVar "n") (ELit (LInt 2))))) (EVar "front")) (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EApp (EVar "reverse") (EVar "rest"))))))
(DTypeSig true "pushBack" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a")))))
(DFunDef false "pushBack" ((PVar "x") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front")) (EBinOp "+" (EVar "bn") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "back")))))
(DTypeSig true "pushFront" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a")))))
(DFunDef false "pushFront" ((PVar "x") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "+" (EVar "fn") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "front"))) (EVar "bn")) (EVar "back"))))
(DTypeSig true "popFront" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Deque") (TyVar "a"))))))
(DFunDef false "popFront" ((PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EMatch (EVar "front") (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "fn") (ELit (LInt 1)))) (EVar "rest")) (EVar "bn")) (EVar "back")))))) (arm (PList) () (EMatch (EApp (EVar "reverse") (EVar "back")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "fromList") (EVar "rest")))))))))
(DTypeSig true "popBack" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Deque") (TyVar "a"))))))
(DFunDef false "popBack" ((PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EMatch (EVar "back") (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front")) (EBinOp "-" (EVar "bn") (ELit (LInt 1)))) (EVar "rest")))))) (arm (PList) () (EMatch (EApp (EVar "reverse") (EVar "front")) (arm (PList) () (EVar "None")) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "fromList") (EApp (EVar "reverse") (EVar "rest"))))))))))
(DTypeSig true "peekFront" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peekFront" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EVar "front") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EMatch (EVar "back") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EVar "None"))))))
(DTypeSig true "peekBack" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peekBack" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EVar "back") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EMatch (EVar "front") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EVar "None"))))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Deque" (PVar "fn") PWild (PVar "bn") PWild)) (EBinOp "+" (EVar "fn") (EVar "bn")))
(DImpl true "Foldable" ((TyCon "Deque")) () ((im "fold" ((PVar "f") (PVar "z") (PVar "d")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "f")) (EVar "z")) (EApp (EVar "elems") (EVar "d")))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "d")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "f")) (EVar "z")) (EApp (EVar "elems") (EVar "d")))) (im "toList" ((PVar "d")) (EApp (EVar "elems") (EVar "d"))) (im "isEmpty" ((PVar "d")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (ELit (LInt 0)))) (im "length" ((PVar "d")) (EApp (EVar "size") (EVar "d")))))
(DImpl true "Mappable" ((TyCon "Deque")) () ((im "map" ((PVar "f") (PVar "d")) (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (EVar "f")) (EApp (EVar "elems") (EVar "d")))))))
(DImpl true "Eq" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "elems") (EVar "a"))) (EApp (EVar "elems") (EVar "b")))))))
(DImpl true "Debug" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "elems") (EVar "d"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EVar "elems") (EVar "d"))))) (ELit (LString ""))))))
(DImpl true "Semigroup" ((TyApp (TyCon "Deque") (TyVar "a"))) () ((im "append" ((PVar "a") (PVar "b")) (EApp (EVar "fromList") (EBinOp "++" (EApp (EVar "elems") (EVar "a")) (EApp (EVar "elems") (EVar "b")))))))
(DImpl true "Monoid" ((TyApp (TyCon "Deque") (TyVar "a"))) () ((im "empty" () (EApp (EApp (EApp (EApp (EVar "Deque") (ELit (LInt 0))) (EListLit)) (ELit (LInt 0))) (EListLit)))))
