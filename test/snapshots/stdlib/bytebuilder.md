# META
source_lines=544
stages=DESUGAR,MARK
# SOURCE
{- | A buffer for building byte arrays.

   A `Builder` collects bytes in emission order. Create one with
   `newBuilder`, append with the emit functions, and take the result with
   `buildArray` or `buildBytes`. Each emit function writes the byte order
   that `byteparser`'s matching reader expects, so a value written here and
   read there comes back unchanged. -}

-- Representation: `Builder backing len` where `!backing` is a packed
-- `ByteBlock` (its `byteBlockLength` is the capacity) and `!len` is the
-- number of bytes emitted so far (`0 <= len <= capacity`).  Both are `Ref`s,
-- mutated in place.  This is `vector.Vector`'s growth shape with a byte block
-- standing in for the element array, so a byte costs a byte rather than a
-- boxed machine word.  Bytes `[len, capacity)` are scratch, never read; they
-- hold whatever a previous grow left there.  `buildArray` and `buildBytes` copy
-- exactly `[0, len)`, in emission order, with no reverse pass.

import array.{reverse as arrayReverse}
import byteparser.{
  runByteParser, beUint, beSint, leUint, leSint, takeBytes, beU16, beU32, beU64,
  leU16, leU32, leU64
}
import bytes.{
  Bytes, fromArrayAssumeByteDomain, fromByteBlockPrefix, lendByteBlockUnsafe,
  encodeUtf8, toArray
}
import mut_bytes as MB
import mut_bytes.{MutBytes}
import u8 as U8
import u16 as U16
import u32 as U32
import u64 as U64

-- # The builder

-- | A byte buffer. Build one with `newBuilder`.
export data Builder = Builder (Ref ByteBlock) (Ref Int)

-- | A new, empty builder. The backing block grows on the first emit.
export
newBuilder : Unit -> Builder
newBuilder _ = Builder (Ref (byteBlockMake 0)) (Ref 0)

-- | The bytes emitted so far, as an array.
export
buildArray : Builder -> Array Int
buildArray (Builder backing len) =
  let bb = !backing
  arrayMakeWith !len (i => byteBlockGetUnsafe i bb)

{- | The bytes emitted so far, as a `Bytes`.

   The packed counterpart of `buildArray`: the same bytes in the same order,
   one byte each rather than one boxed machine word each. The result is a
   copy, so emitting more afterwards does not reach it.

   > let buf = newBuilder () in let _ = emitBytes (fromArrayAssumeByteDomain [|0, 128, 255|]) buf in debug (buildBytes buf)
   "Bytes \"0080ff\"" -}
export
buildBytes : Builder -> Bytes
buildBytes (Builder backing len) = fromByteBlockPrefix !len !backing

-- > let buf = newBuilder () in let _ = emitU32BE 0x01020304 buf in debug (buildBytes buf) /= debug (buildArray buf)
-- True

-- # Emitting

-- | Appends one byte.
export
emitU8 : U8 -> Builder -> Unit
emitU8 v (Builder backing len) =
  let b = U8.toInt v
  if !len < byteBlockLength !backing then
    byteBlockSetUnsafe !len b !backing
    len := !len + 1
  else
    -- Capacity doubles, so the blit cost amortizes to O(1) per byte, exactly
    -- as `vector.pushInPlace`'s does.
    let oldBlock = !backing
    let oldLen = !len
    let newCap = if oldLen == 0 then 1 else oldLen * 2
    let newBlock = byteBlockMake newCap
    byteBlockBlit oldBlock 0 newBlock 0 oldLen
    byteBlockSetUnsafe oldLen b newBlock
    backing := newBlock
    len := oldLen + 1

-- Appends the low 8 bits of `v`. The multi-byte emitters split an `Int` into
-- its bytes with it; the bits above the width they write are dropped.
emitLowByte : Int -> Builder -> Unit
emitLowByte v buf = emitU8 (U8.truncate v) buf

-- The smallest doubling of `cap` that is at least `needed`, starting from 1
-- when `cap` is 0.  `emitU8` only ever needs one `* 2` step because it adds
-- one byte at a time; `emitBytes` can jump several capacity classes in a
-- single call, so this loops the same way `emitU8`'s own doubling would if it
-- had to.  It is `vector.growTo`'s arithmetic, on a byte block's capacity
-- rather than an array's, and not shared with it: that one is module-private,
-- and importing `vector` here would put `Vector` and its instances into
-- dispatch scope for every module that imports this one, none of which holds
-- a vector.
growTo : Int -> Int -> Int
-- lint-disable-next-line rule-duplicate-body
growTo cap needed =
  if cap >= needed then cap else growTo (if cap == 0 then 1 else cap * 2) needed

{- | Appends every byte of `src`, in order.

   The backing block grows at most once per call, so appending `n` bytes
   costs `O(n)` whatever the builder's current capacity.

   > let buf = newBuilder () in let _ = emitBytes (encodeUtf8 "hi") buf in let _ = emitBytes (encodeUtf8 "!") buf in debug (buildBytes buf)
   "Bytes \"686921\""
   > let buf = newBuilder () in let _ = emitBytes (encodeUtf8 "") buf in debug (buildBytes buf)
   "Bytes \"\"" -}
export
emitBytes : Bytes -> Builder -> Unit
emitBytes src (Builder backing len) =
  let srcBlock = lendByteBlockUnsafe src
  let n = byteBlockLength srcBlock
  let needed = !len + n
  let () =
    if needed > byteBlockLength !backing then
      let newBlock = byteBlockMake (growTo (byteBlockLength !backing) needed)
      byteBlockBlit !backing 0 newBlock 0 !len
      backing := newBlock
  let () = byteBlockBlit srcBlock 0 !backing !len n
  len := needed

{- | The builder's backing block, and the number of bytes emitted so far,
   without copying.

   The block is the builder's own, so it may be longer than the count, and
   bytes at or past the count are unwritten scratch. A later emit writes
   into that block or replaces it, so read the counted bytes before emitting
   again. It is a `MutBytes` rather than a `Bytes` because it changes under
   the builder: it cannot be compared, hashed or kept as a value.
   `buildBytes` is the copying form.

   > let buf = newBuilder () in let _ = emitBytes (encodeUtf8 "hey") buf in let (_, n) = builderParts buf in n
   3 -}
export
builderParts : Builder -> (MutBytes, Int)
builderParts (Builder backing len) = (MB.adoptByteBlockUnsafe !backing, !len)

-- | Appends a `U16` as two bytes, most significant byte first. The inverse
-- of `byteparser.beU16`.
export
emitU16BE : U16 -> Builder -> Unit
emitU16BE v buf =
  let n = U16.toInt v
  emitLowByte (shiftRight n 8) buf
  emitLowByte n buf

-- | Appends a three-byte unsigned integer, most significant byte first.
-- The inverse of `beUint 3`.
export
emitU24BE : Int -> Builder -> Unit
emitU24BE v buf =
  emitLowByte (shiftRight v 16) buf
  emitLowByte (shiftRight v 8) buf
  emitLowByte v buf

-- | Appends a `U32` as four bytes, most significant byte first. The inverse
-- of `byteparser.beU32`.
export
emitU32BE : U32 -> Builder -> Unit
emitU32BE v buf =
  let n = U32.toInt v
  emitLowByte (shiftRight n 24) buf
  emitLowByte (shiftRight n 16) buf
  emitLowByte (shiftRight n 8) buf
  emitLowByte n buf

-- | Appends a `U64` as eight bytes, most significant byte first. The inverse
-- of `byteparser.beU64`.
export
emitU64BE : U64 -> Builder -> Unit
emitU64BE v buf =
  emitU32BE (U32.truncateU64 (U64.shiftRight v 32)) buf
  emitU32BE (U32.truncateU64 v) buf

{- | Appends a `U64` as an unsigned LEB128 varint: seven bits per byte, least
   significant group first, with `0x80` set on every byte but the last. The
   encoding is the shortest one, one to ten bytes, and every `U64` has one.
   The inverse of `byteparser.uvarint`.

   > let buf = newBuilder () in let _ = emitUvarint 300 buf in debug (buildBytes buf)
   "Bytes \"ac02\""
   > let buf = newBuilder () in let _ = emitUvarint 0 buf in debug (buildBytes buf)
   "Bytes \"00\"" -}
export
emitUvarint : U64 -> Builder -> Unit
emitUvarint v buf
  | v < 128 = emitU8 (U8.truncateU64 v) buf
  | otherwise =
    emitU8 (U8.truncateU64 (U64.bitOr (U64.bitAnd v 127) 128)) buf
    emitUvarint (U64.shiftRight v 7) buf

-- | Appends a `U16` as two bytes, least significant byte first. The inverse
-- of `byteparser.leU16`.
export
emitU16LE : U16 -> Builder -> Unit
emitU16LE v buf =
  let n = U16.toInt v
  emitLowByte n buf
  emitLowByte (shiftRight n 8) buf

-- | Appends a three-byte unsigned integer, least significant byte first.
-- The inverse of `leUint 3`.
export
emitU24LE : Int -> Builder -> Unit
emitU24LE v buf =
  emitLowByte v buf
  emitLowByte (shiftRight v 8) buf
  emitLowByte (shiftRight v 16) buf

-- | Appends a `U32` as four bytes, least significant byte first. The inverse
-- of `byteparser.leU32`.
export
emitU32LE : U32 -> Builder -> Unit
emitU32LE v buf =
  let n = U32.toInt v
  emitLowByte n buf
  emitLowByte (shiftRight n 8) buf
  emitLowByte (shiftRight n 16) buf
  emitLowByte (shiftRight n 24) buf

-- | Appends a `U64` as eight bytes, least significant byte first. The inverse
-- of `byteparser.leU64`.
export
emitU64LE : U64 -> Builder -> Unit
emitU64LE v buf =
  emitU32LE (U32.truncateU64 v) buf
  emitU32LE (U32.truncateU64 (U64.shiftRight v 32)) buf

-- `beSint n` reads `n` bytes as unsigned, then if the value >= 2^(8n-1)
-- (sign bit set) subtracts 2^(8n) to get the negative.  Inverse: for v >= 0,
-- emit as unsigned; for v < 0, emit (v + 2^(8*nbytes)) as unsigned.  This is
-- the standard two's-complement encoding.

-- | Appends a signed integer as `nbytes` bytes in two's complement, most
-- significant byte first. The inverse of `beSint nbytes`.
export
emitBeSint : Int -> Int -> Builder -> Unit
emitBeSint nbytes v buf
  | nbytes >= 8 =
    emitSignFill (nbytes - 8) v buf
    emitU64BE (U64.truncate v) buf
  | otherwise =
    let unsigned = if v >= 0 then v else v + shiftLeft 1 (8 * nbytes)
    emitBeUint nbytes unsigned buf

-- At eight bytes or more, 2^(8n) no longer fits `Int`: the low eight bytes are
-- the value's 64-bit two's-complement pattern (`U64.truncate`), and every byte
-- above them repeats the sign.
emitSignFill : Int -> Int -> Builder -> Unit
emitSignFill n0 v buf = go n0
  where
    go n =
      if n <= 0 then
        ()
      else
        emitLowByte (if v < 0 then 255 else 0) buf
        go (n - 1)

-- | Appends a non-negative integer as `nbytes` bytes, most significant
-- byte first. The inverse of `beUint nbytes`.
export
emitBeUint : Int -> Int -> Builder -> Unit
emitBeUint 0 _ _ = ()
emitBeUint n v buf =
  emitBeUint (n - 1) (shiftRight v 8) buf
  emitLowByte v buf

-- | Appends a signed integer as `nbytes` bytes in two's complement, least
-- significant byte first. The inverse of `leSint nbytes`.
export
emitLeSint : Int -> Int -> Builder -> Unit
emitLeSint nbytes v buf
  | nbytes >= 8 =
    emitU64LE (U64.truncate v) buf
    emitSignFill (nbytes - 8) v buf
  | otherwise =
    let unsigned = if v >= 0 then v else v + shiftLeft 1 (8 * nbytes)
    emitLeUint nbytes unsigned buf

-- | Appends a non-negative integer as `nbytes` bytes, least significant
-- byte first. The inverse of `leUint nbytes`.
export
emitLeUint : Int -> Int -> Builder -> Unit
emitLeUint 0 _ _ = ()
emitLeUint n v buf =
  emitLowByte v buf
  emitLeUint (n - 1) (shiftRight v 8) buf

-- ---------------------------------------------------------------------------
-- Doctest helpers
-- ---------------------------------------------------------------------------

-- Build bytes by running an emit action on a fresh builder and return the
-- resulting `Bytes`.  Used in round-trip doctests below.
build1 : (Builder -> Unit) -> Bytes
build1 f =
  let buf = newBuilder ()
  f buf
  buildBytes buf

-- ---------------------------------------------------------------------------
-- Doctests — round-trip: emit → buildBytes → runByteParser decoder == value
-- ---------------------------------------------------------------------------

-- emitU8 ↔ beUint 1
-- > runByteParser (beUint 1) (build1 (emitU8 0))
-- Ok 0
-- > runByteParser (beUint 1) (build1 (emitU8 255))
-- Ok 255
-- > runByteParser (beUint 1) (build1 (emitU8 127))
-- Ok 127

-- emitU16BE ↔ beU16
-- > runByteParser beU16 (build1 (emitU16BE 0))
-- Ok 0
-- > runByteParser beU16 (build1 (emitU16BE 256))
-- Ok 256
-- > runByteParser beU16 (build1 (emitU16BE 65535))
-- Ok 65535
-- > runByteParser beU16 (build1 (emitU16BE 258))
-- Ok 258

-- emitU24BE ↔ beUint 3
-- > runByteParser (beUint 3) (build1 (emitU24BE 0))
-- Ok 0
-- > runByteParser (beUint 3) (build1 (emitU24BE 16777215))
-- Ok 16777215
-- > runByteParser (beUint 3) (build1 (emitU24BE 65536))
-- Ok 65536

-- emitU32BE ↔ beU32
-- > runByteParser beU32 (build1 (emitU32BE 0))
-- Ok 0
-- > runByteParser beU32 (build1 (emitU32BE 4294967295))
-- Ok 4294967295
-- > runByteParser beU32 (build1 (emitU32BE 1048576))
-- Ok 1048576

-- emitU16LE ↔ leU16
-- > runByteParser leU16 (build1 (emitU16LE 0))
-- Ok 0
-- > runByteParser leU16 (build1 (emitU16LE 256))
-- Ok 256
-- > runByteParser leU16 (build1 (emitU16LE 65535))
-- Ok 65535
-- > runByteParser leU16 (build1 (emitU16LE 258))
-- Ok 258

-- emitU24LE ↔ leUint 3
-- > runByteParser (leUint 3) (build1 (emitU24LE 0))
-- Ok 0
-- > runByteParser (leUint 3) (build1 (emitU24LE 16777215))
-- Ok 16777215
-- > runByteParser (leUint 3) (build1 (emitU24LE 65536))
-- Ok 65536

-- emitU32LE ↔ leU32
-- > runByteParser leU32 (build1 (emitU32LE 0))
-- Ok 0
-- > runByteParser leU32 (build1 (emitU32LE 4294967295))
-- Ok 4294967295
-- > runByteParser leU32 (build1 (emitU32LE 1048576))
-- Ok 1048576

-- LE emits the reverse byte sequence of the matching BE emit:
-- emitU16LE 0x0102 -> [2, 1]; emitU16BE 0x0102 -> [1, 2].
-- > runByteParser (takeBytes 2) (build1 (emitU16LE 0x0102))
-- Ok (Bytes "0201")
-- > runByteParser (takeBytes 2) (build1 (emitU16BE 0x0102))
-- Ok (Bytes "0102")
-- > runByteParser (takeBytes 4) (build1 (emitU32LE 0x01020304))
-- Ok (Bytes "04030201")
-- > runByteParser (takeBytes 4) (build1 (emitU32BE 0x01020304))
-- Ok (Bytes "01020304")
-- > runByteParser (takeBytes 8) (build1 (emitU64LE 0x0102030405060708))
-- Ok (Bytes "0807060504030201")
-- > runByteParser (takeBytes 8) (build1 (emitU64BE 0x0102030405060708))
-- Ok (Bytes "0102030405060708")

-- emitU64BE ↔ beU64 and emitU64LE ↔ leU64, at values above `Int`'s range
-- > runByteParser beU64 (build1 (emitU64BE 0x9E3779B97F4A7C15))
-- Ok 11400714819323198485
-- > runByteParser leU64 (build1 (emitU64LE 0xFFFFFFFFFFFFFFFF))
-- Ok 18446744073709551615
-- > runByteParser leU64 (build1 (emitU64LE 0x8000000000000001))
-- Ok 9223372036854775809

-- emitBytes ↔ takeBytes
-- > runByteParser (takeBytes 3) (build1 (emitBytes (fromArrayAssumeByteDomain [|10, 20, 30|])))
-- Ok (Bytes "0a141e")
-- > runByteParser (takeBytes 0) (build1 (emitBytes (fromArrayAssumeByteDomain [||])))
-- Ok (Bytes "")
-- > runByteParser (takeBytes 4) (build1 (emitBytes (fromArrayAssumeByteDomain [|0, 128, 255, 1|])))
-- Ok (Bytes "0080ff01")

-- emitBeSint ↔ beSint  (1-byte)
-- > runByteParser (beSint 1) (build1 (emitBeSint 1 127))
-- Ok 127
-- > runByteParser (beSint 1) (build1 (emitBeSint 1 (-1)))
-- Ok (-1)
-- > runByteParser (beSint 1) (build1 (emitBeSint 1 (-128)))
-- Ok (-128)
-- > runByteParser (beSint 1) (build1 (emitBeSint 1 0))
-- Ok 0

-- emitBeSint ↔ beSint  (2-byte)
-- > runByteParser (beSint 2) (build1 (emitBeSint 2 32767))
-- Ok 32767
-- > runByteParser (beSint 2) (build1 (emitBeSint 2 (-32768)))
-- Ok (-32768)
-- > runByteParser (beSint 2) (build1 (emitBeSint 2 (-1)))
-- Ok (-1)

-- emitBeSint ↔ beSint  (8-byte, the Int bounds) and emitLeSint ↔ leSint (9-byte)
-- > runByteParser (beSint 8) (build1 (emitBeSint 8 (-4611686018427387904)))
-- Ok (-4611686018427387904)
-- > runByteParser (beSint 8) (build1 (emitBeSint 8 (-1)))
-- Ok (-1)
-- > runByteParser (beSint 8) (build1 (emitBeSint 8 4611686018427387903))
-- Ok 4611686018427387903
-- > runByteParser (leSint 9) (build1 (emitLeSint 9 (-2)))
-- Ok (-2)

-- emitBeSint ↔ beSint  (4-byte)
-- > runByteParser (beSint 4) (build1 (emitBeSint 4 2147483647))
-- Ok 2147483647
-- > runByteParser (beSint 4) (build1 (emitBeSint 4 (-2147483648)))
-- Ok (-2147483648)
-- > runByteParser (beSint 4) (build1 (emitBeSint 4 (-1)))
-- Ok (-1)

-- emitBeUint ↔ beUint  (variable-width unsigned)
-- > runByteParser (beUint 1) (build1 (emitBeUint 1 0))
-- Ok 0
-- > runByteParser (beUint 1) (build1 (emitBeUint 1 255))
-- Ok 255
-- > runByteParser (beUint 2) (build1 (emitBeUint 2 256))
-- Ok 256
-- > runByteParser (beUint 3) (build1 (emitBeUint 3 65536))
-- Ok 65536
-- > runByteParser (beUint 4) (build1 (emitBeUint 4 4294967295))
-- Ok 4294967295

-- emitLeSint ↔ leSint  (1-byte)
-- > runByteParser (leSint 1) (build1 (emitLeSint 1 127))
-- Ok 127
-- > runByteParser (leSint 1) (build1 (emitLeSint 1 (-1)))
-- Ok (-1)
-- > runByteParser (leSint 1) (build1 (emitLeSint 1 (-128)))
-- Ok (-128)
-- > runByteParser (leSint 1) (build1 (emitLeSint 1 0))
-- Ok 0

-- emitLeSint ↔ leSint  (2-byte)
-- > runByteParser (leSint 2) (build1 (emitLeSint 2 32767))
-- Ok 32767
-- > runByteParser (leSint 2) (build1 (emitLeSint 2 (-32768)))
-- Ok (-32768)
-- > runByteParser (leSint 2) (build1 (emitLeSint 2 (-1)))
-- Ok (-1)

-- emitLeSint ↔ leSint  (4-byte)
-- > runByteParser (leSint 4) (build1 (emitLeSint 4 2147483647))
-- Ok 2147483647
-- > runByteParser (leSint 4) (build1 (emitLeSint 4 (-2147483648)))
-- Ok (-2147483648)
-- > runByteParser (leSint 4) (build1 (emitLeSint 4 (-1)))
-- Ok (-1)

-- emitLeUint ↔ leUint  (variable-width unsigned)
-- > runByteParser (leUint 1) (build1 (emitLeUint 1 0))
-- Ok 0
-- > runByteParser (leUint 1) (build1 (emitLeUint 1 255))
-- Ok 255
-- > runByteParser (leUint 2) (build1 (emitLeUint 2 256))
-- Ok 256
-- > runByteParser (leUint 3) (build1 (emitLeUint 3 65536))
-- Ok 65536
-- > runByteParser (leUint 4) (build1 (emitLeUint 4 4294967295))
-- Ok 4294967295

-- ---------------------------------------------------------------------------
-- Cross round-trip props — LE emit/parse agree with each other and with BE
-- ---------------------------------------------------------------------------
--
-- Values are kept in-width (0..65535 for 16-bit, signed range for the signed
-- prop) to avoid masking surprises from out-of-range inputs.

-- emitU16LE → leU16 recovers the original value.
prop "emitU16LE/leU16 round-trip" (v : Int) =
  let w = U16.truncate v
  match runByteParser leU16 (build1 (emitU16LE w))
    Ok got => got == w
    Err _ => False

-- emitU32LE → leU32 recovers the original value.
prop "emitU32LE/leU32 round-trip" (v : Int) =
  let w = U32.truncate v
  match runByteParser leU32 (build1 (emitU32LE w))
    Ok got => got == w
    Err _ => False

-- emitU64LE → leU64 and emitU64BE → beU64 recover the original value, which
-- spans all 64 bits: `v` and a shifted copy of it fill both halves.
prop "emitU64LE/leU64 round-trip" (v : Int) =
  let w = U64.bitXor (U64.truncate v) (U64.shiftLeft (U64.truncate v) 33)
  match runByteParser leU64 (build1 (emitU64LE w))
    Ok got => got == w
    Err _ => False

prop "emitU64BE/beU64 round-trip" (v : Int) =
  let w = U64.bitXor (U64.truncate v) (U64.shiftLeft (U64.truncate v) 33)
  match runByteParser beU64 (build1 (emitU64BE w))
    Ok got => got == w
    Err _ => False

-- emitLeSint 2 → leSint 2 recovers a value clamped to the 16-bit signed
-- two's-complement range.
prop "emitLeSint 2/leSint 2 round-trip" (v : Int) =
  let w = bitAnd v 65535 - 32768
  match runByteParser (leSint 2) (build1 (emitLeSint 2 w))
    Ok got => got == w
    Err _ => False

-- BE emit followed by byte-reversal then LE parse agrees with a direct BE
-- parse of the same bytes, i.e. reversing a BE encoding and reading it LE
-- reproduces the original value (16-bit width).
prop "emitU16BE reversed bytes, leU16 agrees with beU16" (v : Int) =
  let w = U16.truncate v
  match runByteParser (takeBytes 2) (build1 (emitU16BE w))
    Err _ => False
    Ok bytes =>
      let reversed = fromArrayAssumeByteDomain (arrayReverse (toArray bytes))
      match runByteParser leU16 reversed
        Ok got => got == w
        Err _ => False
# DESUGAR
(DUse false (UseGroup ("array") ((mem "reverse" false "arrayReverse"))))
(DUse false (UseGroup ("byteparser") ((mem "runByteParser" false) (mem "beUint" false) (mem "beSint" false) (mem "leUint" false) (mem "leSint" false) (mem "takeBytes" false) (mem "beU16" false) (mem "beU32" false) (mem "beU64" false) (mem "leU16" false) (mem "leU32" false) (mem "leU64" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromByteBlockPrefix" false) (mem "lendByteBlockUnsafe" false) (mem "encodeUtf8" false) (mem "toArray" false))))
(DUse false (UseAlias ("mut_bytes") "MB"))
(DUse false (UseGroup ("mut_bytes") ((mem "MutBytes" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DUse false (UseAlias ("u32") "U32"))
(DUse false (UseAlias ("u64") "U64"))
(DData Abstract "Builder" () ((variant "Builder" (ConPos (TyApp (TyCon "Ref") (TyCon "ByteBlock")) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig true "newBuilder" (TyFun (TyCon "Unit") (TyCon "Builder")))
(DFunDef false "newBuilder" (PWild) (EApp (EApp (EVar "Builder") (EApp (EVar "Ref") (EApp (EVar "byteBlockMake") (ELit (LInt 0))))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "buildArray" (TyFun (TyCon "Builder") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "buildArray" ((PCon "Builder" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "bb") (EUnOp "!" (EVar "backing"))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EUnOp "!" (EVar "len"))) (ELam ((PVar "i")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bb")))))))
(DTypeSig true "buildBytes" (TyFun (TyCon "Builder") (TyCon "Bytes")))
(DFunDef false "buildBytes" ((PCon "Builder" (PVar "backing") (PVar "len"))) (EApp (EApp (EVar "fromByteBlockPrefix") (EUnOp "!" (EVar "len"))) (EUnOp "!" (EVar "backing"))))
(DTypeSig true "emitU8" (TyFun (TyCon "U8") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU8" ((PVar "v") (PCon "Builder" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "U8.toInt") (EVar "v"))) (DoExpr (EIf (EBinOp "<" (EUnOp "!" (EVar "len")) (EApp (EVar "byteBlockLength") (EUnOp "!" (EVar "backing")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EUnOp "!" (EVar "len"))) (EVar "b")) (EUnOp "!" (EVar "backing")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "+" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))))) (EBlock (DoLet false false (PVar "oldBlock") (EUnOp "!" (EVar "backing"))) (DoLet false false (PVar "oldLen") (EUnOp "!" (EVar "len"))) (DoLet false false (PVar "newCap") (EIf (EBinOp "==" (EVar "oldLen") (ELit (LInt 0))) (ELit (LInt 1)) (EBinOp "*" (EVar "oldLen") (ELit (LInt 2))))) (DoLet false false (PVar "newBlock") (EApp (EVar "byteBlockMake") (EVar "newCap"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EVar "oldBlock")) (ELit (LInt 0))) (EVar "newBlock")) (ELit (LInt 0))) (EVar "oldLen"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "oldLen")) (EVar "b")) (EVar "newBlock"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "newBlock"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "+" (EVar "oldLen") (ELit (LInt 1))))))))))
(DTypeSig false "emitLowByte" (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitLowByte" ((PVar "v") (PVar "buf")) (EApp (EApp (EVar "emitU8") (EApp (EVar "U8.truncate") (EVar "v"))) (EVar "buf")))
(DTypeSig false "growTo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "growTo" ((PVar "cap") (PVar "needed")) (EIf (EBinOp ">=" (EVar "cap") (EVar "needed")) (EVar "cap") (EApp (EApp (EVar "growTo") (EIf (EBinOp "==" (EVar "cap") (ELit (LInt 0))) (ELit (LInt 1)) (EBinOp "*" (EVar "cap") (ELit (LInt 2))))) (EVar "needed"))))
(DTypeSig true "emitBytes" (TyFun (TyCon "Bytes") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitBytes" ((PVar "src") (PCon "Builder" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "srcBlock") (EApp (EVar "lendByteBlockUnsafe") (EVar "src"))) (DoLet false false (PVar "n") (EApp (EVar "byteBlockLength") (EVar "srcBlock"))) (DoLet false false (PVar "needed") (EBinOp "+" (EUnOp "!" (EVar "len")) (EVar "n"))) (DoLet false false (PLit LUnit) (EIf (EBinOp ">" (EVar "needed") (EApp (EVar "byteBlockLength") (EUnOp "!" (EVar "backing")))) (EBlock (DoLet false false (PVar "newBlock") (EApp (EVar "byteBlockMake") (EApp (EApp (EVar "growTo") (EApp (EVar "byteBlockLength") (EUnOp "!" (EVar "backing")))) (EVar "needed")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EUnOp "!" (EVar "backing"))) (ELit (LInt 0))) (EVar "newBlock")) (ELit (LInt 0))) (EUnOp "!" (EVar "len")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "newBlock")))) (ELit LUnit))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EVar "srcBlock")) (ELit (LInt 0))) (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len"))) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "needed")))))
(DTypeSig true "builderParts" (TyFun (TyCon "Builder") (TyTuple (TyCon "MutBytes") (TyCon "Int"))))
(DFunDef false "builderParts" ((PCon "Builder" (PVar "backing") (PVar "len"))) (ETuple (EApp (EVar "MB.adoptByteBlockUnsafe") (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len"))))
(DTypeSig true "emitU16BE" (TyFun (TyCon "U16") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU16BE" ((PVar "v") (PVar "buf")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U16.toInt") (EVar "v"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "n")) (EVar "buf")))))
(DTypeSig true "emitU24BE" (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU24BE" ((PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 16)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "v")) (EVar "buf")))))
(DTypeSig true "emitU32BE" (TyFun (TyCon "U32") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU32BE" ((PVar "v") (PVar "buf")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U32.toInt") (EVar "v"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 24)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 16)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "n")) (EVar "buf")))))
(DTypeSig true "emitU64BE" (TyFun (TyCon "U64") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU64BE" ((PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitU32BE") (EApp (EVar "U32.truncateU64") (EApp (EApp (EVar "U64.shiftRight") (EVar "v")) (ELit (LInt 32))))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitU32BE") (EApp (EVar "U32.truncateU64") (EVar "v"))) (EVar "buf")))))
(DTypeSig true "emitUvarint" (TyFun (TyCon "U64") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitUvarint" ((PVar "v") (PVar "buf")) (EIf (EBinOp "<" (EVar "v") (ELit (LInt 128))) (EApp (EApp (EVar "emitU8") (EApp (EVar "U8.truncateU64") (EVar "v"))) (EVar "buf")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "emitU8") (EApp (EVar "U8.truncateU64") (EApp (EApp (EVar "U64.bitOr") (EApp (EApp (EVar "U64.bitAnd") (EVar "v")) (ELit (LInt 127)))) (ELit (LInt 128))))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitUvarint") (EApp (EApp (EVar "U64.shiftRight") (EVar "v")) (ELit (LInt 7)))) (EVar "buf")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "emitU16LE" (TyFun (TyCon "U16") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU16LE" ((PVar "v") (PVar "buf")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U16.toInt") (EVar "v"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "n")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 8)))) (EVar "buf")))))
(DTypeSig true "emitU24LE" (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU24LE" ((PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "v")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 16)))) (EVar "buf")))))
(DTypeSig true "emitU32LE" (TyFun (TyCon "U32") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU32LE" ((PVar "v") (PVar "buf")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U32.toInt") (EVar "v"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "n")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 16)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 24)))) (EVar "buf")))))
(DTypeSig true "emitU64LE" (TyFun (TyCon "U64") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU64LE" ((PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitU32LE") (EApp (EVar "U32.truncateU64") (EVar "v"))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitU32LE") (EApp (EVar "U32.truncateU64") (EApp (EApp (EVar "U64.shiftRight") (EVar "v")) (ELit (LInt 32))))) (EVar "buf")))))
(DTypeSig true "emitBeSint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitBeSint" ((PVar "nbytes") (PVar "v") (PVar "buf")) (EIf (EBinOp ">=" (EVar "nbytes") (ELit (LInt 8))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitSignFill") (EBinOp "-" (EVar "nbytes") (ELit (LInt 8)))) (EVar "v")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitU64BE") (EApp (EVar "U64.truncate") (EVar "v"))) (EVar "buf")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "unsigned") (EIf (EBinOp ">=" (EVar "v") (ELit (LInt 0))) (EVar "v") (EBinOp "+" (EVar "v") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 8)) (EVar "nbytes")))))) (DoExpr (EApp (EApp (EApp (EVar "emitBeUint") (EVar "nbytes")) (EVar "unsigned")) (EVar "buf")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "emitSignFill" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitSignFill" ((PVar "n0") (PVar "v") (PVar "buf")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "emitLowByte") (EIf (EBinOp "<" (EVar "v") (ELit (LInt 0))) (ELit (LInt 255)) (ELit (LInt 0)))) (EVar "buf"))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "n0"))))
(DTypeSig true "emitBeUint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitBeUint" ((PLit (LInt 0)) PWild PWild) (ELit LUnit))
(DFunDef false "emitBeUint" ((PVar "n") (PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitBeUint") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "v")) (EVar "buf")))))
(DTypeSig true "emitLeSint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitLeSint" ((PVar "nbytes") (PVar "v") (PVar "buf")) (EIf (EBinOp ">=" (EVar "nbytes") (ELit (LInt 8))) (EBlock (DoExpr (EApp (EApp (EVar "emitU64LE") (EApp (EVar "U64.truncate") (EVar "v"))) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitSignFill") (EBinOp "-" (EVar "nbytes") (ELit (LInt 8)))) (EVar "v")) (EVar "buf")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "unsigned") (EIf (EBinOp ">=" (EVar "v") (ELit (LInt 0))) (EVar "v") (EBinOp "+" (EVar "v") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 8)) (EVar "nbytes")))))) (DoExpr (EApp (EApp (EApp (EVar "emitLeUint") (EVar "nbytes")) (EVar "unsigned")) (EVar "buf")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "emitLeUint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitLeUint" ((PLit (LInt 0)) PWild PWild) (ELit LUnit))
(DFunDef false "emitLeUint" ((PVar "n") (PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "v")) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitLeUint") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 8)))) (EVar "buf")))))
(DTypeSig false "build1" (TyFun (TyFun (TyCon "Builder") (TyCon "Unit")) (TyCon "Bytes")))
(DFunDef false "build1" ((PVar "f")) (EBlock (DoLet false false (PVar "buf") (EApp (EVar "newBuilder") (ELit LUnit))) (DoExpr (EApp (EVar "f") (EVar "buf"))) (DoExpr (EApp (EVar "buildBytes") (EVar "buf")))))
(DProp false "emitU16LE/leU16 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EVar "U16.truncate") (EVar "v"))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "leU16")) (EApp (EVar "build1") (EApp (EVar "emitU16LE") (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitU32LE/leU32 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EVar "U32.truncate") (EVar "v"))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "leU32")) (EApp (EVar "build1") (EApp (EVar "emitU32LE") (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitU64LE/leU64 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "U64.bitXor") (EApp (EVar "U64.truncate") (EVar "v"))) (EApp (EApp (EVar "U64.shiftLeft") (EApp (EVar "U64.truncate") (EVar "v"))) (ELit (LInt 33))))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "leU64")) (EApp (EVar "build1") (EApp (EVar "emitU64LE") (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitU64BE/beU64 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "U64.bitXor") (EApp (EVar "U64.truncate") (EVar "v"))) (EApp (EApp (EVar "U64.shiftLeft") (EApp (EVar "U64.truncate") (EVar "v"))) (ELit (LInt 33))))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "beU64")) (EApp (EVar "build1") (EApp (EVar "emitU64BE") (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitLeSint 2/leSint 2 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EBinOp "-" (EApp (EApp (EVar "bitAnd") (EVar "v")) (ELit (LInt 65535))) (ELit (LInt 32768)))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EApp (EVar "leSint") (ELit (LInt 2)))) (EApp (EVar "build1") (EApp (EApp (EVar "emitLeSint") (ELit (LInt 2))) (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitU16BE reversed bytes, leU16 agrees with beU16" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EVar "U16.truncate") (EVar "v"))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EApp (EVar "takeBytes") (ELit (LInt 2)))) (EApp (EVar "build1") (EApp (EVar "emitU16BE") (EVar "w")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "bytes")) () (EBlock (DoLet false false (PVar "reversed") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayReverse") (EApp (EVar "toArray") (EVar "bytes"))))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "leU16")) (EVar "reversed")) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))))))
# MARK
(DUse false (UseGroup ("array") ((mem "reverse" false "arrayReverse"))))
(DUse false (UseGroup ("byteparser") ((mem "runByteParser" false) (mem "beUint" false) (mem "beSint" false) (mem "leUint" false) (mem "leSint" false) (mem "takeBytes" false) (mem "beU16" false) (mem "beU32" false) (mem "beU64" false) (mem "leU16" false) (mem "leU32" false) (mem "leU64" false))))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "fromArrayAssumeByteDomain" false) (mem "fromByteBlockPrefix" false) (mem "lendByteBlockUnsafe" false) (mem "encodeUtf8" false) (mem "toArray" false))))
(DUse false (UseAlias ("mut_bytes") "MB"))
(DUse false (UseGroup ("mut_bytes") ((mem "MutBytes" false))))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u16") "U16"))
(DUse false (UseAlias ("u32") "U32"))
(DUse false (UseAlias ("u64") "U64"))
(DData Abstract "Builder" () ((variant "Builder" (ConPos (TyApp (TyCon "Ref") (TyCon "ByteBlock")) (TyApp (TyCon "Ref") (TyCon "Int"))))) ())
(DTypeSig true "newBuilder" (TyFun (TyCon "Unit") (TyCon "Builder")))
(DFunDef false "newBuilder" (PWild) (EApp (EApp (EVar "Builder") (EApp (EVar "Ref") (EApp (EVar "byteBlockMake") (ELit (LInt 0))))) (EApp (EVar "Ref") (ELit (LInt 0)))))
(DTypeSig true "buildArray" (TyFun (TyCon "Builder") (TyApp (TyCon "Array") (TyCon "Int"))))
(DFunDef false "buildArray" ((PCon "Builder" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "bb") (EUnOp "!" (EVar "backing"))) (DoExpr (EApp (EApp (EVar "arrayMakeWith") (EUnOp "!" (EVar "len"))) (ELam ((PVar "i")) (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "bb")))))))
(DTypeSig true "buildBytes" (TyFun (TyCon "Builder") (TyCon "Bytes")))
(DFunDef false "buildBytes" ((PCon "Builder" (PVar "backing") (PVar "len"))) (EApp (EApp (EVar "fromByteBlockPrefix") (EUnOp "!" (EVar "len"))) (EUnOp "!" (EVar "backing"))))
(DTypeSig true "emitU8" (TyFun (TyCon "U8") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU8" ((PVar "v") (PCon "Builder" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "b") (EApp (EVar "U8.toInt") (EVar "v"))) (DoExpr (EIf (EBinOp "<" (EUnOp "!" (EVar "len")) (EApp (EVar "byteBlockLength") (EUnOp "!" (EVar "backing")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EUnOp "!" (EVar "len"))) (EVar "b")) (EUnOp "!" (EVar "backing")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "+" (EUnOp "!" (EVar "len")) (ELit (LInt 1)))))) (EBlock (DoLet false false (PVar "oldBlock") (EUnOp "!" (EVar "backing"))) (DoLet false false (PVar "oldLen") (EUnOp "!" (EVar "len"))) (DoLet false false (PVar "newCap") (EIf (EBinOp "==" (EVar "oldLen") (ELit (LInt 0))) (ELit (LInt 1)) (EBinOp "*" (EVar "oldLen") (ELit (LInt 2))))) (DoLet false false (PVar "newBlock") (EApp (EVar "byteBlockMake") (EVar "newCap"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EVar "oldBlock")) (ELit (LInt 0))) (EVar "newBlock")) (ELit (LInt 0))) (EVar "oldLen"))) (DoExpr (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "oldLen")) (EVar "b")) (EVar "newBlock"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "newBlock"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EBinOp "+" (EVar "oldLen") (ELit (LInt 1))))))))))
(DTypeSig false "emitLowByte" (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitLowByte" ((PVar "v") (PVar "buf")) (EApp (EApp (EVar "emitU8") (EApp (EVar "U8.truncate") (EVar "v"))) (EVar "buf")))
(DTypeSig false "growTo" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))
(DFunDef false "growTo" ((PVar "cap") (PVar "needed")) (EIf (EBinOp ">=" (EVar "cap") (EVar "needed")) (EVar "cap") (EApp (EApp (EVar "growTo") (EIf (EBinOp "==" (EVar "cap") (ELit (LInt 0))) (ELit (LInt 1)) (EBinOp "*" (EVar "cap") (ELit (LInt 2))))) (EVar "needed"))))
(DTypeSig true "emitBytes" (TyFun (TyCon "Bytes") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitBytes" ((PVar "src") (PCon "Builder" (PVar "backing") (PVar "len"))) (EBlock (DoLet false false (PVar "srcBlock") (EApp (EVar "lendByteBlockUnsafe") (EVar "src"))) (DoLet false false (PVar "n") (EApp (EVar "byteBlockLength") (EVar "srcBlock"))) (DoLet false false (PVar "needed") (EBinOp "+" (EUnOp "!" (EVar "len")) (EVar "n"))) (DoLet false false (PLit LUnit) (EIf (EBinOp ">" (EVar "needed") (EApp (EVar "byteBlockLength") (EUnOp "!" (EVar "backing")))) (EBlock (DoLet false false (PVar "newBlock") (EApp (EVar "byteBlockMake") (EApp (EApp (EVar "growTo") (EApp (EVar "byteBlockLength") (EUnOp "!" (EVar "backing")))) (EVar "needed")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EUnOp "!" (EVar "backing"))) (ELit (LInt 0))) (EVar "newBlock")) (ELit (LInt 0))) (EUnOp "!" (EVar "len")))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "backing")) (EVar "newBlock")))) (ELit LUnit))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EApp (EApp (EVar "byteBlockBlit") (EVar "srcBlock")) (ELit (LInt 0))) (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len"))) (EVar "n"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "len")) (EVar "needed")))))
(DTypeSig true "builderParts" (TyFun (TyCon "Builder") (TyTuple (TyCon "MutBytes") (TyCon "Int"))))
(DFunDef false "builderParts" ((PCon "Builder" (PVar "backing") (PVar "len"))) (ETuple (EApp (EVar "MB.adoptByteBlockUnsafe") (EUnOp "!" (EVar "backing"))) (EUnOp "!" (EVar "len"))))
(DTypeSig true "emitU16BE" (TyFun (TyCon "U16") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU16BE" ((PVar "v") (PVar "buf")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U16.toInt") (EVar "v"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "n")) (EVar "buf")))))
(DTypeSig true "emitU24BE" (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU24BE" ((PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 16)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "v")) (EVar "buf")))))
(DTypeSig true "emitU32BE" (TyFun (TyCon "U32") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU32BE" ((PVar "v") (PVar "buf")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U32.toInt") (EVar "v"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 24)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 16)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "n")) (EVar "buf")))))
(DTypeSig true "emitU64BE" (TyFun (TyCon "U64") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU64BE" ((PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitU32BE") (EApp (EVar "U32.truncateU64") (EApp (EApp (EVar "U64.shiftRight") (EVar "v")) (ELit (LInt 32))))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitU32BE") (EApp (EVar "U32.truncateU64") (EVar "v"))) (EVar "buf")))))
(DTypeSig true "emitUvarint" (TyFun (TyCon "U64") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitUvarint" ((PVar "v") (PVar "buf")) (EIf (EBinOp "<" (EVar "v") (ELit (LInt 128))) (EApp (EApp (EVar "emitU8") (EApp (EVar "U8.truncateU64") (EVar "v"))) (EVar "buf")) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EVar "emitU8") (EApp (EVar "U8.truncateU64") (EApp (EApp (EVar "U64.bitOr") (EApp (EApp (EVar "U64.bitAnd") (EVar "v")) (ELit (LInt 127)))) (ELit (LInt 128))))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitUvarint") (EApp (EApp (EVar "U64.shiftRight") (EVar "v")) (ELit (LInt 7)))) (EVar "buf")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "emitU16LE" (TyFun (TyCon "U16") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU16LE" ((PVar "v") (PVar "buf")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U16.toInt") (EVar "v"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "n")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 8)))) (EVar "buf")))))
(DTypeSig true "emitU24LE" (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU24LE" ((PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "v")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 16)))) (EVar "buf")))))
(DTypeSig true "emitU32LE" (TyFun (TyCon "U32") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU32LE" ((PVar "v") (PVar "buf")) (EBlock (DoLet false false (PVar "n") (EApp (EVar "U32.toInt") (EVar "v"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "n")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 16)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 24)))) (EVar "buf")))))
(DTypeSig true "emitU64LE" (TyFun (TyCon "U64") (TyFun (TyCon "Builder") (TyCon "Unit"))))
(DFunDef false "emitU64LE" ((PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitU32LE") (EApp (EVar "U32.truncateU64") (EVar "v"))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitU32LE") (EApp (EVar "U32.truncateU64") (EApp (EApp (EVar "U64.shiftRight") (EVar "v")) (ELit (LInt 32))))) (EVar "buf")))))
(DTypeSig true "emitBeSint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitBeSint" ((PVar "nbytes") (PVar "v") (PVar "buf")) (EIf (EBinOp ">=" (EVar "nbytes") (ELit (LInt 8))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitSignFill") (EBinOp "-" (EVar "nbytes") (ELit (LInt 8)))) (EVar "v")) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitU64BE") (EApp (EVar "U64.truncate") (EVar "v"))) (EVar "buf")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "unsigned") (EIf (EBinOp ">=" (EVar "v") (ELit (LInt 0))) (EVar "v") (EBinOp "+" (EVar "v") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 8)) (EVar "nbytes")))))) (DoExpr (EApp (EApp (EApp (EVar "emitBeUint") (EVar "nbytes")) (EVar "unsigned")) (EVar "buf")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "emitSignFill" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitSignFill" ((PVar "n0") (PVar "v") (PVar "buf")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EVar "emitLowByte") (EIf (EBinOp "<" (EVar "v") (ELit (LInt 0))) (ELit (LInt 255)) (ELit (LInt 0)))) (EVar "buf"))) (DoExpr (EApp (EVar "go") (EBinOp "-" (EVar "n") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "n0"))))
(DTypeSig true "emitBeUint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitBeUint" ((PLit (LInt 0)) PWild PWild) (ELit LUnit))
(DFunDef false "emitBeUint" ((PVar "n") (PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "emitBeUint") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 8)))) (EVar "buf"))) (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "v")) (EVar "buf")))))
(DTypeSig true "emitLeSint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitLeSint" ((PVar "nbytes") (PVar "v") (PVar "buf")) (EIf (EBinOp ">=" (EVar "nbytes") (ELit (LInt 8))) (EBlock (DoExpr (EApp (EApp (EVar "emitU64LE") (EApp (EVar "U64.truncate") (EVar "v"))) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitSignFill") (EBinOp "-" (EVar "nbytes") (ELit (LInt 8)))) (EVar "v")) (EVar "buf")))) (EIf (EVar "otherwise") (EBlock (DoLet false false (PVar "unsigned") (EIf (EBinOp ">=" (EVar "v") (ELit (LInt 0))) (EVar "v") (EBinOp "+" (EVar "v") (EApp (EApp (EVar "shiftLeft") (ELit (LInt 1))) (EBinOp "*" (ELit (LInt 8)) (EVar "nbytes")))))) (DoExpr (EApp (EApp (EApp (EVar "emitLeUint") (EVar "nbytes")) (EVar "unsigned")) (EVar "buf")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig true "emitLeUint" (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Builder") (TyCon "Unit")))))
(DFunDef false "emitLeUint" ((PLit (LInt 0)) PWild PWild) (ELit LUnit))
(DFunDef false "emitLeUint" ((PVar "n") (PVar "v") (PVar "buf")) (EBlock (DoExpr (EApp (EApp (EVar "emitLowByte") (EVar "v")) (EVar "buf"))) (DoExpr (EApp (EApp (EApp (EVar "emitLeUint") (EBinOp "-" (EVar "n") (ELit (LInt 1)))) (EApp (EApp (EVar "shiftRight") (EVar "v")) (ELit (LInt 8)))) (EVar "buf")))))
(DTypeSig false "build1" (TyFun (TyFun (TyCon "Builder") (TyCon "Unit")) (TyCon "Bytes")))
(DFunDef false "build1" ((PVar "f")) (EBlock (DoLet false false (PVar "buf") (EApp (EVar "newBuilder") (ELit LUnit))) (DoExpr (EApp (EVar "f") (EVar "buf"))) (DoExpr (EApp (EVar "buildBytes") (EVar "buf")))))
(DProp false "emitU16LE/leU16 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EVar "U16.truncate") (EVar "v"))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "leU16")) (EApp (EVar "build1") (EApp (EVar "emitU16LE") (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitU32LE/leU32 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EVar "U32.truncate") (EVar "v"))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "leU32")) (EApp (EVar "build1") (EApp (EVar "emitU32LE") (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitU64LE/leU64 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "U64.bitXor") (EApp (EVar "U64.truncate") (EVar "v"))) (EApp (EApp (EVar "U64.shiftLeft") (EApp (EVar "U64.truncate") (EVar "v"))) (ELit (LInt 33))))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "leU64")) (EApp (EVar "build1") (EApp (EVar "emitU64LE") (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitU64BE/beU64 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "U64.bitXor") (EApp (EVar "U64.truncate") (EVar "v"))) (EApp (EApp (EVar "U64.shiftLeft") (EApp (EVar "U64.truncate") (EVar "v"))) (ELit (LInt 33))))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "beU64")) (EApp (EVar "build1") (EApp (EVar "emitU64BE") (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitLeSint 2/leSint 2 round-trip" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EBinOp "-" (EApp (EApp (EVar "bitAnd") (EVar "v")) (ELit (LInt 65535))) (ELit (LInt 32768)))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EApp (EVar "leSint") (ELit (LInt 2)))) (EApp (EVar "build1") (EApp (EApp (EVar "emitLeSint") (ELit (LInt 2))) (EVar "w")))) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))
(DProp false "emitU16BE reversed bytes, leU16 agrees with beU16" ((pp "v" (TyCon "Int"))) (EBlock (DoLet false false (PVar "w") (EApp (EVar "U16.truncate") (EVar "v"))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EApp (EVar "takeBytes") (ELit (LInt 2)))) (EApp (EVar "build1") (EApp (EVar "emitU16BE") (EVar "w")))) (arm (PCon "Err" PWild) () (EVar "False")) (arm (PCon "Ok" (PVar "bytes")) () (EBlock (DoLet false false (PVar "reversed") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "arrayReverse") (EApp (EVar "toArray") (EVar "bytes"))))) (DoExpr (EMatch (EApp (EApp (EVar "runByteParser") (EVar "leU16")) (EVar "reversed")) (arm (PCon "Ok" (PVar "got")) () (EBinOp "==" (EVar "got") (EVar "w"))) (arm (PCon "Err" PWild) () (EVar "False"))))))))))
