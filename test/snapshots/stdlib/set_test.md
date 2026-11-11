# META
source_lines=15
stages=DESUGAR,MARK
# SOURCE
-- Tests for the `Hashable (Set a)` impl in `stdlib/set.mdk`.

import set as S
import hash_map as HM
import test.{expectEqual, expectNotEqual}

test "Hashable Set: equal sets built in different orders hash equal" =
  expectEqual (hash (S.fromList [1, 2, 3])) (hash (S.fromList [3, 1, 2, 2]))

test "Hashable Set: different elements hash differently" =
  expectNotEqual (hash (S.fromList [1, 2])) (hash (S.fromList [1, 3]))

test "Hashable Set: a Set is a usable HashMap key" =
  let t = HM.fromList [(S.fromList [1, 2], "x")]
  expectEqual (Some "x") (HM.get (S.fromList [2, 1]) t)
# DESUGAR
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTest false "Hashable Set: equal sets built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))))))
(DTest false "Hashable Set: different elements hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EVar "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "Hashable Set: a Set is a usable HashMap key" (EBlock (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELit (LString "x")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "HM.get") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (EVar "t"))))))
# MARK
(DUse false (UseAlias ("set") "S"))
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseGroup ("test") ((mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTest false "Hashable Set: equal sets built in different orders hash equal" (EApp (EApp (EVar "expectEqual") (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 3)))))) (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 3)) (ELit (LInt 1)) (ELit (LInt 2)) (ELit (LInt 2)))))))
(DTest false "Hashable Set: different elements hash differently" (EApp (EApp (EVar "expectNotEqual") (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))))) (EApp (EMethodRef "hash") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 3)))))))
(DTest false "Hashable Set: a Set is a usable HashMap key" (EBlock (DoLet false false (PVar "t") (EApp (EVar "HM.fromList") (EListLit (ETuple (EApp (EVar "S.fromList") (EListLit (ELit (LInt 1)) (ELit (LInt 2)))) (ELit (LString "x")))))) (DoExpr (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "x")))) (EApp (EApp (EVar "HM.get") (EApp (EVar "S.fromList") (EListLit (ELit (LInt 2)) (ELit (LInt 1))))) (EVar "t"))))))
