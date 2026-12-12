# META
source_lines=69
stages=DESUGAR,MARK
# SOURCE
-- These rows read OS entropy, which the interpreter's `medaka test` does not provide, so this file runs natively.

import bytes as B
import random.{bytes, secureBytes, secureToken}
import string.{toChars}
import test.{expectAll, expectEqual, expectNotEqual, expectTrue}

-- # Secure bytes and tokens

test "secureBytes has the length it was asked for" = expectAll [
  expectEqual 0 (B.length (secureBytes 0)),
  expectEqual 0 (B.length (secureBytes (-3))),
  expectEqual 1 (B.length (secureBytes 1)),
  expectEqual 1000 (B.length (secureBytes 1000)),
]

test "secureBytes does not repeat under a seed" =
  let original = randomState ()
  setSeed 7
  let a = secureBytes 32
  restoreRandomState original
  setSeed 7
  let b = secureBytes 32
  restoreRandomState original
  expectNotEqual a b

test "secureBytes and secureToken leave the seeded stream where it was" =
  let unmoved =
    let original = randomState ()
    setSeed 42
    let before = randomState ()
    let n = B.length (secureBytes 32)
    let t = secureToken 8
    let after = randomState ()
    restoreRandomState original
    before == after && n == 32 && stringLength t == 11
  expectTrue unmoved

urlSafe : Char -> Bool
urlSafe c =
  c >= 'a' && c <= 'z'
    || c >= 'A' && c <= 'Z'
    || c >= '0' && c <= '9'
    || c == '-'
    || c == '_'

prop "secureToken is URL-safe and ceil(4n/3) characters long" (k : Int) =
  let n = k % 100
  let token = secureToken n
  stringLength token == (if n <= 0 then 0 else (4 * n + 2) / 3)
    && all urlSafe (toChars token)

test "secureToken of no bytes is empty" = expectAll [
  expectEqual "" (secureToken 0),
  expectEqual "" (secureToken (-1)),
]

-- # The size the module promises under `medaka run`

big : Int
big = 100000

test "bytes of 100000 and secureBytes of 100000 have that length" = expectAll [
  expectEqual big (B.length (bytes big)),
  expectEqual big (B.length (secureBytes big)),
]

test "secureToken of 12000 bytes is 16000 characters" =
  expectEqual 16000 (stringLength (secureToken 12000))
# DESUGAR
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("random") ((mem "bytes" false) (mem "secureBytes" false) (mem "secureToken" false))))
(DUse false (UseGroup ("string") ((mem "toChars" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTest false "secureBytes has the length it was asked for" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (EUnOp "-" (ELit (LInt 3)))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (ELit (LInt 1000))))))))
(DTest false "secureBytes does not repeat under a seed" (EBlock (DoLet false false (PVar "original") (EApp (EVar "randomState") (ELit LUnit))) (DoExpr (EApp (EVar "setSeed") (ELit (LInt 7)))) (DoLet false false (PVar "a") (EApp (EVar "secureBytes") (ELit (LInt 32)))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "original"))) (DoExpr (EApp (EVar "setSeed") (ELit (LInt 7)))) (DoLet false false (PVar "b") (EApp (EVar "secureBytes") (ELit (LInt 32)))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "original"))) (DoExpr (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EVar "b")))))
(DTest false "secureBytes and secureToken leave the seeded stream where it was" (EBlock (DoLet false false (PVar "unmoved") (EBlock (DoLet false false (PVar "original") (EApp (EVar "randomState") (ELit LUnit))) (DoExpr (EApp (EVar "setSeed") (ELit (LInt 42)))) (DoLet false false (PVar "before") (EApp (EVar "randomState") (ELit LUnit))) (DoLet false false (PVar "n") (EApp (EVar "B.length") (EApp (EVar "secureBytes") (ELit (LInt 32))))) (DoLet false false (PVar "t") (EApp (EVar "secureToken") (ELit (LInt 8)))) (DoLet false false (PVar "after") (EApp (EVar "randomState") (ELit LUnit))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "original"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "before") (EVar "after")) (EBinOp "==" (EVar "n") (ELit (LInt 32)))) (EBinOp "==" (EApp (EVar "stringLength") (EVar "t")) (ELit (LInt 11))))))) (DoExpr (EApp (EVar "expectTrue") (EVar "unmoved")))))
(DTypeSig false "urlSafe" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "urlSafe" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "z")))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DProp false "secureToken is URL-safe and ceil(4n/3) characters long" ((pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EBinOp "%" (EVar "k") (ELit (LInt 100)))) (DoLet false false (PVar "token") (EApp (EVar "secureToken") (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "token")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 4)) (EVar "n")) (ELit (LInt 2))) (ELit (LInt 3))))) (EApp (EApp (EVar "all") (EVar "urlSafe")) (EApp (EVar "toChars") (EVar "token")))))))
(DTest false "secureToken of no bytes is empty" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "secureToken") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "secureToken") (EUnOp "-" (ELit (LInt 1))))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "bytes of 100000 and secureBytes of 100000 have that length" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "B.length") (EApp (EVar "bytes") (EVar "big")))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (EVar "big")))))))
(DTest false "secureToken of 12000 bytes is 16000 characters" (EApp (EApp (EVar "expectEqual") (ELit (LInt 16000))) (EApp (EVar "stringLength") (EApp (EVar "secureToken") (ELit (LInt 12000))))))
# MARK
(DUse false (UseAlias ("bytes") "B"))
(DUse false (UseGroup ("random") ((mem "bytes" false) (mem "secureBytes" false) (mem "secureToken" false))))
(DUse false (UseGroup ("string") ((mem "toChars" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false) (mem "expectTrue" false))))
(DTest false "secureBytes has the length it was asked for" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (ELit (LInt 0))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 0))) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (EUnOp "-" (ELit (LInt 3)))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1))) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (ELit (LInt 1))))) (EApp (EApp (EVar "expectEqual") (ELit (LInt 1000))) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (ELit (LInt 1000))))))))
(DTest false "secureBytes does not repeat under a seed" (EBlock (DoLet false false (PVar "original") (EApp (EVar "randomState") (ELit LUnit))) (DoExpr (EApp (EVar "setSeed") (ELit (LInt 7)))) (DoLet false false (PVar "a") (EApp (EVar "secureBytes") (ELit (LInt 32)))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "original"))) (DoExpr (EApp (EVar "setSeed") (ELit (LInt 7)))) (DoLet false false (PVar "b") (EApp (EVar "secureBytes") (ELit (LInt 32)))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "original"))) (DoExpr (EApp (EApp (EVar "expectNotEqual") (EVar "a")) (EVar "b")))))
(DTest false "secureBytes and secureToken leave the seeded stream where it was" (EBlock (DoLet false false (PVar "unmoved") (EBlock (DoLet false false (PVar "original") (EApp (EVar "randomState") (ELit LUnit))) (DoExpr (EApp (EVar "setSeed") (ELit (LInt 42)))) (DoLet false false (PVar "before") (EApp (EVar "randomState") (ELit LUnit))) (DoLet false false (PVar "n") (EApp (EVar "B.length") (EApp (EVar "secureBytes") (ELit (LInt 32))))) (DoLet false false (PVar "t") (EApp (EVar "secureToken") (ELit (LInt 8)))) (DoLet false false (PVar "after") (EApp (EVar "randomState") (ELit LUnit))) (DoExpr (EApp (EVar "restoreRandomState") (EVar "original"))) (DoExpr (EBinOp "&&" (EBinOp "&&" (EBinOp "==" (EVar "before") (EVar "after")) (EBinOp "==" (EVar "n") (ELit (LInt 32)))) (EBinOp "==" (EApp (EVar "stringLength") (EVar "t")) (ELit (LInt 11))))))) (DoExpr (EApp (EVar "expectTrue") (EVar "unmoved")))))
(DTypeSig false "urlSafe" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "urlSafe" ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "z")))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "A"))) (EBinOp "<=" (EVar "c") (ELit (LChar "Z"))))) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "0"))) (EBinOp "<=" (EVar "c") (ELit (LChar "9"))))) (EBinOp "==" (EVar "c") (ELit (LChar "-")))) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))
(DProp false "secureToken is URL-safe and ceil(4n/3) characters long" ((pp "k" (TyCon "Int"))) (EBlock (DoLet false false (PVar "n") (EBinOp "%" (EVar "k") (ELit (LInt 100)))) (DoLet false false (PVar "token") (EApp (EVar "secureToken") (EVar "n"))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "token")) (EIf (EBinOp "<=" (EVar "n") (ELit (LInt 0))) (ELit (LInt 0)) (EBinOp "/" (EBinOp "+" (EBinOp "*" (ELit (LInt 4)) (EVar "n")) (ELit (LInt 2))) (ELit (LInt 3))))) (EApp (EApp (EDictApp "all") (EVar "urlSafe")) (EApp (EVar "toChars") (EVar "token")))))))
(DTest false "secureToken of no bytes is empty" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "secureToken") (ELit (LInt 0)))) (EApp (EApp (EVar "expectEqual") (ELit (LString ""))) (EApp (EVar "secureToken") (EUnOp "-" (ELit (LInt 1))))))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "bytes of 100000 and secureBytes of 100000 have that length" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "B.length") (EApp (EVar "bytes") (EVar "big")))) (EApp (EApp (EVar "expectEqual") (EVar "big")) (EApp (EVar "B.length") (EApp (EVar "secureBytes") (EVar "big")))))))
(DTest false "secureToken of 12000 bytes is 16000 characters" (EApp (EApp (EVar "expectEqual") (ELit (LInt 16000))) (EApp (EVar "stringLength") (EApp (EVar "secureToken") (ELit (LInt 12000))))))
