# META
source_lines=332
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/keyed_heap.mdk`.
--
-- The fixed cases state each answer as worked out by hand. The properties
-- run generated sequences of inserts and deletes against a reference
-- reading: an association list of (key, priority, value) triples, one per
-- key, whose entries in queue order are the triples sorted by priority and
-- then key. The last rows run 20,000 entries, which keeps the evaluator's
-- call depth in bounds only when no walk recurses once per entry.

import keyed_heap.{
  KeyedHeap, alter, atMostView, delete, deleteMin, empty, entries, fromList,
  get, getMin, has, insert, insertIfLower, minView, singleton, size
}
import list.{lookup, sort, unfold}
import map.{Map}
import test.{
  expectAll, expectEqual, expectFalse, expectNone, expectNotEqual, expectTrue
}

-- # The reference reading

-- The entries popped one at a time, in the order popped.
drain : KeyedHeap Int Int Int -> List (Int, Int, Int)
drain q = unfold popEntry q

popEntry : KeyedHeap Int Int Int ->
  Option ((Int, Int, Int), KeyedHeap Int Int Int)
popEntry q = map splitView (minView q)

splitView : (k, p, v, KeyedHeap k p v) -> ((k, p, v), KeyedHeap k p v)
splitView (k, p, v, rest) = ((k, p, v), rest)

-- One step of a generated sequence: a pair whose second number is a
-- multiple of 5 deletes the key, any other inserts it. Keys run 0 to 5 and
-- priorities 0 to 3, so replacements and ties are common.
data Step = Put Int Int Int | Drop Int

stepOf : (Int, Int) -> Step
stepOf (a, b) =
  let k = (a % 6 + 6) % 6
  if b % 5 == 0 then Drop k else Put k ((b % 4 + 4) % 4) (a + b)

applyStep : KeyedHeap Int Int Int -> Step -> KeyedHeap Int Int Int
applyStep q (Put k p v) = insert k p v q
applyStep q (Drop k) = delete k q

-- The model: an association list with at most one triple per key.
modelStep : List (Int, Int, Int) -> Step -> List (Int, Int, Int)
modelStep m (Put k p v) = (k, p, v) :: without k m
modelStep m (Drop k) = without k m

without : Int -> List (Int, Int, Int) -> List (Int, Int, Int)
without k m = filter (t => keyOf t /= k) m

keyOf : (Int, Int, Int) -> Int
keyOf (k, _, _) = k

-- The model's triples in queue order: by priority, then by key.
modelEntries : List (Int, Int, Int) -> List (Int, Int, Int)
modelEntries m = map fromPKV (sort (map toPKV m))

toPKV : (Int, Int, Int) -> (Int, Int, Int)
toPKV (k, p, v) = (p, k, v)

fromPKV : (Int, Int, Int) -> (Int, Int, Int)
fromPKV (p, k, v) = (k, p, v)

modelGet : Int -> List (Int, Int, Int) -> Option (Int, Int)
modelGet k m =
  lookup
    k
    (map
      (t => match t
        (k2, p, v) => (k2, (p, v)))
      m)

queueOf : List (Int, Int) -> KeyedHeap Int Int Int
queueOf ps = fold applyStep (empty : KeyedHeap Int Int Int) (map stepOf ps)

modelOf : List (Int, Int) -> List (Int, Int, Int)
modelOf ps = fold modelStep [] (map stepOf ps)

-- # Fixed cases

test "the empty queue has no entries" =
  let q : KeyedHeap Int Int Int = empty
  expectAll [
    expectEqual 0 (size q),
    expectEqual [] (entries q),
    expectNone (getMin q),
    expectNone (minView q),
    expectEqual q (deleteMin q),
    expectEqual ([], q) (atMostView 5 q),
    expectNone (get 1 q),
    expectFalse (has 1 q),
    expectEqual q (delete 1 q),
  ]

test "a queue of one entry" =
  let q = singleton "a" 3 'x'
  expectAll [
    expectEqual 1 (size q),
    expectEqual [("a", 3, 'x')] (entries q),
    expectEqual (Some ("a", 3, 'x')) (getMin q),
    expectEqual (Some (3, 'x')) (get "a" q),
    expectTrue (has "a" q),
    expectEqual (empty : KeyedHeap String Int Char) (deleteMin q),
  ]

test "fromList keeps the last entry for a key" =
  let q = fromList [(1, 5, "a"), (2, 3, "b"), (1, 1, "c"), (2, 9, "d")]
  expectAll [
    expectEqual 2 (size q),
    expectEqual [(1, 1, "c"), (2, 9, "d")] (entries q),
  ]

test "insert replaces a key's priority and value" =
  let q = insert "b" 0 "new" (fromList [("a", 1, "x"), ("b", 2, "y")])
  expectAll [
    expectEqual [("b", 0, "new"), ("a", 1, "x")] (entries q),
    expectEqual 2 (size q),
    expectEqual (Some (0, "new")) (get "b" q),
  ]

test "insertIfLower replaces only a strictly higher priority" =
  let q = fromList [("a", 4, "old")]
  expectAll [
    expectEqual [("a", 2, "new")] (entries (insertIfLower "a" 2 "new" q)),
    expectEqual [("a", 4, "old")] (entries (insertIfLower "a" 4 "new" q)),
    expectEqual [("a", 4, "old")] (entries (insertIfLower "a" 6 "new" q)),
    expectEqual
      [("a", 4, "old"), ("b", 9, "new")]
      (entries (insertIfLower "b" 9 "new" q)),
  ]

test "equal priorities come out smallest key first" =
  let q = fromList [("c", 1, ()), ("a", 1, ()), ("d", 0, ()), ("b", 1, ())]
  expectAll [
    expectEqual
      [("d", 0, ()), ("a", 1, ()), ("b", 1, ()), ("c", 1, ())]
      (entries q),
    expectEqual (Some ("d", 0, ())) (getMin q),
    expectEqual (Some ("a", 1, ())) (getMin (deleteMin q)),
  ]

test "delete removes a key and leaves an absent key alone" =
  let q = fromList [(1, 10, 'a'), (2, 20, 'b')]
  expectAll [
    expectEqual [(2, 20, 'b')] (entries (delete 1 q)),
    expectFalse (has 1 (delete 1 q)),
    expectEqual q (delete 3 q),
    expectEqual 2 (size (delete 3 q)),
  ]

test "alter inserts, changes and removes one key" =
  let q = fromList [("a", 1, 10), ("b", 2, 20)]
  expectAll [
    expectEqual
      [("c", 0, 30), ("a", 1, 10), ("b", 2, 20)]
      (entries (alter (_ => Some (0, 30)) "c" q)),
    expectEqual
      [("b", 2, 20), ("a", 5, 11)]
      (entries (alter (map (pv => (fst pv + 4, snd pv + 1))) "a" q)),
    expectEqual [("a", 1, 10)] (entries (alter (_ => None) "b" q)),
    expectEqual q (alter (_ => None) "z" q),
    expectEqual q (alter (pv => pv) "z" q),
    expectEqual
      (Some (2, 21))
      (get "b" (alter (map (pv => (fst pv, snd pv + 1))) "b" q)),
    expectEqual
      (Some (7, 0))
      (get "z" (alter (old => if old == None then Some (7, 0) else old) "z" q)),
  ]

test "atMostView takes the entries at or below a priority" =
  let q = fromList [("a", 2, ()), ("b", 1, ()), ("c", 3, ()), ("d", 2, ())]
  let below = atMostView 0 q
  let at = atMostView 2 q
  let above = atMostView 3 q
  expectAll [
    expectEqual [] (fst below),
    expectEqual q (snd below),
    expectEqual [("b", 1, ()), ("a", 2, ()), ("d", 2, ())] (fst at),
    expectEqual [("c", 3, ())] (entries (snd at)),
    expectEqual 1 (size (snd at)),
    expectFalse (has "a" (snd at)),
    expectEqual (entries q) (fst above),
    expectEqual 0 (size (snd above)),
    expectEqual [("b", 1, ())] (fst (atMostView 1 q)),
  ]

test "minView drains in ascending priority, then key" =
  let q = fromList [(3, 2, 30), (1, 2, 10), (2, 0, 20), (4, 1, 40)]
  expectAll [
    expectEqual [(2, 0, 20), (4, 1, 40), (1, 2, 10), (3, 2, 30)] (drain q),
    expectEqual
      (Some 3)
      (map
        (t => match t
          (_, _, _, rest) => size rest)
        (minView q)),
  ]

test "changing a queue leaves the original alone" =
  let q = fromList [(1, 1, 'a'), (2, 2, 'b')]
  let changed = deleteMin (insert 1 9 'z' (delete 2 q))
  expectAll [
    expectEqual [(1, 1, 'a'), (2, 2, 'b')] (entries q),
    expectEqual [] (entries changed),
  ]

test "Foldable and Mappable visit the values in ascending priority" =
  let q = fromList [("x", 3, 1), ("y", 1, 2), ("z", 2, 3)]
  expectAll [
    expectEqual [2, 3, 1] (toList q),
    expectEqual 231 (fold (acc v => acc * 10 + v) 0 q),
    expectEqual 132 (foldRight (v acc => acc * 10 + v) 0 q),
    expectEqual 3 (length q),
    expectFalse (isEmpty q),
    expectTrue (isEmpty (empty : KeyedHeap Int Int Int)),
    expectEqual
      [("y", 1, 20), ("z", 2, 30), ("x", 3, 10)]
      (entries (map (* 10) q)),
    expectEqual
      23
      (foldUntil
        (acc v => if v == 1 then Break acc else Continue (acc * 10 + v))
        0
        q),
  ]

test "equality compares entries, not how a queue was built" =
  let a = fromList [(1, 1, 'a'), (2, 2, 'b')]
  expectAll [
    expectEqual a (insert 1 1 'a' (singleton 2 2 'b')),
    expectEqual a (delete 3 (insert 3 0 'c' a)),
    expectNotEqual a (insert 1 5 'a' a),
    expectNotEqual a (insert 1 1 'z' a),
    expectNotEqual a (delete 2 a),
  ]

test "debug and display render fromList in ascending priority" =
  let q : KeyedHeap String Int String = fromList [("b", 2, "y"), ("a", 1, "x")]
  expectAll [
    expectEqual "fromList [(\"a\", 1, \"x\"), (\"b\", 2, \"y\")]" (debug q),
    expectEqual "fromList [(a, 1, x), (b, 2, y)]" (display q),
    expectEqual "fromList []" (debug (empty : KeyedHeap Int Int Int)),
  ]

-- # Shortest paths

-- The six-node graph: each node's edges as (target, weight).
roads : String -> List (String, Int)
roads "a" = [("b", 7), ("c", 9), ("f", 14)]
roads "b" = [("c", 10), ("d", 15)]
roads "c" = [("d", 11), ("f", 2)]
roads "d" = [("e", 6)]
roads "f" = [("e", 9)]
roads _ = []

-- Dijkstra: settle the nearest node, then lower each unsettled neighbour.
dijkstra : Map String Int -> KeyedHeap String Int Unit -> Map String Int
dijkstra done q = match minView q
  None => done
  Some (n, d, _, rest) =>
    let settled = Map.insert n d done
    dijkstra settled (fold (relax settled d) rest (roads n))

relax : Map String Int ->
  Int ->
  KeyedHeap String Int Unit ->
  (String, Int) ->
  KeyedHeap String Int Unit
relax settled d q (m, w) =
  if Map.has m settled then q else insertIfLower m (d + w) () q

test "Dijkstra on a six-node graph" =
  expectEqual
    [("a", 0), ("b", 7), ("c", 9), ("d", 20), ("e", 20), ("f", 11)]
    (Map.entries (dijkstra Map.empty (singleton "a" 0 ())))

-- # Against the reference

prop "inserts and deletes give the model's entries" (ps : List (Int, Int)) =
  entries (queueOf ps) == modelEntries (modelOf ps)

prop "size is the number of distinct keys" (ps : List (Int, Int)) =
  size (queueOf ps) == length (modelOf ps)

prop "get agrees with the model" (ps : List (Int, Int)) (k : Int) =
  let key = (k % 6 + 6) % 6
  get key (queueOf ps) == modelGet key (modelOf ps)

prop "draining gives the sorted entries" (ps : List (Int, Int)) =
  drain (queueOf ps) == modelEntries (modelOf ps)

prop "fromList agrees with inserting in order" (ts : List (Int, Int, Int)) =
  fromList ts
    == fold
      (q t => match t
        (k, p, v) => insert k p v q)
      (empty : KeyedHeap Int Int Int)
      ts

prop "atMostView splits the entries at a priority" (ps : List (Int, Int)) (p : Int) =
  let cut = (p % 5 + 5) % 5
  let model = modelEntries (modelOf ps)
  let (due, rest) = atMostView cut (queueOf ps)
  due == filter (t => priorityOf t <= cut) model
    && entries rest == filter (t => priorityOf t > cut) model
    && size rest == length (entries rest)

priorityOf : (Int, Int, Int) -> Int
priorityOf (_, p, _) = p

-- # Size

-- Drains `q`, counting entries and checking each comes after the one before.
drainCount : Int -> (Int, Int) -> Bool -> KeyedHeap Int Int Int -> (Int, Bool)
drainCount n last ok q = match minView q
  None => (n, ok)
  Some (k, p, _, rest) => drainCount (n + 1) (p, k) (ok && last < (p, k)) rest

-- 20,000 entries, priorities repeating every 1,000.
bigQueue : KeyedHeap Int Int Int
bigQueue = fromList (map (i => (i, i * 7919 % 1000, i)) [1..=20000])

test "20,000 entries build and drain in order" = expectAll [
  expectEqual 20000 (size bigQueue),
  expectEqual (20000, True) (drainCount 0 (-1, -1) True bigQueue),
  expectEqual 20 (length (fst (atMostView 0 bigQueue))),
]
# DESUGAR
(DUse false (UseGroup ("keyed_heap") ((mem "KeyedHeap" false) (mem "alter" false) (mem "atMostView" false) (mem "delete" false) (mem "deleteMin" false) (mem "empty" false) (mem "entries" false) (mem "fromList" false) (mem "get" false) (mem "getMin" false) (mem "has" false) (mem "insert" false) (mem "insertIfLower" false) (mem "minView" false) (mem "singleton" false) (mem "size" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "sort" false) (mem "unfold" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTypeSig false "drain" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "drain" ((PVar "q")) (EApp (EApp (EVar "unfold") (EVar "popEntry")) (EVar "q")))
(DTypeSig false "popEntry" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "popEntry" ((PVar "q")) (EApp (EApp (EVar "map") (EVar "splitView")) (EApp (EVar "minView") (EVar "q"))))
(DTypeSig false "splitView" (TyFun (TyTuple (TyVar "k") (TyVar "p") (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) (TyTuple (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))
(DFunDef false "splitView" ((PTuple (PVar "k") (PVar "p") (PVar "v") (PVar "rest"))) (ETuple (ETuple (EVar "k") (EVar "p") (EVar "v")) (EVar "rest")))
(DData Private "Step" () ((variant "Put" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "Drop" (ConPos (TyCon "Int")))) ())
(DTypeSig false "stepOf" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Step")))
(DFunDef false "stepOf" ((PTuple (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "a") (ELit (LInt 6))) (ELit (LInt 6))) (ELit (LInt 6)))) (DoExpr (EIf (EBinOp "==" (EBinOp "%" (EVar "b") (ELit (LInt 5))) (ELit (LInt 0))) (EApp (EVar "Drop") (EVar "k")) (EApp (EApp (EApp (EVar "Put") (EVar "k")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "b") (ELit (LInt 4))) (ELit (LInt 4))) (ELit (LInt 4)))) (EBinOp "+" (EVar "a") (EVar "b")))))))
(DTypeSig false "applyStep" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Step") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "applyStep" ((PVar "q") (PCon "Put" (PVar "k") (PVar "p") (PVar "v"))) (EApp (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q")))
(DFunDef false "applyStep" ((PVar "q") (PCon "Drop" (PVar "k"))) (EApp (EApp (EVar "delete") (EVar "k")) (EVar "q")))
(DTypeSig false "modelStep" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Step") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "modelStep" ((PVar "m") (PCon "Put" (PVar "k") (PVar "p") (PVar "v"))) (EBinOp "::" (ETuple (EVar "k") (EVar "p") (EVar "v")) (EApp (EApp (EVar "without") (EVar "k")) (EVar "m"))))
(DFunDef false "modelStep" ((PVar "m") (PCon "Drop" (PVar "k"))) (EApp (EApp (EVar "without") (EVar "k")) (EVar "m")))
(DTypeSig false "without" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "without" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "/=" (EApp (EVar "keyOf") (EVar "t")) (EVar "k")))) (EVar "m")))
(DTypeSig false "keyOf" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "keyOf" ((PTuple (PVar "k") PWild PWild)) (EVar "k"))
(DTypeSig false "modelEntries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "modelEntries" ((PVar "m")) (EApp (EApp (EVar "map") (EVar "fromPKV")) (EApp (EVar "sort") (EApp (EApp (EVar "map") (EVar "toPKV")) (EVar "m")))))
(DTypeSig false "toPKV" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "toPKV" ((PTuple (PVar "k") (PVar "p") (PVar "v"))) (ETuple (EVar "p") (EVar "k") (EVar "v")))
(DTypeSig false "fromPKV" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "fromPKV" ((PTuple (PVar "p") (PVar "k") (PVar "v"))) (ETuple (EVar "k") (EVar "p") (EVar "v")))
(DTypeSig false "modelGet" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "modelGet" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "lookup") (EVar "k")) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PTuple (PVar "k2") (PVar "p") (PVar "v")) () (ETuple (EVar "k2") (ETuple (EVar "p") (EVar "v"))))))) (EVar "m"))))
(DTypeSig false "queueOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "queueOf" ((PVar "ps")) (EApp (EApp (EApp (EVar "fold") (EVar "applyStep")) (EAnnot (EVar "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))) (EApp (EApp (EVar "map") (EVar "stepOf")) (EVar "ps"))))
(DTypeSig false "modelOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "modelOf" ((PVar "ps")) (EApp (EApp (EApp (EVar "fold") (EVar "modelStep")) (EListLit)) (EApp (EApp (EVar "map") (EVar "stepOf")) (EVar "ps"))))
(DTest false "the empty queue has no entries" (EBlock (DoLet false false (PVar "q") (EAnnot (EVar "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EVar "q"))) (EApp (EVar "expectNone") (EApp (EVar "getMin") (EVar "q"))) (EApp (EVar "expectNone") (EApp (EVar "minView") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EVar "deleteMin") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "q"))) (EApp (EApp (EVar "atMostView") (ELit (LInt 5))) (EVar "q"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "get") (ELit (LInt 1))) (EVar "q"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "has") (ELit (LInt 1))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EApp (EVar "delete") (ELit (LInt 1))) (EVar "q"))))))))
(DTest false "a queue of one entry" (EBlock (DoLet false false (PVar "q") (EApp (EApp (EApp (EVar "singleton") (ELit (LString "a"))) (ELit (LInt 3))) (ELit (LChar "x")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "size") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 3)) (ELit (LChar "x"))))) (EApp (EVar "entries") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LString "a")) (ELit (LInt 3)) (ELit (LChar "x"))))) (EApp (EVar "getMin") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LChar "x"))))) (EApp (EApp (EVar "get") (ELit (LString "a"))) (EVar "q"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "has") (ELit (LString "a"))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EAnnot (EVar "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "Char")))) (EApp (EVar "deleteMin") (EVar "q"))))))))
(DTest false "fromList keeps the last entry for a key" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LString "c"))) (ETuple (ELit (LInt 2)) (ELit (LInt 9)) (ELit (LString "d")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "size") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LString "c"))) (ETuple (ELit (LInt 2)) (ELit (LInt 9)) (ELit (LString "d"))))) (EApp (EVar "entries") (EVar "q"))))))))
(DTest false "insert replaces a key's priority and value" (EBlock (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LString "b"))) (ELit (LInt 0))) (ELit (LString "new"))) (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LString "y"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 0)) (ELit (LString "new"))) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LString "x"))))) (EApp (EVar "entries") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "size") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LString "new"))))) (EApp (EApp (EVar "get") (ELit (LString "b"))) (EVar "q"))))))))
(DTest false "insertIfLower replaces only a strictly higher priority" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 4)) (ELit (LString "old")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 2)) (ELit (LString "new"))))) (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (ELit (LString "a"))) (ELit (LInt 2))) (ELit (LString "new"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 4)) (ELit (LString "old"))))) (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (ELit (LString "a"))) (ELit (LInt 4))) (ELit (LString "new"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 4)) (ELit (LString "old"))))) (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (ELit (LString "a"))) (ELit (LInt 6))) (ELit (LString "new"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 4)) (ELit (LString "old"))) (ETuple (ELit (LString "b")) (ELit (LInt 9)) (ELit (LString "new"))))) (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (ELit (LString "b"))) (ELit (LInt 9))) (ELit (LString "new"))) (EVar "q")))))))))
(DTest false "equal priorities come out smallest key first" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "d")) (ELit (LInt 0)) (ELit LUnit)) (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "d")) (ELit (LInt 0)) (ELit LUnit)) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "c")) (ELit (LInt 1)) (ELit LUnit)))) (EApp (EVar "entries") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LString "d")) (ELit (LInt 0)) (ELit LUnit)))) (EApp (EVar "getMin") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit LUnit)))) (EApp (EVar "getMin") (EApp (EVar "deleteMin") (EVar "q")))))))))
(DTest false "delete removes a key and leaves an absent key alone" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)) (ELit (LChar "b")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20)) (ELit (LChar "b"))))) (EApp (EVar "entries") (EApp (EApp (EVar "delete") (ELit (LInt 1))) (EVar "q")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "has") (ELit (LInt 1))) (EApp (EApp (EVar "delete") (ELit (LInt 1))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EApp (EVar "delete") (ELit (LInt 3))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "size") (EApp (EApp (EVar "delete") (ELit (LInt 3))) (EVar "q")))))))))
(DTest false "alter inserts, changes and removes one key" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 0)) (ELit (LInt 30))) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LInt 20))))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "alter") (ELam (PWild) (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 30)))))) (ELit (LString "c"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LString "a")) (ELit (LInt 5)) (ELit (LInt 11))))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "alter") (EApp (EVar "map") (ELam ((PVar "pv")) (ETuple (EBinOp "+" (EApp (EVar "fst") (EVar "pv")) (ELit (LInt 4))) (EBinOp "+" (EApp (EVar "snd") (EVar "pv")) (ELit (LInt 1))))))) (ELit (LString "a"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LInt 10))))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "alter") (ELam (PWild) (EVar "None"))) (ELit (LString "b"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EApp (EApp (EVar "alter") (ELam (PWild) (EVar "None"))) (ELit (LString "z"))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EApp (EApp (EVar "alter") (ELam ((PVar "pv")) (EVar "pv"))) (ELit (LString "z"))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2)) (ELit (LInt 21))))) (EApp (EApp (EVar "get") (ELit (LString "b"))) (EApp (EApp (EApp (EVar "alter") (EApp (EVar "map") (ELam ((PVar "pv")) (ETuple (EApp (EVar "fst") (EVar "pv")) (EBinOp "+" (EApp (EVar "snd") (EVar "pv")) (ELit (LInt 1))))))) (ELit (LString "b"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 7)) (ELit (LInt 0))))) (EApp (EApp (EVar "get") (ELit (LString "z"))) (EApp (EApp (EApp (EVar "alter") (ELam ((PVar "old")) (EIf (EBinOp "==" (EVar "old") (EVar "None")) (EApp (EVar "Some") (ETuple (ELit (LInt 7)) (ELit (LInt 0)))) (EVar "old")))) (ELit (LString "z"))) (EVar "q")))))))))
(DTest false "atMostView takes the entries at or below a priority" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 2)) (ELit LUnit)) (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "c")) (ELit (LInt 3)) (ELit LUnit)) (ETuple (ELit (LString "d")) (ELit (LInt 2)) (ELit LUnit))))) (DoLet false false (PVar "below") (EApp (EApp (EVar "atMostView") (ELit (LInt 0))) (EVar "q"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "atMostView") (ELit (LInt 2))) (EVar "q"))) (DoLet false false (PVar "above") (EApp (EApp (EVar "atMostView") (ELit (LInt 3))) (EVar "q"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "fst") (EVar "below"))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EVar "snd") (EVar "below"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "a")) (ELit (LInt 2)) (ELit LUnit)) (ETuple (ELit (LString "d")) (ELit (LInt 2)) (ELit LUnit)))) (EApp (EVar "fst") (EVar "at"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 3)) (ELit LUnit)))) (EApp (EVar "entries") (EApp (EVar "snd") (EVar "at")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "size") (EApp (EVar "snd") (EVar "at")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "has") (ELit (LString "a"))) (EApp (EVar "snd") (EVar "at")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "entries") (EVar "q"))) (EApp (EVar "fst") (EVar "above"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EApp (EVar "snd") (EVar "above")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit)))) (EApp (EVar "fst") (EApp (EApp (EVar "atMostView") (ELit (LInt 1))) (EVar "q")))))))))
(DTest false "minView drains in ascending priority, then key" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 40)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 40))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 10))) (ETuple (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 30))))) (EApp (EVar "drain") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EApp (EApp (EVar "map") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PTuple PWild PWild PWild (PVar "rest")) () (EApp (EVar "size") (EVar "rest")))))) (EApp (EVar "minView") (EVar "q")))))))))
(DTest false "changing a queue leaves the original alone" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LChar "b")))))) (DoLet false false (PVar "changed") (EApp (EVar "deleteMin") (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 1))) (ELit (LInt 9))) (ELit (LChar "z"))) (EApp (EApp (EVar "delete") (ELit (LInt 2))) (EVar "q"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LChar "b"))))) (EApp (EVar "entries") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EVar "changed"))))))))
(DTest false "Foldable and Mappable visit the values in ascending priority" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "x")) (ELit (LInt 3)) (ELit (LInt 1))) (ETuple (ELit (LString "y")) (ELit (LInt 1)) (ELit (LInt 2))) (ETuple (ELit (LString "z")) (ELit (LInt 2)) (ELit (LInt 3)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1)))) (EApp (EVar "toList") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 231))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "v")))) (ELit (LInt 0))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 132))) (EApp (EApp (EApp (EVar "foldRight") (ELam ((PVar "v") (PVar "acc")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "v")))) (ELit (LInt 0))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EVar "length") (EVar "q"))) (EApp (EVar "expectFalse") (EApp (EVar "isEmpty") (EVar "q"))) (EApp (EVar "expectTrue") (EApp (EVar "isEmpty") (EAnnot (EVar "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "y")) (ELit (LInt 1)) (ELit (LInt 20))) (ETuple (ELit (LString "z")) (ELit (LInt 2)) (ELit (LInt 30))) (ETuple (ELit (LString "x")) (ELit (LInt 3)) (ELit (LInt 10))))) (EApp (EVar "entries") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 23))) (EApp (EApp (EApp (EVar "foldUntil") (ELam ((PVar "acc") (PVar "v")) (EIf (EBinOp "==" (EVar "v") (ELit (LInt 1))) (EApp (EVar "Break") (EVar "acc")) (EApp (EVar "Continue") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "v")))))) (ELit (LInt 0))) (EVar "q"))))))))
(DTest false "equality compares entries, not how a queue was built" (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LChar "b")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LChar "a"))) (EApp (EApp (EApp (EVar "singleton") (ELit (LInt 2))) (ELit (LInt 2))) (ELit (LChar "b"))))) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EApp (EVar "delete") (ELit (LInt 3))) (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 3))) (ELit (LInt 0))) (ELit (LChar "c"))) (EVar "a")))) (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LChar "a"))) (EVar "a"))) (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LChar "z"))) (EVar "a"))) (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EApp (EApp (EVar "delete") (ELit (LInt 2))) (EVar "a"))))))))
(DTest false "debug and display render fromList in ascending priority" (EBlock (DoLet false false (PVar "q") (EAnnot (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LString "y"))) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LString "x"))))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "String")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [(\"a\", 1, \"x\"), (\"b\", 2, \"y\")]"))) (EApp (EVar "debug") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [(a, 1, x), (b, 2, y)]"))) (EApp (EVar "display") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList []"))) (EApp (EVar "debug") (EAnnot (EVar "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int"))))))))))
(DTypeSig false "roads" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "roads" ((PLit (LString "a"))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 7))) (ETuple (ELit (LString "c")) (ELit (LInt 9))) (ETuple (ELit (LString "f")) (ELit (LInt 14)))))
(DFunDef false "roads" ((PLit (LString "b"))) (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 10))) (ETuple (ELit (LString "d")) (ELit (LInt 15)))))
(DFunDef false "roads" ((PLit (LString "c"))) (EListLit (ETuple (ELit (LString "d")) (ELit (LInt 11))) (ETuple (ELit (LString "f")) (ELit (LInt 2)))))
(DFunDef false "roads" ((PLit (LString "d"))) (EListLit (ETuple (ELit (LString "e")) (ELit (LInt 6)))))
(DFunDef false "roads" ((PLit (LString "f"))) (EListLit (ETuple (ELit (LString "e")) (ELit (LInt 9)))))
(DFunDef false "roads" (PWild) (EListLit))
(DTypeSig false "dijkstra" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "dijkstra" ((PVar "done") (PVar "q")) (EMatch (EApp (EVar "minView") (EVar "q")) (arm (PCon "None") () (EVar "done")) (arm (PCon "Some" (PTuple (PVar "n") (PVar "d") PWild (PVar "rest"))) () (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EApp (EVar "Map.insert") (EVar "n")) (EVar "d")) (EVar "done"))) (DoExpr (EApp (EApp (EVar "dijkstra") (EVar "settled")) (EApp (EApp (EApp (EVar "fold") (EApp (EApp (EVar "relax") (EVar "settled")) (EVar "d"))) (EVar "rest")) (EApp (EVar "roads") (EVar "n")))))))))
(DTypeSig false "relax" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "relax" ((PVar "settled") (PVar "d") (PVar "q") (PTuple (PVar "m") (PVar "w"))) (EIf (EApp (EApp (EVar "Map.has") (EVar "m")) (EVar "settled")) (EVar "q") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (EVar "m")) (EBinOp "+" (EVar "d") (EVar "w"))) (ELit LUnit)) (EVar "q"))))
(DTest false "Dijkstra on a six-node graph" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 0))) (ETuple (ELit (LString "b")) (ELit (LInt 7))) (ETuple (ELit (LString "c")) (ELit (LInt 9))) (ETuple (ELit (LString "d")) (ELit (LInt 20))) (ETuple (ELit (LString "e")) (ELit (LInt 20))) (ETuple (ELit (LString "f")) (ELit (LInt 11))))) (EApp (EVar "Map.entries") (EApp (EApp (EVar "dijkstra") (EVar "Map.empty")) (EApp (EApp (EApp (EVar "singleton") (ELit (LString "a"))) (ELit (LInt 0))) (ELit LUnit))))))
(DProp false "inserts and deletes give the model's entries" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "entries") (EApp (EVar "queueOf") (EVar "ps"))) (EApp (EVar "modelEntries") (EApp (EVar "modelOf") (EVar "ps")))))
(DProp false "size is the number of distinct keys" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "size") (EApp (EVar "queueOf") (EVar "ps"))) (EApp (EVar "length") (EApp (EVar "modelOf") (EVar "ps")))))
(DProp false "get agrees with the model" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "key") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "k") (ELit (LInt 6))) (ELit (LInt 6))) (ELit (LInt 6)))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "get") (EVar "key")) (EApp (EVar "queueOf") (EVar "ps"))) (EApp (EApp (EVar "modelGet") (EVar "key")) (EApp (EVar "modelOf") (EVar "ps")))))))
(DProp false "draining gives the sorted entries" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "drain") (EApp (EVar "queueOf") (EVar "ps"))) (EApp (EVar "modelEntries") (EApp (EVar "modelOf") (EVar "ps")))))
(DProp false "fromList agrees with inserting in order" ((pp "ts" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "fromList") (EVar "ts")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "q") (PVar "t")) (EMatch (EVar "t") (arm (PTuple (PVar "k") (PVar "p") (PVar "v")) () (EApp (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q")))))) (EAnnot (EVar "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))) (EVar "ts"))))
(DProp false "atMostView splits the entries at a priority" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "p" (TyCon "Int"))) (EBlock (DoLet false false (PVar "cut") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "p") (ELit (LInt 5))) (ELit (LInt 5))) (ELit (LInt 5)))) (DoLet false false (PVar "model") (EApp (EVar "modelEntries") (EApp (EVar "modelOf") (EVar "ps")))) (DoLet false false (PTuple (PVar "due") (PVar "rest")) (EApp (EApp (EVar "atMostView") (EVar "cut")) (EApp (EVar "queueOf") (EVar "ps")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "due") (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp "<=" (EApp (EVar "priorityOf") (EVar "t")) (EVar "cut")))) (EVar "model"))) (EBinOp "==" (EApp (EVar "entries") (EVar "rest")) (EApp (EApp (EVar "filter") (ELam ((PVar "t")) (EBinOp ">" (EApp (EVar "priorityOf") (EVar "t")) (EVar "cut")))) (EVar "model")))) (EBinOp "==" (EApp (EVar "size") (EVar "rest")) (EApp (EVar "length") (EApp (EVar "entries") (EVar "rest"))))))))
(DTypeSig false "priorityOf" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "priorityOf" ((PTuple PWild (PVar "p") PWild)) (EVar "p"))
(DTypeSig false "drainCount" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "drainCount" ((PVar "n") (PVar "last") (PVar "ok") (PVar "q")) (EMatch (EApp (EVar "minView") (EVar "q")) (arm (PCon "None") () (ETuple (EVar "n") (EVar "ok"))) (arm (PCon "Some" (PTuple (PVar "k") (PVar "p") PWild (PVar "rest"))) () (EApp (EApp (EApp (EApp (EVar "drainCount") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (ETuple (EVar "p") (EVar "k"))) (EBinOp "&&" (EVar "ok") (EBinOp "<" (EVar "last") (ETuple (EVar "p") (EVar "k"))))) (EVar "rest")))))
(DTypeSig false "bigQueue" (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))
(DFunDef false "bigQueue" () (EApp (EVar "fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7919))) (ELit (LInt 1000))) (EVar "i")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))))
(DTest false "20,000 entries build and drain in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EVar "size") (EVar "bigQueue"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 20000)) (EVar "True"))) (EApp (EApp (EApp (EApp (EVar "drainCount") (ELit (LInt 0))) (ETuple (EUnOp "-" (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1))))) (EVar "True")) (EVar "bigQueue"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20))) (EApp (EVar "length") (EApp (EVar "fst") (EApp (EApp (EVar "atMostView") (ELit (LInt 0))) (EVar "bigQueue"))))))))
# MARK
(DUse false (UseGroup ("keyed_heap") ((mem "KeyedHeap" false) (mem "alter" false) (mem "atMostView" false) (mem "delete" false) (mem "deleteMin" false) (mem "empty" false) (mem "entries" false) (mem "fromList" false) (mem "get" false) (mem "getMin" false) (mem "has" false) (mem "insert" false) (mem "insertIfLower" false) (mem "minView" false) (mem "singleton" false) (mem "size" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "sort" false) (mem "unfold" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectNone" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTypeSig false "drain" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "drain" ((PVar "q")) (EApp (EApp (EVar "unfold") (EVar "popEntry")) (EVar "q")))
(DTypeSig false "popEntry" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")) (TyApp (TyCon "Option") (TyTuple (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int"))))))
(DFunDef false "popEntry" ((PVar "q")) (EApp (EApp (EMethodRef "map") (EVar "splitView")) (EApp (EVar "minView") (EVar "q"))))
(DTypeSig false "splitView" (TyFun (TyTuple (TyVar "k") (TyVar "p") (TyVar "v") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v"))) (TyTuple (TyTuple (TyVar "k") (TyVar "p") (TyVar "v")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyVar "k")) (TyVar "p")) (TyVar "v")))))
(DFunDef false "splitView" ((PTuple (PVar "k") (PVar "p") (PVar "v") (PVar "rest"))) (ETuple (ETuple (EVar "k") (EVar "p") (EVar "v")) (EVar "rest")))
(DData Private "Step" () ((variant "Put" (ConPos (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (variant "Drop" (ConPos (TyCon "Int")))) ())
(DTypeSig false "stepOf" (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyCon "Step")))
(DFunDef false "stepOf" ((PTuple (PVar "a") (PVar "b"))) (EBlock (DoLet false false (PVar "k") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "a") (ELit (LInt 6))) (ELit (LInt 6))) (ELit (LInt 6)))) (DoExpr (EIf (EBinOp "==" (EBinOp "%" (EVar "b") (ELit (LInt 5))) (ELit (LInt 0))) (EApp (EVar "Drop") (EVar "k")) (EApp (EApp (EApp (EVar "Put") (EVar "k")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "b") (ELit (LInt 4))) (ELit (LInt 4))) (ELit (LInt 4)))) (EBinOp "+" (EVar "a") (EVar "b")))))))
(DTypeSig false "applyStep" (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")) (TyFun (TyCon "Step") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))))
(DFunDef false "applyStep" ((PVar "q") (PCon "Put" (PVar "k") (PVar "p") (PVar "v"))) (EApp (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q")))
(DFunDef false "applyStep" ((PVar "q") (PCon "Drop" (PVar "k"))) (EApp (EApp (EVar "delete") (EVar "k")) (EVar "q")))
(DTypeSig false "modelStep" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyFun (TyCon "Step") (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "modelStep" ((PVar "m") (PCon "Put" (PVar "k") (PVar "p") (PVar "v"))) (EBinOp "::" (ETuple (EVar "k") (EVar "p") (EVar "v")) (EApp (EApp (EVar "without") (EVar "k")) (EVar "m"))))
(DFunDef false "modelStep" ((PVar "m") (PCon "Drop" (PVar "k"))) (EApp (EApp (EVar "without") (EVar "k")) (EVar "m")))
(DTypeSig false "without" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "without" ((PVar "k") (PVar "m")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "/=" (EApp (EVar "keyOf") (EVar "t")) (EVar "k")))) (EVar "m")))
(DTypeSig false "keyOf" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "keyOf" ((PTuple (PVar "k") PWild PWild)) (EVar "k"))
(DTypeSig false "modelEntries" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "modelEntries" ((PVar "m")) (EApp (EApp (EMethodRef "map") (EVar "fromPKV")) (EApp (EVar "sort") (EApp (EApp (EMethodRef "map") (EVar "toPKV")) (EVar "m")))))
(DTypeSig false "toPKV" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "toPKV" ((PTuple (PVar "k") (PVar "p") (PVar "v"))) (ETuple (EVar "p") (EVar "k") (EVar "v")))
(DTypeSig false "fromPKV" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))
(DFunDef false "fromPKV" ((PTuple (PVar "p") (PVar "k") (PVar "v"))) (ETuple (EVar "k") (EVar "p") (EVar "v")))
(DTypeSig false "modelGet" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "modelGet" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "lookup") (EVar "k")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PTuple (PVar "k2") (PVar "p") (PVar "v")) () (ETuple (EVar "k2") (ETuple (EVar "p") (EVar "v"))))))) (EVar "m"))))
(DTypeSig false "queueOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "queueOf" ((PVar "ps")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "applyStep")) (EAnnot (EMethodRef "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))) (EApp (EApp (EMethodRef "map") (EVar "stepOf")) (EVar "ps"))))
(DTypeSig false "modelOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")))))
(DFunDef false "modelOf" ((PVar "ps")) (EApp (EApp (EApp (EMethodRef "fold") (EVar "modelStep")) (EListLit)) (EApp (EApp (EMethodRef "map") (EVar "stepOf")) (EVar "ps"))))
(DTest false "the empty queue has no entries" (EBlock (DoLet false false (PVar "q") (EAnnot (EMethodRef "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EVar "q"))) (EApp (EVar "expectNone") (EApp (EVar "getMin") (EVar "q"))) (EApp (EVar "expectNone") (EApp (EVar "minView") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EVar "deleteMin") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "q"))) (EApp (EApp (EVar "atMostView") (ELit (LInt 5))) (EVar "q"))) (EApp (EVar "expectNone") (EApp (EApp (EVar "get") (ELit (LInt 1))) (EVar "q"))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "has") (ELit (LInt 1))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EApp (EVar "delete") (ELit (LInt 1))) (EVar "q"))))))))
(DTest false "a queue of one entry" (EBlock (DoLet false false (PVar "q") (EApp (EApp (EApp (EVar "singleton") (ELit (LString "a"))) (ELit (LInt 3))) (ELit (LChar "x")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "size") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 3)) (ELit (LChar "x"))))) (EApp (EVar "entries") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LString "a")) (ELit (LInt 3)) (ELit (LChar "x"))))) (EApp (EVar "getMin") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 3)) (ELit (LChar "x"))))) (EApp (EApp (EVar "get") (ELit (LString "a"))) (EVar "q"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "has") (ELit (LString "a"))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EAnnot (EMethodRef "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "Char")))) (EApp (EVar "deleteMin") (EVar "q"))))))))
(DTest false "fromList keeps the last entry for a key" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 5)) (ELit (LString "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LString "b"))) (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LString "c"))) (ETuple (ELit (LInt 2)) (ELit (LInt 9)) (ELit (LString "d")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "size") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LString "c"))) (ETuple (ELit (LInt 2)) (ELit (LInt 9)) (ELit (LString "d"))))) (EApp (EVar "entries") (EVar "q"))))))))
(DTest false "insert replaces a key's priority and value" (EBlock (DoLet false false (PVar "q") (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LString "b"))) (ELit (LInt 0))) (ELit (LString "new"))) (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LString "x"))) (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LString "y"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 0)) (ELit (LString "new"))) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LString "x"))))) (EApp (EVar "entries") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "size") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LString "new"))))) (EApp (EApp (EVar "get") (ELit (LString "b"))) (EVar "q"))))))))
(DTest false "insertIfLower replaces only a strictly higher priority" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 4)) (ELit (LString "old")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 2)) (ELit (LString "new"))))) (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (ELit (LString "a"))) (ELit (LInt 2))) (ELit (LString "new"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 4)) (ELit (LString "old"))))) (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (ELit (LString "a"))) (ELit (LInt 4))) (ELit (LString "new"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 4)) (ELit (LString "old"))))) (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (ELit (LString "a"))) (ELit (LInt 6))) (ELit (LString "new"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 4)) (ELit (LString "old"))) (ETuple (ELit (LString "b")) (ELit (LInt 9)) (ELit (LString "new"))))) (EApp (EVar "entries") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (ELit (LString "b"))) (ELit (LInt 9))) (ELit (LString "new"))) (EVar "q")))))))))
(DTest false "equal priorities come out smallest key first" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "d")) (ELit (LInt 0)) (ELit LUnit)) (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "d")) (ELit (LInt 0)) (ELit LUnit)) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "c")) (ELit (LInt 1)) (ELit LUnit)))) (EApp (EVar "entries") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LString "d")) (ELit (LInt 0)) (ELit LUnit)))) (EApp (EVar "getMin") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit LUnit)))) (EApp (EVar "getMin") (EApp (EVar "deleteMin") (EVar "q")))))))))
(DTest false "delete removes a key and leaves an absent key alone" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 10)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 20)) (ELit (LChar "b")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 20)) (ELit (LChar "b"))))) (EApp (EVar "entries") (EApp (EApp (EVar "delete") (ELit (LInt 1))) (EVar "q")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "has") (ELit (LInt 1))) (EApp (EApp (EVar "delete") (ELit (LInt 1))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EApp (EVar "delete") (ELit (LInt 3))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 2))) (EApp (EVar "size") (EApp (EApp (EVar "delete") (ELit (LInt 3))) (EVar "q")))))))))
(DTest false "alter inserts, changes and removes one key" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LInt 20)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 0)) (ELit (LInt 30))) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LInt 10))) (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LInt 20))))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "alter") (ELam (PWild) (EApp (EVar "Some") (ETuple (ELit (LInt 0)) (ELit (LInt 30)))))) (ELit (LString "c"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LInt 20))) (ETuple (ELit (LString "a")) (ELit (LInt 5)) (ELit (LInt 11))))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "alter") (EApp (EMethodRef "map") (ELam ((PVar "pv")) (ETuple (EBinOp "+" (EApp (EVar "fst") (EVar "pv")) (ELit (LInt 4))) (EBinOp "+" (EApp (EVar "snd") (EVar "pv")) (ELit (LInt 1))))))) (ELit (LString "a"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LInt 10))))) (EApp (EVar "entries") (EApp (EApp (EApp (EVar "alter") (ELam (PWild) (EVar "None"))) (ELit (LString "b"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EApp (EApp (EVar "alter") (ELam (PWild) (EVar "None"))) (ELit (LString "z"))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EApp (EApp (EVar "alter") (ELam ((PVar "pv")) (EVar "pv"))) (ELit (LString "z"))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 2)) (ELit (LInt 21))))) (EApp (EApp (EVar "get") (ELit (LString "b"))) (EApp (EApp (EApp (EVar "alter") (EApp (EMethodRef "map") (ELam ((PVar "pv")) (ETuple (EApp (EVar "fst") (EVar "pv")) (EBinOp "+" (EApp (EVar "snd") (EVar "pv")) (ELit (LInt 1))))))) (ELit (LString "b"))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ETuple (ELit (LInt 7)) (ELit (LInt 0))))) (EApp (EApp (EVar "get") (ELit (LString "z"))) (EApp (EApp (EApp (EVar "alter") (ELam ((PVar "old")) (EIf (EBinOp "==" (EVar "old") (EVar "None")) (EApp (EVar "Some") (ETuple (ELit (LInt 7)) (ELit (LInt 0)))) (EVar "old")))) (ELit (LString "z"))) (EVar "q")))))))))
(DTest false "atMostView takes the entries at or below a priority" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 2)) (ELit LUnit)) (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "c")) (ELit (LInt 3)) (ELit LUnit)) (ETuple (ELit (LString "d")) (ELit (LInt 2)) (ELit LUnit))))) (DoLet false false (PVar "below") (EApp (EApp (EVar "atMostView") (ELit (LInt 0))) (EVar "q"))) (DoLet false false (PVar "at") (EApp (EApp (EVar "atMostView") (ELit (LInt 2))) (EVar "q"))) (DoLet false false (PVar "above") (EApp (EApp (EVar "atMostView") (ELit (LInt 3))) (EVar "q"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "fst") (EVar "below"))) (EApp (EApp (EVar "expectEqual") (EVar "q")) (EApp (EVar "snd") (EVar "below"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit)) (ETuple (ELit (LString "a")) (ELit (LInt 2)) (ELit LUnit)) (ETuple (ELit (LString "d")) (ELit (LInt 2)) (ELit LUnit)))) (EApp (EVar "fst") (EVar "at"))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 3)) (ELit LUnit)))) (EApp (EVar "entries") (EApp (EVar "snd") (EVar "at")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "size") (EApp (EVar "snd") (EVar "at")))) (EApp (EVar "expectFalse") (EApp (EApp (EVar "has") (ELit (LString "a"))) (EApp (EVar "snd") (EVar "at")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "entries") (EVar "q"))) (EApp (EVar "fst") (EVar "above"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "size") (EApp (EVar "snd") (EVar "above")))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1)) (ELit LUnit)))) (EApp (EVar "fst") (EApp (EApp (EVar "atMostView") (ELit (LInt 1))) (EVar "q")))))))))
(DTest false "minView drains in ascending priority, then key" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 30))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 10))) (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 40)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 2)) (ELit (LInt 0)) (ELit (LInt 20))) (ETuple (ELit (LInt 4)) (ELit (LInt 1)) (ELit (LInt 40))) (ETuple (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 10))) (ETuple (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 30))))) (EApp (EVar "drain") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 3)))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "t")) (EMatch (EVar "t") (arm (PTuple PWild PWild PWild (PVar "rest")) () (EApp (EVar "size") (EVar "rest")))))) (EApp (EVar "minView") (EVar "q")))))))))
(DTest false "changing a queue leaves the original alone" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LChar "b")))))) (DoLet false false (PVar "changed") (EApp (EVar "deleteMin") (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 1))) (ELit (LInt 9))) (ELit (LChar "z"))) (EApp (EApp (EVar "delete") (ELit (LInt 2))) (EVar "q"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LChar "b"))))) (EApp (EVar "entries") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "entries") (EVar "changed"))))))))
(DTest false "Foldable and Mappable visit the values in ascending priority" (EBlock (DoLet false false (PVar "q") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "x")) (ELit (LInt 3)) (ELit (LInt 1))) (ETuple (ELit (LString "y")) (ELit (LInt 1)) (ELit (LInt 2))) (ETuple (ELit (LString "z")) (ELit (LInt 2)) (ELit (LInt 3)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1)))) (EApp (EMethodRef "toList") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 231))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "v")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "v")))) (ELit (LInt 0))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 132))) (EApp (EApp (EApp (EMethodRef "foldRight") (ELam ((PVar "v") (PVar "acc")) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "v")))) (ELit (LInt 0))) (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 3))) (EApp (EMethodRef "length") (EVar "q"))) (EApp (EVar "expectFalse") (EApp (EMethodRef "isEmpty") (EVar "q"))) (EApp (EVar "expectTrue") (EApp (EMethodRef "isEmpty") (EAnnot (EMethodRef "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "y")) (ELit (LInt 1)) (ELit (LInt 20))) (ETuple (ELit (LString "z")) (ELit (LInt 2)) (ELit (LInt 30))) (ETuple (ELit (LString "x")) (ELit (LInt 3)) (ELit (LInt 10))))) (EApp (EVar "entries") (EApp (EApp (EMethodRef "map") (ELam ((PVar "$sec$s")) (EBinOp "*" (EVar "$sec$s") (ELit (LInt 10))))) (EVar "q")))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 23))) (EApp (EApp (EApp (EMethodRef "foldUntil") (ELam ((PVar "acc") (PVar "v")) (EIf (EBinOp "==" (EVar "v") (ELit (LInt 1))) (EApp (EVar "Break") (EVar "acc")) (EApp (EVar "Continue") (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 10))) (EVar "v")))))) (ELit (LInt 0))) (EVar "q"))))))))
(DTest false "equality compares entries, not how a queue was built" (EBlock (DoLet false false (PVar "a") (EApp (EVar "fromList") (EListLit (ETuple (ELit (LInt 1)) (ELit (LInt 1)) (ELit (LChar "a"))) (ETuple (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LChar "b")))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LChar "a"))) (EApp (EApp (EApp (EVar "singleton") (ELit (LInt 2))) (ELit (LInt 2))) (ELit (LChar "b"))))) (EApp (EApp (EVar "expectEqual") (EVar "a")) (EApp (EApp (EVar "delete") (ELit (LInt 3))) (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 3))) (ELit (LInt 0))) (ELit (LChar "c"))) (EVar "a")))) (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 1))) (ELit (LInt 5))) (ELit (LChar "a"))) (EVar "a"))) (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EApp (EApp (EApp (EApp (EVar "insert") (ELit (LInt 1))) (ELit (LInt 1))) (ELit (LChar "z"))) (EVar "a"))) (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EApp (EApp (EVar "delete") (ELit (LInt 2))) (EVar "a"))))))))
(DTest false "debug and display render fromList in ascending priority" (EBlock (DoLet false false (PVar "q") (EAnnot (EApp (EVar "fromList") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2)) (ELit (LString "y"))) (ETuple (ELit (LString "a")) (ELit (LInt 1)) (ELit (LString "x"))))) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "String")))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [(\"a\", 1, \"x\"), (\"b\", 2, \"y\")]"))) (EApp (EMethodRef "debug") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList [(a, 1, x), (b, 2, y)]"))) (EApp (EMethodRef "display") (EVar "q"))) (EApp (EApp (EVar "expectEqual") (ELit (LString "fromList []"))) (EApp (EMethodRef "debug") (EAnnot (EMethodRef "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int"))))))))))
(DTypeSig false "roads" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "roads" ((PLit (LString "a"))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 7))) (ETuple (ELit (LString "c")) (ELit (LInt 9))) (ETuple (ELit (LString "f")) (ELit (LInt 14)))))
(DFunDef false "roads" ((PLit (LString "b"))) (EListLit (ETuple (ELit (LString "c")) (ELit (LInt 10))) (ETuple (ELit (LString "d")) (ELit (LInt 15)))))
(DFunDef false "roads" ((PLit (LString "c"))) (EListLit (ETuple (ELit (LString "d")) (ELit (LInt 11))) (ETuple (ELit (LString "f")) (ELit (LInt 2)))))
(DFunDef false "roads" ((PLit (LString "d"))) (EListLit (ETuple (ELit (LString "e")) (ELit (LInt 6)))))
(DFunDef false "roads" ((PLit (LString "f"))) (EListLit (ETuple (ELit (LString "e")) (ELit (LInt 9)))))
(DFunDef false "roads" (PWild) (EListLit))
(DTypeSig false "dijkstra" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "Unit")) (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "dijkstra" ((PVar "done") (PVar "q")) (EMatch (EApp (EVar "minView") (EVar "q")) (arm (PCon "None") () (EVar "done")) (arm (PCon "Some" (PTuple (PVar "n") (PVar "d") PWild (PVar "rest"))) () (EBlock (DoLet false false (PVar "settled") (EApp (EApp (EApp (EVar "Map.insert") (EVar "n")) (EVar "d")) (EVar "done"))) (DoExpr (EApp (EApp (EVar "dijkstra") (EVar "settled")) (EApp (EApp (EApp (EMethodRef "fold") (EApp (EApp (EVar "relax") (EVar "settled")) (EVar "d"))) (EVar "rest")) (EApp (EVar "roads") (EVar "n")))))))))
(DTypeSig false "relax" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "Unit")) (TyFun (TyTuple (TyCon "String") (TyCon "Int")) (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "String")) (TyCon "Int")) (TyCon "Unit")))))))
(DFunDef false "relax" ((PVar "settled") (PVar "d") (PVar "q") (PTuple (PVar "m") (PVar "w"))) (EIf (EApp (EApp (EVar "Map.has") (EVar "m")) (EVar "settled")) (EVar "q") (EApp (EApp (EApp (EApp (EVar "insertIfLower") (EVar "m")) (EBinOp "+" (EVar "d") (EVar "w"))) (ELit LUnit)) (EVar "q"))))
(DTest false "Dijkstra on a six-node graph" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 0))) (ETuple (ELit (LString "b")) (ELit (LInt 7))) (ETuple (ELit (LString "c")) (ELit (LInt 9))) (ETuple (ELit (LString "d")) (ELit (LInt 20))) (ETuple (ELit (LString "e")) (ELit (LInt 20))) (ETuple (ELit (LString "f")) (ELit (LInt 11))))) (EApp (EVar "Map.entries") (EApp (EApp (EVar "dijkstra") (EVar "Map.empty")) (EApp (EApp (EApp (EVar "singleton") (ELit (LString "a"))) (ELit (LInt 0))) (ELit LUnit))))))
(DProp false "inserts and deletes give the model's entries" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "entries") (EApp (EVar "queueOf") (EVar "ps"))) (EApp (EVar "modelEntries") (EApp (EVar "modelOf") (EVar "ps")))))
(DProp false "size is the number of distinct keys" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "size") (EApp (EVar "queueOf") (EVar "ps"))) (EApp (EMethodRef "length") (EApp (EVar "modelOf") (EVar "ps")))))
(DProp false "get agrees with the model" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "key") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "k") (ELit (LInt 6))) (ELit (LInt 6))) (ELit (LInt 6)))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "get") (EVar "key")) (EApp (EVar "queueOf") (EVar "ps"))) (EApp (EApp (EVar "modelGet") (EVar "key")) (EApp (EVar "modelOf") (EVar "ps")))))))
(DProp false "draining gives the sorted entries" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "drain") (EApp (EVar "queueOf") (EVar "ps"))) (EApp (EVar "modelEntries") (EApp (EVar "modelOf") (EVar "ps")))))
(DProp false "fromList agrees with inserting in order" ((pp "ts" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int"))))) (EBinOp "==" (EApp (EVar "fromList") (EVar "ts")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "q") (PVar "t")) (EMatch (EVar "t") (arm (PTuple (PVar "k") (PVar "p") (PVar "v")) () (EApp (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "p")) (EVar "v")) (EVar "q")))))) (EAnnot (EMethodRef "empty") (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))) (EVar "ts"))))
(DProp false "atMostView splits the entries at a priority" ((pp "ps" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "p" (TyCon "Int"))) (EBlock (DoLet false false (PVar "cut") (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "p") (ELit (LInt 5))) (ELit (LInt 5))) (ELit (LInt 5)))) (DoLet false false (PVar "model") (EApp (EVar "modelEntries") (EApp (EVar "modelOf") (EVar "ps")))) (DoLet false false (PTuple (PVar "due") (PVar "rest")) (EApp (EApp (EVar "atMostView") (EVar "cut")) (EApp (EVar "queueOf") (EVar "ps")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "due") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp "<=" (EApp (EVar "priorityOf") (EVar "t")) (EVar "cut")))) (EVar "model"))) (EBinOp "==" (EApp (EVar "entries") (EVar "rest")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "t")) (EBinOp ">" (EApp (EVar "priorityOf") (EVar "t")) (EVar "cut")))) (EVar "model")))) (EBinOp "==" (EApp (EVar "size") (EVar "rest")) (EApp (EMethodRef "length") (EApp (EVar "entries") (EVar "rest"))))))))
(DTypeSig false "priorityOf" (TyFun (TyTuple (TyCon "Int") (TyCon "Int") (TyCon "Int")) (TyCon "Int")))
(DFunDef false "priorityOf" ((PTuple PWild (PVar "p") PWild)) (EVar "p"))
(DTypeSig false "drainCount" (TyFun (TyCon "Int") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Bool") (TyFun (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Bool")))))))
(DFunDef false "drainCount" ((PVar "n") (PVar "last") (PVar "ok") (PVar "q")) (EMatch (EApp (EVar "minView") (EVar "q")) (arm (PCon "None") () (ETuple (EVar "n") (EVar "ok"))) (arm (PCon "Some" (PTuple (PVar "k") (PVar "p") PWild (PVar "rest"))) () (EApp (EApp (EApp (EApp (EVar "drainCount") (EBinOp "+" (EVar "n") (ELit (LInt 1)))) (ETuple (EVar "p") (EVar "k"))) (EBinOp "&&" (EVar "ok") (EBinOp "<" (EVar "last") (ETuple (EVar "p") (EVar "k"))))) (EVar "rest")))))
(DTypeSig false "bigQueue" (TyApp (TyApp (TyApp (TyCon "KeyedHeap") (TyCon "Int")) (TyCon "Int")) (TyCon "Int")))
(DFunDef false "bigQueue" () (EApp (EVar "fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EBinOp "%" (EBinOp "*" (EVar "i") (ELit (LInt 7919))) (ELit (LInt 1000))) (EVar "i")))) (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true))))
(DTest false "20,000 entries build and drain in order" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 20000))) (EApp (EVar "size") (EVar "bigQueue"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 20000)) (EVar "True"))) (EApp (EApp (EApp (EApp (EVar "drainCount") (ELit (LInt 0))) (ETuple (EUnOp "-" (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1))))) (EVar "True")) (EVar "bigQueue"))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 20))) (EApp (EMethodRef "length") (EApp (EVar "fst") (EApp (EApp (EVar "atMostView") (ELit (LInt 0))) (EVar "bigQueue"))))))))
