# META
source_lines=231
stages=DESUGAR,MARK
# SOURCE
{- | SHA-1 hashing of a byte string (FIPS 180-4 §6.1, RFC 3174).

   The digest is 20 bytes, most significant byte of each word first.

   SHA-1 is for legacy protocols that fix it as a constant. RFC 6455 §4.2.2
   defines the WebSocket opening handshake's `Sec-WebSocket-Accept` as a SHA-1
   of the client key concatenated with a fixed GUID; that value is a protocol
   constant and authenticates nothing. Do not use SHA-1 for content
   addressing, signing or anything secret: `crypto.sha256` is the hash for
   those.

   There is no incremental form. A message is hashed in one call. -}

-- Arithmetic contract, identical to `stdlib/crypto/sha256.mdk`'s. Every word is a
-- `U32`, so `+` is addition modulo 2^32 and every bit operation, shift and
-- rotate stays within 32 bits. Bytes stay `U8`: a word is assembled from
-- four bytes through `U32.fromU8`, and a digest word leaves through
-- `U32.toBytesBE`. Neither conversion branches, and neither can wrap the
-- byte domain — `Bytes` already guarantees every element is `0` to `255`.
--
-- Message words are big-endian (FIPS 180-4 §3.1) and the digest is emitted in
-- H0..H4 order.
--
-- No padded copy of the whole message is ever materialized: full 64-byte
-- blocks are read directly from the input by offset, and only the final one
-- or two blocks are synthesized to hold the 0x80 marker, the zero padding and
-- the 64-bit big-endian bit length.

-- SHA-1 and SHA-256 share the Merkle-Damgard skeleton the whole SHA-2 family
-- shares — same padding rule, same big-endian word order, same block-folding
-- shape — so the two modules read alike by construction. They are different
-- compression functions over different state widths with different round
-- constants, and neither can be expressed in terms of the other.
-- lint-disable-file rule-stdlib-reimpl
-- lint-disable-file rule-duplicate-body

import array.{make, setInPlace}
import bytes as B
import bytes.{Bytes}
import mut_bytes as MB
import u8 as U8
import u32 as U32

-- ── Constants ────────────────────────────────────────────────────────

-- FIPS 180-4 §5.3.1 initial hash value H(0).
h0Init : (U32, U32, U32, U32, U32)
h0Init = (0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0)

-- FIPS 180-4 §4.2.1 round constants, one per twenty-round quarter.
roundConstant : Int -> U32
roundConstant t =
  if t < 20 then
    0x5a827999
  else if t < 40 then
    0x6ed9eba1
  else if t < 60 then
    0x8f1bbcdc
  else
    0xca62c1d6

-- FIPS 180-4 §4.1.1 f(t, b, c, d), by quarter.
roundF : Int -> U32 -> U32 -> U32 -> U32
roundF t b c d =
  if t < 20 then
    U32.bitOr (U32.bitAnd b c) (U32.bitAnd (U32.bitNot b) d)
  else if t < 40 then
    U32.bitXor (U32.bitXor b c) d
  else if t < 60 then
    U32.bitOr (U32.bitOr (U32.bitAnd b c) (U32.bitAnd b d)) (U32.bitAnd c d)
  else
    U32.bitXor (U32.bitXor b c) d

-- ── Message schedule ─────────────────────────────────────────────────

-- Big-endian 32-bit word starting at byte index `i*4`, read through an
-- arbitrary byte accessor (so the caller decides whether bytes come from
-- the original message or a synthesized tail block).
scheduleWord : (Int -> U8) -> Int -> U32
scheduleWord byteOf i =
  let b0 = U32.fromU8 (byteOf (i * 4))
  let b1 = U32.fromU8 (byteOf (i * 4 + 1))
  let b2 = U32.fromU8 (byteOf (i * 4 + 2))
  let b3 = U32.fromU8 (byteOf (i * 4 + 3))
  U32.bitOr
    (U32.bitOr
      (U32.bitOr (U32.shiftLeft b0 24) (U32.shiftLeft b1 16))
      (U32.shiftLeft b2 8))
    b3

fillFirst16 : Array U32 -> (Int -> U8) -> Int -> Unit
fillFirst16 w byteOf i0 = go i0
  where
    go i =
      if i >= 16 then
        ()
      else
        setInPlace i (scheduleWord byteOf i) w
        go (i + 1)

-- FIPS 180-4 §6.1.2 step 1: W[t] = ROTL^1(W[t-3] xor W[t-8] xor W[t-14]
-- xor W[t-16]).
extendSchedule : Array U32 -> Int -> Unit
extendSchedule w i =
  if i >= 80 then
    ()
  else
    let x =
      U32.bitXor (U32.bitXor (U32.bitXor w[i - 3] w[i - 8]) w[i - 14]) w[i - 16]
    setInPlace i (U32.rotateLeft x 1) w
    extendSchedule w (i + 1)

-- Build the 80-word message schedule for one block from a byte accessor
-- covering that block's 64 bytes (offsets 0..63).
buildSchedule : (Int -> U8) -> Array U32
buildSchedule byteOf =
  let w = make 80 (0 : U32)
  fillFirst16 w byteOf 0
  extendSchedule w 16
  w

-- ── Compression ──────────────────────────────────────────────────────

type State = (U32, U32, U32, U32, U32)

-- The five working variables are separate parameters rather than one
-- `State` tuple, mirroring `stdlib/crypto/sha256.mdk`'s `compressRounds`: the 80
-- rounds are a self tail call on words and allocate nothing; the tuple is
-- built once, after the last round.
compressRounds : Array U32 -> U32 -> U32 -> U32 -> U32 -> U32 -> Int -> State
compressRounds w a b c d e t =
  if t >= 80 then
    (a, b, c, d, e)
  else
    let tv = U32.rotateLeft a 5 + roundF t b c d + e + roundConstant t + w[t]
    compressRounds w tv a (U32.rotateLeft b 30) c d (t + 1)

-- One 64-byte block, addressed via `byteOf` (offsets 0..63 relative to the
-- block start), folded into the running hash state.
compressBlock : (Int -> U8) -> State -> State
compressBlock byteOf (h0, h1, h2, h3, h4) =
  let w = buildSchedule byteOf
  let (a, b, c, d, e) = compressRounds w h0 h1 h2 h3 h4 0
  (h0 + a, h1 + b, h2 + c, h3 + d, h4 + e)

-- ── Driving the blocks ───────────────────────────────────────────────

-- Fold every FULL 64-byte block of `msg` directly by offset — no copy of
-- the message is ever made.
processFullBlocks : Bytes -> Int -> State -> Int -> State
processFullBlocks msg numFull st0 blockIdx0 = go st0 blockIdx0
  where
    go st blockIdx =
      if blockIdx >= numFull then
        st
      else
        let base = blockIdx * 64
        go (compressBlock (j => msg[base + j]) st) (blockIdx + 1)

-- The message's bit length, big-endian, into the last 8 bytes of the
-- synthesized padded region.
writeLenGo : MB.MutBytes -> Int -> Int -> Int -> Unit
writeLenGo out offset bitLen i0 = go i0
  where
    go i =
      if i >= 8 then
        ()
      else
        let shiftAmt = (7 - i) * 8
        MB.setInPlace
          (offset + i)
          (U8.truncate (bitAnd (shiftRight bitLen shiftAmt) 255))
          out
        go (i + 1)

-- The number of bytes in the final, padded region (one block if the tail
-- plus the 0x80 marker plus the 8-byte length fits in 64 bytes, else two).
padLength : Int -> Int
padLength tailLen = if tailLen + 1 + 8 <= 64 then 64 else 128

-- Copies `n` bytes of `src` starting at `srcOff` into `dst` starting at
-- `dstOff`, one byte at a time: the only crossing from the immutable `Bytes`
-- message into the mutable tail buffer being synthesized, and `n` is at most
-- 63 (the tail is always shorter than one block).
blitBytesIntoMut : Bytes -> Int -> MB.MutBytes -> Int -> Int -> Unit
blitBytesIntoMut src srcOff0 dst dstOff0 n0 = go srcOff0 dstOff0 n0
  where
    go srcOff dstOff n
      | n <= 0 = ()
      | otherwise =
        MB.setInPlace dstOff src[srcOff] dst
        go (srcOff + 1) (dstOff + 1) (n - 1)

-- Synthesize the final one-or-two padded blocks: `tailLen` message bytes
-- (copied a byte at a time, never the whole message), then `0x80`, then zero
-- bytes, then the 64-bit big-endian bit length of the WHOLE message.
buildTail : Bytes -> Int -> Int -> Bytes
buildTail msg len tailLen =
  let size = padLength tailLen
  let mb = MB.make size
  blitBytesIntoMut msg (len - tailLen) mb 0 tailLen
  MB.setInPlace tailLen (0x80 : U8) mb
  writeLenGo mb (size - 8) (len * 8) 0
  MB.freeze mb

processTail : Bytes -> State -> State
processTail tail st =
  let numBlocks = B.length tail / 64
  processFullBlocks tail numBlocks st 0

digestBytes : State -> Bytes
digestBytes (h0, h1, h2, h3, h4) = B.concat [
  U32.toBytesBE h0,
  U32.toBytesBE h1,
  U32.toBytesBE h2,
  U32.toBytesBE h3,
  U32.toBytesBE h4,
]

-- ── Public entry point ───────────────────────────────────────────────

{- | The 20-byte SHA-1 digest of `msg`. -}
export
sha1 : Bytes -> Bytes
sha1 msg =
  let len = B.length msg
  let numFull = len / 64
  let tailLen = len - numFull * 64
  let afterFull = processFullBlocks msg numFull h0Init 0
  let tail = buildTail msg len tailLen
  digestBytes (processTail tail afterFull)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "make" false) (mem "setInPlace" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("mut_bytes") "MB"))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u32") "U32"))
(DTypeSig false "h0Init" (TyTuple (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32")))
(DFunDef false "h0Init" () (ETuple (ELit (LInt 1732584193)) (ELit (LInt 4023233417)) (ELit (LInt 2562383102)) (ELit (LInt 271733878)) (ELit (LInt 3285377520))))
(DTypeSig false "roundConstant" (TyFun (TyCon "Int") (TyCon "U32")))
(DFunDef false "roundConstant" ((PVar "t")) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 20))) (ELit (LInt 1518500249)) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 40))) (ELit (LInt 1859775393)) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 60))) (ELit (LInt 2400959708)) (ELit (LInt 3395469782))))))
(DTypeSig false "roundF" (TyFun (TyCon "Int") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyCon "U32"))))))
(DFunDef false "roundF" ((PVar "t") (PVar "b") (PVar "c") (PVar "d")) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 20))) (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitAnd") (EVar "b")) (EVar "c"))) (EApp (EApp (EVar "U32.bitAnd") (EApp (EVar "U32.bitNot") (EVar "b"))) (EVar "d"))) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 40))) (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "U32.bitXor") (EVar "b")) (EVar "c"))) (EVar "d")) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 60))) (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitAnd") (EVar "b")) (EVar "c"))) (EApp (EApp (EVar "U32.bitAnd") (EVar "b")) (EVar "d")))) (EApp (EApp (EVar "U32.bitAnd") (EVar "c")) (EVar "d"))) (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "U32.bitXor") (EVar "b")) (EVar "c"))) (EVar "d"))))))
(DTypeSig false "scheduleWord" (TyFun (TyFun (TyCon "Int") (TyCon "U8")) (TyFun (TyCon "Int") (TyCon "U32"))))
(DFunDef false "scheduleWord" ((PVar "byteOf") (PVar "i")) (EBlock (DoLet false false (PVar "b0") (EApp (EVar "U32.fromU8") (EApp (EVar "byteOf") (EBinOp "*" (EVar "i") (ELit (LInt 4)))))) (DoLet false false (PVar "b1") (EApp (EVar "U32.fromU8") (EApp (EVar "byteOf") (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 4))) (ELit (LInt 1)))))) (DoLet false false (PVar "b2") (EApp (EVar "U32.fromU8") (EApp (EVar "byteOf") (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 4))) (ELit (LInt 2)))))) (DoLet false false (PVar "b3") (EApp (EVar "U32.fromU8") (EApp (EVar "byteOf") (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 4))) (ELit (LInt 3)))))) (DoExpr (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.shiftLeft") (EVar "b0")) (ELit (LInt 24)))) (EApp (EApp (EVar "U32.shiftLeft") (EVar "b1")) (ELit (LInt 16))))) (EApp (EApp (EVar "U32.shiftLeft") (EVar "b2")) (ELit (LInt 8))))) (EVar "b3")))))
(DTypeSig false "fillFirst16" (TyFun (TyApp (TyCon "Array") (TyCon "U32")) (TyFun (TyFun (TyCon "Int") (TyCon "U8")) (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "fillFirst16" ((PVar "w") (PVar "byteOf") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 16))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setInPlace") (EVar "i")) (EApp (EApp (EVar "scheduleWord") (EVar "byteOf")) (EVar "i"))) (EVar "w"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "extendSchedule" (TyFun (TyApp (TyCon "Array") (TyCon "U32")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "extendSchedule" ((PVar "w") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 80))) (ELit LUnit) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "$core.index") (EVar "w")) (EBinOp "-" (EVar "i") (ELit (LInt 3))))) (EApp (EApp (EVar "$core.index") (EVar "w")) (EBinOp "-" (EVar "i") (ELit (LInt 8)))))) (EApp (EApp (EVar "$core.index") (EVar "w")) (EBinOp "-" (EVar "i") (ELit (LInt 14)))))) (EApp (EApp (EVar "$core.index") (EVar "w")) (EBinOp "-" (EVar "i") (ELit (LInt 16)))))) (DoExpr (EApp (EApp (EApp (EVar "setInPlace") (EVar "i")) (EApp (EApp (EVar "U32.rotateLeft") (EVar "x")) (ELit (LInt 1)))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "extendSchedule") (EVar "w")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "buildSchedule" (TyFun (TyFun (TyCon "Int") (TyCon "U8")) (TyApp (TyCon "Array") (TyCon "U32"))))
(DFunDef false "buildSchedule" ((PVar "byteOf")) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "make") (ELit (LInt 80))) (EAnnot (ELit (LInt 0)) (TyCon "U32")))) (DoExpr (EApp (EApp (EApp (EVar "fillFirst16") (EVar "w")) (EVar "byteOf")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "extendSchedule") (EVar "w")) (ELit (LInt 16)))) (DoExpr (EVar "w"))))
(DTypeAlias false "State" () (TyTuple (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32")))
(DTypeSig false "compressRounds" (TyFun (TyApp (TyCon "Array") (TyCon "U32")) (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "Int") (TyCon "State")))))))))
(DFunDef false "compressRounds" ((PVar "w") (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "t")) (EIf (EBinOp ">=" (EVar "t") (ELit (LInt 80))) (ETuple (EVar "a") (EVar "b") (EVar "c") (EVar "d") (EVar "e")) (EBlock (DoLet false false (PVar "tv") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EApp (EVar "U32.rotateLeft") (EVar "a")) (ELit (LInt 5))) (EApp (EApp (EApp (EApp (EVar "roundF") (EVar "t")) (EVar "b")) (EVar "c")) (EVar "d"))) (EVar "e")) (EApp (EVar "roundConstant") (EVar "t"))) (EApp (EApp (EVar "$core.index") (EVar "w")) (EVar "t")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compressRounds") (EVar "w")) (EVar "tv")) (EVar "a")) (EApp (EApp (EVar "U32.rotateLeft") (EVar "b")) (ELit (LInt 30)))) (EVar "c")) (EVar "d")) (EBinOp "+" (EVar "t") (ELit (LInt 1))))))))
(DTypeSig false "compressBlock" (TyFun (TyFun (TyCon "Int") (TyCon "U8")) (TyFun (TyCon "State") (TyCon "State"))))
(DFunDef false "compressBlock" ((PVar "byteOf") (PTuple (PVar "h0") (PVar "h1") (PVar "h2") (PVar "h3") (PVar "h4"))) (EBlock (DoLet false false (PVar "w") (EApp (EVar "buildSchedule") (EVar "byteOf"))) (DoLet false false (PTuple (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compressRounds") (EVar "w")) (EVar "h0")) (EVar "h1")) (EVar "h2")) (EVar "h3")) (EVar "h4")) (ELit (LInt 0)))) (DoExpr (ETuple (EBinOp "+" (EVar "h0") (EVar "a")) (EBinOp "+" (EVar "h1") (EVar "b")) (EBinOp "+" (EVar "h2") (EVar "c")) (EBinOp "+" (EVar "h3") (EVar "d")) (EBinOp "+" (EVar "h4") (EVar "e"))))))
(DTypeSig false "processFullBlocks" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "State") (TyFun (TyCon "Int") (TyCon "State"))))))
(DFunDef false "processFullBlocks" ((PVar "msg") (PVar "numFull") (PVar "st0") (PVar "blockIdx0")) (ELetGroup ((lgb "go" (clause ((PVar "st") (PVar "blockIdx")) (EIf (EBinOp ">=" (EVar "blockIdx") (EVar "numFull")) (EVar "st") (EBlock (DoLet false false (PVar "base") (EBinOp "*" (EVar "blockIdx") (ELit (LInt 64)))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EVar "compressBlock") (ELam ((PVar "j")) (EApp (EApp (EVar "$core.index") (EVar "msg")) (EBinOp "+" (EVar "base") (EVar "j"))))) (EVar "st"))) (EBinOp "+" (EVar "blockIdx") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (EVar "st0")) (EVar "blockIdx0"))))
(DTypeSig false "writeLenGo" (TyFun (TyCon "MB.MutBytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "writeLenGo" ((PVar "out") (PVar "offset") (PVar "bitLen") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 8))) (ELit LUnit) (EBlock (DoLet false false (PVar "shiftAmt") (EBinOp "*" (EBinOp "-" (ELit (LInt 7)) (EVar "i")) (ELit (LInt 8)))) (DoExpr (EApp (EApp (EApp (EVar "MB.setInPlace") (EBinOp "+" (EVar "offset") (EVar "i"))) (EApp (EVar "U8.truncate") (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "bitLen")) (EVar "shiftAmt"))) (ELit (LInt 255))))) (EVar "out"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "padLength" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "padLength" ((PVar "tailLen")) (EIf (EBinOp "<=" (EBinOp "+" (EBinOp "+" (EVar "tailLen") (ELit (LInt 1))) (ELit (LInt 8))) (ELit (LInt 64))) (ELit (LInt 64)) (ELit (LInt 128))))
(DTypeSig false "blitBytesIntoMut" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "MB.MutBytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "blitBytesIntoMut" ((PVar "src") (PVar "srcOff0") (PVar "dst") (PVar "dstOff0") (PVar "n0")) (ELetGroup ((lgb "go" (clause ((PVar "srcOff") (PVar "dstOff") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "MB.setInPlace") (EVar "dstOff")) (EApp (EApp (EVar "$core.index") (EVar "src")) (EVar "srcOff"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "srcOff") (ELit (LInt 1)))) (EBinOp "+" (EVar "dstOff") (ELit (LInt 1)))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "srcOff0")) (EVar "dstOff0")) (EVar "n0"))))
(DTypeSig false "buildTail" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bytes")))))
(DFunDef false "buildTail" ((PVar "msg") (PVar "len") (PVar "tailLen")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "padLength") (EVar "tailLen"))) (DoLet false false (PVar "mb") (EApp (EVar "MB.make") (EVar "size"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "blitBytesIntoMut") (EVar "msg")) (EBinOp "-" (EVar "len") (EVar "tailLen"))) (EVar "mb")) (ELit (LInt 0))) (EVar "tailLen"))) (DoExpr (EApp (EApp (EApp (EVar "MB.setInPlace") (EVar "tailLen")) (EAnnot (ELit (LInt 128)) (TyCon "U8"))) (EVar "mb"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "writeLenGo") (EVar "mb")) (EBinOp "-" (EVar "size") (ELit (LInt 8)))) (EBinOp "*" (EVar "len") (ELit (LInt 8)))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "MB.freeze") (EVar "mb")))))
(DTypeSig false "processTail" (TyFun (TyCon "Bytes") (TyFun (TyCon "State") (TyCon "State"))))
(DFunDef false "processTail" ((PVar "tail") (PVar "st")) (EBlock (DoLet false false (PVar "numBlocks") (EBinOp "/" (EApp (EVar "B.length") (EVar "tail")) (ELit (LInt 64)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "processFullBlocks") (EVar "tail")) (EVar "numBlocks")) (EVar "st")) (ELit (LInt 0))))))
(DTypeSig false "digestBytes" (TyFun (TyCon "State") (TyCon "Bytes")))
(DFunDef false "digestBytes" ((PTuple (PVar "h0") (PVar "h1") (PVar "h2") (PVar "h3") (PVar "h4"))) (EApp (EVar "B.concat") (EListLit (EApp (EVar "U32.toBytesBE") (EVar "h0")) (EApp (EVar "U32.toBytesBE") (EVar "h1")) (EApp (EVar "U32.toBytesBE") (EVar "h2")) (EApp (EVar "U32.toBytesBE") (EVar "h3")) (EApp (EVar "U32.toBytesBE") (EVar "h4")))))
(DTypeSig true "sha1" (TyFun (TyCon "Bytes") (TyCon "Bytes")))
(DFunDef false "sha1" ((PVar "msg")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "B.length") (EVar "msg"))) (DoLet false false (PVar "numFull") (EBinOp "/" (EVar "len") (ELit (LInt 64)))) (DoLet false false (PVar "tailLen") (EBinOp "-" (EVar "len") (EBinOp "*" (EVar "numFull") (ELit (LInt 64))))) (DoLet false false (PVar "afterFull") (EApp (EApp (EApp (EApp (EVar "processFullBlocks") (EVar "msg")) (EVar "numFull")) (EVar "h0Init")) (ELit (LInt 0)))) (DoLet false false (PVar "tail") (EApp (EApp (EApp (EVar "buildTail") (EVar "msg")) (EVar "len")) (EVar "tailLen"))) (DoExpr (EApp (EVar "digestBytes") (EApp (EApp (EVar "processTail") (EVar "tail")) (EVar "afterFull"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("array") ((mem "make" false) (mem "setInPlace" false))))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false))))
(DUse false (UseAlias ("mut_bytes") "MB"))
(DUse false (UseAlias ("u8") "U8"))
(DUse false (UseAlias ("u32") "U32"))
(DTypeSig false "h0Init" (TyTuple (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32")))
(DFunDef false "h0Init" () (ETuple (ELit (LInt 1732584193)) (ELit (LInt 4023233417)) (ELit (LInt 2562383102)) (ELit (LInt 271733878)) (ELit (LInt 3285377520))))
(DTypeSig false "roundConstant" (TyFun (TyCon "Int") (TyCon "U32")))
(DFunDef false "roundConstant" ((PVar "t")) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 20))) (ELit (LInt 1518500249)) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 40))) (ELit (LInt 1859775393)) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 60))) (ELit (LInt 2400959708)) (ELit (LInt 3395469782))))))
(DTypeSig false "roundF" (TyFun (TyCon "Int") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyCon "U32"))))))
(DFunDef false "roundF" ((PVar "t") (PVar "b") (PVar "c") (PVar "d")) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 20))) (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitAnd") (EVar "b")) (EVar "c"))) (EApp (EApp (EVar "U32.bitAnd") (EApp (EVar "U32.bitNot") (EVar "b"))) (EVar "d"))) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 40))) (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "U32.bitXor") (EVar "b")) (EVar "c"))) (EVar "d")) (EIf (EBinOp "<" (EVar "t") (ELit (LInt 60))) (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitAnd") (EVar "b")) (EVar "c"))) (EApp (EApp (EVar "U32.bitAnd") (EVar "b")) (EVar "d")))) (EApp (EApp (EVar "U32.bitAnd") (EVar "c")) (EVar "d"))) (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "U32.bitXor") (EVar "b")) (EVar "c"))) (EVar "d"))))))
(DTypeSig false "scheduleWord" (TyFun (TyFun (TyCon "Int") (TyCon "U8")) (TyFun (TyCon "Int") (TyCon "U32"))))
(DFunDef false "scheduleWord" ((PVar "byteOf") (PVar "i")) (EBlock (DoLet false false (PVar "b0") (EApp (EVar "U32.fromU8") (EApp (EVar "byteOf") (EBinOp "*" (EVar "i") (ELit (LInt 4)))))) (DoLet false false (PVar "b1") (EApp (EVar "U32.fromU8") (EApp (EVar "byteOf") (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 4))) (ELit (LInt 1)))))) (DoLet false false (PVar "b2") (EApp (EVar "U32.fromU8") (EApp (EVar "byteOf") (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 4))) (ELit (LInt 2)))))) (DoLet false false (PVar "b3") (EApp (EVar "U32.fromU8") (EApp (EVar "byteOf") (EBinOp "+" (EBinOp "*" (EVar "i") (ELit (LInt 4))) (ELit (LInt 3)))))) (DoExpr (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.bitOr") (EApp (EApp (EVar "U32.shiftLeft") (EVar "b0")) (ELit (LInt 24)))) (EApp (EApp (EVar "U32.shiftLeft") (EVar "b1")) (ELit (LInt 16))))) (EApp (EApp (EVar "U32.shiftLeft") (EVar "b2")) (ELit (LInt 8))))) (EVar "b3")))))
(DTypeSig false "fillFirst16" (TyFun (TyApp (TyCon "Array") (TyCon "U32")) (TyFun (TyFun (TyCon "Int") (TyCon "U8")) (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "fillFirst16" ((PVar "w") (PVar "byteOf") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 16))) (ELit LUnit) (EBlock (DoExpr (EApp (EApp (EApp (EVar "setInPlace") (EVar "i")) (EApp (EApp (EVar "scheduleWord") (EVar "byteOf")) (EVar "i"))) (EVar "w"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "extendSchedule" (TyFun (TyApp (TyCon "Array") (TyCon "U32")) (TyFun (TyCon "Int") (TyCon "Unit"))))
(DFunDef false "extendSchedule" ((PVar "w") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 80))) (ELit LUnit) (EBlock (DoLet false false (PVar "x") (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "U32.bitXor") (EApp (EApp (EVar "$core.index") (EVar "w")) (EBinOp "-" (EVar "i") (ELit (LInt 3))))) (EApp (EApp (EVar "$core.index") (EVar "w")) (EBinOp "-" (EVar "i") (ELit (LInt 8)))))) (EApp (EApp (EVar "$core.index") (EVar "w")) (EBinOp "-" (EVar "i") (ELit (LInt 14)))))) (EApp (EApp (EVar "$core.index") (EVar "w")) (EBinOp "-" (EVar "i") (ELit (LInt 16)))))) (DoExpr (EApp (EApp (EApp (EVar "setInPlace") (EVar "i")) (EApp (EApp (EVar "U32.rotateLeft") (EVar "x")) (ELit (LInt 1)))) (EVar "w"))) (DoExpr (EApp (EApp (EVar "extendSchedule") (EVar "w")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "buildSchedule" (TyFun (TyFun (TyCon "Int") (TyCon "U8")) (TyApp (TyCon "Array") (TyCon "U32"))))
(DFunDef false "buildSchedule" ((PVar "byteOf")) (EBlock (DoLet false false (PVar "w") (EApp (EApp (EVar "make") (ELit (LInt 80))) (EAnnot (ELit (LInt 0)) (TyCon "U32")))) (DoExpr (EApp (EApp (EApp (EVar "fillFirst16") (EVar "w")) (EVar "byteOf")) (ELit (LInt 0)))) (DoExpr (EApp (EApp (EVar "extendSchedule") (EVar "w")) (ELit (LInt 16)))) (DoExpr (EVar "w"))))
(DTypeAlias false "State" () (TyTuple (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32")))
(DTypeSig false "compressRounds" (TyFun (TyApp (TyCon "Array") (TyCon "U32")) (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "U32") (TyFun (TyCon "Int") (TyCon "State")))))))))
(DFunDef false "compressRounds" ((PVar "w") (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e") (PVar "t")) (EIf (EBinOp ">=" (EVar "t") (ELit (LInt 80))) (ETuple (EVar "a") (EVar "b") (EVar "c") (EVar "d") (EVar "e")) (EBlock (DoLet false false (PVar "tv") (EBinOp "+" (EBinOp "+" (EBinOp "+" (EBinOp "+" (EApp (EApp (EVar "U32.rotateLeft") (EVar "a")) (ELit (LInt 5))) (EApp (EApp (EApp (EApp (EVar "roundF") (EVar "t")) (EVar "b")) (EVar "c")) (EVar "d"))) (EVar "e")) (EApp (EVar "roundConstant") (EVar "t"))) (EApp (EApp (EVar "$core.index") (EVar "w")) (EVar "t")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compressRounds") (EVar "w")) (EVar "tv")) (EVar "a")) (EApp (EApp (EVar "U32.rotateLeft") (EVar "b")) (ELit (LInt 30)))) (EVar "c")) (EVar "d")) (EBinOp "+" (EVar "t") (ELit (LInt 1))))))))
(DTypeSig false "compressBlock" (TyFun (TyFun (TyCon "Int") (TyCon "U8")) (TyFun (TyCon "State") (TyCon "State"))))
(DFunDef false "compressBlock" ((PVar "byteOf") (PTuple (PVar "h0") (PVar "h1") (PVar "h2") (PVar "h3") (PVar "h4"))) (EBlock (DoLet false false (PVar "w") (EApp (EVar "buildSchedule") (EVar "byteOf"))) (DoLet false false (PTuple (PVar "a") (PVar "b") (PVar "c") (PVar "d") (PVar "e")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "compressRounds") (EVar "w")) (EVar "h0")) (EVar "h1")) (EVar "h2")) (EVar "h3")) (EVar "h4")) (ELit (LInt 0)))) (DoExpr (ETuple (EBinOp "+" (EVar "h0") (EVar "a")) (EBinOp "+" (EVar "h1") (EVar "b")) (EBinOp "+" (EVar "h2") (EVar "c")) (EBinOp "+" (EVar "h3") (EVar "d")) (EBinOp "+" (EVar "h4") (EVar "e"))))))
(DTypeSig false "processFullBlocks" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "State") (TyFun (TyCon "Int") (TyCon "State"))))))
(DFunDef false "processFullBlocks" ((PVar "msg") (PVar "numFull") (PVar "st0") (PVar "blockIdx0")) (ELetGroup ((lgb "go" (clause ((PVar "st") (PVar "blockIdx")) (EIf (EBinOp ">=" (EVar "blockIdx") (EVar "numFull")) (EVar "st") (EBlock (DoLet false false (PVar "base") (EBinOp "*" (EVar "blockIdx") (ELit (LInt 64)))) (DoExpr (EApp (EApp (EVar "go") (EApp (EApp (EVar "compressBlock") (ELam ((PVar "j")) (EApp (EApp (EVar "$core.index") (EVar "msg")) (EBinOp "+" (EVar "base") (EVar "j"))))) (EVar "st"))) (EBinOp "+" (EVar "blockIdx") (ELit (LInt 1)))))))))) (EApp (EApp (EVar "go") (EVar "st0")) (EVar "blockIdx0"))))
(DTypeSig false "writeLenGo" (TyFun (TyCon "MB.MutBytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "writeLenGo" ((PVar "out") (PVar "offset") (PVar "bitLen") (PVar "i0")) (ELetGroup ((lgb "go" (clause ((PVar "i")) (EIf (EBinOp ">=" (EVar "i") (ELit (LInt 8))) (ELit LUnit) (EBlock (DoLet false false (PVar "shiftAmt") (EBinOp "*" (EBinOp "-" (ELit (LInt 7)) (EVar "i")) (ELit (LInt 8)))) (DoExpr (EApp (EApp (EApp (EVar "MB.setInPlace") (EBinOp "+" (EVar "offset") (EVar "i"))) (EApp (EVar "U8.truncate") (EApp (EApp (EVar "bitAnd") (EApp (EApp (EVar "shiftRight") (EVar "bitLen")) (EVar "shiftAmt"))) (ELit (LInt 255))))) (EVar "out"))) (DoExpr (EApp (EVar "go") (EBinOp "+" (EVar "i") (ELit (LInt 1)))))))))) (EApp (EVar "go") (EVar "i0"))))
(DTypeSig false "padLength" (TyFun (TyCon "Int") (TyCon "Int")))
(DFunDef false "padLength" ((PVar "tailLen")) (EIf (EBinOp "<=" (EBinOp "+" (EBinOp "+" (EVar "tailLen") (ELit (LInt 1))) (ELit (LInt 8))) (ELit (LInt 64))) (ELit (LInt 64)) (ELit (LInt 128))))
(DTypeSig false "blitBytesIntoMut" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "MB.MutBytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))))
(DFunDef false "blitBytesIntoMut" ((PVar "src") (PVar "srcOff0") (PVar "dst") (PVar "dstOff0") (PVar "n0")) (ELetGroup ((lgb "go" (clause ((PVar "srcOff") (PVar "dstOff") (PVar "n")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit LUnit) (EIf (EVar "otherwise") (EBlock (DoExpr (EApp (EApp (EApp (EVar "MB.setInPlace") (EVar "dstOff")) (EApp (EApp (EVar "$core.index") (EVar "src")) (EVar "srcOff"))) (EVar "dst"))) (DoExpr (EApp (EApp (EApp (EVar "go") (EBinOp "+" (EVar "srcOff") (ELit (LInt 1)))) (EBinOp "+" (EVar "dstOff") (ELit (LInt 1)))) (EBinOp "-" (EVar "n") (ELit (LInt 1)))))) (EApp (EVar "$fallthrough") (ELit LUnit))))))) (EApp (EApp (EApp (EVar "go") (EVar "srcOff0")) (EVar "dstOff0")) (EVar "n0"))))
(DTypeSig false "buildTail" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Bytes")))))
(DFunDef false "buildTail" ((PVar "msg") (PVar "len") (PVar "tailLen")) (EBlock (DoLet false false (PVar "size") (EApp (EVar "padLength") (EVar "tailLen"))) (DoLet false false (PVar "mb") (EApp (EVar "MB.make") (EVar "size"))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "blitBytesIntoMut") (EVar "msg")) (EBinOp "-" (EVar "len") (EVar "tailLen"))) (EVar "mb")) (ELit (LInt 0))) (EVar "tailLen"))) (DoExpr (EApp (EApp (EApp (EVar "MB.setInPlace") (EVar "tailLen")) (EAnnot (ELit (LInt 128)) (TyCon "U8"))) (EVar "mb"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "writeLenGo") (EVar "mb")) (EBinOp "-" (EVar "size") (ELit (LInt 8)))) (EBinOp "*" (EVar "len") (ELit (LInt 8)))) (ELit (LInt 0)))) (DoExpr (EApp (EVar "MB.freeze") (EVar "mb")))))
(DTypeSig false "processTail" (TyFun (TyCon "Bytes") (TyFun (TyCon "State") (TyCon "State"))))
(DFunDef false "processTail" ((PVar "tail") (PVar "st")) (EBlock (DoLet false false (PVar "numBlocks") (EBinOp "/" (EApp (EVar "B.length") (EVar "tail")) (ELit (LInt 64)))) (DoExpr (EApp (EApp (EApp (EApp (EVar "processFullBlocks") (EVar "tail")) (EVar "numBlocks")) (EVar "st")) (ELit (LInt 0))))))
(DTypeSig false "digestBytes" (TyFun (TyCon "State") (TyCon "Bytes")))
(DFunDef false "digestBytes" ((PTuple (PVar "h0") (PVar "h1") (PVar "h2") (PVar "h3") (PVar "h4"))) (EApp (EVar "B.concat") (EListLit (EApp (EVar "U32.toBytesBE") (EVar "h0")) (EApp (EVar "U32.toBytesBE") (EVar "h1")) (EApp (EVar "U32.toBytesBE") (EVar "h2")) (EApp (EVar "U32.toBytesBE") (EVar "h3")) (EApp (EVar "U32.toBytesBE") (EVar "h4")))))
(DTypeSig true "sha1" (TyFun (TyCon "Bytes") (TyCon "Bytes")))
(DFunDef false "sha1" ((PVar "msg")) (EBlock (DoLet false false (PVar "len") (EApp (EVar "B.length") (EVar "msg"))) (DoLet false false (PVar "numFull") (EBinOp "/" (EVar "len") (ELit (LInt 64)))) (DoLet false false (PVar "tailLen") (EBinOp "-" (EVar "len") (EBinOp "*" (EVar "numFull") (ELit (LInt 64))))) (DoLet false false (PVar "afterFull") (EApp (EApp (EApp (EApp (EVar "processFullBlocks") (EVar "msg")) (EVar "numFull")) (EVar "h0Init")) (ELit (LInt 0)))) (DoLet false false (PVar "tail") (EApp (EApp (EApp (EVar "buildTail") (EVar "msg")) (EVar "len")) (EVar "tailLen"))) (DoExpr (EApp (EVar "digestBytes") (EApp (EApp (EVar "processTail") (EVar "tail")) (EVar "afterFull"))))))
