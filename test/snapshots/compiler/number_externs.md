# META
source_lines=174
stages=DESUGAR,MARK
# SOURCE
-- The numeric externs: `Int` and its bits, the fixed widths, `U64` and `I64`, and
-- `Float`.

import eval.abort.{runtimePanic}
import eval.operators.{signExtend32}
import eval.u64_halves as H
import eval.value.{Value(..), u64Value}
import support.diag_codes.{DiagCode(..)}

export
pIntToString : Value e -> <e> Value e
pIntToString (VInt n) = VString (intToString n)
pIntToString _ = panic "intToString: not an Int"

export
pBitAnd : Value e -> Value e -> <e> Value e
pBitAnd (VInt a) (VInt b) = VInt (bitAnd a b)
pBitAnd _ _ = panic "bitAnd: not Ints"

export
pBitOr : Value e -> Value e -> <e> Value e
pBitOr (VInt a) (VInt b) = VInt (bitOr a b)
pBitOr _ _ = panic "bitOr: not Ints"

export
pBitXor : Value e -> Value e -> <e> Value e
pBitXor (VInt a) (VInt b) = VInt (bitXor a b)
pBitXor _ _ = panic "bitXor: not Ints"

-- The host shifts define an amount of 63 or more (every bit shifted out) and
-- panic on a negative one; the interpreter refuses a negative amount first, so
-- the panic is located.
export
pShiftLeft : Value e -> Value e -> <e> Value e
pShiftLeft (VInt a) (VInt b)
  | b < 0 = runtimePanic EPanic "shiftLeft: negative shift \{b}"
  | otherwise = VInt (shiftLeft a b)
pShiftLeft _ _ = panic "shiftLeft: not Ints"

export
pShiftRight : Value e -> Value e -> <e> Value e
pShiftRight (VInt a) (VInt b)
  | b < 0 = runtimePanic EPanic "shiftRight: negative shift \{b}"
  | otherwise = VInt (shiftRight a b)
pShiftRight _ _ = panic "shiftRight: not Ints"

export
pBitNot : Value e -> <e> Value e
pBitNot (VInt a) = VInt (bitNot a)
pBitNot _ = panic "bitNot: not an Int"

-- A fixed-width integer shares `Int`'s `VInt`: truncation masks to the
-- width, and widening back to `Int` is the identity.
export
pTruncateBits : Int -> Value e -> <e> Value e
pTruncateBits mask (VInt a) = VInt (bitAnd a mask)
pTruncateBits _ _ = panic "truncate: not an Int"

export
pU64Truncate : Value e -> <e> Value e
pU64Truncate (VInt n) = u64Value (H.fromInt n)
pU64Truncate _ = panic "u64Truncate: not an Int"

export
pU64TruncateToInt : Value e -> <e> Value e
pU64TruncateToInt (VU64 hi lo) = VInt (H.truncateToInt (hi, lo))
pU64TruncateToInt _ = panic "u64TruncateToInt: not a U64"

export
pU64Bin : ((Int, Int) -> (Int, Int) -> (Int, Int)) ->
  Value e ->
  Value e ->
  <e> Value e
pU64Bin f (VU64 ah al) (VU64 bh bl) = u64Value (f (ah, al) (bh, bl))
pU64Bin _ _ _ = panic "U64 bit operation: not a U64"

export
pU64Shift : ((Int, Int) -> Int -> (Int, Int)) ->
  Value e ->
  Value e ->
  <e> Value e
pU64Shift f (VU64 hi lo) (VInt k) = u64Value (f (hi, lo) k)
pU64Shift _ _ _ = panic "U64 shift: expected a U64 and an Int"

export
pFixedToInt : Value e -> <e> Value e
pFixedToInt (VInt a) = VInt a
pFixedToInt _ = panic "toInt: not a fixed-width integer"

export
pI32Truncate : Value e -> <e> Value e
pI32Truncate (VInt a) = VInt (signExtend32 a)
pI32Truncate _ = panic "i32Truncate: not an Int"

-- The two doors between an `I64` and a `U64` keep the bits and change only how
-- they are read.
export
pI64FromBits : Value e -> <e> Value e
pI64FromBits (VU64 hi lo) = VI64 hi lo
pI64FromBits _ = panic "i64FromBits: not a U64"

export
pI64ToBits : Value e -> <e> Value e
pI64ToBits (VI64 hi lo) = VU64 hi lo
pI64ToBits _ = panic "i64ToBits: not an I64"

export
pIntToFloat : Value e -> <e> Value e
pIntToFloat (VInt n) = VFloat (intToFloat n)
pIntToFloat _ = panic "intToFloat: not an Int"

export
pFloatToInt : Value e -> <e> Value e
pFloatToInt (VFloat f) = VInt (floatToInt f)
pFloatToInt _ = panic "floatToInt: not a Float"

export
pIntBitsToFloat : Value e -> <e> Value e
pIntBitsToFloat (VInt n) = VFloat (intBitsToFloat n)
pIntBitsToFloat _ = panic "intBitsToFloat: not an Int"

getByte64 : Int -> Array (Value e) -> Int -> Int
getByte64 off arr i = match arrayGetUnsafe (off + i) arr
  VInt b => bitAnd b 255
  _ => panic "bytesToFloat64: array element not Int"

export
pBytesToFloat64 : Value e -> Value e -> <e> Value e
pBytesToFloat64 (VArray arr) (VInt off)
  | off < 0 || off > arrayLength arr - 8 =
    runtimePanic EIndexOob ("index " ++ intToString off ++ " out of bounds")
pBytesToFloat64 (VArray arr) (VInt off) =
  -- The host reads the eight bytes: a word assembled as an `Int` would not fit 63 bits.
  let intArr = arrayMakeWith 8 (i => getByte64 off arr i)
  VFloat (bytesToFloat64 intArr 0)
pBytesToFloat64 _ _ = panic "bytesToFloat64: expected Array Int"

export
pFloatToBytes64 : Value e -> <e> Value e
pFloatToBytes64 (VFloat f) =
  let bs = floatToBytes64 f
  VArray (arrayMakeWith 8 (i => VInt (arrayGetUnsafe i bs)))
pFloatToBytes64 _ = panic "floatToBytes64: not a Float"

export
pFloatToString : Value e -> <e> Value e
pFloatToString (VFloat f) = VString (floatToString f)
pFloatToString _ = panic "floatToString: not a Float"

export
pFloatToFixed : Value e -> Value e -> <e> Value e
pFloatToFixed (VInt n) (VFloat f) = VString (floatToFixed n f)
pFloatToFixed _ _ = panic "floatToFixed: not an Int and a Float"

export
pFloatToSignificant : Value e -> Value e -> <e> Value e
pFloatToSignificant (VInt n) (VFloat f) = VString (floatToSignificant n f)
pFloatToSignificant _ _ = panic "floatToSignificant: not an Int and a Float"

-- The extern [name], a function of one `Float`.
export
floatPrim : String -> (Float -> Float) -> Value e -> <e> Value e
floatPrim _ f (VFloat a) = VFloat (f a)
floatPrim name _ _ = panic "\{name}: not a Float"

-- The extern [name], a function of two `Float`s.
export
floatPrim2 : String ->
  (Float -> Float -> Float) ->
  Value e ->
  Value e ->
  <e> Value e
floatPrim2 _ f (VFloat a) (VFloat b) = VFloat (f a b)
floatPrim2 name _ _ _ = panic "\{name}: bad operands"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "operators") ((mem "signExtend32" false))))
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "u64Value" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DTypeSig true "pIntToString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIntToString" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VString") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "pIntToString" (PWild) (EApp (EVar "panic") (ELit (LString "intToString: not an Int"))))
(DTypeSig true "pBitAnd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pBitAnd" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "bitAnd") (EVar "a")) (EVar "b"))))
(DFunDef false "pBitAnd" (PWild PWild) (EApp (EVar "panic") (ELit (LString "bitAnd: not Ints"))))
(DTypeSig true "pBitOr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pBitOr" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "bitOr") (EVar "a")) (EVar "b"))))
(DFunDef false "pBitOr" (PWild PWild) (EApp (EVar "panic") (ELit (LString "bitOr: not Ints"))))
(DTypeSig true "pBitXor" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pBitXor" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "bitXor") (EVar "a")) (EVar "b"))))
(DFunDef false "pBitXor" (PWild PWild) (EApp (EVar "panic") (ELit (LString "bitXor: not Ints"))))
(DTypeSig true "pShiftLeft" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pShiftLeft" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "shiftLeft: negative shift ")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "")))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EApp (EApp (EVar "shiftLeft") (EVar "a")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "pShiftLeft" (PWild PWild) (EApp (EVar "panic") (ELit (LString "shiftLeft: not Ints"))))
(DTypeSig true "pShiftRight" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pShiftRight" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "shiftRight: negative shift ")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "")))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EApp (EApp (EVar "shiftRight") (EVar "a")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "pShiftRight" (PWild PWild) (EApp (EVar "panic") (ELit (LString "shiftRight: not Ints"))))
(DTypeSig true "pBitNot" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pBitNot" ((PCon "VInt" (PVar "a"))) (EApp (EVar "VInt") (EApp (EVar "bitNot") (EVar "a"))))
(DFunDef false "pBitNot" (PWild) (EApp (EVar "panic") (ELit (LString "bitNot: not an Int"))))
(DTypeSig true "pTruncateBits" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pTruncateBits" ((PVar "mask") (PCon "VInt" (PVar "a"))) (EApp (EVar "VInt") (EApp (EApp (EVar "bitAnd") (EVar "a")) (EVar "mask"))))
(DFunDef false "pTruncateBits" (PWild PWild) (EApp (EVar "panic") (ELit (LString "truncate: not an Int"))))
(DTypeSig true "pU64Truncate" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pU64Truncate" ((PCon "VInt" (PVar "n"))) (EApp (EVar "u64Value") (EApp (EVar "H.fromInt") (EVar "n"))))
(DFunDef false "pU64Truncate" (PWild) (EApp (EVar "panic") (ELit (LString "u64Truncate: not an Int"))))
(DTypeSig true "pU64TruncateToInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pU64TruncateToInt" ((PCon "VU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "VInt") (EApp (EVar "H.truncateToInt") (ETuple (EVar "hi") (EVar "lo")))))
(DFunDef false "pU64TruncateToInt" (PWild) (EApp (EVar "panic") (ELit (LString "u64TruncateToInt: not a U64"))))
(DTypeSig true "pU64Bin" (TyFun (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pU64Bin" ((PVar "f") (PCon "VU64" (PVar "ah") (PVar "al")) (PCon "VU64" (PVar "bh") (PVar "bl"))) (EApp (EVar "u64Value") (EApp (EApp (EVar "f") (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl")))))
(DFunDef false "pU64Bin" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "U64 bit operation: not a U64"))))
(DTypeSig true "pU64Shift" (TyFun (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pU64Shift" ((PVar "f") (PCon "VU64" (PVar "hi") (PVar "lo")) (PCon "VInt" (PVar "k"))) (EApp (EVar "u64Value") (EApp (EApp (EVar "f") (ETuple (EVar "hi") (EVar "lo"))) (EVar "k"))))
(DFunDef false "pU64Shift" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "U64 shift: expected a U64 and an Int"))))
(DTypeSig true "pFixedToInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFixedToInt" ((PCon "VInt" (PVar "a"))) (EApp (EVar "VInt") (EVar "a")))
(DFunDef false "pFixedToInt" (PWild) (EApp (EVar "panic") (ELit (LString "toInt: not a fixed-width integer"))))
(DTypeSig true "pI32Truncate" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pI32Truncate" ((PCon "VInt" (PVar "a"))) (EApp (EVar "VInt") (EApp (EVar "signExtend32") (EVar "a"))))
(DFunDef false "pI32Truncate" (PWild) (EApp (EVar "panic") (ELit (LString "i32Truncate: not an Int"))))
(DTypeSig true "pI64FromBits" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pI64FromBits" ((PCon "VU64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VI64") (EVar "hi")) (EVar "lo")))
(DFunDef false "pI64FromBits" (PWild) (EApp (EVar "panic") (ELit (LString "i64FromBits: not a U64"))))
(DTypeSig true "pI64ToBits" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pI64ToBits" ((PCon "VI64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DFunDef false "pI64ToBits" (PWild) (EApp (EVar "panic") (ELit (LString "i64ToBits: not an I64"))))
(DTypeSig true "pIntToFloat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIntToFloat" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VFloat") (EApp (EVar "intToFloat") (EVar "n"))))
(DFunDef false "pIntToFloat" (PWild) (EApp (EVar "panic") (ELit (LString "intToFloat: not an Int"))))
(DTypeSig true "pFloatToInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFloatToInt" ((PCon "VFloat" (PVar "f"))) (EApp (EVar "VInt") (EApp (EVar "floatToInt") (EVar "f"))))
(DFunDef false "pFloatToInt" (PWild) (EApp (EVar "panic") (ELit (LString "floatToInt: not a Float"))))
(DTypeSig true "pIntBitsToFloat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIntBitsToFloat" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VFloat") (EApp (EVar "intBitsToFloat") (EVar "n"))))
(DFunDef false "pIntBitsToFloat" (PWild) (EApp (EVar "panic") (ELit (LString "intBitsToFloat: not an Int"))))
(DTypeSig false "getByte64" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "getByte64" ((PVar "off") (PVar "arr") (PVar "i")) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "off") (EVar "i"))) (EVar "arr")) (arm (PCon "VInt" (PVar "b")) () (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 255)))) (arm PWild () (EApp (EVar "panic") (ELit (LString "bytesToFloat64: array element not Int"))))))
(DTypeSig true "pBytesToFloat64" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pBytesToFloat64" ((PCon "VArray" (PVar "arr")) (PCon "VInt" (PVar "off"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "off") (ELit (LInt 0))) (EBinOp ">" (EVar "off") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 8))))) (EApp (EApp (EVar "runtimePanic") (EVar "EIndexOob")) (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "intToString") (EVar "off"))) (ELit (LString " out of bounds")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "pBytesToFloat64" ((PCon "VArray" (PVar "arr")) (PCon "VInt" (PVar "off"))) (EBlock (DoLet false false (PVar "intArr") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 8))) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "getByte64") (EVar "off")) (EVar "arr")) (EVar "i"))))) (DoExpr (EApp (EVar "VFloat") (EApp (EApp (EVar "bytesToFloat64") (EVar "intArr")) (ELit (LInt 0)))))))
(DFunDef false "pBytesToFloat64" (PWild PWild) (EApp (EVar "panic") (ELit (LString "bytesToFloat64: expected Array Int"))))
(DTypeSig true "pFloatToBytes64" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFloatToBytes64" ((PCon "VFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "floatToBytes64") (EVar "f"))) (DoExpr (EApp (EVar "VArray") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 8))) (ELam ((PVar "i")) (EApp (EVar "VInt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "bs")))))))))
(DFunDef false "pFloatToBytes64" (PWild) (EApp (EVar "panic") (ELit (LString "floatToBytes64: not a Float"))))
(DTypeSig true "pFloatToString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFloatToString" ((PCon "VFloat" (PVar "f"))) (EApp (EVar "VString") (EApp (EVar "floatToString") (EVar "f"))))
(DFunDef false "pFloatToString" (PWild) (EApp (EVar "panic") (ELit (LString "floatToString: not a Float"))))
(DTypeSig true "pFloatToFixed" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pFloatToFixed" ((PCon "VInt" (PVar "n")) (PCon "VFloat" (PVar "f"))) (EApp (EVar "VString") (EApp (EApp (EVar "floatToFixed") (EVar "n")) (EVar "f"))))
(DFunDef false "pFloatToFixed" (PWild PWild) (EApp (EVar "panic") (ELit (LString "floatToFixed: not an Int and a Float"))))
(DTypeSig true "pFloatToSignificant" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pFloatToSignificant" ((PCon "VInt" (PVar "n")) (PCon "VFloat" (PVar "f"))) (EApp (EVar "VString") (EApp (EApp (EVar "floatToSignificant") (EVar "n")) (EVar "f"))))
(DFunDef false "pFloatToSignificant" (PWild PWild) (EApp (EVar "panic") (ELit (LString "floatToSignificant: not an Int and a Float"))))
(DTypeSig true "floatPrim" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Float") (TyCon "Float")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "floatPrim" (PWild (PVar "f") (PCon "VFloat" (PVar "a"))) (EApp (EVar "VFloat") (EApp (EVar "f") (EVar "a"))))
(DFunDef false "floatPrim" ((PVar "name") PWild PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": not a Float")))))
(DTypeSig true "floatPrim2" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "floatPrim2" (PWild (PVar "f") (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EApp (EApp (EVar "f") (EVar "a")) (EVar "b"))))
(DFunDef false "floatPrim2" ((PVar "name") PWild PWild PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": bad operands")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "operators") ((mem "signExtend32" false))))
(DUse false (UseAlias ("eval" "u64_halves") "H"))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true) (mem "u64Value" false))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DTypeSig true "pIntToString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIntToString" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VString") (EApp (EVar "intToString") (EVar "n"))))
(DFunDef false "pIntToString" (PWild) (EApp (EVar "panic") (ELit (LString "intToString: not an Int"))))
(DTypeSig true "pBitAnd" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pBitAnd" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "bitAnd") (EVar "a")) (EVar "b"))))
(DFunDef false "pBitAnd" (PWild PWild) (EApp (EVar "panic") (ELit (LString "bitAnd: not Ints"))))
(DTypeSig true "pBitOr" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pBitOr" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "bitOr") (EVar "a")) (EVar "b"))))
(DFunDef false "pBitOr" (PWild PWild) (EApp (EVar "panic") (ELit (LString "bitOr: not Ints"))))
(DTypeSig true "pBitXor" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pBitXor" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "bitXor") (EVar "a")) (EVar "b"))))
(DFunDef false "pBitXor" (PWild PWild) (EApp (EVar "panic") (ELit (LString "bitXor: not Ints"))))
(DTypeSig true "pShiftLeft" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pShiftLeft" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "shiftLeft: negative shift ")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "")))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EApp (EApp (EVar "shiftLeft") (EVar "a")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "pShiftLeft" (PWild PWild) (EApp (EVar "panic") (ELit (LString "shiftLeft: not Ints"))))
(DTypeSig true "pShiftRight" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pShiftRight" ((PCon "VInt" (PVar "a")) (PCon "VInt" (PVar "b"))) (EIf (EBinOp "<" (EVar "b") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (EBinOp "++" (EBinOp "++" (ELit (LString "shiftRight: negative shift ")) (EApp (EVar "$core.display") (EVar "b"))) (ELit (LString "")))) (EIf (EVar "otherwise") (EApp (EVar "VInt") (EApp (EApp (EVar "shiftRight") (EVar "a")) (EVar "b"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "pShiftRight" (PWild PWild) (EApp (EVar "panic") (ELit (LString "shiftRight: not Ints"))))
(DTypeSig true "pBitNot" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pBitNot" ((PCon "VInt" (PVar "a"))) (EApp (EVar "VInt") (EApp (EVar "bitNot") (EVar "a"))))
(DFunDef false "pBitNot" (PWild) (EApp (EVar "panic") (ELit (LString "bitNot: not an Int"))))
(DTypeSig true "pTruncateBits" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pTruncateBits" ((PVar "mask") (PCon "VInt" (PVar "a"))) (EApp (EVar "VInt") (EApp (EApp (EVar "bitAnd") (EVar "a")) (EVar "mask"))))
(DFunDef false "pTruncateBits" (PWild PWild) (EApp (EVar "panic") (ELit (LString "truncate: not an Int"))))
(DTypeSig true "pU64Truncate" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pU64Truncate" ((PCon "VInt" (PVar "n"))) (EApp (EVar "u64Value") (EApp (EVar "H.fromInt") (EVar "n"))))
(DFunDef false "pU64Truncate" (PWild) (EApp (EVar "panic") (ELit (LString "u64Truncate: not an Int"))))
(DTypeSig true "pU64TruncateToInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pU64TruncateToInt" ((PCon "VU64" (PVar "hi") (PVar "lo"))) (EApp (EVar "VInt") (EApp (EVar "H.truncateToInt") (ETuple (EVar "hi") (EVar "lo")))))
(DFunDef false "pU64TruncateToInt" (PWild) (EApp (EVar "panic") (ELit (LString "u64TruncateToInt: not a U64"))))
(DTypeSig true "pU64Bin" (TyFun (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyTuple (TyCon "Int") (TyCon "Int")))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pU64Bin" ((PVar "f") (PCon "VU64" (PVar "ah") (PVar "al")) (PCon "VU64" (PVar "bh") (PVar "bl"))) (EApp (EVar "u64Value") (EApp (EApp (EVar "f") (ETuple (EVar "ah") (EVar "al"))) (ETuple (EVar "bh") (EVar "bl")))))
(DFunDef false "pU64Bin" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "U64 bit operation: not a U64"))))
(DTypeSig true "pU64Shift" (TyFun (TyFun (TyTuple (TyCon "Int") (TyCon "Int")) (TyFun (TyCon "Int") (TyTuple (TyCon "Int") (TyCon "Int")))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pU64Shift" ((PVar "f") (PCon "VU64" (PVar "hi") (PVar "lo")) (PCon "VInt" (PVar "k"))) (EApp (EVar "u64Value") (EApp (EApp (EVar "f") (ETuple (EVar "hi") (EVar "lo"))) (EVar "k"))))
(DFunDef false "pU64Shift" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "U64 shift: expected a U64 and an Int"))))
(DTypeSig true "pFixedToInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFixedToInt" ((PCon "VInt" (PVar "a"))) (EApp (EVar "VInt") (EVar "a")))
(DFunDef false "pFixedToInt" (PWild) (EApp (EVar "panic") (ELit (LString "toInt: not a fixed-width integer"))))
(DTypeSig true "pI32Truncate" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pI32Truncate" ((PCon "VInt" (PVar "a"))) (EApp (EVar "VInt") (EApp (EVar "signExtend32") (EVar "a"))))
(DFunDef false "pI32Truncate" (PWild) (EApp (EVar "panic") (ELit (LString "i32Truncate: not an Int"))))
(DTypeSig true "pI64FromBits" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pI64FromBits" ((PCon "VU64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VI64") (EVar "hi")) (EVar "lo")))
(DFunDef false "pI64FromBits" (PWild) (EApp (EVar "panic") (ELit (LString "i64FromBits: not a U64"))))
(DTypeSig true "pI64ToBits" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pI64ToBits" ((PCon "VI64" (PVar "hi") (PVar "lo"))) (EApp (EApp (EVar "VU64") (EVar "hi")) (EVar "lo")))
(DFunDef false "pI64ToBits" (PWild) (EApp (EVar "panic") (ELit (LString "i64ToBits: not an I64"))))
(DTypeSig true "pIntToFloat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIntToFloat" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VFloat") (EApp (EVar "intToFloat") (EVar "n"))))
(DFunDef false "pIntToFloat" (PWild) (EApp (EVar "panic") (ELit (LString "intToFloat: not an Int"))))
(DTypeSig true "pFloatToInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFloatToInt" ((PCon "VFloat" (PVar "f"))) (EApp (EVar "VInt") (EApp (EVar "floatToInt") (EVar "f"))))
(DFunDef false "pFloatToInt" (PWild) (EApp (EVar "panic") (ELit (LString "floatToInt: not a Float"))))
(DTypeSig true "pIntBitsToFloat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIntBitsToFloat" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VFloat") (EApp (EVar "intBitsToFloat") (EVar "n"))))
(DFunDef false "pIntBitsToFloat" (PWild) (EApp (EVar "panic") (ELit (LString "intBitsToFloat: not an Int"))))
(DTypeSig false "getByte64" (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Array") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyCon "Int") (TyCon "Int")))))
(DFunDef false "getByte64" ((PVar "off") (PVar "arr") (PVar "i")) (EMatch (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "off") (EVar "i"))) (EVar "arr")) (arm (PCon "VInt" (PVar "b")) () (EApp (EApp (EVar "bitAnd") (EVar "b")) (ELit (LInt 255)))) (arm PWild () (EApp (EVar "panic") (ELit (LString "bytesToFloat64: array element not Int"))))))
(DTypeSig true "pBytesToFloat64" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pBytesToFloat64" ((PCon "VArray" (PVar "arr")) (PCon "VInt" (PVar "off"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "off") (ELit (LInt 0))) (EBinOp ">" (EVar "off") (EBinOp "-" (EApp (EVar "arrayLength") (EVar "arr")) (ELit (LInt 8))))) (EApp (EApp (EVar "runtimePanic") (EVar "EIndexOob")) (EBinOp "++" (EBinOp "++" (ELit (LString "index ")) (EApp (EVar "intToString") (EVar "off"))) (ELit (LString " out of bounds")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "pBytesToFloat64" ((PCon "VArray" (PVar "arr")) (PCon "VInt" (PVar "off"))) (EBlock (DoLet false false (PVar "intArr") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 8))) (ELam ((PVar "i")) (EApp (EApp (EApp (EVar "getByte64") (EVar "off")) (EVar "arr")) (EVar "i"))))) (DoExpr (EApp (EVar "VFloat") (EApp (EApp (EVar "bytesToFloat64") (EVar "intArr")) (ELit (LInt 0)))))))
(DFunDef false "pBytesToFloat64" (PWild PWild) (EApp (EVar "panic") (ELit (LString "bytesToFloat64: expected Array Int"))))
(DTypeSig true "pFloatToBytes64" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFloatToBytes64" ((PCon "VFloat" (PVar "f"))) (EBlock (DoLet false false (PVar "bs") (EApp (EVar "floatToBytes64") (EVar "f"))) (DoExpr (EApp (EVar "VArray") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 8))) (ELam ((PVar "i")) (EApp (EVar "VInt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "bs")))))))))
(DFunDef false "pFloatToBytes64" (PWild) (EApp (EVar "panic") (ELit (LString "floatToBytes64: not a Float"))))
(DTypeSig true "pFloatToString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFloatToString" ((PCon "VFloat" (PVar "f"))) (EApp (EVar "VString") (EApp (EVar "floatToString") (EVar "f"))))
(DFunDef false "pFloatToString" (PWild) (EApp (EVar "panic") (ELit (LString "floatToString: not a Float"))))
(DTypeSig true "pFloatToFixed" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pFloatToFixed" ((PCon "VInt" (PVar "n")) (PCon "VFloat" (PVar "f"))) (EApp (EVar "VString") (EApp (EApp (EVar "floatToFixed") (EVar "n")) (EVar "f"))))
(DFunDef false "pFloatToFixed" (PWild PWild) (EApp (EVar "panic") (ELit (LString "floatToFixed: not an Int and a Float"))))
(DTypeSig true "pFloatToSignificant" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pFloatToSignificant" ((PCon "VInt" (PVar "n")) (PCon "VFloat" (PVar "f"))) (EApp (EVar "VString") (EApp (EApp (EVar "floatToSignificant") (EVar "n")) (EVar "f"))))
(DFunDef false "pFloatToSignificant" (PWild PWild) (EApp (EVar "panic") (ELit (LString "floatToSignificant: not an Int and a Float"))))
(DTypeSig true "floatPrim" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Float") (TyCon "Float")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "floatPrim" (PWild (PVar "f") (PCon "VFloat" (PVar "a"))) (EApp (EVar "VFloat") (EApp (EVar "f") (EVar "a"))))
(DFunDef false "floatPrim" ((PVar "name") PWild PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": not a Float")))))
(DTypeSig true "floatPrim2" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Float") (TyFun (TyCon "Float") (TyCon "Float"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))))
(DFunDef false "floatPrim2" (PWild (PVar "f") (PCon "VFloat" (PVar "a")) (PCon "VFloat" (PVar "b"))) (EApp (EVar "VFloat") (EApp (EApp (EVar "f") (EVar "a")) (EVar "b"))))
(DFunDef false "floatPrim2" ((PVar "name") PWild PWild PWild) (EApp (EVar "panic") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString ": bad operands")))))
