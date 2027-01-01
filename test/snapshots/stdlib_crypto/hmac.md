# META
source_lines=173
stages=DESUGAR,MARK
# SOURCE
{- | HMAC-SHA-256 (RFC 2104) over byte strings.

   A key and a message are each `Bytes`, and the result is the 32-byte
   authentication tag. The key may be any length. A key longer than the
   64-byte block is hashed down to its digest first, and a shorter one is
   padded with zero bytes on the right.

   > sha256 (encodeUtf8 "key") (encodeUtf8 "The quick brown fox jumps over the lazy dog") == fromU8Array [|0xf7, 0xbc, 0x83, 0xf4, 0x30, 0x53, 0x84, 0x24, 0xb1, 0x32, 0x98, 0xe6, 0xaa, 0x6f, 0xb1, 0x43, 0xef, 0x4d, 0x59, 0xa1, 0x49, 0x46, 0x17, 0x59, 0x97, 0x47, 0x9d, 0xbc, 0x2d, 0x1a, 0x3c, 0xd8|]
   True -}

import bytes.{
  Bytes,
  adoptByteBlockUnsafe,
  concat,
  encodeUtf8,
  fromU8Array,
  lendByteBlockUnsafe,
}
import crypto.sha256 as Sha256
import bytes as B
import u8 as U8

ctEqAccum : Bytes -> Bytes -> Int -> Int -> Int
ctEqAccum a b i acc =
  if i >= B.length a then
    acc
  else
    ctEqAccum a b (i + 1) (bitOr acc (bitXor (U8.toInt a[i]) (U8.toInt b[i])))

{- | Whether two byte strings contain the same bytes.

   Unequal lengths return `False`. Equal-length inputs visit every byte
   position without returning early based on the contents.

   > ctEq (encodeUtf8 "Hi") (encodeUtf8 "Hi")
   True -}
export
ctEq : Bytes -> Bytes -> Bool
ctEq a b = if B.length a /= B.length b then False else ctEqAccum a b 0 0 == 0

-- > ctEq (fromU8Array [|1, 2, 3|]) (fromU8Array [|9, 2, 3|])
-- False
-- > ctEq (fromU8Array [|1, 2, 3|]) (fromU8Array [|1, 2, 4|])
-- False
-- > ctEq (fromU8Array [||]) (fromU8Array [||])
-- True
-- > ctEq (fromU8Array [|1, 2, 3|]) (fromU8Array [|1, 2, 3, 4|])
-- False

-- The SHA-256 block size, which is what the ipad/opad are padded to and the
-- length above which RFC 2104 §2 hashes the key down.
blockBytes : Int
blockBytes = 64

fillPad : ByteBlock -> Int -> Int -> Unit
fillPad out pad i =
  if i >= blockBytes then
    ()
  else
    let () = byteBlockSetUnsafe i pad out
    fillPad out pad (i + 1)

fillKeyPad : ByteBlock -> ByteBlock -> Int -> Int -> Unit
fillKeyPad key out pad i =
  if i >= byteBlockLength key then
    ()
  else
    let () = byteBlockSetUnsafe i (bitXor (byteBlockGetUnsafe i key) pad) out
    fillKeyPad key out pad (i + 1)

-- `key` is already normalized to at most `blockBytes`, so the tail of the
-- block keeps the raw pad byte: that is the zero-padding of RFC 2104 §2
-- xored with the pad, which is the pad itself.
keyPad : Bytes -> Int -> Bytes
keyPad key pad =
  let out = byteBlockMake blockBytes
  let () = fillPad out pad 0
  let () = fillKeyPad (lendByteBlockUnsafe key) out pad 0
  adoptByteBlockUnsafe out

-- The two entries below are one key schedule written twice rather than once
-- over a hash parameter, and the duplication is load-bearing. Passing the
-- hash as a function value makes every SHA-256 call indirect, and
-- `pds/test/constant_time_signing.sh` audits the signing closure by walking
-- direct `call` edges in the emitted IR: under a hash parameter the whole of
-- SHA-256 drops out of the closure it can see. Keep both bodies direct.

{- | The 32-byte HMAC-SHA-256 tag of `message` under `key`.

   `key` may be any length, including empty.

   The tag of a request lets its receiver check that it was sent by someone who
   has the key. Compare tags with `ctEq`:

   ```medaka
   import bytes.{Bytes, encodeUtf8}
   import crypto.hmac as Hmac

   isGenuine : Bytes -> String -> Bytes -> Bool
   isGenuine key body tag = Hmac.ctEq tag (Hmac.sha256 key (encodeUtf8 body))
   ``` -}
export
sha256 : Bytes -> Bytes -> Bytes
sha256 key message =
  let normalized = if B.length key > blockBytes then Sha256.digest key else key
  let inner = Sha256.digest (concat [keyPad normalized 0x36, message])
  Sha256.digest (concat [keyPad normalized 0x5c, inner])

-- RFC 4231 test case 1, and the same message under the key lengths that
-- bracket the schedule's two branches: empty, just under and just over the
-- 32-byte digest width, exactly one block, and one byte past a block (the
-- first length RFC 2104 hashes down).
-- > sha256 (fromU8Array (arrayMake 20 0x0b)) (encodeUtf8 "Hi There") == fromU8Array [|0xb0, 0x34, 0x4c, 0x61, 0xd8, 0xdb, 0x38, 0x53, 0x5c, 0xa8, 0xaf, 0xce, 0xaf, 0x0b, 0xf1, 0x2b, 0x88, 0x1d, 0xc2, 0x00, 0xc9, 0x83, 0x3d, 0xa7, 0x26, 0xe9, 0x37, 0x6c, 0x2e, 0x32, 0xcf, 0xf7|]
-- True
-- > sha256 (fromU8Array [||]) (encodeUtf8 "Hi There") == fromU8Array [|0xe4, 0x84, 0x11, 0x26, 0x27, 0x15, 0xc8, 0x37, 0x0c, 0xd5, 0xe7, 0xbf, 0x8e, 0x82, 0xbe, 0xf5, 0x3b, 0xd5, 0x37, 0x12, 0xd0, 0x07, 0xf3, 0x42, 0x93, 0x51, 0x84, 0x3b, 0x77, 0xc7, 0xbb, 0x9b|]
-- True
-- > sha256 (fromU8Array (arrayMake 31 0x0b)) (encodeUtf8 "Hi There") == fromU8Array [|0x5d, 0x9f, 0xc5, 0x96, 0x13, 0x3a, 0x66, 0x0d, 0xb7, 0x1c, 0x96, 0xf4, 0x67, 0xe0, 0xb8, 0x59, 0xd4, 0xf2, 0x83, 0x7b, 0x51, 0xc5, 0x06, 0x71, 0x41, 0x74, 0xd2, 0x73, 0x2a, 0xf8, 0x1a, 0x26|]
-- True
-- > sha256 (fromU8Array (arrayMake 32 0x0b)) (encodeUtf8 "Hi There") == fromU8Array [|0x19, 0x8a, 0x60, 0x7e, 0xb4, 0x4b, 0xfb, 0xc6, 0x99, 0x03, 0xa0, 0xf1, 0xcf, 0x2b, 0xbd, 0xc5, 0xba, 0x0a, 0xa3, 0xf3, 0xd9, 0xae, 0x3c, 0x1c, 0x7a, 0x3b, 0x16, 0x96, 0xa0, 0xb6, 0x8c, 0xf7|]
-- True
-- > sha256 (fromU8Array (arrayMake 64 0x0b)) (encodeUtf8 "Hi There") == fromU8Array [|0x21, 0xcd, 0x58, 0x6a, 0xec, 0xa0, 0x57, 0x9d, 0x99, 0xa1, 0xc9, 0x38, 0x12, 0x7c, 0x92, 0x52, 0x5a, 0x37, 0x1f, 0x80, 0x7b, 0xc5, 0xba, 0x6e, 0xb7, 0x8b, 0xc8, 0x25, 0xbd, 0x4f, 0x2b, 0xe3|]
-- True
-- > sha256 (fromU8Array (arrayMake 65 0x0b)) (encodeUtf8 "Hi There") == fromU8Array [|0x72, 0x7b, 0x82, 0xfb, 0xa2, 0x64, 0x39, 0x3c, 0x5d, 0x67, 0xfd, 0x6d, 0x6a, 0xd7, 0x83, 0xe9, 0x01, 0x9a, 0x1f, 0xa6, 0xa8, 0x57, 0xfc, 0xcb, 0x70, 0xf5, 0x85, 0x2f, 0x04, 0xbe, 0x5d, 0x5d|]
-- True

{- | An HMAC-SHA-256 key with both padded blocks' compressions already
   folded in.

   Build one with `sha256Key` and compute tags with
   `sha256WithKey`. Worth it for a caller that computes many tags
   under the same key, such as PBKDF2's per-iteration folding: each
   `sha256WithKey` call then costs only the message-dependent tail of
   the inner and outer hash, two SHA-256 compressions for a message that
   fits in the tag's own 32 bytes, instead of `sha256`'s four. -}
export data HmacSha256Key =
  HmacSha256Key (U32, U32, U32, U32, U32, U32, U32, U32) (U32, U32, U32, U32, U32, U32, U32, U32)

{- | Precomputes the ipad/opad compressions for `key`, once. -}
export
sha256Key : Bytes -> HmacSha256Key
sha256Key key =
  let normalized = if B.length key > blockBytes then Sha256.digest key else key
  HmacSha256Key
    (Sha256.foldKeyBlock (keyPad normalized 0x36))
    (Sha256.foldKeyBlock (keyPad normalized 0x5c))

{- | The 32-byte HMAC-SHA-256 tag of `message` under `key`.

   Byte-for-byte the same tag `sha256` gives for the same key and
   message.

   ```medaka
   import bytes.{Bytes}
   import crypto.hmac as Hmac

   -- The tags of many messages under one key.
   tags : Bytes -> List Bytes -> List Bytes
   tags key messages =
     let ready = Hmac.sha256Key key
     map (Hmac.sha256WithKey ready) messages
   ``` -}
export
sha256WithKey : HmacSha256Key -> Bytes -> Bytes
sha256WithKey (HmacSha256Key innerStart outerStart) message =
  let inner = Sha256.resumeFrom innerStart blockBytes message
  Sha256.resumeFrom outerStart blockBytes inner

-- > let key = sha256Key (fromU8Array (arrayMake 20 0x0b)) in sha256WithKey key (encodeUtf8 "Hi There") == sha256 (fromU8Array (arrayMake 20 0x0b)) (encodeUtf8 "Hi There")
-- True
-- > let key = sha256Key (fromU8Array [||]) in sha256WithKey key (encodeUtf8 "Hi There") == sha256 (fromU8Array [||]) (encodeUtf8 "Hi There")
-- True
-- > let key = sha256Key (fromU8Array (arrayMake 65 0x0b)) in sha256WithKey key (encodeUtf8 "Hi There") == sha256 (fromU8Array (arrayMake 65 0x0b)) (encodeUtf8 "Hi There")
-- True
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "concat" false) (mem "encodeUtf8" false) (mem "fromU8Array" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("crypto" "sha256") "Sha256"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "ctEqAccum" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "ctEqAccum" ((PVar "a") (PVar "b") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "B.length") (EVar "a"))) (EVar "acc") (EApp (EApp (EApp (EApp (EVar "ctEqAccum") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "bitOr") (EVar "acc")) (EApp (EApp (EVar "bitXor") (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "a")) (EVar "i")))) (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "b")) (EVar "i"))))))))
(DTypeSig true "ctEq" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bytes") (TyCon "Bool"))))
(DFunDef false "ctEq" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "B.length") (EVar "a")) (EApp (EVar "B.length") (EVar "b"))) (EVar "False") (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "ctEqAccum") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "blockBytes" (TyCon "Int"))
(DFunDef false "blockBytes" () (ELit (LInt 64)))
(DTypeSig false "fillPad" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "fillPad" ((PVar "out") (PVar "pad") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "blockBytes")) (ELit LUnit) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "i")) (EVar "pad")) (EVar "out"))) (DoExpr (EApp (EApp (EApp (EVar "fillPad") (EVar "out")) (EVar "pad")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "fillKeyPad" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "fillKeyPad" ((PVar "key") (PVar "out") (PVar "pad") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "key"))) (ELit LUnit) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "i")) (EApp (EApp (EVar "bitXor") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "key"))) (EVar "pad"))) (EVar "out"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fillKeyPad") (EVar "key")) (EVar "out")) (EVar "pad")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "keyPad" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyCon "Bytes"))))
(DFunDef false "keyPad" ((PVar "key") (PVar "pad")) (EBlock (DoLet false false (PVar "out") (EApp (EVar "byteBlockMake") (EVar "blockBytes"))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "fillPad") (EVar "out")) (EVar "pad")) (ELit (LInt 0)))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EApp (EVar "fillKeyPad") (EApp (EVar "lendByteBlockUnsafe") (EVar "key"))) (EVar "out")) (EVar "pad")) (ELit (LInt 0)))) (DoExpr (EApp (EVar "adoptByteBlockUnsafe") (EVar "out")))))
(DTypeSig true "sha256" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bytes") (TyCon "Bytes"))))
(DFunDef false "sha256" ((PVar "key") (PVar "message")) (EBlock (DoLet false false (PVar "normalized") (EIf (EBinOp ">" (EApp (EVar "B.length") (EVar "key")) (EVar "blockBytes")) (EApp (EVar "Sha256.digest") (EVar "key")) (EVar "key"))) (DoLet false false (PVar "inner") (EApp (EVar "Sha256.digest") (EApp (EVar "concat") (EListLit (EApp (EApp (EVar "keyPad") (EVar "normalized")) (ELit (LInt 54))) (EVar "message"))))) (DoExpr (EApp (EVar "Sha256.digest") (EApp (EVar "concat") (EListLit (EApp (EApp (EVar "keyPad") (EVar "normalized")) (ELit (LInt 92))) (EVar "inner")))))))
(DData Abstract "HmacSha256Key" () ((variant "HmacSha256Key" (ConPos (TyTuple (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32")) (TyTuple (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32"))))) ())
(DTypeSig true "sha256Key" (TyFun (TyCon "Bytes") (TyCon "HmacSha256Key")))
(DFunDef false "sha256Key" ((PVar "key")) (EBlock (DoLet false false (PVar "normalized") (EIf (EBinOp ">" (EApp (EVar "B.length") (EVar "key")) (EVar "blockBytes")) (EApp (EVar "Sha256.digest") (EVar "key")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "HmacSha256Key") (EApp (EVar "Sha256.foldKeyBlock") (EApp (EApp (EVar "keyPad") (EVar "normalized")) (ELit (LInt 54))))) (EApp (EVar "Sha256.foldKeyBlock") (EApp (EApp (EVar "keyPad") (EVar "normalized")) (ELit (LInt 92))))))))
(DTypeSig true "sha256WithKey" (TyFun (TyCon "HmacSha256Key") (TyFun (TyCon "Bytes") (TyCon "Bytes"))))
(DFunDef false "sha256WithKey" ((PCon "HmacSha256Key" (PVar "innerStart") (PVar "outerStart")) (PVar "message")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "Sha256.resumeFrom") (EVar "innerStart")) (EVar "blockBytes")) (EVar "message"))) (DoExpr (EApp (EApp (EApp (EVar "Sha256.resumeFrom") (EVar "outerStart")) (EVar "blockBytes")) (EVar "inner")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "concat" false) (mem "encodeUtf8" false) (mem "fromU8Array" false) (mem "lendByteBlockUnsafe" false))))
(DUse false (UseAlias ("crypto" "sha256") "Sha256"))
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseAlias ("u8") "U8"))
(DTypeSig false "ctEqAccum" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Int"))))))
(DFunDef false "ctEqAccum" ((PVar "a") (PVar "b") (PVar "i") (PVar "acc")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "B.length") (EVar "a"))) (EVar "acc") (EApp (EApp (EApp (EApp (EVar "ctEqAccum") (EVar "a")) (EVar "b")) (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EApp (EVar "bitOr") (EVar "acc")) (EApp (EApp (EVar "bitXor") (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "a")) (EVar "i")))) (EApp (EVar "U8.toInt") (EApp (EApp (EVar "$core.index") (EVar "b")) (EVar "i"))))))))
(DTypeSig true "ctEq" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bytes") (TyCon "Bool"))))
(DFunDef false "ctEq" ((PVar "a") (PVar "b")) (EIf (EBinOp "/=" (EApp (EVar "B.length") (EVar "a")) (EApp (EVar "B.length") (EVar "b"))) (EVar "False") (EBinOp "==" (EApp (EApp (EApp (EApp (EVar "ctEqAccum") (EVar "a")) (EVar "b")) (ELit (LInt 0))) (ELit (LInt 0))) (ELit (LInt 0)))))
(DTypeSig false "blockBytes" (TyCon "Int"))
(DFunDef false "blockBytes" () (ELit (LInt 64)))
(DTypeSig false "fillPad" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit")))))
(DFunDef false "fillPad" ((PVar "out") (PVar "pad") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EVar "blockBytes")) (ELit LUnit) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "i")) (EVar "pad")) (EVar "out"))) (DoExpr (EApp (EApp (EApp (EVar "fillPad") (EVar "out")) (EVar "pad")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "fillKeyPad" (TyFun (TyCon "ByteBlock") (TyFun (TyCon "ByteBlock") (TyFun (TyCon "Int") (TyFun (TyCon "Int") (TyCon "Unit"))))))
(DFunDef false "fillKeyPad" ((PVar "key") (PVar "out") (PVar "pad") (PVar "i")) (EIf (EBinOp ">=" (EVar "i") (EApp (EVar "byteBlockLength") (EVar "key"))) (ELit LUnit) (EBlock (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "byteBlockSetUnsafe") (EVar "i")) (EApp (EApp (EVar "bitXor") (EApp (EApp (EVar "byteBlockGetUnsafe") (EVar "i")) (EVar "key"))) (EVar "pad"))) (EVar "out"))) (DoExpr (EApp (EApp (EApp (EApp (EVar "fillKeyPad") (EVar "key")) (EVar "out")) (EVar "pad")) (EBinOp "+" (EVar "i") (ELit (LInt 1))))))))
(DTypeSig false "keyPad" (TyFun (TyCon "Bytes") (TyFun (TyCon "Int") (TyCon "Bytes"))))
(DFunDef false "keyPad" ((PVar "key") (PVar "pad")) (EBlock (DoLet false false (PVar "out") (EApp (EVar "byteBlockMake") (EVar "blockBytes"))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EVar "fillPad") (EVar "out")) (EVar "pad")) (ELit (LInt 0)))) (DoLet false false (PLit LUnit) (EApp (EApp (EApp (EApp (EVar "fillKeyPad") (EApp (EVar "lendByteBlockUnsafe") (EVar "key"))) (EVar "out")) (EVar "pad")) (ELit (LInt 0)))) (DoExpr (EApp (EVar "adoptByteBlockUnsafe") (EVar "out")))))
(DTypeSig true "sha256" (TyFun (TyCon "Bytes") (TyFun (TyCon "Bytes") (TyCon "Bytes"))))
(DFunDef false "sha256" ((PVar "key") (PVar "message")) (EBlock (DoLet false false (PVar "normalized") (EIf (EBinOp ">" (EApp (EVar "B.length") (EVar "key")) (EVar "blockBytes")) (EApp (EVar "Sha256.digest") (EVar "key")) (EVar "key"))) (DoLet false false (PVar "inner") (EApp (EVar "Sha256.digest") (EApp (EVar "concat") (EListLit (EApp (EApp (EVar "keyPad") (EVar "normalized")) (ELit (LInt 54))) (EVar "message"))))) (DoExpr (EApp (EVar "Sha256.digest") (EApp (EVar "concat") (EListLit (EApp (EApp (EVar "keyPad") (EVar "normalized")) (ELit (LInt 92))) (EVar "inner")))))))
(DData Abstract "HmacSha256Key" () ((variant "HmacSha256Key" (ConPos (TyTuple (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32")) (TyTuple (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32") (TyCon "U32"))))) ())
(DTypeSig true "sha256Key" (TyFun (TyCon "Bytes") (TyCon "HmacSha256Key")))
(DFunDef false "sha256Key" ((PVar "key")) (EBlock (DoLet false false (PVar "normalized") (EIf (EBinOp ">" (EApp (EVar "B.length") (EVar "key")) (EVar "blockBytes")) (EApp (EVar "Sha256.digest") (EVar "key")) (EVar "key"))) (DoExpr (EApp (EApp (EVar "HmacSha256Key") (EApp (EVar "Sha256.foldKeyBlock") (EApp (EApp (EVar "keyPad") (EVar "normalized")) (ELit (LInt 54))))) (EApp (EVar "Sha256.foldKeyBlock") (EApp (EApp (EVar "keyPad") (EVar "normalized")) (ELit (LInt 92))))))))
(DTypeSig true "sha256WithKey" (TyFun (TyCon "HmacSha256Key") (TyFun (TyCon "Bytes") (TyCon "Bytes"))))
(DFunDef false "sha256WithKey" ((PCon "HmacSha256Key" (PVar "innerStart") (PVar "outerStart")) (PVar "message")) (EBlock (DoLet false false (PVar "inner") (EApp (EApp (EApp (EVar "Sha256.resumeFrom") (EVar "innerStart")) (EVar "blockBytes")) (EVar "message"))) (DoExpr (EApp (EApp (EApp (EVar "Sha256.resumeFrom") (EVar "outerStart")) (EVar "blockBytes")) (EVar "inner")))))
