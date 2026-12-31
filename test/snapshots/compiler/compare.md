# META
source_lines=108
stages=DESUGAR,MARK
# SOURCE
-- Structural equality and ordering of values.

import eval.u64_halves as H
import eval.value.{Value(..)}

export
valueEq : Value e -> Value e -> Bool
valueEq (VInt a) (VInt b) = a == b
valueEq (VFloat a) (VFloat b) = a == b
valueEq (VString a) (VString b) = a == b
valueEq (VChar a) (VChar b) = a == b
valueEq (VBool a) (VBool b) = a == b
valueEq VUnit VUnit = True
valueEq (VTuple a) (VTuple b) = valueListEq a b
valueEq (VList a) (VList b) = valueListEq a b
valueEq (VArray a) (VArray b) = valueListEq (toList a) (toList b)
-- By CONTENT, not by cell identity -- the native peer is mdk_value_eq's
-- byte-block arm (runtime/medaka_rt.c), which must give the same answer.
valueEq (VByteBlock a) (VByteBlock b) = toList a == toList b
valueEq (VU64 ah al) (VU64 bh bl) = ah == bh && al == bl
valueEq (VI64 ah al) (VI64 bh bl) = ah == bh && al == bl
valueEq (VCon n1 a1) (VCon n2 a2) = n1 == n2 && valueListEq a1 a2
valueEq (VRecord n1 f1) (VRecord n2 f2) = n1 == n2 && fieldListEq f1 f2
valueEq (VRef a) (VRef b) = valueEq !a !b
-- A `U64` meets only a `U64` in a typechecked program, and an `I64` only an
-- `I64`; anywhere else the program was run without its types (an untyped eval
-- path), and ordering the two by `valueTag` would be a silent wrong answer, so it
-- is refused.
valueEq (VU64 _ _) _ = u64ShapeMismatch ()
valueEq _ (VU64 _ _) = u64ShapeMismatch ()
valueEq (VI64 _ _) _ = u64ShapeMismatch ()
valueEq _ (VI64 _ _) = u64ShapeMismatch ()
-- Bound: a pairwise fallthrough: two values with different constructors, and any function, thunk or primitive value, are never equal, so naming the swallowed constructors could not make the match total.
-- lint-disable-next-line rule-walker-wildcard
valueEq _ _ = False

valueListEq : List (Value e) -> List (Value e) -> Bool
valueListEq [] [] = True
valueListEq (x :: xs) (y :: ys) = valueEq x y && valueListEq xs ys
valueListEq _ _ = False

fieldListEq : List (String, Value e) -> List (String, Value e) -> Bool
fieldListEq [] [] = True
fieldListEq ((k1, v1) :: r1) ((k2, v2) :: r2) =
  k1 == k2 && valueEq v1 v2 && fieldListEq r1 r2
fieldListEq _ _ = False

export
boolToInt : Bool -> Int
boolToInt False = 0
boolToInt True = 1

valueTag : Value e -> Int
valueTag (VInt _) = 0
valueTag (VFloat _) = 1
valueTag (VString _) = 2
valueTag (VChar _) = 3
valueTag (VBool _) = 4
valueTag VUnit = 5
valueTag (VTuple _) = 6
valueTag (VList _) = 7
valueTag (VArray _) = 8
valueTag (VCon _ _) = 9
valueTag (VRecord _ _) = 10
valueTag (VRef _) = 11
valueTag (VByteBlock _) = 12
valueTag (VU64 _ _) = 13
valueTag (VI64 _ _) = 14
valueTag _ = 99

export
valueCompare : Value e -> Value e -> Ordering
valueCompare (VInt a) (VInt b) = compare a b
valueCompare (VFloat a) (VFloat b) = compare a b
valueCompare (VString a) (VString b) = compare a b
valueCompare (VChar a) (VChar b) = stringCompare a b
valueCompare (VBool a) (VBool b) = compare (boolToInt a) (boolToInt b)
valueCompare VUnit VUnit = Eq
valueCompare (VList a) (VList b) = compareValueLists a b
valueCompare (VArray a) (VArray b) = compareValueLists (toList a) (toList b)
-- Lexicographic over the bytes, shorter prefix first -- the native peer is
-- mdk_value_cmp_raw's byte-block arm.
valueCompare (VByteBlock a) (VByteBlock b) = compare (toList a) (toList b)
valueCompare (VTuple a) (VTuple b) = compareValueLists a b
valueCompare (VU64 ah al) (VU64 bh bl) = H.compareU64 (ah, al) (bh, bl)
valueCompare (VI64 ah al) (VI64 bh bl) = H.compareI64 (ah, al) (bh, bl)
valueCompare (VCon n1 a1) (VCon n2 a2) = match compare n1 n2
  Eq => compareValueLists a1 a2
  o => o
valueCompare (VU64 _ _) _ = u64ShapeMismatch ()
valueCompare _ (VU64 _ _) = u64ShapeMismatch ()
valueCompare (VI64 _ _) _ = u64ShapeMismatch ()
valueCompare _ (VI64 _ _) = u64ShapeMismatch ()
valueCompare a b = compare (valueTag a) (valueTag b)

export
u64ShapeMismatch : Unit -> a
u64ShapeMismatch _ =
  panic
    "a U64 compared with a value of another type: the program was not typechecked"

compareValueLists : List (Value e) -> List (Value e) -> Ordering
compareValueLists [] [] = Eq
compareValueLists [] (_ :: _) = Lt
compareValueLists (_ :: _) [] = Gt
compareValueLists (x :: xs) (y :: ys) = match valueCompare x y
  Eq => compareValueLists xs ys
  o => o
# DESUGAR
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DTypeSig true "valueEq" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "valueEq" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VString" (PVar "a")) (PCon "VString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VChar" (PVar "a")) (PCon "VChar" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VBool" (PVar "a")) (PCon "VBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VUnit") (PCon "VUnit")) (EVar "True"))
(DFunDef false "valueEq" ((PCon "VTuple" (PVar "a")) (PCon "VTuple" (PVar "b"))) (EApp (EApp (EVar "valueListEq") (EVar "a")) (EVar "b")))
(DFunDef false "valueEq" ((PCon "VList" (PVar "a")) (PCon "VList" (PVar "b"))) (EApp (EApp (EVar "valueListEq") (EVar "a")) (EVar "b")))
(DFunDef false "valueEq" ((PCon "VArray" (PVar "a")) (PCon "VArray" (PVar "b"))) (EApp (EApp (EVar "valueListEq") (EApp (EVar "toList") (EVar "a"))) (EApp (EVar "toList") (EVar "b"))))
(DFunDef false "valueEq" ((PCon "VByteBlock" (PVar "a")) (PCon "VByteBlock" (PVar "b"))) (EBinOp "==" (EApp (EVar "toList") (EVar "a")) (EApp (EVar "toList") (EVar "b"))))
(DFunDef false "valueEq" ((PCon "VU64" (PVar "ah") (PVar "al")) (PCon "VU64" (PVar "bh") (PVar "bl"))) (EBinOp "&&" (EBinOp "==" (EVar "ah") (EVar "bh")) (EBinOp "==" (EVar "al") (EVar "bl"))))
(DFunDef false "valueEq" ((PCon "VI64" (PVar "ah") (PVar "al")) (PCon "VI64" (PVar "bh") (PVar "bl"))) (EBinOp "&&" (EBinOp "==" (EVar "ah") (EVar "bh")) (EBinOp "==" (EVar "al") (EVar "bl"))))
(DFunDef false "valueEq" ((PCon "VCon" (PVar "n1") (PVar "a1")) (PCon "VCon" (PVar "n2") (PVar "a2"))) (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EApp (EApp (EVar "valueListEq") (EVar "a1")) (EVar "a2"))))
(DFunDef false "valueEq" ((PCon "VRecord" (PVar "n1") (PVar "f1")) (PCon "VRecord" (PVar "n2") (PVar "f2"))) (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EApp (EApp (EVar "fieldListEq") (EVar "f1")) (EVar "f2"))))
(DFunDef false "valueEq" ((PCon "VRef" (PVar "a")) (PCon "VRef" (PVar "b"))) (EApp (EApp (EVar "valueEq") (EUnOp "!" (EVar "a"))) (EUnOp "!" (EVar "b"))))
(DFunDef false "valueEq" ((PCon "VU64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueEq" (PWild (PCon "VU64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueEq" ((PCon "VI64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueEq" (PWild (PCon "VI64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueEq" (PWild PWild) (EVar "False"))
(DTypeSig false "valueListEq" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Bool"))))
(DFunDef false "valueListEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "valueListEq" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "&&" (EApp (EApp (EVar "valueEq") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "valueListEq") (EVar "xs")) (EVar "ys"))))
(DFunDef false "valueListEq" (PWild PWild) (EVar "False"))
(DTypeSig false "fieldListEq" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "Bool"))))
(DFunDef false "fieldListEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "fieldListEq" ((PCons (PTuple (PVar "k1") (PVar "v1")) (PVar "r1")) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "r2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "k1") (EVar "k2")) (EApp (EApp (EVar "valueEq") (EVar "v1")) (EVar "v2"))) (EApp (EApp (EVar "fieldListEq") (EVar "r1")) (EVar "r2"))))
(DFunDef false "fieldListEq" (PWild PWild) (EVar "False"))
(DTypeSig true "boolToInt" (TyFun (TyCon "Bool") (TyCon "Int")))
(DFunDef false "boolToInt" ((PCon "False")) (ELit (LInt 0)))
(DFunDef false "boolToInt" ((PCon "True")) (ELit (LInt 1)))
(DTypeSig false "valueTag" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Int")))
(DFunDef false "valueTag" ((PCon "VInt" PWild)) (ELit (LInt 0)))
(DFunDef false "valueTag" ((PCon "VFloat" PWild)) (ELit (LInt 1)))
(DFunDef false "valueTag" ((PCon "VString" PWild)) (ELit (LInt 2)))
(DFunDef false "valueTag" ((PCon "VChar" PWild)) (ELit (LInt 3)))
(DFunDef false "valueTag" ((PCon "VBool" PWild)) (ELit (LInt 4)))
(DFunDef false "valueTag" ((PCon "VUnit")) (ELit (LInt 5)))
(DFunDef false "valueTag" ((PCon "VTuple" PWild)) (ELit (LInt 6)))
(DFunDef false "valueTag" ((PCon "VList" PWild)) (ELit (LInt 7)))
(DFunDef false "valueTag" ((PCon "VArray" PWild)) (ELit (LInt 8)))
(DFunDef false "valueTag" ((PCon "VCon" PWild PWild)) (ELit (LInt 9)))
(DFunDef false "valueTag" ((PCon "VRecord" PWild PWild)) (ELit (LInt 10)))
(DFunDef false "valueTag" ((PCon "VRef" PWild)) (ELit (LInt 11)))
(DFunDef false "valueTag" ((PCon "VByteBlock" PWild)) (ELit (LInt 12)))
(DFunDef false "valueTag" ((PCon "VU64" PWild PWild)) (ELit (LInt 13)))
(DFunDef false "valueTag" ((PCon "VI64" PWild PWild)) (ELit (LInt 14)))
(DFunDef false "valueTag" (PWild) (ELit (LInt 99)))
(DTypeSig true "valueCompare" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Ordering"))))
(DFunDef false "valueCompare" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VString" (PVar "a")) (PCon "VString" (PVar "b"))) (EApp (EApp (EVar "compare") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VChar" (PVar "a")) (PCon "VChar" (PVar "b"))) (EApp (EApp (EVar "stringCompare") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VBool" (PVar "a")) (PCon "VBool" (PVar "b"))) (EApp (EApp (EVar "compare") (EApp (EVar "boolToInt") (EVar "a"))) (EApp (EVar "boolToInt") (EVar "b"))))
(DFunDef false "valueCompare" ((PCon "VUnit") (PCon "VUnit")) (EVar "Eq"))
(DFunDef false "valueCompare" ((PCon "VList" (PVar "a")) (PCon "VList" (PVar "b"))) (EApp (EApp (EVar "compareValueLists") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VArray" (PVar "a")) (PCon "VArray" (PVar "b"))) (EApp (EApp (EVar "compareValueLists") (EApp (EVar "toList") (EVar "a"))) (EApp (EVar "toList") (EVar "b"))))
(DFunDef false "valueCompare" ((PCon "VByteBlock" (PVar "a")) (PCon "VByteBlock" (PVar "b"))) (EApp (EApp (EVar "compare") (EApp (EVar "toList") (EVar "a"))) (EApp (EVar "toList") (EVar "b"))))
(DFunDef false "valueCompare" ((PCon "VTuple" (PVar "a")) (PCon "VTuple" (PVar "b"))) (EApp (EApp (EVar "compareValueLists") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VU64" (PVar "ah") (PVar "al")) (PCon "VU64" (PVar "bh") (PVar "bl"))) (EApp (EApp (EVar "H.compareU64") (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl"))))
(DFunDef false "valueCompare" ((PCon "VI64" (PVar "ah") (PVar "al")) (PCon "VI64" (PVar "bh") (PVar "bl"))) (EApp (EApp (EVar "H.compareI64") (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl"))))
(DFunDef false "valueCompare" ((PCon "VCon" (PVar "n1") (PVar "a1")) (PCon "VCon" (PVar "n2") (PVar "a2"))) (EMatch (EApp (EApp (EVar "compare") (EVar "n1")) (EVar "n2")) (arm (PCon "Eq") () (EApp (EApp (EVar "compareValueLists") (EVar "a1")) (EVar "a2"))) (arm (PVar "o") () (EVar "o"))))
(DFunDef false "valueCompare" ((PCon "VU64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueCompare" (PWild (PCon "VU64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueCompare" ((PCon "VI64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueCompare" (PWild (PCon "VI64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueCompare" ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "valueTag") (EVar "a"))) (EApp (EVar "valueTag") (EVar "b"))))
(DTypeSig true "u64ShapeMismatch" (TyFun (TyCon "Unit") (TyVar "a")))
(DFunDef false "u64ShapeMismatch" (PWild) (EApp (EVar "panic") (ELit (LString "a U64 compared with a value of another type: the program was not typechecked"))))
(DTypeSig false "compareValueLists" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Ordering"))))
(DFunDef false "compareValueLists" ((PList) (PList)) (EVar "Eq"))
(DFunDef false "compareValueLists" ((PList) (PCons PWild PWild)) (EVar "Lt"))
(DFunDef false "compareValueLists" ((PCons PWild PWild) (PList)) (EVar "Gt"))
(DFunDef false "compareValueLists" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "valueCompare") (EVar "x")) (EVar "y")) (arm (PCon "Eq") () (EApp (EApp (EVar "compareValueLists") (EVar "xs")) (EVar "ys"))) (arm (PVar "o") () (EVar "o"))))
# MARK
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DTypeSig true "valueEq" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Bool"))))
(DFunDef false "valueEq" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VString" (PVar "a")) (PCon "VString" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VChar" (PVar "a")) (PCon "VChar" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VBool" (PVar "a")) (PCon "VBool" (PVar "b"))) (EBinOp "==" (EVar "a") (EVar "b")))
(DFunDef false "valueEq" ((PCon "VUnit") (PCon "VUnit")) (EVar "True"))
(DFunDef false "valueEq" ((PCon "VTuple" (PVar "a")) (PCon "VTuple" (PVar "b"))) (EApp (EApp (EVar "valueListEq") (EVar "a")) (EVar "b")))
(DFunDef false "valueEq" ((PCon "VList" (PVar "a")) (PCon "VList" (PVar "b"))) (EApp (EApp (EVar "valueListEq") (EVar "a")) (EVar "b")))
(DFunDef false "valueEq" ((PCon "VArray" (PVar "a")) (PCon "VArray" (PVar "b"))) (EApp (EApp (EVar "valueListEq") (EApp (EMethodRef "toList") (EVar "a"))) (EApp (EMethodRef "toList") (EVar "b"))))
(DFunDef false "valueEq" ((PCon "VByteBlock" (PVar "a")) (PCon "VByteBlock" (PVar "b"))) (EBinOp "==" (EApp (EMethodRef "toList") (EVar "a")) (EApp (EMethodRef "toList") (EVar "b"))))
(DFunDef false "valueEq" ((PCon "VU64" (PVar "ah") (PVar "al")) (PCon "VU64" (PVar "bh") (PVar "bl"))) (EBinOp "&&" (EBinOp "==" (EVar "ah") (EVar "bh")) (EBinOp "==" (EVar "al") (EVar "bl"))))
(DFunDef false "valueEq" ((PCon "VI64" (PVar "ah") (PVar "al")) (PCon "VI64" (PVar "bh") (PVar "bl"))) (EBinOp "&&" (EBinOp "==" (EVar "ah") (EVar "bh")) (EBinOp "==" (EVar "al") (EVar "bl"))))
(DFunDef false "valueEq" ((PCon "VCon" (PVar "n1") (PVar "a1")) (PCon "VCon" (PVar "n2") (PVar "a2"))) (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EApp (EApp (EVar "valueListEq") (EVar "a1")) (EVar "a2"))))
(DFunDef false "valueEq" ((PCon "VRecord" (PVar "n1") (PVar "f1")) (PCon "VRecord" (PVar "n2") (PVar "f2"))) (EBinOp "&&" (EBinOp "==" (EVar "n1") (EVar "n2")) (EApp (EApp (EVar "fieldListEq") (EVar "f1")) (EVar "f2"))))
(DFunDef false "valueEq" ((PCon "VRef" (PVar "a")) (PCon "VRef" (PVar "b"))) (EApp (EApp (EVar "valueEq") (EUnOp "!" (EVar "a"))) (EUnOp "!" (EVar "b"))))
(DFunDef false "valueEq" ((PCon "VU64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueEq" (PWild (PCon "VU64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueEq" ((PCon "VI64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueEq" (PWild (PCon "VI64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueEq" (PWild PWild) (EVar "False"))
(DTypeSig false "valueListEq" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Bool"))))
(DFunDef false "valueListEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "valueListEq" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EBinOp "&&" (EApp (EApp (EVar "valueEq") (EVar "x")) (EVar "y")) (EApp (EApp (EVar "valueListEq") (EVar "xs")) (EVar "ys"))))
(DFunDef false "valueListEq" (PWild PWild) (EVar "False"))
(DTypeSig false "fieldListEq" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "Value") (TyVar "e")))) (TyCon "Bool"))))
(DFunDef false "fieldListEq" ((PList) (PList)) (EVar "True"))
(DFunDef false "fieldListEq" ((PCons (PTuple (PVar "k1") (PVar "v1")) (PVar "r1")) (PCons (PTuple (PVar "k2") (PVar "v2")) (PVar "r2"))) (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "k1") (EVar "k2")) (EApp (EApp (EVar "valueEq") (EVar "v1")) (EVar "v2"))) (EApp (EApp (EVar "fieldListEq") (EVar "r1")) (EVar "r2"))))
(DFunDef false "fieldListEq" (PWild PWild) (EVar "False"))
(DTypeSig true "boolToInt" (TyFun (TyCon "Bool") (TyCon "Int")))
(DFunDef false "boolToInt" ((PCon "False")) (ELit (LInt 0)))
(DFunDef false "boolToInt" ((PCon "True")) (ELit (LInt 1)))
(DTypeSig false "valueTag" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Int")))
(DFunDef false "valueTag" ((PCon "VInt" PWild)) (ELit (LInt 0)))
(DFunDef false "valueTag" ((PCon "VFloat" PWild)) (ELit (LInt 1)))
(DFunDef false "valueTag" ((PCon "VString" PWild)) (ELit (LInt 2)))
(DFunDef false "valueTag" ((PCon "VChar" PWild)) (ELit (LInt 3)))
(DFunDef false "valueTag" ((PCon "VBool" PWild)) (ELit (LInt 4)))
(DFunDef false "valueTag" ((PCon "VUnit")) (ELit (LInt 5)))
(DFunDef false "valueTag" ((PCon "VTuple" PWild)) (ELit (LInt 6)))
(DFunDef false "valueTag" ((PCon "VList" PWild)) (ELit (LInt 7)))
(DFunDef false "valueTag" ((PCon "VArray" PWild)) (ELit (LInt 8)))
(DFunDef false "valueTag" ((PCon "VCon" PWild PWild)) (ELit (LInt 9)))
(DFunDef false "valueTag" ((PCon "VRecord" PWild PWild)) (ELit (LInt 10)))
(DFunDef false "valueTag" ((PCon "VRef" PWild)) (ELit (LInt 11)))
(DFunDef false "valueTag" ((PCon "VByteBlock" PWild)) (ELit (LInt 12)))
(DFunDef false "valueTag" ((PCon "VU64" PWild PWild)) (ELit (LInt 13)))
(DFunDef false "valueTag" ((PCon "VI64" PWild PWild)) (ELit (LInt 14)))
(DFunDef false "valueTag" (PWild) (ELit (LInt 99)))
(DTypeSig true "valueCompare" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyCon "Ordering"))))
(DFunDef false "valueCompare" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VString" (PVar "a")) (PCon "VString" (PVar "b"))) (EApp (EApp (EMethodRef "compare") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VChar" (PVar "a")) (PCon "VChar" (PVar "b"))) (EApp (EApp (EVar "stringCompare") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VBool" (PVar "a")) (PCon "VBool" (PVar "b"))) (EApp (EApp (EMethodRef "compare") (EApp (EVar "boolToInt") (EVar "a"))) (EApp (EVar "boolToInt") (EVar "b"))))
(DFunDef false "valueCompare" ((PCon "VUnit") (PCon "VUnit")) (EVar "Eq"))
(DFunDef false "valueCompare" ((PCon "VList" (PVar "a")) (PCon "VList" (PVar "b"))) (EApp (EApp (EVar "compareValueLists") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VArray" (PVar "a")) (PCon "VArray" (PVar "b"))) (EApp (EApp (EVar "compareValueLists") (EApp (EMethodRef "toList") (EVar "a"))) (EApp (EMethodRef "toList") (EVar "b"))))
(DFunDef false "valueCompare" ((PCon "VByteBlock" (PVar "a")) (PCon "VByteBlock" (PVar "b"))) (EApp (EApp (EMethodRef "compare") (EApp (EMethodRef "toList") (EVar "a"))) (EApp (EMethodRef "toList") (EVar "b"))))
(DFunDef false "valueCompare" ((PCon "VTuple" (PVar "a")) (PCon "VTuple" (PVar "b"))) (EApp (EApp (EVar "compareValueLists") (EVar "a")) (EVar "b")))
(DFunDef false "valueCompare" ((PCon "VU64" (PVar "ah") (PVar "al")) (PCon "VU64" (PVar "bh") (PVar "bl"))) (EApp (EApp (EVar "H.compareU64") (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl"))))
(DFunDef false "valueCompare" ((PCon "VI64" (PVar "ah") (PVar "al")) (PCon "VI64" (PVar "bh") (PVar "bl"))) (EApp (EApp (EVar "H.compareI64") (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl"))))
(DFunDef false "valueCompare" ((PCon "VCon" (PVar "n1") (PVar "a1")) (PCon "VCon" (PVar "n2") (PVar "a2"))) (EMatch (EApp (EApp (EMethodRef "compare") (EVar "n1")) (EVar "n2")) (arm (PCon "Eq") () (EApp (EApp (EVar "compareValueLists") (EVar "a1")) (EVar "a2"))) (arm (PVar "o") () (EVar "o"))))
(DFunDef false "valueCompare" ((PCon "VU64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueCompare" (PWild (PCon "VU64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueCompare" ((PCon "VI64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueCompare" (PWild (PCon "VI64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "valueCompare" ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "valueTag") (EVar "a"))) (EApp (EVar "valueTag") (EVar "b"))))
(DTypeSig true "u64ShapeMismatch" (TyFun (TyCon "Unit") (TyVar "a")))
(DFunDef false "u64ShapeMismatch" (PWild) (EApp (EVar "panic") (ELit (LString "a U64 compared with a value of another type: the program was not typechecked"))))
(DTypeSig false "compareValueLists" (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "List") (TyApp (TyCon "Value") (TyVar "e"))) (TyCon "Ordering"))))
(DFunDef false "compareValueLists" ((PList) (PList)) (EVar "Eq"))
(DFunDef false "compareValueLists" ((PList) (PCons PWild PWild)) (EVar "Lt"))
(DFunDef false "compareValueLists" ((PCons PWild PWild) (PList)) (EVar "Gt"))
(DFunDef false "compareValueLists" ((PCons (PVar "x") (PVar "xs")) (PCons (PVar "y") (PVar "ys"))) (EMatch (EApp (EApp (EVar "valueCompare") (EVar "x")) (EVar "y")) (arm (PCon "Eq") () (EApp (EApp (EVar "compareValueLists") (EVar "xs")) (EVar "ys"))) (arm (PVar "o") () (EVar "o"))))
