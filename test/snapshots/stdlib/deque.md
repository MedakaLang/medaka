# META
source_lines=297
stages=DESUGAR,MARK
# SOURCE
{- | An immutable queue that adds and removes at both ends.

   `Deque a` holds its elements in order from front to back. Pushing and
   popping at either end take amortized `O(1)` time, `peekFront` and
   `peekBack` take `O(1)`, and `size` is `O(1)`. The `Foldable` instance
   folds front to back, except `foldRight`, which combines from the back, so
   `toList`, `sum` and `elem` work on a deque, and `isEmpty` and `empty` come
   from `Foldable` and `Monoid`.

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
-- Every walk over a side goes through the chunked loops below, so no call
-- chain is deeper than `n / walkChunk + walkChunk` frames for `n` elements:
-- `medaka run` has no tail calls and stops a call chain at 25,000 frames.

{- | The deque type. Build one with `fromList`, `empty` or the push
   operations. -}
export data Deque a = Deque Int (List a) Int (List a)

-- Elements a walk visits before it returns to its chunk loop.
walkChunk : Int
walkChunk = 256

-- `xs` reversed, in front of `acc`.
revOnto : List a -> List a -> List a
revOnto [] acc = acc
revOnto xs acc = match revChunk walkChunk xs acc
  (rest, acc2) => revOnto rest acc2

-- Up to `k` elements of `xs` reversed onto `acc`, and the rest of `xs`.
revChunk : Int -> List a -> List a -> (List a, List a)
revChunk _ [] acc = ([], acc)
revChunk 0 xs acc = (xs, acc)
revChunk k (x :: xs) acc = revChunk (k - 1) xs (x :: acc)

-- The first `k` elements of `xs` reversed onto `acc`, and the rest of `xs`.
takeRev : Int -> List a -> List a -> (List a, List a)
takeRev k xs acc
  | k <= 0 = (acc, xs)
  | otherwise = match xs
    [] => (acc, [])
    _ => match revChunk (min k walkChunk) xs acc
      (rest, acc2) => takeRev (k - walkChunk) rest acc2

-- `list.splitAt`, in chunks.
splitList : Int -> List a -> (List a, List a)
splitList k xs = match takeRev k xs []
  (firstRev, rest) => (revOnto firstRev [], rest)

-- A left fold over a list, in chunks.
foldList : (b -> a -> <e> b) -> b -> List a -> <e> b
foldList f z xs = match foldChunk walkChunk f z xs
  (acc, []) => acc
  (acc, rest) => foldList f acc rest

foldChunk : Int -> (b -> a -> <e> b) -> b -> List a -> <e> (b, List a)
foldChunk _ _ acc [] = (acc, [])
foldChunk 0 _ acc xs = (acc, xs)
foldChunk k f acc (x :: xs) = foldChunk (k - 1) f (f acc x) xs

-- A left fold over a list that stops at the first `Break`, in chunks.
untilList : (b -> a -> <e> ControlFlow b) ->
  ControlFlow b ->
  List a ->
  <e> ControlFlow b
untilList f st xs = match untilChunk walkChunk f st xs
  (Continue acc, rest@(_ :: _)) => untilList f (Continue acc) rest
  (done, _) => done

untilChunk : Int ->
  (b -> a -> <e> ControlFlow b) ->
  ControlFlow b ->
  List a ->
  <e> (ControlFlow b, List a)
untilChunk _ _ st [] = (st, [])
untilChunk _ _ (Break r) xs = (Break r, xs)
untilChunk 0 _ st xs = (st, xs)
untilChunk k f (Continue acc) (x :: xs) = untilChunk (k - 1) f (f acc x) xs

flowValue : ControlFlow b -> b
flowValue (Continue r) = r
flowValue (Break r) = r

-- Whether two sequences hold equal elements in the same order, each given as
-- the list still to visit and a back list visited reversed after it. A back
-- list is reversed only when its side's list runs out, so a difference in
-- the front lists is found without reversing anything.
sameSeq : Eq a => List a -> List a -> List a -> List a -> Bool
sameSeq [] (xb@(_ :: _)) ys yb = sameSeq (revOnto xb []) [] ys yb
sameSeq xs xb [] (yb@(_ :: _)) = sameSeq xs xb (revOnto yb []) []
sameSeq [] _ [] _ = True
sameSeq [] _ _ _ = False
sameSeq _ _ [] _ = False
sameSeq xs xb ys yb = match sameChunk walkChunk xs ys
  (False, _, _) => False
  (True, xs2, ys2) => sameSeq xs2 xb ys2 yb

-- Up to `k` pairs compared; stops early when either list runs out.
sameChunk : Eq a => Int -> List a -> List a -> (Bool, List a, List a)
sameChunk _ [] ys = (True, [], ys)
sameChunk _ xs [] = (True, xs, [])
sameChunk 0 xs ys = (True, xs, ys)
sameChunk k (x :: xs) (y :: ys) =
  if x == y then sameChunk (k - 1) xs ys else (False, [], [])

-- The elements, front to back.
elems : Deque a -> List a
elems (Deque _ front _ back) = revOnto (revOnto front []) (revOnto back [])

-- Restore the invariant after an operation changed one side by one element.
-- The side that is empty while the other holds two or more takes the half of
-- the elements nearest its own end.
rebalance : Deque a -> Deque a
rebalance (d@(Deque fn front bn back))
  | fn == 0 && bn > 1 =
    let keep = bn - bn / 2
    let (back2, moved) = splitList keep back
    Deque (bn - keep) (revOnto moved []) keep back2
  | bn == 0 && fn > 1 =
    let keep = fn - fn / 2
    let (front2, moved) = splitList keep front
    Deque keep front2 (fn - keep) (revOnto moved [])
  | otherwise = d

{- | A deque holding the elements of a list, in order.

   > toList (fromList [1, 2, 3])
   [1, 2, 3] -}
export
fromList : List a -> Deque a
fromList xs =
  let n = foldList (acc _ => acc + 1) 0 xs
  let (front, rest) = splitList (n - n / 2) xs
  Deque (n - n / 2) front (n / 2) (revOnto rest [])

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
  [] => match revOnto back []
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
  [] => match revOnto front []
    [] => None
    x :: rest => Some (x, fromList (revOnto rest []))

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

{- | `fold` and `toList` visit the elements from front to back, and
   `foldRight` combines from the back to the front. `length` is `size`.

   > fold (acc x => acc * 10 + x) 0 (fromList [1, 2, 3])
   123
   > foldRight (x acc => acc * 10 + x) 0 (fromList [1, 2, 3])
   321 -}
export impl Foldable Deque where
  fold f z (Deque _ front _ back) =
    foldList f (foldList f z front) (revOnto back [])
  foldRight f z (Deque _ front _ back) =
    foldList
      (acc x => f x acc)
      (foldList (acc x => f x acc) z back)
      (revOnto front [])
  foldMap f d =
    foldList (acc m => append m acc) empty (fold (acc x => f x :: acc) [] d)
  foldUntil f z (Deque _ front _ back) = match untilList f (Continue z) front
    Continue acc => flowValue (untilList f (Continue acc) (revOnto back []))
    Break r => r
  toList d = elems d
  isEmpty d = size d == 0
  length d = size d

{- | `map` applies the function front to back.

   > toList (map (+ 1) (fromList [1, 2, 3]))
   [2, 3, 4] -}
export impl Mappable Deque where
  map f (Deque fn front bn back) =
    let front2 = revOnto (foldList (acc x => f x :: acc) [] front) []
    Deque fn front2 bn (foldList (acc x => f x :: acc) [] (revOnto back []))

{- | Two deques are equal when they hold equal elements in the same order,
   however the elements are split between the two ends.

   > eq (pushFront 1 (fromList [2, 3])) (pushBack 3 (fromList [1, 2]))
   True -}
export impl Eq (Deque a) requires Eq a where
  eq (a@(Deque _ fa _ ba)) (b@(Deque _ fb _ bb)) =
    size a == size b && sameSeq fa ba fb bb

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
  append a b
    | size b <= size a = foldList (acc x => pushBack x acc) a (elems b)
    | otherwise = foldList (acc x => pushFront x acc) b (revOnto (elems a) [])

{- | The empty deque is the identity for `append`.

   > size (empty : Deque Int)
   0 -}
export impl Monoid (Deque a) where
  empty = Deque 0 [] 0 []
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DData Abstract "Deque" ("a") ((variant "Deque" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int") (TyApp (TyCon "List") (TyVar "a"))))) ())
(DTypeSig false "walkChunk" (TyCon "Int"))
(DFunDef false "walkChunk" () (ELit (LInt 256)))
(DTypeSig false "revOnto" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "revOnto" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "revOnto" ((PVar "xs") (PVar "acc")) (EMatch (EApp (EApp (EApp (EVar "revChunk") (EVar "walkChunk")) (EVar "xs")) (EVar "acc")) (arm (PTuple (PVar "rest") (PVar "acc2")) () (EApp (EApp (EVar "revOnto") (EVar "rest")) (EVar "acc2")))))
(DTypeSig false "revChunk" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "revChunk" (PWild (PList) (PVar "acc")) (ETuple (EListLit) (EVar "acc")))
(DFunDef false "revChunk" ((PLit (LInt 0)) (PVar "xs") (PVar "acc")) (ETuple (EVar "xs") (EVar "acc")))
(DFunDef false "revChunk" ((PVar "k") (PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EApp (EVar "revChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "takeRev" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "takeRev" ((PVar "k") (PVar "xs") (PVar "acc")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ETuple (EVar "acc") (EVar "xs")) (EIf (EVar "otherwise") (EMatch (EVar "xs") (arm (PList) () (ETuple (EVar "acc") (EListLit))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "revChunk") (EApp (EApp (EVar "min") (EVar "k")) (EVar "walkChunk"))) (EVar "xs")) (EVar "acc")) (arm (PTuple (PVar "rest") (PVar "acc2")) () (EApp (EApp (EApp (EVar "takeRev") (EBinOp "-" (EVar "k") (EVar "walkChunk"))) (EVar "rest")) (EVar "acc2")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "splitList" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "splitList" ((PVar "k") (PVar "xs")) (EMatch (EApp (EApp (EApp (EVar "takeRev") (EVar "k")) (EVar "xs")) (EListLit)) (arm (PTuple (PVar "firstRev") (PVar "rest")) () (ETuple (EApp (EApp (EVar "revOnto") (EVar "firstRev")) (EListLit)) (EVar "rest")))))
(DTypeSig false "foldList" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldList" ((PVar "f") (PVar "z") (PVar "xs")) (EMatch (EApp (EApp (EApp (EApp (EVar "foldChunk") (EVar "walkChunk")) (EVar "f")) (EVar "z")) (EVar "xs")) (arm (PTuple (PVar "acc") (PList)) () (EVar "acc")) (arm (PTuple (PVar "acc") (PVar "rest")) () (EApp (EApp (EApp (EVar "foldList") (EVar "f")) (EVar "acc")) (EVar "rest")))))
(DTypeSig false "foldChunk" (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyVar "b") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "foldChunk" (PWild PWild (PVar "acc") (PList)) (ETuple (EVar "acc") (EListLit)))
(DFunDef false "foldChunk" ((PLit (LInt 0)) PWild (PVar "acc") (PVar "xs")) (ETuple (EVar "acc") (EVar "xs")))
(DFunDef false "foldChunk" ((PVar "k") (PVar "f") (PVar "acc") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EApp (EVar "foldChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "f")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "x"))) (EVar "xs")))
(DTypeSig false "untilList" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyCon "ControlFlow") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b")))))))
(DFunDef false "untilList" ((PVar "f") (PVar "st") (PVar "xs")) (EMatch (EApp (EApp (EApp (EApp (EVar "untilChunk") (EVar "walkChunk")) (EVar "f")) (EVar "st")) (EVar "xs")) (arm (PTuple (PCon "Continue" (PVar "acc")) (PAs "rest" (PCons PWild PWild))) () (EApp (EApp (EApp (EVar "untilList") (EVar "f")) (EApp (EVar "Continue") (EVar "acc"))) (EVar "rest"))) (arm (PTuple (PVar "done") PWild) () (EVar "done"))))
(DTypeSig false "untilChunk" (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyCon "ControlFlow") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "ControlFlow") (TyVar "b")) (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "untilChunk" (PWild PWild (PVar "st") (PList)) (ETuple (EVar "st") (EListLit)))
(DFunDef false "untilChunk" (PWild PWild (PCon "Break" (PVar "r")) (PVar "xs")) (ETuple (EApp (EVar "Break") (EVar "r")) (EVar "xs")))
(DFunDef false "untilChunk" ((PLit (LInt 0)) PWild (PVar "st") (PVar "xs")) (ETuple (EVar "st") (EVar "xs")))
(DFunDef false "untilChunk" ((PVar "k") (PVar "f") (PCon "Continue" (PVar "acc")) (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EApp (EVar "untilChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "f")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "x"))) (EVar "xs")))
(DTypeSig false "flowValue" (TyFun (TyApp (TyCon "ControlFlow") (TyVar "b")) (TyVar "b")))
(DFunDef false "flowValue" ((PCon "Continue" (PVar "r"))) (EVar "r"))
(DFunDef false "flowValue" ((PCon "Break" (PVar "r"))) (EVar "r"))
(DTypeSig false "sameSeq" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))))))
(DFunDef false "sameSeq" ((PList) (PAs "xb" (PCons PWild PWild)) (PVar "ys") (PVar "yb")) (EApp (EApp (EApp (EApp (EVar "sameSeq") (EApp (EApp (EVar "revOnto") (EVar "xb")) (EListLit))) (EListLit)) (EVar "ys")) (EVar "yb")))
(DFunDef false "sameSeq" ((PVar "xs") (PVar "xb") (PList) (PAs "yb" (PCons PWild PWild))) (EApp (EApp (EApp (EApp (EVar "sameSeq") (EVar "xs")) (EVar "xb")) (EApp (EApp (EVar "revOnto") (EVar "yb")) (EListLit))) (EListLit)))
(DFunDef false "sameSeq" ((PList) PWild (PList) PWild) (EVar "True"))
(DFunDef false "sameSeq" ((PList) PWild PWild PWild) (EVar "False"))
(DFunDef false "sameSeq" (PWild PWild (PList) PWild) (EVar "False"))
(DFunDef false "sameSeq" ((PVar "xs") (PVar "xb") (PVar "ys") (PVar "yb")) (EMatch (EApp (EApp (EApp (EVar "sameChunk") (EVar "walkChunk")) (EVar "xs")) (EVar "ys")) (arm (PTuple (PCon "False") PWild PWild) () (EVar "False")) (arm (PTuple (PCon "True") (PVar "xs2") (PVar "ys2")) () (EApp (EApp (EApp (EApp (EVar "sameSeq") (EVar "xs2")) (EVar "xb")) (EVar "ys2")) (EVar "yb")))))
(DTypeSig false "sameChunk" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "sameChunk" (PWild (PList) (PVar "ys")) (ETuple (EVar "True") (EListLit) (EVar "ys")))
(DFunDef false "sameChunk" (PWild (PVar "xs") (PList)) (ETuple (EVar "True") (EVar "xs") (EListLit)))
(DFunDef false "sameChunk" ((PLit (LInt 0)) (PVar "xs") (PVar "ys")) (ETuple (EVar "True") (EVar "xs") (EVar "ys")))
(DFunDef false "sameChunk" ((PVar "k") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EApp (EVar "sameChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "xs")) (EVar "ys")) (ETuple (EVar "False") (EListLit) (EListLit))))
(DTypeSig false "elems" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "elems" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EApp (EApp (EVar "revOnto") (EApp (EApp (EVar "revOnto") (EVar "front")) (EListLit))) (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit))))
(DTypeSig false "rebalance" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a"))))
(DFunDef false "rebalance" ((PAs "d" (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "fn") (ELit (LInt 0))) (EBinOp ">" (EVar "bn") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EVar "bn") (EBinOp "/" (EVar "bn") (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "back2") (PVar "moved")) (EApp (EApp (EVar "splitList") (EVar "keep")) (EVar "back"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "bn") (EVar "keep"))) (EApp (EApp (EVar "revOnto") (EVar "moved")) (EListLit))) (EVar "keep")) (EVar "back2")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "bn") (ELit (LInt 0))) (EBinOp ">" (EVar "fn") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EVar "fn") (EBinOp "/" (EVar "fn") (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "front2") (PVar "moved")) (EApp (EApp (EVar "splitList") (EVar "keep")) (EVar "front"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "keep")) (EVar "front2")) (EBinOp "-" (EVar "fn") (EVar "keep"))) (EApp (EApp (EVar "revOnto") (EVar "moved")) (EListLit))))) (EIf (EVar "otherwise") (EVar "d") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a"))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") PWild) (EBinOp "+" (EVar "acc") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "xs"))) (DoLet false false (PTuple (PVar "front") (PVar "rest")) (EApp (EApp (EVar "splitList") (EBinOp "-" (EVar "n") (EBinOp "/" (EVar "n") (ELit (LInt 2))))) (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "n") (EBinOp "/" (EVar "n") (ELit (LInt 2))))) (EVar "front")) (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EApp (EApp (EVar "revOnto") (EVar "rest")) (EListLit))))))
(DTypeSig true "pushBack" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a")))))
(DFunDef false "pushBack" ((PVar "x") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front")) (EBinOp "+" (EVar "bn") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "back")))))
(DTypeSig true "pushFront" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a")))))
(DFunDef false "pushFront" ((PVar "x") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "+" (EVar "fn") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "front"))) (EVar "bn")) (EVar "back"))))
(DTypeSig true "popFront" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Deque") (TyVar "a"))))))
(DFunDef false "popFront" ((PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EMatch (EVar "front") (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "fn") (ELit (LInt 1)))) (EVar "rest")) (EVar "bn")) (EVar "back")))))) (arm (PList) () (EMatch (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit)) (arm (PList) () (EVar "None")) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "fromList") (EVar "rest")))))))))
(DTypeSig true "popBack" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Deque") (TyVar "a"))))))
(DFunDef false "popBack" ((PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EMatch (EVar "back") (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front")) (EBinOp "-" (EVar "bn") (ELit (LInt 1)))) (EVar "rest")))))) (arm (PList) () (EMatch (EApp (EApp (EVar "revOnto") (EVar "front")) (EListLit)) (arm (PList) () (EVar "None")) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "fromList") (EApp (EApp (EVar "revOnto") (EVar "rest")) (EListLit))))))))))
(DTypeSig true "peekFront" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peekFront" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EVar "front") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EMatch (EVar "back") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EVar "None"))))))
(DTypeSig true "peekBack" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peekBack" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EVar "back") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EMatch (EVar "front") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EVar "None"))))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Deque" (PVar "fn") PWild (PVar "bn") PWild)) (EBinOp "+" (EVar "fn") (EVar "bn")))
(DImpl true "Foldable" ((TyCon "Deque")) () ((im "fold" ((PVar "f") (PVar "z") (PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EApp (EApp (EApp (EVar "foldList") (EVar "f")) (EApp (EApp (EApp (EVar "foldList") (EVar "f")) (EVar "z")) (EVar "front"))) (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit)))) (im "foldRight" ((PVar "f") (PVar "z") (PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EVar "z")) (EVar "back"))) (EApp (EApp (EVar "revOnto") (EVar "front")) (EListLit)))) (im "foldMap" ((PVar "f") (PVar "d")) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EVar "append") (EVar "m")) (EVar "acc")))) (EVar "empty")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "d")))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EApp (EApp (EApp (EVar "untilList") (EVar "f")) (EApp (EVar "Continue") (EVar "z"))) (EVar "front")) (arm (PCon "Continue" (PVar "acc")) () (EApp (EVar "flowValue") (EApp (EApp (EApp (EVar "untilList") (EVar "f")) (EApp (EVar "Continue") (EVar "acc"))) (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit))))) (arm (PCon "Break" (PVar "r")) () (EVar "r")))) (im "toList" ((PVar "d")) (EApp (EVar "elems") (EVar "d"))) (im "isEmpty" ((PVar "d")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (ELit (LInt 0)))) (im "length" ((PVar "d")) (EApp (EVar "size") (EVar "d")))))
(DImpl true "Mappable" ((TyCon "Deque")) () ((im "map" ((PVar "f") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EBlock (DoLet false false (PVar "front2") (EApp (EApp (EVar "revOnto") (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "front"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front2")) (EVar "bn")) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit)))))))))
(DImpl true "Eq" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PAs "a" (PCon "Deque" PWild (PVar "fa") PWild (PVar "ba"))) (PAs "b" (PCon "Deque" PWild (PVar "fb") PWild (PVar "bb")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EApp (EVar "sameSeq") (EVar "fa")) (EVar "ba")) (EVar "fb")) (EVar "bb"))))))
(DImpl true "Debug" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "elems") (EVar "d"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "elems") (EVar "d"))))) (ELit (LString ""))))))
(DImpl true "Semigroup" ((TyApp (TyCon "Deque") (TyVar "a"))) () ((im "append" ((PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EApp (EVar "size") (EVar "b")) (EApp (EVar "size") (EVar "a"))) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "a")) (EApp (EVar "elems") (EVar "b"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EVar "b")) (EApp (EApp (EVar "revOnto") (EApp (EVar "elems") (EVar "a"))) (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DImpl true "Monoid" ((TyApp (TyCon "Deque") (TyVar "a"))) () ((im "empty" () (EApp (EApp (EApp (EApp (EVar "Deque") (ELit (LInt 0))) (EListLit)) (ELit (LInt 0))) (EListLit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DData Abstract "Deque" ("a") ((variant "Deque" (ConPos (TyCon "Int") (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int") (TyApp (TyCon "List") (TyVar "a"))))) ())
(DTypeSig false "walkChunk" (TyCon "Int"))
(DFunDef false "walkChunk" () (ELit (LInt 256)))
(DTypeSig false "revOnto" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "revOnto" ((PList) (PVar "acc")) (EVar "acc"))
(DFunDef false "revOnto" ((PVar "xs") (PVar "acc")) (EMatch (EApp (EApp (EApp (EVar "revChunk") (EVar "walkChunk")) (EVar "xs")) (EVar "acc")) (arm (PTuple (PVar "rest") (PVar "acc2")) () (EApp (EApp (EVar "revOnto") (EVar "rest")) (EVar "acc2")))))
(DTypeSig false "revChunk" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "revChunk" (PWild (PList) (PVar "acc")) (ETuple (EListLit) (EVar "acc")))
(DFunDef false "revChunk" ((PLit (LInt 0)) (PVar "xs") (PVar "acc")) (ETuple (EVar "xs") (EVar "acc")))
(DFunDef false "revChunk" ((PVar "k") (PCons (PVar "x") (PVar "xs")) (PVar "acc")) (EApp (EApp (EApp (EVar "revChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "xs")) (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig false "takeRev" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "takeRev" ((PVar "k") (PVar "xs") (PVar "acc")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ETuple (EVar "acc") (EVar "xs")) (EIf (EVar "otherwise") (EMatch (EVar "xs") (arm (PList) () (ETuple (EVar "acc") (EListLit))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "revChunk") (EApp (EApp (EMethodRef "min") (EVar "k")) (EVar "walkChunk"))) (EVar "xs")) (EVar "acc")) (arm (PTuple (PVar "rest") (PVar "acc2")) () (EApp (EApp (EApp (EVar "takeRev") (EBinOp "-" (EVar "k") (EVar "walkChunk"))) (EVar "rest")) (EVar "acc2")))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "splitList" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "splitList" ((PVar "k") (PVar "xs")) (EMatch (EApp (EApp (EApp (EVar "takeRev") (EVar "k")) (EVar "xs")) (EListLit)) (arm (PTuple (PVar "firstRev") (PVar "rest")) () (ETuple (EApp (EApp (EVar "revOnto") (EVar "firstRev")) (EListLit)) (EVar "rest")))))
(DTypeSig false "foldList" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldList" ((PVar "f") (PVar "z") (PVar "xs")) (EMatch (EApp (EApp (EApp (EApp (EVar "foldChunk") (EVar "walkChunk")) (EVar "f")) (EVar "z")) (EVar "xs")) (arm (PTuple (PVar "acc") (PList)) () (EVar "acc")) (arm (PTuple (PVar "acc") (PVar "rest")) () (EApp (EApp (EApp (EVar "foldList") (EVar "f")) (EVar "acc")) (EVar "rest")))))
(DTypeSig false "foldChunk" (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyVar "b") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "foldChunk" (PWild PWild (PVar "acc") (PList)) (ETuple (EVar "acc") (EListLit)))
(DFunDef false "foldChunk" ((PLit (LInt 0)) PWild (PVar "acc") (PVar "xs")) (ETuple (EVar "acc") (EVar "xs")))
(DFunDef false "foldChunk" ((PVar "k") (PVar "f") (PVar "acc") (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EApp (EVar "foldChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "f")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "x"))) (EVar "xs")))
(DTypeSig false "untilList" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyCon "ControlFlow") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b")))))))
(DFunDef false "untilList" ((PVar "f") (PVar "st") (PVar "xs")) (EMatch (EApp (EApp (EApp (EApp (EVar "untilChunk") (EVar "walkChunk")) (EVar "f")) (EVar "st")) (EVar "xs")) (arm (PTuple (PCon "Continue" (PVar "acc")) (PAs "rest" (PCons PWild PWild))) () (EApp (EApp (EApp (EVar "untilList") (EVar "f")) (EApp (EVar "Continue") (EVar "acc"))) (EVar "rest"))) (arm (PTuple (PVar "done") PWild) () (EVar "done"))))
(DTypeSig false "untilChunk" (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyCon "ControlFlow") (TyVar "b")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "ControlFlow") (TyVar "b")) (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "untilChunk" (PWild PWild (PVar "st") (PList)) (ETuple (EVar "st") (EListLit)))
(DFunDef false "untilChunk" (PWild PWild (PCon "Break" (PVar "r")) (PVar "xs")) (ETuple (EApp (EVar "Break") (EVar "r")) (EVar "xs")))
(DFunDef false "untilChunk" ((PLit (LInt 0)) PWild (PVar "st") (PVar "xs")) (ETuple (EVar "st") (EVar "xs")))
(DFunDef false "untilChunk" ((PVar "k") (PVar "f") (PCon "Continue" (PVar "acc")) (PCons (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EApp (EVar "untilChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "f")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "x"))) (EVar "xs")))
(DTypeSig false "flowValue" (TyFun (TyApp (TyCon "ControlFlow") (TyVar "b")) (TyVar "b")))
(DFunDef false "flowValue" ((PCon "Continue" (PVar "r"))) (EVar "r"))
(DFunDef false "flowValue" ((PCon "Break" (PVar "r"))) (EVar "r"))
(DTypeSig false "sameSeq" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))))))
(DFunDef false "sameSeq" ((PList) (PAs "xb" (PCons PWild PWild)) (PVar "ys") (PVar "yb")) (EApp (EApp (EApp (EApp (EDictApp "sameSeq") (EApp (EApp (EVar "revOnto") (EVar "xb")) (EListLit))) (EListLit)) (EVar "ys")) (EVar "yb")))
(DFunDef false "sameSeq" ((PVar "xs") (PVar "xb") (PList) (PAs "yb" (PCons PWild PWild))) (EApp (EApp (EApp (EApp (EDictApp "sameSeq") (EVar "xs")) (EVar "xb")) (EApp (EApp (EVar "revOnto") (EVar "yb")) (EListLit))) (EListLit)))
(DFunDef false "sameSeq" ((PList) PWild (PList) PWild) (EVar "True"))
(DFunDef false "sameSeq" ((PList) PWild PWild PWild) (EVar "False"))
(DFunDef false "sameSeq" (PWild PWild (PList) PWild) (EVar "False"))
(DFunDef false "sameSeq" ((PVar "xs") (PVar "xb") (PVar "ys") (PVar "yb")) (EMatch (EApp (EApp (EApp (EDictApp "sameChunk") (EVar "walkChunk")) (EVar "xs")) (EVar "ys")) (arm (PTuple (PCon "False") PWild PWild) () (EVar "False")) (arm (PTuple (PCon "True") (PVar "xs2") (PVar "ys2")) () (EApp (EApp (EApp (EApp (EDictApp "sameSeq") (EVar "xs2")) (EVar "xb")) (EVar "ys2")) (EVar "yb")))))
(DTypeSig false "sameChunk" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyCon "Bool") (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))))
(DFunDef false "sameChunk" (PWild (PList) (PVar "ys")) (ETuple (EVar "True") (EListLit) (EVar "ys")))
(DFunDef false "sameChunk" (PWild (PVar "xs") (PList)) (ETuple (EVar "True") (EVar "xs") (EListLit)))
(DFunDef false "sameChunk" ((PLit (LInt 0)) (PVar "xs") (PVar "ys")) (ETuple (EVar "True") (EVar "xs") (EVar "ys")))
(DFunDef false "sameChunk" ((PVar "k") (PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EIf (EBinOp "==" (EVar "x") (EVar "y")) (EApp (EApp (EApp (EDictApp "sameChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EVar "xs")) (EVar "ys")) (ETuple (EVar "False") (EListLit) (EListLit))))
(DTypeSig false "elems" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "elems" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EApp (EApp (EVar "revOnto") (EApp (EApp (EVar "revOnto") (EVar "front")) (EListLit))) (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit))))
(DTypeSig false "rebalance" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a"))))
(DFunDef false "rebalance" ((PAs "d" (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "fn") (ELit (LInt 0))) (EBinOp ">" (EVar "bn") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EVar "bn") (EBinOp "/" (EVar "bn") (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "back2") (PVar "moved")) (EApp (EApp (EVar "splitList") (EVar "keep")) (EVar "back"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "bn") (EVar "keep"))) (EApp (EApp (EVar "revOnto") (EVar "moved")) (EListLit))) (EVar "keep")) (EVar "back2")))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "bn") (ELit (LInt 0))) (EBinOp ">" (EVar "fn") (ELit (LInt 1)))) (EBlock (DoLet false false (PVar "keep") (EBinOp "-" (EVar "fn") (EBinOp "/" (EVar "fn") (ELit (LInt 2))))) (DoLet false false (PTuple (PVar "front2") (PVar "moved")) (EApp (EApp (EVar "splitList") (EVar "keep")) (EVar "front"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "keep")) (EVar "front2")) (EBinOp "-" (EVar "fn") (EVar "keep"))) (EApp (EApp (EVar "revOnto") (EVar "moved")) (EListLit))))) (EIf (EVar "otherwise") (EVar "d") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a"))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") PWild) (EBinOp "+" (EVar "acc") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "xs"))) (DoLet false false (PTuple (PVar "front") (PVar "rest")) (EApp (EApp (EVar "splitList") (EBinOp "-" (EVar "n") (EBinOp "/" (EVar "n") (ELit (LInt 2))))) (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "n") (EBinOp "/" (EVar "n") (ELit (LInt 2))))) (EVar "front")) (EBinOp "/" (EVar "n") (ELit (LInt 2)))) (EApp (EApp (EVar "revOnto") (EVar "rest")) (EListLit))))))
(DTypeSig true "pushBack" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a")))))
(DFunDef false "pushBack" ((PVar "x") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front")) (EBinOp "+" (EVar "bn") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "back")))))
(DTypeSig true "pushFront" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Deque") (TyVar "a")))))
(DFunDef false "pushFront" ((PVar "x") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "+" (EVar "fn") (ELit (LInt 1)))) (EBinOp "::" (EVar "x") (EVar "front"))) (EVar "bn")) (EVar "back"))))
(DTypeSig true "popFront" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Deque") (TyVar "a"))))))
(DFunDef false "popFront" ((PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EMatch (EVar "front") (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EBinOp "-" (EVar "fn") (ELit (LInt 1)))) (EVar "rest")) (EVar "bn")) (EVar "back")))))) (arm (PList) () (EMatch (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit)) (arm (PList) () (EVar "None")) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "fromList") (EVar "rest")))))))))
(DTypeSig true "popBack" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Deque") (TyVar "a"))))))
(DFunDef false "popBack" ((PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EMatch (EVar "back") (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "rebalance") (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front")) (EBinOp "-" (EVar "bn") (ELit (LInt 1)))) (EVar "rest")))))) (arm (PList) () (EMatch (EApp (EApp (EVar "revOnto") (EVar "front")) (EListLit)) (arm (PList) () (EVar "None")) (arm (PCons (PVar "x") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "fromList") (EApp (EApp (EVar "revOnto") (EVar "rest")) (EListLit))))))))))
(DTypeSig true "peekFront" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peekFront" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EVar "front") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EMatch (EVar "back") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EVar "None"))))))
(DTypeSig true "peekBack" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peekBack" ((PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EVar "back") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EMatch (EVar "front") (arm (PCons (PVar "x") PWild) () (EApp (EVar "Some") (EVar "x"))) (arm (PList) () (EVar "None"))))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Deque") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Deque" (PVar "fn") PWild (PVar "bn") PWild)) (EBinOp "+" (EVar "fn") (EVar "bn")))
(DImpl true "Foldable" ((TyCon "Deque")) () ((im "fold" ((PVar "f") (PVar "z") (PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EApp (EApp (EApp (EVar "foldList") (EVar "f")) (EApp (EApp (EApp (EVar "foldList") (EVar "f")) (EVar "z")) (EVar "front"))) (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit)))) (im "foldRight" ((PVar "f") (PVar "z") (PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EVar "z")) (EVar "back"))) (EApp (EApp (EVar "revOnto") (EVar "front")) (EListLit)))) (im "foldMap" ((PVar "f") (PVar "d")) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EMethodRef "append") (EVar "m")) (EVar "acc")))) (EMethodRef "empty")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "d")))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "Deque" PWild (PVar "front") PWild (PVar "back"))) (EMatch (EApp (EApp (EApp (EVar "untilList") (EVar "f")) (EApp (EVar "Continue") (EVar "z"))) (EVar "front")) (arm (PCon "Continue" (PVar "acc")) () (EApp (EVar "flowValue") (EApp (EApp (EApp (EVar "untilList") (EVar "f")) (EApp (EVar "Continue") (EVar "acc"))) (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit))))) (arm (PCon "Break" (PVar "r")) () (EVar "r")))) (im "toList" ((PVar "d")) (EApp (EVar "elems") (EVar "d"))) (im "isEmpty" ((PVar "d")) (EBinOp "==" (EApp (EVar "size") (EVar "d")) (ELit (LInt 0)))) (im "length" ((PVar "d")) (EApp (EVar "size") (EVar "d")))))
(DImpl true "Mappable" ((TyCon "Deque")) () ((im "map" ((PVar "f") (PCon "Deque" (PVar "fn") (PVar "front") (PVar "bn") (PVar "back"))) (EBlock (DoLet false false (PVar "front2") (EApp (EApp (EVar "revOnto") (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "front"))) (EListLit))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Deque") (EVar "fn")) (EVar "front2")) (EVar "bn")) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "revOnto") (EVar "back")) (EListLit)))))))))
(DImpl true "Eq" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PAs "a" (PCon "Deque" PWild (PVar "fa") PWild (PVar "ba"))) (PAs "b" (PCon "Deque" PWild (PVar "fb") PWild (PVar "bb")))) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EApp (EDictApp "sameSeq") (EVar "fa")) (EVar "ba")) (EVar "fb")) (EVar "bb"))))))
(DImpl true "Debug" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "elems") (EVar "d"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyCon "Deque") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "d")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EVar "elems") (EVar "d"))))) (ELit (LString ""))))))
(DImpl true "Semigroup" ((TyApp (TyCon "Deque") (TyVar "a"))) () ((im "append" ((PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EApp (EVar "size") (EVar "b")) (EApp (EVar "size") (EVar "a"))) (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushBack") (EVar "x")) (EVar "acc")))) (EVar "a")) (EApp (EVar "elems") (EVar "b"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "foldList") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "pushFront") (EVar "x")) (EVar "acc")))) (EVar "b")) (EApp (EApp (EVar "revOnto") (EApp (EVar "elems") (EVar "a"))) (EListLit))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DImpl true "Monoid" ((TyApp (TyCon "Deque") (TyVar "a"))) () ((im "empty" () (EApp (EApp (EApp (EApp (EVar "Deque") (ELit (LInt 0))) (EListLit)) (ELit (LInt 0))) (EListLit)))))
