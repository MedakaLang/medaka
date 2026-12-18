# META
source_lines=173
stages=DESUGAR,MARK
# SOURCE
{- | A list with at least one element.

   `NonEmpty a` is a first element and a tail, so it cannot be empty. That
   makes `head`, `maximum`, and `minimum` total: they return the element
   itself rather than an `Option`. Build one with `singleton`, `fromList`,
   or the `NonEmpty` constructor.

   Import the module by name, `import non_empty`, and call `non_empty.head`
   and the rest qualified, since the names overlap with `list`'s. -}

import core.{
  Ordering(..),
  Ord,
  Debug,
  Display,
  Mappable,
  Foldable,
  Traversable,
  Semigroup,
  Option(..),
}

-- | A first element and the rest of the list.
public export data NonEmpty a = NonEmpty a (List a)

-- # Construction

{- | A list holding one element.

   > toList (singleton 9)
   [9] -}
export
singleton : a -> NonEmpty a
singleton x = NonEmpty x []

-- > head (singleton 9)
-- 9

{- | A non-empty list holding the elements of a list, or `None` when the
   list is empty.

   The inverse of `toList`.

   > fromList [1, 2, 3]
   Some (NonEmpty [1, 2, 3])
   > fromList ([] : List Int)
   None -}
export
fromList : List a -> Option (NonEmpty a)
fromList [] = None
fromList (x :: rest) = Some (NonEmpty x rest)

-- # Accessing elements

{- | The first element.

   > head (NonEmpty 7 [8, 9])
   7 -}
export
head : NonEmpty a -> a
head (NonEmpty x _) = x

{- | The last element.

   > last (NonEmpty 7 [8, 9])
   9 -}
export
last : NonEmpty a -> a
last ne = reduce (_ y => y) ne

{- | The elements after the first.

   > tail (NonEmpty 7 [8, 9])
   [8, 9] -}
export
tail : NonEmpty a -> List a
tail (NonEmpty _ xs) = xs

{- | A left fold seeded with the first element, so `reduce f (NonEmpty x1 [x2, x3])`
   is `f (f x1 x2) x3`.

   > reduce (a b => a - b) (NonEmpty 10 [1, 2])
   7 -}
export
reduce : (a -> a -> <e> a) -> NonEmpty a -> <e> a
reduce f (NonEmpty x xs) = reduceFrom f x xs

-- The list is walked in chunks of 1024 elements: one frame per chunk and one
-- per element of the current chunk.
reduceFrom : (a -> a -> <e> a) -> a -> List a -> <e> a
reduceFrom _ acc [] = acc
reduceFrom f acc xs = match reduceChunk f 1024 acc xs
  (acc2, rest) => reduceFrom f acc2 rest

reduceChunk : (a -> a -> <e> a) -> Int -> a -> List a -> <e> (a, List a)
reduceChunk _ _ acc [] = (acc, [])
reduceChunk _ 0 acc xs = (acc, xs)
reduceChunk f k acc (y :: rest) = reduceChunk f (k - 1) (f acc y) rest

{- | The largest element.

   > maximum (NonEmpty 3 [1, 4, 1, 5])
   5 -}
export
maximum : Ord a => NonEmpty a -> a
maximum (NonEmpty x xs) = fold (acc y => max y acc) x xs

{- | The smallest element.

   > minimum (NonEmpty 3 [1, 4, 1, 5])
   1 -}
export
minimum : Ord a => NonEmpty a -> a
minimum (NonEmpty x xs) = fold (acc y => min y acc) x xs

-- ── Instances ──────────────────────────────────────────────────────────────

{- | `map` applies a function to every element.

   > toList (map (n => n * 2) (NonEmpty 1 [2, 3]))
   [2, 4, 6] -}
export impl Mappable NonEmpty where
  map f (NonEmpty x xs) = NonEmpty (f x) (map f xs)

{- | The `Foldable` methods visit the elements in order, first element
   first, except `foldRight`, which combines from the last element back.
   `toList` gives back the plain list.

   > toList (NonEmpty 1 [2, 3])
   [1, 2, 3] -}
export impl Foldable NonEmpty where
  fold f z (NonEmpty x xs) = fold f (f z x) xs
  foldRight f z (NonEmpty x xs) = foldRight f (foldRight f z xs) [x]
  toList (NonEmpty x xs) = x :: xs
  isEmpty _ = False
  length (NonEmpty _ xs) = 1 + length xs

-- > fold (acc y => acc + y) 0 (NonEmpty 1 [2, 3])
-- 6

export impl Traversable NonEmpty where
  traverse f (NonEmpty x xs) =
    andThen (f x) (y => map (NonEmpty y) (traverse f xs))

{- | `++` concatenates two non-empty lists.

   > toList (append (NonEmpty 1 [2]) (NonEmpty 3 [4]))
   [1, 2, 3, 4] -}
export impl Semigroup (NonEmpty a) where
  append (NonEmpty x xs) other = NonEmpty x (xs ++ toList other)

export impl Eq (NonEmpty a) requires Eq a where
  eq (NonEmpty x xs) (NonEmpty y ys) = eq x y && eq xs ys

export impl Debug (NonEmpty a) requires Debug a where
  debug ne = "NonEmpty \{debug (toList ne)}"

{- | `display` renders a non-empty list as `NonEmpty [x, ...]`.

   > display (NonEmpty 1 [2, 3])
   "NonEmpty [1, 2, 3]" -}
export impl Display (NonEmpty a) requires Display a where
  display ne = "NonEmpty \{toList ne}"

-- ── Properties ─────────────────────────────────────────────────────────────

prop "singleton has one element" (x : Int) = eq (toList (singleton x)) [x]

prop "head is the first element" (x : Int) (xs : List Int) =
  head (NonEmpty x xs) == x

prop "fromList . toList round-trips" (x : Int) (xs : List Int) =
  eq (fromList (toList (NonEmpty x xs))) (Some (NonEmpty x xs))
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Mappable" false) (mem "Foldable" false) (mem "Traversable" false) (mem "Semigroup" false) (mem "Option" true))))
(DData Public "NonEmpty" ("a") ((variant "NonEmpty" (ConPos (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))) ())
(DTypeSig true "singleton" (TyFun (TyVar "a") (TyApp (TyCon "NonEmpty") (TyVar "a"))))
(DFunDef false "singleton" ((PVar "x")) (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EListLit)))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "NonEmpty") (TyVar "a")))))
(DFunDef false "fromList" ((PList)) (EVar "None"))
(DFunDef false "fromList" ((PCons (PVar "x") (PVar "rest"))) (EApp (EVar "Some") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "rest"))))
(DTypeSig true "head" (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyVar "a")))
(DFunDef false "head" ((PCon "NonEmpty" (PVar "x") PWild)) (EVar "x"))
(DTypeSig true "last" (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyVar "a")))
(DFunDef false "last" ((PVar "ne")) (EApp (EApp (EVar "reduce") (ELam (PWild (PVar "y")) (EVar "y"))) (EVar "ne")))
(DTypeSig true "tail" (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "tail" ((PCon "NonEmpty" PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig true "reduce" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyEffect () (Some "e") (TyVar "a")))))
(DFunDef false "reduce" ((PVar "f") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EVar "reduceFrom") (EVar "f")) (EVar "x")) (EVar "xs")))
(DTypeSig false "reduceFrom" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "reduceFrom" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "reduceFrom" ((PVar "f") (PVar "acc") (PVar "xs")) (EMatch (EApp (EApp (EApp (EApp (EVar "reduceChunk") (EVar "f")) (ELit (LInt 1024))) (EVar "acc")) (EVar "xs")) (arm (PTuple (PVar "acc2") (PVar "rest")) () (EApp (EApp (EApp (EVar "reduceFrom") (EVar "f")) (EVar "acc2")) (EVar "rest")))))
(DTypeSig false "reduceChunk" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "reduceChunk" (PWild PWild (PVar "acc") (PList)) (ETuple (EVar "acc") (EListLit)))
(DFunDef false "reduceChunk" (PWild (PLit (LInt 0)) (PVar "acc") (PVar "xs")) (ETuple (EVar "acc") (EVar "xs")))
(DFunDef false "reduceChunk" ((PVar "f") (PVar "k") (PVar "acc") (PCons (PVar "y") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "reduceChunk") (EVar "f")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "y"))) (EVar "rest")))
(DTypeSig true "maximum" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyVar "a"))))
(DFunDef false "maximum" ((PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "y")) (EApp (EApp (EVar "max") (EVar "y")) (EVar "acc")))) (EVar "x")) (EVar "xs")))
(DTypeSig true "minimum" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyVar "a"))))
(DFunDef false "minimum" ((PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "y")) (EApp (EApp (EVar "min") (EVar "y")) (EVar "acc")))) (EVar "x")) (EVar "xs")))
(DImpl true "Mappable" ((TyCon "NonEmpty")) () ((im "map" ((PVar "f") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "NonEmpty") (EApp (EVar "f") (EVar "x"))) (EApp (EApp (EVar "map") (EVar "f")) (EVar "xs"))))))
(DImpl true "Foldable" ((TyCon "NonEmpty")) () ((im "fold" ((PVar "f") (PVar "z") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EVar "fold") (EVar "f")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "x"))) (EVar "xs"))) (im "foldRight" ((PVar "f") (PVar "z") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EVar "foldRight") (EVar "f")) (EApp (EApp (EApp (EVar "foldRight") (EVar "f")) (EVar "z")) (EVar "xs"))) (EListLit (EVar "x")))) (im "toList" ((PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EVar "xs"))) (im "isEmpty" (PWild) (EVar "False")) (im "length" ((PCon "NonEmpty" PWild (PVar "xs"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EVar "length") (EVar "xs"))))))
(DImpl true "Traversable" ((TyCon "NonEmpty")) () ((im "traverse" ((PVar "f") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "andThen") (EApp (EVar "f") (EVar "x"))) (ELam ((PVar "y")) (EApp (EApp (EVar "map") (EApp (EVar "NonEmpty") (EVar "y"))) (EApp (EApp (EVar "traverse") (EVar "f")) (EVar "xs"))))))))
(DImpl true "Semigroup" ((TyApp (TyCon "NonEmpty") (TyVar "a"))) () ((im "append" ((PCon "NonEmpty" (PVar "x") (PVar "xs")) (PVar "other")) (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EBinOp "++" (EVar "xs") (EApp (EVar "toList") (EVar "other")))))))
(DImpl true "Eq" ((TyApp (TyCon "NonEmpty") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PCon "NonEmpty" (PVar "x") (PVar "xs")) (PCon "NonEmpty" (PVar "y") (PVar "ys"))) (EBinOp "&&" (EApp (EApp (EVar "eq") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "eq") (EVar "xs")) (EVar "ys"))))))
(DImpl true "Debug" ((TyApp (TyCon "NonEmpty") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "ne")) (EBinOp "++" (EBinOp "++" (ELit (LString "NonEmpty ")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "toList") (EVar "ne"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyCon "NonEmpty") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "ne")) (EBinOp "++" (EBinOp "++" (ELit (LString "NonEmpty ")) (EApp (EVar "$core.display") (EApp (EVar "toList") (EVar "ne")))) (ELit (LString ""))))))
(DProp false "singleton has one element" ((pp "x" (TyCon "Int"))) (EApp (EApp (EVar "eq") (EApp (EVar "toList") (EApp (EVar "singleton") (EVar "x")))) (EListLit (EVar "x"))))
(DProp false "head is the first element" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "head") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (EVar "x")))
(DProp false "fromList . toList round-trips" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EVar "eq") (EApp (EVar "fromList") (EApp (EVar "toList") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))))) (EApp (EVar "Some") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Ordering" true) (mem "Ord" false) (mem "Debug" false) (mem "Display" false) (mem "Mappable" false) (mem "Foldable" false) (mem "Traversable" false) (mem "Semigroup" false) (mem "Option" true))))
(DData Public "NonEmpty" ("a") ((variant "NonEmpty" (ConPos (TyVar "a") (TyApp (TyCon "List") (TyVar "a"))))) ())
(DTypeSig true "singleton" (TyFun (TyVar "a") (TyApp (TyCon "NonEmpty") (TyVar "a"))))
(DFunDef false "singleton" ((PVar "x")) (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EListLit)))
(DTypeSig true "fromList" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyApp (TyCon "Option") (TyApp (TyCon "NonEmpty") (TyVar "a")))))
(DFunDef false "fromList" ((PList)) (EVar "None"))
(DFunDef false "fromList" ((PCons (PVar "x") (PVar "rest"))) (EApp (EVar "Some") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "rest"))))
(DTypeSig true "head" (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyVar "a")))
(DFunDef false "head" ((PCon "NonEmpty" (PVar "x") PWild)) (EVar "x"))
(DTypeSig true "last" (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyVar "a")))
(DFunDef false "last" ((PVar "ne")) (EApp (EApp (EVar "reduce") (ELam (PWild (PVar "y")) (EVar "y"))) (EVar "ne")))
(DTypeSig true "tail" (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a"))))
(DFunDef false "tail" ((PCon "NonEmpty" PWild (PVar "xs"))) (EVar "xs"))
(DTypeSig true "reduce" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyEffect () (Some "e") (TyVar "a")))))
(DFunDef false "reduce" ((PVar "f") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EVar "reduceFrom") (EVar "f")) (EVar "x")) (EVar "xs")))
(DTypeSig false "reduceFrom" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyVar "a"))))))
(DFunDef false "reduceFrom" (PWild (PVar "acc") (PList)) (EVar "acc"))
(DFunDef false "reduceFrom" ((PVar "f") (PVar "acc") (PVar "xs")) (EMatch (EApp (EApp (EApp (EApp (EVar "reduceChunk") (EVar "f")) (ELit (LInt 1024))) (EVar "acc")) (EVar "xs")) (arm (PTuple (PVar "acc2") (PVar "rest")) () (EApp (EApp (EApp (EVar "reduceFrom") (EVar "f")) (EVar "acc2")) (EVar "rest")))))
(DTypeSig false "reduceChunk" (TyFun (TyFun (TyVar "a") (TyFun (TyVar "a") (TyEffect () (Some "e") (TyVar "a")))) (TyFun (TyCon "Int") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect () (Some "e") (TyTuple (TyVar "a") (TyApp (TyCon "List") (TyVar "a")))))))))
(DFunDef false "reduceChunk" (PWild PWild (PVar "acc") (PList)) (ETuple (EVar "acc") (EListLit)))
(DFunDef false "reduceChunk" (PWild (PLit (LInt 0)) (PVar "acc") (PVar "xs")) (ETuple (EVar "acc") (EVar "xs")))
(DFunDef false "reduceChunk" ((PVar "f") (PVar "k") (PVar "acc") (PCons (PVar "y") (PVar "rest"))) (EApp (EApp (EApp (EApp (EVar "reduceChunk") (EVar "f")) (EBinOp "-" (EVar "k") (ELit (LInt 1)))) (EApp (EApp (EVar "f") (EVar "acc")) (EVar "y"))) (EVar "rest")))
(DTypeSig true "maximum" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyVar "a"))))
(DFunDef false "maximum" ((PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "y")) (EApp (EApp (EMethodRef "max") (EVar "y")) (EVar "acc")))) (EVar "x")) (EVar "xs")))
(DTypeSig true "minimum" (TyConstrained ((cstr "Ord" (TyVar "a"))) (TyFun (TyApp (TyCon "NonEmpty") (TyVar "a")) (TyVar "a"))))
(DFunDef false "minimum" ((PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "y")) (EApp (EApp (EMethodRef "min") (EVar "y")) (EVar "acc")))) (EVar "x")) (EVar "xs")))
(DImpl true "Mappable" ((TyCon "NonEmpty")) () ((im "map" ((PVar "f") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EVar "NonEmpty") (EApp (EVar "f") (EVar "x"))) (EApp (EApp (EMethodRef "map") (EVar "f")) (EVar "xs"))))))
(DImpl true "Foldable" ((TyCon "NonEmpty")) () ((im "fold" ((PVar "f") (PVar "z") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "fold") (EVar "f")) (EApp (EApp (EVar "f") (EVar "z")) (EVar "x"))) (EVar "xs"))) (im "foldRight" ((PVar "f") (PVar "z") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "f")) (EApp (EApp (EApp (EMethodRef "foldRight") (EVar "f")) (EVar "z")) (EVar "xs"))) (EListLit (EVar "x")))) (im "toList" ((PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EBinOp "::" (EVar "x") (EVar "xs"))) (im "isEmpty" (PWild) (EVar "False")) (im "length" ((PCon "NonEmpty" PWild (PVar "xs"))) (EBinOp "+" (ELit (LInt 1)) (EApp (EMethodRef "length") (EVar "xs"))))))
(DImpl true "Traversable" ((TyCon "NonEmpty")) () ((im "traverse" ((PVar "f") (PCon "NonEmpty" (PVar "x") (PVar "xs"))) (EApp (EApp (EMethodRef "andThen") (EApp (EVar "f") (EVar "x"))) (ELam ((PVar "y")) (EApp (EApp (EMethodRef "map") (EApp (EVar "NonEmpty") (EVar "y"))) (EApp (EApp (EMethodRef "traverse") (EVar "f")) (EVar "xs"))))))))
(DImpl true "Semigroup" ((TyApp (TyCon "NonEmpty") (TyVar "a"))) () ((im "append" ((PCon "NonEmpty" (PVar "x") (PVar "xs")) (PVar "other")) (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EBinOp "++" (EVar "xs") (EApp (EMethodRef "toList") (EVar "other")))))))
(DImpl true "Eq" ((TyApp (TyCon "NonEmpty") (TyVar "a"))) ((req "Eq" ((TyVar "a")))) ((im "eq" ((PCon "NonEmpty" (PVar "x") (PVar "xs")) (PCon "NonEmpty" (PVar "y") (PVar "ys"))) (EBinOp "&&" (EApp (EApp (EMethodRef "eq") (EVar "x")) (EVar "y")) (EApp (EApp (EMethodRef "eq") (EVar "xs")) (EVar "ys"))))))
(DImpl true "Debug" ((TyApp (TyCon "NonEmpty") (TyVar "a"))) ((req "Debug" ((TyVar "a")))) ((im "debug" ((PVar "ne")) (EBinOp "++" (EBinOp "++" (ELit (LString "NonEmpty ")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EMethodRef "toList") (EVar "ne"))))) (ELit (LString ""))))))
(DImpl true "Display" ((TyApp (TyCon "NonEmpty") (TyVar "a"))) ((req "Display" ((TyVar "a")))) ((im "display" ((PVar "ne")) (EBinOp "++" (EBinOp "++" (ELit (LString "NonEmpty ")) (EApp (EVar "$core.display") (EApp (EMethodRef "toList") (EVar "ne")))) (ELit (LString ""))))))
(DProp false "singleton has one element" ((pp "x" (TyCon "Int"))) (EApp (EApp (EMethodRef "eq") (EApp (EMethodRef "toList") (EApp (EVar "singleton") (EVar "x")))) (EListLit (EVar "x"))))
(DProp false "head is the first element" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EBinOp "==" (EApp (EVar "head") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))) (EVar "x")))
(DProp false "fromList . toList round-trips" ((pp "x" (TyCon "Int")) (pp "xs" (TyApp (TyCon "List") (TyCon "Int")))) (EApp (EApp (EMethodRef "eq") (EApp (EVar "fromList") (EApp (EMethodRef "toList") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs"))))) (EApp (EVar "Some") (EApp (EApp (EVar "NonEmpty") (EVar "x")) (EVar "xs")))))
