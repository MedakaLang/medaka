# META
source_lines=198
stages=DESUGAR,MARK
# SOURCE
-- Tests for the generator values in `stdlib/random/generator.mdk`.

import random.generator.{
  Generator(..),
  bool,
  bytes,
  choice,
  float,
  floatBetween,
  fromSeed,
  intBetween,
  sample,
  shuffle,
  split,
}
import random as R
import list.{reverse, sort, take}
import bytes as B
import test.{expectAll, expectEqual, expectNotEqual}

seeds : List Int
seeds = [0, 1, 42, -1, 7, 123456789, intMaxBound, intMinBound]

-- What an effectful draw gives from the seeded stream after `setSeed seed`,
-- with the generator that the stream's state is afterwards.
fromStream : Int -> (Unit -> <Rand> a) -> <Rand> (a, Generator)
fromStream seed draw =
  setSeed seed
  let value = draw ()
  (value, Generator (randomState ()))

-- `n` draws in a row from one generator, with the generator left over.
drawMany : Int ->
  (Generator -> (a, Generator)) ->
  Generator ->
  (List a, Generator)
drawMany n draw g0 = go n [] g0
  where
    go k acc g =
      if k <= 0 then
        (reverse acc, g)
      else
        let (value, rest) = draw g
        go (k - 1) (value :: acc) rest

-- `n` effectful draws in a row.
repeatDraw : Int -> (Unit -> <Rand> a) -> <Rand> List a
repeatDraw n draw = go n []
  where
    go k acc = if k <= 0 then reverse acc else go (k - 1) (draw () :: acc)

-- # The same stream as the module `random`

test "intBetween draws what random.intBetween draws, and leaves the same state" = expectAll
  [
    expectEqual
      (map (s => fromStream s (_ => R.intBetween 1 6)) seeds)
      (map (s => intBetween 1 6 (fromSeed s)) seeds),
    expectEqual
      (map (s => fromStream s (_ => R.intBetween (-50) 1000)) seeds)
      (map (s => intBetween (-50) 1000 (fromSeed s)) seeds),
    expectEqual
      (map (s => fromStream s (_ => R.intBetween 0 1)) seeds)
      (map (s => intBetween 0 1 (fromSeed s)) seeds),
  ]

test "intBetween over a range wider than an Int difference draws the same" = expectAll
  [
    expectEqual
      (map
        (s => fromStream s (_ => R.intBetween intMinBound intMaxBound))
        seeds)
      (map (s => intBetween intMinBound intMaxBound (fromSeed s)) seeds),
    expectEqual
      (map (s => fromStream s (_ => R.intBetween (-5) intMaxBound)) seeds)
      (map (s => intBetween (-5) intMaxBound (fromSeed s)) seeds),
    expectEqual
      (map (s => fromStream s (_ => R.intBetween intMinBound 5)) seeds)
      (map (s => intBetween intMinBound 5 (fromSeed s)) seeds),
  ]

test "a run of draws follows the seeded stream" = expectAll [
  expectEqual
    (map
      (s => fromStream s (_ => repeatDraw 40 (_ => R.intBetween 1 1000)))
      seeds)
    (map (s => drawMany 40 (intBetween 1 1000) (fromSeed s)) seeds),
  expectEqual
    (map (s => fromStream s (_ => repeatDraw 40 R.float)) seeds)
    (map (s => drawMany 40 float (fromSeed s)) seeds),
  expectEqual
    (map (s => fromStream s (_ => repeatDraw 40 R.bool)) seeds)
    (map (s => drawMany 40 bool (fromSeed s)) seeds),
]

test "float and floatBetween draw what random's draw" = expectAll [
  expectEqual
    (map (s => fromStream s R.float) seeds)
    (map (s => float (fromSeed s)) seeds),
  expectEqual
    (map (s => fromStream s (_ => R.floatBetween 1.0 2.0)) seeds)
    (map (s => floatBetween 1.0 2.0 (fromSeed s)) seeds),
  expectEqual
    (map (s => fromStream s (_ => R.floatBetween (-1e+308) 1e+308)) seeds)
    (map (s => floatBetween (-1e+308) 1e+308 (fromSeed s)) seeds),
]

test "bool, choice, shuffle, sample and bytes draw what random's draw" = expectAll
  [
    expectEqual
      (map (s => fromStream s R.bool) seeds)
      (map (s => bool (fromSeed s)) seeds),
    expectEqual
      (map (s => fromStream s (_ => R.choice ["a", "b", "c", "d", "e"])) seeds)
      (map (s => choice ["a", "b", "c", "d", "e"] (fromSeed s)) seeds),
    expectEqual
      (map (s => fromStream s (_ => R.shuffle [1..=50])) seeds)
      (map (s => shuffle [1..=50] (fromSeed s)) seeds),
    expectEqual
      (map (s => fromStream s (_ => R.sample 7 [1..=50])) seeds)
      (map (s => sample 7 [1..=50] (fromSeed s)) seeds),
    expectEqual
      (map (s => fromStream s (_ => R.bytes 33)) seeds)
      (map (s => bytes 33 (fromSeed s)) seeds),
  ]

-- # Values

test "a range or a count that holds nothing draws nothing" =
  let g = fromSeed 9
  expectAll [
    expectEqual (5, g) (intBetween 5 5 g),
    expectEqual (9, g) (intBetween 9 2 g),
    expectEqual (2.5, g) (floatBetween 2.5 2.5 g),
    expectEqual (3.0, g) (floatBetween 3.0 1.0 g),
    expectEqual (None, g) (choice ([] : List Int) g),
    expectEqual ([], g) (shuffle ([] : List Int) g),
    expectEqual ([], g) (sample 0 [1, 2, 3] g),
    expectEqual ([], g) (sample (-4) [1, 2, 3] g),
    expectEqual (0, g) (B.length (fst (bytes 0 g)), snd (bytes 0 g)),
  ]

test "the same generator gives the same value, and a draw moves it on" =
  let g = fromSeed 2024
  expectAll [
    expectEqual (intBetween 1 1000000 g) (intBetween 1 1000000 g),
    expectEqual (shuffle [1..=20] g) (shuffle [1..=20] g),
    expectNotEqual g (snd (intBetween 1 6 g)),
    expectNotEqual g (snd (bool g)),
    expectNotEqual (fromSeed 1) (fromSeed 2),
  ]

prop "intBetween stays inside its range" (seed : Int) (a : Int) (b : Int) =
  let lo = min a b
  let hi = max a b
  let v = fst (intBetween lo hi (fromSeed seed))
  v >= lo && v <= hi

prop "float is in [0, 1) and floatBetween in [lo, hi)" (seed : Int) =
  let (x, rest) = float (fromSeed seed)
  let y = fst (floatBetween (-3.0) 7.5 rest)
  x >= 0.0 && x < 1.0 && y >= -3.0 && y < 7.5

prop "shuffle is a permutation of the list" (seed : Int) (xs : List Int) =
  sort (fst (shuffle xs (fromSeed seed))) == sort xs

prop "sample is the start of the shuffle from the same generator" (seed : Int) (xs : List Int) (k : Int) =
  let n = k % 8
  fst (sample n xs (fromSeed seed)) == take n (fst (shuffle xs (fromSeed seed)))

prop "choice answers an element of the list" (seed : Int) (xs : List Int) =
  match fst (choice xs (fromSeed seed))
    None => isEmpty xs
    Some x => elem x xs

prop "bytes gives the length asked for" (seed : Int) (n : Int) =
  B.length (fst (bytes (n % 300) (fromSeed seed))) == max 0 (n % 300)

test "a long shuffle and a long run of bytes do not overflow the call depth" =
  let (shuffled, _) = shuffle [1..=20000] (fromSeed 3)
  expectEqual
    (20000, 20000)
    (length shuffled, B.length (fst (bytes 20000 (fromSeed 3))))

-- # split

test "split gives two generators that differ from each other and from the one split" =
  let g = fromSeed 5
  let (left, right) = split g
  expectAll [
    expectNotEqual left right,
    expectNotEqual g left,
    expectNotEqual g right,
    expectEqual (split g) (left, right),
    expectNotEqual
      (fst (drawMany 8 (intBetween 1 1000000) left))
      (fst (drawMany 8 (intBetween 1 1000000) right)),
  ]
# DESUGAR
(DUse false (UseGroup ("random" "generator") ((mem "Generator" true) (mem "bool" false) (mem "bytes" false) (mem "choice" false) (mem "float" false) (mem "floatBetween" false) (mem "fromSeed" false) (mem "intBetween" false) (mem "sample" false) (mem "shuffle" false) (mem "split" false))))
(DUse false (UseAlias ("random") "R"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false) (mem "take" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTypeSig false "seeds" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "seeds" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 42)) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 7)) (ELit (LInt 123456789)) (EVar "intMaxBound") (EVar "intMinBound")))
(DTypeSig false "fromStream" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyVar "a"))) (TyEffect ("Rand") None (TyTuple (TyVar "a") (TyCon "Generator"))))))
(DFunDef false "fromStream" ((PVar "seed") (PVar "draw")) (EBlock (DoExpr (EApp (EVar "setSeed") (EVar "seed"))) (DoLet false false (PVar "value") (EApp (EVar "draw") (ELit LUnit))) (DoExpr (ETuple (EVar "value") (EApp (EVar "Generator") (EApp (EVar "randomState") (ELit LUnit)))))))
(DTypeSig false "drawMany" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Generator") (TyTuple (TyVar "a") (TyCon "Generator"))) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Generator"))))))
(DFunDef false "drawMany" ((PVar "n") (PVar "draw") (PVar "g0")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc") (PVar "g")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ETuple (EApp (EVar "reverse") (EVar "acc")) (EVar "g")) (EBlock (DoLet false false (PTuple (PVar "value") (PVar "rest")) (EApp (EVar "draw") (EVar "g"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "value") (EVar "acc"))) (EVar "rest")))))))) (EApp (EApp (EApp (EVar "go") (EVar "n")) (EListLit)) (EVar "g0"))))
(DTypeSig false "repeatDraw" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyVar "a"))) (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "repeatDraw" ((PVar "n") (PVar "draw")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EApp (EVar "reverse") (EVar "acc")) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "draw") (ELit LUnit)) (EVar "acc"))))))) (EApp (EApp (EVar "go") (EVar "n")) (EListLit))))
(DTest false "intBetween draws what random.intBetween draws, and leaves the same state" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (ELit (LInt 1))) (ELit (LInt 6))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 6))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (EUnOp "-" (ELit (LInt 50)))) (ELit (LInt 1000))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (EUnOp "-" (ELit (LInt 50)))) (ELit (LInt 1000))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (ELit (LInt 0))) (ELit (LInt 1))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (ELit (LInt 1))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "intBetween over a range wider than an Int difference draws the same" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (EVar "intMinBound")) (EVar "intMaxBound")))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (EVar "intMinBound")) (EVar "intMaxBound")) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (EUnOp "-" (ELit (LInt 5)))) (EVar "intMaxBound")))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (EUnOp "-" (ELit (LInt 5)))) (EVar "intMaxBound")) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (EVar "intMinBound")) (ELit (LInt 5))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (EVar "intMinBound")) (ELit (LInt 5))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "a run of draws follows the seeded stream" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "repeatDraw") (ELit (LInt 40))) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (ELit (LInt 1))) (ELit (LInt 1000))))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 40))) (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000)))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "repeatDraw") (ELit (LInt 40))) (EVar "R.float")))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 40))) (EVar "float")) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "repeatDraw") (ELit (LInt 40))) (EVar "R.bool")))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 40))) (EVar "bool")) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "float and floatBetween draw what random's draw" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (EVar "R.float")))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "float") (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.floatBetween") (ELit (LFloat 1.0))) (ELit (LFloat 2.0))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "floatBetween") (ELit (LFloat 1.0))) (ELit (LFloat 2.0))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.floatBetween") (EUnOp "-" (ELit (LFloat 1e+308)))) (ELit (LFloat 1e+308))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "floatBetween") (EUnOp "-" (ELit (LFloat 1e+308)))) (ELit (LFloat 1e+308))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "bool, choice, shuffle, sample and bytes draw what random's draw" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (EVar "R.bool")))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EVar "bool") (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EVar "R.choice") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "choice") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EVar "R.shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.sample") (ELit (LInt 7))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "sample") (ELit (LInt 7))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EVar "R.bytes") (ELit (LInt 33))))))) (EVar "seeds"))) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EApp (EApp (EVar "bytes") (ELit (LInt 33))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "a range or a count that holds nothing draws nothing" (EBlock (DoLet false false (PVar "g") (EApp (EVar "fromSeed") (ELit (LInt 9)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 5)) (EVar "g"))) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 5))) (ELit (LInt 5))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 9)) (EVar "g"))) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 9))) (ELit (LInt 2))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LFloat 2.5)) (EVar "g"))) (EApp (EApp (EApp (EVar "floatBetween") (ELit (LFloat 2.5))) (ELit (LFloat 2.5))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LFloat 3.0)) (EVar "g"))) (EApp (EApp (EApp (EVar "floatBetween") (ELit (LFloat 3.0))) (ELit (LFloat 1.0))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "g"))) (EApp (EApp (EVar "choice") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "g"))) (EApp (EApp (EVar "shuffle") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "g"))) (EApp (EApp (EApp (EVar "sample") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "g"))) (EApp (EApp (EApp (EVar "sample") (EUnOp "-" (ELit (LInt 4)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "g"))) (ETuple (EApp (EVar "B.length") (EApp (EVar "fst") (EApp (EApp (EVar "bytes") (ELit (LInt 0))) (EVar "g")))) (EApp (EVar "snd") (EApp (EApp (EVar "bytes") (ELit (LInt 0))) (EVar "g"))))))))))
(DTest false "the same generator gives the same value, and a draw moves it on" (EBlock (DoLet false false (PVar "g") (EApp (EVar "fromSeed") (ELit (LInt 2024)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000000))) (EVar "g"))) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000000))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EVar "g"))) (EApp (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EVar "g"))) (EApp (EApp (EVar "expectNotEqual") (EVar "g")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 6))) (EVar "g")))) (EApp (EApp (EVar "expectNotEqual") (EVar "g")) (EApp (EVar "snd") (EApp (EVar "bool") (EVar "g")))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromSeed") (ELit (LInt 1)))) (EApp (EVar "fromSeed") (ELit (LInt 2)))))))))
(DProp false "intBetween stays inside its range" ((pp "seed" (TyCon "Int")) (pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EApp (EApp (EVar "min") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "max") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "v") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi")) (EApp (EVar "fromSeed") (EVar "seed"))))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "v") (EVar "lo")) (EBinOp "<=" (EVar "v") (EVar "hi"))))))
(DProp false "float is in [0, 1) and floatBetween in [lo, hi)" ((pp "seed" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "x") (PVar "rest")) (EApp (EVar "float") (EApp (EVar "fromSeed") (EVar "seed")))) (DoLet false false (PVar "y") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "floatBetween") (EUnOp "-" (ELit (LFloat 3.0)))) (ELit (LFloat 7.5))) (EVar "rest")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "x") (ELit (LFloat 0.0))) (EBinOp "<" (EVar "x") (ELit (LFloat 1.0)))) (EBinOp ">=" (EVar "y") (EUnOp "-" (ELit (LFloat 3.0))))) (EBinOp "<" (EVar "y") (ELit (LFloat 7.5)))))))
(DProp false "shuffle is a permutation of the list" ((pp "seed" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sort") (EApp (EVar "fst") (EApp (EApp (EVar "shuffle") (EVar "xs")) (EApp (EVar "fromSeed") (EVar "seed"))))) (EApp (EVar "sort") (EVar "xs"))))
(DProp false "sample is the start of the shuffle from the same generator" ((pp "seed" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EBinOp "%" (EVar "k") (ELit (LInt 8)))) (DoExpr (EBinOp "==" (EApp (EVar "fst") (EApp (EApp (EApp (EVar "sample") (EVar "n")) (EVar "xs")) (EApp (EVar "fromSeed") (EVar "seed")))) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "fst") (EApp (EApp (EVar "shuffle") (EVar "xs")) (EApp (EVar "fromSeed") (EVar "seed")))))))))
(DProp false "choice answers an element of the list" ((pp "seed" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EApp (EVar "fst") (EApp (EApp (EVar "choice") (EVar "xs")) (EApp (EVar "fromSeed") (EVar "seed")))) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "xs"))) (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EVar "elem") (EVar "x")) (EVar "xs")))))
(DProp false "bytes gives the length asked for" ((pp "seed" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "B.length") (EApp (EVar "fst") (EApp (EApp (EVar "bytes") (EBinOp "%" (EVar "n") (ELit (LInt 300)))) (EApp (EVar "fromSeed") (EVar "seed"))))) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EBinOp "%" (EVar "n") (ELit (LInt 300))))))
(DTest false "a long shuffle and a long run of bytes do not overflow the call depth" (EBlock (DoLet false false (PTuple (PVar "shuffled") PWild) (EApp (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (EApp (EVar "fromSeed") (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 20000)) (ELit (LInt 20000)))) (ETuple (EApp (EVar "length") (EVar "shuffled")) (EApp (EVar "B.length") (EApp (EVar "fst") (EApp (EApp (EVar "bytes") (ELit (LInt 20000))) (EApp (EVar "fromSeed") (ELit (LInt 3)))))))))))
(DTest false "split gives two generators that differ from each other and from the one split" (EBlock (DoLet false false (PVar "g") (EApp (EVar "fromSeed") (ELit (LInt 5)))) (DoLet false false (PTuple (PVar "left") (PVar "right")) (EApp (EVar "split") (EVar "g"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EVar "left")) (EVar "right")) (EApp (EApp (EVar "expectNotEqual") (EVar "g")) (EVar "left")) (EApp (EApp (EVar "expectNotEqual") (EVar "g")) (EVar "right")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "split") (EVar "g"))) (ETuple (EVar "left") (EVar "right"))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 8))) (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000000)))) (EVar "left")))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 8))) (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000000)))) (EVar "right")))))))))
# MARK
(DUse false (UseGroup ("random" "generator") ((mem "Generator" true) (mem "bool" false) (mem "bytes" false) (mem "choice" false) (mem "float" false) (mem "floatBetween" false) (mem "fromSeed" false) (mem "intBetween" false) (mem "sample" false) (mem "shuffle" false) (mem "split" false))))
(DUse false (UseAlias ("random") "R"))
(DUse false (UseGroup ("list") ((mem "reverse" false) (mem "sort" false) (mem "take" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTypeSig false "seeds" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "seeds" () (EListLit (ELit (LInt 0)) (ELit (LInt 1)) (ELit (LInt 42)) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 7)) (ELit (LInt 123456789)) (EVar "intMaxBound") (EVar "intMinBound")))
(DTypeSig false "fromStream" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyVar "a"))) (TyEffect ("Rand") None (TyTuple (TyVar "a") (TyCon "Generator"))))))
(DFunDef false "fromStream" ((PVar "seed") (PVar "draw")) (EBlock (DoExpr (EApp (EVar "setSeed") (EVar "seed"))) (DoLet false false (PVar "value") (EApp (EVar "draw") (ELit LUnit))) (DoExpr (ETuple (EVar "value") (EApp (EVar "Generator") (EApp (EVar "randomState") (ELit LUnit)))))))
(DTypeSig false "drawMany" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Generator") (TyTuple (TyVar "a") (TyCon "Generator"))) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Generator"))))))
(DFunDef false "drawMany" ((PVar "n") (PVar "draw") (PVar "g0")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc") (PVar "g")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ETuple (EApp (EVar "reverse") (EVar "acc")) (EVar "g")) (EBlock (DoLet false false (PTuple (PVar "value") (PVar "rest")) (EApp (EVar "draw") (EVar "g"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EVar "value") (EVar "acc"))) (EVar "rest")))))))) (EApp (EApp (EApp (EVar "go") (EVar "n")) (EListLit)) (EVar "g0"))))
(DTypeSig false "repeatDraw" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyVar "a"))) (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "repeatDraw" ((PVar "n") (PVar "draw")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (EApp (EVar "reverse") (EVar "acc")) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "draw") (ELit LUnit)) (EVar "acc"))))))) (EApp (EApp (EVar "go") (EVar "n")) (EListLit))))
(DTest false "intBetween draws what random.intBetween draws, and leaves the same state" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (ELit (LInt 1))) (ELit (LInt 6))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 6))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (EUnOp "-" (ELit (LInt 50)))) (ELit (LInt 1000))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (EUnOp "-" (ELit (LInt 50)))) (ELit (LInt 1000))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (ELit (LInt 0))) (ELit (LInt 1))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (ELit (LInt 1))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "intBetween over a range wider than an Int difference draws the same" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (EVar "intMinBound")) (EVar "intMaxBound")))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (EVar "intMinBound")) (EVar "intMaxBound")) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (EUnOp "-" (ELit (LInt 5)))) (EVar "intMaxBound")))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (EUnOp "-" (ELit (LInt 5)))) (EVar "intMaxBound")) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (EVar "intMinBound")) (ELit (LInt 5))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "intBetween") (EVar "intMinBound")) (ELit (LInt 5))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "a run of draws follows the seeded stream" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "repeatDraw") (ELit (LInt 40))) (ELam (PWild) (EApp (EApp (EVar "R.intBetween") (ELit (LInt 1))) (ELit (LInt 1000))))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 40))) (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000)))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "repeatDraw") (ELit (LInt 40))) (EVar "R.float")))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 40))) (EVar "float")) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "repeatDraw") (ELit (LInt 40))) (EVar "R.bool")))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 40))) (EVar "bool")) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "float and floatBetween draw what random's draw" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (EVar "R.float")))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "float") (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.floatBetween") (ELit (LFloat 1.0))) (ELit (LFloat 2.0))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "floatBetween") (ELit (LFloat 1.0))) (ELit (LFloat 2.0))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.floatBetween") (EUnOp "-" (ELit (LFloat 1e+308)))) (ELit (LFloat 1e+308))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "floatBetween") (EUnOp "-" (ELit (LFloat 1e+308)))) (ELit (LFloat 1e+308))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "bool, choice, shuffle, sample and bytes draw what random's draw" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (EVar "R.bool")))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EVar "bool") (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EVar "R.choice") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "choice") (EListLit (ELit (LString "a")) (ELit (LString "b")) (ELit (LString "c")) (ELit (LString "d")) (ELit (LString "e")))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EVar "R.shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EApp (EVar "R.sample") (ELit (LInt 7))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EApp (EVar "sample") (ELit (LInt 7))) (ERangeList (ELit (LInt 1)) (ELit (LInt 50)) true)) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "fromStream") (EVar "s")) (ELam (PWild) (EApp (EVar "R.bytes") (ELit (LInt 33))))))) (EVar "seeds"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EApp (EApp (EVar "bytes") (ELit (LInt 33))) (EApp (EVar "fromSeed") (EVar "s"))))) (EVar "seeds"))))))
(DTest false "a range or a count that holds nothing draws nothing" (EBlock (DoLet false false (PVar "g") (EApp (EVar "fromSeed") (ELit (LInt 9)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 5)) (EVar "g"))) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 5))) (ELit (LInt 5))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 9)) (EVar "g"))) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 9))) (ELit (LInt 2))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LFloat 2.5)) (EVar "g"))) (EApp (EApp (EApp (EVar "floatBetween") (ELit (LFloat 2.5))) (ELit (LFloat 2.5))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LFloat 3.0)) (EVar "g"))) (EApp (EApp (EApp (EVar "floatBetween") (ELit (LFloat 3.0))) (ELit (LFloat 1.0))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (EVar "None") (EVar "g"))) (EApp (EApp (EVar "choice") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "g"))) (EApp (EApp (EVar "shuffle") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int")))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "g"))) (EApp (EApp (EApp (EVar "sample") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (EListLit) (EVar "g"))) (EApp (EApp (EApp (EVar "sample") (EUnOp "-" (ELit (LInt 4)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 0)) (EVar "g"))) (ETuple (EApp (EVar "B.length") (EApp (EVar "fst") (EApp (EApp (EVar "bytes") (ELit (LInt 0))) (EVar "g")))) (EApp (EVar "snd") (EApp (EApp (EVar "bytes") (ELit (LInt 0))) (EVar "g"))))))))))
(DTest false "the same generator gives the same value, and a draw moves it on" (EBlock (DoLet false false (PVar "g") (EApp (EVar "fromSeed") (ELit (LInt 2024)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000000))) (EVar "g"))) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000000))) (EVar "g"))) (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EVar "g"))) (EApp (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 20)) true)) (EVar "g"))) (EApp (EApp (EVar "expectNotEqual") (EVar "g")) (EApp (EVar "snd") (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 6))) (EVar "g")))) (EApp (EApp (EVar "expectNotEqual") (EVar "g")) (EApp (EVar "snd") (EApp (EVar "bool") (EVar "g")))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fromSeed") (ELit (LInt 1)))) (EApp (EVar "fromSeed") (ELit (LInt 2)))))))))
(DProp false "intBetween stays inside its range" ((pp "seed" (TyCon "Int")) (pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EApp (EApp (EMethodRef "min") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "max") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "v") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi")) (EApp (EVar "fromSeed") (EVar "seed"))))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "v") (EVar "lo")) (EBinOp "<=" (EVar "v") (EVar "hi"))))))
(DProp false "float is in [0, 1) and floatBetween in [lo, hi)" ((pp "seed" (TyCon "Int"))) (EBlock (DoLet false false (PTuple (PVar "x") (PVar "rest")) (EApp (EVar "float") (EApp (EVar "fromSeed") (EVar "seed")))) (DoLet false false (PVar "y") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "floatBetween") (EUnOp "-" (ELit (LFloat 3.0)))) (ELit (LFloat 7.5))) (EVar "rest")))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">=" (EVar "x") (ELit (LFloat 0.0))) (EBinOp "<" (EVar "x") (ELit (LFloat 1.0)))) (EBinOp ">=" (EVar "y") (EUnOp "-" (ELit (LFloat 3.0))))) (EBinOp "<" (EVar "y") (ELit (LFloat 7.5)))))))
(DProp false "shuffle is a permutation of the list" ((pp "seed" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sort") (EApp (EVar "fst") (EApp (EApp (EVar "shuffle") (EVar "xs")) (EApp (EVar "fromSeed") (EVar "seed"))))) (EApp (EVar "sort") (EVar "xs"))))
(DProp false "sample is the start of the shuffle from the same generator" ((pp "seed" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EBinOp "%" (EVar "k") (ELit (LInt 8)))) (DoExpr (EBinOp "==" (EApp (EVar "fst") (EApp (EApp (EApp (EVar "sample") (EVar "n")) (EVar "xs")) (EApp (EVar "fromSeed") (EVar "seed")))) (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "fst") (EApp (EApp (EVar "shuffle") (EVar "xs")) (EApp (EVar "fromSeed") (EVar "seed")))))))))
(DProp false "choice answers an element of the list" ((pp "seed" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EApp (EVar "fst") (EApp (EApp (EVar "choice") (EVar "xs")) (EApp (EVar "fromSeed") (EVar "seed")))) (arm (PCon "None") () (EApp (EMethodRef "isEmpty") (EVar "xs"))) (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "xs")))))
(DProp false "bytes gives the length asked for" ((pp "seed" (TyCon "Int")) (pp "n" (TyCon "Int"))) (EBinOp "==" (EApp (EVar "B.length") (EApp (EVar "fst") (EApp (EApp (EVar "bytes") (EBinOp "%" (EVar "n") (ELit (LInt 300)))) (EApp (EVar "fromSeed") (EVar "seed"))))) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EBinOp "%" (EVar "n") (ELit (LInt 300))))))
(DTest false "a long shuffle and a long run of bytes do not overflow the call depth" (EBlock (DoLet false false (PTuple (PVar "shuffled") PWild) (EApp (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (ELit (LInt 20000)) true)) (EApp (EVar "fromSeed") (ELit (LInt 3))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 20000)) (ELit (LInt 20000)))) (ETuple (EApp (EMethodRef "length") (EVar "shuffled")) (EApp (EVar "B.length") (EApp (EVar "fst") (EApp (EApp (EVar "bytes") (ELit (LInt 20000))) (EApp (EVar "fromSeed") (ELit (LInt 3)))))))))))
(DTest false "split gives two generators that differ from each other and from the one split" (EBlock (DoLet false false (PVar "g") (EApp (EVar "fromSeed") (ELit (LInt 5)))) (DoLet false false (PTuple (PVar "left") (PVar "right")) (EApp (EVar "split") (EVar "g"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EVar "left")) (EVar "right")) (EApp (EApp (EVar "expectNotEqual") (EVar "g")) (EVar "left")) (EApp (EApp (EVar "expectNotEqual") (EVar "g")) (EVar "right")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "split") (EVar "g"))) (ETuple (EVar "left") (EVar "right"))) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "fst") (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 8))) (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000000)))) (EVar "left")))) (EApp (EVar "fst") (EApp (EApp (EApp (EVar "drawMany") (ELit (LInt 8))) (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 1000000)))) (EVar "right")))))))))
