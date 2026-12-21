# META
source_lines=243
stages=DESUGAR,MARK
# SOURCE
{- | Random values: integers and floats in a range, choices, shuffles and
   samples from the seeded stream, and bytes from the operating system's
   entropy.

   Every function but `secureBytes` and `secureToken` draws from the seeded
   stream that `setSeed`, `randomState` and `restoreRandomState` control: the
   same seed gives the same values on every engine, and without a seed each
   run draws a different stream. The seeded stream is not for secrets.
   `secureBytes` and `secureToken` read the operating system's entropy
   instead, which a seed never reaches and which they never draw from the
   seeded stream.

   A range that holds no value (`lo >= hi`, or a `Float` bound that is not
   finite) answers its lower bound without drawing, and a count of zero or
   less gives an empty result, so none of these functions rejects its
   arguments. -}

import base64.{encodeUrlSafeUnpadded}
import bytes.{Bytes, fromArrayAssumeByteDomain}
import array.{swapInPlace}
import float.{isFinite}

-- The smallest `2^k - 1` that is at least `d`. `random.generator` cuts its
-- draws by the same mask, which is what makes the two streams one. This copy
-- is private, and sharing it would be an export outside the approved surface.
maskCovering : Int -> Int
-- lint-disable-next-line rule-duplicate-body
maskCovering d = go 0
  where
    go t = if t >= d then t else go (t * 2 + 1)

-- A uniform draw from `0` to `d`, `d >= 1`: take a draw from the `2^k` values
-- of the smallest mask that covers `d` and redraw one above `d`. A span that
-- is a power of two never redraws, any other redraws fewer than half the
-- draws, so the result is exactly uniform.
drawUpTo : Int -> <Rand> Int
drawUpTo d = go ()
  where
    go () =
      let v = randomInt 0 (maskCovering d)
      if v <= d then v else go ()

-- A span of `2^62 + 1` values or more (an `Int` is 63 bits wide, so only a
-- range with a negative lower bound and a positive upper bound; a span of
-- `2^62` values still has a `checkedSub hi lo`) draws from the whole `Int`
-- range and keeps the draws inside `[lo, hi]`, at least half of them.
drawWide : Int -> Int -> <Rand> Int
drawWide lo hi = go ()
  where
    go () =
      let v = randomInt intMinBound intMaxBound
      if v >= lo && v <= hi then v else go ()

{- | A random integer between `lo` and `hi`, both included, drawn from the
   seeded stream and exactly uniform over the range. A range with
   `lo >= hi` answers `lo` and draws nothing.

   > intBetween 5 5
   5
   > intBetween 9 2
   9
   > (_ => intBetween 1 6) (setSeed 42)
   6 -}
export
intBetween : Int -> Int -> <Rand> Int
intBetween lo hi
  | lo >= hi = lo
  | otherwise = match checkedSub hi lo
    Some d => lo + drawUpTo d
    None => drawWide lo hi

-- `float` and `floatBetween` use 2^53 equally spaced values: every one is a
-- `Float` exactly, so the scaling rounds nothing.
unitSteps : Int
unitSteps = 9007199254740992

{- | A random `Float` in `[0, 1)`: a uniform multiple of `2^-53`, drawn from
   the seeded stream. This is not the prelude's `randomFloat`, whose range is
   `[-1, 1)`.

   > (_ => float ()) (setSeed 42)
   0.7248717246943267 -}
export
float : Unit -> <Rand> Float
float () = intToFloat (intBetween 0 (unitSteps - 1)) / intToFloat unitSteps

{- | A random `Float` in `[lo, hi)`, drawn from the seeded stream. A range
   with no interior (`lo >= hi`, a NaN bound, or a bound that is infinite)
   answers `lo` and draws nothing. A range wider than the largest finite
   `Float` is handled without overflow.

   > floatBetween 2.5 2.5
   2.5
   > (_ => floatBetween 1.0 2.0) (setSeed 42)
   1.7248717246943266 -}
export
floatBetween : Float -> Float -> <Rand> Float
floatBetween lo hi
  | not (lo < hi && isFinite lo && isFinite hi) = lo
  | isFinite (hi - lo) = go (x => lo + x * (hi - lo))
  | otherwise = go (x => 2.0 * (lo / 2.0 + x * (hi / 2.0 - lo / 2.0)))
  where
    go place =
      let v = place (float ())
      if v < hi then v else go place

{- | A fair coin, drawn from the seeded stream.

   > (_ => bool ()) (setSeed 42)
   True -}
export
bool : Unit -> <Rand> Bool
bool () = randomBool ()

{- | A uniformly chosen element of the list, or `None` for the empty list.
   Draws from the seeded stream, and draws nothing from an empty list.

   > choice ([] : List Int)
   None
   > choice [7]
   Some 7 -}
export
choice : List a -> <Rand> Option a
choice [] = None
choice xs =
  let arr = arrayFromList xs
  Some arr[intBetween 0 (arrayLength arr - 1)]

-- The largest range that `eachIndex` and `consRange` hand to a direct loop.
leafSize : Int
leafSize = 256

-- Runs `f i` for each `i` from `lo0` up to but not including `hi0`, in
-- increasing order. The range splits in halves down to `leafSize` indices,
-- which a direct loop runs, so the call depth is logarithmic in the range; a
-- loop with a frame per index overflows the evaluator's call-depth limit.
eachIndex : Int -> Int -> (Int -> <e> Unit) -> <e> Unit
eachIndex lo0 hi0 f = go lo0 hi0
  where
    go lo hi
      | hi - lo <= leafSize = direct lo hi
      | otherwise =
        let mid = lo + (hi - lo) / 2
        go lo mid
        go mid hi
    direct i hi =
      if i >= hi then
        ()
      else
        f i
        direct (i + 1) hi

-- The elements `lo` up to but not including `hi` of the array, consed onto
-- `tail`. It splits like `eachIndex`: `Foldable Array`'s `toList` overflows
-- the evaluator's call-depth limit on a long array.
consRange : Array a -> Int -> Int -> List a -> List a
consRange arr lo0 hi0 tail0 = go lo0 hi0 tail0
  where
    go lo hi tail
      | hi - lo <= leafSize = direct lo (hi - 1) tail
      | otherwise =
        let mid = lo + (hi - lo) / 2
        go lo mid (go mid hi tail)
    direct lo i acc = if i < lo then acc else direct lo (i - 1) (arr[i] :: acc)

-- The first `k` elements of a forward Fisher-Yates shuffle of the list: step
-- `i` swaps position `i` with a position drawn from `i` to the end, so each
-- step is final once taken and the first `k` steps leave the same prefix that
-- the whole shuffle would.
shufflePrefix : Int -> List a -> <Rand> List a
shufflePrefix k xs =
  let arr = arrayFromList xs
  let n = arrayLength arr
  let m = min k n
  if m <= 0 then
    []
  else
    eachIndex 0 m (i => swapInPlace i (intBetween i (n - 1)) arr)
    consRange arr 0 m []

{- | The list in a uniformly random order (a forward Fisher-Yates shuffle),
   drawn from the seeded stream.

   > shuffle ([] : List Int)
   []
   > shuffle [7]
   [7] -}
export
shuffle : List a -> <Rand> List a
shuffle xs = shufflePrefix intMaxBound xs

{- | `k` distinct positions of the list, in a uniformly random order: the
   first `k` elements that `shuffle` would give from the same state. `k <= 0`
   gives `[]` and `k` of at least the length gives the whole list shuffled.

   > sample 0 [1, 2, 3]
   []
   > sample 3 [7]
   [7] -}
export
sample : Int -> List a -> <Rand> List a
sample k xs = shufflePrefix k xs

{- | `n` bytes drawn uniformly from the seeded stream, so the same seed gives
   the same bytes on every engine. For a secret, use `secureBytes`, which
   reads the operating system's entropy instead. `n <= 0` gives empty
   `Bytes`.

   > (_ => bytes 4) (setSeed 7)
   Bytes "d71c02cb" -}
export
bytes : Int -> <Rand> Bytes
bytes n
  | n <= 0 = fromArrayAssumeByteDomain [||]
  | otherwise =
    let out = arrayMake n 0
    eachIndex 0 n (i => arraySetUnsafe i (randomInt 0 255) out)
    fromArrayAssumeByteDomain out

{- | `n` bytes from the operating system's entropy source. This reads the host
   and never the seeded stream: `setSeed` does not repeat it, and a call
   does not move `randomState`. Nothing branches on the bytes. `n <= 0` gives
   empty `Bytes`. Panics when the host's entropy source fails.

   > secureBytes 0
   Bytes "" -}
export
secureBytes : Int -> <Rand> Bytes
secureBytes n =
  if n <= 0 then
    fromArrayAssumeByteDomain [||]
  else
    fromArrayAssumeByteDomain (osEntropyBytes n)

{- | A URL-safe token: `n` bytes of `secureBytes`, written as unpadded
   URL-safe base64 (`4n/3` characters, rounded up). `n <= 0` gives `""`.
   Panics when the host's entropy source fails.

   > secureToken 0
   "" -}
export
secureToken : Int -> <Rand> String
secureToken n = encodeUrlSafeUnpadded (secureBytes n)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("base64") ((mem "encodeUrlSafeUnpadded" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("array") ((mem "swapInPlace" false))))
(DUse false (UseGroup ("float") ((mem "isFinite" false))))
(DTypeSig false "maskCovering" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "maskCovering" ((PVar "d")) (ELetGroup ((lgb "go" (clause ((PVar "t")) (EIf (EBinOp ">=" (EVar "t") (EVar "d")) (EVar "t") (EApp (EVar "go") (EBinOp "+" (EBinOp "*" (EVar "t") (ELit (LInt 2))) (ELit (LInt 1)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "drawUpTo" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int"))))
(DFunDef false "drawUpTo" ((PVar "d")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "randomInt") (ELit (LInt 0))) (EApp (EVar "maskCovering") (EVar "d")))) (DoExpr (EIf (EBinOp "<=" (EVar "v") (EVar "d")) (EVar "v") (EApp (EVar "go") (ELit LUnit)))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "drawWide" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int")))))
(DFunDef false "drawWide" ((PVar "lo") (PVar "hi")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "randomInt") (EVar "intMinBound")) (EVar "intMaxBound"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "v") (EVar "lo")) (EBinOp "<=" (EVar "v") (EVar "hi"))) (EVar "v") (EApp (EVar "go") (ELit LUnit)))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "intBetween" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int")))))
(DFunDef false "intBetween" ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "checkedSub") (EVar "hi")) (EVar "lo")) (arm (PCon "Some" (PVar "d")) () (EBinOp "+" (EVar "lo") (EApp (EVar "drawUpTo") (EVar "d")))) (arm (PCon "None") () (EApp (EApp (EVar "drawWide") (EVar "lo")) (EVar "hi")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unitSteps" (TyCon "Int"))
(DFunDef false "unitSteps" () (ELit (LInt 9007199254740992)))
(DTypeSig true "float" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Float"))))
(DFunDef false "float" ((PLit LUnit)) (EBinOp "/" (EApp (EVar "intToFloat") (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (EBinOp "-" (EVar "unitSteps") (ELit (LInt 1))))) (EApp (EVar "intToFloat") (EVar "unitSteps"))))
(DTypeSig true "floatBetween" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyEffect ("Rand") None (TyCon "Float")))))
(DFunDef false "floatBetween" ((PVar "lo") (PVar "hi")) (ELetGroup ((lgb "go" (clause ((PVar "place")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "place") (EApp (EVar "float") (ELit LUnit)))) (DoExpr (EIf (EBinOp "<" (EVar "v") (EVar "hi")) (EVar "v") (EApp (EVar "go") (EVar "place")))))))) (EIf (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "lo") (EVar "hi")) (EApp (EVar "isFinite") (EVar "lo"))) (EApp (EVar "isFinite") (EVar "hi")))) (EVar "lo") (EIf (EApp (EVar "isFinite") (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EVar "go") (ELam ((PVar "x")) (EBinOp "+" (EVar "lo") (EBinOp "*" (EVar "x") (EBinOp "-" (EVar "hi") (EVar "lo")))))) (EIf (EVar "otherwise") (EApp (EVar "go") (ELam ((PVar "x")) (EBinOp "*" (ELit (LFloat 2.0)) (EBinOp "+" (EBinOp "/" (EVar "lo") (ELit (LFloat 2.0))) (EBinOp "*" (EVar "x") (EBinOp "-" (EBinOp "/" (EVar "hi") (ELit (LFloat 2.0))) (EBinOp "/" (EVar "lo") (ELit (LFloat 2.0))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "bool" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Bool"))))
(DFunDef false "bool" ((PLit LUnit)) (EApp (EVar "randomBool") (ELit LUnit)))
(DTypeSig true "choice" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("Rand") None (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "choice" ((PList)) (EVar "None"))
(DFunDef false "choice" ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "arr")) (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))))))))
(DTypeSig false "leafSize" (TyCon "Int"))
(DFunDef false "leafSize" () (ELit (LInt 256)))
(DTypeSig false "eachIndex" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "eachIndex" ((PVar "lo0") (PVar "hi0") (PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (EVar "leafSize")) (EApp (EApp (EVar "direct") (EVar "lo")) (EVar "hi")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))) (DoExpr (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "direct" (clause ((PVar "i") (PVar "hi")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "f") (EVar "i"))) (DoExpr (EApp (EApp (EVar "direct") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi")))))))) (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0"))))
(DTypeSig false "consRange" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "consRange" ((PVar "arr") (PVar "lo0") (PVar "hi0") (PVar "tail0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi") (PVar "tail")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (EVar "leafSize")) (EApp (EApp (EApp (EVar "direct") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "tail")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EApp (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi")) (EVar "tail"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "direct" (clause ((PVar "lo") (PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "direct") (EVar "lo")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (EVar "acc"))))))) (EApp (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0")) (EVar "tail0"))))
(DTypeSig false "shufflePrefix" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "shufflePrefix" ((PVar "k") (PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "m") (EApp (EApp (EVar "min") (EVar "k")) (EVar "n"))) (DoExpr (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 0))) (EListLit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "eachIndex") (ELit (LInt 0))) (EVar "m")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "swapInPlace") (EVar "i")) (EApp (EApp (EVar "intBetween") (EVar "i")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EVar "arr"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "consRange") (EVar "arr")) (ELit (LInt 0))) (EVar "m")) (EListLit))))))))
(DTypeSig true "shuffle" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "shuffle" ((PVar "xs")) (EApp (EApp (EVar "shufflePrefix") (EVar "intMaxBound")) (EVar "xs")))
(DTypeSig true "sample" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sample" ((PVar "k") (PVar "xs")) (EApp (EApp (EVar "shufflePrefix") (EVar "k")) (EVar "xs")))
(DTypeSig true "bytes" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Bytes"))))
(DFunDef false "bytes" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "eachIndex") (ELit (LInt 0))) (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "randomInt") (ELit (LInt 0))) (ELit (LInt 255)))) (EVar "out"))))) (DoExpr (EApp (EVar "fromArrayAssumeByteDomain") (EVar "out")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "secureBytes" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Bytes"))))
(DFunDef false "secureBytes" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit)) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "osEntropyBytes") (EVar "n")))))
(DTypeSig true "secureToken" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "String"))))
(DFunDef false "secureToken" ((PVar "n")) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "secureBytes") (EVar "n"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("base64") ((mem "encodeUrlSafeUnpadded" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("array") ((mem "swapInPlace" false))))
(DUse false (UseGroup ("float") ((mem "isFinite" false))))
(DTypeSig false "maskCovering" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "maskCovering" ((PVar "d")) (ELetGroup ((lgb "go" (clause ((PVar "t")) (EIf (EBinOp ">=" (EVar "t") (EVar "d")) (EVar "t") (EApp (EVar "go") (EBinOp "+" (EBinOp "*" (EVar "t") (ELit (LInt 2))) (ELit (LInt 1)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "drawUpTo" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int"))))
(DFunDef false "drawUpTo" ((PVar "d")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "randomInt") (ELit (LInt 0))) (EApp (EVar "maskCovering") (EVar "d")))) (DoExpr (EIf (EBinOp "<=" (EVar "v") (EVar "d")) (EVar "v") (EApp (EVar "go") (ELit LUnit)))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig false "drawWide" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int")))))
(DFunDef false "drawWide" ((PVar "lo") (PVar "hi")) (ELetGroup ((lgb "go" (clause ((PLit LUnit)) (EBlock (DoLet false false (PVar "v") (EApp (EApp (EVar "randomInt") (EVar "intMinBound")) (EVar "intMaxBound"))) (DoExpr (EIf (EBinOp "&&" (EBinOp ">=" (EVar "v") (EVar "lo")) (EBinOp "<=" (EVar "v") (EVar "hi"))) (EVar "v") (EApp (EVar "go") (ELit LUnit)))))))) (EApp (EVar "go") (ELit LUnit))))
(DTypeSig true "intBetween" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Int")))))
(DFunDef false "intBetween" ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">=" (EVar "lo") (EVar "hi")) (EVar "lo") (EIf (EVar "otherwise") (EMatch (EApp (EApp (EVar "checkedSub") (EVar "hi")) (EVar "lo")) (arm (PCon "Some" (PVar "d")) () (EBinOp "+" (EVar "lo") (EApp (EVar "drawUpTo") (EVar "d")))) (arm (PCon "None") () (EApp (EApp (EVar "drawWide") (EVar "lo")) (EVar "hi")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "unitSteps" (TyCon "Int"))
(DFunDef false "unitSteps" () (ELit (LInt 9007199254740992)))
(DTypeSig true "float" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Float"))))
(DFunDef false "float" ((PLit LUnit)) (EBinOp "/" (EApp (EVar "intToFloat") (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (EBinOp "-" (EVar "unitSteps") (ELit (LInt 1))))) (EApp (EVar "intToFloat") (EVar "unitSteps"))))
(DTypeSig true "floatBetween" (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyEffect ("Rand") None (TyCon "Float")))))
(DFunDef false "floatBetween" ((PVar "lo") (PVar "hi")) (ELetGroup ((lgb "go" (clause ((PVar "place")) (EBlock (DoLet false false (PVar "v") (EApp (EVar "place") (EApp (EVar "float") (ELit LUnit)))) (DoExpr (EIf (EBinOp "<" (EVar "v") (EVar "hi")) (EVar "v") (EApp (EVar "go") (EVar "place")))))))) (EIf (EApp (EVar "not") (EBinOp "&&" (EBinOp "&&" (EBinOp "<" (EVar "lo") (EVar "hi")) (EApp (EVar "isFinite") (EVar "lo"))) (EApp (EVar "isFinite") (EVar "hi")))) (EVar "lo") (EIf (EApp (EVar "isFinite") (EBinOp "-" (EVar "hi") (EVar "lo"))) (EApp (EVar "go") (ELam ((PVar "x")) (EBinOp "+" (EVar "lo") (EBinOp "*" (EVar "x") (EBinOp "-" (EVar "hi") (EVar "lo")))))) (EIf (EVar "otherwise") (EApp (EVar "go") (ELam ((PVar "x")) (EBinOp "*" (ELit (LFloat 2.0)) (EBinOp "+" (EBinOp "/" (EVar "lo") (ELit (LFloat 2.0))) (EBinOp "*" (EVar "x") (EBinOp "-" (EBinOp "/" (EVar "hi") (ELit (LFloat 2.0))) (EBinOp "/" (EVar "lo") (ELit (LFloat 2.0))))))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))))
(DTypeSig true "bool" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "Bool"))))
(DFunDef false "bool" ((PLit LUnit)) (EApp (EVar "randomBool") (ELit LUnit)))
(DTypeSig true "choice" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("Rand") None (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "choice" ((PList)) (EVar "None"))
(DFunDef false "choice" ((PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoExpr (EApp (EVar "Some") (EApp (EApp (EVar "$core.index") (EVar "arr")) (EApp (EApp (EVar "intBetween") (ELit (LInt 0))) (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 1)))))))))
(DTypeSig false "leafSize" (TyCon "Int"))
(DFunDef false "leafSize" () (ELit (LInt 256)))
(DTypeSig false "eachIndex" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Unit"))) (TyEffect () (Some "e") (TyCon "Unit"))))))
(DFunDef false "eachIndex" ((PVar "lo0") (PVar "hi0") (PVar "f")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (EVar "leafSize")) (EApp (EApp (EVar "direct") (EVar "lo")) (EVar "hi")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid"))) (DoExpr (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "direct" (clause ((PVar "i") (PVar "hi")) (EIf (EBinOp ">=" (EVar "i") (EVar "hi")) (ELit LUnit) (EBlock (DoExpr (EApp (EVar "f") (EVar "i"))) (DoExpr (EApp (EApp (EVar "direct") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "hi")))))))) (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0"))))
(DTypeSig false "consRange" (TyFun (TyApp (TyCon "Array") (TyVar "a")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))))
(DFunDef false "consRange" ((PVar "arr") (PVar "lo0") (PVar "hi0") (PVar "tail0")) (ELetGroup ((lgb "go" (clause ((PVar "lo") (PVar "hi") (PVar "tail")) (EIf (EBinOp "<=" (EBinOp "-" (EVar "hi") (EVar "lo")) (EVar "leafSize")) (EApp (EApp (EApp (EVar "direct") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "tail")) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "mid") (EBinOp "+" (EVar "lo") (EBinOp "/" (EBinOp "-" (EVar "hi") (EVar "lo")) (ELit (LInt 2))))) (DoExpr (EApp (EApp (EApp (EVar "go") (EVar "lo")) (EVar "mid")) (EApp (EApp (EApp (EVar "go") (EVar "mid")) (EVar "hi")) (EVar "tail"))))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "direct" (clause ((PVar "lo") (PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "direct") (EVar "lo")) (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "::" (EApp (EApp (EVar "$core.index") (EVar "arr")) (EVar "i")) (EVar "acc"))))))) (EApp (EApp (EApp (EVar "go") (EVar "lo0")) (EVar "hi0")) (EVar "tail0"))))
(DTypeSig false "shufflePrefix" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "shufflePrefix" ((PVar "k") (PVar "xs")) (EBlock (DoLet false false (PVar "arr") (EApp (EVar "arrayFromList") (EVar "xs"))) (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "arr"))) (DoLet false false (PVar "m") (EApp (EApp (EMethodRef "min") (EVar "k")) (EVar "n"))) (DoExpr (EIf (EBinOp "<=" (EVar "m") (ELit (LInt 0))) (EListLit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "eachIndex") (ELit (LInt 0))) (EVar "m")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "swapInPlace") (EVar "i")) (EApp (EApp (EVar "intBetween") (EVar "i")) (EBinOp "-" (EVar "n") (ELit (LInt 1))))) (EVar "arr"))))) (DoExpr (EApp (EApp (EApp (EApp (EVar "consRange") (EVar "arr")) (ELit (LInt 0))) (EVar "m")) (EListLit))))))))
(DTypeSig true "shuffle" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "shuffle" ((PVar "xs")) (EApp (EApp (EVar "shufflePrefix") (EVar "intMaxBound")) (EVar "xs")))
(DTypeSig true "sample" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("Rand") None (TyApp (TyCon "List") (TyVar "a"))))))
(DFunDef false "sample" ((PVar "k") (PVar "xs")) (EApp (EApp (EVar "shufflePrefix") (EVar "k")) (EVar "xs")))
(DTypeSig true "bytes" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Bytes"))))
(DFunDef false "bytes" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit)) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "out") (EApp (EApp (EVar "arrayMake") (EVar "n")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EApp (EVar "eachIndex") (ELit (LInt 0))) (EVar "n")) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "randomInt") (ELit (LInt 0))) (ELit (LInt 255)))) (EVar "out"))))) (DoExpr (EApp (EVar "fromArrayAssumeByteDomain") (EVar "out")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "secureBytes" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "Bytes"))))
(DFunDef false "secureBytes" ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (EApp (EVar "fromArrayAssumeByteDomain") (EArrayLit)) (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "osEntropyBytes") (EVar "n")))))
(DTypeSig true "secureToken" (TyFun (TyCon "Int") (TyEffect ("Rand") None (TyCon "String"))))
(DFunDef false "secureToken" ((PVar "n")) (EApp (EVar "encodeUrlSafeUnpadded") (EApp (EVar "secureBytes") (EVar "n"))))
