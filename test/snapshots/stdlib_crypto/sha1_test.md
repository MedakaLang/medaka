# META
source_lines=25
stages=DESUGAR,MARK
# SOURCE
-- Tests for `crypto.sha1.digest` against published SHA-1 digests. The message
-- "abc" and the 448-bit two-block message are the SHA-1 examples in RFC 3174
-- §7.3 and in NIST's published SHA-1 examples. The digest of the empty message
-- is the `Len = 0` vector of NIST CAVP `SHA1ShortMsg.rsp` (SHAVS). Every
-- expected value is the published digest, never one captured from this
-- implementation.

import bytes.{encodeUtf8}
import crypto.sha1.{digest}
import hex as Hex
import test.{expectEqual}

digestHex : String -> String
digestHex s = Hex.encode (digest (encodeUtf8 s))

test "sha1 of the empty message" =
  expectEqual "da39a3ee5e6b4b0d3255bfef95601890afd80709" (digestHex "")

test "sha1 of abc" =
  expectEqual "a9993e364706816aba3e25717850c26c9cd0d89d" (digestHex "abc")

test "sha1 of the 448-bit two-block message" =
  expectEqual
    "84983e441c3bd26ebaae4aa1f95129e5e54670f1"
    (digestHex "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
# DESUGAR
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseGroup ("crypto" "sha1") ((mem "digest" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTypeSig false "digestHex" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "digestHex" ((PVar "s")) (EApp (EVar "Hex.encode") (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (EVar "s")))))
(DTest false "sha1 of the empty message" (EApp (EApp (EVar "expectEqual") (ELit (LString "da39a3ee5e6b4b0d3255bfef95601890afd80709"))) (EApp (EVar "digestHex") (ELit (LString "")))))
(DTest false "sha1 of abc" (EApp (EApp (EVar "expectEqual") (ELit (LString "a9993e364706816aba3e25717850c26c9cd0d89d"))) (EApp (EVar "digestHex") (ELit (LString "abc")))))
(DTest false "sha1 of the 448-bit two-block message" (EApp (EApp (EVar "expectEqual") (ELit (LString "84983e441c3bd26ebaae4aa1f95129e5e54670f1"))) (EApp (EVar "digestHex") (ELit (LString "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")))))
# MARK
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseGroup ("crypto" "sha1") ((mem "digest" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTypeSig false "digestHex" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "digestHex" ((PVar "s")) (EApp (EVar "Hex.encode") (EApp (EVar "digest") (EApp (EVar "encodeUtf8") (EVar "s")))))
(DTest false "sha1 of the empty message" (EApp (EApp (EVar "expectEqual") (ELit (LString "da39a3ee5e6b4b0d3255bfef95601890afd80709"))) (EApp (EVar "digestHex") (ELit (LString "")))))
(DTest false "sha1 of abc" (EApp (EApp (EVar "expectEqual") (ELit (LString "a9993e364706816aba3e25717850c26c9cd0d89d"))) (EApp (EVar "digestHex") (ELit (LString "abc")))))
(DTest false "sha1 of the 448-bit two-block message" (EApp (EApp (EVar "expectEqual") (ELit (LString "84983e441c3bd26ebaae4aa1f95129e5e54670f1"))) (EApp (EVar "digestHex") (ELit (LString "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")))))
