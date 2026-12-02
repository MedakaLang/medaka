# META
source_lines=317
stages=DESUGAR,MARK
# SOURCE
{- | Lazy, reusable sequences of values.

   A sequence computes each step when `next` requests it. Steps are not
   memoized, so observing the same sequence twice recomputes its steps.
   Generators and transformations are pure. Consumers such as `fold` and
   `find` may use effectful callbacks.

   A sequence is `Foldable`, so the prelude's `find`, `any`, `all`, `elem`,
   `sum` and `length` apply to it, and `++` appends two sequences.

   Import with `import seq as S` to distinguish sequence operations from
   list operations. -}

import core as Core

{- | A sequence whose elements are produced on demand. -}
export data Seq a = Seq (Unit -> Option (a, Seq a))

-- # Construction

{- | A sequence generated from an initial state.

   The generator runs when an element is requested. It returns an element
   and the next state, or `None` to end the sequence.

   > toList (unfold (n => if n > 3 then None else Some (n, n + 1)) 1)
   [1, 2, 3] -}
export
unfold : (s -> Option (a, s)) -> s -> Seq a
unfold step state = Seq (_ =>
  Core.map ((value, nextState) => (value, unfold step nextState)) (step state))

{- | A sequence containing the elements of a list in order.

   > toList (fromList [1, 2, 3])
   [1, 2, 3] -}
export
fromList : List a -> Seq a
fromList [] = Seq (_ => None)
fromList (value :: rest) = Seq (_ => Some (value, fromList rest))

-- # Generators

{- | A sequence of the integers from `lo` up to, but not including, `hi`.

   It is empty when `lo` is not below `hi`.

   > toList (range 2 5)
   [2, 3, 4] -}
export
range : Int -> Int -> Seq Int
range lo hi = unfold (i => if i >= hi then None else Some (i, i + 1)) lo

{- | A sequence of `x`, `f x`, `f (f x)`, and so on.

   The sequence is infinite, so take a prefix with `take` or stop at an
   early-exit consumer such as `find`.

   > toList (take 4 (iterate (x => x * 2) 1))
   [1, 2, 4, 8] -}
export
iterate : (a -> a) -> a -> Seq a
iterate f x = Seq (_ => Some (x, iterate f (f x)))

{- | A sequence that repeats `x` forever.

   The sequence is infinite, so take a prefix with `take` before consuming it.

   > toList (take 3 (repeat 'x'))
   ['x', 'x', 'x'] -}
export
repeat : a -> Seq a
repeat x = Seq (_ => Some (x, repeat x))

{- | A sequence that repeats the elements of a source sequence.

   The result is empty when the source is empty. Otherwise it is infinite, so
   take a prefix with `take` before consuming it.

   > toList (take 5 (cycle (fromList [1, 2])))
   [1, 2, 1, 2, 1] -}
export
cycle : Seq a -> Seq a
cycle xs = Seq (_ => Core.map ((x, rest) => (x, rest ++ cycle xs)) (next xs))

-- # Observation

{- | The next element and the remaining sequence, or `None` at the end.

   > Core.map fst (next (fromList [4, 5]))
   Some 4 -}
export
next : Seq a -> Option (a, Seq a)
next (Seq step) = step ()

-- # Transformations

{- | A sequence of the results of applying a function to each element.

   The function runs only when the corresponding element is requested.

   > toList (map (n => n * 2) (fromList [1, 2, 3]))
   [2, 4, 6] -}
export
map : (a -> b) -> Seq a -> Seq b
map f source =
  Seq (_ => Core.map ((value, rest) => (f value, map f rest)) (next source))

{- | A sequence containing the elements that satisfy a predicate.

   Elements are examined as they are requested.

   > toList (filter (n => n > 2) (fromList [1, 2, 3, 4]))
   [3, 4] -}
export
filter : (a -> Bool) -> Seq a -> Seq a
filter predicate source = Seq (_ => filterStep predicate source)

filterStep : (a -> Bool) -> Seq a -> Option (a, Seq a)
filterStep predicate source =
  Core.map
    ((value, rest) => (value, filter predicate rest))
    (search predicate source)

{- | A sequence containing at most the first `n` elements.

   A non-positive `n` produces an empty sequence without examining the source.

   > toList (take 3 (unfold (n => Some (n, n + 1)) 10))
   [10, 11, 12] -}
export
take : Int -> Seq a -> Seq a
take n source =
  if n <= 0 then
    Seq (_ => None)
  else
    Seq (_ =>
      Core.map ((value, rest) => (value, take (n - 1) rest)) (next source))

-- # Consumption

{- | The elements of a finite sequence as a list.

   This consumes the entire sequence. It does not return for an infinite
   sequence.

   > toList (take 2 (fromList [1, 2, 3]))
   [1, 2] -}
export
toList : Seq a -> List a
toList source =
  let blocks = fold (acc block => block :: acc) [] (unfold reversedBlock source)
  fold (acc block => Core.fold (xs x => x :: xs) acc block) [] (fromList blocks)

-- Reversing the order of both the blocks and their elements restores source
-- order. Each list fold visits at most 32 cells on the evaluator stack.
reversedBlock : Seq a -> Option (List a, Seq a)
reversedBlock source = match foldLeaf (acc x => x :: acc) 32 source []
  FoldDone [] => None
  FoldDone block => Some (block, fromList [])
  FoldMore rest block => Some (block, rest)

{- | Reduces a finite sequence from left to right.

   The callback receives the accumulator and the next element. This consumes
   the entire sequence.

   > fold (acc n => acc + n) 0 (fromList [1, 2, 3])
   6 -}
export
fold : (b -> a -> <e> b) -> b -> Seq a -> <e> b
fold f initial source = more 16 source initial
  where
    more size remaining acc = match foldChunk f size remaining acc
      FoldDone value => value
      FoldMore rest value => more (nextChunkSize size) rest value

data FoldProgress a b = FoldDone b | FoldMore (Seq a) b

-- The short leaves keep the evaluator's call depth bounded. Splitting a
-- range also prevents the number of pending calls from growing with its size.
foldChunk : (b -> a -> <e> b) -> Int -> Seq a -> b -> <e> FoldProgress a b
foldChunk f size source acc =
  if size <= 16 then
    foldLeaf f size source acc
  else
    let left = size / 2
    match foldChunk f left source acc
      FoldDone value => FoldDone value
      FoldMore rest value => foldChunk f (size - left) rest value

foldLeaf : (b -> a -> <e> b) -> Int -> Seq a -> b -> <e> FoldProgress a b
foldLeaf _ 0 source acc = FoldMore source acc
foldLeaf f count source acc = match next source
  None => FoldDone acc
  Some (value, rest) => foldLeaf f (count - 1) rest (f acc value)

nextChunkSize : Int -> Int
nextChunkSize size = if size < 1073741824 then size * 2 else size

data SearchProgress a = SearchEnd | SearchFound a (Seq a) | SearchMore (Seq a)

search : (a -> <e> Bool) -> Seq a -> <e> Option (a, Seq a)
search predicate source = more 16 source
  where
    more size remaining = match searchChunk predicate size remaining
      SearchEnd => None
      SearchFound value rest => Some (value, rest)
      SearchMore rest => more (nextChunkSize size) rest

searchChunk : (a -> <e> Bool) -> Int -> Seq a -> <e> SearchProgress a
searchChunk predicate size source =
  if size <= 16 then
    searchLeaf predicate size source
  else
    let left = size / 2
    match searchChunk predicate left source
      SearchMore rest => searchChunk predicate (size - left) rest
      result => result

searchLeaf : (a -> <e> Bool) -> Int -> Seq a -> <e> SearchProgress a
searchLeaf _ 0 source = SearchMore source
searchLeaf predicate count source = match next source
  None => SearchEnd
  Some (value, rest) =>
    if predicate value then
      SearchFound value rest
    else
      searchLeaf predicate (count - 1) rest

{- | The first element satisfying a predicate, or `None` at the end.

   Stops as soon as the predicate succeeds.

   > find (n => n > 2) (fromList [1, 2, 3, 4])
   Some 3 -}
export
find : (a -> <e> Bool) -> Seq a -> <e> Option a
find predicate source = Core.map fst (search predicate source)

{- | A sequence is `Foldable`.

   `find`, `any`, `all`, `elem`, `foldUntil` and `isEmpty` stop at the first
   decisive element, so they return on an infinite sequence. `length`, `sum`,
   `toList` and `fold` consume every element and do not return on one.

   > find (n => n > 10) (unfold (n => Some (n, n * 2)) 1)
   Some 16 -}
export impl Foldable Seq where
  fold f z s = fold f z s
  foldRight f z s = foldRightBlocks f z s
  foldMap f s =
    fold
      (acc m => append m acc)
      empty
      (fromList (fold (acc x => f x :: acc) [] s))
  foldUntil f z s = foldUntilSeq f z s
  toList s = toList s
  isEmpty s = isNone (next s)
  length s = fold (n _ => n + 1) 0 s

-- The reversed blocks of `toList`, walked last block first, call `f` on the
-- last element first.
foldRightBlocks : (a -> b -> <e> b) -> b -> Seq a -> <e> b
foldRightBlocks f z source =
  let blocks = fold (acc block => block :: acc) [] (unfold reversedBlock source)
  fold (acc block => Core.fold (a x => f x a) acc block) z (fromList blocks)

data UntilProgress a b = UntilDone b | UntilMore (Seq a) b

foldUntilSeq : (b -> a -> <e> ControlFlow b) -> b -> Seq a -> <e> b
foldUntilSeq f initial source = more 16 source initial
  where
    more size remaining acc = match untilChunk f size remaining acc
      UntilDone value => value
      UntilMore rest value => more (nextChunkSize size) rest value

untilChunk : (b -> a -> <e> ControlFlow b) ->
  Int ->
  Seq a ->
  b ->
  <e> UntilProgress a b
untilChunk f size source acc =
  if size <= 16 then
    untilLeaf f size source acc
  else
    let left = size / 2
    match untilChunk f left source acc
      UntilDone value => UntilDone value
      UntilMore rest value => untilChunk f (size - left) rest value

untilLeaf : (b -> a -> <e> ControlFlow b) ->
  Int ->
  Seq a ->
  b ->
  <e> UntilProgress a b
untilLeaf _ 0 source acc = UntilMore source acc
untilLeaf f count source acc = match next source
  None => UntilDone acc
  Some (value, rest) => match f acc value
    Continue acc1 => untilLeaf f (count - 1) rest acc1
    Break result => UntilDone result

{- | Neither argument is stepped until the result is. -}
export impl Semigroup (Seq a) where
  append xs ys = Seq (_ => match next xs
    None => next ys
    Some (x, rest) => Some (x, append rest ys))

export impl Monoid (Seq a) where
  empty = Seq (_ => None)

prop "fromList followed by toList preserves the list" (values : List Int) =
  toList (fromList values) == values

prop "mapping a finite sequence preserves its length" (values : List Int) =
  length (toList (map (+ 1) (fromList values))) == length values
# DESUGAR
(DUse false (UseAlias ("core") "Core"))
(DData Abstract "Seq" ("a") ((variant "Seq" (ConPos (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a")))))))) ())
(DTypeSig true "unfold" (TyFun (TyFun (TyVar "s") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyVar "s")))) (TyFun (TyVar "s") (TyApp (TyCon "Seq") (TyVar "a")))))
(DFunDef false "unfold" ((PVar "step") (PVar "state")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "value") (PVar "nextState"))) (ETuple (EVar "value") (EApp (EApp (EVar "unfold") (EVar "step")) (EVar "nextState"))))) (EApp (EVar "step") (EVar "state"))))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))
(DFunDef false "fromList" ((PList)) (EApp (EVar "Seq") (ELam (PWild) (EVar "None"))))
(DFunDef false "fromList" ((PCons (PVar "value") (PVar "rest"))) (EApp (EVar "Seq") (ELam (PWild) (EApp (EVar "Some") (ETuple (EVar "value") (EApp (EVar "fromList") (EVar "rest")))))))
(DTypeSig true "range" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Seq") (TyCon "Int")))))
(DFunDef false "range" ((PVar "lo") (PVar "hi")) (EApp (EApp (EVar "unfold") (ELam ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "i") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EVar "lo")))
(DTypeSig true "iterate" (TyFun (TyFun (TyVar "a") (TyVar "a")) (TyFun (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a")))))
(DFunDef false "iterate" ((PVar "f") (PVar "x")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EApp (EVar "iterate") (EVar "f")) (EApp (EVar "f") (EVar "x"))))))))
(DTypeSig true "repeat" (TyFun (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a"))))
(DFunDef false "repeat" ((PVar "x")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "repeat") (EVar "x")))))))
(DTypeSig true "cycle" (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))
(DFunDef false "cycle" ((PVar "xs")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "x") (PVar "rest"))) (ETuple (EVar "x") (EBinOp "++" (EVar "rest") (EApp (EVar "cycle") (EVar "xs")))))) (EApp (EVar "next") (EVar "xs"))))))
(DTypeSig true "next" (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a"))))))
(DFunDef false "next" ((PCon "Seq" (PVar "step"))) (EApp (EVar "step") (ELit LUnit)))
(DTypeSig true "map" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "b")))))
(DFunDef false "map" ((PVar "f") (PVar "source")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "value") (PVar "rest"))) (ETuple (EApp (EVar "f") (EVar "value")) (EApp (EApp (EVar "map") (EVar "f")) (EVar "rest"))))) (EApp (EVar "next") (EVar "source"))))))
(DTypeSig true "filter" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a")))))
(DFunDef false "filter" ((PVar "predicate") (PVar "source")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "filterStep") (EVar "predicate")) (EVar "source")))))
(DTypeSig false "filterStep" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a")))))))
(DFunDef false "filterStep" ((PVar "predicate") (PVar "source")) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "value") (PVar "rest"))) (ETuple (EVar "value") (EApp (EApp (EVar "filter") (EVar "predicate")) (EVar "rest"))))) (EApp (EApp (EVar "search") (EVar "predicate")) (EVar "source"))))
(DTypeSig true "take" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a")))))
(DFunDef false "take" ((PVar "n") (PVar "source")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Seq") (ELam (PWild) (EVar "None"))) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "value") (PVar "rest"))) (ETuple (EVar "value") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "next") (EVar "source")))))))
(DTypeSig true "toList" (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "toList" ((PVar "source")) (EBlock (DoLet false false (PVar "blocks") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "block")) (EBinOp "::" (EVar "block") (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "unfold") (EVar "reversedBlock")) (EVar "source")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "block")) (EApp (EApp (EApp (EVar "Core.fold") (ELam ((PVar "xs") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "xs")))) (EVar "acc")) (EVar "block")))) (EListLit)) (EApp (EVar "fromList") (EVar "blocks"))))))
(DTypeSig false "reversedBlock" (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))))
(DFunDef false "reversedBlock" ((PVar "source")) (EMatch (EApp (EApp (EApp (EApp (EVar "foldLeaf") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "acc")))) (ELit (LInt 32))) (EVar "source")) (EListLit)) (arm (PCon "FoldDone" (PList)) () (EVar "None")) (arm (PCon "FoldDone" (PVar "block")) () (EApp (EVar "Some") (ETuple (EVar "block") (EApp (EVar "fromList") (EListLit))))) (arm (PCon "FoldMore" (PVar "rest") (PVar "block")) () (EApp (EVar "Some") (ETuple (EVar "block") (EVar "rest"))))))
(DTypeSig true "fold" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "fold" ((PVar "f") (PVar "initial") (PVar "source")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "remaining") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "foldChunk") (EVar "f")) (EVar "size")) (EVar "remaining")) (EVar "acc")) (arm (PCon "FoldDone" (PVar "value")) () (EVar "value")) (arm (PCon "FoldMore" (PVar "rest") (PVar "value")) () (EApp (EApp (EApp (EVar "more") (EApp (EVar "nextChunkSize") (EVar "size"))) (EVar "rest")) (EVar "value"))))))) (EApp (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "source")) (EVar "initial"))))
(DData Private "FoldProgress" ("a" "b") ((variant "FoldDone" (ConPos (TyVar "b"))) (variant "FoldMore" (ConPos (TyApp (TyCon "Seq") (TyVar "a")) (TyVar "b")))) ())
(DTypeSig false "foldChunk" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "FoldProgress") (TyVar "a")) (TyVar "b"))))))))
(DFunDef false "foldChunk" ((PVar "f") (PVar "size") (PVar "source") (PVar "acc")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EApp (EVar "foldLeaf") (EVar "f")) (EVar "size")) (EVar "source")) (EVar "acc")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "foldChunk") (EVar "f")) (EVar "left")) (EVar "source")) (EVar "acc")) (arm (PCon "FoldDone" (PVar "value")) () (EApp (EVar "FoldDone") (EVar "value"))) (arm (PCon "FoldMore" (PVar "rest") (PVar "value")) () (EApp (EApp (EApp (EApp (EVar "foldChunk") (EVar "f")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "rest")) (EVar "value"))))))))
(DTypeSig false "foldLeaf" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "FoldProgress") (TyVar "a")) (TyVar "b"))))))))
(DFunDef false "foldLeaf" (PWild (PLit (LInt 0)) (PVar "source") (PVar "acc")) (EApp (EApp (EVar "FoldMore") (EVar "source")) (EVar "acc")))
(DFunDef false "foldLeaf" ((PVar "f") (PVar "count") (PVar "source") (PVar "acc")) (EMatch (EApp (EVar "next") (EVar "source")) (arm (PCon "None") () (EApp (EVar "FoldDone") (EVar "acc"))) (arm (PCon "Some" (PTuple (PVar "value") (PVar "rest"))) () (EApp (EApp (EApp (EApp (EVar "foldLeaf") (EVar "f")) (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "value"))))))
(DTypeSig false "nextChunkSize" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "nextChunkSize" ((PVar "size")) (EIf (EBinOp "<" (EVar "size") (ELit (LInt 1073741824))) (EBinOp "*" (EVar "size") (ELit (LInt 2))) (EVar "size")))
(DData Private "SearchProgress" ("a") ((variant "SearchEnd" (ConPos)) (variant "SearchFound" (ConPos (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a")))) (variant "SearchMore" (ConPos (TyApp (TyCon "Seq") (TyVar "a"))))) ())
(DTypeSig false "search" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a"))))))))
(DFunDef false "search" ((PVar "predicate") (PVar "source")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "remaining")) (EMatch (EApp (EApp (EApp (EVar "searchChunk") (EVar "predicate")) (EVar "size")) (EVar "remaining")) (arm (PCon "SearchEnd") () (EVar "None")) (arm (PCon "SearchFound" (PVar "value") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "value") (EVar "rest")))) (arm (PCon "SearchMore" (PVar "rest")) () (EApp (EApp (EVar "more") (EApp (EVar "nextChunkSize") (EVar "size"))) (EVar "rest"))))))) (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "source"))))
(DTypeSig false "searchChunk" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "SearchProgress") (TyVar "a")))))))
(DFunDef false "searchChunk" ((PVar "predicate") (PVar "size") (PVar "source")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "searchLeaf") (EVar "predicate")) (EVar "size")) (EVar "source")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "searchChunk") (EVar "predicate")) (EVar "left")) (EVar "source")) (arm (PCon "SearchMore" (PVar "rest")) () (EApp (EApp (EApp (EVar "searchChunk") (EVar "predicate")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "rest"))) (arm (PVar "result") () (EVar "result")))))))
(DTypeSig false "searchLeaf" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "SearchProgress") (TyVar "a")))))))
(DFunDef false "searchLeaf" (PWild (PLit (LInt 0)) (PVar "source")) (EApp (EVar "SearchMore") (EVar "source")))
(DFunDef false "searchLeaf" ((PVar "predicate") (PVar "count") (PVar "source")) (EMatch (EApp (EVar "next") (EVar "source")) (arm (PCon "None") () (EVar "SearchEnd")) (arm (PCon "Some" (PTuple (PVar "value") (PVar "rest"))) () (EIf (EApp (EVar "predicate") (EVar "value")) (EApp (EApp (EVar "SearchFound") (EVar "value")) (EVar "rest")) (EApp (EApp (EApp (EVar "searchLeaf") (EVar "predicate")) (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig true "find" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "find" ((PVar "predicate") (PVar "source")) (EApp (EApp (EVar "Core.map") (EVar "fst")) (EApp (EApp (EVar "search") (EVar "predicate")) (EVar "source"))))
(DImpl true "Foldable" ((TyCon "Seq")) () ((im "fold" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "fold") (EVar "f")) (EVar "z")) (EVar "s"))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldRightBlocks") (EVar "f")) (EVar "z")) (EVar "s"))) (im "foldMap" ((PVar "f") (PVar "s")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EVar "append") (EVar "m")) (EVar "acc")))) (EVar "empty")) (EApp (EVar "fromList") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "s"))))) (im "foldUntil" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldUntilSeq") (EVar "f")) (EVar "z")) (EVar "s"))) (im "toList" ((PVar "s")) (EApp (EVar "toList") (EVar "s"))) (im "isEmpty" ((PVar "s")) (EApp (EVar "isNone") (EApp (EVar "next") (EVar "s")))) (im "length" ((PVar "s")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") PWild) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "s")))))
(DTypeSig false "foldRightBlocks" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldRightBlocks" ((PVar "f") (PVar "z") (PVar "source")) (EBlock (DoLet false false (PVar "blocks") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "block")) (EBinOp "::" (EVar "block") (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "unfold") (EVar "reversedBlock")) (EVar "source")))) (DoExpr (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "block")) (EApp (EApp (EApp (EVar "Core.fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EVar "f") (EVar "x")) (EVar "a")))) (EVar "acc")) (EVar "block")))) (EVar "z")) (EApp (EVar "fromList") (EVar "blocks"))))))
(DData Private "UntilProgress" ("a" "b") ((variant "UntilDone" (ConPos (TyVar "b"))) (variant "UntilMore" (ConPos (TyApp (TyCon "Seq") (TyVar "a")) (TyVar "b")))) ())
(DTypeSig false "foldUntilSeq" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldUntilSeq" ((PVar "f") (PVar "initial") (PVar "source")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "remaining") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "untilChunk") (EVar "f")) (EVar "size")) (EVar "remaining")) (EVar "acc")) (arm (PCon "UntilDone" (PVar "value")) () (EVar "value")) (arm (PCon "UntilMore" (PVar "rest") (PVar "value")) () (EApp (EApp (EApp (EVar "more") (EApp (EVar "nextChunkSize") (EVar "size"))) (EVar "rest")) (EVar "value"))))))) (EApp (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "source")) (EVar "initial"))))
(DTypeSig false "untilChunk" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "UntilProgress") (TyVar "a")) (TyVar "b"))))))))
(DFunDef false "untilChunk" ((PVar "f") (PVar "size") (PVar "source") (PVar "acc")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EApp (EVar "untilLeaf") (EVar "f")) (EVar "size")) (EVar "source")) (EVar "acc")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "untilChunk") (EVar "f")) (EVar "left")) (EVar "source")) (EVar "acc")) (arm (PCon "UntilDone" (PVar "value")) () (EApp (EVar "UntilDone") (EVar "value"))) (arm (PCon "UntilMore" (PVar "rest") (PVar "value")) () (EApp (EApp (EApp (EApp (EVar "untilChunk") (EVar "f")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "rest")) (EVar "value"))))))))
(DTypeSig false "untilLeaf" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "UntilProgress") (TyVar "a")) (TyVar "b"))))))))
(DFunDef false "untilLeaf" (PWild (PLit (LInt 0)) (PVar "source") (PVar "acc")) (EApp (EApp (EVar "UntilMore") (EVar "source")) (EVar "acc")))
(DFunDef false "untilLeaf" ((PVar "f") (PVar "count") (PVar "source") (PVar "acc")) (EMatch (EApp (EVar "next") (EVar "source")) (arm (PCon "None") () (EApp (EVar "UntilDone") (EVar "acc"))) (arm (PCon "Some" (PTuple (PVar "value") (PVar "rest"))) () (EMatch (EApp (EApp (EVar "f") (EVar "acc")) (EVar "value")) (arm (PCon "Continue" (PVar "acc1")) () (EApp (EApp (EApp (EApp (EVar "untilLeaf") (EVar "f")) (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc1"))) (arm (PCon "Break" (PVar "result")) () (EApp (EVar "UntilDone") (EVar "result")))))))
(DImpl true "Semigroup" ((TyApp (TyCon "Seq") (TyVar "a"))) () ((im "append" ((PVar "xs") (PVar "ys")) (EApp (EVar "Seq") (ELam (PWild) (EMatch (EApp (EVar "next") (EVar "xs")) (arm (PCon "None") () (EApp (EVar "next") (EVar "ys"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EApp (EVar "append") (EVar "rest")) (EVar "ys")))))))))))
(DImpl true "Monoid" ((TyApp (TyCon "Seq") (TyVar "a"))) () ((im "empty" () (EApp (EVar "Seq") (ELam (PWild) (EVar "None"))))))
(DProp false "fromList followed by toList preserves the list" ((pp "values" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "toList") (EApp (EVar "fromList") (EVar "values"))) (EVar "values")))
(DProp false "mapping a finite sequence preserves its length" ((pp "values" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "length") (EApp (EVar "toList") (EApp (EApp (EVar "map") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EVar "fromList") (EVar "values"))))) (EApp (EVar "length") (EVar "values"))))
# MARK
(DUse false (UseAlias ("core") "Core"))
(DData Abstract "Seq" ("a") ((variant "Seq" (ConPos (TyFun (TyCon "Unit") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a")))))))) ())
(DTypeSig true "unfold" (TyFun (TyFun (TyVar "s") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyVar "s")))) (TyFun (TyVar "s") (TyApp (TyCon "Seq") (TyVar "a")))))
(DFunDef false "unfold" ((PVar "step") (PVar "state")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "value") (PVar "nextState"))) (ETuple (EVar "value") (EApp (EApp (EVar "unfold") (EVar "step")) (EVar "nextState"))))) (EApp (EVar "step") (EVar "state"))))))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))
(DFunDef false "fromList" ((PList)) (EApp (EVar "Seq") (ELam (PWild) (EVar "None"))))
(DFunDef false "fromList" ((PCons (PVar "value") (PVar "rest"))) (EApp (EVar "Seq") (ELam (PWild) (EApp (EVar "Some") (ETuple (EVar "value") (EApp (EVar "fromList") (EVar "rest")))))))
(DTypeSig true "range" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "Seq") (TyCon "Int")))))
(DFunDef false "range" ((PVar "lo") (PVar "hi")) (EApp (EApp (EVar "unfold") (ELam ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EVar "None") (EApp (EVar "Some") (ETuple (EVar "i") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))) (EVar "lo")))
(DTypeSig true "iterate" (TyFun (TyFun (TyVar "a") (TyVar "a")) (TyFun (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a")))))
(DFunDef false "iterate" ((PVar "f") (PVar "x")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EApp (EVar "iterate") (EVar "f")) (EApp (EVar "f") (EVar "x"))))))))
(DTypeSig true "repeat" (TyFun (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a"))))
(DFunDef false "repeat" ((PVar "x")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EVar "repeat") (EVar "x")))))))
(DTypeSig true "cycle" (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))
(DFunDef false "cycle" ((PVar "xs")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "x") (PVar "rest"))) (ETuple (EVar "x") (EBinOp "++" (EVar "rest") (EApp (EVar "cycle") (EVar "xs")))))) (EApp (EVar "next") (EVar "xs"))))))
(DTypeSig true "next" (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a"))))))
(DFunDef false "next" ((PCon "Seq" (PVar "step"))) (EApp (EVar "step") (ELit LUnit)))
(DTypeSig true "map#shadow" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "b")))))
(DFunDef false "map#shadow" ((PVar "f") (PVar "source")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "value") (PVar "rest"))) (ETuple (EApp (EVar "f") (EVar "value")) (EApp (EApp (EVar "map#shadow") (EVar "f")) (EVar "rest"))))) (EApp (EVar "next") (EVar "source"))))))
(DTypeSig true "filter#shadow" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a")))))
(DFunDef false "filter#shadow" ((PVar "predicate") (PVar "source")) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "filterStep") (EVar "predicate")) (EVar "source")))))
(DTypeSig false "filterStep" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a")))))))
(DFunDef false "filterStep" ((PVar "predicate") (PVar "source")) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "value") (PVar "rest"))) (ETuple (EVar "value") (EApp (EApp (EVar "filter#shadow") (EVar "predicate")) (EVar "rest"))))) (EApp (EApp (EVar "search") (EVar "predicate")) (EVar "source"))))
(DTypeSig true "take" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a")))))
(DFunDef false "take" ((PVar "n") (PVar "source")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "Seq") (ELam (PWild) (EVar "None"))) (EApp (EVar "Seq") (ELam (PWild) (EApp (EApp (EVar "Core.map") (ELam ((PTuple (PVar "value") (PVar "rest"))) (ETuple (EVar "value") (EApp (EApp (EVar "take") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EVar "rest"))))) (EApp (EVar "next") (EVar "source")))))))
(DTypeSig true "toList#shadow" (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "toList#shadow" ((PVar "source")) (EBlock (DoLet false false (PVar "blocks") (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "acc") (PVar "block")) (EBinOp "::" (EVar "block") (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "unfold") (EVar "reversedBlock")) (EVar "source")))) (DoExpr (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "acc") (PVar "block")) (EApp (EApp (EApp (EVar "Core.fold") (ELam ((PVar "xs") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "xs")))) (EVar "acc")) (EVar "block")))) (EListLit)) (EApp (EVar "fromList") (EVar "blocks"))))))
(DTypeSig false "reversedBlock" (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyApp (TyCon "Option") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Seq") (TyVar "a"))))))
(DFunDef false "reversedBlock" ((PVar "source")) (EMatch (EApp (EApp (EApp (EApp (EVar "foldLeaf") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EVar "x") (EVar "acc")))) (ELit (LInt 32))) (EVar "source")) (EListLit)) (arm (PCon "FoldDone" (PList)) () (EVar "None")) (arm (PCon "FoldDone" (PVar "block")) () (EApp (EVar "Some") (ETuple (EVar "block") (EApp (EVar "fromList") (EListLit))))) (arm (PCon "FoldMore" (PVar "rest") (PVar "block")) () (EApp (EVar "Some") (ETuple (EVar "block") (EVar "rest"))))))
(DTypeSig true "fold#shadow" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "fold#shadow" ((PVar "f") (PVar "initial") (PVar "source")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "remaining") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "foldChunk") (EVar "f")) (EVar "size")) (EVar "remaining")) (EVar "acc")) (arm (PCon "FoldDone" (PVar "value")) () (EVar "value")) (arm (PCon "FoldMore" (PVar "rest") (PVar "value")) () (EApp (EApp (EApp (EVar "more") (EApp (EVar "nextChunkSize") (EVar "size"))) (EVar "rest")) (EVar "value"))))))) (EApp (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "source")) (EVar "initial"))))
(DData Private "FoldProgress" ("a" "b") ((variant "FoldDone" (ConPos (TyVar "b"))) (variant "FoldMore" (ConPos (TyApp (TyCon "Seq") (TyVar "a")) (TyVar "b")))) ())
(DTypeSig false "foldChunk" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "FoldProgress") (TyVar "a")) (TyVar "b"))))))))
(DFunDef false "foldChunk" ((PVar "f") (PVar "size") (PVar "source") (PVar "acc")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EApp (EVar "foldLeaf") (EVar "f")) (EVar "size")) (EVar "source")) (EVar "acc")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "foldChunk") (EVar "f")) (EVar "left")) (EVar "source")) (EVar "acc")) (arm (PCon "FoldDone" (PVar "value")) () (EApp (EVar "FoldDone") (EVar "value"))) (arm (PCon "FoldMore" (PVar "rest") (PVar "value")) () (EApp (EApp (EApp (EApp (EVar "foldChunk") (EVar "f")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "rest")) (EVar "value"))))))))
(DTypeSig false "foldLeaf" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "FoldProgress") (TyVar "a")) (TyVar "b"))))))))
(DFunDef false "foldLeaf" (PWild (PLit (LInt 0)) (PVar "source") (PVar "acc")) (EApp (EApp (EVar "FoldMore") (EVar "source")) (EVar "acc")))
(DFunDef false "foldLeaf" ((PVar "f") (PVar "count") (PVar "source") (PVar "acc")) (EMatch (EApp (EVar "next") (EVar "source")) (arm (PCon "None") () (EApp (EVar "FoldDone") (EVar "acc"))) (arm (PCon "Some" (PTuple (PVar "value") (PVar "rest"))) () (EApp (EApp (EApp (EApp (EVar "foldLeaf") (EVar "f")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EVar "rest")) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "value"))))))
(DTypeSig false "nextChunkSize" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "nextChunkSize" ((PVar "size")) (EIf (EBinOp "<" (EVar "size") (ELit (LInt 1073741824))) (EBinOp "*" (EVar "size") (ELit (LInt 2))) (EVar "size")))
(DData Private "SearchProgress" ("a") ((variant "SearchEnd" (ConPos)) (variant "SearchFound" (ConPos (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a")))) (variant "SearchMore" (ConPos (TyApp (TyCon "Seq") (TyVar "a"))))) ())
(DTypeSig false "search" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyTuple (TyVar "a") (TyApp (TyCon "Seq") (TyVar "a"))))))))
(DFunDef false "search" ((PVar "predicate") (PVar "source")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "remaining")) (EMatch (EApp (EApp (EApp (EVar "searchChunk") (EVar "predicate")) (EVar "size")) (EVar "remaining")) (arm (PCon "SearchEnd") () (EVar "None")) (arm (PCon "SearchFound" (PVar "value") (PVar "rest")) () (EApp (EVar "Some") (ETuple (EVar "value") (EVar "rest")))) (arm (PCon "SearchMore" (PVar "rest")) () (EApp (EApp (EVar "more") (EApp (EVar "nextChunkSize") (EVar "size"))) (EVar "rest"))))))) (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "source"))))
(DTypeSig false "searchChunk" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "SearchProgress") (TyVar "a")))))))
(DFunDef false "searchChunk" ((PVar "predicate") (PVar "size") (PVar "source")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EVar "searchLeaf") (EVar "predicate")) (EVar "size")) (EVar "source")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "searchChunk") (EVar "predicate")) (EVar "left")) (EVar "source")) (arm (PCon "SearchMore" (PVar "rest")) () (EApp (EApp (EApp (EVar "searchChunk") (EVar "predicate")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "rest"))) (arm (PVar "result") () (EVar "result")))))))
(DTypeSig false "searchLeaf" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "SearchProgress") (TyVar "a")))))))
(DFunDef false "searchLeaf" (PWild (PLit (LInt 0)) (PVar "source")) (EApp (EVar "SearchMore") (EVar "source")))
(DFunDef false "searchLeaf" ((PVar "predicate") (PVar "count") (PVar "source")) (EMatch (EApp (EVar "next") (EVar "source")) (arm (PCon "None") () (EVar "SearchEnd")) (arm (PCon "Some" (PTuple (PVar "value") (PVar "rest"))) () (EIf (EApp (EVar "predicate") (EVar "value")) (EApp (EApp (EVar "SearchFound") (EVar "value")) (EVar "rest")) (EApp (EApp (EApp (EVar "searchLeaf") (EVar "predicate")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EVar "rest"))))))
(DTypeSig true "find" (TyFun (TyFun (TyVar "a") (TyEffect () (Some "e") (TyCon "Bool"))) (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyApp (TyCon "Option") (TyVar "a"))))))
(DFunDef false "find" ((PVar "predicate") (PVar "source")) (EApp (EApp (EVar "Core.map") (EVar "fst")) (EApp (EApp (EVar "search") (EVar "predicate")) (EVar "source"))))
(DImpl true "Foldable" ((TyCon "Seq")) () ((im "fold" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "fold#shadow") (EVar "f")) (EVar "z")) (EVar "s"))) (im "foldRight" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldRightBlocks") (EVar "f")) (EVar "z")) (EVar "s"))) (im "foldMap" ((PVar "f") (PVar "s")) (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "acc") (PVar "m")) (EApp (EApp (EMethodRef "append") (EVar "m")) (EVar "acc")))) (EMethodRef "empty")) (EApp (EVar "fromList") (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "acc") (PVar "x")) (EBinOp "::" (EApp (EVar "f") (EVar "x")) (EVar "acc")))) (EListLit)) (EVar "s"))))) (im "foldUntil" ((PVar "f") (PVar "z") (PVar "s")) (EApp (EApp (EApp (EVar "foldUntilSeq") (EVar "f")) (EVar "z")) (EVar "s"))) (im "toList" ((PVar "s")) (EApp (EVar "toList#shadow") (EVar "s"))) (im "isEmpty" ((PVar "s")) (EApp (EVar "isNone") (EApp (EVar "next") (EVar "s")))) (im "length" ((PVar "s")) (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "n") PWild) (EBinOp "+" (EVar "n") (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "s")))))
(DTypeSig false "foldRightBlocks" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "b") (TyEffect () (Some "e") (TyVar "b")))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldRightBlocks" ((PVar "f") (PVar "z") (PVar "source")) (EBlock (DoLet false false (PVar "blocks") (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "acc") (PVar "block")) (EBinOp "::" (EVar "block") (EVar "acc")))) (EListLit)) (EApp (EApp (EVar "unfold") (EVar "reversedBlock")) (EVar "source")))) (DoExpr (EApp (EApp (EApp (EVar "fold#shadow") (ELam ((PVar "acc") (PVar "block")) (EApp (EApp (EApp (EVar "Core.fold") (ELam ((PVar "a") (PVar "x")) (EApp (EApp (EVar "f") (EVar "x")) (EVar "a")))) (EVar "acc")) (EVar "block")))) (EVar "z")) (EApp (EVar "fromList") (EVar "blocks"))))))
(DData Private "UntilProgress" ("a" "b") ((variant "UntilDone" (ConPos (TyVar "b"))) (variant "UntilMore" (ConPos (TyApp (TyCon "Seq") (TyVar "a")) (TyVar "b")))) ())
(DTypeSig false "foldUntilSeq" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyVar "b") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyEffect () (Some "e") (TyVar "b"))))))
(DFunDef false "foldUntilSeq" ((PVar "f") (PVar "initial") (PVar "source")) (ELetGroup ((lgb "more" (clause ((PVar "size") (PVar "remaining") (PVar "acc")) (EMatch (EApp (EApp (EApp (EApp (EVar "untilChunk") (EVar "f")) (EVar "size")) (EVar "remaining")) (EVar "acc")) (arm (PCon "UntilDone" (PVar "value")) () (EVar "value")) (arm (PCon "UntilMore" (PVar "rest") (PVar "value")) () (EApp (EApp (EApp (EVar "more") (EApp (EVar "nextChunkSize") (EVar "size"))) (EVar "rest")) (EVar "value"))))))) (EApp (EApp (EApp (EVar "more") (ELit (LInt 16))) (EVar "source")) (EVar "initial"))))
(DTypeSig false "untilChunk" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "UntilProgress") (TyVar "a")) (TyVar "b"))))))))
(DFunDef false "untilChunk" ((PVar "f") (PVar "size") (PVar "source") (PVar "acc")) (EIf (EBinOp "<=" (EVar "size") (ELit (LInt 16))) (EApp (EApp (EApp (EApp (EVar "untilLeaf") (EVar "f")) (EVar "size")) (EVar "source")) (EVar "acc")) (EBlock (DoLet false false (PVar "left") (EBinOp "/" (EVar "size") (ELit (LInt 2)))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "untilChunk") (EVar "f")) (EVar "left")) (EVar "source")) (EVar "acc")) (arm (PCon "UntilDone" (PVar "value")) () (EApp (EVar "UntilDone") (EVar "value"))) (arm (PCon "UntilMore" (PVar "rest") (PVar "value")) () (EApp (EApp (EApp (EApp (EVar "untilChunk") (EVar "f")) (EBinOp "-" (EVar "size") (EVar "left"))) (EVar "rest")) (EVar "value"))))))))
(DTypeSig false "untilLeaf" (TyFun (TyFun (TyVar "b") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyApp (TyCon "ControlFlow") (TyVar "b"))))) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Seq") (TyVar "a")) (TyFun (TyVar "b") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "UntilProgress") (TyVar "a")) (TyVar "b"))))))))
(DFunDef false "untilLeaf" (PWild (PLit (LInt 0)) (PVar "source") (PVar "acc")) (EApp (EApp (EVar "UntilMore") (EVar "source")) (EVar "acc")))
(DFunDef false "untilLeaf" ((PVar "f") (PVar "count") (PVar "source") (PVar "acc")) (EMatch (EApp (EVar "next") (EVar "source")) (arm (PCon "None") () (EApp (EVar "UntilDone") (EVar "acc"))) (arm (PCon "Some" (PTuple (PVar "value") (PVar "rest"))) () (EMatch (EApp (EApp (EVar "f") (EVar "acc")) (EVar "value")) (arm (PCon "Continue" (PVar "acc1")) () (EApp (EApp (EApp (EApp (EVar "untilLeaf") (EVar "f")) (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (EVar "rest")) (EVar "acc1"))) (arm (PCon "Break" (PVar "result")) () (EApp (EVar "UntilDone") (EVar "result")))))))
(DImpl true "Semigroup" ((TyApp (TyCon "Seq") (TyVar "a"))) () ((im "append" ((PVar "xs") (PVar "ys")) (EApp (EVar "Seq") (ELam (PWild) (EMatch (EApp (EVar "next") (EVar "xs")) (arm (PCon "None") () (EApp (EVar "next") (EVar "ys"))) (arm (PCon "Some" (PTuple (PVar "x") (PVar "rest"))) () (EApp (EVar "Some") (ETuple (EVar "x") (EApp (EApp (EMethodRef "append") (EVar "rest")) (EVar "ys")))))))))))
(DImpl true "Monoid" ((TyApp (TyCon "Seq") (TyVar "a"))) () ((im "empty" () (EApp (EVar "Seq") (ELam (PWild) (EVar "None"))))))
(DProp false "fromList followed by toList preserves the list" ((pp "values" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "toList#shadow") (EApp (EVar "fromList") (EVar "values"))) (EVar "values")))
(DProp false "mapping a finite sequence preserves its length" ((pp "values" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EMethodRef "length") (EApp (EVar "toList#shadow") (EApp (EApp (EVar "map#shadow") (ELam ((PVar "$sec$s")) (EBinOp "+" (EVar "$sec$s") (ELit (LInt 1))))) (EApp (EVar "fromList") (EVar "values"))))) (EApp (EMethodRef "length") (EVar "values"))))
