# META
source_lines=17
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/base32.mdk` on an input longer than `medaka run`'s
-- call-depth limit.

import base32.{base32Encode}
import bytes.{fromArrayAssumeByteDomain}
import string as S
import test.{expectEqual}

-- # One hundred thousand bytes

-- The encoder returns on an input four times as long as the 25,000 frames
-- `medaka run` allows a call chain. By RFC 4648, five `A` bytes (40 bits)
-- encode as `ifaucqkb` in this module's lowercase alphabet.
test "base32Encode returns on 100000 bytes" =
  expectEqual
    (S.repeat 20000 "ifaucqkb")
    (base32Encode (fromArrayAssumeByteDomain (arrayMakeWith 100000 (_ => 65))))
# DESUGAR
(DUse false (UseGroup ("base32") ((mem "base32Encode" false))))
(DUse false (UseGroup ("bytes") ((mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "base32Encode returns on 100000 bytes" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "S.repeat") (ELit (LInt 20000))) (ELit (LString "ifaucqkb")))) (EApp (EVar "base32Encode") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 100000))) (ELam (PWild) (ELit (LInt 65))))))))
# MARK
(DUse false (UseGroup ("base32") ((mem "base32Encode" false))))
(DUse false (UseGroup ("bytes") ((mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "base32Encode returns on 100000 bytes" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "S.repeat") (ELit (LInt 20000))) (ELit (LString "ifaucqkb")))) (EApp (EVar "base32Encode") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 100000))) (ELam (PWild) (ELit (LInt 65))))))))
