# META
source_lines=170
stages=DESUGAR,MARK
# SOURCE
-- The externs over mutable cells: `Ref`, `Array` and `ByteBlock`.

import eval.abort.{runtimePanic}
import eval.expr.{apply}
import eval.marshal.{unInt}
import eval.value.{Value(..)}
import support.diag_codes.{DiagCode(..)}

export
pRef : Value e -> <e> Value e
pRef v = VRef (Ref v)

export
pSetRef : Value e -> Value e -> <e> Value e
pSetRef (VRef cell) v = doSetRef cell v
pSetRef _ _ = panic "setRef: not a Ref"

export
doSetRef : Ref (Value e) -> Value e -> <e> Value e
doSetRef cell v =
  cell := v
  VUnit

export
pArrayLength : Value e -> <e> Value e
pArrayLength (VArray a) = VInt (arrayLength a)
pArrayLength _ = panic "arrayLength: not an Array"

export
pArrayFromList : Value e -> <e> Value e
pArrayFromList (VList vs) = VArray (arrayFromList vs)
pArrayFromList _ = panic "arrayFromList: not a List"

export
pArrayGetUnsafe : Value e -> Value e -> <e> Value e
pArrayGetUnsafe (VInt i) (VArray a) = arrayGetUnsafe i a
pArrayGetUnsafe _ _ = panic "arrayGetUnsafe: bad operands"

export
pArrayMake : Value e -> Value e -> <e> Value e
pArrayMake (VInt n) v = VArray (arrayMake n v)
pArrayMake _ _ = panic "arrayMake: bad operands"

-- Allocate before invoking callbacks, so the checked native allocator owns the
-- length domain even when a callback never returns.
export
pArrayMakeWith : Value e -> Value e -> <e> Value e
pArrayMakeWith (VInt n) f =
  let array = arrayMake n VUnit
  let go i =
    if i < n then
      arraySetUnsafe i (apply f (VInt i)) array
      go (i + 1)
  go 0
  VArray array
pArrayMakeWith _ _ = panic "arrayMakeWith: bad operands"

-- A fresh array that shares nothing with the first.
export
pArrayCopy : Value e -> <e> Value e
pArrayCopy (VArray a) = VArray (arrayCopy a)
pArrayCopy _ = panic "arrayCopy: not an Array"

export
pArraySetUnsafe : Value e -> Value e -> Value e -> <e> Value e
pArraySetUnsafe (VInt i) v (VArray a) =
  arraySetUnsafe i v a
  VUnit
pArraySetUnsafe _ _ _ = panic "arraySetUnsafe: bad operands"

export
pArrayFill : Value e -> Value e -> <e> Value e
pArrayFill v (VArray a) =
  arrayFill v a
  VUnit
pArrayFill _ _ = panic "arrayFill: not an Array"

-- [len] elements of [src] from one offset into [dst] at another.  The two regions may
-- overlap in one array.
export
pArrayBlit : Value e -> Value e -> Value e -> Value e -> Value e -> <e> Value e
pArrayBlit (VArray src) (VInt srcOff) (VArray dst) (VInt dstOff) (VInt len) =
  arrayBlit src srcOff dst dstOff len
  VUnit
pArrayBlit _ _ _ _ _ = panic "arrayBlit: bad operands"

-- The backing of a `ByteBlock` here is an `Array Int`.  The native store truncates to
-- the low eight bits, so every write here masks.

lowByte : Int -> Int
lowByte n = bitAnd n 255

-- [n] where it can be a block's length, else the panic the native allocator raises.
blockLength : Int -> <e> Int
blockLength n
  | n < 0 = runtimePanic EPanic "byteBlockMake: invalid buffer length"
  | otherwise = n

-- A block of n zero bytes.
export
pByteBlockMake : Value e -> <e> Value e
pByteBlockMake (VInt n) = VByteBlock (arrayMake (blockLength n) 0)
pByteBlockMake _ = panic "byteBlockMake: bad operands"

export
pByteBlockLength : Value e -> <e> Value e
pByteBlockLength (VByteBlock b) = VInt (arrayLength b)
pByteBlockLength _ = panic "byteBlockLength: not a ByteBlock"

export
pByteBlockGetUnsafe : Value e -> Value e -> <e> Value e
pByteBlockGetUnsafe (VInt i) (VByteBlock b) = VInt (arrayGetUnsafe i b)
pByteBlockGetUnsafe _ _ = panic "byteBlockGetUnsafe: bad operands"

export
pByteBlockSetUnsafe : Value e -> Value e -> Value e -> <e> Value e
pByteBlockSetUnsafe (VInt i) (VInt v) (VByteBlock b) =
  arraySetUnsafe i (lowByte v) b
  VUnit
pByteBlockSetUnsafe _ _ _ = panic "byteBlockSetUnsafe: bad operands"

-- The first n bytes as a block that shares nothing with the first.
export
pByteBlockCopyUnsafe : Value e -> Value e -> <e> Value e
pByteBlockCopyUnsafe (VInt n) (VByteBlock b) =
  VByteBlock (arrayMakeWith (blockLength n) (i => arrayGetUnsafe i b))
pByteBlockCopyUnsafe _ _ = panic "byteBlockCopyUnsafe: bad operands"

-- As `arrayBlit`, over bytes; the two regions may overlap in one block.
export
pByteBlockBlit : Value e ->
  Value e ->
  Value e ->
  Value e ->
  Value e ->
  <e> Value e
pByteBlockBlit (VByteBlock src) (VInt srcOff) (VByteBlock dst) (VInt dstOff) (VInt len) =
  arrayBlit src srcOff dst dstOff len
  VUnit
pByteBlockBlit _ _ _ _ _ = panic "byteBlockBlit: bad operands"

export
pByteBlockFromIntArray : Value e -> <e> Value e
pByteBlockFromIntArray (VArray vs) =
  VByteBlock (arrayFromList (map (v => lowByte (unInt v)) (toList vs)))
pByteBlockFromIntArray _ = panic "byteBlockFromIntArray: not an Array"

export
pByteBlockToIntArray : Value e -> <e> Value e
pByteBlockToIntArray (VByteBlock b) =
  VArray (arrayFromList (map VInt (toList b)))
pByteBlockToIntArray _ = panic "byteBlockToIntArray: not a ByteBlock"

export
pByteBlockFromString : Value e -> <e> Value e
pByteBlockFromString (VString s) = VByteBlock (stringToUtf8Bytes s)
pByteBlockFromString _ = panic "byteBlockFromString: not a String"

export
pSha256Native : Value e -> <e> Value e
pSha256Native (VByteBlock b) =
  VByteBlock (byteBlockToIntArray (sha256Native (byteBlockFromIntArray b)))
pSha256Native _ = panic "sha256Native: not a ByteBlock"

-- The bytes read as UTF-8: well-formed text as it is, and U+FFFD for each ill-formed
-- subpart.
export
pByteBlockToString : Value e -> <e> Value e
pByteBlockToString (VByteBlock b) = VString (stringFromUtf8Bytes b)
pByteBlockToString _ = panic "byteBlockToString: not a ByteBlock"
# DESUGAR
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "apply" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "unInt" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DTypeSig true "pRef" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pRef" ((PVar "v")) (EApp (EVar "VRef") (EApp (EVar "Ref") (EVar "v"))))
(DTypeSig true "pSetRef" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetRef" ((PCon "VRef" (PVar "cell")) (PVar "v")) (EApp (EApp (EVar "doSetRef") (EVar "cell")) (EVar "v")))
(DFunDef false "pSetRef" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setRef: not a Ref"))))
(DTypeSig true "doSetRef" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "doSetRef" ((PVar "cell") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EVar "v"))) (DoExpr (EVar "VUnit"))))
(DTypeSig true "pArrayLength" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pArrayLength" ((PCon "VArray" (PVar "a"))) (EApp (EVar "VInt") (EApp (EVar "arrayLength") (EVar "a"))))
(DFunDef false "pArrayLength" (PWild) (EApp (EVar "panic") (ELit (LString "arrayLength: not an Array"))))
(DTypeSig true "pArrayFromList" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pArrayFromList" ((PCon "VList" (PVar "vs"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EVar "vs"))))
(DFunDef false "pArrayFromList" (PWild) (EApp (EVar "panic") (ELit (LString "arrayFromList: not a List"))))
(DTypeSig true "pArrayGetUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pArrayGetUnsafe" ((PCon "VInt" (PVar "i")) (PCon "VArray" (PVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")))
(DFunDef false "pArrayGetUnsafe" (PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayGetUnsafe: bad operands"))))
(DTypeSig true "pArrayMake" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pArrayMake" ((PCon "VInt" (PVar "n")) (PVar "v")) (EApp (EVar "VArray") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "v"))))
(DFunDef false "pArrayMake" (PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayMake: bad operands"))))
(DTypeSig true "pArrayMakeWith" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pArrayMakeWith" ((PCon "VInt" (PVar "n")) (PVar "f")) (EBlock (DoLet false false (PVar "array") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "VUnit"))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "apply") (EVar "f")) (EApp (EVar "VInt") (EVar "i")))) (EVar "array"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0)))) (DoExpr (EApp (EVar "VArray") (EVar "array")))))
(DFunDef false "pArrayMakeWith" (PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayMakeWith: bad operands"))))
(DTypeSig true "pArrayCopy" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pArrayCopy" ((PCon "VArray" (PVar "a"))) (EApp (EVar "VArray") (EApp (EVar "arrayCopy") (EVar "a"))))
(DFunDef false "pArrayCopy" (PWild) (EApp (EVar "panic") (ELit (LString "arrayCopy: not an Array"))))
(DTypeSig true "pArraySetUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pArraySetUnsafe" ((PCon "VInt" (PVar "i")) (PVar "v") (PCon "VArray" (PVar "a"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "v")) (EVar "a"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pArraySetUnsafe" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "arraySetUnsafe: bad operands"))))
(DTypeSig true "pArrayFill" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pArrayFill" ((PVar "v") (PCon "VArray" (PVar "a"))) (EBlock (DoExpr (EApp (EApp (EVar "arrayFill") (EVar "v")) (EVar "a"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pArrayFill" (PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayFill: not an Array"))))
(DTypeSig true "pArrayBlit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "pArrayBlit" ((PCon "VArray" (PVar "src")) (PCon "VInt" (PVar "srcOff")) (PCon "VArray" (PVar "dst")) (PCon "VInt" (PVar "dstOff")) (PCon "VInt" (PVar "len"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "srcOff")) (EVar "dst")) (EVar "dstOff")) (EVar "len"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pArrayBlit" (PWild PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayBlit: bad operands"))))
(DTypeSig false "lowByte" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "lowByte" ((PVar "n")) (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 255))))
(DTypeSig false "blockLength" (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int"))))
(DFunDef false "blockLength" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (ELit (LString "byteBlockMake: invalid buffer length"))) (EIf (EVar "otherwise") (EVar "n") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "pByteBlockMake" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockMake" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VByteBlock") (EApp (EApp (EVar "arrayMake") (EApp (EVar "blockLength") (EVar "n"))) (ELit (LInt 0)))))
(DFunDef false "pByteBlockMake" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockMake: bad operands"))))
(DTypeSig true "pByteBlockLength" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockLength" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VInt") (EApp (EVar "arrayLength") (EVar "b"))))
(DFunDef false "pByteBlockLength" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockLength: not a ByteBlock"))))
(DTypeSig true "pByteBlockGetUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pByteBlockGetUnsafe" ((PCon "VInt" (PVar "i")) (PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))))
(DFunDef false "pByteBlockGetUnsafe" (PWild PWild) (EApp (EVar "panic") (ELit (LString "byteBlockGetUnsafe: bad operands"))))
(DTypeSig true "pByteBlockSetUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pByteBlockSetUnsafe" ((PCon "VInt" (PVar "i")) (PCon "VInt" (PVar "v")) (PCon "VByteBlock" (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "lowByte") (EVar "v"))) (EVar "b"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pByteBlockSetUnsafe" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "byteBlockSetUnsafe: bad operands"))))
(DTypeSig true "pByteBlockCopyUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pByteBlockCopyUnsafe" ((PCon "VInt" (PVar "n")) (PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VByteBlock") (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "blockLength") (EVar "n"))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))))))
(DFunDef false "pByteBlockCopyUnsafe" (PWild PWild) (EApp (EVar "panic") (ELit (LString "byteBlockCopyUnsafe: bad operands"))))
(DTypeSig true "pByteBlockBlit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "pByteBlockBlit" ((PCon "VByteBlock" (PVar "src")) (PCon "VInt" (PVar "srcOff")) (PCon "VByteBlock" (PVar "dst")) (PCon "VInt" (PVar "dstOff")) (PCon "VInt" (PVar "len"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "srcOff")) (EVar "dst")) (EVar "dstOff")) (EVar "len"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pByteBlockBlit" (PWild PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "byteBlockBlit: bad operands"))))
(DTypeSig true "pByteBlockFromIntArray" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockFromIntArray" ((PCon "VArray" (PVar "vs"))) (EApp (EVar "VByteBlock") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (ELam ((PVar "v")) (EApp (EVar "lowByte") (EApp (EVar "unInt") (EVar "v"))))) (EApp (EVar "toList") (EVar "vs"))))))
(DFunDef false "pByteBlockFromIntArray" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockFromIntArray: not an Array"))))
(DTypeSig true "pByteBlockToIntArray" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockToIntArray" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EVar "map") (EVar "VInt")) (EApp (EVar "toList") (EVar "b"))))))
(DFunDef false "pByteBlockToIntArray" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockToIntArray: not a ByteBlock"))))
(DTypeSig true "pByteBlockFromString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockFromString" ((PCon "VString" (PVar "s"))) (EApp (EVar "VByteBlock") (EApp (EVar "stringToUtf8Bytes") (EVar "s"))))
(DFunDef false "pByteBlockFromString" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockFromString: not a String"))))
(DTypeSig true "pSha256Native" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pSha256Native" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VByteBlock") (EApp (EVar "byteBlockToIntArray") (EApp (EVar "sha256Native") (EApp (EVar "byteBlockFromIntArray") (EVar "b"))))))
(DFunDef false "pSha256Native" (PWild) (EApp (EVar "panic") (ELit (LString "sha256Native: not a ByteBlock"))))
(DTypeSig true "pByteBlockToString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockToString" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VString") (EApp (EVar "stringFromUtf8Bytes") (EVar "b"))))
(DFunDef false "pByteBlockToString" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockToString: not a ByteBlock"))))
# MARK
(DUse false (UseGroup ("eval" "abort") ((mem "runtimePanic" false))))
(DUse false (UseGroup ("eval" "expr") ((mem "apply" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "unInt" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DUse false (UseGroup ("support" "diag_codes") ((mem "DiagCode" true))))
(DTypeSig true "pRef" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pRef" ((PVar "v")) (EApp (EVar "VRef") (EApp (EVar "Ref") (EVar "v"))))
(DTypeSig true "pSetRef" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetRef" ((PCon "VRef" (PVar "cell")) (PVar "v")) (EApp (EApp (EVar "doSetRef") (EVar "cell")) (EVar "v")))
(DFunDef false "pSetRef" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setRef: not a Ref"))))
(DTypeSig true "doSetRef" (TyFun (TyApp (TyCon "Ref") (TyApp (TyCon "Value") (TyVar "e"))) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "doSetRef" ((PVar "cell") (PVar "v")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "cell")) (EVar "v"))) (DoExpr (EVar "VUnit"))))
(DTypeSig true "pArrayLength" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pArrayLength" ((PCon "VArray" (PVar "a"))) (EApp (EVar "VInt") (EApp (EVar "arrayLength") (EVar "a"))))
(DFunDef false "pArrayLength" (PWild) (EApp (EVar "panic") (ELit (LString "arrayLength: not an Array"))))
(DTypeSig true "pArrayFromList" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pArrayFromList" ((PCon "VList" (PVar "vs"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EVar "vs"))))
(DFunDef false "pArrayFromList" (PWild) (EApp (EVar "panic") (ELit (LString "arrayFromList: not a List"))))
(DTypeSig true "pArrayGetUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pArrayGetUnsafe" ((PCon "VInt" (PVar "i")) (PCon "VArray" (PVar "a"))) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "a")))
(DFunDef false "pArrayGetUnsafe" (PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayGetUnsafe: bad operands"))))
(DTypeSig true "pArrayMake" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pArrayMake" ((PCon "VInt" (PVar "n")) (PVar "v")) (EApp (EVar "VArray") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "v"))))
(DFunDef false "pArrayMake" (PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayMake: bad operands"))))
(DTypeSig true "pArrayMakeWith" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pArrayMakeWith" ((PCon "VInt" (PVar "n")) (PVar "f")) (EBlock (DoLet false false (PVar "array") (EApp (EApp (EVar "arrayMake") (EVar "n")) (EVar "VUnit"))) (DoLet false true (PVar "go") (ELam ((PVar "i")) (EIf (EBinOp "<" (EVar "i") (EVar "n")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EApp (EVar "apply") (EVar "f")) (EApp (EVar "VInt") (EVar "i")))) (EVar "array"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))) (ELit LUnit)))) (DoExpr (EApp (EVar "go") (ELit (LInt 0)))) (DoExpr (EApp (EVar "VArray") (EVar "array")))))
(DFunDef false "pArrayMakeWith" (PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayMakeWith: bad operands"))))
(DTypeSig true "pArrayCopy" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pArrayCopy" ((PCon "VArray" (PVar "a"))) (EApp (EVar "VArray") (EApp (EVar "arrayCopy") (EVar "a"))))
(DFunDef false "pArrayCopy" (PWild) (EApp (EVar "panic") (ELit (LString "arrayCopy: not an Array"))))
(DTypeSig true "pArraySetUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pArraySetUnsafe" ((PCon "VInt" (PVar "i")) (PVar "v") (PCon "VArray" (PVar "a"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EVar "v")) (EVar "a"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pArraySetUnsafe" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "arraySetUnsafe: bad operands"))))
(DTypeSig true "pArrayFill" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pArrayFill" ((PVar "v") (PCon "VArray" (PVar "a"))) (EBlock (DoExpr (EApp (EApp (EVar "arrayFill") (EVar "v")) (EVar "a"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pArrayFill" (PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayFill: not an Array"))))
(DTypeSig true "pArrayBlit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "pArrayBlit" ((PCon "VArray" (PVar "src")) (PCon "VInt" (PVar "srcOff")) (PCon "VArray" (PVar "dst")) (PCon "VInt" (PVar "dstOff")) (PCon "VInt" (PVar "len"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "srcOff")) (EVar "dst")) (EVar "dstOff")) (EVar "len"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pArrayBlit" (PWild PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "arrayBlit: bad operands"))))
(DTypeSig false "lowByte" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "lowByte" ((PVar "n")) (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 255))))
(DTypeSig false "blockLength" (TyFun (TyCon "Int") (TyEffect () (Some "e") (TyCon "Int"))))
(DFunDef false "blockLength" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EApp (EVar "runtimePanic") (EVar "EPanic")) (ELit (LString "byteBlockMake: invalid buffer length"))) (EIf (EVar "otherwise") (EVar "n") (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "pByteBlockMake" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockMake" ((PCon "VInt" (PVar "n"))) (EApp (EVar "VByteBlock") (EApp (EApp (EVar "arrayMake") (EApp (EVar "blockLength") (EVar "n"))) (ELit (LInt 0)))))
(DFunDef false "pByteBlockMake" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockMake: bad operands"))))
(DTypeSig true "pByteBlockLength" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockLength" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VInt") (EApp (EVar "arrayLength") (EVar "b"))))
(DFunDef false "pByteBlockLength" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockLength: not a ByteBlock"))))
(DTypeSig true "pByteBlockGetUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pByteBlockGetUnsafe" ((PCon "VInt" (PVar "i")) (PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VInt") (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))))
(DFunDef false "pByteBlockGetUnsafe" (PWild PWild) (EApp (EVar "panic") (ELit (LString "byteBlockGetUnsafe: bad operands"))))
(DTypeSig true "pByteBlockSetUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pByteBlockSetUnsafe" ((PCon "VInt" (PVar "i")) (PCon "VInt" (PVar "v")) (PCon "VByteBlock" (PVar "b"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "arraySetUnsafe") (EVar "i")) (EApp (EVar "lowByte") (EVar "v"))) (EVar "b"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pByteBlockSetUnsafe" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "byteBlockSetUnsafe: bad operands"))))
(DTypeSig true "pByteBlockCopyUnsafe" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pByteBlockCopyUnsafe" ((PCon "VInt" (PVar "n")) (PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VByteBlock") (EApp (EApp (EVar "arrayMakeWith") (EApp (EVar "blockLength") (EVar "n"))) (ELam ((PVar "i")) (EApp (EApp (EVar "arrayGetUnsafe") (EVar "i")) (EVar "b"))))))
(DFunDef false "pByteBlockCopyUnsafe" (PWild PWild) (EApp (EVar "panic") (ELit (LString "byteBlockCopyUnsafe: bad operands"))))
(DTypeSig true "pByteBlockBlit" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))))
(DFunDef false "pByteBlockBlit" ((PCon "VByteBlock" (PVar "src")) (PCon "VInt" (PVar "srcOff")) (PCon "VByteBlock" (PVar "dst")) (PCon "VInt" (PVar "dstOff")) (PCon "VInt" (PVar "len"))) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "arrayBlit") (EVar "src")) (EVar "srcOff")) (EVar "dst")) (EVar "dstOff")) (EVar "len"))) (DoExpr (EVar "VUnit"))))
(DFunDef false "pByteBlockBlit" (PWild PWild PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "byteBlockBlit: bad operands"))))
(DTypeSig true "pByteBlockFromIntArray" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockFromIntArray" ((PCon "VArray" (PVar "vs"))) (EApp (EVar "VByteBlock") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (EApp (EVar "lowByte") (EApp (EVar "unInt") (EVar "v"))))) (EApp (EMethodRef "toList") (EVar "vs"))))))
(DFunDef false "pByteBlockFromIntArray" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockFromIntArray: not an Array"))))
(DTypeSig true "pByteBlockToIntArray" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockToIntArray" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VArray") (EApp (EVar "arrayFromList") (EApp (EApp (EMethodRef "map") (EVar "VInt")) (EApp (EMethodRef "toList") (EVar "b"))))))
(DFunDef false "pByteBlockToIntArray" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockToIntArray: not a ByteBlock"))))
(DTypeSig true "pByteBlockFromString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockFromString" ((PCon "VString" (PVar "s"))) (EApp (EVar "VByteBlock") (EApp (EVar "stringToUtf8Bytes") (EVar "s"))))
(DFunDef false "pByteBlockFromString" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockFromString: not a String"))))
(DTypeSig true "pSha256Native" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pSha256Native" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VByteBlock") (EApp (EVar "byteBlockToIntArray") (EApp (EVar "sha256Native") (EApp (EVar "byteBlockFromIntArray") (EVar "b"))))))
(DFunDef false "pSha256Native" (PWild) (EApp (EVar "panic") (ELit (LString "sha256Native: not a ByteBlock"))))
(DTypeSig true "pByteBlockToString" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pByteBlockToString" ((PCon "VByteBlock" (PVar "b"))) (EApp (EVar "VString") (EApp (EVar "stringFromUtf8Bytes") (EVar "b"))))
(DFunDef false "pByteBlockToString" (PWild) (EApp (EVar "panic") (ELit (LString "byteBlockToString: not a ByteBlock"))))
