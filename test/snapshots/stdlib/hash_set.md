# META
source_lines=433
stages=DESUGAR,MARK
# SOURCE
{- | A mutable set of distinct elements, keyed by hash.

   `HashSet a` gives `O(1)` average membership, insertion, and deletion.
   The writing operations, `insertInPlace` and `deleteInPlace`, change the
   set in place and return `Unit`; every other operation reads it. Iteration
   order is unspecified. Use `set` instead when you want an immutable value
   or ordered elements.

   Elements need `Eq` and `Hashable`, and the two must agree: equal elements
   must hash equally. `deriving (Hashable)` gives an element type an
   instance that agrees with its derived `Eq`. The `Foldable` instance
   makes `toList`, `elem`, `length`, and `any` work on a set. -}

-- Separate chaining (each bucket a `Chain`) in a `Ref`-held array plus a
-- `Ref Int` count, mirroring `hash_map.mdk`.  Standalone rather than a wrapper
-- over `HashMap a Unit`, for the same reasons set.mdk is not `Map a Unit`
-- (self-contained, no qualified-import gymnastics, no `Unit` payload).  The
-- array's length is a power of two at all times: `slotOf` depends on it.
--
-- The order `toList` gives is the buckets from the last index down to 0, each
-- chain front to back.  An insert goes to the front of its chain, and a resize
-- walks the old buckets from 0 up, each chain front to back.

-- Bodies equal their `hash_map.mdk` twins: `slotOf`, `resize`, `maybeResize`, `moveAll`. One copy needs a shared bucket-array module (a new file) that both tables import; the stdlib has none.
-- lint-disable-file rule-duplicate-body

import core.{Ordering(..), Ord, Debug, Display, Foldable, Hashable}
import list as L

-- One element of a bucket. Its first field is the element's hash: a probe
-- compares two integers before it compares two elements, and a resize moves a
-- cell without hashing its element again.
data Chain a = End | Link Int a (Chain a)

{- | A mutable hash set.

   The type is abstract: a set is made by `new` or `fromList` and read and
   changed through this module's functions. -}
export data HashSet a = HashSet (Ref (Array (Chain a))) (Ref Int)

initialCapacity : Int
initialCapacity = 8

{- Bucket index of a hash at a capacity that is a power of two. `Hashable`
   promises only that equal elements hash equally, so a hash may be any `Int`,
   a negative one included. The mask keeps the low bits, which index the array
   for every `Int`, and which are the same bits where `Int` wraps at 63 bits
   (native) and at 64 (Wasm, #368). -}
slotOf : Int -> Int -> Int
slotOf h cap = bitAnd h (cap - 1)

-- # Construction

{- | A new, empty set.

   Each call allocates its own set, which is why it takes `Unit`.

   > size (new () : HashSet Int)
   0 -}
export
new : Unit -> HashSet a
new _ = HashSet (Ref (arrayMake initialCapacity End)) (Ref 0)

{- | A set holding the elements of a list, without duplicates.

   > size (fromList [1, 2, 3, 2, 1])
   3 -}
export
fromList : (Eq a, Hashable a) => List a -> HashSet a
fromList xs =
  let s = new ()
  insertAll xs s
  s

-- > size (fromList [1, 2, 3, 4, 5, 6, 7, 8, 8, 1])
-- 8

insertAll : (Eq a, Hashable a) => List a -> HashSet a -> Unit
insertAll [] _ = ()
insertAll (x :: rest) s =
  insertInPlace x s
  insertAll rest s

{- | A set holding the one element `x`.

   > size (singleton 5)
   1 -}
export
singleton : (Eq a, Hashable a) => a -> HashSet a
singleton x = fromList [x]

-- # Query

{- | The number of elements, in `O(1)`.

   > size (fromList [1, 2, 3])
   3 -}
export
size : HashSet a -> Int
size (HashSet _ count) = !count

chainHas : Eq a => Int -> a -> Chain a -> Bool
-- Bound: a where-local go gets no per-instance copy from the specialize pass, so it would compare through the dictionary.
-- lint-disable-next-line rule-threaded-invariant
chainHas _ _ End = False
chainHas h x (Link h2 y rest)
  | h == h2 && x == y = True
  | otherwise = chainHas h x rest

{- | Whether `x` is a member.

   > has 2 (fromList [1, 2, 3])
   True
   > has 9 (fromList [1, 2, 3])
   False -}
export
has : (Eq a, Hashable a) => a -> HashSet a -> Bool
has x (HashSet buckets _) =
  let arr = !buckets
  let h = hash x
  chainHas h x (arrayGetUnsafe (slotOf h (arrayLength arr)) arr)

-- # Insertion and deletion

chainRemove : Eq a => Int -> a -> Chain a -> Chain a
-- Bound: a where-local go gets no per-instance copy from the specialize pass, so it would compare through the dictionary.
-- lint-disable-next-line rule-threaded-invariant
chainRemove _ _ End = End
chainRemove h x (Link h2 y rest)
  | h == h2 && x == y = rest
  | otherwise = Link h2 y (chainRemove h x rest)

{- | Adds `x` to the set, in place.

   Nothing happens when `x` is already a member. The set grows as needed. -}
export
insertInPlace : (Eq a, Hashable a) => a -> HashSet a -> Unit
insertInPlace x (HashSet buckets count) =
  let arr = !buckets
  let h = hash x
  let idx = slotOf h (arrayLength arr)
  let chain = arrayGetUnsafe idx arr
  if not (chainHas h x chain) then
    arraySetUnsafe idx (Link h x chain) arr
    count := !count + 1
    maybeResize buckets count

-- Doubles the bucket array when the load factor passes 0.75.
maybeResize : Ref (Array (Chain a)) -> Ref Int -> Unit
maybeResize buckets count
  | !count * 4 > arrayLength !buckets * 3 = resize buckets
  | otherwise = ()

resize : Ref (Array (Chain a)) -> Unit
resize buckets =
  let old = !buckets
  let fresh = arrayMake (arrayLength old * 2) End
  moveAll old 0 (arrayLength old) fresh
  buckets := fresh

-- Moves the chains of `old` from index `i` up into `fresh`, which holds none
-- of their elements.
moveAll : Array (Chain a) -> Int -> Int -> Array (Chain a) -> Unit
moveAll old i0 n fresh = go i0
  where
    go i
      | i >= n = ()
      | otherwise =
        moveChain (arrayGetUnsafe i old) fresh
        go (i + 1)

moveChain : Chain a -> Array (Chain a) -> Unit
moveChain End _ = ()
moveChain (Link h x rest) fresh =
  let idx = slotOf h (arrayLength fresh)
  arraySetUnsafe idx (Link h x (arrayGetUnsafe idx fresh)) fresh
  moveChain rest fresh

{- | Removes `x` from the set, in place.

   Nothing happens when `x` is not a member. -}
export
deleteInPlace : (Eq a, Hashable a) => a -> HashSet a -> Unit
deleteInPlace x (HashSet buckets count) =
  let arr = !buckets
  let h = hash x
  let idx = slotOf h (arrayLength arr)
  let chain = arrayGetUnsafe idx arr
  if chainHas h x chain then
    arraySetUnsafe idx (chainRemove h x chain) arr
    count := !count - 1

{- | Removes every element from the set, in place.

   The set keeps working afterwards: a later `insertInPlace` adds to an empty
   set. -}
export
clearInPlace : HashSet a -> Unit
clearInPlace (HashSet buckets count) =
  buckets := arrayMake initialCapacity End
  count := 0

-- # Combining

{- | A new set holding the elements of both.

   The result shares nothing mutable with either argument.

   > display (union (fromList [1, 2]) (fromList [2, 3]))
   "HashSet { 1, 2, 3 }" -}
export
union : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
union a b =
  let s = fromList (elemList a)
  insertAll (elemList b) s
  s

{- | A new set holding the elements that are in both.

   The result shares nothing mutable with either argument.

   > toList (intersection (fromList [1, 2]) (fromList [2, 3]))
   [2] -}
export
intersection : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
intersection a b = filter (x => has x b) a

{- | A new set holding the elements of `a` that are not in `b`.

   The result shares nothing mutable with either argument.

   > toList (difference (fromList [1, 2]) (fromList [2, 3]))
   [1] -}
export
difference : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
difference a b = filter (x => not (has x b)) a

{- | A new set holding the elements the predicate accepts.

   The predicate is called once per element, in no particular order. The
   argument is unchanged, and the result shares nothing mutable with it.

   After `import hash_set.{filter}` the bare name is this function, not the
   prelude's.

   > toList (filter (n => n > 1) (fromList [1, 2]))
   [2] -}
export
filter : (Eq a, Hashable a) => (a -> <e> Bool) -> HashSet a -> <e> HashSet a
filter p s =
  fromList (filterMap (x => if p x then Some x else None) (elemList s))

{- | A new set holding the elements of `a` or `b` that are not in both.

   The result shares nothing mutable with either argument.

   > display (symmetricDifference (fromList [1, 2, 3]) (fromList [3, 4]))
   "HashSet { 1, 2, 4 }" -}
export
symmetricDifference : (Eq a, Hashable a) => HashSet a -> HashSet a -> HashSet a
symmetricDifference a b =
  let s = difference a b
  insertAll (elemList (difference b a)) s
  s

{- | Whether `a` and `b` have no element in common.

   > isDisjoint (fromList [1, 2]) (fromList [3, 4])
   True
   > isDisjoint (fromList [1, 2]) (fromList [2, 3])
   False -}
export
isDisjoint : (Eq a, Hashable a) => HashSet a -> HashSet a -> Bool
isDisjoint a b =
  if size a <= size b then noneIn (elemList a) b else noneIn (elemList b) a

{- | Whether every element of `a` is in `b`.

   > isSubsetOf (fromList [1, 2]) (fromList [1, 2, 3])
   True
   > isSubsetOf (fromList [1, 4]) (fromList [1, 2, 3])
   False -}
export
isSubsetOf : (Eq a, Hashable a) => HashSet a -> HashSet a -> Bool
isSubsetOf a b = size a <= size b && allIn (elemList a) b

-- ── Iteration / folds ───────────────────────────────────────────────────

-- The chain's elements front to back, then `acc`.
chainOnto : Chain a -> List a -> List a
chainOnto End acc = acc
chainOnto (Link _ x rest) acc = x :: chainOnto rest acc

collectElems : Array (Chain a) -> Int -> Int -> List a -> List a
collectElems arr i0 n acc0 = go i0 acc0
  where
    go i acc
      | i >= n = acc
      | otherwise = go (i + 1) (chainOnto (arrayGetUnsafe i arr) acc)

elemList : HashSet a -> List a
elemList (HashSet buckets _) = collectElems !buckets 0 (arrayLength !buckets) []

foldrElems : (a -> b -> <e> b) -> b -> List a -> <e> b
foldrElems f z xs0 = go xs0
  where
    go [] = z
    go (x :: rest) = f x (go rest)

foldlElems : (b -> a -> <e> b) -> b -> List a -> <e> b
foldlElems _ z [] = z
foldlElems f z (x :: rest) = foldlElems f (f z x) rest

-- ── Instances ───────────────────────────────────────────────────────────

-- Walks one bucket from the element `x` on and returns the step's own
-- `ControlFlow` for its last element, so the bucket's frames are gone before
-- the next bucket starts.
foldUntilChain : (b -> a -> <e> ControlFlow b) ->
  b ->
  a ->
  Chain a ->
  <e> ControlFlow b
foldUntilChain f z x End = f z x
foldUntilChain f z x (Link _ y rest) = match f z x
  Continue z' => foldUntilChain f z' y rest
  Break r => Break r

-- Visits the elements in the order of `elemList`: buckets from the last index
-- down to 0, each bucket front to back. The depth is the bucket count plus
-- the longest bucket, not the element count.
foldUntilBuckets : (b -> a -> <e> ControlFlow b) ->
  Array (Chain a) ->
  b ->
  <e> b
foldUntilBuckets f arr z0 = go z0 (arrayLength arr - 1)
  where
    go z next
      | next < 0 = z
      | otherwise = match arrayGetUnsafe next arr
        End => go z (next - 1)
        Link _ x rest => match foldUntilChain f z x rest
          Continue z' => go z' (next - 1)
          Break r => r

{- | The `Foldable` methods visit the elements in unspecified order, so
   `toList`, `length`, `elem`, `any`, and `sum` work on a set. A step that
   changes the set while `foldUntil` runs may see the change; `fold` sees the
   set as it was when it started.

   > length (fromList [3, 1, 2, 1])
   3 -}
export impl Foldable HashSet where
  fold f z s = foldlElems f z (elemList s)
  foldRight f z s = foldrElems f z (elemList s)
  foldUntil f z (HashSet buckets _) = foldUntilBuckets f !buckets z
  toList s = elemList s
  isEmpty s = size s == 0
  length s = size s

-- > toList (fromList [1, 1, 2]) /= []
-- True

noneIn : (Eq a, Hashable a) => List a -> HashSet a -> Bool
noneIn [] _ = True
noneIn (x :: rest) s
  | has x s = False
  | otherwise = noneIn rest s

allIn : (Eq a, Hashable a) => List a -> HashSet a -> Bool
allIn [] _ = True
allIn (x :: rest) s
  | has x s = allIn rest s
  | otherwise = False

{- | Two sets are equal when they hold the same elements, whatever their
   internal layout.

   > eq (fromList [1, 2, 3]) (fromList [3, 2, 1, 2])
   True -}
export impl Eq (HashSet a) requires Eq a, Hashable a where
  eq a b = if size a /= size b then False else allIn (elemList a) b

{- | `debug` renders a set as `fromList [x, ...]` in internal order, so the
   text depends on the set's layout. Compare sets with `eq`, not by their
   rendering. -}
export impl Debug (HashSet a) requires Debug a where
  debug s = "fromList \{debug (elemList s)}"

-- `Debug` above renders in hash order, which is layout-dependent by design.
-- `Display` may not be: a rendering that changes when the set is rebuilt from
-- its own elements is not a rendering of the value.  So `Display` sorts, which
-- is why it asks for `Ord a` that `Debug` does not, and the law it buys is
-- `display s == display (fromList (toList s))`.  The sort is `list.sort`: one
-- ordering routine for the whole stdlib.

displayItems : Display a => List a -> String
displayItems xs = stringConcat (L.intersperse ", " (map display xs))

{- | `display` renders a set as `HashSet { x, ... }` with the elements in
   ascending order, so the text depends only on the elements.

   > display (fromList [3, 1, 2])
   "HashSet { 1, 2, 3 }"
   > display (new () : HashSet Int)
   "HashSet {}" -}
export impl Display (HashSet a) requires Display a, Ord a where
  display s = match L.sort (elemList s)
    [] => "HashSet {}"
    xs => "HashSet { \{displayItems xs} }"

-- ── Property tests ──────────────────────────────────────────────────────

ascendingL : Ord a => List a -> Bool
ascendingL [] = True
ascendingL (_ :: []) = True
ascendingL (x :: y :: rest) = lte x y && ascendingL (y :: rest)

-- LAW: `Display` must depend on the VALUE, not on the set's internal layout.
-- Rebuilding from its own elements, and from those elements reversed (which
-- fills the chains in a different order), must not change the rendering --
-- the law `Debug`, documented as hash-ordered, cannot satisfy.
prop "Display HashSet is layout-independent" (xs : List Int) =
  let s = fromList xs
  display s == display (fromList (toList s))
    && display s == display (fromList (L.reverse (toList s)))

-- LAW: the fixed order is ASCENDING, and `Display` agrees with `Eq` -- two
-- sets that compare equal render identically.
prop "Display HashSet agrees with Eq and lists elements ascending" (xs : List Int) =
  let a = fromList xs
  let b = fromList (L.reverse xs)
  ascendingL (L.sort (elemList a)) && eq a b == (display a == display b)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Foldable" false) (mem "Hashable" false))))
(DUse false (UseAlias ("list") "L"))
(DData Private "Chain" ("a") ((variant "End" (ConPos)) (variant "Link" (ConPos (TyCon "Int") (TyVar "a") (TyApp (TyCon "Chain") (TyVar "a"))))) ())
(DData Abstract "HashSet" ("a") ((variant "HashSet" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a")))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig false "initialCapacity" (TyCon "Int"))
(DFunDef false "initialCapacity" () (ELit (LInt 8)))
(DTypeSig false "slotOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "slotOf" ((PVar "h") (PVar "cap")) (EApp (EApp (EVar "bitAnd") (EVar "h")) (EBinOp "-" (EVar "cap") (ELit (LInt 1)))))
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyCon "HashSet") (TyVar "a"))))
(DFunDef false "new" (PWild) (EApp (EApp (EVar "HashSet") (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (EVar "initialCapacity")) (EVar "End")))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "fromList" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a")))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "insertAll") (EVar "xs")) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig false "insertAll" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "insertAll" ((PList) PWild) (ELit LUnit))
(DFunDef false "insertAll" ((PCons (PVar "x") (PVar "rest")) (PVar "s")) (EBlock (DoExpr (EApp (EApp (EVar "insertInPlace") (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EVar "insertAll") (EVar "rest")) (EVar "s")))))
(DTypeSig true "singleton" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyCon "HashSet") (TyVar "a")))))
(DFunDef false "singleton" ((PVar "x")) (EApp (EVar "fromList") (EListLit (EVar "x"))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "HashSet" PWild (PVar "count"))) (EUnOp "!" (EVar "count")))
(DTypeSig false "chainHas" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyCon "Bool"))))))
(DFunDef false "chainHas" (PWild PWild (PCon "End")) (EVar "False"))
(DFunDef false "chainHas" ((PVar "h") (PVar "x") (PCon "Link" (PVar "h2") (PVar "y") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "x") (EVar "y"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "chainHas") (EVar "h")) (EVar "x")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "has" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "x") (PCon "HashSet" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "h") (EApp (EVar "hash") (EVar "x"))) (DoExpr (EApp (EApp (EApp (EVar "chainHas") (EVar "h")) (EVar "x")) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (EVar "arr"))))))
(DTypeSig false "chainRemove" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyApp (TyCon "Chain") (TyVar "a")))))))
(DFunDef false "chainRemove" (PWild PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainRemove" ((PVar "h") (PVar "x") (PCon "Link" (PVar "h2") (PVar "y") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "x") (EVar "y"))) (EVar "rest") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "Link") (EVar "h2")) (EVar "y")) (EApp (EApp (EApp (EVar "chainRemove") (EVar "h")) (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "insertInPlace" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "insertInPlace" ((PVar "x") (PCon "HashSet" (PVar "buckets") (PVar "count"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "h") (EApp (EVar "hash") (EVar "x"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "arr"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EVar "chainHas") (EVar "h")) (EVar "x")) (EVar "chain"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "x")) (EVar "chain"))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (EBinOp "+" (EUnOp "!" (EVar "count")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "maybeResize") (EVar "buckets")) (EVar "count")))) (ELit LUnit)))))
(DTypeSig false "maybeResize" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a")))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "maybeResize" ((PVar "buckets") (PVar "count")) (EIf (EBinOp ">" (EBinOp "*" (EUnOp "!" (EVar "count")) (ELit (LInt 4))) (EBinOp "*" (EApp (EVar "arrayLength") (EUnOp "!" (EVar "buckets"))) (ELit (LInt 3)))) (EApp (EVar "resize") (EVar "buckets")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "resize" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a")))) (TyCon "Unit")))
(DFunDef false "resize" ((PVar "buckets")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EApp (EVar "arrayLength") (EVar "old")) (ELit (LInt 2)))) (EVar "End"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "moveAll") (EVar "old")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "old"))) (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buckets")) (EVar "fresh")))))
(DTypeSig false "moveAll" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyCon "Unit"))))))
(DFunDef false "moveAll" ((PVar "old") (PVar "i0") (PVar "n") (PVar "fresh")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "moveChain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "old"))) (EVar "fresh"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "moveChain" (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyCon "Unit"))))
(DFunDef false "moveChain" ((PCon "End") PWild) (ELit LUnit))
(DFunDef false "moveChain" ((PCon "Link" (PVar "h") (PVar "x") (PVar "rest")) (PVar "fresh")) (EBlock (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "fresh")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "x")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "fresh")))) (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "moveChain") (EVar "rest")) (EVar "fresh")))))
(DTypeSig true "deleteInPlace" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "deleteInPlace" ((PVar "x") (PCon "HashSet" (PVar "buckets") (PVar "count"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "h") (EApp (EVar "hash") (EVar "x"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "arr"))) (DoExpr (EIf (EApp (EApp (EApp (EVar "chainHas") (EVar "h")) (EVar "x")) (EVar "chain")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EVar "chainRemove") (EVar "h")) (EVar "x")) (EVar "chain"))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (EBinOp "-" (EUnOp "!" (EVar "count")) (ELit (LInt 1)))))) (ELit LUnit)))))
(DTypeSig true "clearInPlace" (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "clearInPlace" ((PCon "HashSet" (PVar "buckets") (PVar "count"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buckets")) (EApp (EApp (EVar "arrayMake") (EVar "initialCapacity")) (EVar "End")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "count")) (ELit (LInt 0))))))
(DTypeSig true "union" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a"))))))
(DFunDef false "union" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromList") (EApp (EVar "elemList") (EVar "a")))) (DoExpr (EApp (EApp (EVar "insertAll") (EApp (EVar "elemList") (EVar "b"))) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig true "intersection" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a"))))))
(DFunDef false "intersection" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EApp (EVar "has") (EVar "x")) (EVar "b")))) (EVar "a")))
(DTypeSig true "difference" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a"))))))
(DFunDef false "difference" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "filter") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "x")) (EVar "b"))))) (EVar "a")))
(DTypeSig true "filter" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "HashSet") (TyVar "a")))))))
(DFunDef false "filter" ((PVar "p") (PVar "s")) (EApp (EVar "fromList") (EApp (EApp (EVar "filterMap") (ELam ((PVar "x")) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EVar "Some") (EVar "x")) (EVar "None")))) (EApp (EVar "elemList") (EVar "s")))))
(DTypeSig true "symmetricDifference" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a"))))))
(DFunDef false "symmetricDifference" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "difference") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EVar "insertAll") (EApp (EVar "elemList") (EApp (EApp (EVar "difference") (EVar "b")) (EVar "a")))) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig true "isDisjoint" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "isDisjoint" ((PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EVar "noneIn") (EApp (EVar "elemList") (EVar "a"))) (EVar "b")) (EApp (EApp (EVar "noneIn") (EApp (EVar "elemList") (EVar "b"))) (EVar "a"))))
(DTypeSig true "isSubsetOf" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "isSubsetOf" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "<=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EVar "allIn") (EApp (EVar "elemList") (EVar "a"))) (EVar "b"))))
(DTypeSig false "chainOnto" (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "chainOnto" ((PCon "End") (PVar "acc")) (EVar "acc"))
(DFunDef false "chainOnto" ((PCon "Link" PWild (PVar "x") (PVar "rest")) (PVar "acc")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "chainOnto") (EVar "rest")) (EVar "acc"))))
(DTypeSig false "collectElems" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "collectElems" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "chainOnto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "elemList" (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "elemList" ((PCon "HashSet" (PVar "buckets") PWild)) (EApp (EApp (EApp (EApp (EVar "collectElems") (EUnOp "!" (EVar "buckets"))) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EUnOp "!" (EVar "buckets")))) (EListLit)))
(DTypeSig false "foldrElems" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldrElems" ((PVar "f") (PVar "z") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "z")) (clause ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "f") (EVar "x")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "foldlElems" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldlElems" (PWild (PVar "z") (PList)) (EVar "z"))
(DFunDef false "foldlElems" ((PVar "f") (PVar "z") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "foldlElems") (EVar "f")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "x"))) (EVar "rest")))
(DTypeSig false "foldUntilChain" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))))))
(DFunDef false "foldUntilChain" ((PVar "f") (PVar "z") (PVar "x") (PCon "End")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "x")))
(DFunDef false "foldUntilChain" ((PVar "f") (PVar "z") (PVar "x") (PCon "Link" PWild (PVar "y") (PVar "rest"))) (EMatch (EApp (EApp (EVar "f") (EVar "z")) (EVar "x")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EApp (EApp (EVar "foldUntilChain") (EVar "f")) (EVar "z'")) (EVar "y")) (EVar "rest"))) (arm (PCon "Break" (PVar "r")) () (EApp (EVar "Break") (EVar "r")))))
(DTypeSig false "foldUntilBuckets" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldUntilBuckets" ((PVar "f") (PVar "arr") (PVar "z0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "next")) (EIf (EBinOp "<" (EVar "next") (ELit (LInt 0))) (EVar "z") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "next")) (EVar "arr")) (arm (PCon "End") () (EApp (EApp (EVar "go") (EVar "z")) (EBinOp "-" (EVar "next") (ELit (LInt 1))))) (arm (PCon "Link" PWild (PVar "x") (PVar "rest")) () (EMatch (EApp (EApp (EApp (EApp (EVar "foldUntilChain") (EVar "f")) (EVar "z")) (EVar "x")) (EVar "rest")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EVar "go") (EVar "z'")) (EBinOp "-" (EVar "next") (ELit (LInt 1))))) (arm (PCon "Break" (PVar "r")) () (EVar "r"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1))))))
(DImpl true "Foldable" ((TyCon "HashSet")) () ((im "fold" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldlElems") (EVar "f")) (EVar "z")) (EApp (EVar "elemList") (EVar "s")))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldrElems") (EVar "f")) (EVar "z")) (EApp (EVar "elemList") (EVar "s")))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "HashSet" (PVar "buckets") PWild)) (EApp (EApp (EApp (EVar "foldUntilBuckets") (EVar "f")) (EUnOp "!" (EVar "buckets"))) (EVar "z"))) (im "toList" ((PVar "s")) (EApp (EVar "elemList") (EVar "s"))) (im "isEmpty" ((PVar "s")) (EBinOp "==" (EApp (EVar "size") (EVar "s")) (ELit (LInt 0)))) (im "length" ((PVar "s")) (EApp (EVar "size") (EVar "s")))))
(DTypeSig false "noneIn" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "noneIn" ((PList) PWild) (EVar "True"))
(DFunDef false "noneIn" ((PCons (PVar "x") (PVar "rest")) (PVar "s")) (EIf (EApp (EApp (EVar "has") (EVar "x")) (EVar "s")) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EVar "noneIn") (EVar "rest")) (EVar "s")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "allIn" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "allIn" ((PList) PWild) (EVar "True"))
(DFunDef false "allIn" ((PCons (PVar "x") (PVar "rest")) (PVar "s")) (EIf (EApp (EApp (EVar "has") (EVar "x")) (EVar "s")) (EApp (EApp (EVar "allIn") (EVar "rest")) (EVar "s")) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DImpl true "Eq" ((TyApp (TyCon "HashSet") (TyVar "a"))) ((req "Eq" ((TyVar "a"))) (req "Hashable" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EVar "False") (EApp (EApp (EVar "allIn") (EApp (EVar "elemList") (EVar "a"))) (EVar "b"))))))
(DImpl true "Debug" ((TyApp (TyCon "HashSet") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "elemList") (EVar "s"))))) (ELit (LString ""))))))
(DTypeSig false "displayItems" (TyConstrained ((cstr "Display" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "String"))))
(DFunDef false "displayItems" ((PVar "xs")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "L.intersperse") (ELit (LString ", "))) (EApp (EApp (EVar "map") (EVar "display")) (EVar "xs")))))
(DImpl true "Display" ((TyApp (TyCon "HashSet") (TyVar "a"))) ((req "Display" ((TyVar "a"))) (req "Ord" ((TyVar "a")))) ((im "display" ((PVar "s")) (EMatch (EApp (EVar "L.sort") (EApp (EVar "elemList") (EVar "s"))) (arm (PList) () (ELit (LString "HashSet {}"))) (arm (PVar "xs") () (EBinOp "++" (EBinOp "++" (ELit (LString "HashSet { ")) (EApp (EVar "$core.display") (EApp (EVar "displayItems") (EVar "xs")))) (ELit (LString " }"))))))))
(DTypeSig false "ascendingL" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "ascendingL" ((PList)) (EVar "True"))
(DFunDef false "ascendingL" ((PCons PWild (PList))) (EVar "True"))
(DFunDef false "ascendingL" ((PCons (PVar "x") (PCons (PVar "y") (PVar "rest")))) (EBinOp "&&" (EApp (EApp (EVar "lte") (EVar "x")) (EVar "y")) (EApp (EVar "ascendingL") (EBinOp "::" (EVar "y") (EVar "rest")))))
(DProp false "Display HashSet is layout-independent" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "display") (EVar "s")) (EApp (EVar "display") (EApp (EVar "fromList") (EApp (EVar "toList") (EVar "s"))))) (EBinOp "==" (EApp (EVar "display") (EVar "s")) (EApp (EVar "display") (EApp (EVar "fromList") (EApp (EVar "L.reverse") (EApp (EVar "toList") (EVar "s"))))))))))
(DProp false "Display HashSet agrees with Eq and lists elements ascending" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EApp (EVar "L.reverse") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "ascendingL") (EApp (EVar "L.sort") (EApp (EVar "elemList") (EVar "a")))) (EBinOp "==" (EApp (EApp (EVar "eq") (EVar "a")) (EVar "b")) (EBinOp "==" (EApp (EVar "display") (EVar "a")) (EApp (EVar "display") (EVar "b"))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Foldable" false) (mem "Hashable" false))))
(DUse false (UseAlias ("list") "L"))
(DData Private "Chain" ("a") ((variant "End" (ConPos)) (variant "Link" (ConPos (TyCon "Int") (TyVar "a") (TyApp (TyCon "Chain") (TyVar "a"))))) ())
(DData Abstract "HashSet" ("a") ((variant "HashSet" (ConPos (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a")))) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig false "initialCapacity" (TyCon "Int"))
(DFunDef false "initialCapacity" () (ELit (LInt 8)))
(DTypeSig false "slotOf" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "slotOf" ((PVar "h") (PVar "cap")) (EApp (EApp (EVar "bitAnd") (EVar "h")) (EBinOp "-" (EVar "cap") (ELit (LInt 1)))))
(DTypeSig true "new" (TyFun (TyCon "Unit") (TyApp (TyCon "HashSet") (TyVar "a"))))
(DFunDef false "new" (PWild) (EApp (EApp (EVar "HashSet") (EApp (EVar "Ref") (EApp (EApp (EVar "arrayMake") (EVar "initialCapacity")) (EVar "End")))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "fromList" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a")))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "s") (EApp (EVar "new") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "insertAll") (EVar "xs")) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig false "insertAll" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "insertAll" ((PList) PWild) (ELit LUnit))
(DFunDef false "insertAll" ((PCons (PVar "x") (PVar "rest")) (PVar "s")) (EBlock (DoExpr (EApp (EApp (EDictApp "insertInPlace") (EVar "x")) (EVar "s"))) (DoExpr (EApp (EApp (EDictApp "insertAll") (EVar "rest")) (EVar "s")))))
(DTypeSig true "singleton" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyVar "a") (TyApp (TyCon "HashSet") (TyVar "a")))))
(DFunDef false "singleton" ((PVar "x")) (EApp (EDictApp "fromList") (EListLit (EVar "x"))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "HashSet" PWild (PVar "count"))) (EUnOp "!" (EDictApp "count")))
(DTypeSig false "chainHas" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyCon "Bool"))))))
(DFunDef false "chainHas" (PWild PWild (PCon "End")) (EVar "False"))
(DFunDef false "chainHas" ((PVar "h") (PVar "x") (PCon "Link" (PVar "h2") (PVar "y") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "x") (EVar "y"))) (EVar "True") (EIf (EVar "otherwise") (EApp (EApp (EApp (EDictApp "chainHas") (EVar "h")) (EVar "x")) (EVar "rest")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "has" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "x") (PCon "HashSet" (PVar "buckets") PWild)) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "h") (EApp (EMethodRef "hash") (EVar "x"))) (DoExpr (EApp (EApp (EApp (EDictApp "chainHas") (EVar "h")) (EVar "x")) (EApp (EApp (EVar "arrayGetUnsafe") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (EVar "arr"))))))
(DTypeSig false "chainRemove" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyApp (TyCon "Chain") (TyVar "a")))))))
(DFunDef false "chainRemove" (PWild PWild (PCon "End")) (EVar "End"))
(DFunDef false "chainRemove" ((PVar "h") (PVar "x") (PCon "Link" (PVar "h2") (PVar "y") (PVar "rest"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "h") (EVar "h2")) (EBinOp "==" (EVar "x") (EVar "y"))) (EVar "rest") (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "Link") (EVar "h2")) (EVar "y")) (EApp (EApp (EApp (EDictApp "chainRemove") (EVar "h")) (EVar "x")) (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "insertInPlace" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "insertInPlace" ((PVar "x") (PCon "HashSet" (PVar "buckets") (PVar "count"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "h") (EApp (EMethodRef "hash") (EVar "x"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "arr"))) (DoExpr (EIf (EApp (EVar "not") (EApp (EApp (EApp (EDictApp "chainHas") (EVar "h")) (EVar "x")) (EVar "chain"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "x")) (EVar "chain"))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (EBinOp "+" (EUnOp "!" (EDictApp "count")) (ELit (LInt 1))))) (DoExpr (EApp (EApp (EVar "maybeResize") (EVar "buckets")) (EDictApp "count")))) (ELit LUnit)))))
(DTypeSig false "maybeResize" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a")))) (TyFun (TyApp (TyCon "Ref") (TyCon "Int")) (TyCon "Unit"))))
(DFunDef false "maybeResize" ((PVar "buckets") (PVar "count")) (EIf (EBinOp ">" (EBinOp "*" (EUnOp "!" (EDictApp "count")) (ELit (LInt 4))) (EBinOp "*" (EApp (EVar "arrayLength") (EUnOp "!" (EVar "buckets"))) (ELit (LInt 3)))) (EApp (EVar "resize") (EVar "buckets")) (EIf (EVar "otherwise") (ELit LUnit) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "resize" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a")))) (TyCon "Unit")))
(DFunDef false "resize" ((PVar "buckets")) (EBlock (DoLet false false (PVar "old") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "arrayMake") (EBinOp "*" (EApp (EVar "arrayLength") (EVar "old")) (ELit (LInt 2)))) (EVar "End"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "moveAll") (EVar "old")) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EVar "old"))) (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buckets")) (EVar "fresh")))))
(DTypeSig false "moveAll" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyCon "Unit"))))))
(DFunDef false "moveAll" ((PVar "old") (PVar "i0") (PVar "n") (PVar "fresh")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "moveChain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "old"))) (EVar "fresh"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "moveChain" (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyCon "Unit"))))
(DFunDef false "moveChain" ((PCon "End") PWild) (ELit LUnit))
(DFunDef false "moveChain" ((PCon "Link" (PVar "h") (PVar "x") (PVar "rest")) (PVar "fresh")) (EBlock (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "fresh")))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EVar "Link") (EVar "h")) (EVar "x")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "fresh")))) (EVar "fresh"))) (DoExpr (EApp (EApp (EVar "moveChain") (EVar "rest")) (EVar "fresh")))))
(DTypeSig true "deleteInPlace" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Unit")))))
(DFunDef false "deleteInPlace" ((PVar "x") (PCon "HashSet" (PVar "buckets") (PVar "count"))) (EBlock (DoLet false false (PVar "arr") (EUnOp "!" (EVar "buckets"))) (DoLet false false (PVar "h") (EApp (EMethodRef "hash") (EVar "x"))) (DoLet false false (PVar "idx") (EApp (EApp (EVar "slotOf") (EVar "h")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoLet false false (PVar "chain") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "idx")) (EVar "arr"))) (DoExpr (EIf (EApp (EApp (EApp (EDictApp "chainHas") (EVar "h")) (EVar "x")) (EVar "chain")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "idx")) (EApp (EApp (EApp (EDictApp "chainRemove") (EVar "h")) (EVar "x")) (EVar "chain"))) (EVar "arr"))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (EBinOp "-" (EUnOp "!" (EDictApp "count")) (ELit (LInt 1)))))) (ELit LUnit)))))
(DTypeSig true "clearInPlace" (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Unit")))
(DFunDef false "clearInPlace" ((PCon "HashSet" (PVar "buckets") (PVar "count"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "buckets")) (EApp (EApp (EVar "arrayMake") (EVar "initialCapacity")) (EVar "End")))) (DoExpr (EApp (EApp (EVar "$setRef") (EDictApp "count")) (ELit (LInt 0))))))
(DTypeSig true "union" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a"))))))
(DFunDef false "union" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "s") (EApp (EDictApp "fromList") (EApp (EVar "elemList") (EVar "a")))) (DoExpr (EApp (EApp (EDictApp "insertAll") (EApp (EVar "elemList") (EVar "b"))) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig true "intersection" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a"))))))
(DFunDef false "intersection" ((PVar "a") (PVar "b")) (EApp (EApp (EDictApp "filter#shadow") (ELam ((PVar "x")) (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "b")))) (EVar "a")))
(DTypeSig true "difference" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a"))))))
(DFunDef false "difference" ((PVar "a") (PVar "b")) (EApp (EApp (EDictApp "filter#shadow") (ELam ((PVar "x")) (EApp (EVar "not") (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "b"))))) (EVar "a")))
(DTypeSig true "filter#shadow" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "HashSet") (TyVar "a")))))))
(DFunDef false "filter#shadow" ((PVar "p") (PVar "s")) (EApp (EDictApp "fromList") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "x")) (EIf (EApp (EVar "p") (EVar "x")) (EApp (EVar "Some") (EVar "x")) (EVar "None")))) (EApp (EVar "elemList") (EVar "s")))))
(DTypeSig true "symmetricDifference" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "HashSet") (TyVar "a"))))))
(DFunDef false "symmetricDifference" ((PVar "a") (PVar "b")) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EDictApp "difference") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EDictApp "insertAll") (EApp (EVar "elemList") (EApp (EApp (EDictApp "difference") (EVar "b")) (EVar "a")))) (EVar "s"))) (DoExpr (EVar "s"))))
(DTypeSig true "isDisjoint" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "isDisjoint" ((PVar "a") (PVar "b")) (EIf (EBinOp "<=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EDictApp "noneIn") (EApp (EVar "elemList") (EVar "a"))) (EVar "b")) (EApp (EApp (EDictApp "noneIn") (EApp (EVar "elemList") (EVar "b"))) (EVar "a"))))
(DTypeSig true "isSubsetOf" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "isSubsetOf" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "<=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EDictApp "allIn") (EApp (EVar "elemList") (EVar "a"))) (EVar "b"))))
(DTypeSig false "chainOnto" (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "chainOnto" ((PCon "End") (PVar "acc")) (EVar "acc"))
(DFunDef false "chainOnto" ((PCon "Link" PWild (PVar "x") (PVar "rest")) (PVar "acc")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "chainOnto") (EVar "rest")) (EVar "acc"))))
(DTypeSig false "collectElems" (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "collectElems" ((PVar "arr") (PVar "i0") (PVar "n") (PVar "acc0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "chainOnto") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "arr"))) (EVar "acc"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "i0")) (EVar "acc0"))))
(DTypeSig false "elemList" (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "elemList" ((PCon "HashSet" (PVar "buckets") PWild)) (EApp (EApp (EApp (EApp (EVar "collectElems") (EUnOp "!" (EVar "buckets"))) (ELit (LInt 0))) (EApp (EVar "arrayLength") (EUnOp "!" (EVar "buckets")))) (EListLit)))
(DTypeSig false "foldrElems" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldrElems" ((PVar "f") (PVar "z") (PVar "xs0")) (ELetGroup ((lgb "go" (clause ((PList)) (EVar "z")) (clause ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EVar "f") (EVar "x")) (EApp (EVar "go") (EVar "rest")))))) (EApp (EVar "go") (EVar "xs0"))))
(DTypeSig false "foldlElems" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldlElems" (PWild (PVar "z") (PList)) (EVar "z"))
(DFunDef false "foldlElems" ((PVar "f") (PVar "z") (PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "foldlElems") (EVar "f")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "x"))) (EVar "rest")))
(DTypeSig false "foldUntilChain" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Chain") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))))))
(DFunDef false "foldUntilChain" ((PVar "f") (PVar "z") (PVar "x") (PCon "End")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "x")))
(DFunDef false "foldUntilChain" ((PVar "f") (PVar "z") (PVar "x") (PCon "Link" PWild (PVar "y") (PVar "rest"))) (EMatch (EApp (EApp (EVar "f") (EVar "z")) (EVar "x")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EApp (EApp (EVar "foldUntilChain") (EVar "f")) (EVar "z'")) (EVar "y")) (EVar "rest"))) (arm (PCon "Break" (PVar "r")) () (EApp (EVar "Break") (EVar "r")))))
(DTypeSig false "foldUntilBuckets" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Chain") (TyVar "a"))) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldUntilBuckets" ((PVar "f") (PVar "arr") (PVar "z0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PVar "next")) (EIf (EBinOp "<" (EVar "next") (ELit (LInt 0))) (EVar "z") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EVar "next")) (EVar "arr")) (arm (PCon "End") () (EApp (EApp (EVar "go") (EVar "z")) (EBinOp "-" (EVar "next") (ELit (LInt 1))))) (arm (PCon "Link" PWild (PVar "x") (PVar "rest")) () (EMatch (EApp (EApp (EApp (EApp (EVar "foldUntilChain") (EVar "f")) (EVar "z")) (EVar "x")) (EVar "rest")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EVar "go") (EVar "z'")) (EBinOp "-" (EVar "next") (ELit (LInt 1))))) (arm (PCon "Break" (PVar "r")) () (EVar "r"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1))))))
(DImpl true "Foldable" ((TyCon "HashSet")) () ((im "fold" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldlElems") (EVar "f")) (EVar "z")) (EApp (EVar "elemList") (EVar "s")))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldrElems") (EVar "f")) (EVar "z")) (EApp (EVar "elemList") (EVar "s")))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "HashSet" (PVar "buckets") PWild)) (EApp (EApp (EApp (EVar "foldUntilBuckets") (EVar "f")) (EUnOp "!" (EVar "buckets"))) (EVar "z"))) (im "toList" ((PVar "s")) (EApp (EVar "elemList") (EVar "s"))) (im "isEmpty" ((PVar "s")) (EBinOp "==" (EApp (EVar "size") (EVar "s")) (ELit (LInt 0)))) (im "length" ((PVar "s")) (EApp (EVar "size") (EVar "s")))))
(DTypeSig false "noneIn" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "noneIn" ((PList) PWild) (EVar "True"))
(DFunDef false "noneIn" ((PCons (PVar "x") (PVar "rest")) (PVar "s")) (EIf (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "s")) (EVar "False") (EIf (EVar "otherwise") (EApp (EApp (EDictApp "noneIn") (EVar "rest")) (EVar "s")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "allIn" (TyConstrained ((cstr "Eq" (TyVar "a")) (cstr "Hashable" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "HashSet") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "allIn" ((PList) PWild) (EVar "True"))
(DFunDef false "allIn" ((PCons (PVar "x") (PVar "rest")) (PVar "s")) (EIf (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "s")) (EApp (EApp (EDictApp "allIn") (EVar "rest")) (EVar "s")) (EIf (EVar "otherwise") (EVar "False") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DImpl true "Eq" ((TyApp (TyCon "HashSet") (TyVar "a"))) ((req "Eq" ((TyVar "a"))) (req "Hashable" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EVar "False") (EApp (EApp (EDictApp "allIn") (EApp (EVar "elemList") (EVar "a"))) (EVar "b"))))))
(DImpl true "Debug" ((TyApp (TyCon "HashSet") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "elemList") (EVar "s"))))) (ELit (LString ""))))))
(DTypeSig false "displayItems" (TyConstrained ((cstr "Display" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "String"))))
(DFunDef false "displayItems" ((PVar "xs")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "L.intersperse") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (EMethodRef "display")) (EVar "xs")))))
(DImpl true "Display" ((TyApp (TyCon "HashSet") (TyVar "a"))) ((req "Display" ((TyVar "a"))) (req "Ord" ((TyVar "a")))) ((im "display" ((PVar "s")) (EMatch (EApp (EVar "L.sort") (EApp (EVar "elemList") (EVar "s"))) (arm (PList) () (ELit (LString "HashSet {}"))) (arm (PVar "xs") () (EBinOp "++" (EBinOp "++" (ELit (LString "HashSet { ")) (EApp (EVar "$core.display") (EApp (EDictApp "displayItems") (EVar "xs")))) (ELit (LString " }"))))))))
(DTypeSig false "ascendingL" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "ascendingL" ((PList)) (EVar "True"))
(DFunDef false "ascendingL" ((PCons PWild (PList))) (EVar "True"))
(DFunDef false "ascendingL" ((PCons (PVar "x") (PCons (PVar "y") (PVar "rest")))) (EBinOp "&&" (EApp (EApp (EMethodRef "lte") (EVar "x")) (EVar "y")) (EApp (EDictApp "ascendingL") (EBinOp "::" (EVar "y") (EVar "rest")))))
(DProp false "Display HashSet is layout-independent" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EDictApp "fromList") (EVar "xs"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EMethodRef "display") (EVar "s")) (EApp (EMethodRef "display") (EApp (EDictApp "fromList") (EApp (EMethodRef "toList") (EVar "s"))))) (EBinOp "==" (EApp (EMethodRef "display") (EVar "s")) (EApp (EMethodRef "display") (EApp (EDictApp "fromList") (EApp (EVar "L.reverse") (EApp (EMethodRef "toList") (EVar "s"))))))))))
(DProp false "Display HashSet agrees with Eq and lists elements ascending" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EApp (EVar "L.reverse") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EDictApp "ascendingL") (EApp (EVar "L.sort") (EApp (EVar "elemList") (EVar "a")))) (EBinOp "==" (EApp (EApp (EMethodRef "eq") (EVar "a")) (EVar "b")) (EBinOp "==" (EApp (EMethodRef "display") (EVar "a")) (EApp (EMethodRef "display") (EVar "b"))))))))
