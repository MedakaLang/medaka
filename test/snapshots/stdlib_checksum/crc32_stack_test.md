# META
source_lines=16
stages=DESUGAR,MARK
# SOURCE
-- Stack-depth tests for `stdlib/checksum/crc32.mdk`.
--
-- These sum a mebibyte, one step per byte, which the tree evaluator cannot
-- run: it has no tail-call optimisation and caps call depth at 25000.

import array.{makeWith}
import bytes.{fromArrayAssumeByteDomain}
import checksum.crc32.{digest}
import test.{expectEqual}

-- Byte i holds i mod 251. Python:
-- `zlib.crc32(bytes(i % 251 for i in range(1 << 20)))`.
test "one mebibyte" =
  expectEqual
    4010696788
    (digest (fromArrayAssumeByteDomain (makeWith 1048576 (i => i % 251))))
# DESUGAR
(DUse false (UseGroup ("array") ((mem "makeWith" false))))
(DUse false (UseGroup ("bytes") ((mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("checksum" "crc32") ((mem "digest" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "one mebibyte" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4010696788))) (EApp (EVar "digest") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "makeWith") (ELit (LInt 1048576))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 251)))))))))
# MARK
(DUse false (UseGroup ("array") ((mem "makeWith" false))))
(DUse false (UseGroup ("bytes") ((mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("checksum" "crc32") ((mem "digest" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "one mebibyte" (EApp (EApp (EVar "expectEqual") (ELit (LInt 4010696788))) (EApp (EVar "digest") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EApp (EVar "makeWith") (ELit (LInt 1048576))) (ELam ((PVar "i")) (EBinOp "%" (EVar "i") (ELit (LInt 251)))))))))
