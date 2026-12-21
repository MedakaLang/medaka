# META
source_lines=258
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/graph.mdk`.
--
-- The fixed cases state each answer as worked out by hand from the edge
-- direction (a node after everything it depends on) and the visiting order
-- (keys ascending, targets ascending). The properties check generated graphs
-- against a reference written without depth-first search: reachability as
-- "add every target" repeated until nothing changes.

import graph.{reachable, stronglyConnected, topologicalSort, transpose}
import list.{head, indexed, range, reverse, sort}
import map.{Map}
import set.{Set}
import test.{expectAll, expectEqual}

-- # The reference reading

-- A graph on the nodes 0 to 6 from a list of edges; a pair's numbers are
-- reduced to that range.
graphOf : List (Int, Int) -> Map Int (List Int)
graphOf es =
  Map.fromListWith (++) (map (e => (node (fst e), [node (snd e)])) es)

node : Int -> Int
node x = (x % 7 + 7) % 7

targets : Map Int (List Int) -> Int -> List Int
targets g v = Map.getOr [] v g

-- The keys and every node named in a list.
nodesOf : Map Int (List Int) -> Set Int
nodesOf g = Set.fromList (Map.keys g ++ flatMap (e => snd e) (Map.entries g))

edgesOf : Map Int (List Int) -> List (Int, Int)
edgesOf g = flatMap (e => map (b => (fst e, b)) (snd e)) (Map.entries g)

-- The starting nodes and their targets, repeated until no node is added.
refReach : Map Int (List Int) -> List Int -> Set Int
refReach g starts = grow (Set.fromList starts)
  where
    grow s =
      let more = Set.union s (Set.fromList (flatMap (targets g) (toList s)))
      if Set.size more == Set.size s then s else grow more

-- Whether a path of at least one edge leads from `a` to `b`.
pathFrom : Map Int (List Int) -> Int -> Int -> Bool
pathFrom g a b = Set.has b (refReach g (targets g a))

-- Every node a key, every list ascending without repeats.
normalize : Map Int (List Int) -> Map Int (List Int)
normalize g =
  Map.fromList
    (map (v => (v, toList (Set.fromList (targets g v)))) (toList (nodesOf g)))

-- Each node's position in a list of groups.
groupIndex : List (List Int) -> Map Int Int
groupIndex groups =
  Map.fromList (flatMap (p => map (v => (v, fst p)) (snd p)) (indexed groups))

-- Each node's position in an order.
position : List Int -> Map Int Int
position order = Map.fromList (map (p => (snd p, fst p)) (indexed order))

-- # Fixed cases

test "the empty graph" =
  let g : Map Int (List Int) = Map.empty
  expectAll [
    expectEqual Set.empty (reachable [] g),
    expectEqual (Set.fromList [1]) (reachable [1] g),
    expectEqual [] (stronglyConnected g),
    expectEqual (Ok []) (topologicalSort g),
    expectEqual Map.empty (transpose g),
  ]

test "a single node with no edges" =
  let g = Map.fromList [(1, [])]
  expectAll [
    expectEqual (Set.fromList [1]) (reachable [1] g),
    expectEqual [[1]] (stronglyConnected g),
    expectEqual (Ok [1]) (topologicalSort g),
    expectEqual (Map.fromList [(1, [])]) (transpose g),
  ]

test "a node with an edge to itself is a cycle" =
  let g = Map.fromList [(1, [1]), (2, [1])]
  expectAll [
    expectEqual (Set.fromList [1]) (reachable [1] g),
    expectEqual [[1], [2]] (stronglyConnected g),
    expectEqual (Err [1]) (topologicalSort g),
    expectEqual (Map.fromList [(1, [1, 2]), (2, [])]) (transpose g),
  ]

test "a chain lists the last node first" =
  let g = Map.fromList [(1, [2]), (2, [3])]
  expectAll [
    expectEqual (Set.fromList [2, 3]) (reachable [2] g),
    expectEqual [[3], [2], [1]] (stronglyConnected g),
    expectEqual (Ok [3, 2, 1]) (topologicalSort g),
    expectEqual (Map.fromList [(1, []), (2, [1]), (3, [2])]) (transpose g),
  ]

test "a diamond lists the shared node once, first" =
  let g = Map.fromList [(1, [2, 3]), (2, [4]), (3, [4])]
  expectAll [
    expectEqual (Set.fromList [2, 4]) (reachable [2] g),
    expectEqual (Set.fromList [1, 2, 3, 4]) (reachable [1] g),
    expectEqual [[4], [2], [3], [1]] (stronglyConnected g),
    expectEqual (Ok [4, 2, 3, 1]) (topologicalSort g),
    expectEqual
      (Map.fromList [(1, []), (2, [1]), (3, [1]), (4, [2, 3])])
      (transpose g),
  ]

test "two separate cycles are two groups, and the first is the error" =
  let g = Map.fromList [(1, [2]), (2, [1]), (3, [4]), (4, [3])]
  expectAll [
    expectEqual [[1, 2], [3, 4]] (stronglyConnected g),
    expectEqual (Err [1, 2]) (topologicalSort g),
    expectEqual (Set.fromList [3, 4]) (reachable [4] g),
  ]

test "a cycle at the end of a chain, and a chain leaving a cycle" =
  let hanging = Map.fromList [(1, [2]), (2, [3]), (3, [4]), (4, [2])]
  let leaving = Map.fromList [(1, [2]), (2, [1, 3]), (3, [4])]
  expectAll [
    expectEqual [[2, 3, 4], [1]] (stronglyConnected hanging),
    expectEqual (Err [2, 3, 4]) (topologicalSort hanging),
    expectEqual [[4], [3], [1, 2]] (stronglyConnected leaving),
    expectEqual (Err [1, 2]) (topologicalSort leaving),
    expectEqual (Set.fromList [3, 4]) (reachable [3] leaving),
  ]

test "a node named only in a list is a node with no edges" =
  let g = Map.fromList [("a", ["y", "x"])]
  expectAll [
    expectEqual [["x"], ["y"], ["a"]] (stronglyConnected g),
    expectEqual (Ok ["x", "y", "a"]) (topologicalSort g),
    expectEqual
      (Map.fromList [("a", []), ("x", ["a"]), ("y", ["a"])])
      (transpose g),
    expectEqual (Set.fromList ["y"]) (reachable ["y"] g),
  ]

test "a starting node that is not a key is still reached" =
  let g = Map.fromList [(1, [2])]
  expectAll [
    expectEqual (Set.fromList [1, 2, 7]) (reachable [7, 1, 7] g),
    expectEqual (Set.fromList [2]) (reachable [2] g),
  ]

test "duplicate edges and the order of a list change no result" =
  let plain = Map.fromList [(1, [2, 3]), (2, [3])]
  let noisy = Map.fromList [(1, [3, 2, 2, 3]), (2, [3, 3])]
  expectAll [
    expectEqual [[3], [2], [1]] (stronglyConnected noisy),
    expectEqual (stronglyConnected plain) (stronglyConnected noisy),
    expectEqual (Ok [3, 2, 1]) (topologicalSort noisy),
    expectEqual (transpose plain) (transpose noisy),
    expectEqual
      (Map.fromList [(1, []), (2, [1]), (3, [1, 2])])
      (transpose noisy),
    expectEqual (Ok [2, 3, 1]) (topologicalSort (Map.fromList [(1, [3, 2])])),
  ]

test "transposing twice gives the graph back, normalized" =
  let g = Map.fromList [(1, [3, 2, 2]), (4, [4])]
  expectEqual
    (Map.fromList [(1, [2, 3]), (2, []), (3, []), (4, [4])])
    (transpose (transpose g))

test "a chain of 20,000 nodes" =
  let n = 20000
  let chain = Map.fromList (map (i => (i, [i + 1])) (range 0 (n - 1)))
  let ring = Map.insert (n - 1) [0] chain
  let order = topologicalSort chain
  expectAll [
    expectEqual n (Set.size (reachable [0] chain)),
    expectEqual (Ok n) (map length order),
    expectEqual (Ok (Some (n - 1))) (map head order),
    expectEqual (Err n) (mapErr length (topologicalSort ring)),
    expectEqual [n - 2] (Map.getOr [] (n - 1) (transpose chain)),
  ]

-- # Properties

prop "the groups hold every node exactly once" (es : List (Int, Int)) =
  let g = graphOf es
  sort (flatMap (vs => vs) (stronglyConnected g)) == toList (nodesOf g)

prop "two nodes share a group exactly when each reaches the other" (es : List (Int, Int)) =
  let g = graphOf es
  let at = groupIndex (stronglyConnected g)
  let nodes = toList (nodesOf g)
  let same a b = Map.get a at == Map.get b at
  let mutual a b = Set.has b (refReach g [a]) && Set.has a (refReach g [b])
  all (a => all (b => same a b == mutual a b) nodes) nodes

prop "a group comes after every group it depends on" (es : List (Int, Int)) =
  let g = graphOf es
  let at = groupIndex (stronglyConnected g)
  all (e => Map.get (snd e) at <= Map.get (fst e) at) (edgesOf g)

prop "the nodes inside a group are ascending" (es : List (Int, Int)) =
  all (vs => sort vs == vs) (stronglyConnected (graphOf es))

prop "topologicalSort fails exactly when some node lies on a cycle" (es : List (Int, Int)) =
  let g = graphOf es
  let cyclic = any (v => pathFrom g v v) (toList (nodesOf g))
  match topologicalSort g
    Ok _ => not cyclic
    Err _ => cyclic

prop "an order holds every node once, after each node it depends on" (es : List (Int, Int)) =
  let g = graphOf es
  match topologicalSort g
    Ok order =>
      let at = position order
      sort order == toList (nodesOf g)
        && all
          (e => fst e == snd e || Map.get (snd e) at < Map.get (fst e) at)
          (edgesOf g)
    Err _ => True

prop "the error holds an ascending cycle" (es : List (Int, Int)) =
  let g = graphOf es
  match topologicalSort g
    Ok _ => True
    Err cycle =>
      sort cycle == cycle
        && all (a => all (b => pathFrom g a b) cycle) cycle
        && elem cycle (stronglyConnected g)

prop "reachable agrees with the reference" (es : List (Int, Int)) (starts : List Int) =
  let g = graphOf es
  let from = map (x => (x % 9 + 9) % 9) starts
  reachable from g == refReach g from

prop "reaching is reversed by transpose" (es : List (Int, Int)) =
  let g = graphOf es
  let t = transpose g
  let nodes = toList (nodesOf g)
  all
    (a =>
      all
        (b => Set.has b (reachable [a] g) == Set.has a (reachable [b] t))
        nodes)
    nodes

prop "transposing twice normalizes the graph" (es : List (Int, Int)) =
  let g = graphOf es
  transpose (transpose g) == normalize g

prop "the order of a list and repeated edges change no result" (es : List (Int, Int)) =
  let g = graphOf es
  let noisy = Map.mapWithKey (_ vs => reverse vs ++ vs) g
  stronglyConnected noisy == stronglyConnected g
    && topologicalSort noisy == topologicalSort g
    && transpose noisy == transpose g
# DESUGAR
(DUse false (UseGroup ("graph") ((mem "reachable" false) (mem "stronglyConnected" false) (mem "topologicalSort" false) (mem "transpose" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "indexed" false) (mem "range" false) (mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("set") ((mem "Set" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "graphOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "graphOf" ((PVar "es")) (EApp (EApp (EVar "Map.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "node") (EApp (EVar "fst") (EVar "e"))) (EListLit (EApp (EVar "node") (EApp (EVar "snd") (EVar "e"))))))) (EVar "es"))))
(DTypeSig false "node" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "node" ((PVar "x")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 7))) (ELit (LInt 7))) (ELit (LInt 7))))
(DTypeSig false "targets" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "targets" ((PVar "g") (PVar "v")) (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EVar "v")) (EVar "g")))
(DTypeSig false "nodesOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "Set") (TyCon "Int"))))
(DFunDef false "nodesOf" ((PVar "g")) (EApp (EVar "Set.fromList") (EBinOp "++" (EApp (EVar "Map.keys") (EVar "g")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EVar "snd") (EVar "e")))) (EApp (EVar "Map.entries") (EVar "g"))))))
(DTypeSig false "edgesOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "edgesOf" ((PVar "g")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "e")) (EApp (EApp (EVar "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "e")) (EVar "b")))) (EApp (EVar "snd") (EVar "e"))))) (EApp (EVar "Map.entries") (EVar "g"))))
(DTypeSig false "refReach" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Set") (TyCon "Int")))))
(DFunDef false "refReach" ((PVar "g") (PVar "starts")) (ELetGroup ((lgb "grow" (clause ((PVar "s")) (EBlock (DoLet false false (PVar "more") (EApp (EApp (EVar "Set.union") (EVar "s")) (EApp (EVar "Set.fromList") (EApp (EApp (EVar "flatMap") (EApp (EVar "targets") (EVar "g"))) (EApp (EVar "toList") (EVar "s")))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "Set.size") (EVar "more")) (EApp (EVar "Set.size") (EVar "s"))) (EVar "s") (EApp (EVar "grow") (EVar "more")))))))) (EApp (EVar "grow") (EApp (EVar "Set.fromList") (EVar "starts")))))
(DTypeSig false "pathFrom" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "pathFrom" ((PVar "g") (PVar "a") (PVar "b")) (EApp (EApp (EVar "Set.has") (EVar "b")) (EApp (EApp (EVar "refReach") (EVar "g")) (EApp (EApp (EVar "targets") (EVar "g")) (EVar "a")))))
(DTypeSig false "normalize" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "normalize" ((PVar "g")) (EApp (EVar "Map.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EVar "v") (EApp (EVar "toList") (EApp (EVar "Set.fromList") (EApp (EApp (EVar "targets") (EVar "g")) (EVar "v"))))))) (EApp (EVar "toList") (EApp (EVar "nodesOf") (EVar "g"))))))
(DTypeSig false "groupIndex" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "groupIndex" ((PVar "groups")) (EApp (EVar "Map.fromList") (EApp (EApp (EVar "flatMap") (ELam ((PVar "p")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EVar "v") (EApp (EVar "fst") (EVar "p"))))) (EApp (EVar "snd") (EVar "p"))))) (EApp (EVar "indexed") (EVar "groups")))))
(DTypeSig false "position" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "position" ((PVar "order")) (EApp (EVar "Map.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "snd") (EVar "p")) (EApp (EVar "fst") (EVar "p"))))) (EApp (EVar "indexed") (EVar "order")))))
(DTest false "the empty graph" (EBlock (DoLet false false (PVar "g") (EAnnot (EVar "Map.empty") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "Set.empty")) (EApp (EApp (EVar "reachable") (EListLit)) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 1)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EVar "Map.empty")) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "a single node with no edges" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 1)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit))))) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "a node with an edge to itself is a cycle" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 1)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EListLit (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit))))) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "a chain lists the last node first" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 3))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 2)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit)) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 2))))))) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "a diamond lists the shared node once, first" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 4)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 4))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 4))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 2)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 1)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 4))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit)) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))))) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "two separate cycles are two groups, and the first is the error" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 4)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 3))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 4)))) (EVar "g"))))))))
(DTest false "a cycle at the end of a chain, and a chain leaving a cycle" (EBlock (DoLet false false (PVar "hanging") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 3)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 4)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 2))))))) (DoLet false false (PVar "leaving") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)) (ELit (LInt 3)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 4))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "hanging"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EVar "topologicalSort") (EVar "hanging"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 4))) (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "stronglyConnected") (EVar "leaving"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "topologicalSort") (EVar "leaving"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 3)))) (EVar "leaving"))))))))
(DTest false "a node named only in a list is a node with no edges" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LString "a")) (EListLit (ELit (LString "y")) (ELit (LString "x"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LString "x"))) (EListLit (ELit (LString "y"))) (EListLit (ELit (LString "a"))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "x")) (ELit (LString "y")) (ELit (LString "a"))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LString "a")) (EListLit)) (ETuple (ELit (LString "x")) (EListLit (ELit (LString "a")))) (ETuple (ELit (LString "y")) (EListLit (ELit (LString "a"))))))) (EApp (EVar "transpose") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LString "y"))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LString "y")))) (EVar "g"))))))))
(DTest false "a starting node that is not a key is still reached" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 7))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 7)) (ELit (LInt 1)) (ELit (LInt 7)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 2))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 2)))) (EVar "g"))))))))
(DTest false "duplicate edges and the order of a list change no result" (EBlock (DoLet false false (PVar "plain") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 3))))))) (DoLet false false (PVar "noisy") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 3)) (ELit (LInt 3))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "stronglyConnected") (EVar "plain"))) (EApp (EVar "stronglyConnected") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "transpose") (EVar "plain"))) (EApp (EVar "transpose") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit)) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))) (EApp (EVar "transpose") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 3)) (ELit (LInt 2)))))))))))))
(DTest false "transposing twice gives the graph back, normalized" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 2)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 4))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 2)) (EListLit)) (ETuple (ELit (LInt 3)) (EListLit)) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 4))))))) (EApp (EVar "transpose") (EApp (EVar "transpose") (EVar "g")))))))
(DTest false "a chain of 20,000 nodes" (EBlock (DoLet false false (PVar "n") (ELit (LInt 20000))) (DoLet false false (PVar "chain") (EApp (EVar "Map.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EListLit (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (DoLet false false (PVar "ring") (EApp (EApp (EApp (EVar "Map.insert") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EListLit (ELit (LInt 0)))) (EVar "chain"))) (DoLet false false (PVar "order") (EApp (EVar "topologicalSort") (EVar "chain"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "n")) (EApp (EVar "Set.size") (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 0)))) (EVar "chain")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "n"))) (EApp (EApp (EVar "map") (EVar "length")) (EVar "order"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EVar "map") (EVar "head")) (EVar "order"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "n"))) (EApp (EApp (EVar "mapErr") (EVar "length")) (EApp (EVar "topologicalSort") (EVar "ring")))) (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "n") (ELit (LInt 2))))) (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "transpose") (EVar "chain")))))))))
(DProp false "the groups hold every node exactly once" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoExpr (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EVar "flatMap") (ELam ((PVar "vs")) (EVar "vs"))) (EApp (EVar "stronglyConnected") (EVar "g")))) (EApp (EVar "toList") (EApp (EVar "nodesOf") (EVar "g")))))))
(DProp false "two nodes share a group exactly when each reaches the other" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "at") (EApp (EVar "groupIndex") (EApp (EVar "stronglyConnected") (EVar "g")))) (DoLet false false (PVar "nodes") (EApp (EVar "toList") (EApp (EVar "nodesOf") (EVar "g")))) (DoLet false true (PVar "same") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBinOp "==" (EApp (EApp (EVar "Map.get") (EVar "a")) (EVar "at")) (EApp (EApp (EVar "Map.get") (EVar "b")) (EVar "at")))))) (DoLet false true (PVar "mutual") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "Set.has") (EVar "b")) (EApp (EApp (EVar "refReach") (EVar "g")) (EListLit (EVar "a")))) (EApp (EApp (EVar "Set.has") (EVar "a")) (EApp (EApp (EVar "refReach") (EVar "g")) (EListLit (EVar "b")))))))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "a")) (EApp (EApp (EVar "all") (ELam ((PVar "b")) (EBinOp "==" (EApp (EApp (EVar "same") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "mutual") (EVar "a")) (EVar "b"))))) (EVar "nodes")))) (EVar "nodes")))))
(DProp false "a group comes after every group it depends on" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "at") (EApp (EVar "groupIndex") (EApp (EVar "stronglyConnected") (EVar "g")))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "e")) (EBinOp "<=" (EApp (EApp (EVar "Map.get") (EApp (EVar "snd") (EVar "e"))) (EVar "at")) (EApp (EApp (EVar "Map.get") (EApp (EVar "fst") (EVar "e"))) (EVar "at"))))) (EApp (EVar "edgesOf") (EVar "g"))))))
(DProp false "the nodes inside a group are ascending" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EApp (EVar "all") (ELam ((PVar "vs")) (EBinOp "==" (EApp (EVar "sort") (EVar "vs")) (EVar "vs")))) (EApp (EVar "stronglyConnected") (EApp (EVar "graphOf") (EVar "es")))))
(DProp false "topologicalSort fails exactly when some node lies on a cycle" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "cyclic") (EApp (EApp (EVar "any") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "pathFrom") (EVar "g")) (EVar "v")) (EVar "v")))) (EApp (EVar "toList") (EApp (EVar "nodesOf") (EVar "g"))))) (DoExpr (EMatch (EApp (EVar "topologicalSort") (EVar "g")) (arm (PCon "Ok" PWild) () (EApp (EVar "not") (EVar "cyclic"))) (arm (PCon "Err" PWild) () (EVar "cyclic"))))))
(DProp false "an order holds every node once, after each node it depends on" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoExpr (EMatch (EApp (EVar "topologicalSort") (EVar "g")) (arm (PCon "Ok" (PVar "order")) () (EBlock (DoLet false false (PVar "at") (EApp (EVar "position") (EVar "order"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "sort") (EVar "order")) (EApp (EVar "toList") (EApp (EVar "nodesOf") (EVar "g")))) (EApp (EApp (EVar "all") (ELam ((PVar "e")) (EBinOp "||" (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EApp (EVar "snd") (EVar "e"))) (EBinOp "<" (EApp (EApp (EVar "Map.get") (EApp (EVar "snd") (EVar "e"))) (EVar "at")) (EApp (EApp (EVar "Map.get") (EApp (EVar "fst") (EVar "e"))) (EVar "at")))))) (EApp (EVar "edgesOf") (EVar "g"))))))) (arm (PCon "Err" PWild) () (EVar "True"))))))
(DProp false "the error holds an ascending cycle" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoExpr (EMatch (EApp (EVar "topologicalSort") (EVar "g")) (arm (PCon "Ok" PWild) () (EVar "True")) (arm (PCon "Err" (PVar "cycle")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "sort") (EVar "cycle")) (EVar "cycle")) (EApp (EApp (EVar "all") (ELam ((PVar "a")) (EApp (EApp (EVar "all") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "pathFrom") (EVar "g")) (EVar "a")) (EVar "b")))) (EVar "cycle")))) (EVar "cycle"))) (EApp (EApp (EVar "elem") (EVar "cycle")) (EApp (EVar "stronglyConnected") (EVar "g")))))))))
(DProp false "reachable agrees with the reference" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "starts" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "from") (EApp (EApp (EVar "map") (ELam ((PVar "x")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 9))) (ELit (LInt 9))) (ELit (LInt 9))))) (EVar "starts"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "reachable") (EVar "from")) (EVar "g")) (EApp (EApp (EVar "refReach") (EVar "g")) (EVar "from"))))))
(DProp false "reaching is reversed by transpose" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "t") (EApp (EVar "transpose") (EVar "g"))) (DoLet false false (PVar "nodes") (EApp (EVar "toList") (EApp (EVar "nodesOf") (EVar "g")))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "a")) (EApp (EApp (EVar "all") (ELam ((PVar "b")) (EBinOp "==" (EApp (EApp (EVar "Set.has") (EVar "b")) (EApp (EApp (EVar "reachable") (EListLit (EVar "a"))) (EVar "g"))) (EApp (EApp (EVar "Set.has") (EVar "a")) (EApp (EApp (EVar "reachable") (EListLit (EVar "b"))) (EVar "t")))))) (EVar "nodes")))) (EVar "nodes")))))
(DProp false "transposing twice normalizes the graph" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoExpr (EBinOp "==" (EApp (EVar "transpose") (EApp (EVar "transpose") (EVar "g"))) (EApp (EVar "normalize") (EVar "g"))))))
(DProp false "the order of a list and repeated edges change no result" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "noisy") (EApp (EApp (EVar "Map.mapWithKey") (ELam (PWild (PVar "vs")) (EBinOp "++" (EApp (EVar "reverse") (EVar "vs")) (EVar "vs")))) (EVar "g"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "stronglyConnected") (EVar "noisy")) (EApp (EVar "stronglyConnected") (EVar "g"))) (EBinOp "==" (EApp (EVar "topologicalSort") (EVar "noisy")) (EApp (EVar "topologicalSort") (EVar "g")))) (EBinOp "==" (EApp (EVar "transpose") (EVar "noisy")) (EApp (EVar "transpose") (EVar "g")))))))
# MARK
(DUse false (UseGroup ("graph") ((mem "reachable" false) (mem "stronglyConnected" false) (mem "topologicalSort" false) (mem "transpose" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "indexed" false) (mem "range" false) (mem "reverse" false) (mem "sort" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("set") ((mem "Set" false))))
(DUse false (UseAlias ("set") "Set"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTypeSig false "graphOf" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "graphOf" ((PVar "es")) (EApp (EApp (EVar "Map.fromListWith") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "++" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "e")) (ETuple (EApp (EVar "node") (EApp (EVar "fst") (EVar "e"))) (EListLit (EApp (EVar "node") (EApp (EVar "snd") (EVar "e"))))))) (EVar "es"))))
(DTypeSig false "node" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "node" ((PVar "x")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 7))) (ELit (LInt 7))) (ELit (LInt 7))))
(DTypeSig false "targets" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "targets" ((PVar "g") (PVar "v")) (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EVar "v")) (EVar "g")))
(DTypeSig false "nodesOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "Set") (TyCon "Int"))))
(DFunDef false "nodesOf" ((PVar "g")) (EApp (EVar "Set.fromList") (EBinOp "++" (EApp (EVar "Map.keys") (EVar "g")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EVar "snd") (EVar "e")))) (EApp (EVar "Map.entries") (EVar "g"))))))
(DTypeSig false "edgesOf" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "edgesOf" ((PVar "g")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "e")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "b")) (ETuple (EApp (EVar "fst") (EVar "e")) (EVar "b")))) (EApp (EVar "snd") (EVar "e"))))) (EApp (EVar "Map.entries") (EVar "g"))))
(DTypeSig false "refReach" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Set") (TyCon "Int")))))
(DFunDef false "refReach" ((PVar "g") (PVar "starts")) (ELetGroup ((lgb "grow" (clause ((PVar "s")) (EBlock (DoLet false false (PVar "more") (EApp (EApp (EVar "Set.union") (EVar "s")) (EApp (EVar "Set.fromList") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "targets") (EVar "g"))) (EApp (EMethodRef "toList") (EVar "s")))))) (DoExpr (EIf (EBinOp "==" (EApp (EVar "Set.size") (EVar "more")) (EApp (EVar "Set.size") (EVar "s"))) (EVar "s") (EApp (EVar "grow") (EVar "more")))))))) (EApp (EVar "grow") (EApp (EVar "Set.fromList") (EVar "starts")))))
(DTypeSig false "pathFrom" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "pathFrom" ((PVar "g") (PVar "a") (PVar "b")) (EApp (EApp (EVar "Set.has") (EVar "b")) (EApp (EApp (EVar "refReach") (EVar "g")) (EApp (EApp (EVar "targets") (EVar "g")) (EVar "a")))))
(DTypeSig false "normalize" (TyFun (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "normalize" ((PVar "g")) (EApp (EVar "Map.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EVar "v") (EApp (EMethodRef "toList") (EApp (EVar "Set.fromList") (EApp (EApp (EVar "targets") (EVar "g")) (EVar "v"))))))) (EApp (EMethodRef "toList") (EApp (EVar "nodesOf") (EVar "g"))))))
(DTypeSig false "groupIndex" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "Int"))) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "groupIndex" ((PVar "groups")) (EApp (EVar "Map.fromList") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "p")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EVar "v") (EApp (EVar "fst") (EVar "p"))))) (EApp (EVar "snd") (EVar "p"))))) (EApp (EVar "indexed") (EVar "groups")))))
(DTypeSig false "position" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyCon "Int"))))
(DFunDef false "position" ((PVar "order")) (EApp (EVar "Map.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (ETuple (EApp (EVar "snd") (EVar "p")) (EApp (EVar "fst") (EVar "p"))))) (EApp (EVar "indexed") (EVar "order")))))
(DTest false "the empty graph" (EBlock (DoLet false false (PVar "g") (EAnnot (EVar "Map.empty") (TyApp (TyApp (TyCon "Map") (TyCon "Int")) (TyApp (TyCon "List") (TyCon "Int"))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "Set.empty")) (EApp (EApp (EVar "reachable") (EListLit)) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 1)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EVar "Map.empty")) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "a single node with no edges" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 1)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit))))) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "a node with an edge to itself is a cycle" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 1)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1))) (EListLit (ELit (LInt 2))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EListLit (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit))))) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "a chain lists the last node first" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 3))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 2)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit)) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 2))))))) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "a diamond lists the shared node once, first" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 4)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 4))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 4))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 2)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 1)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 4))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 4)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit)) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 2)) (ELit (LInt 3))))))) (EApp (EVar "transpose") (EVar "g"))))))))
(DTest false "two separate cycles are two groups, and the first is the error" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 4)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 3))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 1)) (ELit (LInt 2))) (EListLit (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 4)))) (EVar "g"))))))))
(DTest false "a cycle at the end of a chain, and a chain leaving a cycle" (EBlock (DoLet false false (PVar "hanging") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 3)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 4)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 2))))))) (DoLet false false (PVar "leaving") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)) (ELit (LInt 3)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 4))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))) (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "hanging"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EVar "topologicalSort") (EVar "hanging"))) (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 4))) (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "stronglyConnected") (EVar "leaving"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EListLit (ELit (LInt 1)) (ELit (LInt 2))))) (EApp (EVar "topologicalSort") (EVar "leaving"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 4))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 3)))) (EVar "leaving"))))))))
(DTest false "a node named only in a list is a node with no edges" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LString "a")) (EListLit (ELit (LString "y")) (ELit (LString "x"))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LString "x"))) (EListLit (ELit (LString "y"))) (EListLit (ELit (LString "a"))))) (EApp (EVar "stronglyConnected") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LString "x")) (ELit (LString "y")) (ELit (LString "a"))))) (EApp (EVar "topologicalSort") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LString "a")) (EListLit)) (ETuple (ELit (LString "x")) (EListLit (ELit (LString "a")))) (ETuple (ELit (LString "y")) (EListLit (ELit (LString "a"))))))) (EApp (EVar "transpose") (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LString "y"))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LString "y")))) (EVar "g"))))))))
(DTest false "a starting node that is not a key is still reached" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 7))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 7)) (ELit (LInt 1)) (ELit (LInt 7)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Set.fromList") (EListLit (ELit (LInt 2))))) (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 2)))) (EVar "g"))))))))
(DTest false "duplicate edges and the order of a list change no result" (EBlock (DoLet false false (PVar "plain") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 3))))))) (DoLet false false (PVar "noisy") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 3)) (ELit (LInt 3))))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit (EListLit (ELit (LInt 3))) (EListLit (ELit (LInt 2))) (EListLit (ELit (LInt 1))))) (EApp (EVar "stronglyConnected") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "stronglyConnected") (EVar "plain"))) (EApp (EVar "stronglyConnected") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "transpose") (EVar "plain"))) (EApp (EVar "transpose") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit)) (ETuple (ELit (LInt 2)) (EListLit (ELit (LInt 1)))) (ETuple (ELit (LInt 3)) (EListLit (ELit (LInt 1)) (ELit (LInt 2))))))) (EApp (EVar "transpose") (EVar "noisy"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EListLit (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 1))))) (EApp (EVar "topologicalSort") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 3)) (ELit (LInt 2)))))))))))))
(DTest false "transposing twice gives the graph back, normalized" (EBlock (DoLet false false (PVar "g") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 2)))) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 4))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Map.fromList") (EListLit (ETuple (ELit (LInt 1)) (EListLit (ELit (LInt 2)) (ELit (LInt 3)))) (ETuple (ELit (LInt 2)) (EListLit)) (ETuple (ELit (LInt 3)) (EListLit)) (ETuple (ELit (LInt 4)) (EListLit (ELit (LInt 4))))))) (EApp (EVar "transpose") (EApp (EVar "transpose") (EVar "g")))))))
(DTest false "a chain of 20,000 nodes" (EBlock (DoLet false false (PVar "n") (ELit (LInt 20000))) (DoLet false false (PVar "chain") (EApp (EVar "Map.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "i")) (ETuple (EVar "i") (EListLit (EBinOp "+" (EVar "i") (ELit (LInt 1))))))) (EApp (EApp (EVar "range") (ELit (LInt 0))) (EBinOp "-" (EVar "n") (ELit (LInt 1))))))) (DoLet false false (PVar "ring") (EApp (EApp (EApp (EVar "Map.insert") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EListLit (ELit (LInt 0)))) (EVar "chain"))) (DoLet false false (PVar "order") (EApp (EVar "topologicalSort") (EVar "chain"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "n")) (EApp (EVar "Set.size") (EApp (EApp (EVar "reachable") (EListLit (ELit (LInt 0)))) (EVar "chain")))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EVar "n"))) (EApp (EApp (EMethodRef "map") (EMethodRef "length")) (EVar "order"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EApp (EVar "Some") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))) (EApp (EApp (EMethodRef "map") (EVar "head")) (EVar "order"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Err") (EVar "n"))) (EApp (EApp (EVar "mapErr") (EMethodRef "length")) (EApp (EVar "topologicalSort") (EVar "ring")))) (EApp (EApp (EVar "expectEqual") (EListLit (EBinOp "-" (EVar "n") (ELit (LInt 2))))) (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EVar "transpose") (EVar "chain")))))))))
(DProp false "the groups hold every node exactly once" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoExpr (EBinOp "==" (EApp (EVar "sort") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "vs")) (EVar "vs"))) (EApp (EVar "stronglyConnected") (EVar "g")))) (EApp (EMethodRef "toList") (EApp (EVar "nodesOf") (EVar "g")))))))
(DProp false "two nodes share a group exactly when each reaches the other" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "at") (EApp (EVar "groupIndex") (EApp (EVar "stronglyConnected") (EVar "g")))) (DoLet false false (PVar "nodes") (EApp (EMethodRef "toList") (EApp (EVar "nodesOf") (EVar "g")))) (DoLet false true (PVar "same") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBinOp "==" (EApp (EApp (EVar "Map.get") (EVar "a")) (EVar "at")) (EApp (EApp (EVar "Map.get") (EVar "b")) (EVar "at")))))) (DoLet false true (PVar "mutual") (ELam ((PVar "a")) (ELam ((PVar "b")) (EBinOp "&&" (EApp (EApp (EVar "Set.has") (EVar "b")) (EApp (EApp (EVar "refReach") (EVar "g")) (EListLit (EVar "a")))) (EApp (EApp (EVar "Set.has") (EVar "a")) (EApp (EApp (EVar "refReach") (EVar "g")) (EListLit (EVar "b")))))))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "a")) (EApp (EApp (EDictApp "all") (ELam ((PVar "b")) (EBinOp "==" (EApp (EApp (EVar "same") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "mutual") (EVar "a")) (EVar "b"))))) (EVar "nodes")))) (EVar "nodes")))))
(DProp false "a group comes after every group it depends on" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "at") (EApp (EVar "groupIndex") (EApp (EVar "stronglyConnected") (EVar "g")))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "e")) (EBinOp "<=" (EApp (EApp (EVar "Map.get") (EApp (EVar "snd") (EVar "e"))) (EVar "at")) (EApp (EApp (EVar "Map.get") (EApp (EVar "fst") (EVar "e"))) (EVar "at"))))) (EApp (EVar "edgesOf") (EVar "g"))))))
(DProp false "the nodes inside a group are ascending" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EApp (EApp (EDictApp "all") (ELam ((PVar "vs")) (EBinOp "==" (EApp (EVar "sort") (EVar "vs")) (EVar "vs")))) (EApp (EVar "stronglyConnected") (EApp (EVar "graphOf") (EVar "es")))))
(DProp false "topologicalSort fails exactly when some node lies on a cycle" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "cyclic") (EApp (EApp (EDictApp "any") (ELam ((PVar "v")) (EApp (EApp (EApp (EVar "pathFrom") (EVar "g")) (EVar "v")) (EVar "v")))) (EApp (EMethodRef "toList") (EApp (EVar "nodesOf") (EVar "g"))))) (DoExpr (EMatch (EApp (EVar "topologicalSort") (EVar "g")) (arm (PCon "Ok" PWild) () (EApp (EVar "not") (EVar "cyclic"))) (arm (PCon "Err" PWild) () (EVar "cyclic"))))))
(DProp false "an order holds every node once, after each node it depends on" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoExpr (EMatch (EApp (EVar "topologicalSort") (EVar "g")) (arm (PCon "Ok" (PVar "order")) () (EBlock (DoLet false false (PVar "at") (EApp (EVar "position") (EVar "order"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "sort") (EVar "order")) (EApp (EMethodRef "toList") (EApp (EVar "nodesOf") (EVar "g")))) (EApp (EApp (EDictApp "all") (ELam ((PVar "e")) (EBinOp "||" (EBinOp "==" (EApp (EVar "fst") (EVar "e")) (EApp (EVar "snd") (EVar "e"))) (EBinOp "<" (EApp (EApp (EVar "Map.get") (EApp (EVar "snd") (EVar "e"))) (EVar "at")) (EApp (EApp (EVar "Map.get") (EApp (EVar "fst") (EVar "e"))) (EVar "at")))))) (EApp (EVar "edgesOf") (EVar "g"))))))) (arm (PCon "Err" PWild) () (EVar "True"))))))
(DProp false "the error holds an ascending cycle" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoExpr (EMatch (EApp (EVar "topologicalSort") (EVar "g")) (arm (PCon "Ok" PWild) () (EVar "True")) (arm (PCon "Err" (PVar "cycle")) () (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "sort") (EVar "cycle")) (EVar "cycle")) (EApp (EApp (EDictApp "all") (ELam ((PVar "a")) (EApp (EApp (EDictApp "all") (ELam ((PVar "b")) (EApp (EApp (EApp (EVar "pathFrom") (EVar "g")) (EVar "a")) (EVar "b")))) (EVar "cycle")))) (EVar "cycle"))) (EApp (EApp (EDictApp "elem") (EVar "cycle")) (EApp (EVar "stronglyConnected") (EVar "g")))))))))
(DProp false "reachable agrees with the reference" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int")))) (pp "starts" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "from") (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (EBinOp "%" (EBinOp "+" (EBinOp "%" (EVar "x") (ELit (LInt 9))) (ELit (LInt 9))) (ELit (LInt 9))))) (EVar "starts"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "reachable") (EVar "from")) (EVar "g")) (EApp (EApp (EVar "refReach") (EVar "g")) (EVar "from"))))))
(DProp false "reaching is reversed by transpose" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "t") (EApp (EVar "transpose") (EVar "g"))) (DoLet false false (PVar "nodes") (EApp (EMethodRef "toList") (EApp (EVar "nodesOf") (EVar "g")))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "a")) (EApp (EApp (EDictApp "all") (ELam ((PVar "b")) (EBinOp "==" (EApp (EApp (EVar "Set.has") (EVar "b")) (EApp (EApp (EVar "reachable") (EListLit (EVar "a"))) (EVar "g"))) (EApp (EApp (EVar "Set.has") (EVar "a")) (EApp (EApp (EVar "reachable") (EListLit (EVar "b"))) (EVar "t")))))) (EVar "nodes")))) (EVar "nodes")))))
(DProp false "transposing twice normalizes the graph" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoExpr (EBinOp "==" (EApp (EVar "transpose") (EApp (EVar "transpose") (EVar "g"))) (EApp (EVar "normalize") (EVar "g"))))))
(DProp false "the order of a list and repeated edges change no result" ((pp "es" (TyApp (TyCon "List") (TyTuple (TyCon "Int") (TyCon "Int"))))) (EBlock (DoLet false false (PVar "g") (EApp (EVar "graphOf") (EVar "es"))) (DoLet false false (PVar "noisy") (EApp (EApp (EVar "Map.mapWithKey") (ELam (PWild (PVar "vs")) (EBinOp "++" (EApp (EVar "reverse") (EVar "vs")) (EVar "vs")))) (EVar "g"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "stronglyConnected") (EVar "noisy")) (EApp (EVar "stronglyConnected") (EVar "g"))) (EBinOp "==" (EApp (EVar "topologicalSort") (EVar "noisy")) (EApp (EVar "topologicalSort") (EVar "g")))) (EBinOp "==" (EApp (EVar "transpose") (EVar "noisy")) (EApp (EVar "transpose") (EVar "g")))))))
