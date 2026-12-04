# META
source_lines=29
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/base32.mdk` on an input longer than `medaka run`'s
-- call-depth limit.

import base32.{base32Decode, base32Encode}
import bytes.{fromArrayAssumeByteDomain, fromU8Array, toArray}
import string as S
import test.{expectAll, expectEqual}

-- # One hundred thousand bytes

-- The encoder returns on an input four times as long as the 25,000 frames
-- `medaka run` allows a call chain. By RFC 4648, five `A` bytes (40 bits)
-- encode as `ifaucqkb` in this module's lowercase alphabet.
test "base32Encode returns on 100000 bytes" =
  expectEqual
    (S.repeat 20000 "ifaucqkb")
    (base32Encode (fromArrayAssumeByteDomain (arrayMakeWith 100000 (_ => 65))))

-- The decoder reads the encoder's output back to the bytes it was given.
test "a short encoding decodes back" = expectAll [
  expectEqual
    (Ok [|65, 65, 65, 65, 65|])
    (map
      toArray
      (base32Decode (base32Encode (fromU8Array [|65, 65, 65, 65, 65|])))),
  expectEqual
    (Ok [||])
    (map toArray (base32Decode (base32Encode (fromU8Array [||])))),
]
# DESUGAR
(DUse false (UseGroup ("base32") ((mem "base32Decode" false) (mem "base32Encode" false))))
(DUse false (UseGroup ("bytes") ((mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTest false "base32Encode returns on 100000 bytes" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "S.repeat") (ELit (LInt 20000))) (ELit (LString "ifaucqkb")))) (EApp (EVar "base32Encode") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 100000))) (ELam (PWild) (ELit (LInt 65))))))))
(DTest false "a short encoding decodes back" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65))))) (EApp (EApp (EVar "map") (EVar "toArray")) (EApp (EVar "base32Decode") (EApp (EVar "base32Encode") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EApp (EVar "map") (EVar "toArray")) (EApp (EVar "base32Decode") (EApp (EVar "base32Encode") (EApp (EVar "fromU8Array") (EArrayLit)))))))))
# MARK
(DUse false (UseGroup ("base32") ((mem "base32Decode" false) (mem "base32Encode" false))))
(DUse false (UseGroup ("bytes") ((mem "fromArrayAssumeByteDomain" false) (mem "fromU8Array" false) (mem "toArray" false))))
(DUse false (UseAlias ("string") "S"))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false))))
(DTest false "base32Encode returns on 100000 bytes" (EApp (EApp (EVar "expectEqual") (EApp (EApp (EVar "S.repeat") (ELit (LInt 20000))) (ELit (LString "ifaucqkb")))) (EApp (EVar "base32Encode") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "arrayMakeWith") (ELit (LInt 100000))) (ELam (PWild) (ELit (LInt 65))))))))
(DTest false "a short encoding decodes back" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65))))) (EApp (EApp (EMethodRef "map") (EVar "toArray")) (EApp (EVar "base32Decode") (EApp (EVar "base32Encode") (EApp (EVar "fromU8Array") (EArrayLit (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)) (ELit (LInt 65)))))))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Ok") (EArrayLit))) (EApp (EApp (EMethodRef "map") (EVar "toArray")) (EApp (EVar "base32Decode") (EApp (EVar "base32Encode") (EApp (EVar "fromU8Array") (EArrayLit)))))))))
