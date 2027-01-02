# META
source_lines=14
stages=DESUGAR,MARK
# SOURCE
{- | Faster SHA-256, for data that is not secret.

   `digest` returns the same 32-byte digest as `crypto.sha256.digest`. It is
   computed in the runtime, which makes no constant-time promise, so code that
   hashes secret material (HMAC, signing) uses `crypto.sha256.digest`, the
   audited Medaka implementation, and never this module. -}

import bytes.{Bytes, adoptByteBlockUnsafe, lendByteBlockUnsafe}

{- | The 32-byte SHA-256 digest of `msg`, computed natively. -}
export
digest : Bytes -> Bytes
-- lint-disable-next-line rule-stdlib-reimpl
digest msg = adoptByteBlockUnsafe (sha256Native (lendByteBlockUnsafe msg))
# DESUGAR
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DTypeSig true "digest" (TyFun (TyCon "Bytes") (TyCon "Bytes")))
(DFunDef false "digest" ((PVar "msg")) (EApp (EVar "adoptByteBlockUnsafe") (EApp (EVar "sha256Native") (EApp (EVar "lendByteBlockUnsafe") (EVar "msg")))))
# MARK
(DUse false (UseGroup ("bytes") ((mem "Bytes" false) (mem "adoptByteBlockUnsafe" false) (mem "lendByteBlockUnsafe" false))))
(DTypeSig true "digest" (TyFun (TyCon "Bytes") (TyCon "Bytes")))
(DFunDef false "digest" ((PVar "msg")) (EApp (EVar "adoptByteBlockUnsafe") (EApp (EVar "sha256Native") (EApp (EVar "lendByteBlockUnsafe") (EVar "msg")))))
