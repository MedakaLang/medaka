# META
source_lines=331
stages=DESUGAR,MARK
# SOURCE
{- | A persistent priority queue, smallest element first.

   `Heap a` holds elements ordered by `Ord`. `peek` and `size` take `O(1)`;
   `push`, `pop` and `merge` take `O(log n)` in the worst case, for every
   version of a heap; `fromList` takes `O(n)`. The `Foldable` instance
   visits the elements in ascending order, so `toList`, `fold` and `sum`
   work on a heap and `length` is `size`. Elements that compare equal come
   out in an unspecified order.

   A heap is a value: every operation returns a new heap and leaves its
   argument alone, so popping an old version again gives the same answer.
   A largest-first queue is a `Heap (Down a)`, with `list.Down`. To order by
   a comparison chosen at run time, build the heap with `fromListBy` or
   `emptyBy`; `push` and `pop` keep the order the heap was built with.
   `empty` and `append` come from `Monoid` and `Semigroup`: the empty heap
   and `merge`. A heap cannot find an element to change or remove it: when
   an entry's priority changes while it waits, use the `keyed_heap` module. -}

-- Representation: the comparison, the size, and a leftist tree made of
-- `Node rank element left right`. The rank of a tree is the length of its
-- right spine, and every node keeps the rank of its left child at least the
-- rank of its right child, so the right spine, along which `mergeT` walks,
-- has at most log2 (n + 1) nodes. The heap stores its comparison because
-- `Foldable`'s methods cannot ask for `Ord a`, and an ascending walk must
-- compare. `Natural` marks the element type's `compare`: there is one `Ord`
-- instance per type, so two such heaps order alike and `merge` can join
-- their trees. A caller's comparison cannot be compared with another, so
-- `merge` pushes the second heap's elements instead.
-- A walk over a whole heap runs under `loop`, which keeps the call depth
-- logarithmic in the number of steps; a plain recursion over 100,000
-- elements would overflow the evaluator's stack.

{- | The heap type. Build one with `fromList`, `empty` or `push`. -}
export data Heap a = Heap Origin (a -> a -> Ordering) Int (Tree a)

data Origin = Natural | Given

data Tree a = Leaf | Node Int a (Tree a) (Tree a)

rank : Tree a -> Int
rank Leaf = 0
rank (Node r _ _ _) = r

-- A node holding `x` over two subtrees, the higher-ranked one on the left.
node : a -> Tree a -> Tree a -> Tree a
node x a b =
  if rank a >= rank b then Node (rank b + 1) x a b else Node (rank a + 1) x b a

-- The tree holding the elements of both, smallest on top; on a tie the first
-- tree's element is the root.
mergeT : (a -> a -> Ordering) -> Tree a -> Tree a -> Tree a
mergeT _ Leaf t = t
mergeT _ t Leaf = t
mergeT cmp (t1@(Node _ x l1 r1)) (t2@(Node _ y l2 r2)) = match cmp x y
  Gt => node y l2 (mergeT cmp t1 r2)
  _ => node x l1 (mergeT cmp r1 t2)

-- The tree of `arr[lo..hi)`: split in half and merge the halves, so the
-- depth is log n and the total work is O(n).
-- A where-local `go` closing over `arr` and `cmp` is slower under `medaka run`.
build : (a -> a -> Ordering) -> Array a -> Int -> Int -> Tree a
-- lint-disable-next-line rule-threaded-invariant
build cmp arr lo hi
  | hi <= lo = Leaf
  | hi - lo == 1 = Node 1 arr[lo] Leaf Leaf
  | otherwise =
    let mid = lo + (hi - lo) / 2
    mergeT cmp (build cmp arr lo mid) (build cmp arr mid hi)

isLeaf : Tree a -> Bool
isLeaf Leaf = True
isLeaf _ = False

-- Runs `step` from `st0` until `done` holds. The call depth is logarithmic
-- in the number of steps: a direct loop of at most 256 steps under a
-- driver that doubles the span each level. `graph` drives its walks by the
-- same rule. This copy is private, and sharing it would be an export outside
-- the approved surface.
loop : (s -> Bool) -> (s -> <e> s) -> s -> <e> s
-- lint-disable-next-line rule-duplicate-body
loop done step st0 = go 0 st0
  where
    go d st = if done st then st else go (d + 1) (levels d st)
    levels d st
      | done st = st
      | d == 0 = chunk 256 st
      | otherwise = levels (d - 1) (levels (d - 1) st)
    chunk k st = if k <= 0 || done st then st else chunk (k - 1) (step st)

-- One step of the ascending walk: fold the root in, continue with the
-- tree that is left.
foldStep : (a -> a -> Ordering) ->
  (b -> a -> <e> b) ->
  (b, Tree a) ->
  <e> (b, Tree a)
foldStep cmp f (z, t) = match t
  Leaf => (z, Leaf)
  Node _ x l r => (f z x, mergeT cmp l r)

-- The elements in ascending order, as an array.
ascendingArray : Heap a -> Array a
ascendingArray (Heap _ cmp n t) = match t
  Leaf => arrayFromList []
  Node _ first _ _ =>
    let out = arrayMake n first
    let filled = loop (st => isLeaf (snd st)) (place cmp out) (0, t)
    match filled
      (_, _) => out

-- Writes the root at position `i` of the array and continues with the rest.
place : (a -> a -> Ordering) -> Array a -> (Int, Tree a) -> (Int, Tree a)
place cmp out (i, t) = match t
  Leaf => (i, Leaf)
  Node _ x l r =>
    arraySetUnsafe i x out
    (i + 1, mergeT cmp l r)

-- The state of `foldUntil`'s walk: the accumulator and the tree still to
-- visit, or the result once the step has broken.
data Until b a = Going b (Tree a) | Stopped b

-- One step of the ascending walk for `foldUntil`.
untilStep : (a -> a -> Ordering) ->
  (b -> a -> <e> ControlFlow b) ->
  Until b a ->
  <e> Until b a
untilStep _ _ (Going z Leaf) = Stopped z
untilStep cmp f (Going z (Node _ x l r)) = match f z x
  Continue z' => Going z' (mergeT cmp l r)
  Break result => Stopped result
untilStep _ _ st = st

isStopped : Until b a -> Bool
isStopped (Stopped _) = True
isStopped _ = False

-- The right fold of the array, from its last position to its first.
foldDescending : (a -> b -> <e> b) -> b -> Array a -> <e> b
foldDescending f z arr =
  fst
    (loop
      (st => snd st < 0)
      (st => (f arr[snd st] (fst st), snd st - 1))
      (z, arrayLength arr - 1))

-- `fromList [x, ...]` with each element shown by `show`, smallest first. The
-- pieces are consed on from the last element backwards, which stays within
-- the call-depth limit that `debug` of a 100,000-element list would not.
render : (a -> String) -> Heap a -> String
render show h =
  "fromList [\{stringConcat (foldDescending (piece show) [] (ascendingArray h))}]"

piece : (a -> String) -> a -> List String -> List String
piece show x [] = [show x]
piece show x acc = show x :: ", " :: acc

-- The state of the lockstep walk over two heaps: what is left of each tree,
-- and whether every pair of elements so far was equal.
data Lockstep a = Lockstep (Tree a) (Tree a) Bool

-- One step of the lockstep walk: compare the two roots and continue with what
-- is left of each.
sameStep : (a -> a -> Ordering) ->
  (a -> a -> Ordering) ->
  (a -> a -> Bool) ->
  Lockstep a ->
  Lockstep a
sameStep ca cb same (Lockstep l r _) = match (l, r)
  (Node _ x l1 r1, Node _ y l2 r2) =>
    Lockstep (mergeT ca l1 r1) (mergeT cb l2 r2) (same x y)
  _ => Lockstep Leaf Leaf False

sameDone : Lockstep a -> Bool
sameDone (Lockstep l _ ok) = not ok || isLeaf l

-- Whether two heaps of equal size give equal elements at every position of
-- their ascending walks. Stops at the first difference.
sameAscending : (a -> a -> Bool) -> Heap a -> Heap a -> Bool
sameAscending same (Heap _ ca _ ta) (Heap _ cb _ tb) =
  let ended = loop sameDone (sameStep ca cb same) (Lockstep ta tb True)
  match ended
    Lockstep _ _ ok => ok

{- | A heap holding the elements of a list, in `O(n)`.

   > toList (fromList [3, 1, 2])
   [1, 2, 3] -}
export
fromList : Ord a => List a -> Heap a
fromList xs =
  let arr = arrayFromList xs
  Heap Natural compare (arrayLength arr) (build compare arr 0 (arrayLength arr))

{- | A heap holding the elements of a list, smallest first by `cmp`, in `O(n)`.

   `cmp` must be a total order. Elements it ranks equal come out in an
   unspecified order.

   > toList (fromListBy (a b => compare b a) [3, 1, 2])
   [3, 2, 1] -}
export
fromListBy : (a -> a -> Ordering) -> List a -> Heap a
fromListBy cmp xs =
  let arr = arrayFromList xs
  Heap Given cmp (arrayLength arr) (build cmp arr 0 (arrayLength arr))

{- | The empty heap ordered by `cmp`, smallest first.

   > toList (push "bb" (push "a" (emptyBy (a b => compare (stringLength b) (stringLength a)))))
   ["bb", "a"] -}
export
emptyBy : (a -> a -> Ordering) -> Heap a
emptyBy cmp = Heap Given cmp 0 Leaf

{- | Add an element, in `O(log n)`.

   > toList (push 0 (fromList [3, 1, 2]))
   [0, 1, 2, 3] -}
export
push : a -> Heap a -> Heap a
push x (Heap origin cmp n t) =
  Heap origin cmp (n + 1) (mergeT cmp (Node 1 x Leaf Leaf) t)

{- | The smallest element and the heap without it, or `None` when empty, in
   `O(log n)`.

   > map fst (pop (fromList [3, 1, 2]))
   Some 1
   > map (toList << snd) (pop (fromList [3, 1, 2]))
   Some [2, 3] -}
export
pop : Heap a -> Option (a, Heap a)
pop (Heap origin cmp n t) = match t
  Leaf => None
  Node _ x l r => Some (x, Heap origin cmp (n - 1) (mergeT cmp l r))

{- | The smallest element, or `None` when empty, in `O(1)`.

   > peek (fromList [3, 1, 2])
   Some 1 -}
export
peek : Heap a -> Option a
peek (Heap _ _ _ t) = match t
  Leaf => None
  Node _ x _ _ => Some x

{- | A heap holding the elements of both, in `O(log n)`.

   The result is ordered like the first heap, or like the second when the
   first is empty. When either was built with `fromListBy` or `emptyBy`,
   the second heap's elements are pushed one at a time, in `O(m log n)`.

   > toList (merge (fromList [1, 4]) (fromList [2, 3]))
   [1, 2, 3, 4] -}
export
merge : Heap a -> Heap a -> Heap a
merge (Heap Natural cmp n1 t1) (Heap Natural _ n2 t2) =
  Heap Natural cmp (n1 + n2) (mergeT cmp t1 t2)
merge first second
  | size first == 0 = second
  | otherwise = fold (h x => push x h) first second

{- | The number of elements, in `O(1)`.

   > size (fromList [3, 1, 2])
   3 -}
export
size : Heap a -> Int
size (Heap _ _ n _) = n

{- | `fold` and `toList` visit the elements from smallest to largest, and
   `foldRight` combines from the largest down. `foldUntil` walks upward and
   stops at the first `Break`. `length` is `size`.

   > fold (acc x => acc * 10 + x) 0 (fromList [3, 1, 2])
   123
   > foldRight (x acc => acc * 10 + x) 0 (fromList [3, 1, 2])
   321 -}
export impl Foldable Heap where
  fold f z (Heap _ cmp _ t) =
    fst (loop (st => isLeaf (snd st)) (foldStep cmp f) (z, t))
  foldRight f z h = foldDescending f z (ascendingArray h)
  foldMap f h =
    foldDescending (x acc => append (f x) acc) empty (ascendingArray h)
  foldUntil f z (Heap _ cmp _ t) =
    match loop isStopped (untilStep cmp f) (Going z t)
      Going result _ => result
      Stopped result => result
  toList h = foldDescending (::) [] (ascendingArray h)
  isEmpty h = size h == 0
  length h = size h

{- | Two heaps are equal when they hold equal elements, whatever the shape of
   their trees. The comparison walks the two ascending sequences, so it
   assumes the element type's `compare` agrees with `==`: with a coarser
   `Ord`, such as a key-only priority, two heaps of the same elements can
   compare unequal.

   > eq (push 1 (fromList [2, 3])) (fromList [3, 2, 1])
   True -}
export impl Eq (Heap a) requires Eq a where
  eq a b = size a == size b && sameAscending eq a b

{- | `debug` renders a heap as `fromList [x, ...]`, smallest first.

   > debug (fromList [3, 1, 2])
   "fromList [1, 2, 3]" -}
export impl Debug (Heap a) requires Debug a where
  debug h = render debug h

{- | `display` renders a heap as `fromList [x, ...]`, smallest first, with the
   elements in their own `display` form.

   > display (fromList ["b", "a"])
   "fromList [a, b]" -}
export impl Display (Heap a) requires Display a where
  display h = render display h

{- | `append` is `merge`.

   > toList (append (fromList [1, 3]) (fromList [2]))
   [1, 2, 3] -}
export impl Semigroup (Heap a) requires Ord a where
  append a b = merge a b

{- | The empty heap is the identity for `append`.

   > size (empty : Heap Int)
   0 -}
export impl Monoid (Heap a) requires Ord a where
  empty = Heap Natural compare 0 Leaf
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DData Abstract "Heap" ("a") ((variant "Heap" (ConPos (TyCon "Origin") (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyCon "Int") (TyApp (TyCon "Tree") (TyVar "a"))))) ())
(DData Private "Origin" () ((variant "Natural" (ConPos)) (variant "Given" (ConPos))) ())
(DData Private "Tree" ("a") ((variant "Leaf" (ConPos)) (variant "Node" (ConPos (TyCon "Int") (TyVar "a") (TyApp (TyCon "Tree") (TyVar "a")) (TyApp (TyCon "Tree") (TyVar "a"))))) ())
(DTypeSig false "rank" (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyCon "Int")))
(DFunDef false "rank" ((PCon "Leaf")) (ELit (LInt 0)))
(DFunDef false "rank" ((PCon "Node" (PVar "r") PWild PWild PWild)) (EVar "r"))
(DTypeSig false "node" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyApp (TyCon "Tree") (TyVar "a"))))))
(DFunDef false "node" ((PVar "x") (PVar "a") (PVar "b")) (EIf (EBinOp ">=" (EApp (EVar "rank") (EVar "a")) (EApp (EVar "rank") (EVar "b"))) (EApp (EApp (EApp (EApp (EVar "Node") (EBinOp "+" (EApp (EVar "rank") (EVar "b")) (ELit (LInt 1)))) (EVar "x")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "Node") (EBinOp "+" (EApp (EVar "rank") (EVar "a")) (ELit (LInt 1)))) (EVar "x")) (EVar "b")) (EVar "a"))))
(DTypeSig false "mergeT" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyApp (TyCon "Tree") (TyVar "a"))))))
(DFunDef false "mergeT" (PWild (PCon "Leaf") (PVar "t")) (EVar "t"))
(DFunDef false "mergeT" (PWild (PVar "t") (PCon "Leaf")) (EVar "t"))
(DFunDef false "mergeT" ((PVar "cmp") (PAs "t1" (PCon "Node" PWild (PVar "x") (PVar "l1") (PVar "r1"))) (PAs "t2" (PCon "Node" PWild (PVar "y") (PVar "l2") (PVar "r2")))) (EMatch (EApp (EApp (EVar "cmp") (EVar "x")) (EVar "y")) (arm (PCon "Gt") () (EApp (EApp (EApp (EVar "node") (EVar "y")) (EVar "l2")) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "t1")) (EVar "r2")))) (arm PWild () (EApp (EApp (EApp (EVar "node") (EVar "x")) (EVar "l1")) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "r1")) (EVar "t2"))))))
(DTypeSig false "build" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Tree") (TyVar "a")))))))
(DFunDef false "build" ((PVar "cmp") (PVar "arr") (PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "Leaf") (EIf (EBinOp "==" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "Node") (ELit (LInt 1))) (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "lo"))) (EVar "Leaf")) (EVar "Leaf")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EApp (EApp (EApp (EApp (EVar "build") (EVar "cmp")) (EVar "arr")) (EVar "lo")) (EVar "mid"))) (EApp (EApp (EApp (EApp (EVar "build") (EVar "cmp")) (EVar "arr")) (EVar "mid")) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isLeaf" (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isLeaf" ((PCon "Leaf")) (EVar "True"))
(DFunDef false "isLeaf" (PWild) (EVar "False"))
(DTypeSig false "loop" (TyFun (TyFun (TyVar "s") (TyCon "Bool")) (TyFun (TyFun (TyVar "s") (TyEffect () (Some "e") (TyVar "s"))) (TyFun (TyVar "s") (TyEffect () (Some "e") (TyVar "s"))))))
(DFunDef false "loop" ((PVar "done") (PVar "step") (PVar "st0")) (ELetGroup ((lgb "go" (clause ((PVar "d") (PVar "st")) (EIf (EApp (EVar "done") (EVar "st")) (EVar "st") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EApp (EApp (EVar "levels") (EVar "d")) (EVar "st")))))) (lgb "levels" (clause ((PVar "d") (PVar "st")) (EIf (EApp (EVar "done") (EVar "st")) (EVar "st") (EIf (EBinOp "==" (EVar "d") (ELit (LInt 0))) (EApp (EApp (EVar "chunk") (ELit (LInt 256))) (EVar "st")) (EIf (EVar "otherwise") (EApp (EApp (EVar "levels") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EApp (EApp (EVar "levels") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "st"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "chunk" (clause ((PVar "k") (PVar "st")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EApp (EVar "done") (EVar "st"))) (EVar "st") (EApp (EApp (EVar "chunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "step") (EVar "st"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "st0"))))
(DTypeSig false "foldStep" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyTuple (TyVar "b") (TyApp (TyCon "Tree") (TyVar "a"))) (TyEffect () (Some "e") (TyTuple (TyVar "b") (TyApp (TyCon "Tree") (TyVar "a"))))))))
(DFunDef false "foldStep" ((PVar "cmp") (PVar "f") (PTuple (PVar "z") (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (ETuple (EVar "z") (EVar "Leaf"))) (arm (PCon "Node" PWild (PVar "x") (PVar "l") (PVar "r")) () (ETuple (EApp (EApp (EVar "f") (EVar "z")) (EVar "x")) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "l")) (EVar "r"))))))
(DTypeSig false "ascendingArray" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "ascendingArray" ((PCon "Heap" PWild (PVar "cmp") (PVar "n") (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (EApp (EVar "arrayFromList") (EListLit))) (arm (PCon "Node" PWild (PVar "first") PWild PWild) () (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "first"))) (DoLet false false (PVar "filled") (EApp (EApp (EApp (EVar "loop") (ELam ((PVar "st")) (EApp (EVar "isLeaf") (EApp (EVar "snd") (EVar "st"))))) (EApp (EApp (EVar "place") (EVar "cmp")) (EVar "out"))) (ETuple (ELit (LInt 0)) (EVar "t")))) (DoExpr (EMatch (EVar "filled") (arm (PTuple PWild PWild) () (EVar "out"))))))))
(DTypeSig false "place" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "Tree") (TyVar "a"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Tree") (TyVar "a")))))))
(DFunDef false "place" ((PVar "cmp") (PVar "out") (PTuple (PVar "i") (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (ETuple (EVar "i") (EVar "Leaf"))) (arm (PCon "Node" PWild (PVar "x") (PVar "l") (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "x")) (EVar "out"))) (DoExpr (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "l")) (EVar "r"))))))))
(DData Private "Until" ("b" "a") ((variant "Going" (ConPos (TyVar "b") (TyApp (TyCon "Tree") (TyVar "a")))) (variant "Stopped" (ConPos (TyVar "b")))) ())
(DTypeSig false "untilStep" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyApp (TyCon "Until") (TyVar "b")) (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Until") (TyVar "b")) (TyVar "a")))))))
(DFunDef false "untilStep" (PWild PWild (PCon "Going" (PVar "z") (PCon "Leaf"))) (EApp (EVar "Stopped") (EVar "z")))
(DFunDef false "untilStep" ((PVar "cmp") (PVar "f") (PCon "Going" (PVar "z") (PCon "Node" PWild (PVar "x") (PVar "l") (PVar "r")))) (EMatch (EApp (EApp (EVar "f") (EVar "z")) (EVar "x")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EVar "Going") (EVar "z'")) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "l")) (EVar "r")))) (arm (PCon "Break" (PVar "result")) () (EApp (EVar "Stopped") (EVar "result")))))
(DFunDef false "untilStep" (PWild PWild (PVar "st")) (EVar "st"))
(DTypeSig false "isStopped" (TyFun (TyApp (TyApp (TyCon "Until") (TyVar "b")) (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isStopped" ((PCon "Stopped" PWild)) (EVar "True"))
(DFunDef false "isStopped" (PWild) (EVar "False"))
(DTypeSig false "foldDescending" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldDescending" ((PVar "f") (PVar "z") (PVar "arr")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "loop") (ELam ((PVar "st")) (EBinOp "<" (EApp (EVar "snd") (EVar "st")) (ELit (LInt 0))))) (ELam ((PVar "st")) (ETuple (EApp (EApp (EVar "f") (EApp (EApp (EVar "$core.index") (EVar "arr")) (EApp (EVar "snd") (EVar "st")))) (EApp (EVar "fst") (EVar "st"))) (EBinOp "-" (EApp (EVar "snd") (EVar "st")) (ELit (LInt 1)))))) (ETuple (EVar "z") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))))))
(DTypeSig false "render" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyCon "String"))))
(DFunDef false "render" ((PVar "show") (PVar "h")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList [")) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EApp (EVar "foldDescending") (EApp (EVar "piece") (EVar "show"))) (EListLit)) (EApp (EVar "ascendingArray") (EVar "h")))))) (ELit (LString "]"))))
(DTypeSig false "piece" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "piece" ((PVar "show") (PVar "x") (PList)) (EListLit (EApp (EVar "show") (EVar "x"))))
(DFunDef false "piece" ((PVar "show") (PVar "x") (PVar "acc")) (EBinOp "::" (EApp (EVar "show") (EVar "x")) (EBinOp "::" (ELit (LString ", ")) (EVar "acc"))))
(DData Private "Lockstep" ("a") ((variant "Lockstep" (ConPos (TyApp (TyCon "Tree") (TyVar "a")) (TyApp (TyCon "Tree") (TyVar "a")) (TyCon "Bool")))) ())
(DTypeSig false "sameStep" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Lockstep") (TyVar "a")) (TyApp (TyCon "Lockstep") (TyVar "a")))))))
(DFunDef false "sameStep" ((PVar "ca") (PVar "cb") (PVar "same") (PCon "Lockstep" (PVar "l") (PVar "r") PWild)) (EMatch (ETuple (EVar "l") (EVar "r")) (arm (PTuple (PCon "Node" PWild (PVar "x") (PVar "l1") (PVar "r1")) (PCon "Node" PWild (PVar "y") (PVar "l2") (PVar "r2"))) () (EApp (EApp (EApp (EVar "Lockstep") (EApp (EApp (EApp (EVar "mergeT") (EVar "ca")) (EVar "l1")) (EVar "r1"))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cb")) (EVar "l2")) (EVar "r2"))) (EApp (EApp (EVar "same") (EVar "x")) (EVar "y")))) (arm PWild () (EApp (EApp (EApp (EVar "Lockstep") (EVar "Leaf")) (EVar "Leaf")) (EVar "False")))))
(DTypeSig false "sameDone" (TyFun (TyApp (TyCon "Lockstep") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "sameDone" ((PCon "Lockstep" (PVar "l") PWild (PVar "ok"))) (EBinOp "||" (EApp (EVar "not") (EVar "ok")) (EApp (EVar "isLeaf") (EVar "l"))))
(DTypeSig false "sameAscending" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "sameAscending" ((PVar "same") (PCon "Heap" PWild (PVar "ca") PWild (PVar "ta")) (PCon "Heap" PWild (PVar "cb") PWild (PVar "tb"))) (EBlock (DoLet false false (PVar "ended") (EApp (EApp (EApp (EVar "loop") (EVar "sameDone")) (EApp (EApp (EApp (EVar "sameStep") (EVar "ca")) (EVar "cb")) (EVar "same"))) (EApp (EApp (EApp (EVar "Lockstep") (EVar "ta")) (EVar "tb")) (EVar "True")))) (DoExpr (EMatch (EVar "ended") (arm (PCon "Lockstep" PWild PWild (PVar "ok")) () (EVar "ok"))))))
(DTypeSig true "fromList" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Heap") (TyVar "a")))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Natural")) (EVar "compare")) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "build") (EVar "compare")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr")))))))
(DTypeSig true "fromListBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Heap") (TyVar "a")))))
(DFunDef false "fromListBy" ((PVar "cmp") (PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Given")) (EVar "cmp")) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "build") (EVar "cmp")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr")))))))
(DTypeSig true "emptyBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyApp (TyCon "Heap") (TyVar "a"))))
(DFunDef false "emptyBy" ((PVar "cmp")) (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Given")) (EVar "cmp")) (ELit (LInt 0))) (EVar "Leaf")))
(DTypeSig true "push" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Heap") (TyVar "a")))))
(DFunDef false "push" ((PVar "x") (PCon "Heap" (PVar "origin") (PVar "cmp") (PVar "n") (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "origin")) (EVar "cmp")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EApp (EApp (EApp (EApp (EVar "Node") (ELit (LInt 1))) (EVar "x")) (EVar "Leaf")) (EVar "Leaf"))) (EVar "t"))))
(DTypeSig true "pop" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Heap") (TyVar "a"))))))
(DFunDef false "pop" ((PCon "Heap" (PVar "origin") (PVar "cmp") (PVar "n") (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (EVar "None")) (arm (PCon "Node" PWild (PVar "x") (PVar "l") (PVar "r")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "origin")) (EVar "cmp")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "l")) (EVar "r"))))))))
(DTypeSig true "peek" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peek" ((PCon "Heap" PWild PWild PWild (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (EVar "None")) (arm (PCon "Node" PWild (PVar "x") PWild PWild) () (EApp (EVar "Some") (EVar "x")))))
(DTypeSig true "merge" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Heap") (TyVar "a")))))
(DFunDef false "merge" ((PCon "Heap" (PCon "Natural") (PVar "cmp") (PVar "n1") (PVar "t1")) (PCon "Heap" (PCon "Natural") PWild (PVar "n2") (PVar "t2"))) (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Natural")) (EVar "cmp")) (EBinOp "+" (EVar "n1") (EVar "n2"))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "t1")) (EVar "t2"))))
(DFunDef false "merge" ((PVar "first") (PVar "second")) (EIf (EBinOp "==" (EApp (EVar "size") (EVar "first")) (ELit (LInt 0))) (EVar "second") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "h") (PVar "x")) (EApp (EApp (EVar "push") (EVar "x")) (EVar "h")))) (EVar "first")) (EVar "second")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Heap" PWild PWild (PVar "n") PWild)) (EVar "n"))
(DImpl true "Foldable" ((TyCon "Heap")) () ((im "fold" ((PVar "f") (PVar "z") (PCon "Heap" PWild (PVar "cmp") PWild (PVar "t"))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "loop") (ELam ((PVar "st")) (EApp (EVar "isLeaf") (EApp (EVar "snd") (EVar "st"))))) (EApp (EApp (EVar "foldStep") (EVar "cmp")) (EVar "f"))) (ETuple (EVar "z") (EVar "t"))))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "h")) (EApp (EApp (EApp (EVar "foldDescending") (EVar "f")) (EVar "z")) (EApp (EVar "ascendingArray") (EVar "h")))) (im "foldMap" ((PVar "f") (PVar "h")) (EApp (EApp (EApp (EVar "foldDescending") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EVar "append") (EApp (EVar "f") (EVar "x"))) (EVar "acc")))) (EVar "empty")) (EApp (EVar "ascendingArray") (EVar "h")))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "Heap" PWild (PVar "cmp") PWild (PVar "t"))) (EMatch (EApp (EApp (EApp (EVar "loop") (EVar "isStopped")) (EApp (EApp (EVar "untilStep") (EVar "cmp")) (EVar "f"))) (EApp (EApp (EVar "Going") (EVar "z")) (EVar "t"))) (arm (PCon "Going" (PVar "result") PWild) () (EVar "result")) (arm (PCon "Stopped" (PVar "result")) () (EVar "result")))) (im "toList" ((PVar "h")) (EApp (EApp (EApp (EVar "foldDescending") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EApp (EVar "ascendingArray") (EVar "h")))) (im "isEmpty" ((PVar "h")) (EBinOp "==" (EApp (EVar "size") (EVar "h")) (ELit (LInt 0)))) (im "length" ((PVar "h")) (EApp (EVar "size") (EVar "h")))))
(DImpl true "Eq" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "sameAscending") (EVar "eq")) (EVar "a")) (EVar "b"))))))
(DImpl true "Debug" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "h")) (EApp (EApp (EVar "render") (EVar "debug")) (EVar "h")))))
(DImpl true "Display" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "h")) (EApp (EApp (EVar "render") (EVar "display")) (EVar "h")))))
(DImpl true "Semigroup" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "merge") (EVar "a")) (EVar "b")))))
(DImpl true "Monoid" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "empty" () (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Natural")) (EVar "compare")) (ELit (LInt 0))) (EVar "Leaf")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DData Abstract "Heap" ("a") ((variant "Heap" (ConPos (TyCon "Origin") (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyCon "Int") (TyApp (TyCon "Tree") (TyVar "a"))))) ())
(DData Private "Origin" () ((variant "Natural" (ConPos)) (variant "Given" (ConPos))) ())
(DData Private "Tree" ("a") ((variant "Leaf" (ConPos)) (variant "Node" (ConPos (TyCon "Int") (TyVar "a") (TyApp (TyCon "Tree") (TyVar "a")) (TyApp (TyCon "Tree") (TyVar "a"))))) ())
(DTypeSig false "rank" (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyCon "Int")))
(DFunDef false "rank" ((PCon "Leaf")) (ELit (LInt 0)))
(DFunDef false "rank" ((PCon "Node" (PVar "r") PWild PWild PWild)) (EVar "r"))
(DTypeSig false "node" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyApp (TyCon "Tree") (TyVar "a"))))))
(DFunDef false "node" ((PVar "x") (PVar "a") (PVar "b")) (EIf (EBinOp ">=" (EApp (EVar "rank") (EVar "a")) (EApp (EVar "rank") (EVar "b"))) (EApp (EApp (EApp (EApp (EVar "Node") (EBinOp "+" (EApp (EVar "rank") (EVar "b")) (ELit (LInt 1)))) (EVar "x")) (EVar "a")) (EVar "b")) (EApp (EApp (EApp (EApp (EVar "Node") (EBinOp "+" (EApp (EVar "rank") (EVar "a")) (ELit (LInt 1)))) (EVar "x")) (EVar "b")) (EVar "a"))))
(DTypeSig false "mergeT" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyApp (TyCon "Tree") (TyVar "a"))))))
(DFunDef false "mergeT" (PWild (PCon "Leaf") (PVar "t")) (EVar "t"))
(DFunDef false "mergeT" (PWild (PVar "t") (PCon "Leaf")) (EVar "t"))
(DFunDef false "mergeT" ((PVar "cmp") (PAs "t1" (PCon "Node" PWild (PVar "x") (PVar "l1") (PVar "r1"))) (PAs "t2" (PCon "Node" PWild (PVar "y") (PVar "l2") (PVar "r2")))) (EMatch (EApp (EApp (EVar "cmp") (EVar "x")) (EVar "y")) (arm (PCon "Gt") () (EApp (EApp (EApp (EVar "node") (EVar "y")) (EVar "l2")) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "t1")) (EVar "r2")))) (arm PWild () (EApp (EApp (EApp (EVar "node") (EVar "x")) (EVar "l1")) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "r1")) (EVar "t2"))))))
(DTypeSig false "build" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Tree") (TyVar "a")))))))
(DFunDef false "build" ((PVar "cmp") (PVar "arr") (PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "Leaf") (EIf (EBinOp "==" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "Node") (ELit (LInt 1))) (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "lo"))) (EVar "Leaf")) (EVar "Leaf")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EApp (EApp (EApp (EApp (EVar "build") (EVar "cmp")) (EVar "arr")) (EVar "lo")) (EVar "mid"))) (EApp (EApp (EApp (EApp (EVar "build") (EVar "cmp")) (EVar "arr")) (EVar "mid")) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "isLeaf" (TyFun (TyApp (TyCon "Tree") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isLeaf" ((PCon "Leaf")) (EVar "True"))
(DFunDef false "isLeaf" (PWild) (EVar "False"))
(DTypeSig false "loop" (TyFun (TyFun (TyVar "s") (TyCon "Bool")) (TyFun (TyFun (TyVar "s") (TyEffect () (Some "e") (TyVar "s"))) (TyFun (TyVar "s") (TyEffect () (Some "e") (TyVar "s"))))))
(DFunDef false "loop" ((PVar "done") (PVar "step") (PVar "st0")) (ELetGroup ((lgb "go" (clause ((PVar "d") (PVar "st")) (EIf (EApp (EVar "done") (EVar "st")) (EVar "st") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EApp (EApp (EVar "levels") (EVar "d")) (EVar "st")))))) (lgb "levels" (clause ((PVar "d") (PVar "st")) (EIf (EApp (EVar "done") (EVar "st")) (EVar "st") (EIf (EBinOp "==" (EVar "d") (ELit (LInt 0))) (EApp (EApp (EVar "chunk") (ELit (LInt 256))) (EVar "st")) (EIf (EVar "otherwise") (EApp (EApp (EVar "levels") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EApp (EApp (EVar "levels") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "st"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "chunk" (clause ((PVar "k") (PVar "st")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EApp (EVar "done") (EVar "st"))) (EVar "st") (EApp (EApp (EVar "chunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "step") (EVar "st"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "st0"))))
(DTypeSig false "foldStep" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyTuple (TyVar "b") (TyApp (TyCon "Tree") (TyVar "a"))) (TyEffect () (Some "e") (TyTuple (TyVar "b") (TyApp (TyCon "Tree") (TyVar "a"))))))))
(DFunDef false "foldStep" ((PVar "cmp") (PVar "f") (PTuple (PVar "z") (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (ETuple (EVar "z") (EVar "Leaf"))) (arm (PCon "Node" PWild (PVar "x") (PVar "l") (PVar "r")) () (ETuple (EApp (EApp (EVar "f") (EVar "z")) (EVar "x")) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "l")) (EVar "r"))))))
(DTypeSig false "ascendingArray" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Array") (TyVar "a"))))
(DFunDef false "ascendingArray" ((PCon "Heap" PWild (PVar "cmp") (PVar "n") (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (EApp (EVar "arrayFromList") (EListLit))) (arm (PCon "Node" PWild (PVar "first") PWild PWild) () (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "first"))) (DoLet false false (PVar "filled") (EApp (EApp (EApp (EVar "loop") (ELam ((PVar "st")) (EApp (EVar "isLeaf") (EApp (EVar "snd") (EVar "st"))))) (EApp (EApp (EVar "place") (EVar "cmp")) (EVar "out"))) (ETuple (ELit (LInt 0)) (EVar "t")))) (DoExpr (EMatch (EVar "filled") (arm (PTuple PWild PWild) () (EVar "out"))))))))
(DTypeSig false "place" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyTuple (TyCon "Int") (TyApp (TyCon "Tree") (TyVar "a"))) (TyTuple (TyCon "Int") (TyApp (TyCon "Tree") (TyVar "a")))))))
(DFunDef false "place" ((PVar "cmp") (PVar "out") (PTuple (PVar "i") (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (ETuple (EVar "i") (EVar "Leaf"))) (arm (PCon "Node" PWild (PVar "x") (PVar "l") (PVar "r")) () (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "x")) (EVar "out"))) (DoExpr (ETuple (EBinOp "+" (EVar "i") (ELit (LInt 1))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "l")) (EVar "r"))))))))
(DData Private "Until" ("b" "a") ((variant "Going" (ConPos (TyVar "b") (TyApp (TyCon "Tree") (TyVar "a")))) (variant "Stopped" (ConPos (TyVar "b")))) ())
(DTypeSig false "untilStep" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyApp (TyCon "Until") (TyVar "b")) (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Until") (TyVar "b")) (TyVar "a")))))))
(DFunDef false "untilStep" (PWild PWild (PCon "Going" (PVar "z") (PCon "Leaf"))) (EApp (EVar "Stopped") (EVar "z")))
(DFunDef false "untilStep" ((PVar "cmp") (PVar "f") (PCon "Going" (PVar "z") (PCon "Node" PWild (PVar "x") (PVar "l") (PVar "r")))) (EMatch (EApp (EApp (EVar "f") (EVar "z")) (EVar "x")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EVar "Going") (EVar "z'")) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "l")) (EVar "r")))) (arm (PCon "Break" (PVar "result")) () (EApp (EVar "Stopped") (EVar "result")))))
(DFunDef false "untilStep" (PWild PWild (PVar "st")) (EVar "st"))
(DTypeSig false "isStopped" (TyFun (TyApp (TyApp (TyCon "Until") (TyVar "b")) (TyVar "a")) (TyCon "Bool")))
(DFunDef false "isStopped" ((PCon "Stopped" PWild)) (EVar "True"))
(DFunDef false "isStopped" (PWild) (EVar "False"))
(DTypeSig false "foldDescending" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldDescending" ((PVar "f") (PVar "z") (PVar "arr")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "loop") (ELam ((PVar "st")) (EBinOp "<" (EApp (EVar "snd") (EVar "st")) (ELit (LInt 0))))) (ELam ((PVar "st")) (ETuple (EApp (EApp (EVar "f") (EApp (EApp (EVar "$core.index") (EVar "arr")) (EApp (EVar "snd") (EVar "st")))) (EApp (EVar "fst") (EVar "st"))) (EBinOp "-" (EApp (EVar "snd") (EVar "st")) (ELit (LInt 1)))))) (ETuple (EVar "z") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))))))
(DTypeSig false "render" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyCon "String"))))
(DFunDef false "render" ((PVar "show") (PVar "h")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList [")) (EApp (EVar "$core.display") (EApp (EVar "stringConcat") (EApp (EApp (EApp (EVar "foldDescending") (EApp (EVar "piece") (EVar "show"))) (EListLit)) (EApp (EVar "ascendingArray") (EVar "h")))))) (ELit (LString "]"))))
(DTypeSig false "piece" (TyFun (TyFun (TyVar "a") (TyCon "String")) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "piece" ((PVar "show") (PVar "x") (PList)) (EListLit (EApp (EVar "show") (EVar "x"))))
(DFunDef false "piece" ((PVar "show") (PVar "x") (PVar "acc")) (EBinOp "::" (EApp (EVar "show") (EVar "x")) (EBinOp "::" (ELit (LString ", ")) (EVar "acc"))))
(DData Private "Lockstep" ("a") ((variant "Lockstep" (ConPos (TyApp (TyCon "Tree") (TyVar "a")) (TyApp (TyCon "Tree") (TyVar "a")) (TyCon "Bool")))) ())
(DTypeSig false "sameStep" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Lockstep") (TyVar "a")) (TyApp (TyCon "Lockstep") (TyVar "a")))))))
(DFunDef false "sameStep" ((PVar "ca") (PVar "cb") (PVar "same") (PCon "Lockstep" (PVar "l") (PVar "r") PWild)) (EMatch (ETuple (EVar "l") (EVar "r")) (arm (PTuple (PCon "Node" PWild (PVar "x") (PVar "l1") (PVar "r1")) (PCon "Node" PWild (PVar "y") (PVar "l2") (PVar "r2"))) () (EApp (EApp (EApp (EVar "Lockstep") (EApp (EApp (EApp (EVar "mergeT") (EVar "ca")) (EVar "l1")) (EVar "r1"))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cb")) (EVar "l2")) (EVar "r2"))) (EApp (EApp (EVar "same") (EVar "x")) (EVar "y")))) (arm PWild () (EApp (EApp (EApp (EVar "Lockstep") (EVar "Leaf")) (EVar "Leaf")) (EVar "False")))))
(DTypeSig false "sameDone" (TyFun (TyApp (TyCon "Lockstep") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "sameDone" ((PCon "Lockstep" (PVar "l") PWild (PVar "ok"))) (EBinOp "||" (EApp (EVar "not") (EVar "ok")) (EApp (EVar "isLeaf") (EVar "l"))))
(DTypeSig false "sameAscending" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "sameAscending" ((PVar "same") (PCon "Heap" PWild (PVar "ca") PWild (PVar "ta")) (PCon "Heap" PWild (PVar "cb") PWild (PVar "tb"))) (EBlock (DoLet false false (PVar "ended") (EApp (EApp (EApp (EVar "loop") (EVar "sameDone")) (EApp (EApp (EApp (EVar "sameStep") (EVar "ca")) (EVar "cb")) (EVar "same"))) (EApp (EApp (EApp (EVar "Lockstep") (EVar "ta")) (EVar "tb")) (EVar "True")))) (DoExpr (EMatch (EVar "ended") (arm (PCon "Lockstep" PWild PWild (PVar "ok")) () (EVar "ok"))))))
(DTypeSig true "fromList" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Heap") (TyVar "a")))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Natural")) (EMethodRef "compare")) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "build") (EMethodRef "compare")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr")))))))
(DTypeSig true "fromListBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Heap") (TyVar "a")))))
(DFunDef false "fromListBy" ((PVar "cmp") (PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Given")) (EVar "cmp")) (EApp (EVar "arrayLength") (EVar "arr"))) (EApp (EApp (EApp (EApp (EVar "build") (EVar "cmp")) (EVar "arr")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "arr")))))))
(DTypeSig true "emptyBy" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyCon "Ordering"))) (TyApp (TyCon "Heap") (TyVar "a"))))
(DFunDef false "emptyBy" ((PVar "cmp")) (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Given")) (EVar "cmp")) (ELit (LInt 0))) (EVar "Leaf")))
(DTypeSig true "push" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Heap") (TyVar "a")))))
(DFunDef false "push" ((PVar "x") (PCon "Heap" (PVar "origin") (PVar "cmp") (PVar "n") (PVar "t"))) (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "origin")) (EVar "cmp")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EApp (EApp (EApp (EApp (EVar "Node") (ELit (LInt 1))) (EVar "x")) (EVar "Leaf")) (EVar "Leaf"))) (EVar "t"))))
(DTypeSig true "pop" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Heap") (TyVar "a"))))))
(DFunDef false "pop" ((PCon "Heap" (PVar "origin") (PVar "cmp") (PVar "n") (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (EVar "None")) (arm (PCon "Node" PWild (PVar "x") (PVar "l") (PVar "r")) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "origin")) (EVar "cmp")) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "l")) (EVar "r"))))))))
(DTypeSig true "peek" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "peek" ((PCon "Heap" PWild PWild PWild (PVar "t"))) (EMatch (EVar "t") (arm (PCon "Leaf") () (EVar "None")) (arm (PCon "Node" PWild (PVar "x") PWild PWild) () (EApp (EVar "Some") (EVar "x")))))
(DTypeSig true "merge" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyApp (TyCon "Heap") (TyVar "a")))))
(DFunDef false "merge" ((PCon "Heap" (PCon "Natural") (PVar "cmp") (PVar "n1") (PVar "t1")) (PCon "Heap" (PCon "Natural") PWild (PVar "n2") (PVar "t2"))) (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Natural")) (EVar "cmp")) (EBinOp "+" (EVar "n1") (EVar "n2"))) (EApp (EApp (EApp (EVar "mergeT") (EVar "cmp")) (EVar "t1")) (EVar "t2"))))
(DFunDef false "merge" ((PVar "first") (PVar "second")) (EIf (EBinOp "==" (EApp (EVar "size") (EVar "first")) (ELit (LInt 0))) (EVar "second") (EIf (EVar "otherwise") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "h") (PVar "x")) (EApp (EApp (EVar "push") (EVar "x")) (EVar "h")))) (EVar "first")) (EVar "second")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Heap") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Heap" PWild PWild (PVar "n") PWild)) (EVar "n"))
(DImpl true "Foldable" ((TyCon "Heap")) () ((im "fold" ((PVar "f") (PVar "z") (PCon "Heap" PWild (PVar "cmp") PWild (PVar "t"))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "loop") (ELam ((PVar "st")) (EApp (EVar "isLeaf") (EApp (EVar "snd") (EVar "st"))))) (EApp (EApp (EVar "foldStep") (EVar "cmp")) (EVar "f"))) (ETuple (EVar "z") (EVar "t"))))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "h")) (EApp (EApp (EApp (EVar "foldDescending") (EVar "f")) (EVar "z")) (EApp (EVar "ascendingArray") (EVar "h")))) (im "foldMap" ((PVar "f") (PVar "h")) (EApp (EApp (EApp (EVar "foldDescending") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EMethodRef "append") (EApp (EVar "f") (EVar "x"))) (EVar "acc")))) (EMethodRef "empty")) (EApp (EVar "ascendingArray") (EVar "h")))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "Heap" PWild (PVar "cmp") PWild (PVar "t"))) (EMatch (EApp (EApp (EApp (EVar "loop") (EVar "isStopped")) (EApp (EApp (EVar "untilStep") (EVar "cmp")) (EVar "f"))) (EApp (EApp (EVar "Going") (EVar "z")) (EVar "t"))) (arm (PCon "Going" (PVar "result") PWild) () (EVar "result")) (arm (PCon "Stopped" (PVar "result")) () (EVar "result")))) (im "toList" ((PVar "h")) (EApp (EApp (EApp (EVar "foldDescending") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "::" (EVar "$sec$a") (EVar "$sec$b")))) (EListLit)) (EApp (EVar "ascendingArray") (EVar "h")))) (im "isEmpty" ((PVar "h")) (EBinOp "==" (EApp (EVar "size") (EVar "h")) (ELit (LInt 0)))) (im "length" ((PVar "h")) (EApp (EVar "size") (EVar "h")))))
(DImpl true "Eq" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "sameAscending") (EMethodRef "eq")) (EVar "a")) (EVar "b"))))))
(DImpl true "Debug" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "h")) (EApp (EApp (EVar "render") (EMethodRef "debug")) (EVar "h")))))
(DImpl true "Display" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "h")) (EApp (EApp (EVar "render") (EMethodRef "display")) (EVar "h")))))
(DImpl true "Semigroup" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "merge") (EVar "a")) (EVar "b")))))
(DImpl true "Monoid" ((TyApp (TyCon "Heap") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "empty" () (EApp (EApp (EApp (EApp (EVar "Heap") (EVar "Natural")) (EMethodRef "compare")) (ELit (LInt 0))) (EVar "Leaf")))))
