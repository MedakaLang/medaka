# META
source_lines=104
stages=DESUGAR,MARK
# SOURCE
-- The hash externs.  Each gives the number runtime/medaka_rt.c gives.

import eval.compare.{boolToInt}
import eval.splitmix.{u64Mix, u64Low30}
import eval.value.{Value(..)}
import u64 as U64

-- `hashInt`, `hashChar` and `hashFloat` are `u64Mix` and a mask to 30 bits;
-- `hashString` takes the UTF-8 bytes eight at a time, then does the same; `hashBool`
-- is 0 or 1.  A negative `Int` is hashed as its 64-bit two's complement.

-- One step of the string hash over a 64-bit word: h = (rotl(h, 5) XOR w) * K.
stringHashStep : U64 -> U64 -> U64
stringHashStep h w = U64.bitXor (U64.rotateLeft h 5) w * 0x517CC1B727220A95

-- The `count` bytes of `bs` from `at` as one word, low byte first.
bytesLEToU64 : Array Int -> Int -> Int -> U64
bytesLEToU64 bs at count = go (count - 1) 0
  where
    go i acc
      | i < 0 = acc
      | otherwise =
        go (i - 1) (acc * 256 + U64.truncate (arrayGetUnsafe (at + i) bs))

-- The whole words of the `n` bytes of `bs`, then its last eight bytes when
-- bytes are left over. `n` is eight or more.
stringHashWords : Array Int -> Int -> U64 -> U64
stringHashWords bs n h0 = go 0 h0
  where
    go i h
      | i + 8 <= n = go (i + 8) (stringHashStep h (bytesLEToU64 bs i 8))
      | i < n = stringHashStep h (bytesLEToU64 bs (n - 8) 8)
      | otherwise = h

-- The state of the string hash after every byte of `bs`, before mix64: it
-- starts as the seed XOR the byte count, and a string under eight bytes is one
-- zero-padded word.
stringHashState : Array Int -> U64
stringHashState bs =
  let n = arrayLength bs
  let h = U64.bitXor 0x9E3779B97F4A7C15 (U64.truncate n)
  if n == 0 then
    h
  else if n < 8 then
    stringHashStep h (bytesLEToU64 bs 0 n)
  else
    stringHashWords bs n h

-- 8 big-endian bytes (bs[0] = MSB, as floatToBytes64 emits) -> uint64.
bytesBEToU64 : Array Int -> U64
bytesBEToU64 bs = bytesBEGo bs 0 0

bytesBEGo : Array Int -> Int -> U64 -> U64
bytesBEGo bs i acc =
  if i >= 8 then
    acc
  else
    bytesBEGo bs (i + 1) (acc * 256 + U64.truncate (arrayGetUnsafe i bs))

export
pHashInt : Value e -> <e> Value e
pHashInt (VInt n) = VInt (u64Low30 (u64Mix (U64.truncate n)))
pHashInt _ = panic "hashInt: not an Int"

export
pHashChar : Value e -> <e> Value e
pHashChar (VChar s) =
  VInt
    (u64Low30
      (u64Mix (U64.truncate (charCode (arrayGetUnsafe 0 (stringToChars s))))))
pHashChar _ = panic "hashChar: not a Char"

export
pHashBool : Value e -> <e> Value e
pHashBool (VBool b) = VInt (boolToInt b)
pHashBool _ = panic "hashBool: not a Bool"

-- The one bit pattern every NaN is hashed as, 0x7FF8000000000000.  It is built from
-- bytes, because its sign bit must be clear and `intBitsToFloat (shiftLeft 32760 48)`
-- sets it.
canonNaN : Float
canonNaN = bytesToFloat64 (arrayFromList [127, 248, 0, 0, 0, 0, 0, 0]) 0

-- `-0.0` equals `0.0`, so they hash alike, and all NaNs hash alike.  `mdk_hash_float`
-- (runtime/medaka_rt.c) and the Wasm backend's `$mdk_hash_float` do the same.
canonHashFloat : Float -> Float
canonHashFloat f = if f == 0.0 then 0.0 else if f /= f then canonNaN else f

export
pHashFloat : Value e -> <e> Value e
pHashFloat (VFloat f) =
  VInt (u64Low30 (u64Mix (bytesBEToU64 (floatToBytes64 (canonHashFloat f)))))
pHashFloat _ = panic "hashFloat: not a Float"

export
pHashString : Value e -> <e> Value e
pHashString (VString s) =
  VInt (u64Low30 (u64Mix (stringHashState (stringToUtf8Bytes s))))
pHashString _ = panic "hashString: not a String"

export
pHashStringHex : Value e -> <e> Value e
pHashStringHex (VString s) = VString (hashStringHex s)
pHashStringHex _ = panic "hashStringHex: not a String"
# DESUGAR
(DUse false (UseGroup ("eval" "compare") ((mem "boolToInt" false))))
(DUse false (UseGroup ("eval" "splitmix") ((mem "u64Mix" false) (mem "u64Low30" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig false "stringHashStep" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DFunDef false "stringHashStep" ((PVar "h") (PVar "w")) (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EApp (EApp (EVar "U64.rotateLeft") (EVar "h")) (ELit (LInt 5)))) (EVar "w")) (ELit (LU64 1367130551 656542357))))
(DTypeSig false "bytesLEToU64" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "U64")))))
(DFunDef false "bytesLEToU64" ((PVar "bs") (PVar "at") (PVar "count")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EApp (EVar "U64.truncate") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (EVar "i"))) (EVar "bs"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EBinOp "-" (EVar "count") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "stringHashWords" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "U64") (TyCon "U64")))))
(DFunDef false "stringHashWords" ((PVar "bs") (PVar "n") (PVar "h0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "h")) (EIf (EBinOp "<=" (EBinOp "+" (EVar "i") (ELit (LInt 8))) (EVar "n")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 8)))) (EApp (EApp (EVar "stringHashStep") (EVar "h")) (EApp (EApp (EApp (EVar "bytesLEToU64") (EVar "bs")) (EVar "i")) (ELit (LInt 8))))) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EApp (EVar "stringHashStep") (EVar "h")) (EApp (EApp (EApp (EVar "bytesLEToU64") (EVar "bs")) (EBinOp "-" (EVar "n") (ELit (LInt 8)))) (ELit (LInt 8)))) (EIf (EVar "otherwise") (EVar "h") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "h0"))))
(DTypeSig false "stringHashState" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "U64")))
(DFunDef false "stringHashState" ((PVar "bs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "bs"))) (DoLet false false (PVar "h") (EApp (EApp (EVar "U64.bitXor") (ELit (LU64 2654435769 2135587861))) (EApp (EVar "U64.truncate") (EVar "n")))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "h") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 8))) (EApp (EApp (EVar "stringHashStep") (EVar "h")) (EApp (EApp (EApp (EVar "bytesLEToU64") (EVar "bs")) (ELit (LInt 0))) (EVar "n"))) (EApp (EApp (EApp (EVar "stringHashWords") (EVar "bs")) (EVar "n")) (EVar "h")))))))
(DTypeSig false "bytesBEToU64" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "U64")))
(DFunDef false "bytesBEToU64" ((PVar "bs")) (EApp (EApp (EApp (EVar "bytesBEGo") (EVar "bs")) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "bytesBEGo" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "U64") (TyCon "U64")))))
(DFunDef false "bytesBEGo" ((PVar "bs") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 8))) (EVar "acc") (EApp (EApp (EApp (EVar "bytesBEGo") (EVar "bs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EApp (EVar "U64.truncate") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "bs")))))))
(DTypeSig true "pHashInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashInt" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VInt") (EApp (EVar "u64Low30") (EApp (EVar "u64Mix") (EApp (EVar "U64.truncate") (EVar "n"))))))
(DFunDef false "pHashInt" (PWild) (EApp (EVar "panic") (ELit (LString "hashInt: not an Int"))))
(DTypeSig true "pHashChar" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashChar" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "u64Low30") (EApp (EVar "u64Mix") (EApp (EVar "U64.truncate") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s")))))))))
(DFunDef false "pHashChar" (PWild) (EApp (EVar "panic") (ELit (LString "hashChar: not a Char"))))
(DTypeSig true "pHashBool" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashBool" ((PCon "VBool" (PVar "b"))) (EApp (EVar "VInt") (EApp (EVar "boolToInt") (EVar "b"))))
(DFunDef false "pHashBool" (PWild) (EApp (EVar "panic") (ELit (LString "hashBool: not a Bool"))))
(DTypeSig false "canonNaN" (TyCon "Float"))
(DFunDef false "canonNaN" () (EApp (EApp (EVar "bytesToFloat64") (EApp (EVar "arrayFromList") (EListLit (ELit (LInt 127)) (ELit (LInt 248)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (ELit (LInt 0))))
(DTypeSig false "canonHashFloat" (TyFun (TyCon "Float") (TyCon "Float")))
(DFunDef false "canonHashFloat" ((PVar "f")) (EIf (EBinOp "==" (EVar "f") (ELit (LFloat 0.0))) (ELit (LFloat 0.0)) (EIf (EBinOp "/=" (EVar "f") (EVar "f")) (EVar "canonNaN") (EVar "f"))))
(DTypeSig true "pHashFloat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashFloat" ((PCon "VFloat" (PVar "f"))) (EApp (EVar "VInt") (EApp (EVar "u64Low30") (EApp (EVar "u64Mix") (EApp (EVar "bytesBEToU64") (EApp (EVar "floatToBytes64") (EApp (EVar "canonHashFloat") (EVar "f"))))))))
(DFunDef false "pHashFloat" (PWild) (EApp (EVar "panic") (ELit (LString "hashFloat: not a Float"))))
(DTypeSig true "pHashString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashString" ((PCon "VString" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "u64Low30") (EApp (EVar "u64Mix") (EApp (EVar "stringHashState") (EApp (EVar "stringToUtf8Bytes") (EVar "s")))))))
(DFunDef false "pHashString" (PWild) (EApp (EVar "panic") (ELit (LString "hashString: not a String"))))
(DTypeSig true "pHashStringHex" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashStringHex" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "hashStringHex") (EVar "s"))))
(DFunDef false "pHashStringHex" (PWild) (EApp (EVar "panic") (ELit (LString "hashStringHex: not a String"))))
# MARK
(DUse false (UseGroup ("eval" "compare") ((mem "boolToInt" false))))
(DUse false (UseGroup ("eval" "splitmix") ((mem "u64Mix" false) (mem "u64Low30" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseAlias ("u64") "U64"))
(DTypeSig false "stringHashStep" (TyFun (TyCon "U64") (TyFun (TyCon "U64") (TyCon "U64"))))
(DFunDef false "stringHashStep" ((PVar "h") (PVar "w")) (EBinOp "*" (EApp (EApp (EVar "U64.bitXor") (EApp (EApp (EVar "U64.rotateLeft") (EVar "h")) (ELit (LInt 5)))) (EVar "w")) (ELit (LU64 1367130551 656542357))))
(DTypeSig false "bytesLEToU64" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "U64")))))
(DFunDef false "bytesLEToU64" ((PVar "bs") (PVar "at") (PVar "count")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "acc")) (EIf (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EVar "acc") (EIf (EVar "otherwise") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EApp (EVar "U64.truncate") (EApp (EApp (EVar "arrayGetUnsafe") (EBinOp "+" (EVar "at") (EVar "i"))) (EVar "bs"))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EVar "go") (EBinOp "-" (EDictApp "count") (ELit (LInt 1)))) (ELit (LInt 0)))))
(DTypeSig false "stringHashWords" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "U64") (TyCon "U64")))))
(DFunDef false "stringHashWords" ((PVar "bs") (PVar "n") (PVar "h0")) (ELetGroup ((lgb "go" (clause ((PVar "i") (PVar "h")) (EIf (EBinOp "<=" (EBinOp "+" (EVar "i") (ELit (LInt 8))) (EVar "n")) (EApp (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 8)))) (EApp (EApp (EVar "stringHashStep") (EVar "h")) (EApp (EApp (EApp (EVar "bytesLEToU64") (EVar "bs")) (EVar "i")) (ELit (LInt 8))))) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EApp (EApp (EVar "stringHashStep") (EVar "h")) (EApp (EApp (EApp (EVar "bytesLEToU64") (EVar "bs")) (EBinOp "-" (EVar "n") (ELit (LInt 8)))) (ELit (LInt 8)))) (EIf (EVar "otherwise") (EVar "h") (EApp (EVar "$fallthrough") (ELit LUnit)))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EVar "h0"))))
(DTypeSig false "stringHashState" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "U64")))
(DFunDef false "stringHashState" ((PVar "bs")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "arrayLength") (EVar "bs"))) (DoLet false false (PVar "h") (EApp (EApp (EVar "U64.bitXor") (ELit (LU64 2654435769 2135587861))) (EApp (EVar "U64.truncate") (EVar "n")))) (DoExpr (EIf (EBinOp "==" (EVar "n") (ELit (LInt 0))) (EVar "h") (EIf (EBinOp "<" (EVar "n") (ELit (LInt 8))) (EApp (EApp (EVar "stringHashStep") (EVar "h")) (EApp (EApp (EApp (EVar "bytesLEToU64") (EVar "bs")) (ELit (LInt 0))) (EVar "n"))) (EApp (EApp (EApp (EVar "stringHashWords") (EVar "bs")) (EVar "n")) (EVar "h")))))))
(DTypeSig false "bytesBEToU64" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyCon "U64")))
(DFunDef false "bytesBEToU64" ((PVar "bs")) (EApp (EApp (EApp (EVar "bytesBEGo") (EVar "bs")) (ELit (LInt 0))) (ELit (LInt 0))))
(DTypeSig false "bytesBEGo" (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyFun (TyCon "Int") (TyFun (TyCon "U64") (TyCon "U64")))))
(DFunDef false "bytesBEGo" ((PVar "bs") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 8))) (EVar "acc") (EApp (EApp (EApp (EVar "bytesBEGo") (EVar "bs")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EBinOp "+" (EBinOp "*" (EVar "acc") (ELit (LInt 256))) (EApp (EVar "U64.truncate") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "bs")))))))
(DTypeSig true "pHashInt" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashInt" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VInt") (EApp (EVar "u64Low30") (EApp (EVar "u64Mix") (EApp (EVar "U64.truncate") (EVar "n"))))))
(DFunDef false "pHashInt" (PWild) (EApp (EVar "panic") (ELit (LString "hashInt: not an Int"))))
(DTypeSig true "pHashChar" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashChar" ((PCon "VChar" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "u64Low30") (EApp (EVar "u64Mix") (EApp (EVar "U64.truncate") (EApp (EVar "charCode") (EApp (EApp (EVar "arrayGetUnsafe") (ELit (LInt 0))) (EApp (EVar "stringToChars") (EVar "s")))))))))
(DFunDef false "pHashChar" (PWild) (EApp (EVar "panic") (ELit (LString "hashChar: not a Char"))))
(DTypeSig true "pHashBool" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashBool" ((PCon "VBool" (PVar "b"))) (EApp (EVar "VInt") (EApp (EVar "boolToInt") (EVar "b"))))
(DFunDef false "pHashBool" (PWild) (EApp (EVar "panic") (ELit (LString "hashBool: not a Bool"))))
(DTypeSig false "canonNaN" (TyCon "Float"))
(DFunDef false "canonNaN" () (EApp (EApp (EVar "bytesToFloat64") (EApp (EVar "arrayFromList") (EListLit (ELit (LInt 127)) (ELit (LInt 248)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0)) (ELit (LInt 0))))) (ELit (LInt 0))))
(DTypeSig false "canonHashFloat" (TyFun (TyCon "Float") (TyCon "Float")))
(DFunDef false "canonHashFloat" ((PVar "f")) (EIf (EBinOp "==" (EVar "f") (ELit (LFloat 0.0))) (ELit (LFloat 0.0)) (EIf (EBinOp "/=" (EVar "f") (EVar "f")) (EVar "canonNaN") (EVar "f"))))
(DTypeSig true "pHashFloat" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashFloat" ((PCon "VFloat" (PVar "f"))) (EApp (EVar "VInt") (EApp (EVar "u64Low30") (EApp (EVar "u64Mix") (EApp (EVar "bytesBEToU64") (EApp (EVar "floatToBytes64") (EApp (EVar "canonHashFloat") (EVar "f"))))))))
(DFunDef false "pHashFloat" (PWild) (EApp (EVar "panic") (ELit (LString "hashFloat: not a Float"))))
(DTypeSig true "pHashString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashString" ((PCon "VString" (PVar "s"))) (EApp (EVar "VInt") (EApp (EVar "u64Low30") (EApp (EVar "u64Mix") (EApp (EVar "stringHashState") (EApp (EVar "stringToUtf8Bytes") (EVar "s")))))))
(DFunDef false "pHashString" (PWild) (EApp (EVar "panic") (ELit (LString "hashString: not a String"))))
(DTypeSig true "pHashStringHex" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashStringHex" ((PCon "VString" (PVar "s"))) (EApp (EVar "VString") (EApp (EVar "hashStringHex") (EVar "s"))))
(DFunDef false "pHashStringHex" (PWild) (EApp (EVar "panic") (ELit (LString "hashStringHex: not a String"))))
