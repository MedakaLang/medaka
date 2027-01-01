# META
source_lines=261
stages=DESUGAR,MARK
# SOURCE
{- | Random values without effects: each call takes a generator and returns a
   value and the next generator.

   A `Generator` is the state of a random stream. `fromSeed` makes one, and
   each drawing function takes a generator and answers the value it drew
   together with the generator to draw from next. Nothing here has an
   effect: the same generator always gives the same value, so a program
   that passes its generators along explicitly can be run again exactly.

   Every function draws what the function of the same name in the module
   `random` draws: a generator from `fromSeed n` gives the values that the
   seeded stream gives after `setSeed n`, on every engine. Ranges and counts
   that hold nothing are treated as they are there, and draw nothing.

   `split` makes two generators from one, for handing a stream of its own to
   each of two parts of a program.

   A generator is not for secrets: its values follow from its seed. -}

import array.{swapInPlace}
import bytes.{Bytes, fromArrayAssumeByteDomain}
import float.{isFinite}
import u64 as U64

-- The state of a SplitMix64 stream, the algorithm of the runtime's seeded
-- stream: each function below must draw from it exactly as its twin in
-- `stdlib/random.mdk` draws from the runtime, or a seed stops meaning the same
-- stream in both.
{- | The state of a random stream.

   Two generators are equal when they will draw the same values. -}
export data Generator = Generator U64 deriving (Eq, Debug)

{- | The generator for a seed.

   > fst (intBetween 1 6 (fromSeed 42))
   6 -}
export
fromSeed : Int -> Generator
fromSeed seed = Generator (U64.truncate seed)

-- The next 64 bits of the stream.
next : Generator -> (U64, Generator)
next (Generator state) =
  let s = state + 0x9E3779B97F4A7C15
  let z1 = U64.bitXor s (U64.shiftRight s 30) * 0xBF58476D1CE4E5B9
  let z2 = U64.bitXor z1 (U64.shiftRight z1 27) * 0x94D049BB133111EB
  (U64.bitXor z2 (U64.shiftRight z2 31), Generator s)

{- | Two generators from one.

   The first starts a stream of its own, from a state that a draw chooses,
   and the second carries on from the one given.

   > (pair => fst pair == snd pair) (split (fromSeed 1))
   False -}
export
split : Generator -> (Generator, Generator)
split g =
  let (bits, rest) = next g
  (Generator bits, rest)

-- The next draw cut to `mask`, a `2^k - 1` that fits an `Int`.
masked : Int -> Generator -> (Int, Generator)
masked mask g =
  let (bits, rest) = next g
  (U64.toIntTruncating (U64.bitAnd bits (U64.truncate mask)), rest)

-- The smallest `2^k - 1` that is at least `d`. `random` cuts its draws by
-- the same mask, which is what makes the two streams one. This copy is
-- private, and sharing it would be an export outside the approved surface.
maskCovering : Int -> Int
-- lint-disable-next-line rule-duplicate-body
maskCovering d = go 0
  where
    go t = if t >= d then t else go (t * 2 + 1)

-- A uniform draw from `0` to `d`, `d >= 1`: a draw under the smallest mask
-- that covers `d`, drawn again while it is above `d`.
upTo : Int -> Generator -> (Int, Generator)
upTo d g0 = go g0
  where
    go g =
      let (v, rest) = masked (maskCovering d) g
      if v <= d then (v, rest) else go rest

-- A draw from the whole `Int` range, drawn again while it is outside
-- `[lo, hi]`: for a range too wide to have a `checkedSub hi lo`.
wide : Int -> Int -> Generator -> (Int, Generator)
wide lo hi g0 = go g0
  where
    go g =
      let (bits, rest) = next g
      let v =
        U64.toIntTruncating
          (U64.truncate intMinBound + U64.bitAnd bits 0x7FFFFFFFFFFFFFFF)
      if v >= lo && v <= hi then (v, rest) else go rest

{- | A random integer between `lo` and `hi`, both included, exactly uniform
   over the range. A range with `lo >= hi` answers `lo` and the generator it
   was given.

   > fst (intBetween 5 5 (fromSeed 0))
   5
   > fst (intBetween 1 6 (fromSeed 42))
   6 -}
export
intBetween : Int -> Int -> Generator -> (Int, Generator)
intBetween lo hi g
  | lo >= hi = (lo, g)
  | otherwise = match checkedSub hi lo
    Some d =>
      let (v, rest) = upTo d g
      (lo + v, rest)
    None => wide lo hi g

-- `float` and `floatBetween` use 2^53 equally spaced values: every one is a
-- `Float` exactly, so the scaling rounds nothing.
unitSteps : Int
unitSteps = 9007199254740992

{- | A random `Float` in `[0, 1)`: a uniform multiple of `2^-53`.

   > fst (float (fromSeed 42))
   0.7248717246943267 -}
export
float : Generator -> (Float, Generator)
float g =
  let (n, rest) = intBetween 0 (unitSteps - 1) g
  (intToFloat n / intToFloat unitSteps, rest)

{- | A random `Float` in `[lo, hi)`. A range with no interior (`lo >= hi`, a
   NaN bound, or a bound that is infinite) answers `lo` and the generator it
   was given.

   > fst (floatBetween 2.5 2.5 (fromSeed 0))
   2.5
   > fst (floatBetween 1.0 2.0 (fromSeed 42))
   1.7248717246943266 -}
export
floatBetween : Float -> Float -> Generator -> (Float, Generator)
floatBetween lo hi g0
  | not (lo < hi && isFinite lo && isFinite hi) = (lo, g0)
  | isFinite (hi - lo) = go (x => lo + x * (hi - lo)) g0
  | otherwise = go (x => 2.0 * (lo / 2.0 + x * (hi / 2.0 - lo / 2.0))) g0
  where
    go place g =
      let (x, rest) = float g
      let v = place x
      if v < hi then (v, rest) else go place rest

{- | A fair coin.

   > fst (bool (fromSeed 42))
   True -}
export
bool : Generator -> (Bool, Generator)
bool g =
  let (bits, rest) = next g
  (U64.bitAnd bits 1 == 1, rest)

{- | A uniformly chosen element of the list, or `None` for the empty list,
   which draws nothing.

   > fst (choice ([] : List Int) (fromSeed 0))
   None
   > fst (choice [7] (fromSeed 0))
   Some 7 -}
export
choice : List a -> Generator -> (Option a, Generator)
choice [] g = (None, g)
choice xs g =
  let arr = arrayFromList xs
  let (i, rest) = intBetween 0 (arrayLength arr - 1) g
  (Some arr[i], rest)

-- The largest range that `foldRange` hands to a direct loop.
leafSize : Int
leafSize = 256

-- Folds `f` over each index from `lo0` up to but not including `hi0`, in
-- increasing order. The range splits in halves down to `leafSize` indices, so
-- the call depth is logarithmic in the range: a loop with a frame for each
-- index overflows the evaluator's call-depth limit.
foldRange : Int -> Int -> (s -> Int -> s) -> s -> s
foldRange lo0 hi0 f s0 = go lo0 hi0 s0
  where
    go lo hi s
      | hi - lo <= leafSize = direct lo hi s
      | otherwise =
        let mid = lo + (hi - lo) / 2
        go mid hi (go lo mid s)
    direct i hi s = if i >= hi then s else direct (i + 1) hi (f s i)

-- One step of a forward Fisher-Yates shuffle: position `i` takes the element
-- of a position drawn from `i` to the end.
shuffleStep : Array a -> Generator -> Int -> Generator
shuffleStep arr g i =
  let (j, rest) = intBetween i (arrayLength arr - 1) g
  swapInPlace i j arr
  rest

-- Conses element `m - 1 - i` of the array, so that folding `i` upwards from 0
-- gives the first `m` elements in order.
consFromEnd : Array a -> Int -> List a -> Int -> List a
consFromEnd arr m acc i = arr[m - 1 - i] :: acc

-- The first `k` elements of a forward Fisher-Yates shuffle of the list.
shufflePrefix : Int -> List a -> Generator -> (List a, Generator)
shufflePrefix k xs g =
  let arr = arrayFromList xs
  let m = min k (arrayLength arr)
  if m <= 0 then
    ([], g)
  else
    let rest = foldRange 0 m (shuffleStep arr) g
    (foldRange 0 m (consFromEnd arr m) [], rest)

{- | The list in a uniformly random order.

   > fst (shuffle ([] : List Int) (fromSeed 0))
   []
   > fst (shuffle [7] (fromSeed 0))
   [7] -}
export
shuffle : List a -> Generator -> (List a, Generator)
shuffle xs g = shufflePrefix intMaxBound xs g

{- | `k` distinct positions of the list, in a uniformly random order: the
   first `k` elements that `shuffle` would give from the same generator.
   `k <= 0` gives `[]` and `k` of at least the length gives the whole list
   shuffled.

   > fst (sample 0 [1, 2, 3] (fromSeed 0))
   []
   > fst (sample 3 [7] (fromSeed 0))
   [7] -}
export
sample : Int -> List a -> Generator -> (List a, Generator)
sample k xs g = shufflePrefix k xs g

-- Writes the next byte of the stream at index `i`.
byteStep : Array Int -> Generator -> Int -> Generator
byteStep out g i =
  let (v, rest) = masked 255 g
  arraySetUnsafe i v out
  rest

{- | `n` bytes drawn uniformly. `n <= 0` gives empty `Bytes` and the
   generator it was given.

   > fst (bytes 4 (fromSeed 7))
   Bytes "d71c02cb" -}
export
bytes : Int -> Generator -> (Bytes, Generator)
bytes n g
  | n <= 0 = (fromArrayAssumeByteDomain [||], g)
  | otherwise =
    let out = arrayMake n 0
    let rest = foldRange 0 n (byteStep out) g
    (fromArrayAssumeByteDomain out, rest)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "swapInPlace" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("float") ((mem "isFinite" false))))
(DUse false (UseAlias ("u64") "U64"))
(DData Abstract "Generator" () ((variant "Generator" (ConPos (TyCon "U64")))) ())
(DImpl true "Eq" ((TyCon "Generator")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Generator" (PVar "$der$a0")) (PCon "Generator" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Generator")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Generator" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Generator ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "fromSeed" (TyFun (TyCon "Int") (TyCon "Generator")))
(DFunDef false "fromSeed" ((PVar "seed")) (EApp (EVar "Generator") (EApp (EVar "U64.truncate") (EVar "seed"))))
(DTypeSig false "next" (TyFun (TyCon "Generator") (TyTuple (TyCon "U64") (TyCon "Generator"))))
(DFunDef false "next" ((PCon "Generator" (PVar "state"))) (EBlock (DoLet false false (PVar "s") (EBinOp "+" (EVar "state") (ELit (LU64 2654435769 2135587861)))) (DoLet false false (PVar "z1") (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EVar "s")) (EApp (EApp (EVar "U64.shiftRight") (EVar "s")) (ELit (LInt 30)))) (ELit (LU64 3210233709 484763065)))) (DoLet false false (PVar "z2") (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EVar "z1")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z1")) (ELit (LInt 27)))) (ELit (LU64 2496678331 321982955)))) (DoExpr (ETuple (EApp (EApp (EVar "U64.bitXor") (EVar "z2")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z2")) (ELit (LInt 31)))) (EApp (EVar "Generator") (EVar "s"))))))
(DTypeSig true "split" (TyFun (TyCon "Generator") (TyTuple (TyCon "Generator") (TyCon "Generator"))))
(DFunDef false "split" ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "bits") (PVar "rest")) (EApp (EVar "next") (EVar "g"))) (DoExpr (ETuple (EApp (EVar "Generator") (EVar "bits")) (EVar "rest")))))
(DTypeSig false "masked" (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Int") (TyCon "Generator")))))
(DFunDef false "masked" ((PVar "mask") (PVar "g")) (EBlock (DoLet false false (PTuple (PVar "bits") (PVar "rest")) (EApp (EVar "next") (EVar "g"))) (DoExpr (ETuple (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.bitAnd") (EVar "bits")) (EApp (EVar "U64.truncate") (EVar "mask")))) (EVar "rest")))))
(DTypeSig false "maskCovering" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "maskCovering" ((PVar "d")) (ELetGroup ((lgb "go" (clause ((PVar "t")) (EIf (EBinOp ">=" (EVar "t") (EVar "d")) (EVar "t") (EApp (EVar "go") (EBinOp "+" (EBinOp "*" (EVar "t") (ELit (LInt 2))) (ELit (LInt 1)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "upTo" (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Int") (TyCon "Generator")))))
(DFunDef false "upTo" ((PVar "d") (PVar "g0")) (ELetGroup ((lgb "go" (clause ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "v") (PVar "rest")) (EApp (EApp (EVar "masked") (EApp (EVar "maskCovering") (EVar "d"))) (EVar "g"))) (DoExpr (EIf (EBinOp "<=" (EVar "v") (EVar "d")) (ETuple (EVar "v") (EVar "rest")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "g0"))))
(DTypeSig false "wide" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Int") (TyCon "Generator"))))))
(DFunDef false "wide" ((PVar "lo") (PVar "hi") (PVar "g0")) (ELetGroup ((lgb "go" (clause ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "bits") (PVar "rest")) (EApp (EVar "next") (EVar "g"))) (DoLet false false (PVar "v") (EApp (EVar "U64.toIntTruncating") (EBinOp "+" (EApp (EVar "U64.truncate") (EVar "intMinBound")) (EApp (EApp (EVar "U64.bitAnd") (EVar "bits")) (ELit (LU64 2147483647 4294967295)))))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "v") (EVar "lo")) (EBinOp "<=" (EVar "v") (EVar "hi"))) (ETuple (EVar "v") (EVar "rest")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "g0"))))
(DTypeSig true "intBetween" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Int") (TyCon "Generator"))))))
(DFunDef false "intBetween" ((PVar "lo") (PVar "hi") (PVar "g")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (ETuple (EVar "lo") (EVar "g")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "checkedSub") (EVar "hi")) (EVar "lo")) (arm (PCon "Some" (PVar "d")) () (EBlock (DoLet false false (PTuple (PVar "v") (PVar "rest")) (EApp (EApp (EVar "upTo") (EVar "d")) (EVar "g"))) (DoExpr (ETuple (EBinOp "+" (EVar "lo") (EVar "v")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "wide") (EVar "lo")) (EVar "hi")) (EVar "g")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unitSteps" (TyCon "Int"))
(DFunDef false "unitSteps" () (ELit (LInt 9007199254740992)))
(DTypeSig true "float" (TyFun (TyCon "Generator") (TyTuple (TyCon "Float") (TyCon "Generator"))))
(DFunDef false "float" ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "n") (PVar "rest")) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (EBinOp "-" (EVar "unitSteps") (ELit (LInt 1)))) (EVar "g"))) (DoExpr (ETuple (EBinOp "/" (EApp (EVar "intToFloat") (EVar "n")) (EApp (EVar "intToFloat") (EVar "unitSteps"))) (EVar "rest")))))
(DTypeSig true "floatBetween" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyFun (TyCon "Generator") (TyTuple (TyCon "Float") (TyCon "Generator"))))))
(DFunDef false "floatBetween" ((PVar "lo") (PVar "hi") (PVar "g0")) (ELetGroup ((lgb "go" (clause ((PVar "place") (PVar "g")) (EBlock (DoLet false false (PTuple (PVar "x") (PVar "rest")) (EApp (EVar "float") (EVar "g"))) (DoLet false false (PVar "v") (EApp (EVar "place") (EVar "x"))) (DoExpr (EIf (EBinOp "<" (EVar "v") (EVar "hi")) (ETuple (EVar "v") (EVar "rest")) (EApp (EApp (EVar "go") (EVar "place")) (EVar "rest")))))))) (EIf (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "lo") (EVar "hi")) (EApp (EVar "isFinite") (EVar "lo"))) (EApp (EVar "isFinite") (EVar "hi")))) (ETuple (EVar "lo") (EVar "g0")) (EIf (EApp (EVar "isFinite") (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EApp (EVar "go") (ELam ((PVar "x")) (EBinOp "+" (EVar "lo") (EBinOp "*" (EVar "x") (EBinOp "-" (EVar "hi") (EVar "lo")))))) (EVar "g0")) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (ELam ((PVar "x")) (EBinOp "*" (ELit (LFloat 2.0)) (EBinOp "+" (EBinOp "/" (EVar "lo") (ELit (LFloat 2.0))) (EBinOp "*" (EVar "x") (EBinOp "-" (EBinOp "/" (EVar "hi") (ELit (LFloat 2.0))) (EBinOp "/" (EVar "lo") (ELit (LFloat 2.0))))))))) (EVar "g0")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "bool" (TyFun (TyCon "Generator") (TyTuple (TyCon "Bool") (TyCon "Generator"))))
(DFunDef false "bool" ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "bits") (PVar "rest")) (EApp (EVar "next") (EVar "g"))) (DoExpr (ETuple (EBinOp "==" (EApp (EApp (EVar "U64.bitAnd") (EVar "bits")) (ELit (LInt 1))) (ELit (LInt 1))) (EVar "rest")))))
(DTypeSig true "choice" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "Option") (TyVar "a")) (TyCon "Generator")))))
(DFunDef false "choice" ((PList) (PVar "g")) (ETuple (EVar "None") (EVar "g")))
(DFunDef false "choice" ((PVar "xs") (PVar "g")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "i") (PVar "rest")) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "g"))) (DoExpr (ETuple (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i"))) (EVar "rest")))))
(DTypeSig false "leafSize" (TyCon "Int"))
(DFunDef false "leafSize" () (ELit (LInt 256)))
(DTypeSig false "foldRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "s") (TyFun (TyCon "Int") (TyVar "s"))) (TyFun (TyVar "s") (TyVar "s"))))))
(DFunDef false "foldRange" ((PVar "lo0") (PVar "hi0") (PVar "f") (PVar "s0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi") (PVar "s")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (EVar "leafSize")) (EApp (EApp (EApp (EVar "direct") (EVar "lo")) (EVar "hi")) (EVar "s")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi")) (EApp (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EVar "s"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "direct" (clause ((PVar "i") (PVar "hi") (PVar "s")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EVar "s") (EApp (EApp (EApp (EVar "direct") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "f") (EVar "s")) (EVar "i"))))))) (EApp (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0")) (EVar "s0"))))
(DTypeSig false "shuffleStep" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Generator") (TyFun (TyCon "Int") (TyCon "Generator")))))
(DFunDef false "shuffleStep" ((PVar "arr") (PVar "g") (PVar "i")) (EBlock (DoLet false false (PTuple (PVar "j") (PVar "rest")) (EApp (EApp (EApp (EVar "intBetween") (EVar "i")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "g"))) (DoExpr (EApp (EApp (EApp (EVar "swapInPlace") (EVar "i")) (EVar "j")) (EVar "arr"))) (DoExpr (EVar "rest"))))
(DTypeSig false "consFromEnd" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "consFromEnd" ((PVar "arr") (PVar "m") (PVar "acc") (PVar "i")) (EBinOp "::" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EBinOp "-" (EBinOp "-" (EVar "m") (ELit (LInt 1))) (EVar "i"))) (EVar "acc")))
(DTypeSig false "shufflePrefix" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Generator"))))))
(DFunDef false "shufflePrefix" ((PVar "k") (PVar "xs") (PVar "g")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "m") (EApp (EApp (EVar "min") (EVar "k")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoExpr (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 0))) (ETuple (EListLit) (EVar "g")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EApp (EVar "foldRange") (ELit (LInt 0))) (EVar "m")) (EApp (EVar "shuffleStep") (EVar "arr"))) (EVar "g"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "foldRange") (ELit (LInt 0))) (EVar "m")) (EApp (EApp (EVar "consFromEnd") (EVar "arr")) (EVar "m"))) (EListLit)) (EVar "rest"))))))))
(DTypeSig true "shuffle" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Generator")))))
(DFunDef false "shuffle" ((PVar "xs") (PVar "g")) (EApp (EApp (EApp (EVar "shufflePrefix") (EVar "intMaxBound")) (EVar "xs")) (EVar "g")))
(DTypeSig true "sample" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Generator"))))))
(DFunDef false "sample" ((PVar "k") (PVar "xs") (PVar "g")) (EApp (EApp (EApp (EVar "shufflePrefix") (EVar "k")) (EVar "xs")) (EVar "g")))
(DTypeSig false "byteStep" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Generator") (TyFun (TyCon "Int") (TyCon "Generator")))))
(DFunDef false "byteStep" ((PVar "out") (PVar "g") (PVar "i")) (EBlock (DoLet false false (PTuple (PVar "v") (PVar "rest")) (EApp (EApp (EVar "masked") (ELit (LInt 255))) (EVar "g"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "v")) (EVar "out"))) (DoExpr (EVar "rest"))))
(DTypeSig true "bytes" (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Bytes") (TyCon "Generator")))))
(DFunDef false "bytes" ((PVar "n") (PVar "g")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ETuple (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit)) (EVar "g")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LInt 0)))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EApp (EVar "foldRange") (ELit (LInt 0))) (EVar "n")) (EApp (EVar "byteStep") (EVar "out"))) (EVar "g"))) (DoExpr (ETuple (EApp (EVar "fromArrayAssumeByteDomain") (EVar "out")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "swapInPlace" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("float") ((mem "isFinite" false))))
(DUse false (UseAlias ("u64") "U64"))
(DData Abstract "Generator" () ((variant "Generator" (ConPos (TyCon "U64")))) ())
(DImpl true "Eq" ((TyCon "Generator")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PCon "Generator" (PVar "$der$a0")) (PCon "Generator" (PVar "$der$b0"))) () (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")))))))
(DImpl true "Debug" ((TyCon "Generator")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PCon "Generator" (PVar "$der$a0")) () (EBinOp "++" (ELit (LString "Generator ")) (EApp (EVar "$core.derivedDebugWrap") (EApp (EVar "$core.debug") (EVar "$der$a0")))))))))
(DTypeSig true "fromSeed" (TyFun (TyCon "Int") (TyCon "Generator")))
(DFunDef false "fromSeed" ((PVar "seed")) (EApp (EVar "Generator") (EApp (EVar "U64.truncate") (EVar "seed"))))
(DTypeSig false "next" (TyFun (TyCon "Generator") (TyTuple (TyCon "U64") (TyCon "Generator"))))
(DFunDef false "next" ((PCon "Generator" (PVar "state"))) (EBlock (DoLet false false (PVar "s") (EBinOp "+" (EVar "state") (ELit (LU64 2654435769 2135587861)))) (DoLet false false (PVar "z1") (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EVar "s")) (EApp (EApp (EVar "U64.shiftRight") (EVar "s")) (ELit (LInt 30)))) (ELit (LU64 3210233709 484763065)))) (DoLet false false (PVar "z2") (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EVar "z1")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z1")) (ELit (LInt 27)))) (ELit (LU64 2496678331 321982955)))) (DoExpr (ETuple (EApp (EApp (EVar "U64.bitXor") (EVar "z2")) (EApp (EApp (EVar "U64.shiftRight") (EVar "z2")) (ELit (LInt 31)))) (EApp (EVar "Generator") (EVar "s"))))))
(DTypeSig true "split" (TyFun (TyCon "Generator") (TyTuple (TyCon "Generator") (TyCon "Generator"))))
(DFunDef false "split" ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "bits") (PVar "rest")) (EApp (EVar "next") (EVar "g"))) (DoExpr (ETuple (EApp (EVar "Generator") (EVar "bits")) (EVar "rest")))))
(DTypeSig false "masked" (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Int") (TyCon "Generator")))))
(DFunDef false "masked" ((PVar "mask") (PVar "g")) (EBlock (DoLet false false (PTuple (PVar "bits") (PVar "rest")) (EApp (EVar "next") (EVar "g"))) (DoExpr (ETuple (EApp (EVar "U64.toIntTruncating") (EApp (EApp (EVar "U64.bitAnd") (EVar "bits")) (EApp (EVar "U64.truncate") (EVar "mask")))) (EVar "rest")))))
(DTypeSig false "maskCovering" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "maskCovering" ((PVar "d")) (ELetGroup ((lgb "go" (clause ((PVar "t")) (EIf (EBinOp ">=" (EVar "t") (EVar "d")) (EVar "t") (EApp (EVar "go") (EBinOp "+" (EBinOp "*" (EVar "t") (ELit (LInt 2))) (ELit (LInt 1)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "upTo" (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Int") (TyCon "Generator")))))
(DFunDef false "upTo" ((PVar "d") (PVar "g0")) (ELetGroup ((lgb "go" (clause ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "v") (PVar "rest")) (EApp (EApp (EVar "masked") (EApp (EVar "maskCovering") (EVar "d"))) (EVar "g"))) (DoExpr (EIf (EBinOp "<=" (EVar "v") (EVar "d")) (ETuple (EVar "v") (EVar "rest")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "g0"))))
(DTypeSig false "wide" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Int") (TyCon "Generator"))))))
(DFunDef false "wide" ((PVar "lo") (PVar "hi") (PVar "g0")) (ELetGroup ((lgb "go" (clause ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "bits") (PVar "rest")) (EApp (EVar "next") (EVar "g"))) (DoLet false false (PVar "v") (EApp (EVar "U64.toIntTruncating") (EBinOp "+" (EApp (EVar "U64.truncate") (EVar "intMinBound")) (EApp (EApp (EVar "U64.bitAnd") (EVar "bits")) (ELit (LU64 2147483647 4294967295)))))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "v") (EVar "lo")) (EBinOp "<=" (EVar "v") (EVar "hi"))) (ETuple (EVar "v") (EVar "rest")) (EApp (EVar "go") (EVar "rest")))))))) (EApp (EVar "go") (EVar "g0"))))
(DTypeSig true "intBetween" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Int") (TyCon "Generator"))))))
(DFunDef false "intBetween" ((PVar "lo") (PVar "hi") (PVar "g")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (ETuple (EVar "lo") (EVar "g")) (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "checkedSub") (EVar "hi")) (EVar "lo")) (arm (PCon "Some" (PVar "d")) () (EBlock (DoLet false false (PTuple (PVar "v") (PVar "rest")) (EApp (EApp (EVar "upTo") (EVar "d")) (EVar "g"))) (DoExpr (ETuple (EBinOp "+" (EVar "lo") (EVar "v")) (EVar "rest"))))) (arm (PCon "None") () (EApp (EApp (EApp (EVar "wide") (EVar "lo")) (EVar "hi")) (EVar "g")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unitSteps" (TyCon "Int"))
(DFunDef false "unitSteps" () (ELit (LInt 9007199254740992)))
(DTypeSig true "float" (TyFun (TyCon "Generator") (TyTuple (TyCon "Float") (TyCon "Generator"))))
(DFunDef false "float" ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "n") (PVar "rest")) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (EBinOp "-" (EVar "unitSteps") (ELit (LInt 1)))) (EVar "g"))) (DoExpr (ETuple (EBinOp "/" (EApp (EVar "intToFloat") (EVar "n")) (EApp (EVar "intToFloat") (EVar "unitSteps"))) (EVar "rest")))))
(DTypeSig true "floatBetween" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyFun (TyCon "Generator") (TyTuple (TyCon "Float") (TyCon "Generator"))))))
(DFunDef false "floatBetween" ((PVar "lo") (PVar "hi") (PVar "g0")) (ELetGroup ((lgb "go" (clause ((PVar "place") (PVar "g")) (EBlock (DoLet false false (PTuple (PVar "x") (PVar "rest")) (EApp (EVar "float") (EVar "g"))) (DoLet false false (PVar "v") (EApp (EVar "place") (EVar "x"))) (DoExpr (EIf (EBinOp "<" (EVar "v") (EVar "hi")) (ETuple (EVar "v") (EVar "rest")) (EApp (EApp (EVar "go") (EVar "place")) (EVar "rest")))))))) (EIf (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "lo") (EVar "hi")) (EApp (EVar "isFinite") (EVar "lo"))) (EApp (EVar "isFinite") (EVar "hi")))) (ETuple (EVar "lo") (EVar "g0")) (EIf (EApp (EVar "isFinite") (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EApp (EVar "go") (ELam ((PVar "x")) (EBinOp "+" (EVar "lo") (EBinOp "*" (EVar "x") (EBinOp "-" (EVar "hi") (EVar "lo")))))) (EVar "g0")) (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (ELam ((PVar "x")) (EBinOp "*" (ELit (LFloat 2.0)) (EBinOp "+" (EBinOp "/" (EVar "lo") (ELit (LFloat 2.0))) (EBinOp "*" (EVar "x") (EBinOp "-" (EBinOp "/" (EVar "hi") (ELit (LFloat 2.0))) (EBinOp "/" (EVar "lo") (ELit (LFloat 2.0))))))))) (EVar "g0")) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "bool" (TyFun (TyCon "Generator") (TyTuple (TyCon "Bool") (TyCon "Generator"))))
(DFunDef false "bool" ((PVar "g")) (EBlock (DoLet false false (PTuple (PVar "bits") (PVar "rest")) (EApp (EVar "next") (EVar "g"))) (DoExpr (ETuple (EBinOp "==" (EApp (EApp (EVar "U64.bitAnd") (EVar "bits")) (ELit (LInt 1))) (ELit (LInt 1))) (EVar "rest")))))
(DTypeSig true "choice" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "Option") (TyVar "a")) (TyCon "Generator")))))
(DFunDef false "choice" ((PList) (PVar "g")) (ETuple (EVar "None") (EVar "g")))
(DFunDef false "choice" ((PVar "xs") (PVar "g")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PTuple (PVar "i") (PVar "rest")) (EApp (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "g"))) (DoExpr (ETuple (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i"))) (EVar "rest")))))
(DTypeSig false "leafSize" (TyCon "Int"))
(DFunDef false "leafSize" () (ELit (LInt 256)))
(DTypeSig false "foldRange" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyFun (TyVar "s") (TyFun (TyCon "Int") (TyVar "s"))) (TyFun (TyVar "s") (TyVar "s"))))))
(DFunDef false "foldRange" ((PVar "lo0") (PVar "hi0") (PVar "f") (PVar "s0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi") (PVar "s")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (EVar "leafSize")) (EApp (EApp (EApp (EVar "direct") (EVar "lo")) (EVar "hi")) (EVar "s")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi")) (EApp (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EVar "s"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "direct" (clause ((PVar "i") (PVar "hi") (PVar "s")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (EVar "s") (EApp (EApp (EApp (EVar "direct") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi")) (EApp (EApp (EVar "f") (EVar "s")) (EVar "i"))))))) (EApp (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0")) (EVar "s0"))))
(DTypeSig false "shuffleStep" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Generator") (TyFun (TyCon "Int") (TyCon "Generator")))))
(DFunDef false "shuffleStep" ((PVar "arr") (PVar "g") (PVar "i")) (EBlock (DoLet false false (PTuple (PVar "j") (PVar "rest")) (EApp (EApp (EApp (EVar "intBetween") (EVar "i")) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))) (EVar "g"))) (DoExpr (EApp (EApp (EApp (EVar "swapInPlace") (EVar "i")) (EVar "j")) (EVar "arr"))) (DoExpr (EVar "rest"))))
(DTypeSig false "consFromEnd" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "consFromEnd" ((PVar "arr") (PVar "m") (PVar "acc") (PVar "i")) (EBinOp "::" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EBinOp "-" (EBinOp "-" (EVar "m") (ELit (LInt 1))) (EVar "i"))) (EVar "acc")))
(DTypeSig false "shufflePrefix" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Generator"))))))
(DFunDef false "shufflePrefix" ((PVar "k") (PVar "xs") (PVar "g")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "m") (EApp (EApp (EMethodRef "min") (EVar "k")) (EApp (EVar "arrayLength") (EVar "arr")))) (DoExpr (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 0))) (ETuple (EListLit) (EVar "g")) (EBlock (DoLet false false (PVar "rest") (EApp (EApp (EApp (EApp (EVar "foldRange") (ELit (LInt 0))) (EVar "m")) (EApp (EVar "shuffleStep") (EVar "arr"))) (EVar "g"))) (DoExpr (ETuple (EApp (EApp (EApp (EApp (EVar "foldRange") (ELit (LInt 0))) (EVar "m")) (EApp (EApp (EVar "consFromEnd") (EVar "arr")) (EVar "m"))) (EListLit)) (EVar "rest"))))))))
(DTypeSig true "shuffle" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Generator")))))
(DFunDef false "shuffle" ((PVar "xs") (PVar "g")) (EApp (EApp (EApp (EVar "shufflePrefix") (EVar "intMaxBound")) (EVar "xs")) (EVar "g")))
(DTypeSig true "sample" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyFun (TyCon "Generator") (TyTuple (TyApp (TyCon "List") (TyVar "a")) (TyCon "Generator"))))))
(DFunDef false "sample" ((PVar "k") (PVar "xs") (PVar "g")) (EApp (EApp (EApp (EVar "shufflePrefix") (EVar "k")) (EVar "xs")) (EVar "g")))
(DTypeSig false "byteStep" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Generator") (TyFun (TyCon "Int") (TyCon "Generator")))))
(DFunDef false "byteStep" ((PVar "out") (PVar "g") (PVar "i")) (EBlock (DoLet false false (PTuple (PVar "v") (PVar "rest")) (EApp (EApp (EVar "masked") (ELit (LInt 255))) (EVar "g"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "v")) (EVar "out"))) (DoExpr (EVar "rest"))))
(DTypeSig true "bytes" (TyFun (TyCon "Int") (TyFun (TyCon "Generator") (TyTuple (TyCon "Bytes") (TyCon "Generator")))))
(DFunDef false "bytes" ((PVar "n") (PVar "g")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ETuple (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit)) (EVar "g")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LInt 0)))) (DoLet false false (PVar "rest") (EApp (EApp (EApp (EApp (EVar "foldRange") (ELit (LInt 0))) (EVar "n")) (EApp (EVar "byteStep") (EVar "out"))) (EVar "g"))) (DoExpr (ETuple (EApp (EVar "fromArrayAssumeByteDomain") (EVar "out")) (EVar "rest")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
