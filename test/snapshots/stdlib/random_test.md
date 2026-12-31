# META
source_lines=370
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/random.mdk`.
--
-- The seeded functions are checked for their range, their distribution at a
-- fixed seed, and their reproducibility. A test that seeds the generator runs
-- under `withSeed`, which puts the caller's state back afterwards, because the
-- property generator draws from the same stream. The rows at the end run each
-- function on 100,000 elements, the sizes the module promises to handle under
-- `medaka run`. The evaluator's call depth is limited, so those rows consume
-- their results with halving sums rather than core walks over the whole list.
-- The functions that read OS entropy are tested in `random_secure_test.mdk`.

import bytes as B
import list.{head, unique, sort, take}
import float.{isFinite, isNaN}
import random.{
  bool, bytes, choice, float, floatBetween, intBetween, sample, shuffle
}
import test.{
  Expectation, expectAll, expectAtLeast, expectAtMost, expectEach, expectEqual,
  expectNone, expectNotEqual, expectTrue, fail
}

-- Runs `f` from the stream that `setSeed s` starts, and leaves the stream of
-- the caller where it was.
withSeed : Int -> (Unit -> <Rand> a) -> <Rand> a
withSeed s f =
  let original = randomState ()
  setSeed s
  let r = f ()
  restoreRandomState original
  r

-- How many of `n` draws of `draw` satisfy `p`.
countWhere : (a -> Bool) -> (Unit -> <Rand> a) -> Int -> <Rand> Int
countWhere p draw n = go 0 0
  where
    go k acc =
      if k >= n then acc else go (k + 1) (if p (draw ()) then acc + 1 else acc)

-- A count within a fifth of `expected`.
expectNear : Int -> Int -> Expectation
expectNear expected actual = expectAll [
  expectAtLeast (expected - expected / 5) actual,
  expectAtMost (expected + expected / 5) actual,
]

-- # Integers

-- Whether `x` is a possible answer of `intBetween lo hi`: inside the range, or
-- the lower bound when the range holds no value.
inRange : Int -> Int -> Int -> Bool
inRange lo hi x = if lo < hi then x >= lo && x <= hi else x == lo

prop "intBetween stays inside its range" (a : Int) (b : Int) =
  let lo = min a b
  let hi = max a b
  inRange lo hi (intBetween lo hi)

prop "intBetween answers the lower bound when the range is empty" (a : Int) (b : Int) =
  let lo = max a b
  let hi = min a b
  intBetween lo hi == lo

prop "intBetween over a short range stays inside it" (a : Int) (w : Int) =
  let lo = a % 1000000
  let hi = lo + w % 100
  inRange lo hi (intBetween lo hi)

-- Every range whose bounds come from this list, the widest included.
extremeBounds : List Int
extremeBounds =
  [intMinBound, intMinBound + 1, -1, 0, 1, intMaxBound - 1, intMaxBound]

-- The same check as `inRange`, one `Expectation` for a draw from `lo` to `hi`.
insideRange : Int -> Int -> <Rand> Expectation
insideRange lo hi =
  let x = intBetween lo hi
  if lo < hi then
    expectAll [expectAtLeast lo x, expectAtMost hi x]
  else
    expectEqual lo x

test "intBetween stays inside every range between the extreme bounds" =
  expectEach
    (flatMap
      (lo => map (hi => ("\{lo} to \{hi}", insideRange lo hi)) extremeBounds)
      extremeBounds)

test "intBetween over the widest range reaches both signs" =
  let below = withSeed 42 (_ =>
    countWhere (< 0) (_ => intBetween intMinBound intMaxBound) 1000)
  expectNear 500 below

test "intBetween of a single value is that value and draws nothing" =
  let moved = withSeed 42 (_ =>
    let before = randomState ()
    let x = intBetween 5 5
    let y = intBetween intMaxBound intMaxBound
    let z = intBetween 9 2
    (x, y, z, before == randomState ()))
  expectEqual (5, intMaxBound, 9, True) moved

test "intBetween over two values gives each about half the draws" =
  expectNear
    500
    (withSeed 42 (_ => countWhere (< 1) (_ => intBetween 0 1) 1000))

-- The plain extern takes `next_u64 % span`, so a span of 3 * 2^60 puts 6/16 of
-- its draws below 2^60, and a uniform draw puts 1/3 there.
biasShare : Unit -> <Rand> Float
biasShare () =
  let below =
    countWhere
      (< 1152921504606846976)
      (_ => intBetween 0 3458764513820540927)
      3000
  intToFloat below / 3000.0

test "intBetween is not biased by a span that is not a power of two" =
  let share = withSeed 42 biasShare
  expectAll [expectAtLeast 0.3 share, expectAtMost 0.36 share]

-- The count of each face of a die over `n` rolls, at index 1 to 6.
rollCounts : Int -> <Rand> Array Int
rollCounts n =
  let counts = arrayMake 7 0
  let roll k =
    if k <= 0 then
      ()
    else
      let face = intBetween 1 6
      arraySetUnsafe face (counts[face] + 1) counts
      roll (k - 1)
  roll n
  counts

test "intBetween 1 6 gives every face about a sixth of the draws" =
  let counts = withSeed 42 (_ => rollCounts 6000)
  expectAll (map (face => expectNear 1000 counts[face]) [1, 2, 3, 4, 5, 6])

-- # Floats

prop "float is in [0, 1)" (_n : Int) =
  let x = float ()
  x >= 0.0 && x < 1.0

prop "float is a multiple of 2^-53" (_n : Int) =
  let y = float () * 9.007199254740992e+15
  y == floor y

test "float over 2000 draws spreads across the unit interval" =
  let lows = withSeed 42 (_ => countWhere (< 0.5) (_ => float ()) 2000)
  expectNear 1000 lows

prop "floatBetween stays inside its range" (a : Int) (w : Int) =
  let lo = intToFloat (a % 1000)
  let hi = lo + intToFloat (w % 1000 + 1)
  let x = floatBetween lo hi
  if hi > lo then x >= lo && x < hi else x == lo

nan : Float
nan = 0.0 / 0.0

inf : Float
inf = 1.0 / 0.0

test "floatBetween answers the lower bound when the range holds no value" = expectAll
  [
    expectEqual 2.5 (floatBetween 2.5 2.5),
    expectEqual 3.0 (floatBetween 3.0 1.0),
    expectEqual 1.0 (floatBetween 1.0 nan),
    expectTrue (isNaN (floatBetween nan 1.0)),
    expectEqual 0.0 (floatBetween 0.0 inf),
    expectEqual 0.0 (floatBetween 0.0 (0.0 - inf)),
    expectEqual (0.0 - inf) (floatBetween (0.0 - inf) 0.0),
    expectEqual inf (floatBetween inf inf),
  ]

test "floatBetween with no interior draws nothing" =
  let (unmoved, answered) = withSeed 42 (_ =>
    let before = randomState ()
    let answers =
      [floatBetween 2.5 2.5, floatBetween 1.0 nan, floatBetween 0.0 inf]
    (before == randomState (), length answers))
  expectEqual (True, 3) (unmoved, answered)

test "floatBetween over two neighbouring floats can only answer the lower one" =
  expectEqual 1.0 (floatBetween 1.0 1.0000000000000002)

-- The count of draws over the widest finite range that fall outside it or
-- are not finite, and the count that are negative.
wideRange : Int -> <Rand> (Int, Int)
wideRange n = go 0 0 0
  where
    lo = 0.0 - 1e+308
    hi = 1e+308
    go k bad negative =
      if k >= n then
        (bad, negative)
      else
        let x = floatBetween lo hi
        go
          (k + 1)
          (if isFinite x && x >= lo && x < hi then bad else bad + 1)
          (if x < 0.0 then negative + 1 else negative)

test "floatBetween across the widest finite range neither overflows nor leaves it" =
  let (bad, negative) = withSeed 42 (_ => wideRange 2000)
  expectAll [expectEqual 0 bad, expectNear 1000 negative]

-- # Booleans and choices

test "bool gives each answer about half the draws" =
  let trues = withSeed 42 (_ => countWhere (b => b) (_ => bool ()) 2000)
  expectNear 1000 trues

test "choice of the empty list is None, and of one element that element" = expectAll
  [
    expectNone (choice ([] : List Int)),
    expectEqual (Some 7) (choice [7]),
  ]

prop "choice picks a member of the list" (xs : List Int) = match choice xs
  None => isEmpty xs
  Some x => elem x xs

test "choice gives each element about a third of the draws" =
  let pick _ = optionOr 0 (choice [10, 20, 30])
  expectNear 1000 (withSeed 42 (_ => countWhere (< 20) pick 3000))

-- # Shuffles and samples

prop "shuffle is a permutation" (xs : List Int) = sort (shuffle xs) == sort xs

test "shuffle of the empty list and of one element" = expectAll [
  expectEqual [] (shuffle ([] : List Int)),
  expectEqual [7] (shuffle [7]),
]

test "shuffle puts each element first about a third of the time" =
  let first _ = optionOr 0 (head (shuffle [1, 2, 3]))
  expectNear 2000 (withSeed 42 (_ => countWhere (< 2) first 6000))

prop "sample is the prefix of the shuffle from the same state" (xs : List Int) (k : Int) =
  let n = k % 20
  let before = randomState ()
  let drawn = sample n xs
  restoreRandomState before
  drawn == take n (shuffle xs)

prop "sample draws distinct positions of the list" (xs : List Int) (k : Int) =
  let positions = [1..=length xs]
  let drawn = sample (k % 20) positions
  unique drawn == drawn
    && length drawn == max 0 (min (k % 20) (length xs))
    && all (p => elem p positions) drawn

test "sample with no positive count gives the empty list" = expectAll [
  expectEqual [] (sample 0 [1, 2, 3]),
  expectEqual [] (sample (-4) [1, 2, 3]),
  expectEqual [] (sample 3 ([] : List Int)),
]

test "sample of more than the list holds is the whole list shuffled" =
  expectEqual [1, 2, 3] (sort (sample 99 [3, 1, 2]))

-- # Bytes

test "bytes has the length it was asked for" = expectAll [
  expectEqual 0 (B.length (bytes 0)),
  expectEqual 0 (B.length (bytes (-3))),
  expectEqual 1 (B.length (bytes 1)),
  expectEqual 1000 (B.length (bytes 1000)),
]

test "bytes repeats under the same seed and differs under another" =
  let a = withSeed 7 (_ => bytes 64)
  let b = withSeed 7 (_ => bytes 64)
  let c = withSeed 8 (_ => bytes 64)
  expectAll [expectEqual a b, expectNotEqual a c]

test "bytes puts about half of its bytes in the upper half of the range" =
  let high = withSeed 42 (_ =>
    fold (n b => if b >= 128 then n + 1 else n) 0 (B.toArray (bytes 4000)))
  expectNear 2000 high

-- # The size the module promises under `medaka run`

big : Int
big = 100000

-- The sum of `f i` for `i` from `lo0` up to but not including `hi0`, split in
-- halves so the call depth is logarithmic in the range.
sumOver : (Int -> Int) -> Int -> Int -> Int
sumOver f lo0 hi0 = go lo0 hi0
  where
    go lo hi
      | hi - lo <= 256 = direct lo hi 0
      | otherwise =
        let mid = lo + (hi - lo) / 2
        go lo mid + go mid hi
    direct i hi acc = if i >= hi then acc else direct (i + 1) hi (acc + f i)

-- What `permutationFacts` measures of a list of values from 1..=big: `count`
-- elements, whose sum is `total` and whose squares sum to `squares`, with
-- `distinct` different values, `moved` of them away from their place in the
-- sorted order 1, 2, 3, and so on.
data PermutationFacts = PermutationFacts {
  count : Int,
  total : Int,
  squares : Int,
  moved : Int,
  distinct : Int,
}

-- Answers 1 when `x` is not marked yet, and marks it.
firstSeen : Array Int -> Int -> Int
firstSeen marks x =
  let fresh = marks[x] == 0
  arraySetUnsafe x 1 marks
  if fresh then 1 else 0

permutationFacts : List Int -> PermutationFacts
permutationFacts xs =
  let arr = arrayFromList xs
  let n = arrayLength arr
  let marks = arrayMake (big + 1) 0
  PermutationFacts {
    count = n,
    total = sumOver (i => arr[i]) 0 n,
    squares = sumOver (i => arr[i] * arr[i]) 0 n,
    moved = sumOver (i => if arr[i] == i + 1 then 0 else 1) 0 n,
    distinct = sumOver (i => firstSeen marks arr[i]) 0 n,
  }

-- The facts of 1..=big, apart from the moved count.
bigSum : Int
bigSum = big * (big + 1) / 2

bigSquares : Int
bigSquares = big * (big + 1) * (2 * big + 1) / 6

expectPermutation : PermutationFacts -> Expectation
expectPermutation facts = expectAll [
  expectEqual big facts.count,
  expectEqual bigSum facts.total,
  expectEqual bigSquares facts.squares,
  expectEqual big facts.distinct,
  expectAtLeast (big - 1000) facts.moved,
]

test "shuffle of 100000 elements is a permutation that moved nearly all of them" =
  expectPermutation (permutationFacts (shuffle [1..=big]))

test "sample of 100000 from 100000 elements is a permutation that moved nearly all of them" =
  expectPermutation (permutationFacts (sample big [1..=big]))

test "sample of 50000 from 100000 elements holds 50000 distinct elements" =
  let facts = permutationFacts (sample 50000 [1..=big])
  expectAll [
    expectEqual 50000 facts.count,
    expectEqual 50000 facts.distinct,
    expectAtMost bigSum facts.total,
  ]

test "choice of 100000 elements is one of them" = match choice [1..=big]
  Some x => expectAll [expectAtLeast 1 x, expectAtMost big x]
  None => fail "choice of a non-empty list answered None"

test "bytes of 100000 has that length" = expectEqual big (B.length (bytes big))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "unique" false) (mem "sort" false) (mem "take" false))))
(DUse false (UseGroup ("float") ((mem "isFinite" false) (mem "isNaN" false))))
(DUse false (UseGroup ("random") ((mem "bool" false) (mem "bytes" false) (mem "choice" false) (mem "float" false) (mem "floatBetween" false) (mem "intBetween" false) (mem "sample" false) (mem "shuffle" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectNotEqual" false) (mem "expectTrue" false) (mem "fail" false))))
(DTypeSig false "withSeed" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyVar "a"))) (TyEffect ("Rand") None (TyVar "a")))))
(DFunDef false "withSeed" ((PVar "s") (PVar "f")) (EBlock (DoLet false false (PVar "original") (EApp (EVar "randomState") (ELit LUnit))) (DoExpr (EApp (EVar "setSeed") (EVar "s"))) (DoLet false false (PVar "r") (EApp (EVar "f") (ELit LUnit))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "original"))) (DoExpr (EVar "r"))))
(DTypeSig false "countWhere" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyVar "a"))) (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int"))))))
(DFunDef false "countWhere" ((PVar "p") (PVar "draw") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp ">=" (EVar "k") (EVar "n")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EVar "p") (EApp (EVar "draw") (ELit LUnit))) (EBinOp "+" (EVar "acc") (ELit (LInt 1))) (EVar "acc"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "expectNear" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Expectation"))))
(DFunDef false "expectNear" ((PVar "expected") (PVar "actual")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (EBinOp "-" (EVar "expected") (EBinOp "/" (EVar "expected") (ELit (LInt 5))))) (EVar "actual")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "expected") (EBinOp "/" (EVar "expected") (ELit (LInt 5))))) (EVar "actual")))))
(DTypeSig false "inRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "inRange" ((PVar "lo") (PVar "hi") (PVar "x")) (EIf (EBinOp "<" (EVar "lo") (EVar "hi")) (EBinOp "&&" (EBinOp ">=" (EVar "x") (EVar "lo")) (EBinOp "<=" (EVar "x") (EVar "hi"))) (EBinOp "==" (EVar "x") (EVar "lo"))))
(DProp false "intBetween stays inside its range" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EApp (EApp (EVar "min") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "max") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "inRange") (EVar "lo")) (EVar "hi")) (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi"))))))
(DProp false "intBetween answers the lower bound when the range is empty" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EApp (EApp (EVar "max") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "hi") (EApp (EApp (EVar "min") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi")) (EVar "lo")))))
(DProp false "intBetween over a short range stays inside it" ((pp "a" (TyCon "Int")) (pp "w" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EBinOp "%" (EVar "a") (ELit (LInt 1000000)))) (DoLet false false (PVar "hi") (EBinOp "+" (EVar "lo") (EBinOp "%" (EVar "w") (ELit (LInt 100))))) (DoExpr (EApp (EApp (EApp (EVar "inRange") (EVar "lo")) (EVar "hi")) (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi"))))))
(DTypeSig false "extremeBounds" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "extremeBounds" () (EListLit (EVar "intMinBound") (EBinOp "+" (EVar "intMinBound") (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)) (ELit (LInt 1)) (EBinOp "-" (EVar "intMaxBound") (ELit (LInt 1))) (EVar "intMaxBound")))
(DTypeSig false "insideRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Expectation")))))
(DFunDef false "insideRange" ((PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi"))) (DoExpr (EIf (EBinOp "<" (EVar "lo") (EVar "hi")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (EVar "lo")) (EVar "x")) (EApp (EApp (EVar "expectAtMost") (EVar "hi")) (EVar "x")))) (EApp (EApp (EVar "expectEqual") (EVar "lo")) (EVar "x"))))))
(DTest false "intBetween stays inside every range between the extreme bounds" (EApp (EVar "expectEach") (EApp (EApp (EVar "flatMap") (ELam ((PVar "lo")) (EApp (EApp (EVar "map") (ELam ((PVar "hi")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ""))) (EApp (EApp (EVar "insideRange") (EVar "lo")) (EVar "hi"))))) (EVar "extremeBounds")))) (EVar "extremeBounds"))))
(DTest false "intBetween over the widest range reaches both signs" (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (ELam (PWild) (EApp (EApp (EVar "intBetween") (EVar "intMinBound")) (EVar "intMaxBound")))) (ELit (LInt 1000)))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 500))) (EVar "below")))))
(DTest false "intBetween of a single value is that value and draws nothing" (EBlock (DoLet false false (PVar "moved") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EBlock (DoLet false false (PVar "before") (EApp (EVar "randomState") (ELit LUnit))) (DoLet false false (PVar "x") (EApp (EApp (EVar "intBetween") (ELit (LInt 5))) (ELit (LInt 5)))) (DoLet false false (PVar "y") (EApp (EApp (EVar "intBetween") (EVar "intMaxBound")) (EVar "intMaxBound"))) (DoLet false false (PVar "z") (EApp (EApp (EVar "intBetween") (ELit (LInt 9))) (ELit (LInt 2)))) (DoExpr (ETuple (EVar "x") (EVar "y") (EVar "z") (EBinOp "==" (EVar "before") (EApp (EVar "randomState") (ELit LUnit))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 5)) (EVar "intMaxBound") (ELit (LInt 9)) (EVar "True"))) (EVar "moved")))))
(DTest false "intBetween over two values gives each about half the draws" (EApp (EApp (EVar "expectNear") (ELit (LInt 500))) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (ELit (LInt 1))))) (ELit (LInt 1000)))))))
(DTypeSig false "biasShare" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Float"))))
(DFunDef false "biasShare" ((PLit LUnit)) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 1152921504606846976))))) (ELam (PWild) (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (ELit (LInt 3458764513820540927))))) (ELit (LInt 3000)))) (DoExpr (EBinOp "/" (EApp (EVar "intToFloat") (EVar "below")) (ELit (LFloat 3000.0))))))
(DTest false "intBetween is not biased by a span that is not a power of two" (EBlock (DoLet false false (PVar "share") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (EVar "biasShare"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 0.3))) (EVar "share")) (EApp (EApp (EVar "expectAtMost") (ELit (LFloat 0.36))) (EVar "share")))))))
(DTypeSig false "rollCounts" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "rollCounts" ((PVar "n")) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EVar "arrayMake") (ELit (LInt 7))) (ELit (LInt 0)))) (DoLet false true (PVar "roll") (ELam ((PVar "k")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false (PVar "face") (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "face")) (EBinOp "+" (EApp (EApp (EVar "$core.index") (EVar "counts")) (EVar "face")) (ELit (LInt 1)))) (EVar "counts"))) (DoExpr (EApp (EVar "roll") (EBinOp "-" (EVar "k") (ELit (LInt 1))))))))) (DoExpr (EApp (EVar "roll") (EVar "n"))) (DoExpr (EVar "counts"))))
(DTest false "intBetween 1 6 gives every face about a sixth of the draws" (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EVar "rollCounts") (ELit (LInt 6000)))))) (DoExpr (EApp (EVar "expectAll") (EApp (EApp (EVar "map") (ELam ((PVar "face")) (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EApp (EApp (EVar "$core.index") (EVar "counts")) (EVar "face"))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))))))
(DProp false "float is in [0, 1)" ((pp "_n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EVar "float") (ELit LUnit))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "x") (ELit (LFloat 0.0))) (EBinOp "<" (EVar "x") (ELit (LFloat 1.0)))))))
(DProp false "float is a multiple of 2^-53" ((pp "_n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "y") (EBinOp "*" (EApp (EVar "float") (ELit LUnit)) (ELit (LFloat 9.007199254740992e+15)))) (DoExpr (EBinOp "==" (EVar "y") (EApp (EVar "floor") (EVar "y"))))))
(DTest false "float over 2000 draws spreads across the unit interval" (EBlock (DoLet false false (PVar "lows") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LFloat 0.5))))) (ELam (PWild) (EApp (EVar "float") (ELit LUnit)))) (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EVar "lows")))))
(DProp false "floatBetween stays inside its range" ((pp "a" (TyCon "Int")) (pp "w" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EApp (EVar "intToFloat") (EBinOp "%" (EVar "a") (ELit (LInt 1000))))) (DoLet false false (PVar "hi") (EBinOp "+" (EVar "lo") (EApp (EVar "intToFloat") (EBinOp "+" (EBinOp "%" (EVar "w") (ELit (LInt 1000))) (ELit (LInt 1)))))) (DoLet false false (PVar "x") (EApp (EApp (EVar "floatBetween") (EVar "lo")) (EVar "hi"))) (DoExpr (EIf (EBinOp ">" (EVar "hi") (EVar "lo")) (EBinOp "&&" (EBinOp ">=" (EVar "x") (EVar "lo")) (EBinOp "<" (EVar "x") (EVar "hi"))) (EBinOp "==" (EVar "x") (EVar "lo"))))))
(DTypeSig false "nan" (TyCon "Float"))
(DFunDef false "nan" () (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0))))
(DTypeSig false "inf" (TyCon "Float"))
(DFunDef false "inf" () (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0))))
(DTest false "floatBetween answers the lower bound when the range holds no value" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LFloat 2.5))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 2.5))) (ELit (LFloat 2.5)))) (EApp (EApp (EVar "expectEqual") (ELit (LFloat 3.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 3.0))) (ELit (LFloat 1.0)))) (EApp (EApp (EVar "expectEqual") (ELit (LFloat 1.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 1.0))) (EVar "nan"))) (EApp (EVar "expectTrue") (EApp (EVar "isNaN") (EApp (EApp (EVar "floatBetween") (EVar "nan")) (ELit (LFloat 1.0))))) (EApp (EApp (EVar "expectEqual") (ELit (LFloat 0.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 0.0))) (EVar "inf"))) (EApp (EApp (EVar "expectEqual") (ELit (LFloat 0.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 0.0))) (EBinOp "-" (ELit (LFloat 0.0)) (EVar "inf")))) (EApp (EApp (EVar "expectEqual") (EBinOp "-" (ELit (LFloat 0.0)) (EVar "inf"))) (EApp (EApp (EVar "floatBetween") (EBinOp "-" (ELit (LFloat 0.0)) (EVar "inf"))) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "expectEqual") (EVar "inf")) (EApp (EApp (EVar "floatBetween") (EVar "inf")) (EVar "inf"))))))
(DTest false "floatBetween with no interior draws nothing" (EBlock (DoLet false false (PTuple (PVar "unmoved") (PVar "answered")) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EBlock (DoLet false false (PVar "before") (EApp (EVar "randomState") (ELit LUnit))) (DoLet false false (PVar "answers") (EListLit (EApp (EApp (EVar "floatBetween") (ELit (LFloat 2.5))) (ELit (LFloat 2.5))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 1.0))) (EVar "nan")) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 0.0))) (EVar "inf")))) (DoExpr (ETuple (EBinOp "==" (EVar "before") (EApp (EVar "randomState") (ELit LUnit))) (EApp (EVar "length") (EVar "answers")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (ELit (LInt 3)))) (ETuple (EVar "unmoved") (EVar "answered"))))))
(DTest false "floatBetween over two neighbouring floats can only answer the lower one" (EApp (EApp (EVar "expectEqual") (ELit (LFloat 1.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 1.0))) (ELit (LFloat 1.0000000000000002)))))
(DTypeSig false "wideRange" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "wideRange" ((PVar "n")) (ELetGroup ((lgb "lo" (clause () (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1e+308))))) (lgb "hi" (clause () (ELit (LFloat 1e+308)))) (lgb "go" (clause ((PVar "k") (PVar "bad") (PVar "negative")) (EIf (EBinOp ">=" (EVar "k") (EVar "n")) (ETuple (EVar "bad") (EVar "negative")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "floatBetween") (EVar "lo")) (EVar "hi"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isFinite") (EVar "x")) (EBinOp ">=" (EVar "x") (EVar "lo"))) (EBinOp "<" (EVar "x") (EVar "hi"))) (EVar "bad") (EBinOp "+" (EVar "bad") (ELit (LInt 1))))) (EIf (EBinOp "<" (EVar "x") (ELit (LFloat 0.0))) (EBinOp "+" (EVar "negative") (ELit (LInt 1))) (EVar "negative"))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTest false "floatBetween across the widest finite range neither overflows nor leaves it" (EBlock (DoLet false false (PTuple (PVar "bad") (PVar "negative")) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EVar "wideRange") (ELit (LInt 2000)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "bad")) (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EVar "negative")))))))
(DTest false "bool gives each answer about half the draws" (EBlock (DoLet false false (PVar "trues") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "b")) (EVar "b"))) (ELam (PWild) (EApp (EVar "bool") (ELit LUnit)))) (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EVar "trues")))))
(DTest false "choice of the empty list is None, and of one element that element" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectNone") (EApp (EVar "choice") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "choice") (EListLit (ELit (LInt 7))))))))
(DProp false "choice picks a member of the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EApp (EVar "choice") (EVar "xs")) (arm (PCon "None") () (EApp (EVar "isEmpty") (EVar "xs"))) (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EVar "elem") (EVar "x")) (EVar "xs")))))
(DTest false "choice gives each element about a third of the draws" (EBlock (DoLet false true (PVar "pick") (ELam (PWild) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "choice") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30))))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 20))))) (EVar "pick")) (ELit (LInt 3000)))))))))
(DProp false "shuffle is a permutation" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sort") (EApp (EVar "shuffle") (EVar "xs"))) (EApp (EVar "sort") (EVar "xs"))))
(DTest false "shuffle of the empty list and of one element" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "shuffle") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)))) (EApp (EVar "shuffle") (EListLit (ELit (LInt 7))))))))
(DTest false "shuffle puts each element first about a third of the time" (EBlock (DoLet false true (PVar "first") (ELam (PWild) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "head") (EApp (EVar "shuffle") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 2000))) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 2))))) (EVar "first")) (ELit (LInt 6000)))))))))
(DProp false "sample is the prefix of the shuffle from the same state" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EBinOp "%" (EVar "k") (ELit (LInt 20)))) (DoLet false false (PVar "before") (EApp (EVar "randomState") (ELit LUnit))) (DoLet false false (PVar "drawn") (EApp (EApp (EVar "sample") (EVar "n")) (EVar "xs"))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "before"))) (DoExpr (EBinOp "==" (EVar "drawn") (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "shuffle") (EVar "xs")))))))
(DProp false "sample draws distinct positions of the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "positions") (ERangeList (ELit (LInt 1)) (EApp (EVar "length") (EVar "xs")) true)) (DoLet false false (PVar "drawn") (EApp (EApp (EVar "sample") (EBinOp "%" (EVar "k") (ELit (LInt 20)))) (EVar "positions"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "unique") (EVar "drawn")) (EVar "drawn")) (EBinOp "==" (EApp (EVar "length") (EVar "drawn")) (EApp (EApp (EVar "max") (ELit (LInt 0))) (EApp (EApp (EVar "min") (EBinOp "%" (EVar "k") (ELit (LInt 20)))) (EApp (EVar "length") (EVar "xs")))))) (EApp (EApp (EVar "all") (ELam ((PVar "p")) (EApp (EApp (EVar "elem") (EVar "p")) (EVar "positions")))) (EVar "drawn"))))))
(DTest false "sample with no positive count gives the empty list" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "sample") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "sample") (EUnOp "-" (ELit (LInt 4)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "sample") (ELit (LInt 3))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DTest false "sample of more than the list holds is the whole list shuffled" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "sort") (EApp (EApp (EVar "sample") (ELit (LInt 99))) (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "bytes has the length it was asked for" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EApp (EVar "bytes") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EApp (EVar "bytes") (EUnOp "-" (ELit (LInt 3)))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "B.length") (EApp (EVar "bytes") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EVar "B.length") (EApp (EVar "bytes") (ELit (LInt 1000))))))))
(DTest false "bytes repeats under the same seed and differs under another" (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "withSeed") (ELit (LInt 7))) (ELam (PWild) (EApp (EVar "bytes") (ELit (LInt 64)))))) (DoLet false false (PVar "b") (EApp (EApp (EVar "withSeed") (ELit (LInt 7))) (ELam (PWild) (EApp (EVar "bytes") (ELit (LInt 64)))))) (DoLet false false (PVar "c") (EApp (EApp (EVar "withSeed") (ELit (LInt 8))) (ELam (PWild) (EApp (EVar "bytes") (ELit (LInt 64)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EVar "c")))))))
(DTest false "bytes puts about half of its bytes in the upper half of the range" (EBlock (DoLet false false (PVar "high") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "b")) (EIf (EBinOp ">=" (EVar "b") (ELit (LInt 128))) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n")))) (ELit (LInt 0))) (EApp (EVar "B.toArray") (EApp (EVar "bytes") (ELit (LInt 4000)))))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 2000))) (EVar "high")))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "sumOver" (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "sumOver" ((PVar "f") (PVar "lo0") (PVar "hi0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 256))) (EApp (EApp (EApp (EVar "direct") (EVar "lo")) (EVar "hi")) (ELit (LInt 0))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "direct" (clause ((PVar "i") (PVar "hi") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EVar "acc") (EApp (EApp (EApp (EVar "direct") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi")) (EBinOp "+" (EVar "acc") (EApp (EVar "f") (EVar "i")))))))) (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0"))))
(DData Private "PermutationFacts" () ((variant "PermutationFacts" (ConNamed (field "count" (TyCon "Int")) (field "total" (TyCon "Int")) (field "squares" (TyCon "Int")) (field "moved" (TyCon "Int")) (field "distinct" (TyCon "Int"))))) ())
(DTypeSig false "firstSeen" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "firstSeen" ((PVar "marks") (PVar "x")) (EBlock (DoLet false false (PVar "fresh") (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "marks")) (EVar "x")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "x")) (ELit (LInt 1))) (EVar "marks"))) (DoExpr (EIf (EVar "fresh") (ELit (LInt 1)) (ELit (LInt 0))))))
(DTypeSig false "permutationFacts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "PermutationFacts")))
(DFunDef false "permutationFacts" ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "marks") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoExpr (ERecordCreate "PermutationFacts" ((fa "count" (EVar "n")) (fa "total" (EApp (EApp (EApp (EVar "sumOver") (ELam ((PVar "i")) (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")))) (ELit (LInt 0))) (EVar "n"))) (fa "squares" (EApp (EApp (EApp (EVar "sumOver") (ELam ((PVar "i")) (EBinOp "*" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i"))))) (ELit (LInt 0))) (EVar "n"))) (fa "moved" (EApp (EApp (EApp (EVar "sumOver") (ELam ((PVar "i")) (EIf (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)) (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "n"))) (fa "distinct" (EApp (EApp (EApp (EVar "sumOver") (ELam ((PVar "i")) (EApp (EApp (EVar "firstSeen") (EVar "marks")) (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i"))))) (ELit (LInt 0))) (EVar "n"))))))))
(DTypeSig false "bigSum" (TyCon "Int"))
(DFunDef false "bigSum" () (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2))))
(DTypeSig false "bigSquares" (TyCon "Int"))
(DFunDef false "bigSquares" () (EBinOp "/" (EBinOp "*" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "big")) (ELit (LInt 1)))) (ELit (LInt 6))))
(DTypeSig false "expectPermutation" (TyFun (TyCon "PermutationFacts") (TyCon "Expectation")))
(DFunDef false "expectPermutation" ((PVar "facts")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EFieldAccess (EVar "facts") "count")) (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EFieldAccess (EVar "facts") "total")) (EApp (EApp (EVar "expectEqual") (EVar "bigSquares")) (EFieldAccess (EVar "facts") "squares")) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EFieldAccess (EVar "facts") "distinct")) (EApp (EApp (EVar "expectAtLeast") (EBinOp "-" (EVar "big") (ELit (LInt 1000)))) (EFieldAccess (EVar "facts") "moved")))))
(DTest false "shuffle of 100000 elements is a permutation that moved nearly all of them" (EApp (EVar "expectPermutation") (EApp (EVar "permutationFacts") (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (EVar "big") true)))))
(DTest false "sample of 100000 from 100000 elements is a permutation that moved nearly all of them" (EApp (EVar "expectPermutation") (EApp (EVar "permutationFacts") (EApp (EApp (EVar "sample") (EVar "big")) (ERangeList (ELit (LInt 1)) (EVar "big") true)))))
(DTest false "sample of 50000 from 100000 elements holds 50000 distinct elements" (EBlock (DoLet false false (PVar "facts") (EApp (EVar "permutationFacts") (EApp (EApp (EVar "sample") (ELit (LInt 50000))) (ERangeList (ELit (LInt 1)) (EVar "big") true)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 50000))) (EFieldAccess (EVar "facts") "count")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 50000))) (EFieldAccess (EVar "facts") "distinct")) (EApp (EApp (EVar "expectAtMost") (EVar "bigSum")) (EFieldAccess (EVar "facts") "total")))))))
(DTest false "choice of 100000 elements is one of them" (EMatch (EApp (EVar "choice") (ERangeList (ELit (LInt 1)) (EVar "big") true)) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 1))) (EVar "x")) (EApp (EApp (EVar "expectAtMost") (EVar "big")) (EVar "x"))))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "choice of a non-empty list answered None"))))))
(DTest false "bytes of 100000 has that length" (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "B.length") (EApp (EVar "bytes") (EVar "big")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "unique" false) (mem "sort" false) (mem "take" false))))
(DUse false (UseGroup ("float") ((mem "isFinite" false) (mem "isNaN" false))))
(DUse false (UseGroup ("random") ((mem "bool" false) (mem "bytes" false) (mem "choice" false) (mem "float" false) (mem "floatBetween" false) (mem "intBetween" false) (mem "sample" false) (mem "shuffle" false))))
(DUse false (UseGroup ("test") ((mem "Expectation" false) (mem "expectAll" false) (mem "expectAtLeast" false) (mem "expectAtMost" false) (mem "expectEach" false) (mem "expectEqual" false) (mem "expectNone" false) (mem "expectNotEqual" false) (mem "expectTrue" false) (mem "fail" false))))
(DTypeSig false "withSeed" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyVar "a"))) (TyEffect ("Rand") None (TyVar "a")))))
(DFunDef false "withSeed" ((PVar "s") (PVar "f")) (EBlock (DoLet false false (PVar "original") (EApp (EVar "randomState") (ELit LUnit))) (DoExpr (EApp (EVar "setSeed") (EVar "s"))) (DoLet false false (PVar "r") (EApp (EVar "f") (ELit LUnit))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "original"))) (DoExpr (EVar "r"))))
(DTypeSig false "countWhere" (TyFun (TyFun (TyVar "a") (TyCon "Bool")) (TyFun (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyVar "a"))) (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int"))))))
(DFunDef false "countWhere" ((PVar "p") (PVar "draw") (PVar "n")) (ELetGroup ((lgb "go" (clause ((PVar "k") (PVar "acc")) (EIf (EBinOp ">=" (EVar "k") (EVar "n")) (EVar "acc") (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EApp (EVar "p") (EApp (EVar "draw") (ELit LUnit))) (EBinOp "+" (EVar "acc") (ELit (LInt 1))) (EVar "acc"))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "expectNear" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Expectation"))))
(DFunDef false "expectNear" ((PVar "expected") (PVar "actual")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (EBinOp "-" (EVar "expected") (EBinOp "/" (EVar "expected") (ELit (LInt 5))))) (EVar "actual")) (EApp (EApp (EVar "expectAtMost") (EBinOp "+" (EVar "expected") (EBinOp "/" (EVar "expected") (ELit (LInt 5))))) (EVar "actual")))))
(DTypeSig false "inRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bool")))))
(DFunDef false "inRange" ((PVar "lo") (PVar "hi") (PVar "x")) (EIf (EBinOp "<" (EVar "lo") (EVar "hi")) (EBinOp "&&" (EBinOp ">=" (EVar "x") (EVar "lo")) (EBinOp "<=" (EVar "x") (EVar "hi"))) (EBinOp "==" (EVar "x") (EVar "lo"))))
(DProp false "intBetween stays inside its range" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EApp (EApp (EMethodRef "min") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "max") (EVar "a")) (EVar "b"))) (DoExpr (EApp (EApp (EApp (EVar "inRange") (EVar "lo")) (EVar "hi")) (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi"))))))
(DProp false "intBetween answers the lower bound when the range is empty" ((pp "a" (TyCon "Int")) (pp "b" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EApp (EApp (EMethodRef "max") (EVar "a")) (EVar "b"))) (DoLet false false (PVar "hi") (EApp (EApp (EMethodRef "min") (EVar "a")) (EVar "b"))) (DoExpr (EBinOp "==" (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi")) (EVar "lo")))))
(DProp false "intBetween over a short range stays inside it" ((pp "a" (TyCon "Int")) (pp "w" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EBinOp "%" (EVar "a") (ELit (LInt 1000000)))) (DoLet false false (PVar "hi") (EBinOp "+" (EVar "lo") (EBinOp "%" (EVar "w") (ELit (LInt 100))))) (DoExpr (EApp (EApp (EApp (EVar "inRange") (EVar "lo")) (EVar "hi")) (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi"))))))
(DTypeSig false "extremeBounds" (TyApp (TyCon "List") (TyCon "Int")))
(DFunDef false "extremeBounds" () (EListLit (EVar "intMinBound") (EBinOp "+" (EVar "intMinBound") (ELit (LInt 1))) (EUnOp "-" (ELit (LInt 1))) (ELit (LInt 0)) (ELit (LInt 1)) (EBinOp "-" (EVar "intMaxBound") (ELit (LInt 1))) (EVar "intMaxBound")))
(DTypeSig false "insideRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Expectation")))))
(DFunDef false "insideRange" ((PVar "lo") (PVar "hi")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "intBetween") (EVar "lo")) (EVar "hi"))) (DoExpr (EIf (EBinOp "<" (EVar "lo") (EVar "hi")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (EVar "lo")) (EVar "x")) (EApp (EApp (EVar "expectAtMost") (EVar "hi")) (EVar "x")))) (EApp (EApp (EVar "expectEqual") (EVar "lo")) (EVar "x"))))))
(DTest false "intBetween stays inside every range between the extreme bounds" (EApp (EVar "expectEach") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "lo")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "hi")) (ETuple (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "lo"))) (ELit (LString " to "))) (EApp (EVar "$core.display") (EVar "hi"))) (ELit (LString ""))) (EApp (EApp (EVar "insideRange") (EVar "lo")) (EVar "hi"))))) (EVar "extremeBounds")))) (EVar "extremeBounds"))))
(DTest false "intBetween over the widest range reaches both signs" (EBlock (DoLet false false (PVar "below") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 0))))) (ELam (PWild) (EApp (EApp (EVar "intBetween") (EVar "intMinBound")) (EVar "intMaxBound")))) (ELit (LInt 1000)))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 500))) (EVar "below")))))
(DTest false "intBetween of a single value is that value and draws nothing" (EBlock (DoLet false false (PVar "moved") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EBlock (DoLet false false (PVar "before") (EApp (EVar "randomState") (ELit LUnit))) (DoLet false false (PVar "x") (EApp (EApp (EVar "intBetween") (ELit (LInt 5))) (ELit (LInt 5)))) (DoLet false false (PVar "y") (EApp (EApp (EVar "intBetween") (EVar "intMaxBound")) (EVar "intMaxBound"))) (DoLet false false (PVar "z") (EApp (EApp (EVar "intBetween") (ELit (LInt 9))) (ELit (LInt 2)))) (DoExpr (ETuple (EVar "x") (EVar "y") (EVar "z") (EBinOp "==" (EVar "before") (EApp (EVar "randomState") (ELit LUnit))))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 5)) (EVar "intMaxBound") (ELit (LInt 9)) (EVar "True"))) (EVar "moved")))))
(DTest false "intBetween over two values gives each about half the draws" (EApp (EApp (EVar "expectNear") (ELit (LInt 500))) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 1))))) (ELam (PWild) (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (ELit (LInt 1))))) (ELit (LInt 1000)))))))
(DTypeSig false "biasShare" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Float"))))
(DFunDef false "biasShare" ((PLit LUnit)) (EBlock (DoLet false false (PVar "below") (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 1152921504606846976))))) (ELam (PWild) (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (ELit (LInt 3458764513820540927))))) (ELit (LInt 3000)))) (DoExpr (EBinOp "/" (EApp (EVar "intToFloat") (EVar "below")) (ELit (LFloat 3000.0))))))
(DTest false "intBetween is not biased by a span that is not a power of two" (EBlock (DoLet false false (PVar "share") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (EVar "biasShare"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (ELit (LFloat 0.3))) (EVar "share")) (EApp (EApp (EVar "expectAtMost") (ELit (LFloat 0.36))) (EVar "share")))))))
(DTypeSig false "rollCounts" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyApp (TyCon "Array") (TyCon "Int")))))
(DFunDef false "rollCounts" ((PVar "n")) (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EVar "arrayMake") (ELit (LInt 7))) (ELit (LInt 0)))) (DoLet false true (PVar "roll") (ELam ((PVar "k")) (EIf (EBinOp "<=" (EVar "k") (ELit (LInt 0))) (ELit LUnit) (EBlock (DoLet false false (PVar "face") (EApp (EApp (EVar "intBetween") (ELit (LInt 1))) (ELit (LInt 6)))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "face")) (EBinOp "+" (EApp (EApp (EVar "$core.index") (EVar "counts")) (EVar "face")) (ELit (LInt 1)))) (EVar "counts"))) (DoExpr (EApp (EVar "roll") (EBinOp "-" (EVar "k") (ELit (LInt 1))))))))) (DoExpr (EApp (EVar "roll") (EVar "n"))) (DoExpr (EVar "counts"))))
(DTest false "intBetween 1 6 gives every face about a sixth of the draws" (EBlock (DoLet false false (PVar "counts") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EVar "rollCounts") (ELit (LInt 6000)))))) (DoExpr (EApp (EVar "expectAll") (EApp (EApp (EMethodRef "map") (ELam ((PVar "face")) (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EApp (EApp (EVar "$core.index") (EVar "counts")) (EVar "face"))))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)) (ELit (LInt 4)) (ELit (LInt 5)) (ELit (LInt 6))))))))
(DProp false "float is in [0, 1)" ((pp "_n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "x") (EApp (EVar "float") (ELit LUnit))) (DoExpr (EBinOp "&&" (EBinOp ">=" (EVar "x") (ELit (LFloat 0.0))) (EBinOp "<" (EVar "x") (ELit (LFloat 1.0)))))))
(DProp false "float is a multiple of 2^-53" ((pp "_n" (TyCon "Int"))) (EBlock (DoLet false false (PVar "y") (EBinOp "*" (EApp (EVar "float") (ELit LUnit)) (ELit (LFloat 9.007199254740992e+15)))) (DoExpr (EBinOp "==" (EVar "y") (EApp (EVar "floor") (EVar "y"))))))
(DTest false "float over 2000 draws spreads across the unit interval" (EBlock (DoLet false false (PVar "lows") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LFloat 0.5))))) (ELam (PWild) (EApp (EVar "float") (ELit LUnit)))) (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EVar "lows")))))
(DProp false "floatBetween stays inside its range" ((pp "a" (TyCon "Int")) (pp "w" (TyCon "Int"))) (EBlock (DoLet false false (PVar "lo") (EApp (EVar "intToFloat") (EBinOp "%" (EVar "a") (ELit (LInt 1000))))) (DoLet false false (PVar "hi") (EBinOp "+" (EVar "lo") (EApp (EVar "intToFloat") (EBinOp "+" (EBinOp "%" (EVar "w") (ELit (LInt 1000))) (ELit (LInt 1)))))) (DoLet false false (PVar "x") (EApp (EApp (EVar "floatBetween") (EVar "lo")) (EVar "hi"))) (DoExpr (EIf (EBinOp ">" (EVar "hi") (EVar "lo")) (EBinOp "&&" (EBinOp ">=" (EVar "x") (EVar "lo")) (EBinOp "<" (EVar "x") (EVar "hi"))) (EBinOp "==" (EVar "x") (EVar "lo"))))))
(DTypeSig false "nan" (TyCon "Float"))
(DFunDef false "nan" () (EBinOp "/" (ELit (LFloat 0.0)) (ELit (LFloat 0.0))))
(DTypeSig false "inf" (TyCon "Float"))
(DFunDef false "inf" () (EBinOp "/" (ELit (LFloat 1.0)) (ELit (LFloat 0.0))))
(DTest false "floatBetween answers the lower bound when the range holds no value" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LFloat 2.5))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 2.5))) (ELit (LFloat 2.5)))) (EApp (EApp (EVar "expectEqual") (ELit (LFloat 3.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 3.0))) (ELit (LFloat 1.0)))) (EApp (EApp (EVar "expectEqual") (ELit (LFloat 1.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 1.0))) (EVar "nan"))) (EApp (EVar "expectTrue") (EApp (EVar "isNaN") (EApp (EApp (EVar "floatBetween") (EVar "nan")) (ELit (LFloat 1.0))))) (EApp (EApp (EVar "expectEqual") (ELit (LFloat 0.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 0.0))) (EVar "inf"))) (EApp (EApp (EVar "expectEqual") (ELit (LFloat 0.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 0.0))) (EBinOp "-" (ELit (LFloat 0.0)) (EVar "inf")))) (EApp (EApp (EVar "expectEqual") (EBinOp "-" (ELit (LFloat 0.0)) (EVar "inf"))) (EApp (EApp (EVar "floatBetween") (EBinOp "-" (ELit (LFloat 0.0)) (EVar "inf"))) (ELit (LFloat 0.0)))) (EApp (EApp (EVar "expectEqual") (EVar "inf")) (EApp (EApp (EVar "floatBetween") (EVar "inf")) (EVar "inf"))))))
(DTest false "floatBetween with no interior draws nothing" (EBlock (DoLet false false (PTuple (PVar "unmoved") (PVar "answered")) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EBlock (DoLet false false (PVar "before") (EApp (EVar "randomState") (ELit LUnit))) (DoLet false false (PVar "answers") (EListLit (EApp (EApp (EVar "floatBetween") (ELit (LFloat 2.5))) (ELit (LFloat 2.5))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 1.0))) (EVar "nan")) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 0.0))) (EVar "inf")))) (DoExpr (ETuple (EBinOp "==" (EVar "before") (EApp (EVar "randomState") (ELit LUnit))) (EApp (EMethodRef "length") (EVar "answers")))))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (EVar "True") (ELit (LInt 3)))) (ETuple (EVar "unmoved") (EVar "answered"))))))
(DTest false "floatBetween over two neighbouring floats can only answer the lower one" (EApp (EApp (EVar "expectEqual") (ELit (LFloat 1.0))) (EApp (EApp (EVar "floatBetween") (ELit (LFloat 1.0))) (ELit (LFloat 1.0000000000000002)))))
(DTypeSig false "wideRange" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyTuple (TyCon "Int") (TyCon "Int")))))
(DFunDef false "wideRange" ((PVar "n")) (ELetGroup ((lgb "lo" (clause () (EBinOp "-" (ELit (LFloat 0.0)) (ELit (LFloat 1e+308))))) (lgb "hi" (clause () (ELit (LFloat 1e+308)))) (lgb "go" (clause ((PVar "k") (PVar "bad") (PVar "negative")) (EIf (EBinOp ">=" (EVar "k") (EVar "n")) (ETuple (EVar "bad") (EVar "negative")) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "floatBetween") (EVar "lo")) (EVar "hi"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "k") (ELit (LInt 1)))) (EIf (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isFinite") (EVar "x")) (EBinOp ">=" (EVar "x") (EVar "lo"))) (EBinOp "<" (EVar "x") (EVar "hi"))) (EVar "bad") (EBinOp "+" (EVar "bad") (ELit (LInt 1))))) (EIf (EBinOp "<" (EVar "x") (ELit (LFloat 0.0))) (EBinOp "+" (EVar "negative") (ELit (LInt 1))) (EVar "negative"))))))))) (EApp (EApp (EApp (EVar "go") (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTest false "floatBetween across the widest finite range neither overflows nor leaves it" (EBlock (DoLet false false (PTuple (PVar "bad") (PVar "negative")) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EVar "wideRange") (ELit (LInt 2000)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EVar "bad")) (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EVar "negative")))))))
(DTest false "bool gives each answer about half the draws" (EBlock (DoLet false false (PVar "trues") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "b")) (EVar "b"))) (ELam (PWild) (EApp (EVar "bool") (ELit LUnit)))) (ELit (LInt 2000)))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EVar "trues")))))
(DTest false "choice of the empty list is None, and of one element that element" (EApp (EVar "expectAll") (EListLit (EApp (EVar "expectNone") (EApp (EVar "choice") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 7)))) (EApp (EVar "choice") (EListLit (ELit (LInt 7))))))))
(DProp false "choice picks a member of the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EMatch (EApp (EVar "choice") (EVar "xs")) (arm (PCon "None") () (EApp (EMethodRef "isEmpty") (EVar "xs"))) (arm (PCon "Some" (PVar "x")) () (EApp (EApp (EDictApp "elem") (EVar "x")) (EVar "xs")))))
(DTest false "choice gives each element about a third of the draws" (EBlock (DoLet false true (PVar "pick") (ELam (PWild) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "choice") (EListLit (ELit (LInt 10)) (ELit (LInt 20)) (ELit (LInt 30))))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 1000))) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 20))))) (EVar "pick")) (ELit (LInt 3000)))))))))
(DProp false "shuffle is a permutation" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "sort") (EApp (EVar "shuffle") (EVar "xs"))) (EApp (EVar "sort") (EVar "xs"))))
(DTest false "shuffle of the empty list and of one element" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EVar "shuffle") (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))) (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 7)))) (EApp (EVar "shuffle") (EListLit (ELit (LInt 7))))))))
(DTest false "shuffle puts each element first about a third of the time" (EBlock (DoLet false true (PVar "first") (ELam (PWild) (EApp (EApp (EVar "optionOr") (ELit (LInt 0))) (EApp (EVar "head") (EApp (EVar "shuffle") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 2000))) (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EVar "countWhere") (ELam ((PVar "$sec$s")) (EBinOp "<" (EVar "$sec$s") (ELit (LInt 2))))) (EVar "first")) (ELit (LInt 6000)))))))))
(DProp false "sample is the prefix of the shuffle from the same state" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EBinOp "%" (EVar "k") (ELit (LInt 20)))) (DoLet false false (PVar "before") (EApp (EVar "randomState") (ELit LUnit))) (DoLet false false (PVar "drawn") (EApp (EApp (EVar "sample") (EVar "n")) (EVar "xs"))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "before"))) (DoExpr (EBinOp "==" (EVar "drawn") (EApp (EApp (EVar "take") (EVar "n")) (EApp (EVar "shuffle") (EVar "xs")))))))
(DProp false "sample draws distinct positions of the list" ((pp "xs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "positions") (ERangeList (ELit (LInt 1)) (EApp (EMethodRef "length") (EVar "xs")) true)) (DoLet false false (PVar "drawn") (EApp (EApp (EVar "sample") (EBinOp "%" (EVar "k") (ELit (LInt 20)))) (EVar "positions"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EApp (EVar "unique") (EVar "drawn")) (EVar "drawn")) (EBinOp "==" (EApp (EMethodRef "length") (EVar "drawn")) (EApp (EApp (EMethodRef "max") (ELit (LInt 0))) (EApp (EApp (EMethodRef "min") (EBinOp "%" (EVar "k") (ELit (LInt 20)))) (EApp (EMethodRef "length") (EVar "xs")))))) (EApp (EApp (EDictApp "all") (ELam ((PVar "p")) (EApp (EApp (EDictApp "elem") (EVar "p")) (EVar "positions")))) (EVar "drawn"))))))
(DTest false "sample with no positive count gives the empty list" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "sample") (ELit (LInt 0))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "sample") (EUnOp "-" (ELit (LInt 4)))) (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3))))) (EApp (EApp (EVar "expectEqual") (EListLit)) (EApp (EApp (EVar "sample") (ELit (LInt 3))) (EAnnot (EListLit) (TyApp (TyCon "List") (TyCon "Int"))))))))
(DTest false "sample of more than the list holds is the whole list shuffled" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))) (EApp (EVar "sort") (EApp (EApp (EVar "sample") (ELit (LInt 99))) (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)))))))
(DTest false "bytes has the length it was asked for" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EApp (EVar "bytes") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EApp (EVar "bytes") (EUnOp "-" (ELit (LInt 3)))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "B.length") (EApp (EVar "bytes") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EVar "B.length") (EApp (EVar "bytes") (ELit (LInt 1000))))))))
(DTest false "bytes repeats under the same seed and differs under another" (EBlock (DoLet false false (PVar "a") (EApp (EApp (EVar "withSeed") (ELit (LInt 7))) (ELam (PWild) (EApp (EVar "bytes") (ELit (LInt 64)))))) (DoLet false false (PVar "b") (EApp (EApp (EVar "withSeed") (ELit (LInt 7))) (ELam (PWild) (EApp (EVar "bytes") (ELit (LInt 64)))))) (DoLet false false (PVar "c") (EApp (EApp (EVar "withSeed") (ELit (LInt 8))) (ELam (PWild) (EApp (EVar "bytes") (ELit (LInt 64)))))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "a")) (EVar "b")) (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EVar "c")))))))
(DTest false "bytes puts about half of its bytes in the upper half of the range" (EBlock (DoLet false false (PVar "high") (EApp (EApp (EVar "withSeed") (ELit (LInt 42))) (ELam (PWild) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "b")) (EIf (EBinOp ">=" (EVar "b") (ELit (LInt 128))) (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "n")))) (ELit (LInt 0))) (EApp (EVar "B.toArray") (EApp (EVar "bytes") (ELit (LInt 4000)))))))) (DoExpr (EApp (EApp (EVar "expectNear") (ELit (LInt 2000))) (EVar "high")))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTypeSig false "sumOver" (TyFun (TyFun (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "sumOver" ((PVar "f") (PVar "lo0") (PVar "hi0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 256))) (EApp (EApp (EApp (EVar "direct") (EVar "lo")) (EVar "hi")) (ELit (LInt 0))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EBinOp "+" (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "direct" (clause ((PVar "i") (PVar "hi") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EVar "acc") (EApp (EApp (EApp (EVar "direct") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi")) (EBinOp "+" (EVar "acc") (EApp (EVar "f") (EVar "i")))))))) (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0"))))
(DData Private "PermutationFacts" () ((variant "PermutationFacts" (ConNamed (field "count" (TyCon "Int")) (field "total" (TyCon "Int")) (field "squares" (TyCon "Int")) (field "moved" (TyCon "Int")) (field "distinct" (TyCon "Int"))))) ())
(DTypeSig false "firstSeen" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "firstSeen" ((PVar "marks") (PVar "x")) (EBlock (DoLet false false (PVar "fresh") (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "marks")) (EVar "x")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "x")) (ELit (LInt 1))) (EVar "marks"))) (DoExpr (EIf (EVar "fresh") (ELit (LInt 1)) (ELit (LInt 0))))))
(DTypeSig false "permutationFacts" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyCon "PermutationFacts")))
(DFunDef false "permutationFacts" ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "marks") (EApp (EApp (EVar "arrayMake") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 0)))) (DoExpr (ERecordCreate "PermutationFacts" ((fa "count" (EVar "n")) (fa "total" (EApp (EApp (EApp (EVar "sumOver") (ELam ((PVar "i")) (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")))) (ELit (LInt 0))) (EVar "n"))) (fa "squares" (EApp (EApp (EApp (EVar "sumOver") (ELam ((PVar "i")) (EBinOp "*" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i"))))) (ELit (LInt 0))) (EVar "n"))) (fa "moved" (EApp (EApp (EApp (EVar "sumOver") (ELam ((PVar "i")) (EIf (EBinOp "==" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (ELit (LInt 0)) (ELit (LInt 1))))) (ELit (LInt 0))) (EVar "n"))) (fa "distinct" (EApp (EApp (EApp (EVar "sumOver") (ELam ((PVar "i")) (EApp (EApp (EVar "firstSeen") (EVar "marks")) (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i"))))) (ELit (LInt 0))) (EVar "n"))))))))
(DTypeSig false "bigSum" (TyCon "Int"))
(DFunDef false "bigSum" () (EBinOp "/" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 2))))
(DTypeSig false "bigSquares" (TyCon "Int"))
(DFunDef false "bigSquares" () (EBinOp "/" (EBinOp "*" (EBinOp "*" (EVar "big") (EBinOp "+" (EVar "big") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (ELit (LInt 2)) (EVar "big")) (ELit (LInt 1)))) (ELit (LInt 6))))
(DTypeSig false "expectPermutation" (TyFun (TyCon "PermutationFacts") (TyCon "Expectation")))
(DFunDef false "expectPermutation" ((PVar "facts")) (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EFieldAccess (EVar "facts") "count")) (EApp (EApp (EVar "expectEqual") (EVar "bigSum")) (EFieldAccess (EVar "facts") "total")) (EApp (EApp (EVar "expectEqual") (EVar "bigSquares")) (EFieldAccess (EVar "facts") "squares")) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EFieldAccess (EVar "facts") "distinct")) (EApp (EApp (EVar "expectAtLeast") (EBinOp "-" (EVar "big") (ELit (LInt 1000)))) (EFieldAccess (EVar "facts") "moved")))))
(DTest false "shuffle of 100000 elements is a permutation that moved nearly all of them" (EApp (EVar "expectPermutation") (EApp (EVar "permutationFacts") (EApp (EVar "shuffle") (ERangeList (ELit (LInt 1)) (EVar "big") true)))))
(DTest false "sample of 100000 from 100000 elements is a permutation that moved nearly all of them" (EApp (EVar "expectPermutation") (EApp (EVar "permutationFacts") (EApp (EApp (EVar "sample") (EVar "big")) (ERangeList (ELit (LInt 1)) (EVar "big") true)))))
(DTest false "sample of 50000 from 100000 elements holds 50000 distinct elements" (EBlock (DoLet false false (PVar "facts") (EApp (EVar "permutationFacts") (EApp (EApp (EVar "sample") (ELit (LInt 50000))) (ERangeList (ELit (LInt 1)) (EVar "big") true)))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 50000))) (EFieldAccess (EVar "facts") "count")) (EApp (EApp (EVar "expectEqual") (ELit (LInt 50000))) (EFieldAccess (EVar "facts") "distinct")) (EApp (EApp (EVar "expectAtMost") (EVar "bigSum")) (EFieldAccess (EVar "facts") "total")))))))
(DTest false "choice of 100000 elements is one of them" (EMatch (EApp (EVar "choice") (ERangeList (ELit (LInt 1)) (EVar "big") true)) (arm (PCon "Some" (PVar "x")) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtLeast") (ELit (LInt 1))) (EVar "x")) (EApp (EApp (EVar "expectAtMost") (EVar "big")) (EVar "x"))))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "choice of a non-empty list answered None"))))))
(DTest false "bytes of 100000 has that length" (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "B.length") (EApp (EVar "bytes") (EVar "big")))))
