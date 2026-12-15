# META
source_lines=17
stages=DESUGAR,MARK
# SOURCE
-- Stack-depth tests for `stdlib/bytes.mdk`.
--
-- These split a byte string into 200000 pieces, which the interpreter cannot
-- run: it has no tail-call optimisation and caps call depth at 25000. The
-- module is therefore rostered native-only in `test/stdlib_suite_test.mdk`.

import bytes as B
import bytes.{encodeUtf8}
import list.{take}
import string.{repeat}
import test.{expectEqual}

test "split of 200000 lines in one byte string gives every line" =
  let pieces = B.split (encodeUtf8 "\n") (encodeUtf8 (repeat 200000 "ab\n"))
  expectEqual
    (200001, encodeUtf8 "ab")
    (length pieces, B.concat (take 1 pieces))
# DESUGAR
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "split of 200000 lines in one byte string gives every line" (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "B.split") (EApp (EVar "encodeUtf8") (ELit (LString "\n")))) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "ab\n")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 200001)) (EApp (EVar "encodeUtf8") (ELit (LString "ab"))))) (ETuple (EApp (EVar "length") (EVar "pieces")) (EApp (EVar "B.concat") (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "pieces"))))))))
# MARK
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("bytes") ((mem "encodeUtf8" false))))
(DUse false (UseGroup ("list") ((mem "take" false))))
(DUse false (UseGroup ("string") ((mem "repeat" false))))
(DUse false (UseGroup ("test") ((mem "expectEqual" false))))
(DTest false "split of 200000 lines in one byte string gives every line" (EBlock (DoLet false false (PVar "pieces") (EApp (EApp (EVar "B.split") (EApp (EVar "encodeUtf8") (ELit (LString "\n")))) (EApp (EVar "encodeUtf8") (EApp (EApp (EVar "repeat") (ELit (LInt 200000))) (ELit (LString "ab\n")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (ETuple (ELit (LInt 200001)) (EApp (EVar "encodeUtf8") (ELit (LString "ab"))))) (ETuple (EApp (EMethodRef "length") (EVar "pieces")) (EApp (EVar "B.concat") (EApp (EApp (EVar "take") (ELit (LInt 1))) (EVar "pieces"))))))))
