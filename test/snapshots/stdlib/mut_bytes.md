# META
source_lines=237
stages=DESUGAR,MARK
# SOURCE
{- | A mutable string of bytes, fixed at its allocated length.

   `MutBytes` is the mutable sibling of `bytes.Bytes` and the way to build a
   byte string a byte at a time. `make` allocates `n` zero bytes,
   `setInPlace` writes one, `fillInPlace` writes them all, `blitInPlace`
   copies a run from one into another, and `freeze` hands back an immutable
   `Bytes`. `thaw` goes the other way. Both `freeze` and `thaw` copy, so
   neither result shares storage with its source.

   `length` is the byte count, `get` reads one byte as an `Option`, and
   `mb[i]` is the panicking form. A byte is a `U8`, as in `Bytes`, so a
   write cannot be out of range; every write checks its index.

   `length` is also a prelude name, and `make`, `get`, `setInPlace`,
   `fillInPlace` and `blitInPlace` are also exported by `array`. Import the
   module qualified, as `import mut_bytes as MB`, in a file that also imports
   `array`. -}

-- `MutBytes` lives here rather than in a section of `bytes.mdk` so that both
-- types can carry the bare `make`/`length`/`get` names: one module cannot
-- export two `length`s.
--
-- The two types meet at `freeze` and `thaw`, which cross through `bytes`'s
-- kernel doors -- `adoptByteBlockUnsafe` and `lendByteBlockUnsafe` -- rather
-- than the `Bytes` constructor, which stays module-private there. Both hand
-- those doors a block nothing else holds, or read one they do not write, so
-- neither aliases.

import core.{Debug, Index, Option}
import bytes as B
import bytes.{Bytes, encodeUtf8, toArray}
import u8 as U8

{- | The mutable byte-string type.

   The constructor is private. Build a value with `make` or `thaw`, and read
   it back as a `Bytes` with `freeze`.

   > length (make 3)
   3 -}
export newtype MutBytes = MutBytes ByteBlock

-- # Allocation

{- | A mutable byte string of `n` zero bytes.

   Panics when `n` is negative.

   > get 2 (make 3) |> option (-1) U8.toInt
   0 -}
export
make : Int -> MutBytes
make n =
  if n < 0 then
    panic "MutBytes.make: negative length"
  else
    MutBytes (byteBlockMake n)

-- # Reading

{- | The number of bytes in the buffer, fixed when it was allocated.

   > length (make 4)
   4 -}
export
length : MutBytes -> Int
length (MutBytes bb) = byteBlockLength bb

{- | The byte at index `i`, or `None` when `i` is out of range.

   `mb[i]` is the panicking form: on the same out-of-range index, `get`
   answers `None` where `mb[i]` raises an index error.

   > get 1 (make 2) |> option (-1) U8.toInt
   0
   > get 2 (make 2)
   None
   > get (-1) (make 2)
   None -}
export
get : Int -> MutBytes -> Option U8
get i (MutBytes bb) =
  if i < 0 || i >= byteBlockLength bb then
    None
  else
    Some (u8Truncate (byteBlockGetUnsafe i bb))

{- | `mb[i]` reads the byte at `i` in `O(1)`.

   Panics with an index error when `i` is out of range; `get` is the
   `Option`-returning form.

   > let mb = make 3 in let _ = setInPlace 1 8 mb in mb[1]
   8 -}
export impl Index MutBytes Int U8 where
  index (MutBytes bb) i =
    if i < 0 || i >= byteBlockLength bb then
      indexErrorAt i
    else
      u8Truncate (byteBlockGetUnsafe i bb)

-- # Writing

{- | Replaces the byte at index `i` with `v`.

   Panics when `i` is out of range.

   > let mb = make 2 in let _ = setInPlace 0 65 mb in get 0 mb |> option (-1) U8.toInt
   65 -}
export
setInPlace : Int -> U8 -> MutBytes -> Unit
setInPlace i v (MutBytes bb) =
  if i < 0 || i >= byteBlockLength bb then
    panic "MutBytes.setInPlace: index out of bounds"
  else
    byteBlockSetUnsafe i (u8ToInt v) bb

{- | Replaces every byte with `v`.

   > let mb = make 3 in let _ = fillInPlace 7 mb in debug mb
   "MutBytes \"070707\"" -}
export
fillInPlace : U8 -> MutBytes -> Unit
fillInPlace v (MutBytes bb) = fillFrom (u8ToInt v) bb 0 (byteBlockLength bb)

-- The runtime has no block-fill primitive, so the bytes go one at a time
-- through the unchecked setter, with the bounds established by `fillInPlace`
-- above.
fillFrom : Int -> ByteBlock -> Int -> Int -> Unit
fillFrom v bb i n
  | i >= n = ()
  | otherwise =
    byteBlockSetUnsafe i v bb
    fillFrom v bb (i + 1) n

{- | Copies `len` bytes from the first buffer, starting at `srcOff`, into the
   second, starting at `dstOff`.

   Panics when any argument is negative or the copy would run past the end
   of either byte string.

   The two buffers may be the same `MutBytes` and the two runs may overlap.
   Every source byte is read as it was before any byte was written.

   > let src = make 2 in let _ = fillInPlace 9 src in let dst = make 4 in let _ = blitInPlace src 0 dst 1 2 in debug dst
   "MutBytes \"00090900\""
   > let mb = make 4 in let _ = setInPlace 0 1 mb in let _ = setInPlace 1 2 mb in let _ = blitInPlace mb 0 mb 1 2 in debug mb
   "MutBytes \"01010200\"" -}
export
blitInPlace : MutBytes -> Int -> MutBytes -> Int -> Int -> Unit
blitInPlace (MutBytes sb) srcOff (MutBytes db) dstOff len =
  if len < 0 then
    panic "MutBytes.blitInPlace: negative length"
  else if srcOff < 0 then
    panic "MutBytes.blitInPlace: negative srcOff"
  else if dstOff < 0 then
    panic "MutBytes.blitInPlace: negative dstOff"
  else if len > byteBlockLength sb - srcOff then
    panic "MutBytes.blitInPlace: source out of bounds"
  else if len > byteBlockLength db - dstOff then
    panic "MutBytes.blitInPlace: destination out of bounds"
  else
    byteBlockBlit sb srcOff db dstOff len

-- # Crossing to `Bytes`

{- | The bytes of the buffer as an immutable `Bytes`.

   The result is a copy, so a write to the buffer afterwards does not reach it.

   > let mb = make 2 in let _ = setInPlace 1 9 mb in toArray (freeze mb)
   [|0, 9|]
   > let m = make 1 in let b = freeze m in let _ = setInPlace 0 7 m in toArray b
   [|0|] -}
export
freeze : MutBytes -> Bytes
freeze (MutBytes bb) =
  B.adoptByteBlockUnsafe (byteBlockCopyUnsafe (byteBlockLength bb) bb)

{- | A mutable copy of `b`.

   A write to the result does not reach `b`.

   > let b = encodeUtf8 "hi" in let mb = thaw b in let _ = setInPlace 0 65 mb in (toArray b, toArray (freeze mb))
   ([|104, 105|], [|65, 105|]) -}
export
thaw : Bytes -> MutBytes
thaw b =
  let bb = B.lendByteBlockUnsafe b
  MutBytes (byteBlockCopyUnsafe (byteBlockLength bb) bb)

-- # Runtime interop

-- The two exports with a `ByteBlock` in their signature, the counterparts of
-- `bytes`' `adoptByteBlockUnsafe` and `lendByteBlockUnsafe`. Both alias: the
-- `MutBytes` and the block share storage, so a write through either reaches
-- the other, which is what the `Unsafe` suffix names. Call them only from a
-- module that already holds a `ByteBlock` of its own -- `byte_builder.mdk`
-- handing out its live buffer, `http.mdk` reading one in place -- never to
-- route around this module's own operations.

{- | The mutable byte string holding `bb` itself, with no copy.

   The byte string and `bb` share storage, so a write through either is seen
   by the other. The whole block becomes the byte string.

   > let bb = byteBlockFromString "hi" in let mb = adoptByteBlockUnsafe bb in let _ = setInPlace 0 72 mb in byteBlockGetUnsafe 0 bb
   72 -}
export
adoptByteBlockUnsafe : ByteBlock -> MutBytes
adoptByteBlockUnsafe bb = MutBytes bb

{- | The block the buffer is built on, with no copy.

   The counterpart of `adoptByteBlockUnsafe`, for a caller that reads the
   bytes in place without paying for `freeze`'s copy. A write to the block
   changes the buffer, and a later write to the buffer changes what the block
   holds, so read it before the buffer is written again.

   > byteBlockLength (lendByteBlockUnsafe (make 5))
   5 -}
export
lendByteBlockUnsafe : MutBytes -> ByteBlock
lendByteBlockUnsafe (MutBytes bb) = bb

{- | Renders as `MutBytes "<hex>"`, in the lowercase hex form `Debug Bytes`
   uses, from the buffer's current contents.

   > debug (make 0)
   "MutBytes \"\""
   > let mb = make 2 in let _ = setInPlace 0 255 mb in debug mb
   "MutBytes \"ff00\"" -}
export impl Debug MutBytes where
  -- `B.adoptByteBlockUnsafe` aliases rather than copies, so the digits are the
  -- buffer's current bytes; the `Bytes` it builds is read here and dropped,
  -- and the byte-to-hex walk is not written a second time.
  debug (MutBytes bb) = "Mut\{debug (B.adoptByteBlockUnsafe bb)}"
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Debug" false) (mem "Index" false) (mem "Option" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "toArray" false))))
(DUse false (UseAlias ("u8") "U8"))
(DNewtype true "MutBytes" () "MutBytes" (TyCon "ByteBlock") ())
(DTypeSig true "make" (TyFun (TyCon "Int") (TyCon "MutBytes")))
(DFunDef false "make" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "MutBytes.make: negative length"))) (EApp (EVar "MutBytes") (EApp (EVar "byteBlockMake") (EVar "n")))))
(DTypeSig true "length" (TyFun (TyCon "MutBytes") (TyCon "Int")))
(DFunDef false "length" ((PCon "MutBytes" (PVar "bb"))) (EApp (EVar "byteBlockLength") (EVar "bb")))
(DTypeSig true "get" (TyFun (TyCon "Int") (TyFun (TyCon "MutBytes") (TyApp (TyCon "Option") (TyCon "U8")))))
(DFunDef false "get" ((PVar "i") (PCon "MutBytes" (PVar "bb"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bb")))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "u8Truncate") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bb"))))))
(DImpl true "Index" ((TyCon "MutBytes") (TyCon "Int") (TyCon "U8")) () ((im "index" ((PCon "MutBytes" (PVar "bb")) (PVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bb")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EVar "u8Truncate") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bb")))))))
(DTypeSig true "setInPlace" (TyFun (TyCon "Int") (TyFun (TyCon "U8") (TyFun (TyCon "MutBytes") (TyCon "Unit")))))
(DFunDef false "setInPlace" ((PVar "i") (PVar "v") (PCon "MutBytes" (PVar "bb"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bb")))) (EApp (EVar "panic") (ELit (LString "MutBytes.setInPlace: index out of bounds"))) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "i")) (EApp (EVar "u8ToInt") (EVar "v"))) (EVar "bb"))))
(DTypeSig true "fillInPlace" (TyFun (TyCon "U8") (TyFun (TyCon "MutBytes") (TyCon "Unit"))))
(DFunDef false "fillInPlace" ((PVar "v") (PCon "MutBytes" (PVar "bb"))) (EApp (EApp (EApp (EApp (EVar "fillFrom") (EApp (EVar "u8ToInt") (EVar "v"))) (EVar "bb")) (ELit (LInt 0))) (EApp (EVar "byteBlockLength") (EVar "bb"))))
(DTypeSig false "fillFrom" (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "fillFrom" ((PVar "v") (PVar "bb") (PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "i")) (EVar "v")) (EVar "bb"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fillFrom") (EVar "v")) (EVar "bb")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "blitInPlace" (TyFun (TyCon "MutBytes") (TyFun (TyCon "Int") (TyFun (TyCon "MutBytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "blitInPlace" ((PCon "MutBytes" (PVar "sb")) (PVar "srcOff") (PCon "MutBytes" (PVar "db")) (PVar "dstOff") (PVar "len")) (EIf (EBinOp "<" (EVar "len") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: negative length"))) (EIf (EBinOp "<" (EVar "srcOff") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: negative srcOff"))) (EIf (EBinOp "<" (EVar "dstOff") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: negative dstOff"))) (EIf (EBinOp ">" (EVar "len") (EBinOp "-" (EApp (EVar "byteBlockLength") (EVar "sb")) (EVar "srcOff"))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: source out of bounds"))) (EIf (EBinOp ">" (EVar "len") (EBinOp "-" (EApp (EVar "byteBlockLength") (EVar "db")) (EVar "dstOff"))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: destination out of bounds"))) (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EVar "sb")) (EVar "srcOff")) (EVar "db")) (EVar "dstOff")) (EVar "len"))))))))
(DTypeSig true "freeze" (TyFun (TyCon "MutBytes") (TyCon "Bytes")))
(DFunDef false "freeze" ((PCon "MutBytes" (PVar "bb"))) (EApp (EVar "B.adoptByteBlockUnsafe") (EApp (EApp (EVar "byteBlockCopyUnsafe") (EApp (EVar "byteBlockLength") (EVar "bb"))) (EVar "bb"))))
(DTypeSig true "thaw" (TyFun (TyCon "Bytes") (TyCon "MutBytes")))
(DFunDef false "thaw" ((PVar "b")) (EBlock (DoLet false false (PVar "bb") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "b"))) (DoExpr (EApp (EVar "MutBytes") (EApp (EApp (EVar "byteBlockCopyUnsafe") (EApp (EVar "byteBlockLength") (EVar "bb"))) (EVar "bb"))))))
(DTypeSig true "adoptByteBlockUnsafe" (TyFun (TyCon "ByteBlock") (TyCon "MutBytes")))
(DFunDef false "adoptByteBlockUnsafe" ((PVar "bb")) (EApp (EVar "MutBytes") (EVar "bb")))
(DTypeSig true "lendByteBlockUnsafe" (TyFun (TyCon "MutBytes") (TyCon "ByteBlock")))
(DFunDef false "lendByteBlockUnsafe" ((PCon "MutBytes" (PVar "bb"))) (EVar "bb"))
(DImpl true "Debug" ((TyCon "MutBytes")) () ((im "debug" ((PCon "MutBytes" (PVar "bb"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Mut")) (EApp (EVar "$core.display") (EApp (EVar "debug") (EApp (EVar "B.adoptByteBlockUnsafe") (EVar "bb"))))) (ELit (LString ""))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("core") ((mem "Debug" false) (mem "Index" false) (mem "Option" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "encodeUtf8" false) (mem "toArray" false))))
(DUse false (UseAlias ("u8") "U8"))
(DNewtype true "MutBytes" () "MutBytes" (TyCon "ByteBlock") ())
(DTypeSig true "make" (TyFun (TyCon "Int") (TyCon "MutBytes")))
(DFunDef false "make" ((PVar "n")) (EIf (EBinOp "<" (EVar "n") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "MutBytes.make: negative length"))) (EApp (EVar "MutBytes") (EApp (EVar "byteBlockMake") (EVar "n")))))
(DTypeSig true "length#shadow" (TyFun (TyCon "MutBytes") (TyCon "Int")))
(DFunDef false "length#shadow" ((PCon "MutBytes" (PVar "bb"))) (EApp (EVar "byteBlockLength") (EVar "bb")))
(DTypeSig true "get" (TyFun (TyCon "Int") (TyFun (TyCon "MutBytes") (TyApp (TyCon "Option") (TyCon "U8")))))
(DFunDef false "get" ((PVar "i") (PCon "MutBytes" (PVar "bb"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bb")))) (EVar "None") (EApp (EVar "Some") (EApp (EVar "u8Truncate") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bb"))))))
(DImpl true "Index" ((TyCon "MutBytes") (TyCon "Int") (TyCon "U8")) () ((im "index" ((PCon "MutBytes" (PVar "bb")) (PVar "i")) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bb")))) (EApp (EVar "indexErrorAt") (EVar "i")) (EApp (EVar "u8Truncate") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bb")))))))
(DTypeSig true "setInPlace" (TyFun (TyCon "Int") (TyFun (TyCon "U8") (TyFun (TyCon "MutBytes") (TyCon "Unit")))))
(DFunDef false "setInPlace" ((PVar "i") (PVar "v") (PCon "MutBytes" (PVar "bb"))) (EIf (EBinOp "||" (EBinOp "<" (EVar "i") (ELit (LInt 0))) (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "bb")))) (EApp (EVar "panic") (ELit (LString "MutBytes.setInPlace: index out of bounds"))) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "i")) (EApp (EVar "u8ToInt") (EVar "v"))) (EVar "bb"))))
(DTypeSig true "fillInPlace" (TyFun (TyCon "U8") (TyFun (TyCon "MutBytes") (TyCon "Unit"))))
(DFunDef false "fillInPlace" ((PVar "v") (PCon "MutBytes" (PVar "bb"))) (EApp (EApp (EApp (EApp (EVar "fillFrom") (EApp (EVar "u8ToInt") (EVar "v"))) (EVar "bb")) (ELit (LInt 0))) (EApp (EVar "byteBlockLength") (EVar "bb"))))
(DTypeSig false "fillFrom" (TyFun (TyCon "Int") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "fillFrom" ((PVar "v") (PVar "bb") (PVar "i") (PVar "n")) (EIf (EBinOp ">=" (EVar "i") (EVar "n")) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "i")) (EVar "v")) (EVar "bb"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fillFrom") (EVar "v")) (EVar "bb")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EVar "n")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "blitInPlace" (TyFun (TyCon "MutBytes") (TyFun (TyCon "Int") (TyFun (TyCon "MutBytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "blitInPlace" ((PCon "MutBytes" (PVar "sb")) (PVar "srcOff") (PCon "MutBytes" (PVar "db")) (PVar "dstOff") (PVar "len")) (EIf (EBinOp "<" (EVar "len") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: negative length"))) (EIf (EBinOp "<" (EVar "srcOff") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: negative srcOff"))) (EIf (EBinOp "<" (EVar "dstOff") (ELit (LInt 0))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: negative dstOff"))) (EIf (EBinOp ">" (EVar "len") (EBinOp "-" (EApp (EVar "byteBlockLength") (EVar "sb")) (EVar "srcOff"))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: source out of bounds"))) (EIf (EBinOp ">" (EVar "len") (EBinOp "-" (EApp (EVar "byteBlockLength") (EVar "db")) (EVar "dstOff"))) (EApp (EVar "panic") (ELit (LString "MutBytes.blitInPlace: destination out of bounds"))) (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EVar "sb")) (EVar "srcOff")) (EVar "db")) (EVar "dstOff")) (EVar "len"))))))))
(DTypeSig true "freeze" (TyFun (TyCon "MutBytes") (TyCon "Bytes")))
(DFunDef false "freeze" ((PCon "MutBytes" (PVar "bb"))) (EApp (EVar "B.adoptByteBlockUnsafe") (EApp (EApp (EVar "byteBlockCopyUnsafe") (EApp (EVar "byteBlockLength") (EVar "bb"))) (EVar "bb"))))
(DTypeSig true "thaw" (TyFun (TyCon "Bytes") (TyCon "MutBytes")))
(DFunDef false "thaw" ((PVar "b")) (EBlock (DoLet false false (PVar "bb") (EApp (EVar "B.lendByteBlockUnsafe") (EVar "b"))) (DoExpr (EApp (EVar "MutBytes") (EApp (EApp (EVar "byteBlockCopyUnsafe") (EApp (EVar "byteBlockLength") (EVar "bb"))) (EVar "bb"))))))
(DTypeSig true "adoptByteBlockUnsafe" (TyFun (TyCon "ByteBlock") (TyCon "MutBytes")))
(DFunDef false "adoptByteBlockUnsafe" ((PVar "bb")) (EApp (EVar "MutBytes") (EVar "bb")))
(DTypeSig true "lendByteBlockUnsafe" (TyFun (TyCon "MutBytes") (TyCon "ByteBlock")))
(DFunDef false "lendByteBlockUnsafe" ((PCon "MutBytes" (PVar "bb"))) (EVar "bb"))
(DImpl true "Debug" ((TyCon "MutBytes")) () ((im "debug" ((PCon "MutBytes" (PVar "bb"))) (EBinOp "++" (EBinOp "++" (ELit (LString "Mut")) (EApp (EVar "$core.display") (EApp (EMethodRef "debug") (EApp (EVar "B.adoptByteBlockUnsafe") (EVar "bb"))))) (ELit (LString ""))))))
