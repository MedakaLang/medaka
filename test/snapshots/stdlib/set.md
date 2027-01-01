# META
source_lines=1069
stages=DESUGAR,MARK
# SOURCE
{- | An immutable set of distinct elements, ordered by `Ord`.

   `Set a` is a balanced binary search tree. Membership, insertion, and
   deletion cost `O(log n)`, and `size` is `O(1)`. Every operation returns a
   new set and leaves the original unchanged; the two share whatever
   structure they have in common.

   `toList` and the `Foldable` methods visit elements in ascending order,
   except `foldRight`, which combines from the largest down.
   The literal `Set { x, ... }` builds a set in a file that imports the type, as
   `import set.{Set}` does; the empty set is `Set.empty`. For elements that are
   `Hashable` but not `Ord`, or whose order does not matter, see `hash_set`. -}

-- `Set a` is a weight-balanced binary search tree, the same Adams / Haskell
-- `Data.Set` scheme as `map.mdk`, but storing only an element per node (no
-- value).  The invariants are identical:
--
--   • search:   elements in the left subtree < node element < the right
--   • balance:  neither subtree is more than 3 times the other (the bound delta)
--
-- maintained by the smart constructors `balance`, `balanceL` and `balanceR`.  Most operations carry an
-- `Ord a` constraint while the pure walks (`size`, `toList`, the folds) do
-- not.
--
-- This is a standalone tree rather than a wrapper over `Map a Unit`: it keeps
-- the module self-contained (no cross-module name clashes on `insert`/
-- `union`/…) and avoids the per-node `Unit` payload.  The balancing mirrors
-- map.mdk's, which the property tests below re-verify.

-- set/map are identical weight-balanced-tree bodies over DISTINCT ADTs; consolidation needs a Set = Map _ Unit refactor (out of scope).
-- lint-disable-file rule-duplicate-body

import core.{
  Ordering(..),
  Ord,
  Debug,
  Display,
  Foldable,
  Semigroup,
  Monoid,
  Option,
  FromEntries,
}
import list.{intersperse, isSortedBy, sort, sortBy}
import seq.{Seq, unfold}

{- | An immutable set of distinct elements, ordered by `Ord`.

   The type is abstract: a set is made by `empty`, `singleton`, `fromList` or
   a `Set { x, ... }` literal, and read and changed through this module's
   functions, which keep the tree balanced. -}
export data Set a = Tip | Bin Int a (Set a) (Set a)

-- ── Internal smart constructors (mirror map.mdk) ────────────────────────

bin : a -> Set a -> Set a -> Set a
bin x l r = Bin (size l + size r + 1) x l r

{- `balance` is `bin` plus a rebalancing check: when one subtree grows past
   3 times the other (the bound delta), a single or double rotation (the ratio 2
   decides which) restores the weight invariant. -}
balance : a -> Set a -> Set a -> Set a
balance x l r
  | size l + size r <= 1 = bin x l r
  | size r > 3 * size l = rotateL x l r
  | size l > 3 * size r = rotateR x l r
  | otherwise = bin x l r

-- `balanceL` repairs a node whose left subtree may have grown (an insert into
-- `l`) or whose right subtree may have shrunk (a delete from `r`); only the
-- left-heavy check can fire. `balanceR` is the mirror image. Both match each
-- child once and read the cached sizes directly.
balanceL : a -> Set a -> Set a -> Set a
balanceL x Tip r = Bin (size r + 1) x Tip r
balanceL x (l@(Bin sl _ _ _)) Tip =
  if sl <= 1 then Bin (sl + 1) x l Tip else rotateR x l Tip
balanceL x (l@(Bin sl _ _ _)) (r@(Bin sr _ _ _)) =
  if sl > 3 * sr && sl + sr > 1 then rotateR x l r else Bin (sl + sr + 1) x l r

balanceR : a -> Set a -> Set a -> Set a
balanceR x l Tip = Bin (size l + 1) x l Tip
balanceR x Tip (r@(Bin sr _ _ _)) =
  if sr <= 1 then Bin (sr + 1) x Tip r else rotateL x Tip r
balanceR x (l@(Bin sl _ _ _)) (r@(Bin sr _ _ _)) =
  if sr > 3 * sl && sl + sr > 1 then rotateL x l r else Bin (sl + sr + 1) x l r

rotateL : a -> Set a -> Set a -> Set a
rotateL x l (r@(Bin _ _ rl rr)) =
  if size rl < 2 * size rr then singleL x l r else doubleL x l r
rotateL _x _l Tip = panic "Set.rotateL: empty right subtree"

rotateR : a -> Set a -> Set a -> Set a
rotateR x (l@(Bin _ _ ll lr)) r =
  if size lr < 2 * size ll then singleR x l r else doubleR x l r
rotateR _x Tip _r = panic "Set.rotateR: empty left subtree"

singleL : a -> Set a -> Set a -> Set a
singleL x1 t1 (Bin _ x2 t2 t3) = bin x2 (bin x1 t1 t2) t3
singleL _x1 _t1 Tip = panic "Set.singleL: empty right subtree"

singleR : a -> Set a -> Set a -> Set a
singleR x1 (Bin _ x2 t1 t2) t3 = bin x2 t1 (bin x1 t2 t3)
singleR _x1 Tip _t3 = panic "Set.singleR: empty left subtree"

doubleL : a -> Set a -> Set a -> Set a
doubleL x1 t1 (Bin _ x2 (Bin _ x3 t2 t3) t4) =
  bin x3 (bin x1 t1 t2) (bin x2 t3 t4)
doubleL _x1 _t1 _ = panic "Set.doubleL: malformed right subtree"

doubleR : a -> Set a -> Set a -> Set a
doubleR x1 (Bin _ x2 t1 (Bin _ x3 t2 t3)) t4 =
  bin x3 (bin x2 t1 t2) (bin x1 t3 t4)
doubleR _x1 _ _t4 = panic "Set.doubleR: malformed left subtree"

-- # Construction

{- | The set with no elements.

   It needs no `Ord a`, where the prelude's `empty` at this type does.

   > toList (insert 1 empty)
   [1] -}
export
empty : Set a
empty = Tip

{- | A set with one element.

   > size (singleton 5)
   1 -}
export
singleton : a -> Set a
singleton x = Bin 1 x Tip Tip

{- | A set holding the elements of a list, without duplicates.

   The `Set { x, ... }` literal is the same operation.

   > toList (fromList [3, 1, 2, 3, 1])
   [1, 2, 3]
   > size (fromList [0.0 / 0.0, 1.0, 0.0 / 0.0])
   2 -}
export
fromList : Ord a => List a -> Set a
fromList xs =
  let n = ascendingRunLength xs
  if n == length xs then fst (buildAscending n xs) else fromUnsorted xs

-- Length of the longest prefix whose elements are strictly ascending.
ascendingRunLength : Ord a => List a -> Int
ascendingRunLength [] = 0
ascendingRunLength (x :: rest) = ascendingRunFrom x 1 rest

ascendingRunFrom : Ord a => a -> Int -> List a -> Int
ascendingRunFrom _ n [] = n
ascendingRunFrom prev n (x :: rest) =
  if lt prev x then ascendingRunFrom x (n + 1) rest else n

-- Builds a perfectly balanced tree from the first `n` elements and returns it
-- with the elements that follow. The first `n` must be strictly ascending.
buildAscending : Int -> List a -> (Set a, List a)
buildAscending n xs
  | n <= 0 = (Tip, xs)
  | otherwise = buildNode n xs

buildNode : Int -> List a -> (Set a, List a)
buildNode n xs =
  let nl = (n - 1) / 2
  let nr = n - 1 - nl
  let (l, rest) = buildAscending nl xs
  match rest
    x :: rest2 =>
      let (r, rest3) = buildAscending nr rest2
      (Bin n x l r, rest3)
    [] => panic "Set.buildNode: fewer elements than the run length"

-- Stable-sorts, keeps the last of each run of elements that `compare` calls
-- equal (the later one wins, as with `insert`), and builds the tree in one
-- linear pass.
fromUnsorted : Ord a => List a -> Set a
fromUnsorted xs =
  let ys = dedupeLast (sortBy compare xs)
  fst (buildAscending (length ys) ys)

dedupeLast : Ord a => List a -> List a
dedupeLast [] = []
dedupeLast [x] = [x]
dedupeLast (x :: rest@(y :: _)) = match compare x y
  Eq => dedupeLast rest
  _ => x :: dedupeLast rest

-- > size (Set { 1, 2, 3, 2, 1 })
-- 3
-- > size (Set { } : Set Int)
-- 0

-- # Query

{- | The number of elements, in `O(1)`.

   > size (fromList [1, 2, 3, 2])
   3 -}
export
size : Set a -> Int
size Tip = 0
size (Bin s _ _ _) = s

{- | Whether `x` is a member.

   > has 2 (fromList [1, 2, 3])
   True
   > has 9 (fromList [1, 2, 3])
   False -}
export
has : Ord a => a -> Set a -> Bool
has _x Tip = False
has x (Bin _ y l r) = match compare x y
  Lt => has x l
  Gt => has x r
  Eq => True

-- # Insertion and deletion

{- | The set with `x` added.

   Unchanged when `x` is already a member.

   > size (insert 9 (fromList [1, 2, 3]))
   4 -}
export
insert : Ord a => a -> Set a -> Set a
insert x Tip = singleton x
insert x (Bin s y l r) = match compare x y
  Lt => balanceL y (insert x l) r
  Gt => balanceR y l (insert x r)
  Eq => Bin s x l r

-- > size (insert 2 (fromList [1, 2, 3]))
-- 3

{- | The set without `x`.

   Unchanged when `x` is not a member.

   > has 2 (delete 2 (fromList [1, 2, 3]))
   False -}
export
delete : Ord a => a -> Set a -> Set a
delete _x Tip = Tip
delete x (Bin _ y l r) = match compare x y
  Lt => balanceR y (delete x l) r
  Gt => balanceL y l (delete x r)
  Eq => glue l r

-- > toList (delete 9 (fromList [1, 2, 3]))
-- [1, 2, 3]
-- > size (delete 9 (fromList [1, 2, 3]))
-- 3

{- `glue` joins two subtrees that were siblings under a now-deleted node (every
   element on the left below every element on the right), promoting the max of
   the larger side (or the min of the other) to keep the result balanced. -}
glue : Set a -> Set a -> Set a
glue Tip r = r
glue l Tip = l
glue l r
  | size l > size r = glueMax l r
  | otherwise = glueMin l r

glueMax : Set a -> Set a -> Set a
glueMax l r = match maxView l
  None => r
  Some (x, l') => balanceR x l' r

glueMin : Set a -> Set a -> Set a
glueMin l r = match minView r
  None => l
  Some (x, r') => balanceL x l r'

-- # Minimum and maximum

{- | The smallest element and the set without it, or `None` when the set is
   empty.

   > minView (fromList [2, 1, 3])
   Some (1, fromList [2, 3]) -}
export
minView : Set a -> Option (a, Set a)
minView Tip = None
minView (Bin _ x l r) = match minView l
  None => Some (x, r)
  Some (xm, l') => Some (xm, balanceR x l' r)

-- > minView (Set { } : Set Int)
-- None

{- | The largest element and the set without it, or `None` when the set is
   empty.

   > maxView (fromList [2, 1, 3])
   Some (3, fromList [1, 2]) -}
export
maxView : Set a -> Option (a, Set a)
maxView Tip = None
maxView (Bin _ x l r) = match maxView r
  None => Some (x, l)
  Some (xm, r') => Some (xm, balanceL x l r')

-- > maxView (Set { } : Set Int)
-- None

{- | The smallest element, or `None` when the set is empty.

   > getMin (fromList [3, 1, 2])
   Some 1 -}
export
getMin : Set a -> Option a
getMin Tip = None
getMin (Bin _ x Tip _) = Some x
getMin (Bin _ _ l _) = getMin l

{- | The largest element, or `None` when the set is empty.

   > getMax (fromList [3, 1, 2])
   Some 3 -}
export
getMax : Set a -> Option a
getMax Tip = None
getMax (Bin _ x _ Tip) = Some x
getMax (Bin _ _ _ r) = getMax r

{- | The set without its smallest element.

   Unchanged when the set is empty.

   > toList (deleteMin (fromList [3, 1, 2]))
   [2, 3] -}
export
deleteMin : Set a -> Set a
deleteMin s = match minView s
  None => Tip
  Some (_, s') => s'

{- | The set without its largest element.

   Unchanged when the set is empty.

   > toList (deleteMax (fromList [3, 1, 2]))
   [1, 2] -}
export
deleteMax : Set a -> Set a
deleteMax s = match maxView s
  None => Tip
  Some (_, s') => s'

-- ── Folds (ascending element order) ─────────────────────────────────────

elementsOnto : Set a -> List a -> List a
elementsOnto Tip acc = acc
elementsOnto (Bin _ x l r) acc = elementsOnto l (x :: elementsOnto r acc)

foldrSet : (a -> b -> <e> b) -> b -> Set a -> <e> b
foldrSet _f z Tip = z
foldrSet f z (Bin _ x l r) = foldrSet f (f x (foldrSet f z r)) l

foldlSet : (b -> a -> <e> b) -> b -> Set a -> <e> b
foldlSet _f z Tip = z
foldlSet f z (Bin _ x l r) = foldlSet f (f (foldlSet f z l) x) r

-- The elements still to visit: the next element, its right subtree, and the
-- frames above it. Invariant: every element in a frame's right subtree is
-- above the frame's element and below the element of the frame above it, so
-- the head of an `Enum` is always the smallest element not yet produced.
data Enum a = End | More a (Set a) (Enum a)

consEnum : Set a -> Enum a -> Enum a
consEnum Tip e = e
consEnum (Bin _ x l r) e = consEnum l (More x r e)

consEnumFrom : Ord a => a -> Set a -> Enum a -> Enum a
consEnumFrom _ Tip e = e
consEnumFrom from (Bin _ x l r) e =
  if x < from then consEnumFrom from r e else consEnumFrom from l (More x r e)

-- An adapter's sequence carries its `Enum` as a thunk, so the descent that
-- builds it runs when an element is requested, not when the sequence is built.
stepEnum : (Unit -> Enum a) -> Option (a, Unit -> Enum a)
stepEnum pending = match pending ()
  End => None
  More x r e => Some (x, _ => consEnum r e)

{- | The elements in ascending order, produced on demand.

   > toList (toSeq (fromList [3, 1, 2]))
   [1, 2, 3] -}
export
toSeq : Set a -> Seq a
toSeq s = unfold stepEnum (_ => consEnum s End)

{- | The elements that are at least `from`, in ascending order.

   > toList (toSeqFrom 2 (fromList [3, 1, 2]))
   [2, 3] -}
export
toSeqFrom : Ord a => a -> Set a -> Seq a
toSeqFrom from s = unfold stepEnum (_ => consEnumFrom from s End)

-- ── Split / join ────────────────────────────────────────────────────────

{- The join-based kit (Adams 1992; Blelloch, Ferizovic & Sun 2016) — the mirror
   of the one in map.mdk; see that module for the full rationale.  `balance`
   above only repairs a one-element imbalance, which is all an insert or delete
   can create; combining two whole sets needs primitives that cope with
   subtrees of wildly different weights:

     • `link x l r` — rebuild `l < x < r` into one balanced set, any weights.
     • `link2 l r`  — the same without a dividing element, for when that
                      element is being dropped (`difference`).

   With `splitAt`, every operation below divides and conquers over the tree
   *structure* rather than re-inserting every element one at a time. -}

insertMin : a -> Set a -> Set a
insertMin x Tip = singleton x
insertMin x (Bin _ y l r) = balanceL y (insertMin x l) r

insertMax : a -> Set a -> Set a
insertMax x Tip = singleton x
insertMax x (Bin _ y l r) = balanceR y l (insertMax x r)

-- Join `l < x < r` for arbitrarily unbalanced `l`/`r`: descend the heavy side
-- until the weights are within the factor of 3 `balance` keeps, rebalancing on the way out.
link : a -> Set a -> Set a -> Set a
link x Tip r = insertMin x r
link x l Tip = insertMax x l
link x (l@(Bin sl xl ll rl)) (r@(Bin sr xr lr rr))
  | 3 * sl < sr = balance xr (link x l lr) rr
  | 3 * sr < sl = balance xl ll (link x rl r)
  | otherwise = bin x l r

-- `link` with no dividing element — every element of `l` is below every
-- element of `r`.  Falls back to `glue` once the weights are comparable.
link2 : Set a -> Set a -> Set a
link2 Tip r = r
link2 l Tip = l
link2 (l@(Bin sl xl ll rl)) (r@(Bin sr xr lr rr))
  | 3 * sl < sr = balance xr (link2 l lr) rr
  | 3 * sr < sl = balance xl ll (link2 rl r)
  | otherwise = glue l r

-- Split a set around an element: everything below it, everything above it.
-- The element itself (if present) is dropped -- `split` reports it.
splitAt : Ord a => a -> Set a -> (Set a, Set a)
splitAt _x Tip = (Tip, Tip)
splitAt x (Bin _ y l r) = match compare x y
  Lt =>
    let (below, above) = splitAt x l
    (below, link y above r)
  Gt =>
    let (below, above) = splitAt x r
    (link y l below, above)
  Eq => (l, r)

{- | The elements below `x`, whether `x` is a member, and the elements above `x`.

   > split 2 (fromList [1, 2, 3])
   (fromList [1], True, fromList [3])
   > split 5 (fromList [1, 3])
   (fromList [1, 3], False, fromList []) -}
export
split : Ord a => a -> Set a -> (Set a, Bool, Set a)
split _x Tip = (Tip, False, Tip)
split x (Bin _ y l r) = match compare x y
  Lt =>
    let (below, found, above) = split x l
    (below, found, link y above r)
  Gt =>
    let (below, found, above) = split x r
    (link y l below, found, above)
  Eq => (l, True, r)

-- # Neighbours

{- | The greatest element below `x`, or `None` when there is none.

   `x` itself does not count.

   > getBelow 3 (fromList [1, 3, 5])
   Some 1
   > getBelow 1 (fromList [1, 3, 5])
   None -}
export
getBelow : Ord a => a -> Set a -> Option a
getBelow x s = go None s
  where
    go best Tip = best
    go best (Bin _ y l r) = match compare x y
      Gt => go (Some y) r
      _ => go best l

{- | The greatest element at or below `x`, or `None` when there is none.

   > getAtMost 3 (fromList [1, 3, 5])
   Some 3
   > getAtMost 4 (fromList [1, 3, 5])
   Some 3 -}
export
getAtMost : Ord a => a -> Set a -> Option a
getAtMost x s = go None s
  where
    go best Tip = best
    go best (Bin _ y l r) = match compare x y
      Lt => go best l
      Eq => Some y
      Gt => go (Some y) r

{- | The least element at or above `x`, or `None` when there is none.

   > getAtLeast 3 (fromList [1, 3, 5])
   Some 3
   > getAtLeast 4 (fromList [1, 3, 5])
   Some 5 -}
export
getAtLeast : Ord a => a -> Set a -> Option a
getAtLeast x s = go None s
  where
    go best Tip = best
    go best (Bin _ y l r) = match compare x y
      Lt => go (Some y) l
      Eq => Some y
      Gt => go best r

{- | The least element above `x`, or `None` when there is none.

   `x` itself does not count.

   > getAbove 3 (fromList [1, 3, 5])
   Some 5
   > getAbove 5 (fromList [1, 3, 5])
   None -}
export
getAbove : Ord a => a -> Set a -> Option a
getAbove x s = go None s
  where
    go best Tip = best
    go best (Bin _ y l r) = match compare x y
      Lt => go (Some y) l
      _ => go best r

-- # Filtering

-- `Filterable` requires `Mappable`, and a set cannot be mapped without `Ord`
-- on the result, so `Set` has no `Filterable` instance.

{- | The elements that satisfy the predicate. The predicate is called once per
   element, in ascending order.

   `Set` has no `Filterable` instance, so the prelude `filter` does not take a
   set.

   This `filter` shadows the prelude's `filter` under `import set.*` and
   `import set.{filter}`.

   > toList (filter (n => n % 2 == 0) (fromList [1, 2, 3, 4]))
   [2, 4] -}
export
filter : (a -> <e> Bool) -> Set a -> <e> Set a
filter _p Tip = Tip
filter p (Bin _ x l r) =
  let l2 = filter p l
  let keep = p x
  let r2 = filter p r
  if keep then link x l2 r2 else link2 l2 r2

{- | The set with the function applied to every element.

   Elements that map to the same result become one. The function is called
   once per element, in ascending order.

   A `Set` is not `Mappable`, because the result needs `Ord`. After
   `import set.{map}` the bare name is this function, not the prelude's.

   > map (n => n * 10) (fromList [1, 2, 3])
   fromList [10, 20, 30]
   > map (n => n % 2) (fromList [1, 2, 3, 4])
   fromList [0, 1] -}
export
map : Ord b => (a -> <e> b) -> Set a -> <e> Set b
map f s = foldlSet (acc x => insert (f x) acc) Tip s

{- | The elements that satisfy the predicate, and the elements that do not, as
   `(accepted, rejected)`. The predicate is called once per element, in
   ascending order.

   > partition (n => n % 2 == 0) (fromList [1, 2, 3, 4])
   (fromList [2, 4], fromList [1, 3]) -}
export
partition : Ord a => (a -> <e> Bool) -> Set a -> <e> (Set a, Set a)
-- Same order, same reason as `filter`: left, this element, right.
partition _p Tip = (Tip, Tip)
partition p (Bin _ x l r) =
  let (lyes, lno) = partition p l
  let keep = p x
  let (ryes, rno) = partition p r
  if keep then
    (link x lyes ryes, link2 lno rno)
  else
    (link2 lyes ryes, link x lno rno)

-- # Set algebra

-- These operations are divide-and-conquer over the tree structure, costing
-- `O(m log(n/m + 1))` for sets of sizes `m <= n`.

{- | The elements in either set.

   `++` on sets is `union`.

   > toList (union (fromList [1, 2]) (fromList [2, 3]))
   [1, 2, 3] -}
export
union : Ord a => Set a -> Set a -> Set a
union Tip b = b
union a Tip = a
union (Bin _ x l r) b =
  let (bl, br) = splitAt x b
  -- `x`'s counterpart in `b` was dropped by `splitAt`, so the left set wins.
  link x (union l bl) (union r br)

-- > toList (union (fromList [1, 2]) (fromList [3, 4]))
-- [1, 2, 3, 4]
-- > toList (union (fromList [1, 2, 3]) (fromList [2]))
-- [1, 2, 3]

{- | The elements in both sets.

   > toList (intersection (fromList [1, 2, 3]) (fromList [2, 3, 4]))
   [2, 3] -}
export
intersection : Ord a => Set a -> Set a -> Set a
intersection Tip _b = Tip
intersection _a Tip = Tip
intersection (Bin _ x l r) b =
  let (bl, found, br) = split x b
  let l2 = intersection l bl
  let r2 = intersection r br
  if found then link x l2 r2 else link2 l2 r2

-- > toList (intersection (fromList [1, 2]) (fromList [3, 4]))
-- []
-- > toList (intersection (fromList [1, 2, 3]) (fromList [2]))
-- [2]

{- | The elements of every set in the list.

   > toList (unions [fromList [1, 2], fromList [2, 3], fromList [5]])
   [1, 2, 3, 5] -}
export
unions : Ord a => List (Set a) -> Set a
unions ss = unionsFrom Tip ss

-- The list is walked in chunks of 1024 sets, so a list of `n` sets costs at
-- most `n / 1024 + 1024` frames on an evaluator with no tail calls.
unionsFrom : Ord a => Set a -> List (Set a) -> Set a
unionsFrom acc [] = acc
unionsFrom acc ss = match unionsChunk 1024 acc ss
  (acc2, rest) => unionsFrom acc2 rest

unionsChunk : Ord a => Int -> Set a -> List (Set a) -> (Set a, List (Set a))
unionsChunk _ acc [] = (acc, [])
unionsChunk 0 acc ss = (acc, ss)
unionsChunk k acc (s :: rest) = unionsChunk (k - 1) (union acc s) rest

{- | The elements of the first set that are not in the second.

   > toList (difference (fromList [1, 2, 3]) (fromList [2]))
   [1, 3] -}
export
difference : Ord a => Set a -> Set a -> Set a
difference Tip _b = Tip
difference a Tip = a
difference a (Bin _ x l r) =
  let (al, ar) = splitAt x a
  -- `splitAt` already dropped `x` from both halves, so it is simply not rebuilt.
  link2 (difference al l) (difference ar r)

-- > toList (difference (fromList [1, 2]) (fromList [3, 4]))
-- [1, 2]
-- > toList (difference (fromList [1, 2, 3]) (fromList [1, 2, 3]))
-- []

{- | The elements that are in exactly one of the two sets.

   > toList (symmetricDifference (fromList [1, 2, 3]) (fromList [2, 3, 4]))
   [1, 4] -}
export
symmetricDifference : Ord a => Set a -> Set a -> Set a
symmetricDifference Tip b = b
symmetricDifference a Tip = a
symmetricDifference (Bin _ x l r) b =
  let (bl, found, br) = split x b
  let l2 = symmetricDifference l bl
  let r2 = symmetricDifference r br
  if found then link2 l2 r2 else link x l2 r2

{- | Whether the two sets have no element in common.

   > isDisjoint (fromList [1, 2]) (fromList [3, 4])
   True
   > isDisjoint (fromList [1, 2]) (fromList [2, 3])
   False -}
export
isDisjoint : Ord a => Set a -> Set a -> Bool
isDisjoint Tip _b = True
isDisjoint _a Tip = True
isDisjoint (Bin _ x l r) b =
  let (bl, found, br) = split x b
  not found && isDisjoint l bl && isDisjoint r br

{- | Whether every element of the first set is in the second.

   > isSubsetOf (fromList [1, 2]) (fromList [1, 2, 3])
   True
   > isSubsetOf (fromList [1, 4]) (fromList [1, 2, 3])
   False -}
export
isSubsetOf : Ord a => Set a -> Set a -> Bool
isSubsetOf a b = size a <= size b && subsetGo a b

{- The size test above is an O(1) reject that settles the commonest `False`.
   Past it, `subsetGo` splits `b` around `a`'s root and recurses -- so a missing
   element aborts the whole walk through `&&` instead of being folded over the
   rest of `a`.  (A `foldrSet (x acc => acc && has x b) True a`
   short-circuits each individual `has`, but the fold still visits every
   element of `a` after the answer is already known.)  Splitting also shrinks
   `b` on the way down, giving O(|a|·log(|b|/|a| + 1)) rather than a fixed
   O(|a|·log|b|). -}
subsetGo : Ord a => Set a -> Set a -> Bool
subsetGo Tip _b = True
subsetGo _a Tip = False
subsetGo (Bin _ x l r) b =
  let (bl, found, br) = split x b
  found && subsetGo l bl && subsetGo r br

-- ── Typeclass instances ─────────────────────────────────────────────────

-- In-order walk that stops at the first `Break`. A step's own `ControlFlow` is
-- returned as it came, so a walk allocates nothing beyond what `f` allocates.
foldUntilTree : (b -> a -> <e> ControlFlow b) -> b -> Set a -> <e> ControlFlow b
foldUntilTree f z0 t0 = go z0 t0
  where
    go z Tip = Continue z
    go z (Bin _ x l r) = match l
      Tip => visit z x r
      _ =>
        let left = go z l
        match left
          Break _ => left
          Continue z' => visit z' x r
    visit z x r =
      let step = f z x
      match step
        Break _ => step
        Continue z' => match r
          Tip => step
          _ => go z' r

{- | The `Foldable` methods visit elements in ascending order, so `toList`,
   `length`, `elem`, `sum`, `maximum`, `any`, and `all` work on a set.
   `foldRight` combines from the largest down.

   > toList (fromList [3, 1, 2, 1])
   [1, 2, 3]
   > length (fromList [3, 1, 2, 1])
   3 -}
export impl Foldable Set where
  fold f z s = foldlSet f z s
  foldRight f z s = foldrSet f z s
  foldUntil f z s = match foldUntilTree f z s
    Continue r => r
    Break r => r
  toList s = elementsOnto s []
  isEmpty Tip = True
  isEmpty _ = False
  length s = size s

{- | Two sets are equal when they hold the same elements, regardless of how
   they were built.

   > eq (fromList [1, 2, 3]) (fromList [3, 2, 1, 2])
   True -}
export impl Eq (Set a) requires Eq a where
  eq a b = size a == size b && walkEnums eqLeaf (enumAll a) (enumAll b)

{- | Sets compare lexicographically by their ascending element lists.

   > compare (fromList [1, 2]) (fromList [1, 3])
   Lt -}
export impl Ord (Set a) requires Ord a where
  compare a b = walkEnums compareLeaf (enumAll a) (enumAll b)

{- | Sets hash by their ascending element list, so equal sets hash equally. -}
export impl Hashable (Set a) requires Hashable a where
  hash s = hash (toList s)

{- | `debug` renders a set as `fromList [x, ...]`.

   > debug (fromList [1, 2, 3])
   "fromList [1, 2, 3]" -}
export impl Debug (Set a) requires Debug a where
  debug s = "fromList \{debug (toList s)}"

-- Comma-joined elements for `Display (Set a)`; renders via `display` (unquoted).
displaySetItems : Display a => List a -> String
displaySetItems xs =
  stringConcat (intersperse ", " (foldRight (x acc => display x :: acc) [] xs))

{- | `display` renders a set in its literal syntax, `Set { x, ... }`.

   > display (fromList [1, 2, 3])
   "Set { 1, 2, 3 }"
   > display (empty : Set Int)
   "Set {}" -}
export impl Display (Set a) requires Display a where
  display s = match toList s
    [] => "Set {}"
    xs => "Set { \{displaySetItems xs} }"

-- | `++` on sets is `union`.
export impl Semigroup (Set a) requires Ord a where
  append a b = union a b

-- | The `Set { x, ... }` literal builds its set through this instance.
export impl FromEntries (Set a) a requires Ord a where
  fromEntries es = fromList es

-- `empty` is nullary and dispatches on its result type; `Tip` needs no dict,
-- so it grounds cleanly.
{- | The set with no elements.

   > isEmpty (empty : Set Int)
   True -}
export impl Monoid (Set a) requires Ord a where
  empty = Tip

-- # Invariants

{- | Whether the set's internal tree satisfies its invariants: elements in
   search order, correct cached sizes, and balanced subtrees.

   Every set built with this module's functions is well formed. This is a
   debugging aid and the basis of the module's property tests.

   > wellFormed (fromList [5, 3, 8, 1, 4, 7, 9, 2, 6])
   True -}
export
wellFormed : Ord a => Set a -> Bool
wellFormed Tip = True
wellFormed (Bin s x l r) =
  let sizeOk = size l + size r + 1 == s
  let orderOk = allElems (e => lt e x) l && allElems (e => gt e x) r
  sizeOk && balancedAt l r && orderOk && wellFormed l && wellFormed r

-- > wellFormed (Set { } : Set Int)
-- True

allElems : (a -> Bool) -> Set a -> Bool
allElems _p Tip = True
allElems p (Bin _ x l r) = p x && allElems p l && allElems p r

balancedAt : Set a -> Set a -> Bool
balancedAt l r =
  let sl = size l
  let sr = size r
  if sl + sr <= 1 then True else sl <= 3 * sr && sr <= 3 * sl

-- # Lockstep walks for Eq and Ord

enumAll : Set a -> Enum a
enumAll s = consEnum s End

-- A lockstep walk over two enumerations: a verdict, or both enumerations
-- resumed after a chunk. A verdict ends the walk without visiting the rest.
data Walk a r = Decided r | Resume (Enum a) (Enum a)

-- Chunks of 16 elements, then doubling sizes: the per-element step stays a
-- leaf call, and the recursion depth stays logarithmic in the element count.
walkEnums : (Int -> Enum a -> Enum a -> Walk a r) -> Enum a -> Enum a -> r
walkEnums leaf x0 y0 = more 16 x0 y0
  where
    more size x y = match walkChunk leaf size x y
      Decided result => result
      Resume x1 y1 => more (walkNextSize size) x1 y1

walkNextSize : Int -> Int
walkNextSize size = if size < 1073741824 then size * 2 else size

walkChunk : (Int -> Enum a -> Enum a -> Walk a r) ->
  Int ->
  Enum a ->
  Enum a ->
  Walk a r
walkChunk leaf size x y =
  if size <= 16 then
    leaf size x y
  else
    let left = size / 2
    match walkChunk leaf left x y
      Resume x1 y1 => walkChunk leaf (size - left) x1 y1
      done => done

eqLeaf : Eq a => Int -> Enum a -> Enum a -> Walk a Bool
eqLeaf 0 x y = Resume x y
eqLeaf _ End End = Decided True
eqLeaf count (More a1 r1 e1) (More a2 r2 e2) =
  if a1 == a2 then
    eqLeaf (count - 1) (consEnum r1 e1) (consEnum r2 e2)
  else
    Decided False
eqLeaf _ _ _ = Decided False

compareLeaf : Ord a => Int -> Enum a -> Enum a -> Walk a Ordering
compareLeaf 0 x y = Resume x y
compareLeaf _ End End = Decided Eq
compareLeaf _ End _ = Decided Lt
compareLeaf _ _ End = Decided Gt
compareLeaf count (More a1 r1 e1) (More a2 r2 e2) = match compare a1 a2
  Eq => compareLeaf (count - 1) (consEnum r1 e1) (consEnum r2 e2)
  other => Decided other

-- ── Properties ──────────────────────────────────────────────────────────

prop "fromList builds a well-formed tree" (xs : List Int) =
  wellFormed (fromList xs)

prop "fromList agrees with naive fold-insert" (xs : List Int) =
  let naive = fold (s x => insert x s) Tip xs
  eq (toList (fromList xs)) (toList naive)

prop "fromList agrees with naive on a sorted prefix then an unsorted tail" (xs : List Int) =
  let ys = sort xs ++ xs
  eq (toList (fromList ys)) (toList (fold (s x => insert x s) Tip ys))
    && wellFormed (fromList ys)

prop "minView and maxView keep the set well-formed at every step" (xs : List Int) =
  let s = fromList xs
  match (minView s, maxView s)
    (Some (_, a), Some (_, b)) => wellFormed a && wellFormed b
    (None, None) => True
    _ => False

prop "elements come out strictly ascending (sorted, deduped)" (xs : List Int) =
  isSortedBy (<) (toList (fromList xs))

prop "insert then member" (x : Int) (xs : List Int) =
  has x (insert x (fromList xs))

prop "insert preserves well-formedness" (x : Int) (xs : List Int) =
  wellFormed (insert x (fromList xs))

prop "delete removes the element and preserves well-formedness" (x : Int) (xs : List Int) =
  let s = delete x (fromList xs)
  not (has x s) && wellFormed s

prop "union preserves well-formedness" (xs : List Int) (ys : List Int) =
  wellFormed (union (fromList xs) (fromList ys))

prop "intersection elements are in both sets" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  foldrSet (e acc => acc && has e a && has e b) True (intersection a b)

prop "intersection preserves well-formedness" (xs : List Int) (ys : List Int) =
  wellFormed (intersection (fromList xs) (fromList ys))

prop "difference elements are in the first but not the second" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  foldrSet (e acc => acc && has e a && not (has e b)) True (difference a b)

prop "difference preserves well-formedness" (xs : List Int) (ys : List Int) =
  wellFormed (difference (fromList xs) (fromList ys))

prop "union is commutative on the sorted element list" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  eq (toList (union a b)) (toList (union b a))

prop "size of a union is at most the sum of sizes" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  size (union a b) <= size a + size b

prop "difference elements stay in the first set" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  foldrSet (e acc => acc && has e a) True (difference a b)

prop "deleting a member removes it" (x : Int) (xs : List Int) =
  not (has x (delete x (insert x (fromList xs))))

{- The naive fold-insert bodies the join-based set algebra replaced.
   Obviously correct and obviously slow, which makes them the differential
   oracle for the fast versions: the properties below assert the two agree
   element-for-element on random inputs.  A join-based operation that silently
   corrupted the weight-balance invariant would still answer every doctest
   correctly, so `wellFormed` is asserted alongside each one. -}

naiveUnion : Ord a => Set a -> Set a -> Set a
naiveUnion a b = foldrSet (x acc => insert x acc) b a

naiveIntersection : Ord a => Set a -> Set a -> Set a
naiveIntersection a b = foldrSet (naiveIntersectStep b) Tip a

naiveIntersectStep : Ord a => Set a -> a -> Set a -> Set a
naiveIntersectStep b x acc = if has x b then insert x acc else acc

naiveDifference : Ord a => Set a -> Set a -> Set a
naiveDifference a b = foldrSet (x acc => delete x acc) a b

naiveIsSubsetOf : Ord a => Set a -> Set a -> Bool
naiveIsSubsetOf a b = foldrSet (x acc => acc && has x b) True a

prop "union agrees with naive fold-insert and stays well-formed" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  let got = union a b
  eq (toList got) (toList (naiveUnion a b)) && wellFormed got

prop "union elements stay strictly ascending" (xs : List Int) (ys : List Int) =
  isSortedBy (<) (toList (union (fromList xs) (fromList ys)))

prop "intersection agrees with naive and stays well-formed" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  let got = intersection a b
  eq (toList got) (toList (naiveIntersection a b)) && wellFormed got

prop "difference agrees with naive and stays well-formed" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  let got = difference a b
  eq (toList got) (toList (naiveDifference a b)) && wellFormed got

prop "isSubsetOf agrees with the naive fold" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  let b = fromList ys
  eq (isSubsetOf a b) (naiveIsSubsetOf a b)

prop "a subset of a union is recognized" (xs : List Int) (ys : List Int) =
  let a = fromList xs
  isSubsetOf a (union a (fromList ys))

prop "splitAt partitions around the element and both halves stay well-formed" (x : Int) (xs : List Int) =
  let (below, above) = splitAt x (fromList xs)
  wellFormed below
    && wellFormed above
    && allElems (b => lt b x) below
    && allElems (a => gt a x) above

prop "link rebuilds a well-formed set from a split" (x : Int) (xs : List Int) =
  let (below, above) = splitAt x (fromList xs)
  let rebuilt = link x below above
  wellFormed rebuilt && has x rebuilt

prop "link2 rejoins a split without its element" (x : Int) (xs : List Int) =
  let (below, above) = splitAt x (fromList xs)
  let rebuilt = link2 below above
  wellFormed rebuilt && eq (toList rebuilt) (toList (delete x (fromList xs)))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Foldable" false) (mem "Semigroup" false) (mem "Monoid" false) (mem "Option" false) (mem "FromEntries" false))))
(DUse false (UseGroup ("list") ((mem "intersperse" false) (mem "isSortedBy" false) (mem "sort" false) (mem "sortBy" false))))
(DUse false (UseGroup ("seq") ((mem "Seq" false) (mem "unfold" false))))
(DData Abstract "Set" ("a") ((variant "Tip" (ConPos)) (variant "Bin" (ConPos (TyCon "Int") (TyVar "a") (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))) ())
(DTypeSig false "bin" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "bin" ((PVar "x") (PVar "l") (PVar "r")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "r")))
(DTypeSig false "balance" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "balance" ((PVar "x") (PVar "l") (PVar "r")) (EIf (EBinOp "<=" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "bin") (EVar "x")) (EVar "l")) (EVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "r")) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "size") (EVar "l")))) (EApp (EApp (EApp (EVar "rotateL") (EVar "x")) (EVar "l")) (EVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "size") (EVar "r")))) (EApp (EApp (EApp (EVar "rotateR") (EVar "x")) (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bin") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "balanceL" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "balanceL" ((PVar "x") (PCon "Tip") (PVar "r")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EApp (EVar "size") (EVar "r")) (ELit (LInt 1)))) (EVar "x")) (EVar "Tip")) (EVar "r")))
(DFunDef false "balanceL" ((PVar "x") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild)) (PCon "Tip")) (EIf (EBinOp "<=" (EVar "sl") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EVar "sl") (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "Tip")) (EApp (EApp (EApp (EVar "rotateR") (EVar "x")) (EVar "l")) (EVar "Tip"))))
(DFunDef false "balanceL" ((PVar "x") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild)) (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "sl") (EBinOp "*" (ELit (LInt 3)) (EVar "sr"))) (EBinOp ">" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "rotateR") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "r"))))
(DTypeSig false "balanceR" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "balanceR" ((PVar "x") (PVar "l") (PCon "Tip")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EApp (EVar "size") (EVar "l")) (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "Tip")))
(DFunDef false "balanceR" ((PVar "x") (PCon "Tip") (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild))) (EIf (EBinOp "<=" (EVar "sr") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EVar "sr") (ELit (LInt 1)))) (EVar "x")) (EVar "Tip")) (EVar "r")) (EApp (EApp (EApp (EVar "rotateL") (EVar "x")) (EVar "Tip")) (EVar "r"))))
(DFunDef false "balanceR" ((PVar "x") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild)) (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "sr") (EBinOp "*" (ELit (LInt 3)) (EVar "sl"))) (EBinOp ">" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "rotateL") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "r"))))
(DTypeSig false "rotateL" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "rotateL" ((PVar "x") (PVar "l") (PAs "r" (PCon "Bin" PWild PWild (PVar "rl") (PVar "rr")))) (EIf (EBinOp "<" (EApp (EVar "size") (EVar "rl")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "size") (EVar "rr")))) (EApp (EApp (EApp (EVar "singleL") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EVar "doubleL") (EVar "x")) (EVar "l")) (EVar "r"))))
(DFunDef false "rotateL" ((PVar "_x") (PVar "_l") (PCon "Tip")) (EApp (EVar "panic") (ELit (LString "Set.rotateL: empty right subtree"))))
(DTypeSig false "rotateR" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "rotateR" ((PVar "x") (PAs "l" (PCon "Bin" PWild PWild (PVar "ll") (PVar "lr"))) (PVar "r")) (EIf (EBinOp "<" (EApp (EVar "size") (EVar "lr")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "size") (EVar "ll")))) (EApp (EApp (EApp (EVar "singleR") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EVar "doubleR") (EVar "x")) (EVar "l")) (EVar "r"))))
(DFunDef false "rotateR" ((PVar "_x") (PCon "Tip") (PVar "_r")) (EApp (EVar "panic") (ELit (LString "Set.rotateR: empty left subtree"))))
(DTypeSig false "singleL" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "singleL" ((PVar "x1") (PVar "t1") (PCon "Bin" PWild (PVar "x2") (PVar "t2") (PVar "t3"))) (EApp (EApp (EApp (EVar "bin") (EVar "x2")) (EApp (EApp (EApp (EVar "bin") (EVar "x1")) (EVar "t1")) (EVar "t2"))) (EVar "t3")))
(DFunDef false "singleL" ((PVar "_x1") (PVar "_t1") (PCon "Tip")) (EApp (EVar "panic") (ELit (LString "Set.singleL: empty right subtree"))))
(DTypeSig false "singleR" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "singleR" ((PVar "x1") (PCon "Bin" PWild (PVar "x2") (PVar "t1") (PVar "t2")) (PVar "t3")) (EApp (EApp (EApp (EVar "bin") (EVar "x2")) (EVar "t1")) (EApp (EApp (EApp (EVar "bin") (EVar "x1")) (EVar "t2")) (EVar "t3"))))
(DFunDef false "singleR" ((PVar "_x1") (PCon "Tip") (PVar "_t3")) (EApp (EVar "panic") (ELit (LString "Set.singleR: empty left subtree"))))
(DTypeSig false "doubleL" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "doubleL" ((PVar "x1") (PVar "t1") (PCon "Bin" PWild (PVar "x2") (PCon "Bin" PWild (PVar "x3") (PVar "t2") (PVar "t3")) (PVar "t4"))) (EApp (EApp (EApp (EVar "bin") (EVar "x3")) (EApp (EApp (EApp (EVar "bin") (EVar "x1")) (EVar "t1")) (EVar "t2"))) (EApp (EApp (EApp (EVar "bin") (EVar "x2")) (EVar "t3")) (EVar "t4"))))
(DFunDef false "doubleL" ((PVar "_x1") (PVar "_t1") PWild) (EApp (EVar "panic") (ELit (LString "Set.doubleL: malformed right subtree"))))
(DTypeSig false "doubleR" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "doubleR" ((PVar "x1") (PCon "Bin" PWild (PVar "x2") (PVar "t1") (PCon "Bin" PWild (PVar "x3") (PVar "t2") (PVar "t3"))) (PVar "t4")) (EApp (EApp (EApp (EVar "bin") (EVar "x3")) (EApp (EApp (EApp (EVar "bin") (EVar "x2")) (EVar "t1")) (EVar "t2"))) (EApp (EApp (EApp (EVar "bin") (EVar "x1")) (EVar "t3")) (EVar "t4"))))
(DFunDef false "doubleR" ((PVar "_x1") PWild (PVar "_t4")) (EApp (EVar "panic") (ELit (LString "Set.doubleR: malformed left subtree"))))
(DTypeSig true "empty" (TyApp (TyCon "Set") (TyVar "a")))
(DFunDef false "empty" () (EVar "Tip"))
(DTypeSig true "singleton" (TyFun (TyVar "a") (TyApp (TyCon "Set") (TyVar "a"))))
(DFunDef false "singleton" ((PVar "x")) (EApp (EApp (EApp (EApp (EVar "Bin") (ELit (LInt 1))) (EVar "x")) (EVar "Tip")) (EVar "Tip")))
(DTypeSig true "fromList" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "ascendingRunLength") (EVar "xs"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (EApp (EVar "length") (EVar "xs"))) (EApp (EVar "fst") (EApp (EApp (EVar "buildAscending") (EVar "n")) (EVar "xs"))) (EApp (EVar "fromUnsorted") (EVar "xs"))))))
(DTypeSig false "ascendingRunLength" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "ascendingRunLength" ((PList)) (ELit (LInt 0)))
(DFunDef false "ascendingRunLength" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EVar "ascendingRunFrom") (EVar "x")) (ELit (LInt 1))) (EVar "rest")))
(DTypeSig false "ascendingRunFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))))
(DFunDef false "ascendingRunFrom" (PWild (PVar "n") (PList)) (EVar "n"))
(DFunDef false "ascendingRunFrom" ((PVar "prev") (PVar "n") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EApp (EVar "lt") (EVar "prev")) (EVar "x")) (EApp (EApp (EApp (EVar "ascendingRunFrom") (EVar "x")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EVar "n")))
(DTypeSig false "buildAscending" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "buildAscending" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ETuple (EVar "Tip") (EVar "xs")) (EIf (EVar "otherwise") (EApp (EApp (EVar "buildNode") (EVar "n")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildNode" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "buildNode" ((PVar "n") (PVar "xs")) (EBlock (DoLet false false (PVar "nl") (EBinOp "/" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (ELit (LInt 2)))) (DoLet false false (PVar "nr") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "nl"))) (DoLet false false (PTuple (PVar "l") (PVar "rest")) (EApp (EApp (EVar "buildAscending") (EVar "nl")) (EVar "xs"))) (DoExpr (EMatch (EVar "rest") (arm (PCons (PVar "x") (PVar "rest2")) () (EBlock (DoLet false false (PTuple (PVar "r") (PVar "rest3")) (EApp (EApp (EVar "buildAscending") (EVar "nr")) (EVar "rest2"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "n")) (EVar "x")) (EVar "l")) (EVar "r")) (EVar "rest3"))))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "Set.buildNode: fewer elements than the run length"))))))))
(DTypeSig false "fromUnsorted" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "fromUnsorted" ((PVar "xs")) (EBlock (DoLet false false (PVar "ys") (EApp (EVar "dedupeLast") (EApp (EApp (EVar "sortBy") (EVar "compare")) (EVar "xs")))) (DoExpr (EApp (EVar "fst") (EApp (EApp (EVar "buildAscending") (EApp (EVar "length") (EVar "ys"))) (EVar "ys"))))))
(DTypeSig false "dedupeLast" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "dedupeLast" ((PList)) (EListLit))
(DFunDef false "dedupeLast" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "dedupeLast" ((PCons (PVar "x") (PAs "rest" (PCons (PVar "y") PWild)))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Eq") () (EApp (EVar "dedupeLast") (EVar "rest"))) (arm PWild () (EBinOp "::" (EVar "x") (EApp (EVar "dedupeLast") (EVar "rest"))))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Tip")) (ELit (LInt 0)))
(DFunDef false "size" ((PCon "Bin" (PVar "s") PWild PWild PWild)) (EVar "s"))
(DTypeSig true "has" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "_x") (PCon "Tip")) (EVar "False"))
(DFunDef false "has" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EVar "has") (EVar "x")) (EVar "l"))) (arm (PCon "Gt") () (EApp (EApp (EVar "has") (EVar "x")) (EVar "r"))) (arm (PCon "Eq") () (EVar "True"))))
(DTypeSig true "insert" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "insert" ((PVar "x") (PCon "Tip")) (EApp (EVar "singleton") (EVar "x")))
(DFunDef false "insert" ((PVar "x") (PCon "Bin" (PVar "s") (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EApp (EVar "balanceL") (EVar "y")) (EApp (EApp (EVar "insert") (EVar "x")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EVar "balanceR") (EVar "y")) (EVar "l")) (EApp (EApp (EVar "insert") (EVar "x")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "x")) (EVar "l")) (EVar "r")))))
(DTypeSig true "delete" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "delete" ((PVar "_x") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "delete" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EApp (EVar "balanceR") (EVar "y")) (EApp (EApp (EVar "delete") (EVar "x")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EVar "balanceL") (EVar "y")) (EVar "l")) (EApp (EApp (EVar "delete") (EVar "x")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")))))
(DTypeSig false "glue" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "glue" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "glue" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "glue" ((PVar "l") (PVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (EApp (EApp (EVar "glueMax") (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "glueMin") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "glueMax" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "glueMax" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "maxView") (EVar "l")) (arm (PCon "None") () (EVar "r")) (arm (PCon "Some" (PTuple (PVar "x") (PVar "l'"))) () (EApp (EApp (EApp (EVar "balanceR") (EVar "x")) (EVar "l'")) (EVar "r")))))
(DTypeSig false "glueMin" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "glueMin" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "minView") (EVar "r")) (arm (PCon "None") () (EVar "l")) (arm (PCon "Some" (PTuple (PVar "x") (PVar "r'"))) () (EApp (EApp (EApp (EVar "balanceL") (EVar "x")) (EVar "l")) (EVar "r'")))))
(DTypeSig true "minView" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "minView" ((PCon "Tip")) (EVar "None"))
(DFunDef false "minView" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EMatch (EApp (EVar "minView") (EVar "l")) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "x") (EVar "r")))) (arm (PCon "Some" (PTuple (PVar "xm") (PVar "l'"))) () (EApp (EVar "Some") (ETuple (EVar "xm") (EApp (EApp (EApp (EVar "balanceR") (EVar "x")) (EVar "l'")) (EVar "r")))))))
(DTypeSig true "maxView" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "maxView" ((PCon "Tip")) (EVar "None"))
(DFunDef false "maxView" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EMatch (EApp (EVar "maxView") (EVar "r")) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "x") (EVar "l")))) (arm (PCon "Some" (PTuple (PVar "xm") (PVar "r'"))) () (EApp (EVar "Some") (ETuple (EVar "xm") (EApp (EApp (EApp (EVar "balanceL") (EVar "x")) (EVar "l")) (EVar "r'")))))))
(DTypeSig true "getMin" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "getMin" ((PCon "Tip")) (EVar "None"))
(DFunDef false "getMin" ((PCon "Bin" PWild (PVar "x") (PCon "Tip") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "getMin" ((PCon "Bin" PWild PWild (PVar "l") PWild)) (EApp (EVar "getMin") (EVar "l")))
(DTypeSig true "getMax" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "getMax" ((PCon "Tip")) (EVar "None"))
(DFunDef false "getMax" ((PCon "Bin" PWild (PVar "x") PWild (PCon "Tip"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "getMax" ((PCon "Bin" PWild PWild PWild (PVar "r"))) (EApp (EVar "getMax") (EVar "r")))
(DTypeSig true "deleteMin" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))
(DFunDef false "deleteMin" ((PVar "s")) (EMatch (EApp (EVar "minView") (EVar "s")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PTuple PWild (PVar "s'"))) () (EVar "s'"))))
(DTypeSig true "deleteMax" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))
(DFunDef false "deleteMax" ((PVar "s")) (EMatch (EApp (EVar "maxView") (EVar "s")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PTuple PWild (PVar "s'"))) () (EVar "s'"))))
(DTypeSig false "elementsOnto" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "elementsOnto" ((PCon "Tip") (PVar "acc")) (EVar "acc"))
(DFunDef false "elementsOnto" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EVar "elementsOnto") (EVar "l")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "elementsOnto") (EVar "r")) (EVar "acc")))))
(DTypeSig false "foldrSet" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldrSet" ((PVar "_f") (PVar "z") (PCon "Tip")) (EVar "z"))
(DFunDef false "foldrSet" ((PVar "f") (PVar "z") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "foldrSet") (EVar "f")) (EApp (EApp (EVar "f") (EVar "x")) (EApp (EApp (EApp (EVar "foldrSet") (EVar "f")) (EVar "z")) (EVar "r")))) (EVar "l")))
(DTypeSig false "foldlSet" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldlSet" ((PVar "_f") (PVar "z") (PCon "Tip")) (EVar "z"))
(DFunDef false "foldlSet" ((PVar "f") (PVar "z") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "foldlSet") (EVar "f")) (EApp (EApp (EVar "f") (EApp (EApp (EApp (EVar "foldlSet") (EVar "f")) (EVar "z")) (EVar "l"))) (EVar "x"))) (EVar "r")))
(DData Private "Enum" ("a") ((variant "End" (ConPos)) (variant "More" (ConPos (TyVar "a") (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a"))))) ())
(DTypeSig false "consEnum" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a")))))
(DFunDef false "consEnum" ((PCon "Tip") (PVar "e")) (EVar "e"))
(DFunDef false "consEnum" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "e")) (EApp (EApp (EVar "consEnum") (EVar "l")) (EApp (EApp (EApp (EVar "More") (EVar "x")) (EVar "r")) (EVar "e"))))
(DTypeSig false "consEnumFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a")))))))
(DFunDef false "consEnumFrom" (PWild (PCon "Tip") (PVar "e")) (EVar "e"))
(DFunDef false "consEnumFrom" ((PVar "from") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "e")) (EIf (EBinOp "<" (EVar "x") (EVar "from")) (EApp (EApp (EApp (EVar "consEnumFrom") (EVar "from")) (EVar "r")) (EVar "e")) (EApp (EApp (EApp (EVar "consEnumFrom") (EVar "from")) (EVar "l")) (EApp (EApp (EApp (EVar "More") (EVar "x")) (EVar "r")) (EVar "e")))))
(DTypeSig false "stepEnum" (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Enum") (TyVar "a"))) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyFun (TyCon "Unit") (TyApp (TyCon "Enum") (TyVar "a")))))))
(DFunDef false "stepEnum" ((PVar "pending")) (EMatch (EApp (EVar "pending") (ELit LUnit)) (arm (PCon "End") () (EVar "None")) (arm (PCon "More" (PVar "x") (PVar "r") (PVar "e")) () (EApp (EVar "Some") (ETuple (EVar "x") (ELam (PWild) (EApp (EApp (EVar "consEnum") (EVar "r")) (EVar "e"))))))))
(DTypeSig true "toSeq" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))
(DFunDef false "toSeq" ((PVar "s")) (EApp (EApp (EVar "unfold") (EVar "stepEnum")) (ELam (PWild) (EApp (EApp (EVar "consEnum") (EVar "s")) (EVar "End")))))
(DTypeSig true "toSeqFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))))
(DFunDef false "toSeqFrom" ((PVar "from") (PVar "s")) (EApp (EApp (EVar "unfold") (EVar "stepEnum")) (ELam (PWild) (EApp (EApp (EApp (EVar "consEnumFrom") (EVar "from")) (EVar "s")) (EVar "End")))))
(DTypeSig false "insertMin" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "insertMin" ((PVar "x") (PCon "Tip")) (EApp (EVar "singleton") (EVar "x")))
(DFunDef false "insertMin" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "balanceL") (EVar "y")) (EApp (EApp (EVar "insertMin") (EVar "x")) (EVar "l"))) (EVar "r")))
(DTypeSig false "insertMax" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "insertMax" ((PVar "x") (PCon "Tip")) (EApp (EVar "singleton") (EVar "x")))
(DFunDef false "insertMax" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "balanceR") (EVar "y")) (EVar "l")) (EApp (EApp (EVar "insertMax") (EVar "x")) (EVar "r"))))
(DTypeSig false "link" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "link" ((PVar "x") (PCon "Tip") (PVar "r")) (EApp (EApp (EVar "insertMin") (EVar "x")) (EVar "r")))
(DFunDef false "link" ((PVar "x") (PVar "l") (PCon "Tip")) (EApp (EApp (EVar "insertMax") (EVar "x")) (EVar "l")))
(DFunDef false "link" ((PVar "x") (PAs "l" (PCon "Bin" (PVar "sl") (PVar "xl") (PVar "ll") (PVar "rl"))) (PAs "r" (PCon "Bin" (PVar "sr") (PVar "xr") (PVar "lr") (PVar "rr")))) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sl")) (EVar "sr")) (EApp (EApp (EApp (EVar "balance") (EVar "xr")) (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "l")) (EVar "lr"))) (EVar "rr")) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sr")) (EVar "sl")) (EApp (EApp (EApp (EVar "balance") (EVar "xl")) (EVar "ll")) (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "rl")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bin") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "link2" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "link2" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "link2" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "link2" ((PAs "l" (PCon "Bin" (PVar "sl") (PVar "xl") (PVar "ll") (PVar "rl"))) (PAs "r" (PCon "Bin" (PVar "sr") (PVar "xr") (PVar "lr") (PVar "rr")))) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sl")) (EVar "sr")) (EApp (EApp (EApp (EVar "balance") (EVar "xr")) (EApp (EApp (EVar "link2") (EVar "l")) (EVar "lr"))) (EVar "rr")) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sr")) (EVar "sl")) (EApp (EApp (EApp (EVar "balance") (EVar "xl")) (EVar "ll")) (EApp (EApp (EVar "link2") (EVar "rl")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "splitAt" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))))
(DFunDef false "splitAt" ((PVar "_x") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "Tip")))
(DFunDef false "splitAt" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "x")) (EVar "l"))) (DoExpr (ETuple (EVar "below") (EApp (EApp (EApp (EVar "link") (EVar "y")) (EVar "above")) (EVar "r")))))) (arm (PCon "Gt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "x")) (EVar "r"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "link") (EVar "y")) (EVar "l")) (EVar "below")) (EVar "above"))))) (arm (PCon "Eq") () (ETuple (EVar "l") (EVar "r")))))
(DTypeSig true "split" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool") (TyApp (TyCon "Set") (TyVar "a")))))))
(DFunDef false "split" ((PVar "_x") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "False") (EVar "Tip")))
(DFunDef false "split" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "split") (EVar "x")) (EVar "l"))) (DoExpr (ETuple (EVar "below") (EVar "found") (EApp (EApp (EApp (EVar "link") (EVar "y")) (EVar "above")) (EVar "r")))))) (arm (PCon "Gt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EVar "split") (EVar "x")) (EVar "r"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "link") (EVar "y")) (EVar "l")) (EVar "below")) (EVar "found") (EVar "above"))))) (arm (PCon "Eq") () (ETuple (EVar "l") (EVar "True") (EVar "r")))))
(DTypeSig true "getBelow" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "getBelow" ((PVar "x") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "y"))) (EVar "r"))) (arm PWild () (EApp (EApp (EVar "go") (EVar "best")) (EVar "l"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "s"))))
(DTypeSig true "getAtMost" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "getAtMost" ((PVar "x") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EVar "best")) (EVar "l"))) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "y"))) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "y"))) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "s"))))
(DTypeSig true "getAtLeast" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "getAtLeast" ((PVar "x") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "y"))) (EVar "l"))) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "y"))) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EVar "best")) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "s"))))
(DTypeSig true "getAbove" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "getAbove" ((PVar "x") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EVar "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "y"))) (EVar "l"))) (arm PWild () (EApp (EApp (EVar "go") (EVar "best")) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "s"))))
(DTypeSig true "filter" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "filter" ((PVar "_p") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "filter" ((PVar "p") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "filter") (EVar "p")) (EVar "l"))) (DoLet false false (PVar "keep") (EApp (EVar "p") (EVar "x"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "filter") (EVar "p")) (EVar "r"))) (DoExpr (EIf (EVar "keep") (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "l2")) (EVar "r2")) (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2"))))))
(DTypeSig true "map" (TyConstrained ((cstr "Ord" (TyVar "b"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Set") (TyVar "b")))))))
(DFunDef false "map" ((PVar "f") (PVar "s")) (EApp (EApp (EApp (EVar "foldlSet") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EVar "insert") (EApp (EVar "f") (EVar "x"))) (EVar "acc")))) (EVar "Tip")) (EVar "s")))
(DTypeSig true "partition" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))))
(DFunDef false "partition" ((PVar "_p") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "Tip")))
(DFunDef false "partition" ((PVar "p") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "lyes") (PVar "lno")) (EApp (EApp (EVar "partition") (EVar "p")) (EVar "l"))) (DoLet false false (PVar "keep") (EApp (EVar "p") (EVar "x"))) (DoLet false false (PTuple (PVar "ryes") (PVar "rno")) (EApp (EApp (EVar "partition") (EVar "p")) (EVar "r"))) (DoExpr (EIf (EVar "keep") (ETuple (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "lyes")) (EVar "ryes")) (EApp (EApp (EVar "link2") (EVar "lno")) (EVar "rno"))) (ETuple (EApp (EApp (EVar "link2") (EVar "lyes")) (EVar "ryes")) (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "lno")) (EVar "rno")))))))
(DTypeSig true "union" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "union" ((PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "union" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "union" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "br")) (EApp (EApp (EVar "splitAt") (EVar "x")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "link") (EVar "x")) (EApp (EApp (EVar "union") (EVar "l")) (EVar "bl"))) (EApp (EApp (EVar "union") (EVar "r")) (EVar "br"))))))
(DTypeSig true "intersection" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "intersection" ((PCon "Tip") (PVar "_b")) (EVar "Tip"))
(DFunDef false "intersection" ((PVar "_a") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "intersection" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EVar "split") (EVar "x")) (EVar "b"))) (DoLet false false (PVar "l2") (EApp (EApp (EVar "intersection") (EVar "l")) (EVar "bl"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "intersection") (EVar "r")) (EVar "br"))) (DoExpr (EIf (EVar "found") (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "l2")) (EVar "r2")) (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2"))))))
(DTypeSig true "unions" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Set") (TyVar "a"))) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "unions" ((PVar "ss")) (EApp (EApp (EVar "unionsFrom") (EVar "Tip")) (EVar "ss")))
(DTypeSig false "unionsFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Set") (TyVar "a"))) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "unionsFrom" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "unionsFrom" ((PVar "acc") (PVar "ss")) (EMatch (EApp (EApp (EApp (EVar "unionsChunk") (ELit (LInt 1024))) (EVar "acc")) (EVar "ss")) (arm (PTuple (PVar "acc2") (PVar "rest")) () (EApp (EApp (EVar "unionsFrom") (EVar "acc2")) (EVar "rest")))))
(DTypeSig false "unionsChunk" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Set") (TyVar "a"))) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Set") (TyVar "a")))))))))
(DFunDef false "unionsChunk" (PWild (PVar "acc") (PList)) (ETuple (EVar "acc") (EListLit)))
(DFunDef false "unionsChunk" ((PLit (LInt 0)) (PVar "acc") (PVar "ss")) (ETuple (EVar "acc") (EVar "ss")))
(DFunDef false "unionsChunk" ((PVar "k") (PVar "acc") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EVar "unionsChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "union") (EVar "acc")) (EVar "s"))) (EVar "rest")))
(DTypeSig true "difference" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "difference" ((PCon "Tip") (PVar "_b")) (EVar "Tip"))
(DFunDef false "difference" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "difference" ((PVar "a") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "al") (PVar "ar")) (EApp (EApp (EVar "splitAt") (EVar "x")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "link2") (EApp (EApp (EVar "difference") (EVar "al")) (EVar "l"))) (EApp (EApp (EVar "difference") (EVar "ar")) (EVar "r"))))))
(DTypeSig true "symmetricDifference" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "symmetricDifference" ((PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "symmetricDifference" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "symmetricDifference" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EVar "split") (EVar "x")) (EVar "b"))) (DoLet false false (PVar "l2") (EApp (EApp (EVar "symmetricDifference") (EVar "l")) (EVar "bl"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "symmetricDifference") (EVar "r")) (EVar "br"))) (DoExpr (EIf (EVar "found") (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2")) (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "l2")) (EVar "r2"))))))
(DTypeSig true "isDisjoint" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "isDisjoint" ((PCon "Tip") (PVar "_b")) (EVar "True"))
(DFunDef false "isDisjoint" ((PVar "_a") (PCon "Tip")) (EVar "True"))
(DFunDef false "isDisjoint" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EVar "split") (EVar "x")) (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "found")) (EApp (EApp (EVar "isDisjoint") (EVar "l")) (EVar "bl"))) (EApp (EApp (EVar "isDisjoint") (EVar "r")) (EVar "br"))))))
(DTypeSig true "isSubsetOf" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "isSubsetOf" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "<=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EVar "subsetGo") (EVar "a")) (EVar "b"))))
(DTypeSig false "subsetGo" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "subsetGo" ((PCon "Tip") (PVar "_b")) (EVar "True"))
(DFunDef false "subsetGo" ((PVar "_a") (PCon "Tip")) (EVar "False"))
(DFunDef false "subsetGo" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EVar "split") (EVar "x")) (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EVar "found") (EApp (EApp (EVar "subsetGo") (EVar "l")) (EVar "bl"))) (EApp (EApp (EVar "subsetGo") (EVar "r")) (EVar "br"))))))
(DTypeSig false "foldUntilTree" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b")))))))
(DFunDef false "foldUntilTree" ((PVar "f") (PVar "z0") (PVar "t0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PCon "Tip")) (EApp (EVar "Continue") (EVar "z"))) (clause ((PVar "z") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EMatch (EVar "l") (arm (PCon "Tip") () (EApp (EApp (EApp (EVar "visit") (EVar "z")) (EVar "x")) (EVar "r"))) (arm PWild () (EBlock (DoLet false false (PVar "left") (EApp (EApp (EVar "go") (EVar "z")) (EVar "l"))) (DoExpr (EMatch (EVar "left") (arm (PCon "Break" PWild) () (EVar "left")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EApp (EVar "visit") (EVar "z'")) (EVar "x")) (EVar "r")))))))))) (lgb "visit" (clause ((PVar "z") (PVar "x") (PVar "r")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EVar "f") (EVar "z")) (EVar "x"))) (DoExpr (EMatch (EVar "step") (arm (PCon "Break" PWild) () (EVar "step")) (arm (PCon "Continue" (PVar "z'")) () (EMatch (EVar "r") (arm (PCon "Tip") () (EVar "step")) (arm PWild () (EApp (EApp (EVar "go") (EVar "z'")) (EVar "r"))))))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EVar "t0"))))
(DImpl true "Foldable" ((TyCon "Set")) () ((im "fold" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldlSet") (EVar "f")) (EVar "z")) (EVar "s"))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldrSet") (EVar "f")) (EVar "z")) (EVar "s"))) (im "foldUntil" ((PVar "f") (PVar "z") (PVar "s")) (EMatch (EApp (EApp (EApp (EVar "foldUntilTree") (EVar "f")) (EVar "z")) (EVar "s")) (arm (PCon "Continue" (PVar "r")) () (EVar "r")) (arm (PCon "Break" (PVar "r")) () (EVar "r")))) (im "toList" ((PVar "s")) (EApp (EApp (EVar "elementsOnto") (EVar "s")) (EListLit))) (im "isEmpty" ((PCon "Tip")) (EVar "True")) (im "isEmpty" (PWild) (EVar "False")) (im "length" ((PVar "s")) (EApp (EVar "size") (EVar "s")))))
(DImpl true "Eq" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "walkEnums") (EVar "eqLeaf")) (EApp (EVar "enumAll") (EVar "a"))) (EApp (EVar "enumAll") (EVar "b")))))))
(DImpl true "Ord" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "compare" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "walkEnums") (EVar "compareLeaf")) (EApp (EVar "enumAll") (EVar "a"))) (EApp (EVar "enumAll") (EVar "b"))))))
(DImpl true "Hashable" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Hashable" ((TyVar "a")))) ((im "hash" ((PVar "s")) (EApp (EVar "hash") (EApp (EVar "toList") (EVar "s"))))))
(DImpl true "Debug" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "toList") (EVar "s"))))) (ELit (LString ""))))))
(DTypeSig false "displaySetItems" (TyConstrained ((cstr "Display" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "String"))))
(DFunDef false "displaySetItems" ((PVar "xs")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "intersperse") (ELit (LString ", "))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "::" (EApp (EVar "display") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "xs")))))
(DImpl true "Display" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "s")) (EMatch (EApp (EVar "toList") (EVar "s")) (arm (PList) () (ELit (LString "Set {}"))) (arm (PVar "xs") () (EBinOp "++" (EBinOp "++" (ELit (LString "Set { ")) (EApp (EVar "$core.display") (EApp (EVar "displaySetItems") (EVar "xs")))) (ELit (LString " }"))))))))
(DImpl true "Semigroup" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "union") (EVar "a")) (EVar "b")))))
(DImpl true "FromEntries" ((TyApp (TyCon "Set") (TyVar "a")) (TyVar "a")) ((req "Ord" ((TyVar "a")))) ((im "fromEntries" ((PVar "es")) (EApp (EVar "fromList") (EVar "es")))))
(DImpl true "Monoid" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "empty" () (EVar "Tip"))))
(DTypeSig true "wellFormed" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "wellFormed" ((PCon "Tip")) (EVar "True"))
(DFunDef false "wellFormed" ((PCon "Bin" (PVar "s") (PVar "x") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "sizeOk") (EBinOp "==" (EBinOp "+" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1))) (EVar "s"))) (DoLet false false (PVar "orderOk") (EBinOp "&&" (EApp (EApp (EVar "allElems") (ELam ((PVar "e")) (EApp (EApp (EVar "lt") (EVar "e")) (EVar "x")))) (EVar "l")) (EApp (EApp (EVar "allElems") (ELam ((PVar "e")) (EApp (EApp (EVar "gt") (EVar "e")) (EVar "x")))) (EVar "r")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "sizeOk") (EApp (EApp (EVar "balancedAt") (EVar "l")) (EVar "r"))) (EVar "orderOk")) (EApp (EVar "wellFormed") (EVar "l"))) (EApp (EVar "wellFormed") (EVar "r"))))))
(DTypeSig false "allElems" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "allElems" ((PVar "_p") (PCon "Tip")) (EVar "True"))
(DFunDef false "allElems" ((PVar "p") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "allElems") (EVar "p")) (EVar "l"))) (EApp (EApp (EVar "allElems") (EVar "p")) (EVar "r"))))
(DTypeSig false "balancedAt" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "balancedAt" ((PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "sl") (EApp (EVar "size") (EVar "l"))) (DoLet false false (PVar "sr") (EApp (EVar "size") (EVar "r"))) (DoExpr (EIf (EBinOp "<=" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1))) (EVar "True") (EBinOp "&&" (EBinOp "<=" (EVar "sl") (EBinOp "*" (ELit (LInt 3)) (EVar "sr"))) (EBinOp "<=" (EVar "sr") (EBinOp "*" (ELit (LInt 3)) (EVar "sl"))))))))
(DTypeSig false "enumAll" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a"))))
(DFunDef false "enumAll" ((PVar "s")) (EApp (EApp (EVar "consEnum") (EVar "s")) (EVar "End")))
(DData Private "Walk" ("a" "r") ((variant "Decided" (ConPos (TyVar "r"))) (variant "Resume" (ConPos (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a"))))) ())
(DTypeSig false "walkEnums" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyVar "r"))))) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyVar "r")))))
(DFunDef false "walkEnums" ((PVar "leaf") (PVar "x0") (PVar "y0")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "x") (PVar "y")) (EMatch (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EVar "size")) (EVar "x")) (EVar "y")) (arm (PCon "Decided" (PVar "result")) () (EVar "result")) (arm (PCon "Resume" (PVar "x1") (PVar "y1")) () (EApp (EApp (EApp (EVar "more") (EApp (EVar "walkNextSize") (EVar "size"))) (EVar "x1")) (EVar "y1"))))))) (EApp (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "x0")) (EVar "y0"))))
(DTypeSig false "walkNextSize" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "walkNextSize" ((PVar "size")) (EIf (EBinOp "<" (EVar "size") (ELit (LInt 1073741824))) (EBinOp "*" (EVar "size") (ELit (LInt 2))) (EVar "size")))
(DTypeSig false "walkChunk" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyVar "r"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyVar "r")))))))
(DFunDef false "walkChunk" ((PVar "leaf") (PVar "size") (PVar "x") (PVar "y")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "leaf") (EVar "size")) (EVar "x")) (EVar "y")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EVar "left")) (EVar "x")) (EVar "y")) (arm (PCon "Resume" (PVar "x1") (PVar "y1")) () (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "x1")) (EVar "y1"))) (arm (PVar "done") () (EVar "done")))))))
(DTypeSig false "eqLeaf" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyCon "Bool")))))))
(DFunDef false "eqLeaf" ((PLit (LInt 0)) (PVar "x") (PVar "y")) (EApp (EApp (EVar "Resume") (EVar "x")) (EVar "y")))
(DFunDef false "eqLeaf" (PWild (PCon "End") (PCon "End")) (EApp (EVar "Decided") (EVar "True")))
(DFunDef false "eqLeaf" ((PVar "count") (PCon "More" (PVar "a1") (PVar "r1") (PVar "e1")) (PCon "More" (PVar "a2") (PVar "r2") (PVar "e2"))) (EIf (EBinOp "==" (EVar "a1") (EVar "a2")) (EApp (EApp (EApp (EVar "eqLeaf") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EApp (EApp (EVar "consEnum") (EVar "r1")) (EVar "e1"))) (EApp (EApp (EVar "consEnum") (EVar "r2")) (EVar "e2"))) (EApp (EVar "Decided") (EVar "False"))))
(DFunDef false "eqLeaf" (PWild PWild PWild) (EApp (EVar "Decided") (EVar "False")))
(DTypeSig false "compareLeaf" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyCon "Ordering")))))))
(DFunDef false "compareLeaf" ((PLit (LInt 0)) (PVar "x") (PVar "y")) (EApp (EApp (EVar "Resume") (EVar "x")) (EVar "y")))
(DFunDef false "compareLeaf" (PWild (PCon "End") (PCon "End")) (EApp (EVar "Decided") (EVar "Eq")))
(DFunDef false "compareLeaf" (PWild (PCon "End") PWild) (EApp (EVar "Decided") (EVar "Lt")))
(DFunDef false "compareLeaf" (PWild PWild (PCon "End")) (EApp (EVar "Decided") (EVar "Gt")))
(DFunDef false "compareLeaf" ((PVar "count") (PCon "More" (PVar "a1") (PVar "r1") (PVar "e1")) (PCon "More" (PVar "a2") (PVar "r2") (PVar "e2"))) (EMatch (EApp (EApp (EVar "compare") (EVar "a1")) (EVar "a2")) (arm (PCon "Eq") () (EApp (EApp (EApp (EVar "compareLeaf") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EApp (EApp (EVar "consEnum") (EVar "r1")) (EVar "e1"))) (EApp (EApp (EVar "consEnum") (EVar "r2")) (EVar "e2")))) (arm (PVar "other") () (EApp (EVar "Decided") (EVar "other")))))
(DProp false "fromList builds a well-formed tree" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "xs"))))
(DProp false "fromList agrees with naive fold-insert" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "naive") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "s") (PVar "x")) (EApp (EApp (EVar "insert") (EVar "x")) (EVar "s")))) (EVar "Tip")) (EVar "xs"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EVar "fromList") (EVar "xs")))) (EApp (EVar "toList") (EVar "naive"))))))
(DProp false "fromList agrees with naive on a sorted prefix then an unsorted tail" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EBinOp "++" (EApp (EVar "sort") (EVar "xs")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EVar "fromList") (EVar "ys")))) (EApp (EVar "toList") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "s") (PVar "x")) (EApp (EApp (EVar "insert") (EVar "x")) (EVar "s")))) (EVar "Tip")) (EVar "ys")))) (EApp (EVar "wellFormed") (EApp (EVar "fromList") (EVar "ys")))))))
(DProp false "minView and maxView keep the set well-formed at every step" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EMatch (ETuple (EApp (EVar "minView") (EVar "s")) (EApp (EVar "maxView") (EVar "s"))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "a"))) (PCon "Some" (PTuple PWild (PVar "b")))) () (EBinOp "&&" (EApp (EVar "wellFormed") (EVar "a")) (EApp (EVar "wellFormed") (EVar "b")))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DProp false "elements come out strictly ascending (sorted, deduped)" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "toList") (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "insert then member" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "has") (EVar "x")) (EApp (EApp (EVar "insert") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "insert preserves well-formedness" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "wellFormed") (EApp (EApp (EVar "insert") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))))
(DProp false "delete removes the element and preserves well-formedness" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EVar "delete") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "x")) (EVar "s"))) (EApp (EVar "wellFormed") (EVar "s"))))))
(DProp false "union preserves well-formedness" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "wellFormed") (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "ys")))))
(DProp false "intersection elements are in both sets" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "e") (PVar "acc")) (EBinOp "&&" (EBinOp "&&" (EVar "acc") (EApp (EApp (EVar "has") (EVar "e")) (EVar "a"))) (EApp (EApp (EVar "has") (EVar "e")) (EVar "b"))))) (EVar "True")) (EApp (EApp (EVar "intersection") (EVar "a")) (EVar "b"))))))
(DProp false "intersection preserves well-formedness" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "wellFormed") (EApp (EApp (EVar "intersection") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "ys")))))
(DProp false "difference elements are in the first but not the second" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "e") (PVar "acc")) (EBinOp "&&" (EBinOp "&&" (EVar "acc") (EApp (EApp (EVar "has") (EVar "e")) (EVar "a"))) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "e")) (EVar "b")))))) (EVar "True")) (EApp (EApp (EVar "difference") (EVar "a")) (EVar "b"))))))
(DProp false "difference preserves well-formedness" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "wellFormed") (EApp (EApp (EVar "difference") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "ys")))))
(DProp false "union is commutative on the sorted element list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EApp (EVar "union") (EVar "a")) (EVar "b")))) (EApp (EVar "toList") (EApp (EApp (EVar "union") (EVar "b")) (EVar "a")))))))
(DProp false "size of a union is at most the sum of sizes" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoExpr (EBinOp "<=" (EApp (EVar "size") (EApp (EApp (EVar "union") (EVar "a")) (EVar "b"))) (EBinOp "+" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b")))))))
(DProp false "difference elements stay in the first set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "e") (PVar "acc")) (EBinOp "&&" (EVar "acc") (EApp (EApp (EVar "has") (EVar "e")) (EVar "a"))))) (EVar "True")) (EApp (EApp (EVar "difference") (EVar "a")) (EVar "b"))))))
(DProp false "deleting a member removes it" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "not") (EApp (EApp (EVar "has") (EVar "x")) (EApp (EApp (EVar "delete") (EVar "x")) (EApp (EApp (EVar "insert") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))))))
(DTypeSig false "naiveUnion" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "naiveUnion" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EVar "insert") (EVar "x")) (EVar "acc")))) (EVar "b")) (EVar "a")))
(DTypeSig false "naiveIntersection" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "naiveIntersection" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldrSet") (EApp (EVar "naiveIntersectStep") (EVar "b"))) (EVar "Tip")) (EVar "a")))
(DTypeSig false "naiveIntersectStep" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))))
(DFunDef false "naiveIntersectStep" ((PVar "b") (PVar "x") (PVar "acc")) (EIf (EApp (EApp (EVar "has") (EVar "x")) (EVar "b")) (EApp (EApp (EVar "insert") (EVar "x")) (EVar "acc")) (EVar "acc")))
(DTypeSig false "naiveDifference" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "naiveDifference" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EVar "delete") (EVar "x")) (EVar "acc")))) (EVar "a")) (EVar "b")))
(DTypeSig false "naiveIsSubsetOf" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "naiveIsSubsetOf" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "x") (PVar "acc")) (EBinOp "&&" (EVar "acc") (EApp (EApp (EVar "has") (EVar "x")) (EVar "b"))))) (EVar "True")) (EVar "a")))
(DProp false "union agrees with naive fold-insert and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "union") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "got"))) (EApp (EVar "toList") (EApp (EApp (EVar "naiveUnion") (EVar "a")) (EVar "b")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "union elements stay strictly ascending" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EVar "toList") (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EVar "xs"))) (EApp (EVar "fromList") (EVar "ys"))))))
(DProp false "intersection agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "intersection") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "got"))) (EApp (EVar "toList") (EApp (EApp (EVar "naiveIntersection") (EVar "a")) (EVar "b")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "difference agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EVar "difference") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "got"))) (EApp (EVar "toList") (EApp (EApp (EVar "naiveDifference") (EVar "a")) (EVar "b")))) (EApp (EVar "wellFormed") (EVar "got"))))))
(DProp false "isSubsetOf agrees with the naive fold" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EVar "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EVar "eq") (EApp (EApp (EVar "isSubsetOf") (EVar "a")) (EVar "b"))) (EApp (EApp (EVar "naiveIsSubsetOf") (EVar "a")) (EVar "b"))))))
(DProp false "a subset of a union is recognized" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EVar "isSubsetOf") (EVar "a")) (EApp (EApp (EVar "union") (EVar "a")) (EApp (EVar "fromList") (EVar "ys")))))))
(DProp false "splitAt partitions around the element and both halves stay well-formed" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EVar "wellFormed") (EVar "below")) (EApp (EVar "wellFormed") (EVar "above"))) (EApp (EApp (EVar "allElems") (ELam ((PVar "b")) (EApp (EApp (EVar "lt") (EVar "b")) (EVar "x")))) (EVar "below"))) (EApp (EApp (EVar "allElems") (ELam ((PVar "a")) (EApp (EApp (EVar "gt") (EVar "a")) (EVar "x")))) (EVar "above"))))))
(DProp false "link rebuilds a well-formed set from a split" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "below")) (EVar "above"))) (DoExpr (EBinOp "&&" (EApp (EVar "wellFormed") (EVar "rebuilt")) (EApp (EApp (EVar "has") (EVar "x")) (EVar "rebuilt"))))))
(DProp false "link2 rejoins a split without its element" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EVar "splitAt") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EVar "link2") (EVar "below")) (EVar "above"))) (DoExpr (EBinOp "&&" (EApp (EVar "wellFormed") (EVar "rebuilt")) (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EVar "rebuilt"))) (EApp (EVar "toList") (EApp (EApp (EVar "delete") (EVar "x")) (EApp (EVar "fromList") (EVar "xs")))))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Foldable" false) (mem "Semigroup" false) (mem "Monoid" false) (mem "Option" false) (mem "FromEntries" false))))
(DUse false (UseGroup ("list") ((mem "intersperse" false) (mem "isSortedBy" false) (mem "sort" false) (mem "sortBy" false))))
(DUse false (UseGroup ("seq") ((mem "Seq" false) (mem "unfold" false))))
(DData Abstract "Set" ("a") ((variant "Tip" (ConPos)) (variant "Bin" (ConPos (TyCon "Int") (TyVar "a") (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))) ())
(DTypeSig false "bin" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "bin" ((PVar "x") (PVar "l") (PVar "r")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "r")))
(DTypeSig false "balance" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "balance" ((PVar "x") (PVar "l") (PVar "r")) (EIf (EBinOp "<=" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1))) (EApp (EApp (EApp (EVar "bin") (EVar "x")) (EVar "l")) (EVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "r")) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "size") (EVar "l")))) (EApp (EApp (EApp (EVar "rotateL") (EVar "x")) (EVar "l")) (EVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EBinOp "*" (ELit (LInt 3)) (EApp (EVar "size") (EVar "r")))) (EApp (EApp (EApp (EVar "rotateR") (EVar "x")) (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bin") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig false "balanceL" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "balanceL" ((PVar "x") (PCon "Tip") (PVar "r")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EApp (EVar "size") (EVar "r")) (ELit (LInt 1)))) (EVar "x")) (EVar "Tip")) (EVar "r")))
(DFunDef false "balanceL" ((PVar "x") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild)) (PCon "Tip")) (EIf (EBinOp "<=" (EVar "sl") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EVar "sl") (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "Tip")) (EApp (EApp (EApp (EVar "rotateR") (EVar "x")) (EVar "l")) (EVar "Tip"))))
(DFunDef false "balanceL" ((PVar "x") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild)) (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "sl") (EBinOp "*" (ELit (LInt 3)) (EVar "sr"))) (EBinOp ">" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "rotateR") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "r"))))
(DTypeSig false "balanceR" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "balanceR" ((PVar "x") (PVar "l") (PCon "Tip")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EApp (EVar "size") (EVar "l")) (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "Tip")))
(DFunDef false "balanceR" ((PVar "x") (PCon "Tip") (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild))) (EIf (EBinOp "<=" (EVar "sr") (ELit (LInt 1))) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EVar "sr") (ELit (LInt 1)))) (EVar "x")) (EVar "Tip")) (EVar "r")) (EApp (EApp (EApp (EVar "rotateL") (EVar "x")) (EVar "Tip")) (EVar "r"))))
(DFunDef false "balanceR" ((PVar "x") (PAs "l" (PCon "Bin" (PVar "sl") PWild PWild PWild)) (PAs "r" (PCon "Bin" (PVar "sr") PWild PWild PWild))) (EIf (EBinOp "&&" (EBinOp ">" (EVar "sr") (EBinOp "*" (ELit (LInt 3)) (EVar "sl"))) (EBinOp ">" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EApp (EApp (EApp (EVar "rotateL") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EApp (EVar "Bin") (EBinOp "+" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1)))) (EVar "x")) (EVar "l")) (EVar "r"))))
(DTypeSig false "rotateL" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "rotateL" ((PVar "x") (PVar "l") (PAs "r" (PCon "Bin" PWild PWild (PVar "rl") (PVar "rr")))) (EIf (EBinOp "<" (EApp (EVar "size") (EVar "rl")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "size") (EVar "rr")))) (EApp (EApp (EApp (EVar "singleL") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EVar "doubleL") (EVar "x")) (EVar "l")) (EVar "r"))))
(DFunDef false "rotateL" ((PVar "_x") (PVar "_l") (PCon "Tip")) (EApp (EVar "panic") (ELit (LString "Set.rotateL: empty right subtree"))))
(DTypeSig false "rotateR" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "rotateR" ((PVar "x") (PAs "l" (PCon "Bin" PWild PWild (PVar "ll") (PVar "lr"))) (PVar "r")) (EIf (EBinOp "<" (EApp (EVar "size") (EVar "lr")) (EBinOp "*" (ELit (LInt 2)) (EApp (EVar "size") (EVar "ll")))) (EApp (EApp (EApp (EVar "singleR") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EApp (EApp (EVar "doubleR") (EVar "x")) (EVar "l")) (EVar "r"))))
(DFunDef false "rotateR" ((PVar "_x") (PCon "Tip") (PVar "_r")) (EApp (EVar "panic") (ELit (LString "Set.rotateR: empty left subtree"))))
(DTypeSig false "singleL" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "singleL" ((PVar "x1") (PVar "t1") (PCon "Bin" PWild (PVar "x2") (PVar "t2") (PVar "t3"))) (EApp (EApp (EApp (EVar "bin") (EVar "x2")) (EApp (EApp (EApp (EVar "bin") (EVar "x1")) (EVar "t1")) (EVar "t2"))) (EVar "t3")))
(DFunDef false "singleL" ((PVar "_x1") (PVar "_t1") (PCon "Tip")) (EApp (EVar "panic") (ELit (LString "Set.singleL: empty right subtree"))))
(DTypeSig false "singleR" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "singleR" ((PVar "x1") (PCon "Bin" PWild (PVar "x2") (PVar "t1") (PVar "t2")) (PVar "t3")) (EApp (EApp (EApp (EVar "bin") (EVar "x2")) (EVar "t1")) (EApp (EApp (EApp (EVar "bin") (EVar "x1")) (EVar "t2")) (EVar "t3"))))
(DFunDef false "singleR" ((PVar "_x1") (PCon "Tip") (PVar "_t3")) (EApp (EVar "panic") (ELit (LString "Set.singleR: empty left subtree"))))
(DTypeSig false "doubleL" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "doubleL" ((PVar "x1") (PVar "t1") (PCon "Bin" PWild (PVar "x2") (PCon "Bin" PWild (PVar "x3") (PVar "t2") (PVar "t3")) (PVar "t4"))) (EApp (EApp (EApp (EVar "bin") (EVar "x3")) (EApp (EApp (EApp (EVar "bin") (EVar "x1")) (EVar "t1")) (EVar "t2"))) (EApp (EApp (EApp (EVar "bin") (EVar "x2")) (EVar "t3")) (EVar "t4"))))
(DFunDef false "doubleL" ((PVar "_x1") (PVar "_t1") PWild) (EApp (EVar "panic") (ELit (LString "Set.doubleL: malformed right subtree"))))
(DTypeSig false "doubleR" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "doubleR" ((PVar "x1") (PCon "Bin" PWild (PVar "x2") (PVar "t1") (PCon "Bin" PWild (PVar "x3") (PVar "t2") (PVar "t3"))) (PVar "t4")) (EApp (EApp (EApp (EVar "bin") (EVar "x3")) (EApp (EApp (EApp (EVar "bin") (EVar "x2")) (EVar "t1")) (EVar "t2"))) (EApp (EApp (EApp (EVar "bin") (EVar "x1")) (EVar "t3")) (EVar "t4"))))
(DFunDef false "doubleR" ((PVar "_x1") PWild (PVar "_t4")) (EApp (EVar "panic") (ELit (LString "Set.doubleR: malformed left subtree"))))
(DTypeSig true "empty#shadow" (TyApp (TyCon "Set") (TyVar "a")))
(DFunDef false "empty#shadow" () (EVar "Tip"))
(DTypeSig true "singleton" (TyFun (TyVar "a") (TyApp (TyCon "Set") (TyVar "a"))))
(DFunDef false "singleton" ((PVar "x")) (EApp (EApp (EApp (EApp (EVar "Bin") (ELit (LInt 1))) (EVar "x")) (EVar "Tip")) (EVar "Tip")))
(DTypeSig true "fromList" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "fromList" ((PVar "xs")) (EBlock (DoLet false false (PVar "n") (EApp (EDictApp "ascendingRunLength") (EVar "xs"))) (DoExpr (EIf (EBinOp "==" (EVar "n") (EApp (EMethodRef "length") (EVar "xs"))) (EApp (EVar "fst") (EApp (EApp (EVar "buildAscending") (EVar "n")) (EVar "xs"))) (EApp (EDictApp "fromUnsorted") (EVar "xs"))))))
(DTypeSig false "ascendingRunLength" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))
(DFunDef false "ascendingRunLength" ((PList)) (ELit (LInt 0)))
(DFunDef false "ascendingRunLength" ((PCons (PVar "x") (PVar "rest"))) (EApp (EApp (EApp (EDictApp "ascendingRunFrom") (EVar "x")) (ELit (LInt 1))) (EVar "rest")))
(DTypeSig false "ascendingRunFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Int"))))))
(DFunDef false "ascendingRunFrom" (PWild (PVar "n") (PList)) (EVar "n"))
(DFunDef false "ascendingRunFrom" ((PVar "prev") (PVar "n") (PCons (PVar "x") (PVar "rest"))) (EIf (EApp (EApp (EMethodRef "lt") (EVar "prev")) (EVar "x")) (EApp (EApp (EApp (EDictApp "ascendingRunFrom") (EVar "x")) (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (EVar "rest")) (EVar "n")))
(DTypeSig false "buildAscending" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "buildAscending" ((PVar "n") (PVar "xs")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ETuple (EVar "Tip") (EVar "xs")) (EIf (EVar "otherwise") (EApp (EApp (EVar "buildNode") (EVar "n")) (EVar "xs")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "buildNode" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "buildNode" ((PVar "n") (PVar "xs")) (EBlock (DoLet false false (PVar "nl") (EBinOp "/" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (ELit (LInt 2)))) (DoLet false false (PVar "nr") (EBinOp "-" (EBinOp "-" (EVar "n") (ELit (LInt 1))) (EVar "nl"))) (DoLet false false (PTuple (PVar "l") (PVar "rest")) (EApp (EApp (EVar "buildAscending") (EVar "nl")) (EVar "xs"))) (DoExpr (EMatch (EVar "rest") (arm (PCons (PVar "x") (PVar "rest2")) () (EBlock (DoLet false false (PTuple (PVar "r") (PVar "rest3")) (EApp (EApp (EVar "buildAscending") (EVar "nr")) (EVar "rest2"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "n")) (EVar "x")) (EVar "l")) (EVar "r")) (EVar "rest3"))))) (arm (PList) () (EApp (EVar "panic") (ELit (LString "Set.buildNode: fewer elements than the run length"))))))))
(DTypeSig false "fromUnsorted" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "fromUnsorted" ((PVar "xs")) (EBlock (DoLet false false (PVar "ys") (EApp (EDictApp "dedupeLast") (EApp (EApp (EVar "sortBy") (EMethodRef "compare")) (EVar "xs")))) (DoExpr (EApp (EVar "fst") (EApp (EApp (EVar "buildAscending") (EApp (EMethodRef "length") (EVar "ys"))) (EVar "ys"))))))
(DTypeSig false "dedupeLast" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "dedupeLast" ((PList)) (EListLit))
(DFunDef false "dedupeLast" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "dedupeLast" ((PCons (PVar "x") (PAs "rest" (PCons (PVar "y") PWild)))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Eq") () (EApp (EDictApp "dedupeLast") (EVar "rest"))) (arm PWild () (EBinOp "::" (EVar "x") (EApp (EDictApp "dedupeLast") (EVar "rest"))))))
(DTypeSig true "size" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Int")))
(DFunDef false "size" ((PCon "Tip")) (ELit (LInt 0)))
(DFunDef false "size" ((PCon "Bin" (PVar "s") PWild PWild PWild)) (EVar "s"))
(DTypeSig true "has" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "_x") (PCon "Tip")) (EVar "False"))
(DFunDef false "has" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "l"))) (arm (PCon "Gt") () (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "r"))) (arm (PCon "Eq") () (EVar "True"))))
(DTypeSig true "insert" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "insert" ((PVar "x") (PCon "Tip")) (EApp (EVar "singleton") (EVar "x")))
(DFunDef false "insert" ((PVar "x") (PCon "Bin" (PVar "s") (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EApp (EVar "balanceL") (EVar "y")) (EApp (EApp (EDictApp "insert") (EVar "x")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EVar "balanceR") (EVar "y")) (EVar "l")) (EApp (EApp (EDictApp "insert") (EVar "x")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EApp (EApp (EVar "Bin") (EVar "s")) (EVar "x")) (EVar "l")) (EVar "r")))))
(DTypeSig true "delete" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "delete" ((PVar "_x") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "delete" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EApp (EVar "balanceR") (EVar "y")) (EApp (EApp (EDictApp "delete") (EVar "x")) (EVar "l"))) (EVar "r"))) (arm (PCon "Gt") () (EApp (EApp (EApp (EVar "balanceL") (EVar "y")) (EVar "l")) (EApp (EApp (EDictApp "delete") (EVar "x")) (EVar "r")))) (arm (PCon "Eq") () (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")))))
(DTypeSig false "glue" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "glue" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "glue" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "glue" ((PVar "l") (PVar "r")) (EIf (EBinOp ">" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (EApp (EApp (EVar "glueMax") (EVar "l")) (EVar "r")) (EIf (EVar "otherwise") (EApp (EApp (EVar "glueMin") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "glueMax" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "glueMax" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "maxView") (EVar "l")) (arm (PCon "None") () (EVar "r")) (arm (PCon "Some" (PTuple (PVar "x") (PVar "l'"))) () (EApp (EApp (EApp (EVar "balanceR") (EVar "x")) (EVar "l'")) (EVar "r")))))
(DTypeSig false "glueMin" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "glueMin" ((PVar "l") (PVar "r")) (EMatch (EApp (EVar "minView") (EVar "r")) (arm (PCon "None") () (EVar "l")) (arm (PCon "Some" (PTuple (PVar "x") (PVar "r'"))) () (EApp (EApp (EApp (EVar "balanceL") (EVar "x")) (EVar "l")) (EVar "r'")))))
(DTypeSig true "minView" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "minView" ((PCon "Tip")) (EVar "None"))
(DFunDef false "minView" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EMatch (EApp (EVar "minView") (EVar "l")) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "x") (EVar "r")))) (arm (PCon "Some" (PTuple (PVar "xm") (PVar "l'"))) () (EApp (EVar "Some") (ETuple (EVar "xm") (EApp (EApp (EApp (EVar "balanceR") (EVar "x")) (EVar "l'")) (EVar "r")))))))
(DTypeSig true "maxView" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "maxView" ((PCon "Tip")) (EVar "None"))
(DFunDef false "maxView" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EMatch (EApp (EVar "maxView") (EVar "r")) (arm (PCon "None") () (EApp (EVar "Some") (ETuple (EVar "x") (EVar "l")))) (arm (PCon "Some" (PTuple (PVar "xm") (PVar "r'"))) () (EApp (EVar "Some") (ETuple (EVar "xm") (EApp (EApp (EApp (EVar "balanceL") (EVar "x")) (EVar "l")) (EVar "r'")))))))
(DTypeSig true "getMin" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "getMin" ((PCon "Tip")) (EVar "None"))
(DFunDef false "getMin" ((PCon "Bin" PWild (PVar "x") (PCon "Tip") PWild)) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "getMin" ((PCon "Bin" PWild PWild (PVar "l") PWild)) (EApp (EVar "getMin") (EVar "l")))
(DTypeSig true "getMax" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))
(DFunDef false "getMax" ((PCon "Tip")) (EVar "None"))
(DFunDef false "getMax" ((PCon "Bin" PWild (PVar "x") PWild (PCon "Tip"))) (EApp (EVar "Some") (EVar "x")))
(DFunDef false "getMax" ((PCon "Bin" PWild PWild PWild (PVar "r"))) (EApp (EVar "getMax") (EVar "r")))
(DTypeSig true "deleteMin" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))
(DFunDef false "deleteMin" ((PVar "s")) (EMatch (EApp (EVar "minView") (EVar "s")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PTuple PWild (PVar "s'"))) () (EVar "s'"))))
(DTypeSig true "deleteMax" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))
(DFunDef false "deleteMax" ((PVar "s")) (EMatch (EApp (EVar "maxView") (EVar "s")) (arm (PCon "None") () (EVar "Tip")) (arm (PCon "Some" (PTuple PWild (PVar "s'"))) () (EVar "s'"))))
(DTypeSig false "elementsOnto" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "elementsOnto" ((PCon "Tip") (PVar "acc")) (EVar "acc"))
(DFunDef false "elementsOnto" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "acc")) (EApp (EApp (EVar "elementsOnto") (EVar "l")) (EBinOp "::" (EVar "x") (EApp (EApp (EVar "elementsOnto") (EVar "r")) (EVar "acc")))))
(DTypeSig false "foldrSet" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldrSet" ((PVar "_f") (PVar "z") (PCon "Tip")) (EVar "z"))
(DFunDef false "foldrSet" ((PVar "f") (PVar "z") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "foldrSet") (EVar "f")) (EApp (EApp (EVar "f") (EVar "x")) (EApp (EApp (EApp (EVar "foldrSet") (EVar "f")) (EVar "z")) (EVar "r")))) (EVar "l")))
(DTypeSig false "foldlSet" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldlSet" ((PVar "_f") (PVar "z") (PCon "Tip")) (EVar "z"))
(DFunDef false "foldlSet" ((PVar "f") (PVar "z") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "foldlSet") (EVar "f")) (EApp (EApp (EVar "f") (EApp (EApp (EApp (EVar "foldlSet") (EVar "f")) (EVar "z")) (EVar "l"))) (EVar "x"))) (EVar "r")))
(DData Private "Enum" ("a") ((variant "End" (ConPos)) (variant "More" (ConPos (TyVar "a") (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a"))))) ())
(DTypeSig false "consEnum" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a")))))
(DFunDef false "consEnum" ((PCon "Tip") (PVar "e")) (EVar "e"))
(DFunDef false "consEnum" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "e")) (EApp (EApp (EVar "consEnum") (EVar "l")) (EApp (EApp (EApp (EVar "More") (EVar "x")) (EVar "r")) (EVar "e"))))
(DTypeSig false "consEnumFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a")))))))
(DFunDef false "consEnumFrom" (PWild (PCon "Tip") (PVar "e")) (EVar "e"))
(DFunDef false "consEnumFrom" ((PVar "from") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "e")) (EIf (EBinOp "<" (EVar "x") (EVar "from")) (EApp (EApp (EApp (EDictApp "consEnumFrom") (EVar "from")) (EVar "r")) (EVar "e")) (EApp (EApp (EApp (EDictApp "consEnumFrom") (EVar "from")) (EVar "l")) (EApp (EApp (EApp (EVar "More") (EVar "x")) (EVar "r")) (EVar "e")))))
(DTypeSig false "stepEnum" (TyFun (TyFun (TyCon "Unit") (TyApp (TyCon "Enum") (TyVar "a"))) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyFun (TyCon "Unit") (TyApp (TyCon "Enum") (TyVar "a")))))))
(DFunDef false "stepEnum" ((PVar "pending")) (EMatch (EApp (EVar "pending") (ELit LUnit)) (arm (PCon "End") () (EVar "None")) (arm (PCon "More" (PVar "x") (PVar "r") (PVar "e")) () (EApp (EVar "Some") (ETuple (EVar "x") (ELam (PWild) (EApp (EApp (EVar "consEnum") (EVar "r")) (EVar "e"))))))))
(DTypeSig true "toSeq" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))
(DFunDef false "toSeq" ((PVar "s")) (EApp (EApp (EVar "unfold") (EVar "stepEnum")) (ELam (PWild) (EApp (EApp (EVar "consEnum") (EVar "s")) (EVar "End")))))
(DTypeSig true "toSeqFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))))
(DFunDef false "toSeqFrom" ((PVar "from") (PVar "s")) (EApp (EApp (EVar "unfold") (EVar "stepEnum")) (ELam (PWild) (EApp (EApp (EApp (EDictApp "consEnumFrom") (EVar "from")) (EVar "s")) (EVar "End")))))
(DTypeSig false "insertMin" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "insertMin" ((PVar "x") (PCon "Tip")) (EApp (EVar "singleton") (EVar "x")))
(DFunDef false "insertMin" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "balanceL") (EVar "y")) (EApp (EApp (EVar "insertMin") (EVar "x")) (EVar "l"))) (EVar "r")))
(DTypeSig false "insertMax" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "insertMax" ((PVar "x") (PCon "Tip")) (EApp (EVar "singleton") (EVar "x")))
(DFunDef false "insertMax" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EApp (EApp (EApp (EVar "balanceR") (EVar "y")) (EVar "l")) (EApp (EApp (EVar "insertMax") (EVar "x")) (EVar "r"))))
(DTypeSig false "link" (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "link" ((PVar "x") (PCon "Tip") (PVar "r")) (EApp (EApp (EVar "insertMin") (EVar "x")) (EVar "r")))
(DFunDef false "link" ((PVar "x") (PVar "l") (PCon "Tip")) (EApp (EApp (EVar "insertMax") (EVar "x")) (EVar "l")))
(DFunDef false "link" ((PVar "x") (PAs "l" (PCon "Bin" (PVar "sl") (PVar "xl") (PVar "ll") (PVar "rl"))) (PAs "r" (PCon "Bin" (PVar "sr") (PVar "xr") (PVar "lr") (PVar "rr")))) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sl")) (EVar "sr")) (EApp (EApp (EApp (EVar "balance") (EVar "xr")) (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "l")) (EVar "lr"))) (EVar "rr")) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sr")) (EVar "sl")) (EApp (EApp (EApp (EVar "balance") (EVar "xl")) (EVar "ll")) (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "rl")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "bin") (EVar "x")) (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "link2" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "link2" ((PCon "Tip") (PVar "r")) (EVar "r"))
(DFunDef false "link2" ((PVar "l") (PCon "Tip")) (EVar "l"))
(DFunDef false "link2" ((PAs "l" (PCon "Bin" (PVar "sl") (PVar "xl") (PVar "ll") (PVar "rl"))) (PAs "r" (PCon "Bin" (PVar "sr") (PVar "xr") (PVar "lr") (PVar "rr")))) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sl")) (EVar "sr")) (EApp (EApp (EApp (EVar "balance") (EVar "xr")) (EApp (EApp (EVar "link2") (EVar "l")) (EVar "lr"))) (EVar "rr")) (EIf (EBinOp "<" (EBinOp "*" (ELit (LInt 3)) (EVar "sr")) (EVar "sl")) (EApp (EApp (EApp (EVar "balance") (EVar "xl")) (EVar "ll")) (EApp (EApp (EVar "link2") (EVar "rl")) (EVar "r"))) (EIf (EVar "otherwise") (EApp (EApp (EVar "glue") (EVar "l")) (EVar "r")) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "splitAt" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))))
(DFunDef false "splitAt" ((PVar "_x") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "Tip")))
(DFunDef false "splitAt" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "x")) (EVar "l"))) (DoExpr (ETuple (EVar "below") (EApp (EApp (EApp (EVar "link") (EVar "y")) (EVar "above")) (EVar "r")))))) (arm (PCon "Gt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "x")) (EVar "r"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "link") (EVar "y")) (EVar "l")) (EVar "below")) (EVar "above"))))) (arm (PCon "Eq") () (ETuple (EVar "l") (EVar "r")))))
(DTypeSig true "split" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool") (TyApp (TyCon "Set") (TyVar "a")))))))
(DFunDef false "split" ((PVar "_x") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "False") (EVar "Tip")))
(DFunDef false "split" ((PVar "x") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EDictApp "split") (EVar "x")) (EVar "l"))) (DoExpr (ETuple (EVar "below") (EVar "found") (EApp (EApp (EApp (EVar "link") (EVar "y")) (EVar "above")) (EVar "r")))))) (arm (PCon "Gt") () (EBlock (DoLet false false (PTuple (PVar "below") (PVar "found") (PVar "above")) (EApp (EApp (EDictApp "split") (EVar "x")) (EVar "r"))) (DoExpr (ETuple (EApp (EApp (EApp (EVar "link") (EVar "y")) (EVar "l")) (EVar "below")) (EVar "found") (EVar "above"))))) (arm (PCon "Eq") () (ETuple (EVar "l") (EVar "True") (EVar "r")))))
(DTypeSig true "getBelow" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "getBelow" ((PVar "x") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "y"))) (EVar "r"))) (arm PWild () (EApp (EApp (EVar "go") (EVar "best")) (EVar "l"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "s"))))
(DTypeSig true "getAtMost" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "getAtMost" ((PVar "x") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EVar "best")) (EVar "l"))) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "y"))) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "y"))) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "s"))))
(DTypeSig true "getAtLeast" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "getAtLeast" ((PVar "x") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "y"))) (EVar "l"))) (arm (PCon "Eq") () (EApp (EVar "Some") (EVar "y"))) (arm (PCon "Gt") () (EApp (EApp (EVar "go") (EVar "best")) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "s"))))
(DTypeSig true "getAbove" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "getAbove" ((PVar "x") (PVar "s")) (ELetGroup ((lgb "go" (clause ((PVar "best") (PCon "Tip")) (EVar "best")) (clause ((PVar "best") (PCon "Bin" PWild (PVar "y") (PVar "l") (PVar "r"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "x")) (EVar "y")) (arm (PCon "Lt") () (EApp (EApp (EVar "go") (EApp (EVar "Some") (EVar "y"))) (EVar "l"))) (arm PWild () (EApp (EApp (EVar "go") (EVar "best")) (EVar "r"))))))) (EApp (EApp (EVar "go") (EVar "None")) (EVar "s"))))
(DTypeSig true "filter#shadow" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "filter#shadow" ((PVar "_p") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "filter#shadow" ((PVar "p") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "l2") (EApp (EApp (EVar "filter#shadow") (EVar "p")) (EVar "l"))) (DoLet false false (PVar "keep") (EApp (EVar "p") (EVar "x"))) (DoLet false false (PVar "r2") (EApp (EApp (EVar "filter#shadow") (EVar "p")) (EVar "r"))) (DoExpr (EIf (EVar "keep") (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "l2")) (EVar "r2")) (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2"))))))
(DTypeSig true "map#shadow" (TyConstrained ((cstr "Ord" (TyVar "b"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Set") (TyVar "b")))))))
(DFunDef false "map#shadow" ((PVar "f") (PVar "s")) (EApp (EApp (EApp (EVar "foldlSet") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EDictApp "insert") (EApp (EVar "f") (EVar "x"))) (EVar "acc")))) (EVar "Tip")) (EVar "s")))
(DTypeSig true "partition" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))))
(DFunDef false "partition" ((PVar "_p") (PCon "Tip")) (ETuple (EVar "Tip") (EVar "Tip")))
(DFunDef false "partition" ((PVar "p") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "lyes") (PVar "lno")) (EApp (EApp (EDictApp "partition") (EVar "p")) (EVar "l"))) (DoLet false false (PVar "keep") (EApp (EVar "p") (EVar "x"))) (DoLet false false (PTuple (PVar "ryes") (PVar "rno")) (EApp (EApp (EDictApp "partition") (EVar "p")) (EVar "r"))) (DoExpr (EIf (EVar "keep") (ETuple (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "lyes")) (EVar "ryes")) (EApp (EApp (EVar "link2") (EVar "lno")) (EVar "rno"))) (ETuple (EApp (EApp (EVar "link2") (EVar "lyes")) (EVar "ryes")) (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "lno")) (EVar "rno")))))))
(DTypeSig true "union" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "union" ((PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "union" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "union" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "br")) (EApp (EApp (EDictApp "splitAt") (EVar "x")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "link") (EVar "x")) (EApp (EApp (EDictApp "union") (EVar "l")) (EVar "bl"))) (EApp (EApp (EDictApp "union") (EVar "r")) (EVar "br"))))))
(DTypeSig true "intersection" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "intersection" ((PCon "Tip") (PVar "_b")) (EVar "Tip"))
(DFunDef false "intersection" ((PVar "_a") (PCon "Tip")) (EVar "Tip"))
(DFunDef false "intersection" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EDictApp "split") (EVar "x")) (EVar "b"))) (DoLet false false (PVar "l2") (EApp (EApp (EDictApp "intersection") (EVar "l")) (EVar "bl"))) (DoLet false false (PVar "r2") (EApp (EApp (EDictApp "intersection") (EVar "r")) (EVar "br"))) (DoExpr (EIf (EVar "found") (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "l2")) (EVar "r2")) (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2"))))))
(DTypeSig true "unions" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Set") (TyVar "a"))) (TyApp (TyCon "Set") (TyVar "a")))))
(DFunDef false "unions" ((PVar "ss")) (EApp (EApp (EDictApp "unionsFrom") (EVar "Tip")) (EVar "ss")))
(DTypeSig false "unionsFrom" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Set") (TyVar "a"))) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "unionsFrom" ((PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "unionsFrom" ((PVar "acc") (PVar "ss")) (EMatch (EApp (EApp (EApp (EDictApp "unionsChunk") (ELit (LInt 1024))) (EVar "acc")) (EVar "ss")) (arm (PTuple (PVar "acc2") (PVar "rest")) () (EApp (EApp (EDictApp "unionsFrom") (EVar "acc2")) (EVar "rest")))))
(DTypeSig false "unionsChunk" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Set") (TyVar "a"))) (TyTuple (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "List") (TyApp (TyCon "Set") (TyVar "a")))))))))
(DFunDef false "unionsChunk" (PWild (PVar "acc") (PList)) (ETuple (EVar "acc") (EListLit)))
(DFunDef false "unionsChunk" ((PLit (LInt 0)) (PVar "acc") (PVar "ss")) (ETuple (EVar "acc") (EVar "ss")))
(DFunDef false "unionsChunk" ((PVar "k") (PVar "acc") (PCons (PVar "s") (PVar "rest"))) (EApp (EApp (EApp (EDictApp "unionsChunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EDictApp "union") (EVar "acc")) (EVar "s"))) (EVar "rest")))
(DTypeSig true "difference" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "difference" ((PCon "Tip") (PVar "_b")) (EVar "Tip"))
(DFunDef false "difference" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "difference" ((PVar "a") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PTuple (PVar "al") (PVar "ar")) (EApp (EApp (EDictApp "splitAt") (EVar "x")) (EVar "a"))) (DoExpr (EApp (EApp (EVar "link2") (EApp (EApp (EDictApp "difference") (EVar "al")) (EVar "l"))) (EApp (EApp (EDictApp "difference") (EVar "ar")) (EVar "r"))))))
(DTypeSig true "symmetricDifference" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "symmetricDifference" ((PCon "Tip") (PVar "b")) (EVar "b"))
(DFunDef false "symmetricDifference" ((PVar "a") (PCon "Tip")) (EVar "a"))
(DFunDef false "symmetricDifference" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EDictApp "split") (EVar "x")) (EVar "b"))) (DoLet false false (PVar "l2") (EApp (EApp (EDictApp "symmetricDifference") (EVar "l")) (EVar "bl"))) (DoLet false false (PVar "r2") (EApp (EApp (EDictApp "symmetricDifference") (EVar "r")) (EVar "br"))) (DoExpr (EIf (EVar "found") (EApp (EApp (EVar "link2") (EVar "l2")) (EVar "r2")) (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "l2")) (EVar "r2"))))))
(DTypeSig true "isDisjoint" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "isDisjoint" ((PCon "Tip") (PVar "_b")) (EVar "True"))
(DFunDef false "isDisjoint" ((PVar "_a") (PCon "Tip")) (EVar "True"))
(DFunDef false "isDisjoint" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EDictApp "split") (EVar "x")) (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EVar "found")) (EApp (EApp (EDictApp "isDisjoint") (EVar "l")) (EVar "bl"))) (EApp (EApp (EDictApp "isDisjoint") (EVar "r")) (EVar "br"))))))
(DTypeSig true "isSubsetOf" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "isSubsetOf" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "<=" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EDictApp "subsetGo") (EVar "a")) (EVar "b"))))
(DTypeSig false "subsetGo" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "subsetGo" ((PCon "Tip") (PVar "_b")) (EVar "True"))
(DFunDef false "subsetGo" ((PVar "_a") (PCon "Tip")) (EVar "False"))
(DFunDef false "subsetGo" ((PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r")) (PVar "b")) (EBlock (DoLet false false (PTuple (PVar "bl") (PVar "found") (PVar "br")) (EApp (EApp (EDictApp "split") (EVar "x")) (EVar "b"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EVar "found") (EApp (EApp (EDictApp "subsetGo") (EVar "l")) (EVar "bl"))) (EApp (EApp (EDictApp "subsetGo") (EVar "r")) (EVar "br"))))))
(DTypeSig false "foldUntilTree" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b")))))))
(DFunDef false "foldUntilTree" ((PVar "f") (PVar "z0") (PVar "t0")) (ELetGroup ((lgb "go" (clause ((PVar "z") (PCon "Tip")) (EApp (EVar "Continue") (EVar "z"))) (clause ((PVar "z") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EMatch (EVar "l") (arm (PCon "Tip") () (EApp (EApp (EApp (EVar "visit") (EVar "z")) (EVar "x")) (EVar "r"))) (arm PWild () (EBlock (DoLet false false (PVar "left") (EApp (EApp (EVar "go") (EVar "z")) (EVar "l"))) (DoExpr (EMatch (EVar "left") (arm (PCon "Break" PWild) () (EVar "left")) (arm (PCon "Continue" (PVar "z'")) () (EApp (EApp (EApp (EVar "visit") (EVar "z'")) (EVar "x")) (EVar "r")))))))))) (lgb "visit" (clause ((PVar "z") (PVar "x") (PVar "r")) (EBlock (DoLet false false (PVar "step") (EApp (EApp (EVar "f") (EVar "z")) (EVar "x"))) (DoExpr (EMatch (EVar "step") (arm (PCon "Break" PWild) () (EVar "step")) (arm (PCon "Continue" (PVar "z'")) () (EMatch (EVar "r") (arm (PCon "Tip") () (EVar "step")) (arm PWild () (EApp (EApp (EVar "go") (EVar "z'")) (EVar "r"))))))))))) (EApp (EApp (EVar "go") (EVar "z0")) (EVar "t0"))))
(DImpl true "Foldable" ((TyCon "Set")) () ((im "fold" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldlSet") (EVar "f")) (EVar "z")) (EVar "s"))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldrSet") (EVar "f")) (EVar "z")) (EVar "s"))) (im "foldUntil" ((PVar "f") (PVar "z") (PVar "s")) (EMatch (EApp (EApp (EApp (EVar "foldUntilTree") (EVar "f")) (EVar "z")) (EVar "s")) (arm (PCon "Continue" (PVar "r")) () (EVar "r")) (arm (PCon "Break" (PVar "r")) () (EVar "r")))) (im "toList" ((PVar "s")) (EApp (EApp (EVar "elementsOnto") (EVar "s")) (EListLit))) (im "isEmpty" ((PCon "Tip")) (EVar "True")) (im "isEmpty" (PWild) (EVar "False")) (im "length" ((PVar "s")) (EApp (EVar "size") (EVar "s")))))
(DImpl true "Eq" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PVar "a") (PVar "b")) (EBinOp "&&" (EBinOp "==" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b"))) (EApp (EApp (EApp (EVar "walkEnums") (EDictApp "eqLeaf")) (EApp (EVar "enumAll") (EVar "a"))) (EApp (EVar "enumAll") (EVar "b")))))))
(DImpl true "Ord" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "compare" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "walkEnums") (EDictApp "compareLeaf")) (EApp (EVar "enumAll") (EVar "a"))) (EApp (EVar "enumAll") (EVar "b"))))))
(DImpl true "Hashable" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Hashable" ((TyVar "a")))) ((im "hash" ((PVar "s")) (EApp (EMethodRef "hash") (EApp (EMethodRef "toList") (EVar "s"))))))
(DImpl true "Debug" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "s")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "toList") (EVar "s"))))) (ELit (LString ""))))))
(DTypeSig false "displaySetItems" (TyConstrained ((cstr "Display" (TyVar "a"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "String"))))
(DFunDef false "displaySetItems" ((PVar "xs")) (EApp (EVar "stringConcat") (EApp (EApp (EVar "intersperse") (ELit (LString ", "))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "x") (PVar "acc")) (EBinOp "::" (EApp (EMethodRef "display") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "xs")))))
(DImpl true "Display" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "s")) (EMatch (EApp (EMethodRef "toList") (EVar "s")) (arm (PList) () (ELit (LString "Set {}"))) (arm (PVar "xs") () (EBinOp "++" (EBinOp "++" (ELit (LString "Set { ")) (EApp (EVar "$core.display") (EApp (EDictApp "displaySetItems") (EVar "xs")))) (ELit (LString " }"))))))))
(DImpl true "Semigroup" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "append" ((PVar "a") (PVar "b")) (EApp (EApp (EDictApp "union") (EVar "a")) (EVar "b")))))
(DImpl true "FromEntries" ((TyApp (TyCon "Set") (TyVar "a")) (TyVar "a")) ((req "Ord" ((TyVar "a")))) ((im "fromEntries" ((PVar "es")) (EApp (EDictApp "fromList") (EVar "es")))))
(DImpl true "Monoid" ((TyApp (TyCon "Set") (TyVar "a"))) ((req "Ord" ((TyVar "a")))) ((im "empty" () (EVar "Tip"))))
(DTypeSig true "wellFormed" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "wellFormed" ((PCon "Tip")) (EVar "True"))
(DFunDef false "wellFormed" ((PCon "Bin" (PVar "s") (PVar "x") (PVar "l") (PVar "r"))) (EBlock (DoLet false false (PVar "sizeOk") (EBinOp "==" (EBinOp "+" (EBinOp "+" (EApp (EVar "size") (EVar "l")) (EApp (EVar "size") (EVar "r"))) (ELit (LInt 1))) (EVar "s"))) (DoLet false false (PVar "orderOk") (EBinOp "&&" (EApp (EApp (EVar "allElems") (ELam ((PVar "e")) (EApp (EApp (EMethodRef "lt") (EVar "e")) (EVar "x")))) (EVar "l")) (EApp (EApp (EVar "allElems") (ELam ((PVar "e")) (EApp (EApp (EMethodRef "gt") (EVar "e")) (EVar "x")))) (EVar "r")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EVar "sizeOk") (EApp (EApp (EVar "balancedAt") (EVar "l")) (EVar "r"))) (EVar "orderOk")) (EApp (EDictApp "wellFormed") (EVar "l"))) (EApp (EDictApp "wellFormed") (EVar "r"))))))
(DTypeSig false "allElems" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "allElems" ((PVar "_p") (PCon "Tip")) (EVar "True"))
(DFunDef false "allElems" ((PVar "p") (PCon "Bin" PWild (PVar "x") (PVar "l") (PVar "r"))) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "p") (EVar "x")) (EApp (EApp (EVar "allElems") (EVar "p")) (EVar "l"))) (EApp (EApp (EVar "allElems") (EVar "p")) (EVar "r"))))
(DTypeSig false "balancedAt" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "balancedAt" ((PVar "l") (PVar "r")) (EBlock (DoLet false false (PVar "sl") (EApp (EVar "size") (EVar "l"))) (DoLet false false (PVar "sr") (EApp (EVar "size") (EVar "r"))) (DoExpr (EIf (EBinOp "<=" (EBinOp "+" (EVar "sl") (EVar "sr")) (ELit (LInt 1))) (EVar "True") (EBinOp "&&" (EBinOp "<=" (EVar "sl") (EBinOp "*" (ELit (LInt 3)) (EVar "sr"))) (EBinOp "<=" (EVar "sr") (EBinOp "*" (ELit (LInt 3)) (EVar "sl"))))))))
(DTypeSig false "enumAll" (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a"))))
(DFunDef false "enumAll" ((PVar "s")) (EApp (EApp (EVar "consEnum") (EVar "s")) (EVar "End")))
(DData Private "Walk" ("a" "r") ((variant "Decided" (ConPos (TyVar "r"))) (variant "Resume" (ConPos (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyCon "Enum") (TyVar "a"))))) ())
(DTypeSig false "walkEnums" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyVar "r"))))) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyVar "r")))))
(DFunDef false "walkEnums" ((PVar "leaf") (PVar "x0") (PVar "y0")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "x") (PVar "y")) (EMatch (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EVar "size")) (EVar "x")) (EVar "y")) (arm (PCon "Decided" (PVar "result")) () (EVar "result")) (arm (PCon "Resume" (PVar "x1") (PVar "y1")) () (EApp (EApp (EApp (EVar "more") (EApp (EVar "walkNextSize") (EVar "size"))) (EVar "x1")) (EVar "y1"))))))) (EApp (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "x0")) (EVar "y0"))))
(DTypeSig false "walkNextSize" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "walkNextSize" ((PVar "size")) (EIf (EBinOp "<" (EVar "size") (ELit (LInt 1073741824))) (EBinOp "*" (EVar "size") (ELit (LInt 2))) (EVar "size")))
(DTypeSig false "walkChunk" (TyFun (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyVar "r"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyVar "r")))))))
(DFunDef false "walkChunk" ((PVar "leaf") (PVar "size") (PVar "x") (PVar "y")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "leaf") (EVar "size")) (EVar "x")) (EVar "y")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EVar "left")) (EVar "x")) (EVar "y")) (arm (PCon "Resume" (PVar "x1") (PVar "y1")) () (EApp (EApp (EApp (EApp (EVar "walkChunk") (EVar "leaf")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "x1")) (EVar "y1"))) (arm (PVar "done") () (EVar "done")))))))
(DTypeSig false "eqLeaf" (TyConstrained ((cstr "Eq" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyCon "Bool")))))))
(DFunDef false "eqLeaf" ((PLit (LInt 0)) (PVar "x") (PVar "y")) (EApp (EApp (EVar "Resume") (EVar "x")) (EVar "y")))
(DFunDef false "eqLeaf" (PWild (PCon "End") (PCon "End")) (EApp (EVar "Decided") (EVar "True")))
(DFunDef false "eqLeaf" ((PVar "count") (PCon "More" (PVar "a1") (PVar "r1") (PVar "e1")) (PCon "More" (PVar "a2") (PVar "r2") (PVar "e2"))) (EIf (EBinOp "==" (EVar "a1") (EVar "a2")) (EApp (EApp (EApp (EDictApp "eqLeaf") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EApp (EApp (EVar "consEnum") (EVar "r1")) (EVar "e1"))) (EApp (EApp (EVar "consEnum") (EVar "r2")) (EVar "e2"))) (EApp (EVar "Decided") (EVar "False"))))
(DFunDef false "eqLeaf" (PWild PWild PWild) (EApp (EVar "Decided") (EVar "False")))
(DTypeSig false "compareLeaf" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyFun (TyApp (TyCon "Enum") (TyVar "a")) (TyApp (TyApp (TyCon "Walk") (TyVar "a")) (TyCon "Ordering")))))))
(DFunDef false "compareLeaf" ((PLit (LInt 0)) (PVar "x") (PVar "y")) (EApp (EApp (EVar "Resume") (EVar "x")) (EVar "y")))
(DFunDef false "compareLeaf" (PWild (PCon "End") (PCon "End")) (EApp (EVar "Decided") (EVar "Eq")))
(DFunDef false "compareLeaf" (PWild (PCon "End") PWild) (EApp (EVar "Decided") (EVar "Lt")))
(DFunDef false "compareLeaf" (PWild PWild (PCon "End")) (EApp (EVar "Decided") (EVar "Gt")))
(DFunDef false "compareLeaf" ((PVar "count") (PCon "More" (PVar "a1") (PVar "r1") (PVar "e1")) (PCon "More" (PVar "a2") (PVar "r2") (PVar "e2"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "a1")) (EVar "a2")) (arm (PCon "Eq") () (EApp (EApp (EApp (EDictApp "compareLeaf") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EApp (EApp (EVar "consEnum") (EVar "r1")) (EVar "e1"))) (EApp (EApp (EVar "consEnum") (EVar "r2")) (EVar "e2")))) (arm (PVar "other") () (EApp (EVar "Decided") (EVar "other")))))
(DProp false "fromList builds a well-formed tree" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "xs"))))
(DProp false "fromList agrees with naive fold-insert" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "naive") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "s") (PVar "x")) (EApp (EApp (EDictApp "insert") (EVar "x")) (EVar "s")))) (EVar "Tip")) (EVar "xs"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EDictApp "fromList") (EVar "xs")))) (EApp (EMethodRef "toList") (EVar "naive"))))))
(DProp false "fromList agrees with naive on a sorted prefix then an unsorted tail" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "ys") (EBinOp "++" (EApp (EVar "sort") (EVar "xs")) (EVar "xs"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EDictApp "fromList") (EVar "ys")))) (EApp (EMethodRef "toList") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "s") (PVar "x")) (EApp (EApp (EDictApp "insert") (EVar "x")) (EVar "s")))) (EVar "Tip")) (EVar "ys")))) (EApp (EDictApp "wellFormed") (EApp (EDictApp "fromList") (EVar "ys")))))))
(DProp false "minView and maxView keep the set well-formed at every step" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EDictApp "fromList") (EVar "xs"))) (DoExpr (EMatch (ETuple (EApp (EVar "minView") (EVar "s")) (EApp (EVar "maxView") (EVar "s"))) (arm (PTuple (PCon "Some" (PTuple PWild (PVar "a"))) (PCon "Some" (PTuple PWild (PVar "b")))) () (EBinOp "&&" (EApp (EDictApp "wellFormed") (EVar "a")) (EApp (EDictApp "wellFormed") (EVar "b")))) (arm (PTuple (PCon "None") (PCon "None")) () (EVar "True")) (arm PWild () (EVar "False"))))))
(DProp false "elements come out strictly ascending (sorted, deduped)" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EMethodRef "toList") (EApp (EDictApp "fromList") (EVar "xs")))))
(DProp false "insert then member" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EDictApp "has") (EVar "x")) (EApp (EApp (EDictApp "insert") (EVar "x")) (EApp (EDictApp "fromList") (EVar "xs")))))
(DProp false "insert preserves well-formedness" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EDictApp "wellFormed") (EApp (EApp (EDictApp "insert") (EVar "x")) (EApp (EDictApp "fromList") (EVar "xs")))))
(DProp false "delete removes the element and preserves well-formedness" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "s") (EApp (EApp (EDictApp "delete") (EVar "x")) (EApp (EDictApp "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "s"))) (EApp (EDictApp "wellFormed") (EVar "s"))))))
(DProp false "union preserves well-formedness" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EDictApp "wellFormed") (EApp (EApp (EDictApp "union") (EApp (EDictApp "fromList") (EVar "xs"))) (EApp (EDictApp "fromList") (EVar "ys")))))
(DProp false "intersection elements are in both sets" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "e") (PVar "acc")) (EBinOp "&&" (EBinOp "&&" (EVar "acc") (EApp (EApp (EDictApp "has") (EVar "e")) (EVar "a"))) (EApp (EApp (EDictApp "has") (EVar "e")) (EVar "b"))))) (EVar "True")) (EApp (EApp (EDictApp "intersection") (EVar "a")) (EVar "b"))))))
(DProp false "intersection preserves well-formedness" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EDictApp "wellFormed") (EApp (EApp (EDictApp "intersection") (EApp (EDictApp "fromList") (EVar "xs"))) (EApp (EDictApp "fromList") (EVar "ys")))))
(DProp false "difference elements are in the first but not the second" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "e") (PVar "acc")) (EBinOp "&&" (EBinOp "&&" (EVar "acc") (EApp (EApp (EDictApp "has") (EVar "e")) (EVar "a"))) (EApp (EVar "not") (EApp (EApp (EDictApp "has") (EVar "e")) (EVar "b")))))) (EVar "True")) (EApp (EApp (EDictApp "difference") (EVar "a")) (EVar "b"))))))
(DProp false "difference preserves well-formedness" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EDictApp "wellFormed") (EApp (EApp (EDictApp "difference") (EApp (EDictApp "fromList") (EVar "xs"))) (EApp (EDictApp "fromList") (EVar "ys")))))
(DProp false "union is commutative on the sorted element list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EApp (EDictApp "union") (EVar "a")) (EVar "b")))) (EApp (EMethodRef "toList") (EApp (EApp (EDictApp "union") (EVar "b")) (EVar "a")))))))
(DProp false "size of a union is at most the sum of sizes" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoExpr (EBinOp "<=" (EApp (EVar "size") (EApp (EApp (EDictApp "union") (EVar "a")) (EVar "b"))) (EBinOp "+" (EApp (EVar "size") (EVar "a")) (EApp (EVar "size") (EVar "b")))))))
(DProp false "difference elements stay in the first set" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "e") (PVar "acc")) (EBinOp "&&" (EVar "acc") (EApp (EApp (EDictApp "has") (EVar "e")) (EVar "a"))))) (EVar "True")) (EApp (EApp (EDictApp "difference") (EVar "a")) (EVar "b"))))))
(DProp false "deleting a member removes it" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EVar "not") (EApp (EApp (EDictApp "has") (EVar "x")) (EApp (EApp (EDictApp "delete") (EVar "x")) (EApp (EApp (EDictApp "insert") (EVar "x")) (EApp (EDictApp "fromList") (EVar "xs")))))))
(DTypeSig false "naiveUnion" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "naiveUnion" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EDictApp "insert") (EVar "x")) (EVar "acc")))) (EVar "b")) (EVar "a")))
(DTypeSig false "naiveIntersection" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "naiveIntersection" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldrSet") (EApp (EDictApp "naiveIntersectStep") (EVar "b"))) (EVar "Tip")) (EVar "a")))
(DTypeSig false "naiveIntersectStep" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a")))))))
(DFunDef false "naiveIntersectStep" ((PVar "b") (PVar "x") (PVar "acc")) (EIf (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "b")) (EApp (EApp (EDictApp "insert") (EVar "x")) (EVar "acc")) (EVar "acc")))
(DTypeSig false "naiveDifference" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyApp (TyCon "Set") (TyVar "a"))))))
(DFunDef false "naiveDifference" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "x") (PVar "acc")) (EApp (EApp (EDictApp "delete") (EVar "x")) (EVar "acc")))) (EVar "a")) (EVar "b")))
(DTypeSig false "naiveIsSubsetOf" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyFun (TyApp (TyCon "Set") (TyVar "a")) (TyCon "Bool")))))
(DFunDef false "naiveIsSubsetOf" ((PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "foldrSet") (ELam ((PVar "x") (PVar "acc")) (EBinOp "&&" (EVar "acc") (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "b"))))) (EVar "True")) (EVar "a")))
(DProp false "union agrees with naive fold-insert and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EDictApp "union") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "got"))) (EApp (EMethodRef "toList") (EApp (EApp (EDictApp "naiveUnion") (EVar "a")) (EVar "b")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "union elements stay strictly ascending" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EMethodRef "toList") (EApp (EApp (EDictApp "union") (EApp (EDictApp "fromList") (EVar "xs"))) (EApp (EDictApp "fromList") (EVar "ys"))))))
(DProp false "intersection agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EDictApp "intersection") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "got"))) (EApp (EMethodRef "toList") (EApp (EApp (EDictApp "naiveIntersection") (EVar "a")) (EVar "b")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "difference agrees with naive and stays well-formed" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoLet false false (PVar "got") (EApp (EApp (EDictApp "difference") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "got"))) (EApp (EMethodRef "toList") (EApp (EApp (EDictApp "naiveDifference") (EVar "a")) (EVar "b")))) (EApp (EDictApp "wellFormed") (EVar "got"))))))
(DProp false "isSubsetOf agrees with the naive fold" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoLet false false (PVar "b") (EApp (EDictApp "fromList") (EVar "ys"))) (DoExpr (EApp (EApp (EMethodRef "eq") (EApp (EApp (EDictApp "isSubsetOf") (EVar "a")) (EVar "b"))) (EApp (EApp (EDictApp "naiveIsSubsetOf") (EVar "a")) (EVar "b"))))))
(DProp false "a subset of a union is recognized" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "ys" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "a") (EApp (EDictApp "fromList") (EVar "xs"))) (DoExpr (EApp (EApp (EDictApp "isSubsetOf") (EVar "a")) (EApp (EApp (EDictApp "union") (EVar "a")) (EApp (EDictApp "fromList") (EVar "ys")))))))
(DProp false "splitAt partitions around the element and both halves stay well-formed" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "x")) (EApp (EDictApp "fromList") (EVar "xs")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EDictApp "wellFormed") (EVar "below")) (EApp (EDictApp "wellFormed") (EVar "above"))) (EApp (EApp (EVar "allElems") (ELam ((PVar "b")) (EApp (EApp (EMethodRef "lt") (EVar "b")) (EVar "x")))) (EVar "below"))) (EApp (EApp (EVar "allElems") (ELam ((PVar "a")) (EApp (EApp (EMethodRef "gt") (EVar "a")) (EVar "x")))) (EVar "above"))))))
(DProp false "link rebuilds a well-formed set from a split" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "x")) (EApp (EDictApp "fromList") (EVar "xs")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EApp (EVar "link") (EVar "x")) (EVar "below")) (EVar "above"))) (DoExpr (EBinOp "&&" (EApp (EDictApp "wellFormed") (EVar "rebuilt")) (EApp (EApp (EDictApp "has") (EVar "x")) (EVar "rebuilt"))))))
(DProp false "link2 rejoins a split without its element" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "above")) (EApp (EApp (EDictApp "splitAt") (EVar "x")) (EApp (EDictApp "fromList") (EVar "xs")))) (DoLet false false (PVar "rebuilt") (EApp (EApp (EVar "link2") (EVar "below")) (EVar "above"))) (DoExpr (EBinOp "&&" (EApp (EDictApp "wellFormed") (EVar "rebuilt")) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EVar "rebuilt"))) (EApp (EMethodRef "toList") (EApp (EApp (EDictApp "delete") (EVar "x")) (EApp (EDictApp "fromList") (EVar "xs")))))))))
