# META
source_lines=10
stages=DESUGAR,MARK
# SOURCE
-- Tests for the integer clock in `stdlib/time.mdk`.

import time.{nowEpochMillis, nowEpochSeconds}
import test.{expectAll, expectAtMost}

test "nowEpochMillis agrees with nowEpochSeconds to within one second" =
  let secs = nowEpochSeconds ()
  let ms = nowEpochMillis ()
  let diff = ms / 1000 - secs
  expectAll [expectAtMost 1 diff, expectAtMost 1 (0 - diff)]
# DESUGAR
(DUse false (UseGroup ("time") ((mem "nowEpochMillis" false) (mem "nowEpochSeconds" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false))))
(DTest false "nowEpochMillis agrees with nowEpochSeconds to within one second" (EBlock (DoLet false false (PVar "secs") (EApp (EVar "nowEpochSeconds") (ELit LUnit))) (DoLet false false (PVar "ms") (EApp (EVar "nowEpochMillis") (ELit LUnit))) (DoLet false false (PVar "diff") (EBinOp "-" (EBinOp "/" (EVar "ms") (ELit (LInt 1000))) (EVar "secs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (ELit (LInt 1))) (EVar "diff")) (EApp (EApp (EVar "expectAtMost") (ELit (LInt 1))) (EBinOp "-" (ELit (LInt 0)) (EVar "diff"))))))))
# MARK
(DUse false (UseGroup ("time") ((mem "nowEpochMillis" false) (mem "nowEpochSeconds" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectAtMost" false))))
(DTest false "nowEpochMillis agrees with nowEpochSeconds to within one second" (EBlock (DoLet false false (PVar "secs") (EApp (EVar "nowEpochSeconds") (ELit LUnit))) (DoLet false false (PVar "ms") (EApp (EVar "nowEpochMillis") (ELit LUnit))) (DoLet false false (PVar "diff") (EBinOp "-" (EBinOp "/" (EVar "ms") (ELit (LInt 1000))) (EVar "secs"))) (DoExpr (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectAtMost") (ELit (LInt 1))) (EVar "diff")) (EApp (EApp (EVar "expectAtMost") (ELit (LInt 1))) (EBinOp "-" (ELit (LInt 0)) (EVar "diff"))))))))
