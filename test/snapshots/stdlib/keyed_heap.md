# META
source_lines=297
stages=DESUGAR,MARK
# SOURCE
{- | A persistent priority queue in which every entry has a key.

   A `KeyedHeap k p v` holds entries made of a key, a priority and a value,
   at most one entry per key. Like a map, it finds, replaces and removes an
   entry by its key. Like a priority queue, it hands out the entry with the
   smallest priority first. Entries with equal priorities come out smallest
   key first, so the order is fixed by the entries alone.

   Use it instead of the heap module when an entry's priority changes while
   it waits: lowering a node's distance in a shortest-path search, moving or
   cancelling a timer by its id, re-ranking queued work. A plain heap cannot
   find an entry to change it. `insertIfLower` is the step that lowers a
   priority, and `alter` covers every other change to one key.

   A keyed heap is a value: every operation returns a new queue and leaves
   its argument unchanged. `fold`, `toList` and `map` visit the values in
   ascending priority, and `entries` lists whole entries in the same order. -}

-- Representation: one map from each key to its priority, and one map from
-- each (priority, key) pair to the value. The second map's order is the
-- queue's order, ties included; the first finds a key's entry in the second.
-- Both always hold the same keys. Every walk over the whole queue is one of
-- `map`'s, whose call depth is logarithmic in the size.

import map.{Map}

{- | The queue type. Build one with `empty`, `singleton`, `fromList` or
   `insert`. -}
export data KeyedHeap k p v = KeyedHeap (Map k p) (Map (p, k) v)

-- # Construction

{- | The queue with no entries.

   > size empty
   0 -}
export
empty : KeyedHeap k p v
empty = KeyedHeap Map.empty Map.empty

{- | A queue holding one entry.

   > entries (singleton "a" 3 True)
   [("a", 3, True)] -}
export
singleton : k -> p -> v -> KeyedHeap k p v
singleton k p v = KeyedHeap (Map.singleton k p) (Map.singleton (p, k) v)

{- | A queue holding the entries of a list of key, priority and value
   triples.

   When a key appears more than once, the later triple wins.

   > entries (fromList [("a", 2, 'x'), ("b", 1, 'y'), ("a", 5, 'z')])
   [("b", 1, 'y'), ("a", 5, 'z')] -}
export
fromList : (Ord k, Ord p) => List (k, p, v) -> KeyedHeap k p v
fromList xs = fold insertEntry empty xs

insertEntry : (Ord k, Ord p) => KeyedHeap k p v -> (k, p, v) -> KeyedHeap k p v
insertEntry q (k, p, v) = insert k p v q

-- # Query

{- | The number of entries, which is the number of keys.

   > size (fromList [("a", 1, ()), ("b", 2, ()), ("a", 3, ())])
   2 -}
export
size : KeyedHeap k p v -> Int
size (KeyedHeap byKey _) = Map.size byKey

{- | The priority and value at `k`, or `None` when the key is absent.

   > get "a" (fromList [("a", 2, 'x'), ("b", 1, 'y')])
   Some (2, 'x')
   > get "c" (fromList [("a", 2, 'x')])
   None -}
export
get : (Ord k, Ord p) => k -> KeyedHeap k p v -> Option (p, v)
get k (KeyedHeap byKey byPrio) =
  flatMap (p => map (v => (p, v)) (Map.get (p, k) byPrio)) (Map.get k byKey)

{- | Whether `k` has an entry.

   > has "a" (singleton "a" 1 ())
   True
   > has "b" (singleton "a" 1 ())
   False -}
export
has : Ord k => k -> KeyedHeap k p v -> Bool
has k (KeyedHeap byKey _) = Map.has k byKey

{- | The entry with the smallest priority, or `None` when the queue is empty.

   Among equal priorities it is the entry with the smallest key.

   > getMin (fromList [("b", 1, 'y'), ("a", 2, 'x'), ("c", 1, 'z')])
   Some ("b", 1, 'y') -}
export
getMin : KeyedHeap k p v -> Option (k, p, v)
getMin (KeyedHeap _ byPrio) = map entryOf (Map.getMin byPrio)

-- A (priority, key) pair and its value as an entry.
entryOf : ((p, k), v) -> (k, p, v)
entryOf ((p, k), v) = (k, p, v)

-- A (priority, key) pair and its value, consed onto a list as an entry.
consEntry : (p, k) -> v -> List (k, p, v) -> List (k, p, v)
consEntry (p, k) v rest = (k, p, v) :: rest

{- | All entries in ascending priority, equal priorities by ascending key.

   > entries (fromList [("b", 2, ()), ("a", 2, ()), ("c", 1, ())])
   [("c", 1, ()), ("a", 2, ()), ("b", 2, ())] -}
export
entries : KeyedHeap k p v -> List (k, p, v)
entries (KeyedHeap _ byPrio) = Map.foldRightWithKey consEntry [] byPrio

-- # Changing one key

{- | The queue with the entry for `k` set to priority `p` and value `v`,
   replacing any entry the key had.

   > entries (insert "a" 9 'n' (fromList [("a", 1, 'x'), ("b", 2, 'y')]))
   [("b", 2, 'y'), ("a", 9, 'n')] -}
export
insert : (Ord k, Ord p) => k -> p -> v -> KeyedHeap k p v -> KeyedHeap k p v
insert k p v q = match delete k q
  KeyedHeap byKey byPrio =>
    KeyedHeap (Map.insert k p byKey) (Map.insert (p, k) v byPrio)

{- | The queue with an entry for `k` at priority `p` and value `v`, when the
   key is absent or its priority is greater than `p`.

   An entry whose priority is `p` or lower is kept as it is, value included.

   > get "a" (insertIfLower "a" 1 'n' (singleton "a" 4 'x'))
   Some (1, 'n')
   > get "a" (insertIfLower "a" 7 'n' (singleton "a" 4 'x'))
   Some (4, 'x') -}
export
insertIfLower : (Ord k, Ord p) =>
  k ->
  p ->
  v ->
  KeyedHeap k p v ->
  KeyedHeap k p v
insertIfLower k p v (q@(KeyedHeap byKey _)) =
  if optionOr True (map (p < _) (Map.get k byKey)) then insert k p v q else q

{- | The queue without the entry for `k`, or unchanged when the key is absent.

   > entries (delete "a" (fromList [("a", 1, ()), ("b", 2, ())]))
   [("b", 2, ())] -}
export
delete : (Ord k, Ord p) => k -> KeyedHeap k p v -> KeyedHeap k p v
delete k (q@(KeyedHeap byKey byPrio)) =
  optionOr
    q
    (map
      (p => KeyedHeap (Map.delete k byKey) (Map.delete (p, k) byPrio))
      (Map.get k byKey))

{- | The queue with the entry for `k` replaced by what `f` makes of it.

   `f` receives the key's priority and value, or `None` when the key is
   absent. When it returns `Some`, that priority and value are stored at the
   key; when it returns `None`, the key's entry is removed.

   > entries (alter (_ => Some (0, 'n')) "c" (singleton "a" 1 'x'))
   [("c", 0, 'n'), ("a", 1, 'x')]
   > entries (alter (_ => None) "a" (singleton "a" 1 'x'))
   [] -}
export
alter : (Ord k, Ord p) =>
  (Option (p, v) -> <e> Option (p, v)) ->
  k ->
  KeyedHeap k p v ->
  <e> KeyedHeap k p v
alter f k q = match f (get k q)
  Some (p, v) => insert k p v q
  None => delete k q

-- # Taking the smallest

{- | The entry with the smallest priority and the queue without it, or `None`
   when the queue is empty.

   Among equal priorities the entry with the smallest key comes first.

   > map (t => match t
   >   (k, p, v, _) => (k, p, v)) (minView (fromList [("a", 2, ()), ("b", 1, ())]))
   Some ("b", 1, ()) -}
export
minView : Ord k => KeyedHeap k p v -> Option (k, p, v, KeyedHeap k p v)
minView (KeyedHeap byKey byPrio) = map (viewWith byKey) (Map.minView byPrio)

-- The smallest entry, and the rest of the queue once its key is gone too.
viewWith : Ord k =>
  Map k p ->
  ((p, k), v, Map (p, k) v) ->
  (k, p, v, KeyedHeap k p v)
viewWith byKey ((p, k), v, rest) =
  (k, p, v, KeyedHeap (Map.delete k byKey) rest)

{- | The queue without its entry of smallest priority, or unchanged when it is
   empty.

   > entries (deleteMin (fromList [("a", 2, ()), ("b", 1, ())]))
   [("a", 2, ())] -}
export
deleteMin : Ord k => KeyedHeap k p v -> KeyedHeap k p v
deleteMin q = optionOr q (map restOf (minView q))

restOf : (k, p, v, KeyedHeap k p v) -> KeyedHeap k p v
restOf (_, _, _, rest) = rest

{- | Every entry whose priority is at most `p`, in ascending priority, and the
   queue of the entries that remain.

   > fst (atMostView 2 (fromList [("a", 3, ()), ("b", 1, ()), ("c", 2, ())]))
   [("b", 1, ()), ("c", 2, ())]
   > entries (snd (atMostView 2 (fromList [("a", 3, ()), ("b", 1, ())])))
   [("a", 3, ())] -}
export
atMostView : (Ord k, Ord p) =>
  p ->
  KeyedHeap k p v ->
  (List (k, p, v), KeyedHeap k p v)
atMostView p (q@(KeyedHeap byKey _)) =
  optionOr ([], q) (map (top => splitAtMost p (fst top) q) (Map.getMax byKey))

-- Splits at `(p, top)`, where `top` is the greatest key: every entry at or
-- below priority `p` sorts at or before that pair, every other entry after.
splitAtMost : (Ord k, Ord p) =>
  p ->
  k ->
  KeyedHeap k p v ->
  (List (k, p, v), KeyedHeap k p v)
splitAtMost p top (KeyedHeap byKey byPrio) =
  let (below, at, above) = Map.split (p, top) byPrio
  let due = optionOr below (map (v => Map.insert (p, top) v below) at)
  let dueKeys = Map.foldRightWithKey (pk _ ks => snd pk :: ks) [] due
  (
    entries (KeyedHeap byKey due),
    KeyedHeap (Map.withoutKeys dueKeys byKey) above,
  )

-- # Instances

{- | `fold` and `toList` visit the values in ascending priority, and
   `foldRight` combines from the greatest priority down. `length` is `size`.

   > toList (fromList [("a", 2, 'x'), ("b", 1, 'y')])
   ['y', 'x']
   > fold (acc n => acc * 10 + n) 0 (fromList [("a", 2, 1), ("b", 1, 2)])
   21 -}
export impl Foldable (KeyedHeap k p) where
  fold f z (KeyedHeap _ byPrio) = fold f z byPrio
  foldRight f z (KeyedHeap _ byPrio) = foldRight f z byPrio
  foldUntil f z (KeyedHeap _ byPrio) = foldUntil f z byPrio
  toList (KeyedHeap _ byPrio) = Map.values byPrio
  isEmpty q = size q == 0
  length q = size q

{- | `map` changes every value and keeps each key and priority. It visits the
   values in ascending priority.

   > entries (map (n => n * 10) (fromList [("a", 2, 1), ("b", 1, 2)]))
   [("b", 1, 20), ("a", 2, 10)] -}
export impl Mappable (KeyedHeap k p) where
  map f (KeyedHeap byKey byPrio) = KeyedHeap byKey (map f byPrio)

{- | Two queues are equal when they hold equal entries, whatever order they
   were built in.

   > eq (fromList [("a", 1, ()), ("b", 2, ())]) (fromList [("b", 2, ()), ("a", 1, ())])
   True -}
export impl Eq (KeyedHeap k p v) requires Eq k, Eq p, Eq v where
  eq (KeyedHeap _ a) (KeyedHeap _ b) = a == b

{- | `debug` renders a queue as `fromList [(k, p, v), ...]` in ascending
   priority.

   > debug (fromList [("a", 2, 'x'), ("b", 1, 'y')])
   "fromList [(\"b\", 1, 'y'), (\"a\", 2, 'x')]" -}
export impl Debug (KeyedHeap k p v) requires Debug k, Debug p, Debug v where
  debug q = "fromList \{debug (entries q)}"

{- | `display` renders a queue as `fromList [(k, p, v), ...]` in ascending
   priority, each part in its own `display` form.

   > display (fromList [("a", 2, 'x'), ("b", 1, 'y')])
   "fromList [(b, 1, y), (a, 2, x)]" -}
export impl Display (KeyedHeap k p v) requires Display k, Display p, Display v where
  display q = "fromList \{display (entries q)}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DData Abstract "KeyedHeap" ("k" "p" "v") ((variant "KeyedHeap" (ConPos (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "p")) (TyApp (TyApp (TyCon "Map") (TyTuple (TyVar "p") (TyVar "k"))) (TyVar "v"))))) ())
(DTypeSig true "empty" (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))
(DFunDef false "empty" () (EApp (EApp (EVar "KeyedHeap") (EVar "Map.empty")) (EVar "Map.empty")))
(DTypeSig true "singleton" (TyFun (TyVar "k") (TyFun (TyVar "p") (TyFun (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))
(DFunDef false "singleton" ((PVar "k") (PVar "p") (PVar "v")) (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EVar "Map.singleton") (EVar "k")) (EVar "p"))) (EApp (EApp (EVar "Map.singleton") (ETuple (EVar "p") (EVar "k"))) (EVar "v"))))
(DTypeSig true "fromList" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))
(DFunDef false "fromList" ((PVar "xs")) (EApp (EApp (EApp (EVar "fold") (EVar "insertEntry")) (EVar "empty")) (EVar "xs")))
(DTypeSig false "insertEntry" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyFun (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))
(DFunDef false "insertEntry" ((PVar "q") (PTuple (PVar "k") (PVar "p") (PVar "v"))) (EApp (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q")))
(DTypeSig true "size" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyCon "Int")))
(DFunDef false "size" ((PCon "KeyedHeap" (PVar "byKey") PWild)) (EApp (EVar "Map.size") (EVar "byKey")))
(DTypeSig true "get" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "p") (TyVar "v")))))))
(DFunDef false "get" ((PVar "k") (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EVar "p") (EVar "v")))) (EApp (EApp (EVar "Map.get") (ETuple (EVar "p") (EVar "k"))) (EVar "byPrio"))))) (EApp (EApp (EVar "Map.get") (EVar "k")) (EVar "byKey"))))
(DTypeSig true "has" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "k") (PCon "KeyedHeap" (PVar "byKey") PWild)) (EApp (EApp (EVar "Map.has") (EVar "k")) (EVar "byKey")))
(DTypeSig true "getMin" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")))))
(DFunDef false "getMin" ((PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EVar "map") (EVar "entryOf")) (EApp (EVar "Map.getMin") (EVar "byPrio"))))
(DTypeSig false "entryOf" (TyFun (TyTuple (TyTuple (TyVar "p") (TyVar "k")) (TyVar "v")) (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))))
(DFunDef false "entryOf" ((PTuple (PTuple (PVar "p") (PVar "k")) (PVar "v"))) (ETuple (EVar "k") (EVar "p") (EVar "v")))
(DTypeSig false "consEntry" (TyFun (TyTuple (TyVar "p") (TyVar "k")) (TyFun (TyVar "v") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")))))))
(DFunDef false "consEntry" ((PTuple (PVar "p") (PVar "k")) (PVar "v") (PVar "rest")) (EBinOp "::" (ETuple (EVar "k") (EVar "p") (EVar "v")) (EVar "rest")))
(DTypeSig true "entries" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")))))
(DFunDef false "entries" ((PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EApp (EVar "Map.foldRightWithKey") (EVar "consEntry")) (EListLit)) (EVar "byPrio")))
(DTypeSig true "insert" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "k") (TyFun (TyVar "p") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))))
(DFunDef false "insert" ((PVar "k") (PVar "p") (PVar "v") (PVar "q")) (EMatch (EApp (EApp (EVar "delete") (EVar "k")) (EVar "q")) (arm (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio")) () (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EApp (EVar "Map.insert") (EVar "k")) (EVar "p")) (EVar "byKey"))) (EApp (EApp (EApp (EVar "Map.insert") (ETuple (EVar "p") (EVar "k"))) (EVar "v")) (EVar "byPrio"))))))
(DTypeSig true "insertIfLower" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "k") (TyFun (TyVar "p") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))))
(DFunDef false "insertIfLower" ((PVar "k") (PVar "p") (PVar "v") (PAs "q" (PCon "KeyedHeap" (PVar "byKey") PWild))) (EIf (EApp (EApp (EVar "optionOr") (EVar "True")) (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "p") (EVar "$sec$s")))) (EApp (EApp (EVar "Map.get") (EVar "k")) (EVar "byKey")))) (EApp (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q")) (EVar "q")))
(DTypeSig true "delete" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))
(DFunDef false "delete" ((PVar "k") (PAs "q" (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio")))) (EApp (EApp (EVar "optionOr") (EVar "q")) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EVar "Map.delete") (EVar "k")) (EVar "byKey"))) (EApp (EApp (EVar "Map.delete") (ETuple (EVar "p") (EVar "k"))) (EVar "byPrio"))))) (EApp (EApp (EVar "Map.get") (EVar "k")) (EVar "byKey")))))
(DTypeSig true "alter" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyFun (TyApp (TyCon "Option") (TyTuple (TyVar "p") (TyVar "v"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyTuple (TyVar "p") (TyVar "v"))))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))))
(DFunDef false "alter" ((PVar "f") (PVar "k") (PVar "q")) (EMatch (EApp (EVar "f") (EApp (EApp (EVar "get") (EVar "k")) (EVar "q"))) (arm (PCon "Some" (PTuple (PVar "p") (PVar "v"))) () (EApp (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q"))) (arm (PCon "None") () (EApp (EApp (EVar "delete") (EVar "k")) (EVar "q")))))
(DTypeSig true "minView" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))))
(DFunDef false "minView" ((PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio"))) (EApp (EApp (EVar "map") (EApp (EVar "viewWith") (EVar "byKey"))) (EApp (EVar "Map.minView") (EVar "byPrio"))))
(DTypeSig false "viewWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "p")) (TyFun (TyTuple (TyTuple (TyVar "p") (TyVar "k")) (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyTuple (TyVar "p") (TyVar "k"))) (TyVar "v"))) (TyTuple (TyVar "k") (TyVar "p") (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))))
(DFunDef false "viewWith" ((PVar "byKey") (PTuple (PTuple (PVar "p") (PVar "k")) (PVar "v") (PVar "rest"))) (ETuple (EVar "k") (EVar "p") (EVar "v") (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EVar "Map.delete") (EVar "k")) (EVar "byKey"))) (EVar "rest"))))
(DTypeSig true "deleteMin" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))
(DFunDef false "deleteMin" ((PVar "q")) (EApp (EApp (EVar "optionOr") (EVar "q")) (EApp (EApp (EVar "map") (EVar "restOf")) (EApp (EVar "minView") (EVar "q")))))
(DTypeSig false "restOf" (TyFun (TyTuple (TyVar "k") (TyVar "p") (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))
(DFunDef false "restOf" ((PTuple PWild PWild PWild (PVar "rest"))) (EVar "rest"))
(DTypeSig true "atMostView" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "p") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))))
(DFunDef false "atMostView" ((PVar "p") (PAs "q" (PCon "KeyedHeap" (PVar "byKey") PWild))) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EVar "q"))) (EApp (EApp (EVar "map") (ELam ((PVar "top")) (EApp (EApp (EApp (EVar "splitAtMost") (EVar "p")) (EApp (EVar "fst") (EVar "top"))) (EVar "q")))) (EApp (EVar "Map.getMax") (EVar "byKey")))))
(DTypeSig false "splitAtMost" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "p") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))))
(DFunDef false "splitAtMost" ((PVar "p") (PVar "top") (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio"))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "at") (PVar "above")) (EApp (EApp (EVar "Map.split") (ETuple (EVar "p") (EVar "top"))) (EVar "byPrio"))) (DoLet false false (PVar "due") (EApp (EApp (EVar "optionOr") (EVar "below")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "Map.insert") (ETuple (EVar "p") (EVar "top"))) (EVar "v")) (EVar "below")))) (EVar "at")))) (DoLet false false (PVar "dueKeys") (EApp (EApp (EApp (EVar "Map.foldRightWithKey") (ELam ((PVar "pk") PWild (PVar "ks")) (EBinOp "::" (EApp (EVar "snd") (EVar "pk")) (EVar "ks")))) (EListLit)) (EVar "due"))) (DoExpr (ETuple (EApp (EVar "entries") (EApp (EApp (EVar "KeyedHeap") (EVar "byKey")) (EVar "due"))) (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EVar "Map.withoutKeys") (EVar "dueKeys")) (EVar "byKey"))) (EVar "above"))))))
(DImpl true "Foldable" ((TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p"))) () ((im "fold" ((PVar "f") (PVar "z") (PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EApp (EVar "fold") (EVar "f")) (EVar "z")) (EVar "byPrio"))) (im "foldRight" ((PVar "f") (PVar "z") (PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EApp (EVar "foldRight") (EVar "f")) (EVar "z")) (EVar "byPrio"))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EApp (EVar "foldUntil") (EVar "f")) (EVar "z")) (EVar "byPrio"))) (im "toList" ((PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EVar "Map.values") (EVar "byPrio"))) (im "isEmpty" ((PVar "q")) (EBinOp "==" (EApp (EVar "size") (EVar "q")) (ELit (LInt 0)))) (im "length" ((PVar "q")) (EApp (EVar "size") (EVar "q")))))
(DImpl true "Mappable" ((TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p"))) () ((im "map" ((PVar "f") (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio"))) (EApp (EApp (EVar "KeyedHeap") (EVar "byKey")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "byPrio"))))))
(DImpl true "Eq" ((TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) ((req "Eq" ((TyVar "k"))) (req "Eq" ((TyVar "p"))) (req "Eq" ((TyVar "v")))) ((im "eq" ((PCon "KeyedHeap" PWild (PVar "a")) (PCon "KeyedHeap" PWild (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DImpl true "Debug" ((TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) ((req "Debug" ((TyVar "k"))) (req "Debug" ((TyVar "p"))) (req "Debug" ((TyVar "v")))) ((im "debug" ((PVar "q")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "entries") (EVar "q"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) ((req "Display" ((TyVar "k"))) (req "Display" ((TyVar "p"))) (req "Display" ((TyVar "v")))) ((im "display" ((PVar "q")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EVar "display") (EApp (EVar "entries") (EVar "q"))))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DData Abstract "KeyedHeap" ("k" "p" "v") ((variant "KeyedHeap" (ConPos (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "p")) (TyApp (TyApp (TyCon "Map") (TyTuple (TyVar "p") (TyVar "k"))) (TyVar "v"))))) ())
(DTypeSig true "empty#shadow" (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))
(DFunDef false "empty#shadow" () (EApp (EApp (EVar "KeyedHeap") (EVar "Map.empty")) (EVar "Map.empty")))
(DTypeSig true "singleton" (TyFun (TyVar "k") (TyFun (TyVar "p") (TyFun (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))
(DFunDef false "singleton" ((PVar "k") (PVar "p") (PVar "v")) (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EVar "Map.singleton") (EVar "k")) (EVar "p"))) (EApp (EApp (EVar "Map.singleton") (ETuple (EVar "p") (EVar "k"))) (EVar "v"))))
(DTypeSig true "fromList" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))
(DFunDef false "fromList" ((PVar "xs")) (EApp (EApp (EApp (EMethodRef "fold") (EDictApp "insertEntry")) (EVar "empty#shadow")) (EVar "xs")))
(DTypeSig false "insertEntry" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyFun (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))
(DFunDef false "insertEntry" ((PVar "q") (PTuple (PVar "k") (PVar "p") (PVar "v"))) (EApp (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q")))
(DTypeSig true "size" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyCon "Int")))
(DFunDef false "size" ((PCon "KeyedHeap" (PVar "byKey") PWild)) (EApp (EVar "Map.size") (EVar "byKey")))
(DTypeSig true "get" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "p") (TyVar "v")))))))
(DFunDef false "get" ((PVar "k") (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EVar "p") (EVar "v")))) (EApp (EApp (EVar "Map.get") (ETuple (EVar "p") (EVar "k"))) (EVar "byPrio"))))) (EApp (EApp (EVar "Map.get") (EVar "k")) (EVar "byKey"))))
(DTypeSig true "has" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyCon "Bool")))))
(DFunDef false "has" ((PVar "k") (PCon "KeyedHeap" (PVar "byKey") PWild)) (EApp (EApp (EVar "Map.has") (EVar "k")) (EVar "byKey")))
(DTypeSig true "getMin" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")))))
(DFunDef false "getMin" ((PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EMethodRef "map") (EVar "entryOf")) (EApp (EVar "Map.getMin") (EVar "byPrio"))))
(DTypeSig false "entryOf" (TyFun (TyTuple (TyTuple (TyVar "p") (TyVar "k")) (TyVar "v")) (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))))
(DFunDef false "entryOf" ((PTuple (PTuple (PVar "p") (PVar "k")) (PVar "v"))) (ETuple (EVar "k") (EVar "p") (EVar "v")))
(DTypeSig false "consEntry" (TyFun (TyTuple (TyVar "p") (TyVar "k")) (TyFun (TyVar "v") (TyFun (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")))))))
(DFunDef false "consEntry" ((PTuple (PVar "p") (PVar "k")) (PVar "v") (PVar "rest")) (EBinOp "::" (ETuple (EVar "k") (EVar "p") (EVar "v")) (EVar "rest")))
(DTypeSig true "entries" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")))))
(DFunDef false "entries" ((PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EApp (EVar "Map.foldRightWithKey") (EVar "consEntry")) (EListLit)) (EVar "byPrio")))
(DTypeSig true "insert" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "k") (TyFun (TyVar "p") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))))
(DFunDef false "insert" ((PVar "k") (PVar "p") (PVar "v") (PVar "q")) (EMatch (EApp (EApp (EDictApp "delete") (EVar "k")) (EVar "q")) (arm (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio")) () (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EApp (EVar "Map.insert") (EVar "k")) (EVar "p")) (EVar "byKey"))) (EApp (EApp (EApp (EVar "Map.insert") (ETuple (EVar "p") (EVar "k"))) (EVar "v")) (EVar "byPrio"))))))
(DTypeSig true "insertIfLower" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "k") (TyFun (TyVar "p") (TyFun (TyVar "v") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))))
(DFunDef false "insertIfLower" ((PVar "k") (PVar "p") (PVar "v") (PAs "q" (PCon "KeyedHeap" (PVar "byKey") PWild))) (EIf (EApp (EApp (EVar "optionOr") (EVar "True")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "p") (EVar "$sec$s")))) (EApp (EApp (EVar "Map.get") (EVar "k")) (EVar "byKey")))) (EApp (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q")) (EVar "q")))
(DTypeSig true "delete" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))
(DFunDef false "delete" ((PVar "k") (PAs "q" (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio")))) (EApp (EApp (EVar "optionOr") (EVar "q")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EVar "Map.delete") (EVar "k")) (EVar "byKey"))) (EApp (EApp (EVar "Map.delete") (ETuple (EVar "p") (EVar "k"))) (EVar "byPrio"))))) (EApp (EApp (EVar "Map.get") (EVar "k")) (EVar "byKey")))))
(DTypeSig true "alter" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyFun (TyApp (TyCon "Option") (TyTuple (TyVar "p") (TyVar "v"))) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyTuple (TyVar "p") (TyVar "v"))))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyEffect () (Some "e") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))))
(DFunDef false "alter" ((PVar "f") (PVar "k") (PVar "q")) (EMatch (EApp (EVar "f") (EApp (EApp (EDictApp "get") (EVar "k")) (EVar "q"))) (arm (PCon "Some" (PTuple (PVar "p") (PVar "v"))) () (EApp (EApp (EApp (EApp (EDictApp "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q"))) (arm (PCon "None") () (EApp (EApp (EDictApp "delete") (EVar "k")) (EVar "q")))))
(DTypeSig true "minView" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyCon "Option") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))))
(DFunDef false "minView" ((PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio"))) (EApp (EApp (EMethodRef "map") (EApp (EDictApp "viewWith") (EVar "byKey"))) (EApp (EVar "Map.minView") (EVar "byPrio"))))
(DTypeSig false "viewWith" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyVar "p")) (TyFun (TyTuple (TyTuple (TyVar "p") (TyVar "k")) (TyVar "v") (TyApp (TyApp (TyCon "Map") (TyTuple (TyVar "p") (TyVar "k"))) (TyVar "v"))) (TyTuple (TyVar "k") (TyVar "p") (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))))
(DFunDef false "viewWith" ((PVar "byKey") (PTuple (PTuple (PVar "p") (PVar "k")) (PVar "v") (PVar "rest"))) (ETuple (EVar "k") (EVar "p") (EVar "v") (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EVar "Map.delete") (EVar "k")) (EVar "byKey"))) (EVar "rest"))))
(DTypeSig true "deleteMin" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))
(DFunDef false "deleteMin" ((PVar "q")) (EApp (EApp (EVar "optionOr") (EVar "q")) (EApp (EApp (EMethodRef "map") (EVar "restOf")) (EApp (EDictApp "minView") (EVar "q")))))
(DTypeSig false "restOf" (TyFun (TyTuple (TyVar "k") (TyVar "p") (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))
(DFunDef false "restOf" ((PTuple PWild PWild PWild (PVar "rest"))) (EVar "rest"))
(DTypeSig true "atMostView" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "p") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))))
(DFunDef false "atMostView" ((PVar "p") (PAs "q" (PCon "KeyedHeap" (PVar "byKey") PWild))) (EApp (EApp (EVar "optionOr") (ETuple (EListLit) (EVar "q"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "top")) (EApp (EApp (EApp (EDictApp "splitAtMost") (EVar "p")) (EApp (EVar "fst") (EVar "top"))) (EVar "q")))) (EApp (EVar "Map.getMax") (EVar "byKey")))))
(DTypeSig false "splitAtMost" (TyConstrained ((cstr "Ord" (TyVar "k")) (cstr "Ord" (TyVar "p"))) (TyFun (TyVar "p") (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")) (TyTuple (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyVar "p") (TyVar "v"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))))))))
(DFunDef false "splitAtMost" ((PVar "p") (PVar "top") (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio"))) (EBlock (DoLet false false (PTuple (PVar "below") (PVar "at") (PVar "above")) (EApp (EApp (EVar "Map.split") (ETuple (EVar "p") (EVar "top"))) (EVar "byPrio"))) (DoLet false false (PVar "due") (EApp (EApp (EVar "optionOr") (EVar "below")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "Map.insert") (ETuple (EVar "p") (EVar "top"))) (EVar "v")) (EVar "below")))) (EVar "at")))) (DoLet false false (PVar "dueKeys") (EApp (EApp (EApp (EVar "Map.foldRightWithKey") (ELam ((PVar "pk") PWild (PVar "ks")) (EBinOp "::" (EApp (EVar "snd") (EVar "pk")) (EVar "ks")))) (EListLit)) (EVar "due"))) (DoExpr (ETuple (EApp (EVar "entries") (EApp (EApp (EVar "KeyedHeap") (EVar "byKey")) (EVar "due"))) (EApp (EApp (EVar "KeyedHeap") (EApp (EApp (EVar "Map.withoutKeys") (EVar "dueKeys")) (EVar "byKey"))) (EVar "above"))))))
(DImpl true "Foldable" ((TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p"))) () ((im "fold" ((PVar "f") (PVar "z") (PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "f")) (EVar "z")) (EVar "byPrio"))) (im "foldRight" ((PVar "f") (PVar "z") (PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "f")) (EVar "z")) (EVar "byPrio"))) (im "foldUntil" ((PVar "f") (PVar "z") (PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EApp (EApp (EMethodRef "foldUntil") (EVar "f")) (EVar "z")) (EVar "byPrio"))) (im "toList" ((PCon "KeyedHeap" PWild (PVar "byPrio"))) (EApp (EVar "Map.values") (EVar "byPrio"))) (im "isEmpty" ((PVar "q")) (EBinOp "==" (EApp (EVar "size") (EVar "q")) (ELit (LInt 0)))) (im "length" ((PVar "q")) (EApp (EVar "size") (EVar "q")))))
(DImpl true "Mappable" ((TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p"))) () ((im "map" ((PVar "f") (PCon "KeyedHeap" (PVar "byKey") (PVar "byPrio"))) (EApp (EApp (EVar "KeyedHeap") (EVar "byKey")) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "byPrio"))))))
(DImpl true "Eq" ((TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) ((req "Eq" ((TyVar "k"))) (req "Eq" ((TyVar "p"))) (req "Eq" ((TyVar "v")))) ((im "eq" ((PCon "KeyedHeap" PWild (PVar "a")) (PCon "KeyedHeap" PWild (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))))
(DImpl true "Debug" ((TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) ((req "Debug" ((TyVar "k"))) (req "Debug" ((TyVar "p"))) (req "Debug" ((TyVar "v")))) ((im "debug" ((PVar "q")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "entries") (EVar "q"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) ((req "Display" ((TyVar "k"))) (req "Display" ((TyVar "p"))) (req "Display" ((TyVar "v")))) ((im "display" ((PVar "q")) (EBinOp "++" (EBinOp "++" (ELit (LString "fromList ")) (EApp (EVar "$core.display") (EApp (EMethodRef "display") (EApp (EVar "entries") (EVar "q"))))) (ELit (LString ""))))))
