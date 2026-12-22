# META
source_lines=45
stages=DESUGAR,MARK
# SOURCE
-- Tests for `stdlib/env.mdk` that need nothing outside the program. What the
-- system answers is compared with its own tools in `env_system_test.mdk`.

import env.{Arch(..), Os(..), arch, nonEmpty, os, override}
import list.{lookup, reverse, unique}
import test.{expectAll, expectEqual, expectNotEqual}

names : List (String, String) -> List String
names variables = map fst variables

-- Few enough names that a list repeats some and two lists share some.
variables : List Int -> List (String, String)
variables numbers = map (n => ("V\{bitAnd n 7}", "\{shiftRight n 3}")) numbers

prop "override names each variable once" (cs : List Int) (bs : List Int) =
  let result = names (override (variables cs) (variables bs))
  unique result == result

prop "override applies the last value of every change" (cs : List Int) (bs : List Int) =
  let changes = variables cs
  let result = override changes (variables bs)
  all
    (name => lookup name result == lookup name (reverse changes))
    (names changes)

prop "override keeps the order of base and what is not changed" (cs : List Int) (bs : List Int) =
  let (changes, base) = (variables cs, variables bs)
  let kept =
    filter (name => elem name (names base)) (names (override changes base))
  let untouched = filter (name => not (elem name (names changes))) (names base)
  kept == unique (names base)
    && all
      (name => lookup name (override changes base) == lookup name base)
      untouched

test "a variable set to the empty text counts as unset" = expectAll [
  expectEqual (Some "/srv") (nonEmpty (Some "/srv")),
  expectEqual None (nonEmpty (Some "")),
  expectEqual None (nonEmpty None),
]

test "the platform is one the runtime names" = expectAll [
  expectNotEqual (OtherOs "unknown") os,
  expectNotEqual (OtherArch "unknown") arch,
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("env") ((mem "Arch" true) (mem "Os" true) (mem "arch" false) (mem "nonEmpty" false) (mem "os" false) (mem "override" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTypeSig false "names" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "names" ((PVar "variables")) (EApp (EApp (EVar "map") (EVar "fst")) (EVar "variables")))
(DTypeSig false "variables" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "variables" ((PVar "numbers")) (EApp (EApp (EVar "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "V")) (EApp (EVar "$core.display") (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 7))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 3))))) (ELit (LString "")))))) (EVar "numbers")))
(DProp false "override names each variable once" ((pp "cs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "bs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "result") (EApp (EVar "names") (EApp (EApp (EVar "override") (EApp (EVar "variables") (EVar "cs"))) (EApp (EVar "variables") (EVar "bs"))))) (DoExpr (EBinOp "==" (EApp (EVar "unique") (EVar "result")) (EVar "result")))))
(DProp false "override applies the last value of every change" ((pp "cs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "bs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "changes") (EApp (EVar "variables") (EVar "cs"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "override") (EVar "changes")) (EApp (EVar "variables") (EVar "bs")))) (DoExpr (EApp (EApp (EVar "all") (ELam ((PVar "name")) (EBinOp "==" (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "result")) (EApp (EApp (EVar "lookup") (EVar "name")) (EApp (EVar "reverse") (EVar "changes")))))) (EApp (EVar "names") (EVar "changes"))))))
(DProp false "override keeps the order of base and what is not changed" ((pp "cs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "bs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "changes") (PVar "base")) (ETuple (EApp (EVar "variables") (EVar "cs")) (EApp (EVar "variables") (EVar "bs")))) (DoLet false false (PVar "kept") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EApp (EVar "elem") (EVar "name")) (EApp (EVar "names") (EVar "base"))))) (EApp (EVar "names") (EApp (EApp (EVar "override") (EVar "changes")) (EVar "base"))))) (DoLet false false (PVar "untouched") (EApp (EApp (EVar "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EVar "elem") (EVar "name")) (EApp (EVar "names") (EVar "changes")))))) (EApp (EVar "names") (EVar "base")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "kept") (EApp (EVar "unique") (EApp (EVar "names") (EVar "base")))) (EApp (EApp (EVar "all") (ELam ((PVar "name")) (EBinOp "==" (EApp (EApp (EVar "lookup") (EVar "name")) (EApp (EApp (EVar "override") (EVar "changes")) (EVar "base"))) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "base"))))) (EVar "untouched"))))))
(DTest false "a variable set to the empty text counts as unset" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "/srv")))) (EApp (EVar "nonEmpty") (EApp (EVar "Some") (ELit (LString "/srv"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "nonEmpty") (EApp (EVar "Some") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "nonEmpty") (EVar "None"))))))
(DTest false "the platform is one the runtime names" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "OtherOs") (ELit (LString "unknown")))) (EVar "os")) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "OtherArch") (ELit (LString "unknown")))) (EVar "arch")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("env") ((mem "Arch" true) (mem "Os" true) (mem "arch" false) (mem "nonEmpty" false) (mem "os" false) (mem "override" false))))
(DUse false (UseGroup ("list") ((mem "lookup" false) (mem "reverse" false) (mem "unique" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectNotEqual" false))))
(DTypeSig false "names" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "names" ((PVar "variables")) (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "variables")))
(DTypeSig false "variables" (TyFun (TyApp (TyCon "List") (TyCon "Int")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "variables" ((PVar "numbers")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "n")) (ETuple (EBinOp "++" (EBinOp "++" (ELit (LString "V")) (EApp (EVar "$core.display") (EApp (EApp (EVar "bitAnd") (EVar "n")) (ELit (LInt 7))))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "shiftRight") (EVar "n")) (ELit (LInt 3))))) (ELit (LString "")))))) (EVar "numbers")))
(DProp false "override names each variable once" ((pp "cs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "bs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "result") (EApp (EVar "names") (EApp (EApp (EVar "override") (EApp (EVar "variables") (EVar "cs"))) (EApp (EVar "variables") (EVar "bs"))))) (DoExpr (EBinOp "==" (EApp (EVar "unique") (EVar "result")) (EVar "result")))))
(DProp false "override applies the last value of every change" ((pp "cs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "bs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PVar "changes") (EApp (EVar "variables") (EVar "cs"))) (DoLet false false (PVar "result") (EApp (EApp (EVar "override") (EVar "changes")) (EApp (EVar "variables") (EVar "bs")))) (DoExpr (EApp (EApp (EDictApp "all") (ELam ((PVar "name")) (EBinOp "==" (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "result")) (EApp (EApp (EVar "lookup") (EVar "name")) (EApp (EVar "reverse") (EVar "changes")))))) (EApp (EVar "names") (EVar "changes"))))))
(DProp false "override keeps the order of base and what is not changed" ((pp "cs" (TyApp (TyCon "List") (TyCon "Int"))) (pp "bs" (TyApp (TyCon "List") (TyCon "Int")))) (EBlock (DoLet false false (PTuple (PVar "changes") (PVar "base")) (ETuple (EApp (EVar "variables") (EVar "cs")) (EApp (EVar "variables") (EVar "bs")))) (DoLet false false (PVar "kept") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EApp (EDictApp "elem") (EVar "name")) (EApp (EVar "names") (EVar "base"))))) (EApp (EVar "names") (EApp (EApp (EVar "override") (EVar "changes")) (EVar "base"))))) (DoLet false false (PVar "untouched") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "name")) (EApp (EVar "not") (EApp (EApp (EDictApp "elem") (EVar "name")) (EApp (EVar "names") (EVar "changes")))))) (EApp (EVar "names") (EVar "base")))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "kept") (EApp (EVar "unique") (EApp (EVar "names") (EVar "base")))) (EApp (EApp (EDictApp "all") (ELam ((PVar "name")) (EBinOp "==" (EApp (EApp (EVar "lookup") (EVar "name")) (EApp (EApp (EVar "override") (EVar "changes")) (EVar "base"))) (EApp (EApp (EVar "lookup") (EVar "name")) (EVar "base"))))) (EVar "untouched"))))))
(DTest false "a variable set to the empty text counts as unset" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LString "/srv")))) (EApp (EVar "nonEmpty") (EApp (EVar "Some") (ELit (LString "/srv"))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "nonEmpty") (EApp (EVar "Some") (ELit (LString ""))))) (EApp (EApp (EVar "expectEqual") (EVar "None")) (EApp (EVar "nonEmpty") (EVar "None"))))))
(DTest false "the platform is one the runtime names" (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "OtherOs") (ELit (LString "unknown")))) (EVar "os")) (EApp (EApp (EVar "expectNotEqual") (EApp (EVar "OtherArch") (ELit (LString "unknown")))) (EVar "arch")))))
