# META
source_lines=224
stages=DESUGAR,MARK
# SOURCE
-- Unary and binary operators and ranges, on operands already evaluated.

import eval.abort.{updateEvalLoc, runtimePanic}
import eval.compare.{valueEq, valueCompare, u64ShapeMismatch}
import eval.records.{evalValueField}
import eval.u64_halves as H
import eval.value.{Value(..), u64Value, i64Value}
import frontend.ast.{Loc, fixedWidthMask}
import support.diag_codes.{DiagCode(..)}
import u64 as U64

intSeq : Int -> Int -> List Int
intSeq lo end
  | lo >= end = []
  | otherwise = lo :: intSeq (lo + 1) end

-- `lo ..= hi` without computing `hi + 1`, which traps at `intMaxBound`.
intSeqIncl : Int -> Int -> List Int
intSeqIncl lo hi
  | lo > hi = []
  | lo == hi = [lo]
  | otherwise = lo :: intSeqIncl (lo + 1) hi

export
evalRange : Value e -> Value e -> Bool -> (List Int -> Value e) -> Value e
evalRange (VInt lo) (VInt hi) True mk = mk (intSeqIncl lo hi)
evalRange (VInt lo) (VInt hi) False mk = mk (intSeq lo hi)
evalRange _ _ _ _ = panic "range bound must be Int"

export
rangeListMk : List Int -> Value e
rangeListMk ns = VList (map VInt ns)

export
rangeArrayMk : List Int -> Value e
rangeArrayMk ns = VArray (arrayFromList (map VInt ns))

-- Negation flips the sign bit, as the native `fneg` and Wasm `f64.neg` do.
-- `0.0 - f` gives `+0.0` for a zero.
negFloatIEEE : Float -> Float
negFloatIEEE f =
  let bs = floatToBytes64 f
  arraySetUnsafe 0 (bitXor (arrayGetUnsafe 0 bs) 128) bs
  bytesToFloat64 bs 0

export
evalUnopAt : Loc -> String -> Value e -> Value e
evalUnopAt site op value =
  updateEvalLoc site
  evalUnop op value

export
evalUnop : String -> Value e -> Value e
evalUnop "-" (VInt n)
  | n == intMinBound = intOverflow ("-" ++ overflowOperand n)
  | otherwise = VInt (0 - n)
evalUnop "-" (VFloat f) = VFloat (negFloatIEEE f)
evalUnop "-" (VU64 hi lo) = u64Value (H.sub (0, 0) (hi, lo))
evalUnop "-" (VI64 hi lo) = i64Value (H.negate64 (hi, lo))
evalUnop "-" _ = panic "unary minus on non-number"
-- `!x` and `x.value` are two spellings of one operation.
evalUnop "!" v = evalValueField v
evalUnop "not" (VBool b) = VBool (not b)
evalUnop "not" _ = panic "'!' on non-Bool"
evalUnop op _ = panic ("unknown unary op: " ++ op)

export
consVal : Value e -> Value e -> Value e
consVal hv (VList xs) = VList (hv :: xs)
consVal _ _ = panic "cons (::) rhs is not a list"

export
appendVal : Value e -> Value e -> Value e
appendVal (VList a) (VList b) = VList (a ++ b)
appendVal (VString a) (VString b) = VString (a ++ b)
appendVal _ _ =
  panic "`++` requires Semigroup: a List, a String or a type with `append`"

export
evalArith : String -> Value e -> Value e -> Value e
evalArith "+" (VInt a) (VInt b)
  | b > 0 && a > intMaxBound - b || b < 0 && a < intMinBound - b =
    intOverflow (overflowOperands "+" a b)
  | otherwise = VInt (a + b)
evalArith "-" (VInt a) (VInt b)
  | b < 0 && a > intMaxBound + b || b > 0 && a < intMinBound + b =
    intOverflow (overflowOperands "-" a b)
  | otherwise = VInt (a - b)
evalArith "*" (VInt a) (VInt b) = checkedInt "*" a b (checkedMul a b)
evalArith "/" (VInt a) (VInt b)
  | b == 0 = runtimePanic EDivZero "division by zero"
  | a == intMinBound && b == -1 = intOverflow (overflowOperands "/" a b)
  | otherwise = VInt (a / b)
evalArith "%" (VInt a) (VInt b)
  | b == 0 = runtimePanic EModZero "modulo by zero"
  | otherwise = VInt (a % b)
-- An `Int` comparison is answered here, ahead of the boxed-shape arms below that
-- every other operand pair has to pass; it is `valueCompare`'s `VInt` answer.
evalArith "==" (VInt a) (VInt b) = VBool (a == b)
evalArith "/=" (VInt a) (VInt b) = VBool (a /= b)
evalArith "<" (VInt a) (VInt b) = VBool (a < b)
evalArith ">" (VInt a) (VInt b) = VBool (a > b)
evalArith "<=" (VInt a) (VInt b) = VBool (a <= b)
evalArith ">=" (VInt a) (VInt b) = VBool (a >= b)
evalArith "+" (VFloat a) (VFloat b) = VFloat (a + b)
evalArith "-" (VFloat a) (VFloat b) = VFloat (a - b)
evalArith "*" (VFloat a) (VFloat b) = VFloat (a * b)
evalArith "/" (VFloat a) (VFloat b) = VFloat (a / b)
evalArith "%" (VFloat a) (VFloat b) = VFloat (floatRem a b)
evalArith op (VU64 ah al) (VU64 bh bl) = evalArithU64 op (ah, al) (bh, bl)
evalArith _ (VU64 _ _) _ = u64ShapeMismatch ()
evalArith _ _ (VU64 _ _) = u64ShapeMismatch ()
evalArith op (VI64 ah al) (VI64 bh bl) = evalArithI64 op (ah, al) (bh, bl)
evalArith _ (VI64 _ _) _ = u64ShapeMismatch ()
evalArith _ _ (VI64 _ _) = u64ShapeMismatch ()
evalArith "==" a b = VBool (valueEq a b)
evalArith "/=" a b = VBool (not (valueEq a b))
-- Every ordered comparison with a NaN is False, which no `Ordering` can say, so the
-- `Float` arms stand ahead of the `valueCompare` ones.
evalArith "<" (VFloat a) (VFloat b) = VBool (a < b)
evalArith ">" (VFloat a) (VFloat b) = VBool (a > b)
evalArith "<=" (VFloat a) (VFloat b) = VBool (a <= b)
evalArith ">=" (VFloat a) (VFloat b) = VBool (a >= b)
evalArith "<" a b = VBool (valueCompare a b == Lt)
evalArith ">" a b = VBool (valueCompare a b == Gt)
evalArith "<=" a b = VBool (valueCompare a b /= Gt)
evalArith ">=" a b = VBool (valueCompare a b /= Lt)
evalArith op _ _ = panic ("unknown op '" ++ op ++ "'")

-- `U64` arithmetic and comparison, modulo 2^64 and unsigned.  The value shape
-- alone selects it, so an unstamped operator on two `U64` values is right too.
evalArithU64 : String -> (Int, Int) -> (Int, Int) -> Value e
evalArithU64 "+" a b = u64Value (H.add a b)
evalArithU64 "-" a b = u64Value (H.sub a b)
evalArithU64 "*" a b = u64Value (H.mul a b)
evalArithU64 "/" a b
  | H.isZero b = runtimePanic EDivZero "division by zero"
  | otherwise = u64Value (fst (H.divMod a b))
evalArithU64 "%" a b
  | H.isZero b = runtimePanic EModZero "modulo by zero"
  | otherwise = u64Value (snd (H.divMod a b))
evalArithU64 op a b = evalComparison "U64" op (H.compareU64 a b)

-- `I64` arithmetic and comparison, modulo 2^64 and signed: `+`, `-` and `*` are
-- the unsigned operations bit for bit, `/` and `%` truncate toward zero, and
-- `minBound / -1` wraps to `minBound`.
evalArithI64 : String -> (Int, Int) -> (Int, Int) -> Value e
evalArithI64 "+" a b = i64Value (H.add a b)
evalArithI64 "-" a b = i64Value (H.sub a b)
evalArithI64 "*" a b = i64Value (H.mul a b)
evalArithI64 "/" a b
  | H.isZero b = runtimePanic EDivZero "division by zero"
  | otherwise = i64Value (fst (H.divModI64 a b))
evalArithI64 "%" a b
  | H.isZero b = runtimePanic EModZero "modulo by zero"
  | otherwise = i64Value (snd (H.divModI64 a b))
evalArithI64 op a b = evalComparison "I64" op (H.compareI64 a b)

-- The comparison [op] of two operands of type [ty] that compare as given.
evalComparison : String -> String -> Ordering -> Value e
evalComparison _ "==" o = VBool (o == Eq)
evalComparison _ "/=" o = VBool (o /= Eq)
evalComparison _ "<" o = VBool (o == Lt)
evalComparison _ ">" o = VBool (o == Gt)
evalComparison _ "<=" o = VBool (o /= Gt)
evalComparison _ ">=" o = VBool (o /= Lt)
evalComparison ty op _ = panic "unknown op '\{op}' on \{ty}"

-- `Int` arithmetic traps: a result outside `intMinBound .. intMaxBound` is the
-- located E-INT-OVERFLOW runtime error, never a wrapped value.  The check comes
-- first because the interpreter's own `Int` arithmetic traps too, and that
-- would be the host's unlocated panic.  `+` and `-` compare against the bounds
-- in place (the prelude's `checkedAdd` test, without its `Option`), since they
-- run on every interpreted loop step; `*` goes through `checkedMul`.  The
-- message is the native runtime's (mdk_int_overflow): the operation, with a
-- negative operand parenthesized.
checkedInt : String -> Int -> Int -> Option Int -> Value e
checkedInt _ _ _ (Some n) = VInt n
checkedInt op a b None = intOverflow (overflowOperands op a b)

overflowOperands : String -> Int -> Int -> String
overflowOperands op a b = "\{overflowOperand a} \{op} \{overflowOperand b}"

overflowOperand : Int -> String
overflowOperand n = if n < 0 then "(\{n})" else intToString n

intOverflow : String -> Value e
intOverflow operation = runtimePanic EIntOverflow "\{operation} overflows Int"

-- An arithmetic operator whose operands typecheck grounded to the scalar head
-- [tag].  At a fixed-width head (`U8`/`U16`/`U32`) the `Int` result is reduced
-- modulo 2^n: `+`, `-` and `*` wrap, and `/`/`%` of two in-range values are
-- already in range.  At `I32` the result is reduced the same way and read back
-- sign-extended, which also makes `minBound / -1` wrap to `minBound`.  Every other
-- tag is plain `evalArith`.
export
evalArithAt : String -> String -> Value e -> Value e -> Value e
evalArithAt tag op l r = match fixedWidthMask tag
  Some mask => match (op, l, r)
    -- A `U32` product reaches 2^64, past `Int`, which traps: multiply in `U64`,
    -- whose low 32 bits are the true product's.
    ("*", VInt a, VInt b) =>
      VInt (bitAnd (U64.toIntTruncating (U64.truncate a * U64.truncate b)) mask)
    _ => match evalArith op l r
      VInt n => VInt (bitAnd n mask)
      v => v
  None =>
    if tag == "I32" then match (op, l, r)
      -- `-2^31 * -2^31` is 2^62, past `Int`: multiply in `U64` as `U32` does.
      ("*", VInt a, VInt b) =>
        VInt
          (signExtend32 (U64.toIntTruncating (U64.truncate a * U64.truncate b)))
      _ => match evalArith op l r
        VInt n => VInt (signExtend32 n)
        v => v
    else
      evalArith op l r

-- The low 32 bits of an `Int`, read in two's complement: an `I32`'s word.
export
signExtend32 : Int -> Int
signExtend32 n =
  let m = bitAnd n 4294967295
  if m >= 2147483648 then m - 4294967296 else m
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "updateEvalLoc" false) (mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "compare") ((mem "valueEq" false) (mem "valueCompare" false) (mem "u64ShapeMismatch" false))))
(DUse false (UseGroup ("eval" "records") ((mem "evalValueField" false))))
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "u64Value" false) (mem "i64Value" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "fixedWidthMask" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig false "intSeq" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "intSeq" ((PVar "lo") (PVar "end")) (EIf (EBinOp ">=" (EVar "lo") (EVar "end")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EVar "lo") (EApp (EApp (EVar "intSeq") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EVar "end"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "intSeqIncl" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "intSeqIncl" ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">" (EVar "lo") (EVar "hi")) (EListLit) (EIf (EBinOp "==" (EVar "lo") (EVar "hi")) (EListLit (EVar "lo")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "lo") (EApp (EApp (EVar "intSeqIncl") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EVar "hi"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "evalRange" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Bool") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalRange" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi")) (PCon "True") (PVar "mk")) (EApp (EVar "mk") (EApp (EApp (EVar "intSeqIncl") (EVar "lo")) (EVar "hi"))))
(DFunDef false "evalRange" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi")) (PCon "False") (PVar "mk")) (EApp (EVar "mk") (EApp (EApp (EVar "intSeq") (EVar "lo")) (EVar "hi"))))
(DFunDef false "evalRange" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "range bound must be Int"))))
(DTypeSig true "rangeListMk" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "rangeListMk" ((PVar "ns")) (EApp (EVar "VList") (EApp (EApp (EVar "map") (EVar "VInt")) (EVar "ns"))))
(DTypeSig true "rangeArrayMk" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "rangeArrayMk" ((PVar "ns")) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "VInt")) (EVar "ns")))))
(DTypeSig false "negFloatIEEE" (TyFun (TyCon "Float") (TyCon "Float")))
(DFunDef false "negFloatIEEE" ((PVar "f")) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "floatToBytes64") (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (ELit (LInt 0))) (EApp (EApp (EVar "bitXor") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "bs"))) (ELit (LInt 128)))) (EVar "bs"))) (DoExpr (EApp (EApp (EVar "bytesToFloat64") (EVar "bs")) (ELit (LInt 0))))))
(DTypeSig true "evalUnopAt" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalUnopAt" ((PVar "site") (PVar "op") (PVar "value")) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "site"))) (DoExpr (EApp (EApp (EVar "evalUnop") (EVar "op")) (EVar "value")))))
(DTypeSig true "evalUnop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "evalUnop" ((PLit (LString "-")) (PCon "VInt" (PVar "n"))) (EIf (EBinOp "==" (EVar "n") (EVar "intMinBound")) (EApp (EVar "intOverflow") (EBinOp "++" (ELit (LString "-")) (EApp (EVar "overflowOperand") (EVar "n")))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "-" (ELit (LInt 0)) (EVar "n"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalUnop" ((PLit (LString "-")) (PCon "VFloat" (PVar "f"))) (EApp (EVar "VFloat") (EApp (EVar "negFloatIEEE") (EVar "f"))))
(DFunDef false "evalUnop" ((PLit (LString "-")) (PCon "VU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "u64Value") (EApp (EApp (EVar "H.sub") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (EVar "hi") (EVar "lo")))))
(DFunDef false "evalUnop" ((PLit (LString "-")) (PCon "VI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "i64Value") (EApp (EVar "H.negate64") (ETuple (EVar "hi") (EVar "lo")))))
(DFunDef false "evalUnop" ((PLit (LString "-")) PWild) (EApp (EVar "panic") (ELit (LString "unary minus on non-number"))))
(DFunDef false "evalUnop" ((PLit (LString "!")) (PVar "v")) (EApp (EVar "evalValueField") (EVar "v")))
(DFunDef false "evalUnop" ((PLit (LString "not")) (PCon "VBool" (PVar "b"))) (EApp (EVar "VBool") (EApp (EVar "not") (EVar "b"))))
(DFunDef false "evalUnop" ((PLit (LString "not")) PWild) (EApp (EVar "panic") (ELit (LString "'!' on non-Bool"))))
(DFunDef false "evalUnop" ((PVar "op") PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "unknown unary op: ")) (EVar "op"))))
(DTypeSig true "consVal" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "consVal" ((PVar "hv") (PCon "VList" (PVar "xs"))) (EApp (EVar "VList") (EBinOp "::" (EVar "hv") (EVar "xs"))))
(DFunDef false "consVal" (PWild PWild) (EApp (EVar "panic") (ELit (LString "cons (::) rhs is not a list"))))
(DTypeSig true "appendVal" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "appendVal" ((PCon "VList" (PVar "a")) (PCon "VList" (PVar "b"))) (EApp (EVar "VList") (EBinOp "++" (EVar "a") (EVar "b"))))
(DFunDef false "appendVal" ((PCon "VString" (PVar "a")) (PCon "VString" (PVar "b"))) (EApp (EVar "VString") (EBinOp "++" (EVar "a") (EVar "b"))))
(DFunDef false "appendVal" (PWild PWild) (EApp (EVar "panic") (ELit (LString "`++` requires Semigroup: a List, a String or a type with `append`"))))
(DTypeSig true "evalArith" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalArith" ((PLit (LString "+")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "||" (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp ">" (EVar "a") (EBinOp "-" (EVar "intMaxBound") (EVar "b")))) (EBinOp "&&" (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EBinOp "<" (EVar "a") (EBinOp "-" (EVar "intMinBound") (EVar "b"))))) (EApp (EVar "intOverflow") (EApp (EApp (EApp (EVar "overflowOperands") (ELit (LString "+"))) (EVar "a")) (EVar "b"))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "+" (EVar "a") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArith" ((PLit (LString "-")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "||" (EBinOp "&&" (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EBinOp ">" (EVar "a") (EBinOp "+" (EVar "intMaxBound") (EVar "b")))) (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp "<" (EVar "a") (EBinOp "+" (EVar "intMinBound") (EVar "b"))))) (EApp (EVar "intOverflow") (EApp (EApp (EApp (EVar "overflowOperands") (ELit (LString "-"))) (EVar "a")) (EVar "b"))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "-" (EVar "a") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArith" ((PLit (LString "*")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "checkedInt") (ELit (LString "*"))) (EVar "a")) (EVar "b")) (EApp (EApp (EVar "checkedMul") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "/")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "==" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EDivZero")) (ELit (LString "division by zero"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "intMinBound")) (EBinOp "==" (EVar "b") (EUnOp "-" (ELit (LInt 1))))) (EApp (EVar "intOverflow") (EApp (EApp (EApp (EVar "overflowOperands") (ELit (LString "/"))) (EVar "a")) (EVar "b"))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "/" (EVar "a") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "evalArith" ((PLit (LString "%")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "==" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EModZero")) (ELit (LString "modulo by zero"))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "%" (EVar "a") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArith" ((PLit (LString "==")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "/=")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "<")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString ">")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "<=")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString ">=")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "+")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EBinOp "+" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "-")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EBinOp "-" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "*")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EBinOp "*" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "/")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EBinOp "/" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "%")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EApp (EApp (EVar "floatRem") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArith" ((PVar "op") (PCon "VU64" (PVar "ah") (PVar "al")) (PCon "VU64" (PVar "bh") (PVar "bl"))) (EApp (EApp (EApp (EVar "evalArithU64") (EVar "op")) (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl"))))
(DFunDef false "evalArith" (PWild (PCon "VU64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "evalArith" (PWild PWild (PCon "VU64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "evalArith" ((PVar "op") (PCon "VI64" (PVar "ah") (PVar "al")) (PCon "VI64" (PVar "bh") (PVar "bl"))) (EApp (EApp (EApp (EVar "evalArithI64") (EVar "op")) (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl"))))
(DFunDef false "evalArith" (PWild (PCon "VI64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "evalArith" (PWild PWild (PCon "VI64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "evalArith" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EApp (EApp (EVar "valueEq") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EApp (EVar "not") (EApp (EApp (EVar "valueEq") (EVar "a")) (EVar "b")))))
(DFunDef false "evalArith" ((PLit (LString "<")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString ">")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VBool") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "<=")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString ">=")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VBool") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EVar "valueCompare") (EVar "a")) (EVar "b")) (EVar "Lt"))))
(DFunDef false "evalArith" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EVar "valueCompare") (EVar "a")) (EVar "b")) (EVar "Gt"))))
(DFunDef false "evalArith" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EBinOp "/=" (EApp (EApp (EVar "valueCompare") (EVar "a")) (EVar "b")) (EVar "Gt"))))
(DFunDef false "evalArith" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EBinOp "/=" (EApp (EApp (EVar "valueCompare") (EVar "a")) (EVar "b")) (EVar "Lt"))))
(DFunDef false "evalArith" ((PVar "op") PWild PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig false "evalArithU64" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalArithU64" ((PLit (LString "+")) (PVar "a") (PVar "b")) (EApp (EVar "u64Value") (EApp (EApp (EVar "H.add") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithU64" ((PLit (LString "-")) (PVar "a") (PVar "b")) (EApp (EVar "u64Value") (EApp (EApp (EVar "H.sub") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithU64" ((PLit (LString "*")) (PVar "a") (PVar "b")) (EApp (EVar "u64Value") (EApp (EApp (EVar "H.mul") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithU64" ((PLit (LString "/")) (PVar "a") (PVar "b")) (EIf (EApp (EVar "H.isZero") (EVar "b")) (EApp (EApp (EVar "runtimePanic") (EVar "EDivZero")) (ELit (LString "division by zero"))) (EIf (EVar "otherwise") (EApp (EVar "u64Value") (EApp (EVar "fst") (EApp (EApp (EVar "H.divMod") (EVar "a")) (EVar "b")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArithU64" ((PLit (LString "%")) (PVar "a") (PVar "b")) (EIf (EApp (EVar "H.isZero") (EVar "b")) (EApp (EApp (EVar "runtimePanic") (EVar "EModZero")) (ELit (LString "modulo by zero"))) (EIf (EVar "otherwise") (EApp (EVar "u64Value") (EApp (EVar "snd") (EApp (EApp (EVar "H.divMod") (EVar "a")) (EVar "b")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArithU64" ((PVar "op") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "evalComparison") (ELit (LString "U64"))) (EVar "op")) (EApp (EApp (EVar "H.compareU64") (EVar "a")) (EVar "b"))))
(DTypeSig false "evalArithI64" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalArithI64" ((PLit (LString "+")) (PVar "a") (PVar "b")) (EApp (EVar "i64Value") (EApp (EApp (EVar "H.add") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithI64" ((PLit (LString "-")) (PVar "a") (PVar "b")) (EApp (EVar "i64Value") (EApp (EApp (EVar "H.sub") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithI64" ((PLit (LString "*")) (PVar "a") (PVar "b")) (EApp (EVar "i64Value") (EApp (EApp (EVar "H.mul") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithI64" ((PLit (LString "/")) (PVar "a") (PVar "b")) (EIf (EApp (EVar "H.isZero") (EVar "b")) (EApp (EApp (EVar "runtimePanic") (EVar "EDivZero")) (ELit (LString "division by zero"))) (EIf (EVar "otherwise") (EApp (EVar "i64Value") (EApp (EVar "fst") (EApp (EApp (EVar "H.divModI64") (EVar "a")) (EVar "b")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArithI64" ((PLit (LString "%")) (PVar "a") (PVar "b")) (EIf (EApp (EVar "H.isZero") (EVar "b")) (EApp (EApp (EVar "runtimePanic") (EVar "EModZero")) (ELit (LString "modulo by zero"))) (EIf (EVar "otherwise") (EApp (EVar "i64Value") (EApp (EVar "snd") (EApp (EApp (EVar "H.divModI64") (EVar "a")) (EVar "b")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArithI64" ((PVar "op") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "evalComparison") (ELit (LString "I64"))) (EVar "op")) (EApp (EApp (EVar "H.compareI64") (EVar "a")) (EVar "b"))))
(DTypeSig false "evalComparison" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ordering") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalComparison" (PWild (PLit (LString "==")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "==" (EVar "o") (EVar "Eq"))))
(DFunDef false "evalComparison" (PWild (PLit (LString "/=")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "/=" (EVar "o") (EVar "Eq"))))
(DFunDef false "evalComparison" (PWild (PLit (LString "<")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "==" (EVar "o") (EVar "Lt"))))
(DFunDef false "evalComparison" (PWild (PLit (LString ">")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "==" (EVar "o") (EVar "Gt"))))
(DFunDef false "evalComparison" (PWild (PLit (LString "<=")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "/=" (EVar "o") (EVar "Gt"))))
(DFunDef false "evalComparison" (PWild (PLit (LString ">=")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "/=" (EVar "o") (EVar "Lt"))))
(DFunDef false "evalComparison" ((PVar "ty") (PVar "op") PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown op '")) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString "' on "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "")))))
(DTypeSig false "checkedInt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "checkedInt" (PWild PWild PWild (PCon "Some" (PVar "n"))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "checkedInt" ((PVar "op") (PVar "a") (PVar "b") (PCon "None")) (EApp (EVar "intOverflow") (EApp (EApp (EApp (EVar "overflowOperands") (EVar "op")) (EVar "a")) (EVar "b"))))
(DTypeSig false "overflowOperands" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "overflowOperands" ((PVar "op") (PVar "a") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "overflowOperand") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "overflowOperand") (EVar "b")))) (ELit (LString ""))))
(DTypeSig false "overflowOperand" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "overflowOperand" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ")"))) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "intOverflow" (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "intOverflow" ((PVar "operation")) (EApp (EApp (EVar "runtimePanic") (EVar "EIntOverflow")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "operation"))) (ELit (LString " overflows Int")))))
(DTypeSig true "evalArithAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalArithAt" ((PVar "tag") (PVar "op") (PVar "l") (PVar "r")) (EMatch (EApp (EVar "fixedWidthMask") (EVar "tag")) (arm (PCon "Some" (PVar "mask")) () (EMatch (ETuple (EVar "op") (EVar "l") (EVar "r")) (arm (PTuple (PLit (LString "*")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) () (EApp (EVar "VInt") (EApp (EApp (EVar "bitAnd") (EApp (EVar "U64.toIntTruncating") (EBinOp "*" (EApp (EVar "U64.truncate") (EVar "a")) (EApp (EVar "U64.truncate") (EVar "b"))))) (EVar "mask")))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "evalArith") (EVar "op")) (EVar "l")) (EVar "r")) (arm (PCon "VInt" (PVar "n")) () (EApp (EVar "VInt") (EApp (EApp (EVar "bitAnd") (EVar "n")) (EVar "mask")))) (arm (PVar "v") () (EVar "v")))))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "tag") (ELit (LString "I32"))) (EMatch (ETuple (EVar "op") (EVar "l") (EVar "r")) (arm (PTuple (PLit (LString "*")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) () (EApp (EVar "VInt") (EApp (EVar "signExtend32") (EApp (EVar "U64.toIntTruncating") (EBinOp "*" (EApp (EVar "U64.truncate") (EVar "a")) (EApp (EVar "U64.truncate") (EVar "b"))))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "evalArith") (EVar "op")) (EVar "l")) (EVar "r")) (arm (PCon "VInt" (PVar "n")) () (EApp (EVar "VInt") (EApp (EVar "signExtend32") (EVar "n")))) (arm (PVar "v") () (EVar "v"))))) (EApp (EApp (EApp (EVar "evalArith") (EVar "op")) (EVar "l")) (EVar "r"))))))
(DTypeSig true "signExtend32" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "signExtend32" ((PVar "n")) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 4294967295)))) (DoExpr (EIf (EBinOp ">=" (EVar "m") (ELit (LInt 2147483648))) (EBinOp "-" (EVar "m") (ELit (LInt 4294967296))) (EVar "m")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "updateEvalLoc" false) (mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "compare") ((mem "valueEq" false) (mem "valueCompare" false) (mem "u64ShapeMismatch" false))))
(DUse false (UseGroup ("eval" "records") ((mem "evalValueField" false))))
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "u64Value" false) (mem "i64Value" false))))
(DUse false (UseGroup ("frontend" "ast") ((mem "Loc" false) (mem "fixedWidthMask" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig false "intSeq" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "intSeq" ((PVar "lo") (PVar "end")) (EIf (EBinOp ">=" (EVar "lo") (EVar "end")) (EListLit) (EIf (EVar "otherwise") (EBinOp "::" (EVar "lo") (EApp (EApp (EVar "intSeq") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EVar "end"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "intSeqIncl" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyApp (TyCon "List") (TyCon "Int")))))
(DFunDef false "intSeqIncl" ((PVar "lo") (PVar "hi")) (EIf (EBinOp ">" (EVar "lo") (EVar "hi")) (EListLit) (EIf (EBinOp "==" (EVar "lo") (EVar "hi")) (EListLit (EVar "lo")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "lo") (EApp (EApp (EVar "intSeqIncl") (EBinOp "+" (EVar "lo") (ELit (LInt 1)))) (EVar "hi"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "evalRange" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyCon "Bool") (TyFun (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))) (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalRange" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi")) (PCon "True") (PVar "mk")) (EApp (EVar "mk") (EApp (EApp (EVar "intSeqIncl") (EVar "lo")) (EVar "hi"))))
(DFunDef false "evalRange" ((PCon "VInt" (PVar "lo")) (PCon "VInt" (PVar "hi")) (PCon "False") (PVar "mk")) (EApp (EVar "mk") (EApp (EApp (EVar "intSeq") (EVar "lo")) (EVar "hi"))))
(DFunDef false "evalRange" (PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "range bound must be Int"))))
(DTypeSig true "rangeListMk" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "rangeListMk" ((PVar "ns")) (EApp (EVar "VList") (EApp (EApp (EMethodRef "map") (EVar "VInt")) (EVar "ns"))))
(DTypeSig true "rangeArrayMk" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "rangeArrayMk" ((PVar "ns")) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "VInt")) (EVar "ns")))))
(DTypeSig false "negFloatIEEE" (TyFun (TyCon "Float") (TyCon "Float")))
(DFunDef false "negFloatIEEE" ((PVar "f")) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "floatToBytes64") (EVar "f"))) (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (ELit (LInt 0))) (EApp (EApp (EVar "bitXor") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EVar "bs"))) (ELit (LInt 128)))) (EVar "bs"))) (DoExpr (EApp (EApp (EVar "bytesToFloat64") (EVar "bs")) (ELit (LInt 0))))))
(DTypeSig true "evalUnopAt" (TyFun (TyCon "Loc") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalUnopAt" ((PVar "site") (PVar "op") (PVar "value")) (EBlock (DoExpr (EApp (EVar "updateEvalLoc") (EVar "site"))) (DoExpr (EApp (EApp (EVar "evalUnop") (EVar "op")) (EVar "value")))))
(DTypeSig true "evalUnop" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "evalUnop" ((PLit (LString "-")) (PCon "VInt" (PVar "n"))) (EIf (EBinOp "==" (EVar "n") (EVar "intMinBound")) (EApp (EVar "intOverflow") (EBinOp "++" (ELit (LString "-")) (EApp (EVar "overflowOperand") (EVar "n")))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "-" (ELit (LInt 0)) (EVar "n"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalUnop" ((PLit (LString "-")) (PCon "VFloat" (PVar "f"))) (EApp (EVar "VFloat") (EApp (EVar "negFloatIEEE") (EVar "f"))))
(DFunDef false "evalUnop" ((PLit (LString "-")) (PCon "VU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "u64Value") (EApp (EApp (EVar "H.sub") (ETuple (ELit (LInt 0)) (ELit (LInt 0)))) (ETuple (EVar "hi") (EVar "lo")))))
(DFunDef false "evalUnop" ((PLit (LString "-")) (PCon "VI64" (PVar "hi") (PVar "lo"))) (EApp (EVar "i64Value") (EApp (EVar "H.negate64") (ETuple (EVar "hi") (EVar "lo")))))
(DFunDef false "evalUnop" ((PLit (LString "-")) PWild) (EApp (EVar "panic") (ELit (LString "unary minus on non-number"))))
(DFunDef false "evalUnop" ((PLit (LString "!")) (PVar "v")) (EApp (EVar "evalValueField") (EVar "v")))
(DFunDef false "evalUnop" ((PLit (LString "not")) (PCon "VBool" (PVar "b"))) (EApp (EVar "VBool") (EApp (EVar "not") (EVar "b"))))
(DFunDef false "evalUnop" ((PLit (LString "not")) PWild) (EApp (EVar "panic") (ELit (LString "'!' on non-Bool"))))
(DFunDef false "evalUnop" ((PVar "op") PWild) (EApp (EVar "panic") (EBinOp "++" (ELit (LString "unknown unary op: ")) (EVar "op"))))
(DTypeSig true "consVal" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "consVal" ((PVar "hv") (PCon "VList" (PVar "xs"))) (EApp (EVar "VList") (EBinOp "::" (EVar "hv") (EVar "xs"))))
(DFunDef false "consVal" (PWild PWild) (EApp (EVar "panic") (ELit (LString "cons (::) rhs is not a list"))))
(DTypeSig true "appendVal" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "appendVal" ((PCon "VList" (PVar "a")) (PCon "VList" (PVar "b"))) (EApp (EVar "VList") (EBinOp "++" (EVar "a") (EVar "b"))))
(DFunDef false "appendVal" ((PCon "VString" (PVar "a")) (PCon "VString" (PVar "b"))) (EApp (EVar "VString") (EBinOp "++" (EVar "a") (EVar "b"))))
(DFunDef false "appendVal" (PWild PWild) (EApp (EVar "panic") (ELit (LString "`++` requires Semigroup: a List, a String or a type with `append`"))))
(DTypeSig true "evalArith" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalArith" ((PLit (LString "+")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "||" (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp ">" (EVar "a") (EBinOp "-" (EVar "intMaxBound") (EVar "b")))) (EBinOp "&&" (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EBinOp "<" (EVar "a") (EBinOp "-" (EVar "intMinBound") (EVar "b"))))) (EApp (EVar "intOverflow") (EApp (EApp (EApp (EVar "overflowOperands") (ELit (LString "+"))) (EVar "a")) (EVar "b"))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "+" (EVar "a") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArith" ((PLit (LString "-")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "||" (EBinOp "&&" (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EBinOp ">" (EVar "a") (EBinOp "+" (EVar "intMaxBound") (EVar "b")))) (EBinOp "&&" (EBinOp ">" (EVar "b") (ELit (LInt 0))) (EBinOp "<" (EVar "a") (EBinOp "+" (EVar "intMinBound") (EVar "b"))))) (EApp (EVar "intOverflow") (EApp (EApp (EApp (EVar "overflowOperands") (ELit (LString "-"))) (EVar "a")) (EVar "b"))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "-" (EVar "a") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArith" ((PLit (LString "*")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EApp (EApp (EApp (EVar "checkedInt") (ELit (LString "*"))) (EVar "a")) (EVar "b")) (EApp (EApp (EVar "checkedMul") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "/")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "==" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EDivZero")) (ELit (LString "division by zero"))) (EIf (EBinOp "&&" (EBinOp "==" (EVar "a") (EVar "intMinBound")) (EBinOp "==" (EVar "b") (EUnOp "-" (ELit (LInt 1))))) (EApp (EVar "intOverflow") (EApp (EApp (EApp (EVar "overflowOperands") (ELit (LString "/"))) (EVar "a")) (EVar "b"))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "/" (EVar "a") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DFunDef false "evalArith" ((PLit (LString "%")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "==" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EModZero")) (ELit (LString "modulo by zero"))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EBinOp "%" (EVar "a") (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArith" ((PLit (LString "==")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "==" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "/=")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "/=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "<")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString ">")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "<=")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString ">=")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VBool") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "+")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EBinOp "+" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "-")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EBinOp "-" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "*")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EBinOp "*" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "/")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EBinOp "/" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "%")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EApp (EApp (EVar "floatRem") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArith" ((PVar "op") (PCon "VU64" (PVar "ah") (PVar "al")) (PCon "VU64" (PVar "bh") (PVar "bl"))) (EApp (EApp (EApp (EVar "evalArithU64") (EVar "op")) (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl"))))
(DFunDef false "evalArith" (PWild (PCon "VU64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "evalArith" (PWild PWild (PCon "VU64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "evalArith" ((PVar "op") (PCon "VI64" (PVar "ah") (PVar "al")) (PCon "VI64" (PVar "bh") (PVar "bl"))) (EApp (EApp (EApp (EVar "evalArithI64") (EVar "op")) (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl"))))
(DFunDef false "evalArith" (PWild (PCon "VI64" PWild PWild) PWild) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "evalArith" (PWild PWild (PCon "VI64" PWild PWild)) (EApp (EVar "u64ShapeMismatch") (ELit LUnit)))
(DFunDef false "evalArith" ((PLit (LString "==")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EApp (EApp (EVar "valueEq") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "/=")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EApp (EVar "not") (EApp (EApp (EVar "valueEq") (EVar "a")) (EVar "b")))))
(DFunDef false "evalArith" ((PLit (LString "<")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "<" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString ">")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VBool") (EBinOp ">" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "<=")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VBool") (EBinOp "<=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString ">=")) (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VBool") (EBinOp ">=" (EVar "a") (EVar "b"))))
(DFunDef false "evalArith" ((PLit (LString "<")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EVar "valueCompare") (EVar "a")) (EVar "b")) (EVar "Lt"))))
(DFunDef false "evalArith" ((PLit (LString ">")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EBinOp "==" (EApp (EApp (EVar "valueCompare") (EVar "a")) (EVar "b")) (EVar "Gt"))))
(DFunDef false "evalArith" ((PLit (LString "<=")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EBinOp "/=" (EApp (EApp (EVar "valueCompare") (EVar "a")) (EVar "b")) (EVar "Gt"))))
(DFunDef false "evalArith" ((PLit (LString ">=")) (PVar "a") (PVar "b")) (EApp (EVar "VBool") (EBinOp "/=" (EApp (EApp (EVar "valueCompare") (EVar "a")) (EVar "b")) (EVar "Lt"))))
(DFunDef false "evalArith" ((PVar "op") PWild PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "unknown op '")) (EVar "op")) (ELit (LString "'")))))
(DTypeSig false "evalArithU64" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalArithU64" ((PLit (LString "+")) (PVar "a") (PVar "b")) (EApp (EVar "u64Value") (EApp (EApp (EVar "H.add") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithU64" ((PLit (LString "-")) (PVar "a") (PVar "b")) (EApp (EVar "u64Value") (EApp (EApp (EVar "H.sub") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithU64" ((PLit (LString "*")) (PVar "a") (PVar "b")) (EApp (EVar "u64Value") (EApp (EApp (EVar "H.mul") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithU64" ((PLit (LString "/")) (PVar "a") (PVar "b")) (EIf (EApp (EVar "H.isZero") (EVar "b")) (EApp (EApp (EVar "runtimePanic") (EVar "EDivZero")) (ELit (LString "division by zero"))) (EIf (EVar "otherwise") (EApp (EVar "u64Value") (EApp (EVar "fst") (EApp (EApp (EVar "H.divMod") (EVar "a")) (EVar "b")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArithU64" ((PLit (LString "%")) (PVar "a") (PVar "b")) (EIf (EApp (EVar "H.isZero") (EVar "b")) (EApp (EApp (EVar "runtimePanic") (EVar "EModZero")) (ELit (LString "modulo by zero"))) (EIf (EVar "otherwise") (EApp (EVar "u64Value") (EApp (EVar "snd") (EApp (EApp (EVar "H.divMod") (EVar "a")) (EVar "b")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArithU64" ((PVar "op") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "evalComparison") (ELit (LString "U64"))) (EVar "op")) (EApp (EApp (EVar "H.compareU64") (EVar "a")) (EVar "b"))))
(DTypeSig false "evalArithI64" (TyFun (TyCon "String") (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalArithI64" ((PLit (LString "+")) (PVar "a") (PVar "b")) (EApp (EVar "i64Value") (EApp (EApp (EVar "H.add") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithI64" ((PLit (LString "-")) (PVar "a") (PVar "b")) (EApp (EVar "i64Value") (EApp (EApp (EVar "H.sub") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithI64" ((PLit (LString "*")) (PVar "a") (PVar "b")) (EApp (EVar "i64Value") (EApp (EApp (EVar "H.mul") (EVar "a")) (EVar "b"))))
(DFunDef false "evalArithI64" ((PLit (LString "/")) (PVar "a") (PVar "b")) (EIf (EApp (EVar "H.isZero") (EVar "b")) (EApp (EApp (EVar "runtimePanic") (EVar "EDivZero")) (ELit (LString "division by zero"))) (EIf (EVar "otherwise") (EApp (EVar "i64Value") (EApp (EVar "fst") (EApp (EApp (EVar "H.divModI64") (EVar "a")) (EVar "b")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArithI64" ((PLit (LString "%")) (PVar "a") (PVar "b")) (EIf (EApp (EVar "H.isZero") (EVar "b")) (EApp (EApp (EVar "runtimePanic") (EVar "EModZero")) (ELit (LString "modulo by zero"))) (EIf (EVar "otherwise") (EApp (EVar "i64Value") (EApp (EVar "snd") (EApp (EApp (EVar "H.divModI64") (EVar "a")) (EVar "b")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "evalArithI64" ((PVar "op") (PVar "a") (PVar "b")) (EApp (EApp (EApp (EVar "evalComparison") (ELit (LString "I64"))) (EVar "op")) (EApp (EApp (EVar "H.compareI64") (EVar "a")) (EVar "b"))))
(DTypeSig false "evalComparison" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Ordering") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "evalComparison" (PWild (PLit (LString "==")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "==" (EVar "o") (EVar "Eq"))))
(DFunDef false "evalComparison" (PWild (PLit (LString "/=")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "/=" (EVar "o") (EVar "Eq"))))
(DFunDef false "evalComparison" (PWild (PLit (LString "<")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "==" (EVar "o") (EVar "Lt"))))
(DFunDef false "evalComparison" (PWild (PLit (LString ">")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "==" (EVar "o") (EVar "Gt"))))
(DFunDef false "evalComparison" (PWild (PLit (LString "<=")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "/=" (EVar "o") (EVar "Gt"))))
(DFunDef false "evalComparison" (PWild (PLit (LString ">=")) (PVar "o")) (EApp (EVar "VBool") (EBinOp "/=" (EVar "o") (EVar "Lt"))))
(DFunDef false "evalComparison" ((PVar "ty") (PVar "op") PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "unknown op '")) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString "' on "))) (EApp (EVar "$core.display") (EVar "ty"))) (ELit (LString "")))))
(DTypeSig false "checkedInt" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "checkedInt" (PWild PWild PWild (PCon "Some" (PVar "n"))) (EApp (EVar "VInt") (EVar "n")))
(DFunDef false "checkedInt" ((PVar "op") (PVar "a") (PVar "b") (PCon "None")) (EApp (EVar "intOverflow") (EApp (EApp (EApp (EVar "overflowOperands") (EVar "op")) (EVar "a")) (EVar "b"))))
(DTypeSig false "overflowOperands" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "String")))))
(DFunDef false "overflowOperands" ((PVar "op") (PVar "a") (PVar "b")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "overflowOperand") (EVar "a")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "op"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "overflowOperand") (EVar "b")))) (ELit (LString ""))))
(DTypeSig false "overflowOperand" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "overflowOperand" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString "(")) (EApp (EVar "$core.display") (EVar "n"))) (ELit (LString ")"))) (EApp (EVar "intToString") (EVar "n"))))
(DTypeSig false "intOverflow" (TyFun (TyCon "String") (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "intOverflow" ((PVar "operation")) (EApp (EApp (EVar "runtimePanic") (EVar "EIntOverflow")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "operation"))) (ELit (LString " overflows Int")))))
(DTypeSig true "evalArithAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "evalArithAt" ((PVar "tag") (PVar "op") (PVar "l") (PVar "r")) (EMatch (EApp (EVar "fixedWidthMask") (EVar "tag")) (arm (PCon "Some" (PVar "mask")) () (EMatch (ETuple (EVar "op") (EVar "l") (EVar "r")) (arm (PTuple (PLit (LString "*")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) () (EApp (EVar "VInt") (EApp (EApp (EVar "bitAnd") (EApp (EVar "U64.toIntTruncating") (EBinOp "*" (EApp (EVar "U64.truncate") (EVar "a")) (EApp (EVar "U64.truncate") (EVar "b"))))) (EVar "mask")))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "evalArith") (EVar "op")) (EVar "l")) (EVar "r")) (arm (PCon "VInt" (PVar "n")) () (EApp (EVar "VInt") (EApp (EApp (EVar "bitAnd") (EVar "n")) (EVar "mask")))) (arm (PVar "v") () (EVar "v")))))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "tag") (ELit (LString "I32"))) (EMatch (ETuple (EVar "op") (EVar "l") (EVar "r")) (arm (PTuple (PLit (LString "*")) (PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) () (EApp (EVar "VInt") (EApp (EVar "signExtend32") (EApp (EVar "U64.toIntTruncating") (EBinOp "*" (EApp (EVar "U64.truncate") (EVar "a")) (EApp (EVar "U64.truncate") (EVar "b"))))))) (arm PWild () (EMatch (EApp (EApp (EApp (EVar "evalArith") (EVar "op")) (EVar "l")) (EVar "r")) (arm (PCon "VInt" (PVar "n")) () (EApp (EVar "VInt") (EApp (EVar "signExtend32") (EVar "n")))) (arm (PVar "v") () (EVar "v"))))) (EApp (EApp (EApp (EVar "evalArith") (EVar "op")) (EVar "l")) (EVar "r"))))))
(DTypeSig true "signExtend32" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "signExtend32" ((PVar "n")) (EBlock (DoLet false false (PVar "m") (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 4294967295)))) (DoExpr (EIf (EBinOp ">=" (EVar "m") (ELit (LInt 2147483648))) (EBinOp "-" (EVar "m") (ELit (LInt 4294967296))) (EVar "m")))))
