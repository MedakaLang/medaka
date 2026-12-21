# META
source_lines=268
stages=DESUGAR,MARK
# SOURCE
{- | Directed graphs held in a `Map k (List k)`, each key mapped to the
   nodes it has an edge to.

   An edge from one node to another means that the first depends on the
   second. The nodes of a graph are its keys and every node named in one of
   its lists; a node that appears only in a list has no edges of its own.
   Duplicate edges and edges from a node to itself are allowed.

   The functions that order nodes list each node after everything it
   depends on, the order in which to build them. The order is fixed by the
   graph alone: the nodes are visited depth first, starting from the keys
   in ascending order and following each node's edges in ascending order of
   their targets, so reordering a list or repeating an edge changes no
   result. -}

-- Every walk is a step function run under `loop`, because the interpreter
-- has no tail-call optimisation and caps its call depth, and a walk over a
-- chain of 100,000 nodes takes several steps per node.

import list.{sort}
import map.{Map}
import set.{Set}

-- Runs `step` from `st0` until `done` holds. The call depth is logarithmic
-- in the number of steps: a direct loop of at most 256 steps under a
-- driver that doubles the span each level. `heap` drives its walks by the
-- same rule. This copy is private, and sharing it would be an export outside
-- the approved surface.
loop : (s -> Bool) -> (s -> s) -> s -> s
-- lint-disable-next-line rule-duplicate-body
loop done step st0 = go 0 st0
  where
    go d st = if done st then st else go (d + 1) (levels d st)
    levels d st
      | done st = st
      | d == 0 = chunk 256 st
      | otherwise = levels (d - 1) (levels (d - 1) st)
    chunk k st = if k <= 0 || done st then st else chunk (k - 1) (step st)

-- The targets of the edges from `v`, ascending, each once.
successors : Ord k => k -> Map k (List k) -> List k
successors v g = ascendingOnce (Map.getOr [] v g)

ascendingOnce : Ord k => List k -> List k
ascendingOnce [] = []
ascendingOnce [x] = [x]
ascendingOnce xs = toList (Set.fromList xs)

-- The elements of `xs` in reverse order, in front of `acc`.
reverseOnto : List a -> List a -> List a
reverseOnto xs acc = snd (loop (isEmpty << fst) moveOne (xs, acc))

moveOne : (List a, List a) -> (List a, List a)
moveOne ([], acc) = ([], acc)
moveOne (x :: xs, acc) = (xs, x :: acc)

-- # Reachability

{- | The nodes reachable from the starting nodes by following edges,
   the starting nodes included.

   A starting node that is not a key of `g` is still in the result.

   > reachable [1] (Map.fromList [(1, [2]), (2, [3]), (4, [1])])
   fromList [1, 2, 3]
   > reachable [5] (Map.fromList [(1, [2])])
   fromList [5] -}
export
reachable : Ord k => List k -> Map k (List k) -> Set k
reachable starts g =
  fst (loop (isEmpty << snd) (reachStep g) (Set.empty, [starts]))

-- One step of the walk: the next pending node is marked and its targets
-- become pending, unless it is already marked.
reachStep : Ord k =>
  Map k (List k) ->
  (Set k, List (List k)) ->
  (Set k, List (List k))
reachStep _ (seen, []) = (seen, [])
reachStep _ (seen, [] :: pending) = (seen, pending)
reachStep g (seen, (v :: vs) :: pending)
  | Set.has v seen = (seen, vs :: pending)
  | otherwise = (Set.insert v seen, Map.getOr [] v g :: vs :: pending)

-- # Components

-- Tarjan's algorithm with its call stack held in `frames`. `Visit v ws`
-- is a node whose targets `ws` are still to be followed; `Close v acc` is a
-- node that roots a component, popping that component off `stack` with the
-- nodes popped so far in `acc`.
data Frame k = Visit k (List k) | Close k (List k)

-- `Open number low` marks a node that is on `stack`: the order it was
-- reached in and the lowest such number it is known to reach. `Done` marks
-- a node whose component has been found.
data Mark = Open Int Int | Done

data Walk k = {
  roots : List k,
  frames : List (Frame k),
  next : Int,
  marks : Map k Mark,
  stack : List k,
  found : List (List k),
}

{- | The strongly connected components: the groups of nodes that all reach
   each other.

   Every node is in exactly one group, and each group's nodes are
   ascending. A group comes after every group it depends on; groups that do
   not depend on each other come in the order a depth-first walk from the
   keys in ascending order finishes them.

   > stronglyConnected (Map.fromList [(1, [2]), (2, [1, 3]), (3, [])])
   [[3], [1, 2]]
   > stronglyConnected (Map.fromList [("b", ["a"]), ("c", ["c"])])
   [["a"], ["b"], ["c"]] -}
export
stronglyConnected : Ord k => Map k (List k) -> List (List k)
stronglyConnected g =
  let start = Walk {
    roots = Map.keys g,
    frames = [],
    next = 0,
    marks = Map.empty,
    stack = [],
    found = [],
  }
  reverseOnto (loop walkDone (walkStep g) start).found []

walkDone : Walk k -> Bool
walkDone w = isEmpty w.roots && isEmpty w.frames

walkStep : Ord k => Map k (List k) -> Walk k -> Walk k
walkStep g w = match w.frames
  [] => match w.roots
    [] => w
    r :: rs =>
      if Map.has r w.marks then
        { w | roots = rs }
      else
        enter g r { w | roots = rs }
  (Visit v []) :: rest => finish v rest w
  (Visit v (t :: ts)) :: rest =>
    follow g v t { w | frames = Visit v ts :: rest }
  (Close v acc) :: rest => popOne v acc rest w

-- Numbers `v`, pushes it on the stack and starts following its edges.
enter : Ord k => Map k (List k) -> k -> Walk k -> Walk k
enter g v w = { w |
  next = w.next + 1,
  marks = Map.insert v (Open w.next w.next) w.marks,
  stack = v :: w.stack,
  frames = Visit v (successors v g) :: w.frames,
}

-- Follows the edge from `v` to `t`.
follow : Ord k => Map k (List k) -> k -> k -> Walk k -> Walk k
follow g v t w = match Map.get t w.marks
  None => enter g t w
  Some (Open n _) => lowerTo v n w
  Some Done => w

lowerTo : Ord k => k -> Int -> Walk k -> Walk k
lowerTo v n w = { w | marks = Map.adjust (lowerMark n) v w.marks }

lowerMark : Int -> Mark -> Mark
lowerMark n (Open m low) = Open m (min n low)
lowerMark _ Done = Done

-- `v` has no edges left to follow: it closes a component when nothing
-- below it reaches further back, and otherwise hands its low number to the
-- node that reached it.
finish : Ord k => k -> List (Frame k) -> Walk k -> Walk k
finish v rest w = match Map.getOr Done v w.marks
  Open n low if n == low => { w | frames = Close v [] :: rest }
  Open _ low => returnFrom low rest w
  Done => { w | frames = rest }

returnFrom : Ord k => Int -> List (Frame k) -> Walk k -> Walk k
returnFrom low (rest@((Visit u _) :: _)) w = lowerTo u low { w | frames = rest }
returnFrom _ rest w = { w | frames = rest }

-- Pops one node of the component rooted at `v`. The node that reached `v`
-- needs no new low number: it was reached before `v`.
popOne : Ord k => k -> List k -> List (Frame k) -> Walk k -> Walk k
popOne v acc rest w = match w.stack
  [] => { w | frames = rest }
  u :: us =>
    let popped = { w | stack = us, marks = Map.insert u Done w.marks }
    if u == v then
      { popped | frames = rest, found = sort (u :: acc) :: w.found }
    else
      { popped | frames = Close v (u :: acc) :: rest }

-- # Ordering

{- | Every node once, each after everything it depends on, or `Err` with
   the nodes of a cycle.

   The order is the order of `stronglyConnected`. A cycle is a group of
   more than one node that all reach each other, or a single node with an
   edge to itself; the `Err` holds the first such group `stronglyConnected`
   lists, ascending.

   > topologicalSort (Map.fromList [("app", ["lib", "log"]), ("lib", ["log"])])
   Ok ["log", "lib", "app"]
   > topologicalSort (Map.fromList [(1, [2]), (2, [3]), (3, [2])])
   Err [2, 3] -}
export
topologicalSort : Ord k => Map k (List k) -> Result (List k) (List k)
topologicalSort g =
  let groups = stronglyConnected g
  match loop (atCycle g) dropFirst groups
    cycle :: _ => Err cycle
    [] =>
      Ok (reverseOnto (snd (loop (isEmpty << fst) moveNode (groups, []))) [])

-- Whether the walk has run out of groups or stands on a cycle.
atCycle : Ord k => Map k (List k) -> List (List k) -> Bool
atCycle _ [] = True
atCycle g (group :: _) = isCycle g group

isCycle : Ord k => Map k (List k) -> List k -> Bool
isCycle _ [] = False
isCycle g [v] = elem v (Map.getOr [] v g)
isCycle _ _ = True

dropFirst : List a -> List a
dropFirst [] = []
dropFirst (_ :: xs) = xs

-- Moves the next node of the groups onto the reversed result.
moveNode : (List (List k), List k) -> (List (List k), List k)
moveNode ([], acc) = ([], acc)
moveNode ([] :: groups, acc) = (groups, acc)
moveNode ((v :: vs) :: groups, acc) = (vs :: groups, v :: acc)

-- # Transformation

{- | The graph with every edge reversed.

   Every node of `g` is a key of the result, so a node no edge points to
   maps to `[]`. Each list is ascending, and a duplicate edge appears once.

   > transpose (Map.fromList [(1, [2, 3]), (2, [3, 3])])
   fromList [(1, []), (2, [1]), (3, [1, 2])] -}
export
transpose : Ord k => Map k (List k) -> Map k (List k)
transpose g =
  let start = (Map.mapWithKey (_ _ => Set.empty) g, Map.entries g)
  Map.mapWithKey
    (_ s => toList s)
    (fst (loop (isEmpty << snd) reverseEdge start))

-- Adds the reverse of the next edge to the result.
reverseEdge : Ord k =>
  (Map k (Set k), List (k, List k)) ->
  (Map k (Set k), List (k, List k))
reverseEdge (m, []) = (m, [])
reverseEdge (m, (_, []) :: pending) = (m, pending)
reverseEdge (m, (from, to :: tos) :: pending) =
  (Map.alter (addSource from) to m, (from, tos) :: pending)

addSource : Ord k => k -> Option (Set k) -> Option (Set k)
addSource from None = Some (Set.singleton from)
addSource from (Some s) = Some (Set.insert from s)
# DESUGAR
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("set") ((mem "Set" false))))
(DUse false (UseAlias ("set") "Set"))
(DTypeSig false "loop" (TyFun (TyFun (TyVar "s") (TyCon "Bool")) (TyFun (TyFun (TyVar "s") (TyVar "s")) (TyFun (TyVar "s") (TyVar "s")))))
(DFunDef false "loop" ((PVar "done") (PVar "step") (PVar "st0")) (ELetGroup ((lgb "go" (clause ((PVar "d") (PVar "st")) (EIf (EApp (EVar "done") (EVar "st")) (EVar "st") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EApp (EApp (EVar "levels") (EVar "d")) (EVar "st")))))) (lgb "levels" (clause ((PVar "d") (PVar "st")) (EIf (EApp (EVar "done") (EVar "st")) (EVar "st") (EIf (EBinOp "==" (EVar "d") (ELit (LInt 0))) (EApp (EApp (EVar "chunk") (ELit (LInt 256))) (EVar "st")) (EIf (EVar "otherwise") (EApp (EApp (EVar "levels") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EApp (EApp (EVar "levels") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "st"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "chunk" (clause ((PVar "k") (PVar "st")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EApp (EVar "done") (EVar "st"))) (EVar "st") (EApp (EApp (EVar "chunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "step") (EVar "st"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "st0"))))
(DTypeSig false "successors" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyVar "k"))))))
(DFunDef false "successors" ((PVar "v") (PVar "g")) (EApp (EVar "ascendingOnce") (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EVar "v")) (EVar "g"))))
(DTypeSig false "ascendingOnce" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k")))))
(DFunDef false "ascendingOnce" ((PList)) (EListLit))
(DFunDef false "ascendingOnce" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "ascendingOnce" ((PVar "xs")) (EApp (EVar "toList") (EApp (EVar "Set.fromList") (EVar "xs"))))
(DTypeSig false "reverseOnto" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "reverseOnto" ((PVar "xs") (PVar "acc")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "loop") (EBinOp "<<" (EVar "isEmpty") (EVar "fst"))) (EVar "moveOne")) (ETuple (EVar "xs") (EVar "acc")))))
(DTypeSig false "moveOne" (TyFun (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "moveOne" ((PTuple (PList) (PVar "acc"))) (ETuple (EListLit) (EVar "acc")))
(DFunDef false "moveOne" ((PTuple (PCons (PVar "x") (PVar "xs")) (PVar "acc"))) (ETuple (EVar "xs") (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig true "reachable" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "Set") (TyVar "k"))))))
(DFunDef false "reachable" ((PVar "starts") (PVar "g")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "loop") (EBinOp "<<" (EVar "isEmpty") (EVar "snd"))) (EApp (EVar "reachStep") (EVar "g"))) (ETuple (EVar "Set.empty") (EListLit (EVar "starts"))))))
(DTypeSig false "reachStep" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyTuple (TyApp (TyCon "Set") (TyVar "k")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k")))) (TyTuple (TyApp (TyCon "Set") (TyVar "k")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))))))))
(DFunDef false "reachStep" (PWild (PTuple (PVar "seen") (PList))) (ETuple (EVar "seen") (EListLit)))
(DFunDef false "reachStep" (PWild (PTuple (PVar "seen") (PCons (PList) (PVar "pending")))) (ETuple (EVar "seen") (EVar "pending")))
(DFunDef false "reachStep" ((PVar "g") (PTuple (PVar "seen") (PCons (PCons (PVar "v") (PVar "vs")) (PVar "pending")))) (EIf (EApp (EApp (EVar "Set.has") (EVar "v")) (EVar "seen")) (ETuple (EVar "seen") (EBinOp "::" (EVar "vs") (EVar "pending"))) (EIf (EVar "otherwise") (ETuple (EApp (EApp (EVar "Set.insert") (EVar "v")) (EVar "seen")) (EBinOp "::" (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EVar "v")) (EVar "g")) (EBinOp "::" (EVar "vs") (EVar "pending")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "Frame" ("k") ((variant "Visit" (ConPos (TyVar "k") (TyApp (TyCon "List") (TyVar "k")))) (variant "Close" (ConPos (TyVar "k") (TyApp (TyCon "List") (TyVar "k"))))) ())
(DData Private "Mark" () ((variant "Open" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "Done" (ConPos))) ())
(DData Private "Walk" ("k") ((variant "Walk" (ConNamed (field "roots" (TyApp (TyCon "List") (TyVar "k"))) (field "frames" (TyApp (TyCon "List") (TyApp (TyCon "Frame") (TyVar "k")))) (field "next" (TyCon "Int")) (field "marks" (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyCon "Mark"))) (field "stack" (TyApp (TyCon "List") (TyVar "k"))) (field "found" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))))))) ())
(DTypeSig true "stronglyConnected" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))))))
(DFunDef false "stronglyConnected" ((PVar "g")) (EBlock (DoLet false false (PVar "start") (ERecordCreate "Walk" ((fa "roots" (EApp (EVar "Map.keys") (EVar "g"))) (fa "frames" (EListLit)) (fa "next" (ELit (LInt 0))) (fa "marks" (EVar "Map.empty")) (fa "stack" (EListLit)) (fa "found" (EListLit))))) (DoExpr (EApp (EApp (EVar "reverseOnto") (EFieldAccess (EApp (EApp (EApp (EVar "loop") (EVar "walkDone")) (EApp (EVar "walkStep") (EVar "g"))) (EVar "start")) "found")) (EListLit)))))
(DTypeSig false "walkDone" (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyCon "Bool")))
(DFunDef false "walkDone" ((PVar "w")) (EBinOp "&&" (EApp (EVar "isEmpty") (EFieldAccess (EVar "w") "roots")) (EApp (EVar "isEmpty") (EFieldAccess (EVar "w") "frames"))))
(DTypeSig false "walkStep" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k"))))))
(DFunDef false "walkStep" ((PVar "g") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "frames") (arm (PList) () (EMatch (EFieldAccess (EVar "w") "roots") (arm (PList) () (EVar "w")) (arm (PCons (PVar "r") (PVar "rs")) () (EIf (EApp (EApp (EVar "Map.has") (EVar "r")) (EFieldAccess (EVar "w") "marks")) (ERecordUpdate (EVar "w") ((fa "roots" (EVar "rs")))) (EApp (EApp (EApp (EVar "enter") (EVar "g")) (EVar "r")) (ERecordUpdate (EVar "w") ((fa "roots" (EVar "rs"))))))))) (arm (PCons (PCon "Visit" (PVar "v") (PList)) (PVar "rest")) () (EApp (EApp (EApp (EVar "finish") (EVar "v")) (EVar "rest")) (EVar "w"))) (arm (PCons (PCon "Visit" (PVar "v") (PCons (PVar "t") (PVar "ts"))) (PVar "rest")) () (EApp (EApp (EApp (EApp (EVar "follow") (EVar "g")) (EVar "v")) (EVar "t")) (ERecordUpdate (EVar "w") ((fa "frames" (EBinOp "::" (EApp (EApp (EVar "Visit") (EVar "v")) (EVar "ts")) (EVar "rest"))))))) (arm (PCons (PCon "Close" (PVar "v") (PVar "acc")) (PVar "rest")) () (EApp (EApp (EApp (EApp (EVar "popOne") (EVar "v")) (EVar "acc")) (EVar "rest")) (EVar "w")))))
(DTypeSig false "enter" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k")))))))
(DFunDef false "enter" ((PVar "g") (PVar "v") (PVar "w")) (ERecordUpdate (EVar "w") ((fa "next" (EBinOp "+" (EFieldAccess (EVar "w") "next") (ELit (LInt 1)))) (fa "marks" (EApp (EApp (EApp (EVar "Map.insert") (EVar "v")) (EApp (EApp (EVar "Open") (EFieldAccess (EVar "w") "next")) (EFieldAccess (EVar "w") "next"))) (EFieldAccess (EVar "w") "marks"))) (fa "stack" (EBinOp "::" (EVar "v") (EFieldAccess (EVar "w") "stack"))) (fa "frames" (EBinOp "::" (EApp (EApp (EVar "Visit") (EVar "v")) (EApp (EApp (EVar "successors") (EVar "v")) (EVar "g"))) (EFieldAccess (EVar "w") "frames"))))))
(DTypeSig false "follow" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k"))))))))
(DFunDef false "follow" ((PVar "g") (PVar "v") (PVar "t") (PVar "w")) (EMatch (EApp (EApp (EVar "Map.get") (EVar "t")) (EFieldAccess (EVar "w") "marks")) (arm (PCon "None") () (EApp (EApp (EApp (EVar "enter") (EVar "g")) (EVar "t")) (EVar "w"))) (arm (PCon "Some" (PCon "Open" (PVar "n") PWild)) () (EApp (EApp (EApp (EVar "lowerTo") (EVar "v")) (EVar "n")) (EVar "w"))) (arm (PCon "Some" (PCon "Done")) () (EVar "w"))))
(DTypeSig false "lowerTo" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k")))))))
(DFunDef false "lowerTo" ((PVar "v") (PVar "n") (PVar "w")) (ERecordUpdate (EVar "w") ((fa "marks" (EApp (EApp (EApp (EVar "Map.adjust") (EApp (EVar "lowerMark") (EVar "n"))) (EVar "v")) (EFieldAccess (EVar "w") "marks"))))))
(DTypeSig false "lowerMark" (TyFun (TyCon "Int") (TyFun (TyCon "Mark") (TyCon "Mark"))))
(DFunDef false "lowerMark" ((PVar "n") (PCon "Open" (PVar "m") (PVar "low"))) (EApp (EApp (EVar "Open") (EVar "m")) (EApp (EApp (EVar "min") (EVar "n")) (EVar "low"))))
(DFunDef false "lowerMark" (PWild (PCon "Done")) (EVar "Done"))
(DTypeSig false "finish" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Frame") (TyVar "k"))) (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k")))))))
(DFunDef false "finish" ((PVar "v") (PVar "rest") (PVar "w")) (EMatch (EApp (EApp (EApp (EVar "Map.getOr") (EVar "Done")) (EVar "v")) (EFieldAccess (EVar "w") "marks")) (arm (PCon "Open" (PVar "n") (PVar "low")) ((GBool (EBinOp "==" (EVar "n") (EVar "low")))) (ERecordUpdate (EVar "w") ((fa "frames" (EBinOp "::" (EApp (EApp (EVar "Close") (EVar "v")) (EListLit)) (EVar "rest")))))) (arm (PCon "Open" PWild (PVar "low")) () (EApp (EApp (EApp (EVar "returnFrom") (EVar "low")) (EVar "rest")) (EVar "w"))) (arm (PCon "Done") () (ERecordUpdate (EVar "w") ((fa "frames" (EVar "rest")))))))
(DTypeSig false "returnFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Frame") (TyVar "k"))) (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k")))))))
(DFunDef false "returnFrom" ((PVar "low") (PAs "rest" (PCons (PCon "Visit" (PVar "u") PWild) PWild)) (PVar "w")) (EApp (EApp (EApp (EVar "lowerTo") (EVar "u")) (EVar "low")) (ERecordUpdate (EVar "w") ((fa "frames" (EVar "rest"))))))
(DFunDef false "returnFrom" (PWild (PVar "rest") (PVar "w")) (ERecordUpdate (EVar "w") ((fa "frames" (EVar "rest")))))
(DTypeSig false "popOne" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Frame") (TyVar "k"))) (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k"))))))))
(DFunDef false "popOne" ((PVar "v") (PVar "acc") (PVar "rest") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "stack") (arm (PList) () (ERecordUpdate (EVar "w") ((fa "frames" (EVar "rest"))))) (arm (PCons (PVar "u") (PVar "us")) () (EBlock (DoLet false false (PVar "popped") (ERecordUpdate (EVar "w") ((fa "stack" (EVar "us")) (fa "marks" (EApp (EApp (EApp (EVar "Map.insert") (EVar "u")) (EVar "Done")) (EFieldAccess (EVar "w") "marks")))))) (DoExpr (EIf (EBinOp "==" (EVar "u") (EVar "v")) (ERecordUpdate (EVar "popped") ((fa "frames" (EVar "rest")) (fa "found" (EBinOp "::" (EApp (EVar "sort") (EBinOp "::" (EVar "u") (EVar "acc"))) (EFieldAccess (EVar "w") "found"))))) (ERecordUpdate (EVar "popped") ((fa "frames" (EBinOp "::" (EApp (EApp (EVar "Close") (EVar "v")) (EBinOp "::" (EVar "u") (EVar "acc"))) (EVar "rest")))))))))))
(DTypeSig true "topologicalSort" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyVar "k"))))))
(DFunDef false "topologicalSort" ((PVar "g")) (EBlock (DoLet false false (PVar "groups") (EApp (EVar "stronglyConnected") (EVar "g"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loop") (EApp (EVar "atCycle") (EVar "g"))) (EVar "dropFirst")) (EVar "groups")) (arm (PCons (PVar "cycle") PWild) () (EApp (EVar "Err") (EVar "cycle"))) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EVar "reverseOnto") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "loop") (EBinOp "<<" (EVar "isEmpty") (EVar "fst"))) (EVar "moveNode")) (ETuple (EVar "groups") (EListLit))))) (EListLit))))))))
(DTypeSig false "atCycle" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))) (TyCon "Bool")))))
(DFunDef false "atCycle" (PWild (PList)) (EVar "True"))
(DFunDef false "atCycle" ((PVar "g") (PCons (PVar "group") PWild)) (EApp (EApp (EVar "isCycle") (EVar "g")) (EVar "group")))
(DTypeSig false "isCycle" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyCon "Bool")))))
(DFunDef false "isCycle" (PWild (PList)) (EVar "False"))
(DFunDef false "isCycle" ((PVar "g") (PList (PVar "v"))) (EApp (EApp (EVar "elem") (EVar "v")) (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EVar "v")) (EVar "g"))))
(DFunDef false "isCycle" (PWild PWild) (EVar "True"))
(DTypeSig false "dropFirst" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "dropFirst" ((PList)) (EListLit))
(DFunDef false "dropFirst" ((PCons PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig false "moveNode" (TyFun (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyVar "k"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyVar "k")))))
(DFunDef false "moveNode" ((PTuple (PList) (PVar "acc"))) (ETuple (EListLit) (EVar "acc")))
(DFunDef false "moveNode" ((PTuple (PCons (PList) (PVar "groups")) (PVar "acc"))) (ETuple (EVar "groups") (EVar "acc")))
(DFunDef false "moveNode" ((PTuple (PCons (PCons (PVar "v") (PVar "vs")) (PVar "groups")) (PVar "acc"))) (ETuple (EBinOp "::" (EVar "vs") (EVar "groups")) (EBinOp "::" (EVar "v") (EVar "acc"))))
(DTypeSig true "transpose" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))))))
(DFunDef false "transpose" ((PVar "g")) (EBlock (DoLet false false (PVar "start") (ETuple (EApp (EApp (EVar "Map.mapWithKey") (ELam (PWild PWild) (EVar "Set.empty"))) (EVar "g")) (EApp (EVar "Map.entries") (EVar "g")))) (DoExpr (EApp (EApp (EVar "Map.mapWithKey") (ELam (PWild (PVar "s")) (EApp (EVar "toList") (EVar "s")))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "loop") (EBinOp "<<" (EVar "isEmpty") (EVar "snd"))) (EVar "reverseEdge")) (EVar "start")))))))
(DTypeSig false "reverseEdge" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Set") (TyVar "k"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyVar "k"))))) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Set") (TyVar "k"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyVar "k"))))))))
(DFunDef false "reverseEdge" ((PTuple (PVar "m") (PList))) (ETuple (EVar "m") (EListLit)))
(DFunDef false "reverseEdge" ((PTuple (PVar "m") (PCons (PTuple PWild (PList)) (PVar "pending")))) (ETuple (EVar "m") (EVar "pending")))
(DFunDef false "reverseEdge" ((PTuple (PVar "m") (PCons (PTuple (PVar "from") (PCons (PVar "to") (PVar "tos"))) (PVar "pending")))) (ETuple (EApp (EApp (EApp (EVar "Map.alter") (EApp (EVar "addSource") (EVar "from"))) (EVar "to")) (EVar "m")) (EBinOp "::" (ETuple (EVar "from") (EVar "tos")) (EVar "pending"))))
(DTypeSig false "addSource" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Set") (TyVar "k"))) (TyApp (TyCon "Option") (TyApp (TyCon "Set") (TyVar "k")))))))
(DFunDef false "addSource" ((PVar "from") (PCon "None")) (EApp (EVar "Some") (EApp (EVar "Set.singleton") (EVar "from"))))
(DFunDef false "addSource" ((PVar "from") (PCon "Some" (PVar "s"))) (EApp (EVar "Some") (EApp (EApp (EVar "Set.insert") (EVar "from")) (EVar "s"))))
# MARK
(DUse false (UseGroup ("list") ((mem "sort" false))))
(DUse false (UseGroup ("map") ((mem "Map" false))))
(DUse false (UseAlias ("map") "Map"))
(DUse false (UseGroup ("set") ((mem "Set" false))))
(DUse false (UseAlias ("set") "Set"))
(DTypeSig false "loop" (TyFun (TyFun (TyVar "s") (TyCon "Bool")) (TyFun (TyFun (TyVar "s") (TyVar "s")) (TyFun (TyVar "s") (TyVar "s")))))
(DFunDef false "loop" ((PVar "done") (PVar "step") (PVar "st0")) (ELetGroup ((lgb "go" (clause ((PVar "d") (PVar "st")) (EIf (EApp (EVar "done") (EVar "st")) (EVar "st") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "d") (ELit (LInt 1)))) (EApp (EApp (EVar "levels") (EVar "d")) (EVar "st")))))) (lgb "levels" (clause ((PVar "d") (PVar "st")) (EIf (EApp (EVar "done") (EVar "st")) (EVar "st") (EIf (EBinOp "==" (EVar "d") (ELit (LInt 0))) (EApp (EApp (EVar "chunk") (ELit (LInt 256))) (EVar "st")) (EIf (EVar "otherwise") (EApp (EApp (EVar "levels") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EApp (EApp (EVar "levels") (EBinOp "-" (EVar "d") (ELit (LInt 1)))) (EVar "st"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (lgb "chunk" (clause ((PVar "k") (PVar "st")) (EIf (EBinOp "||" (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EApp (EVar "done") (EVar "st"))) (EVar "st") (EApp (EApp (EVar "chunk") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EVar "step") (EVar "st"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "st0"))))
(DTypeSig false "successors" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyVar "k"))))))
(DFunDef false "successors" ((PVar "v") (PVar "g")) (EApp (EDictApp "ascendingOnce") (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EVar "v")) (EVar "g"))))
(DTypeSig false "ascendingOnce" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k")))))
(DFunDef false "ascendingOnce" ((PList)) (EListLit))
(DFunDef false "ascendingOnce" ((PList (PVar "x"))) (EListLit (EVar "x")))
(DFunDef false "ascendingOnce" ((PVar "xs")) (EApp (EMethodRef "toList") (EApp (EVar "Set.fromList") (EVar "xs"))))
(DTypeSig false "reverseOnto" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "reverseOnto" ((PVar "xs") (PVar "acc")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "loop") (EBinOp "<<" (EMethodRef "isEmpty") (EVar "fst"))) (EVar "moveOne")) (ETuple (EVar "xs") (EVar "acc")))))
(DTypeSig false "moveOne" (TyFun (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))) (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "moveOne" ((PTuple (PList) (PVar "acc"))) (ETuple (EListLit) (EVar "acc")))
(DFunDef false "moveOne" ((PTuple (PCons (PVar "x") (PVar "xs")) (PVar "acc"))) (ETuple (EVar "xs") (EBinOp "::" (EVar "x") (EVar "acc"))))
(DTypeSig true "reachable" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "Set") (TyVar "k"))))))
(DFunDef false "reachable" ((PVar "starts") (PVar "g")) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "loop") (EBinOp "<<" (EMethodRef "isEmpty") (EVar "snd"))) (EApp (EDictApp "reachStep") (EVar "g"))) (ETuple (EVar "Set.empty") (EListLit (EVar "starts"))))))
(DTypeSig false "reachStep" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyTuple (TyApp (TyCon "Set") (TyVar "k")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k")))) (TyTuple (TyApp (TyCon "Set") (TyVar "k")) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))))))))
(DFunDef false "reachStep" (PWild (PTuple (PVar "seen") (PList))) (ETuple (EVar "seen") (EListLit)))
(DFunDef false "reachStep" (PWild (PTuple (PVar "seen") (PCons (PList) (PVar "pending")))) (ETuple (EVar "seen") (EVar "pending")))
(DFunDef false "reachStep" ((PVar "g") (PTuple (PVar "seen") (PCons (PCons (PVar "v") (PVar "vs")) (PVar "pending")))) (EIf (EApp (EApp (EVar "Set.has") (EVar "v")) (EVar "seen")) (ETuple (EVar "seen") (EBinOp "::" (EVar "vs") (EVar "pending"))) (EIf (EVar "otherwise") (ETuple (EApp (EApp (EVar "Set.insert") (EVar "v")) (EVar "seen")) (EBinOp "::" (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EVar "v")) (EVar "g")) (EBinOp "::" (EVar "vs") (EVar "pending")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DData Private "Frame" ("k") ((variant "Visit" (ConPos (TyVar "k") (TyApp (TyCon "List") (TyVar "k")))) (variant "Close" (ConPos (TyVar "k") (TyApp (TyCon "List") (TyVar "k"))))) ())
(DData Private "Mark" () ((variant "Open" (ConPos (TyCon "Int") (TyCon "Int"))) (variant "Done" (ConPos))) ())
(DData Private "Walk" ("k") ((variant "Walk" (ConNamed (field "roots" (TyApp (TyCon "List") (TyVar "k"))) (field "frames" (TyApp (TyCon "List") (TyApp (TyCon "Frame") (TyVar "k")))) (field "next" (TyCon "Int")) (field "marks" (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyCon "Mark"))) (field "stack" (TyApp (TyCon "List") (TyVar "k"))) (field "found" (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))))))) ())
(DTypeSig true "stronglyConnected" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))))))
(DFunDef false "stronglyConnected" ((PVar "g")) (EBlock (DoLet false false (PVar "start") (ERecordCreate "Walk" ((fa "roots" (EApp (EVar "Map.keys") (EVar "g"))) (fa "frames" (EListLit)) (fa "next" (ELit (LInt 0))) (fa "marks" (EVar "Map.empty")) (fa "stack" (EListLit)) (fa "found" (EListLit))))) (DoExpr (EApp (EApp (EVar "reverseOnto") (EFieldAccess (EApp (EApp (EApp (EVar "loop") (EVar "walkDone")) (EApp (EDictApp "walkStep") (EVar "g"))) (EVar "start")) "found")) (EListLit)))))
(DTypeSig false "walkDone" (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyCon "Bool")))
(DFunDef false "walkDone" ((PVar "w")) (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "w") "roots")) (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "w") "frames"))))
(DTypeSig false "walkStep" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k"))))))
(DFunDef false "walkStep" ((PVar "g") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "frames") (arm (PList) () (EMatch (EFieldAccess (EVar "w") "roots") (arm (PList) () (EVar "w")) (arm (PCons (PVar "r") (PVar "rs")) () (EIf (EApp (EApp (EVar "Map.has") (EVar "r")) (EFieldAccess (EVar "w") "marks")) (ERecordUpdate (EVar "w") ((fa "roots" (EVar "rs")))) (EApp (EApp (EApp (EDictApp "enter") (EVar "g")) (EVar "r")) (ERecordUpdate (EVar "w") ((fa "roots" (EVar "rs"))))))))) (arm (PCons (PCon "Visit" (PVar "v") (PList)) (PVar "rest")) () (EApp (EApp (EApp (EDictApp "finish") (EVar "v")) (EVar "rest")) (EVar "w"))) (arm (PCons (PCon "Visit" (PVar "v") (PCons (PVar "t") (PVar "ts"))) (PVar "rest")) () (EApp (EApp (EApp (EApp (EDictApp "follow") (EVar "g")) (EVar "v")) (EVar "t")) (ERecordUpdate (EVar "w") ((fa "frames" (EBinOp "::" (EApp (EApp (EVar "Visit") (EVar "v")) (EVar "ts")) (EVar "rest"))))))) (arm (PCons (PCon "Close" (PVar "v") (PVar "acc")) (PVar "rest")) () (EApp (EApp (EApp (EApp (EDictApp "popOne") (EVar "v")) (EVar "acc")) (EVar "rest")) (EVar "w")))))
(DTypeSig false "enter" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k")))))))
(DFunDef false "enter" ((PVar "g") (PVar "v") (PVar "w")) (ERecordUpdate (EVar "w") ((fa "next" (EBinOp "+" (EFieldAccess (EVar "w") "next") (ELit (LInt 1)))) (fa "marks" (EApp (EApp (EApp (EVar "Map.insert") (EVar "v")) (EApp (EApp (EVar "Open") (EFieldAccess (EVar "w") "next")) (EFieldAccess (EVar "w") "next"))) (EFieldAccess (EVar "w") "marks"))) (fa "stack" (EBinOp "::" (EVar "v") (EFieldAccess (EVar "w") "stack"))) (fa "frames" (EBinOp "::" (EApp (EApp (EVar "Visit") (EVar "v")) (EApp (EApp (EDictApp "successors") (EVar "v")) (EVar "g"))) (EFieldAccess (EVar "w") "frames"))))))
(DTypeSig false "follow" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k"))))))))
(DFunDef false "follow" ((PVar "g") (PVar "v") (PVar "t") (PVar "w")) (EMatch (EApp (EApp (EVar "Map.get") (EVar "t")) (EFieldAccess (EVar "w") "marks")) (arm (PCon "None") () (EApp (EApp (EApp (EDictApp "enter") (EVar "g")) (EVar "t")) (EVar "w"))) (arm (PCon "Some" (PCon "Open" (PVar "n") PWild)) () (EApp (EApp (EApp (EDictApp "lowerTo") (EVar "v")) (EVar "n")) (EVar "w"))) (arm (PCon "Some" (PCon "Done")) () (EVar "w"))))
(DTypeSig false "lowerTo" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k")))))))
(DFunDef false "lowerTo" ((PVar "v") (PVar "n") (PVar "w")) (ERecordUpdate (EVar "w") ((fa "marks" (EApp (EApp (EApp (EVar "Map.adjust") (EApp (EVar "lowerMark") (EVar "n"))) (EVar "v")) (EFieldAccess (EVar "w") "marks"))))))
(DTypeSig false "lowerMark" (TyFun (TyCon "Int") (TyFun (TyCon "Mark") (TyCon "Mark"))))
(DFunDef false "lowerMark" ((PVar "n") (PCon "Open" (PVar "m") (PVar "low"))) (EApp (EApp (EVar "Open") (EVar "m")) (EApp (EApp (EMethodRef "min") (EVar "n")) (EVar "low"))))
(DFunDef false "lowerMark" (PWild (PCon "Done")) (EVar "Done"))
(DTypeSig false "finish" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Frame") (TyVar "k"))) (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k")))))))
(DFunDef false "finish" ((PVar "v") (PVar "rest") (PVar "w")) (EMatch (EApp (EApp (EApp (EVar "Map.getOr") (EVar "Done")) (EVar "v")) (EFieldAccess (EVar "w") "marks")) (arm (PCon "Open" (PVar "n") (PVar "low")) ((GBool (EBinOp "==" (EVar "n") (EVar "low")))) (ERecordUpdate (EVar "w") ((fa "frames" (EBinOp "::" (EApp (EApp (EVar "Close") (EVar "v")) (EListLit)) (EVar "rest")))))) (arm (PCon "Open" PWild (PVar "low")) () (EApp (EApp (EApp (EDictApp "returnFrom") (EVar "low")) (EVar "rest")) (EVar "w"))) (arm (PCon "Done") () (ERecordUpdate (EVar "w") ((fa "frames" (EVar "rest")))))))
(DTypeSig false "returnFrom" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Frame") (TyVar "k"))) (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k")))))))
(DFunDef false "returnFrom" ((PVar "low") (PAs "rest" (PCons (PCon "Visit" (PVar "u") PWild) PWild)) (PVar "w")) (EApp (EApp (EApp (EDictApp "lowerTo") (EVar "u")) (EVar "low")) (ERecordUpdate (EVar "w") ((fa "frames" (EVar "rest"))))))
(DFunDef false "returnFrom" (PWild (PVar "rest") (PVar "w")) (ERecordUpdate (EVar "w") ((fa "frames" (EVar "rest")))))
(DTypeSig false "popOne" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Frame") (TyVar "k"))) (TyFun (TyApp (TyCon "Walk") (TyVar "k")) (TyApp (TyCon "Walk") (TyVar "k"))))))))
(DFunDef false "popOne" ((PVar "v") (PVar "acc") (PVar "rest") (PVar "w")) (EMatch (EFieldAccess (EVar "w") "stack") (arm (PList) () (ERecordUpdate (EVar "w") ((fa "frames" (EVar "rest"))))) (arm (PCons (PVar "u") (PVar "us")) () (EBlock (DoLet false false (PVar "popped") (ERecordUpdate (EVar "w") ((fa "stack" (EVar "us")) (fa "marks" (EApp (EApp (EApp (EVar "Map.insert") (EVar "u")) (EVar "Done")) (EFieldAccess (EVar "w") "marks")))))) (DoExpr (EIf (EBinOp "==" (EVar "u") (EVar "v")) (ERecordUpdate (EVar "popped") ((fa "frames" (EVar "rest")) (fa "found" (EBinOp "::" (EApp (EVar "sort") (EBinOp "::" (EVar "u") (EVar "acc"))) (EFieldAccess (EVar "w") "found"))))) (ERecordUpdate (EVar "popped") ((fa "frames" (EBinOp "::" (EApp (EApp (EVar "Close") (EVar "v")) (EBinOp "::" (EVar "u") (EVar "acc"))) (EVar "rest")))))))))))
(DTypeSig true "topologicalSort" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyApp (TyCon "Result") (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyVar "k"))))))
(DFunDef false "topologicalSort" ((PVar "g")) (EBlock (DoLet false false (PVar "groups") (EApp (EDictApp "stronglyConnected") (EVar "g"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "loop") (EApp (EDictApp "atCycle") (EVar "g"))) (EVar "dropFirst")) (EVar "groups")) (arm (PCons (PVar "cycle") PWild) () (EApp (EVar "Err") (EVar "cycle"))) (arm (PList) () (EApp (EVar "Ok") (EApp (EApp (EVar "reverseOnto") (EApp (EVar "snd") (EApp (EApp (EApp (EVar "loop") (EBinOp "<<" (EMethodRef "isEmpty") (EVar "fst"))) (EVar "moveNode")) (ETuple (EVar "groups") (EListLit))))) (EListLit))))))))
(DTypeSig false "atCycle" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))) (TyCon "Bool")))))
(DFunDef false "atCycle" (PWild (PList)) (EVar "True"))
(DFunDef false "atCycle" ((PVar "g") (PCons (PVar "group") PWild)) (EApp (EApp (EDictApp "isCycle") (EVar "g")) (EVar "group")))
(DTypeSig false "isCycle" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyFun (TyApp (TyCon "List") (TyVar "k")) (TyCon "Bool")))))
(DFunDef false "isCycle" (PWild (PList)) (EVar "False"))
(DFunDef false "isCycle" ((PVar "g") (PList (PVar "v"))) (EApp (EApp (EDictApp "elem") (EVar "v")) (EApp (EApp (EApp (EVar "Map.getOr") (EListLit)) (EVar "v")) (EVar "g"))))
(DFunDef false "isCycle" (PWild PWild) (EVar "True"))
(DTypeSig false "dropFirst" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "dropFirst" ((PList)) (EListLit))
(DFunDef false "dropFirst" ((PCons PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig false "moveNode" (TyFun (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyVar "k"))) (TyTuple (TyApp (TyCon "List") (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyCon "List") (TyVar "k")))))
(DFunDef false "moveNode" ((PTuple (PList) (PVar "acc"))) (ETuple (EListLit) (EVar "acc")))
(DFunDef false "moveNode" ((PTuple (PCons (PList) (PVar "groups")) (PVar "acc"))) (ETuple (EVar "groups") (EVar "acc")))
(DFunDef false "moveNode" ((PTuple (PCons (PCons (PVar "v") (PVar "vs")) (PVar "groups")) (PVar "acc"))) (ETuple (EBinOp "::" (EVar "vs") (EVar "groups")) (EBinOp "::" (EVar "v") (EVar "acc"))))
(DTypeSig true "transpose" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))) (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "List") (TyVar "k"))))))
(DFunDef false "transpose" ((PVar "g")) (EBlock (DoLet false false (PVar "start") (ETuple (EApp (EApp (EVar "Map.mapWithKey") (ELam (PWild PWild) (EVar "Set.empty"))) (EVar "g")) (EApp (EVar "Map.entries") (EVar "g")))) (DoExpr (EApp (EApp (EVar "Map.mapWithKey") (ELam (PWild (PVar "s")) (EApp (EMethodRef "toList") (EVar "s")))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "loop") (EBinOp "<<" (EMethodRef "isEmpty") (EVar "snd"))) (EDictApp "reverseEdge")) (EVar "start")))))))
(DTypeSig false "reverseEdge" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Set") (TyVar "k"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyVar "k"))))) (TyTuple (TyApp (TyApp (TyCon "Map") (TyVar "k")) (TyApp (TyCon "Set") (TyVar "k"))) (TyApp (TyCon "List") (TyTuple (TyVar "k") (TyApp (TyCon "List") (TyVar "k"))))))))
(DFunDef false "reverseEdge" ((PTuple (PVar "m") (PList))) (ETuple (EVar "m") (EListLit)))
(DFunDef false "reverseEdge" ((PTuple (PVar "m") (PCons (PTuple PWild (PList)) (PVar "pending")))) (ETuple (EVar "m") (EVar "pending")))
(DFunDef false "reverseEdge" ((PTuple (PVar "m") (PCons (PTuple (PVar "from") (PCons (PVar "to") (PVar "tos"))) (PVar "pending")))) (ETuple (EApp (EApp (EApp (EVar "Map.alter") (EApp (EDictApp "addSource") (EVar "from"))) (EVar "to")) (EVar "m")) (EBinOp "::" (ETuple (EVar "from") (EVar "tos")) (EVar "pending"))))
(DTypeSig false "addSource" (TyConstrained ((cstr "Ord" (TyVar "k"))) (TyFun (TyVar "k") (TyFun (TyApp (TyCon "Option") (TyApp (TyCon "Set") (TyVar "k"))) (TyApp (TyCon "Option") (TyApp (TyCon "Set") (TyVar "k")))))))
(DFunDef false "addSource" ((PVar "from") (PCon "None")) (EApp (EVar "Some") (EApp (EVar "Set.singleton") (EVar "from"))))
(DFunDef false "addSource" ((PVar "from") (PCon "Some" (PVar "s"))) (EApp (EVar "Some") (EApp (EApp (EVar "Set.insert") (EVar "from")) (EVar "s"))))
