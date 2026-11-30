# META
source_lines=81
stages=DESUGAR,MARK
# SOURCE
-- Tests for `Down`, `unsnoc`, `isSortedBy` and `isSorted` in `stdlib/list.mdk`.

import list.{Down(..), head, isSorted, isSortedBy, sortOn, unsnoc}
import test.{expectAll, expectEqual, expectFalse, expectTrue, fail}

-- # Ordering

test "Down reverses every comparison operator" =
  expectTrue
    (Down 1 > Down 2 && Down 1 >= Down 2 && Down 2 < Down 1 && Down 2 <= Down 1)

test "Down of equal values is neither less nor greater" =
  expectFalse (Down 3 < Down 3 || Down 3 > Down 3)

test "Down compares as the reverse of the wrapped compare" =
  expectEqual Gt (compare (Down 1) (Down 2))

test "Down renders with its constructor" = expectEqual "Down 3" (debug (Down 3))

-- # Sorting

test "sortOn Down sorts descending" =
  expectEqual [3, 2, 1] (sortOn (x => Down x) [1, 3, 2])

test "sortOn Down keeps input order among equal keys" =
  expectEqual
    [("b", 2), ("a", 2), ("c", 1)]
    (sortOn (r => Down (snd r)) [("b", 2), ("c", 1), ("a", 2)])

test "a tuple key sorts one part descending and another ascending" =
  expectEqual
    [("a", 2), ("c", 2), ("b", 1)]
    (sortOn (r => (Down (snd r), fst r)) [("b", 1), ("c", 2), ("a", 2)])

-- # Walks over 100000 elements

-- A chunked builder like `tabulate` in `map_test.mdk` and `heap_test.mdk`, with
-- its own chunk size and an outer loop that walks upward. One shared copy
-- would need a new stdlib export: no module the test files import can hold it
-- without one.
chunk : Int
chunk = 250

-- The list `[f 0, ..., f (n - 1)]`, built in chunks so no call goes deeper
-- than one chunk and the chunk loop.
tabulate : Int -> (Int -> a) -> List a
tabulate n f = chunksFrom 0
  where
    chunksFrom lo
      | lo >= n = []
      | otherwise = fillDown lo (min n (lo + chunk)) (chunksFrom (lo + chunk))
    fillDown lo hi acc =
      if hi <= lo then acc else fillDown lo (hi - 1) (f (hi - 1) :: acc)

big : Int
big = 100000

-- The prefix is read back without a whole-list walk of its own, which would
-- pass the interpreter's call depth: it counts up by one from 0 and its own
-- `unsnoc` ends at `big - 2`.
test "unsnoc of 100000 elements returns the prefix and the last element" =
  match unsnoc (tabulate big (i => i))
    None => fail "unsnoc of a 100000-element list returned None"
    Some (front, final) => expectAll [
      expectEqual (big - 1) final,
      expectEqual (Some 0) (head front),
      expectTrue (isSortedBy (a b => b == a + 1) front),
      expectEqual (Some (big - 2)) (map snd (unsnoc front)),
    ]

test "isSortedBy over 100000 ascending elements is True" =
  expectTrue (isSortedBy (<) (tabulate big (i => i)))

test "isSortedBy over 100000 elements with a repeat at the end is False" =
  expectFalse (isSortedBy (<) (tabulate big (i => min i (big - 2))))

test "isSorted over 100000 elements allows equal neighbours" =
  expectTrue (isSorted (tabulate big (/ 2)))

test "isSorted over 100000 elements with a drop at the end is False" =
  expectFalse (isSorted (tabulate big (i => if i == big - 1 then 0 else i)))
# DESUGAR
(DUse false (UseGroup ("list") ((mem "Down" true) (mem "head" false) (mem "isSorted" false) (mem "isSortedBy" false) (mem "sortOn" false) (mem "unsnoc" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTest false "Down reverses every comparison operator" (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 2)))) (EBinOp ">=" (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 2))))) (EBinOp "<" (EApp (EVar "Down") (ELit (LInt 2))) (EApp (EVar "Down") (ELit (LInt 1))))) (EBinOp "<=" (EApp (EVar "Down") (ELit (LInt 2))) (EApp (EVar "Down") (ELit (LInt 1)))))))
(DTest false "Down of equal values is neither less nor greater" (EApp (EVar "expectFalse") (EBinOp "||" (EBinOp "<" (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 3)))) (EBinOp ">" (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 3)))))))
(DTest false "Down compares as the reverse of the wrapped compare" (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EVar "compare") (EApp (EVar "Down") (ELit (LInt 1)))) (EApp (EVar "Down") (ELit (LInt 2))))))
(DTest false "Down renders with its constructor" (EApp (EApp (EVar "expectEqual") (ELit (LString "Down 3"))) (EApp (EVar "debug") (EApp (EVar "Down") (ELit (LInt 3))))))
(DTest false "sortOn Down sorts descending" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "x")) (EApp (EVar "Down") (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2))))))
(DTest false "sortOn Down keeps input order among equal keys" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 1))))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (EApp (EVar "Down") (EApp (EVar "snd") (EVar "r"))))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 1))) (ETuple (ELit (LString "a")) (ELit (LInt 2)))))))
(DTest false "a tuple key sorts one part descending and another ascending" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 2))) (ETuple (ELit (LString "b")) (ELit (LInt 1))))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (ETuple (EApp (EVar "Down") (EApp (EVar "snd") (EVar "r"))) (EApp (EVar "fst") (EVar "r"))))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1))) (ETuple (ELit (LString "c")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 2)))))))
(DTypeSig false "chunk" (TyCon "Int"))
(DFunDef false "chunk" () (ELit (LInt 250)))
(DTypeSig false "tabulate" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tabulate" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "chunksFrom" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EApp (EApp (EVar "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EApp (EVar "chunksFrom") (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "fillDown" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "f") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "acc"))))))) (EApp (EVar "chunksFrom") (ELit (LInt 0)))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "unsnoc of 100000 elements returns the prefix and the last element" (EMatch (EApp (EVar "unsnoc") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i")))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "unsnoc of a 100000-element list returned None")))) (arm (PCon "Some" (PTuple (PVar "front") (PVar "final"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (EVar "final")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "head") (EVar "front"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EVar "b") (EBinOp "+" (EVar "a") (ELit (LInt 1)))))) (EVar "front"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "big") (ELit (LInt 2))))) (EApp (EApp (EVar "map") (EVar "snd")) (EApp (EVar "unsnoc") (EVar "front")))))))))
(DTest false "isSortedBy over 100000 ascending elements is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i"))))))
(DTest false "isSortedBy over 100000 elements with a repeat at the end is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EVar "min") (EVar "i")) (EBinOp "-" (EVar "big") (ELit (LInt 2)))))))))
(DTest false "isSorted over 100000 elements allows equal neighbours" (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "$sec$s")) (EBinOp "/" (EVar "$sec$s") (ELit (LInt 2))))))))
(DTest false "isSorted over 100000 elements with a drop at the end is False" (EApp (EVar "expectFalse") (EApp (EVar "isSorted") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 0)) (EVar "i")))))))
# MARK
(DUse false (UseGroup ("list") ((mem "Down" true) (mem "head" false) (mem "isSorted" false) (mem "isSortedBy" false) (mem "sortOn" false) (mem "unsnoc" false))))
(DUse false (UseGroup ("test") ((mem "expectAll" false) (mem "expectEqual" false) (mem "expectFalse" false) (mem "expectTrue" false) (mem "fail" false))))
(DTest false "Down reverses every comparison operator" (EApp (EVar "expectTrue") (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp ">" (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 2)))) (EBinOp ">=" (EApp (EVar "Down") (ELit (LInt 1))) (EApp (EVar "Down") (ELit (LInt 2))))) (EBinOp "<" (EApp (EVar "Down") (ELit (LInt 2))) (EApp (EVar "Down") (ELit (LInt 1))))) (EBinOp "<=" (EApp (EVar "Down") (ELit (LInt 2))) (EApp (EVar "Down") (ELit (LInt 1)))))))
(DTest false "Down of equal values is neither less nor greater" (EApp (EVar "expectFalse") (EBinOp "||" (EBinOp "<" (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 3)))) (EBinOp ">" (EApp (EVar "Down") (ELit (LInt 3))) (EApp (EVar "Down") (ELit (LInt 3)))))))
(DTest false "Down compares as the reverse of the wrapped compare" (EApp (EApp (EVar "expectEqual") (EVar "Gt")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "Down") (ELit (LInt 1)))) (EApp (EVar "Down") (ELit (LInt 2))))))
(DTest false "Down renders with its constructor" (EApp (EApp (EVar "expectEqual") (ELit (LString "Down 3"))) (EApp (EMethodRef "debug") (EApp (EVar "Down") (ELit (LInt 3))))))
(DTest false "sortOn Down sorts descending" (EApp (EApp (EVar "expectEqual") (EListLit (ELit (LInt 3)) (ELit (LInt 2)) (ELit (LInt 1)))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "x")) (EApp (EVar "Down") (EVar "x")))) (EListLit (ELit (LInt 1)) (ELit (LInt 3)) (ELit (LInt 2))))))
(DTest false "sortOn Down keeps input order among equal keys" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 1))))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (EApp (EVar "Down") (EApp (EVar "snd") (EVar "r"))))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 1))) (ETuple (ELit (LString "a")) (ELit (LInt 2)))))))
(DTest false "a tuple key sorts one part descending and another ascending" (EApp (EApp (EVar "expectEqual") (EListLit (ETuple (ELit (LString "a")) (ELit (LInt 2))) (ETuple (ELit (LString "c")) (ELit (LInt 2))) (ETuple (ELit (LString "b")) (ELit (LInt 1))))) (EApp (EApp (EVar "sortOn") (ELam ((PVar "r")) (ETuple (EApp (EVar "Down") (EApp (EVar "snd") (EVar "r"))) (EApp (EVar "fst") (EVar "r"))))) (EListLit (ETuple (ELit (LString "b")) (ELit (LInt 1))) (ETuple (ELit (LString "c")) (ELit (LInt 2))) (ETuple (ELit (LString "a")) (ELit (LInt 2)))))))
(DTypeSig false "chunk" (TyCon "Int"))
(DFunDef false "chunk" () (ELit (LInt 250)))
(DTypeSig false "tabulate" (TyFun (TyCon "Int") (TyFun (TyFun (TyCon "Int") (TyVar "a")) (TyApp (TyCon "List") (TyVar "a")))))
(DFunDef false "tabulate" ((PVar "n") (PVar "f")) (ELetGroup ((lgb "chunksFrom" (clause ((PVar "lo")) (EIf (EBinOp ">=" (EVar "lo") (EVar "n")) (EListLit) (EIf (EVar "otherwise") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EApp (EApp (EMethodRef "min") (EVar "n")) (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EApp (EVar "chunksFrom") (EBinOp "+" (EVar "lo") (EVar "chunk")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))) (lgb "fillDown" (clause ((PVar "lo") (PVar "hi") (PVar "acc")) (EIf (EBinOp "<=" (EVar "hi") (EVar "lo")) (EVar "acc") (EApp (EApp (EApp (EVar "fillDown") (EVar "lo")) (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EBinOp "::" (EApp (EVar "f") (EBinOp "-" (EVar "hi") (ELit (LInt 1)))) (EVar "acc"))))))) (EApp (EVar "chunksFrom") (ELit (LInt 0)))))
(DTypeSig false "big" (TyCon "Int"))
(DFunDef false "big" () (ELit (LInt 100000)))
(DTest false "unsnoc of 100000 elements returns the prefix and the last element" (EMatch (EApp (EVar "unsnoc") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i")))) (arm (PCon "None") () (EApp (EVar "fail") (ELit (LString "unsnoc of a 100000-element list returned None")))) (arm (PCon "Some" (PTuple (PVar "front") (PVar "final"))) () (EApp (EVar "expectAll") (EListLit (EApp (EApp (EVar "expectEqual") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (EVar "final")) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (ELit (LInt 0)))) (EApp (EVar "head") (EVar "front"))) (EApp (EVar "expectTrue") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "a") (PVar "b")) (EBinOp "==" (EVar "b") (EBinOp "+" (EVar "a") (ELit (LInt 1)))))) (EVar "front"))) (EApp (EApp (EVar "expectEqual") (EApp (EVar "Some") (EBinOp "-" (EVar "big") (ELit (LInt 2))))) (EApp (EApp (EMethodRef "map") (EVar "snd")) (EApp (EVar "unsnoc") (EVar "front")))))))))
(DTest false "isSortedBy over 100000 ascending elements is True" (EApp (EVar "expectTrue") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EVar "i"))))))
(DTest false "isSortedBy over 100000 elements with a repeat at the end is False" (EApp (EVar "expectFalse") (EApp (EApp (EVar "isSortedBy") (ELam ((PVar "$sec$a") (PVar "$sec$b")) (EBinOp "<" (EVar "$sec$a") (EVar "$sec$b")))) (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EApp (EApp (EMethodRef "min") (EVar "i")) (EBinOp "-" (EVar "big") (ELit (LInt 2)))))))))
(DTest false "isSorted over 100000 elements allows equal neighbours" (EApp (EVar "expectTrue") (EApp (EVar "isSorted") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "$sec$s")) (EBinOp "/" (EVar "$sec$s") (ELit (LInt 2))))))))
(DTest false "isSorted over 100000 elements with a drop at the end is False" (EApp (EVar "expectFalse") (EApp (EVar "isSorted") (EApp (EApp (EVar "tabulate") (EVar "big")) (ELam ((PVar "i")) (EIf (EBinOp "==" (EVar "i") (EBinOp "-" (EVar "big") (ELit (LInt 1)))) (ELit (LInt 0)) (EVar "i")))))))
