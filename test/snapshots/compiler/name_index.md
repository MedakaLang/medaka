# META
source_lines=91
stages=DESUGAR,MARK
# SOURCE
-- `NameIndex a` and `NameSet`: a map and a set keyed by name that are built
-- from a list once and only read afterwards.  Both are hash tables, and the
-- module exports no way to change one, so a value can be shared as freely as
-- an `OrdMap`.  A table that grows by insertion, or whose earlier versions stay
-- in use, is an `OrdMap` (support/ordmap.mdk).
--
-- Neither type is enumerated in table order: `niPairs` and `nsNames` sort by
-- name, so no output depends on the hash function.

import hash_map as HM
import hash_set as HS
import list.{drop, sort, sortBy}
import support.util.{contains}

-- The empty index is a state of the index, not a missing one.  It holds no
-- table, so `niEmpty` is one constant at every element type and an index of
-- no pairs allocates nothing.
-- lint-disable-next-line rule-clone-type
export data NameIndex a = NoEntries | Entries (HM.HashMap String a)

-- Empty as `NameIndex` is.
-- lint-disable-next-line rule-clone-type
export data NameSet = NoNames | Names (HS.HashSet String)

export
niEmpty : NameIndex a
niEmpty = NoEntries

-- The index of [pairs].  The last pair of a name wins, as `omFromPairs` onto
-- an empty map has it.
export
niFromPairs : List (String, a) -> NameIndex a
niFromPairs [] = NoEntries
niFromPairs pairs = Entries (HM.fromList pairs)

export
niLookup : String -> NameIndex a -> Option a
niLookup _ NoEntries = None
niLookup name (Entries table) = HM.get name table

export
niHasKey : String -> NameIndex a -> Bool
niHasKey _ NoEntries = False
niHasKey name (Entries table) = HM.has name table

export
niSize : NameIndex a -> Int
niSize NoEntries = 0
niSize (Entries table) = HM.size table

-- The entries in ascending order of name.
export
niPairs : NameIndex a -> List (String, a)
niPairs NoEntries = []
niPairs (Entries table) =
  sortBy (a b => compare (fst a) (fst b)) (HM.entries table)

export
nsEmpty : NameSet
nsEmpty = NoNames

export
nsFromNames : List String -> NameSet
nsFromNames [] = NoNames
nsFromNames names = Names (HS.fromList names)

export
nsHas : String -> NameSet -> Bool
nsHas _ NoNames = False
nsHas name (Names table) = HS.has name table

-- Whether a name is in [names], for a caller that asks of many names.  A table is
-- built for a long list alone: for a short one the scan costs less.
export
nameTest : List String -> String -> Bool
nameTest names = match drop 12 names
  [] => n => contains n names
  _ =>
    let table = nsFromNames names
    n => nsHas n table

export
nsSize : NameSet -> Int
nsSize NoNames = 0
nsSize (Names table) = HS.size table

-- The members in ascending order.
export
nsNames : NameSet -> List String
nsNames NoNames = []
nsNames (Names table) = sort (toList table)
# DESUGAR
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "sort" false) (mem "sortBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DData Abstract "NameIndex" ("a") ((variant "NoEntries" (ConPos)) (variant "Entries" (ConPos (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyVar "a"))))) ())
(DData Abstract "NameSet" () ((variant "NoNames" (ConPos)) (variant "Names" (ConPos (TyApp (TyCon "HS.HashSet") (TyCon "String"))))) ())
(DTypeSig true "niEmpty" (TyApp (TyCon "NameIndex") (TyVar "a")))
(DFunDef false "niEmpty" () (EVar "NoEntries"))
(DTypeSig true "niFromPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "NameIndex") (TyVar "a"))))
(DFunDef false "niFromPairs" ((PList)) (EVar "NoEntries"))
(DFunDef false "niFromPairs" ((PVar "pairs")) (EApp (EVar "Entries") (EApp (EVar "HM.fromList") (EVar "pairs"))))
(DTypeSig true "niLookup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "NameIndex") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "niLookup" (PWild (PCon "NoEntries")) (EVar "None"))
(DFunDef false "niLookup" ((PVar "name") (PCon "Entries" (PVar "table"))) (EApp (EApp (EVar "HM.get") (EVar "name")) (EVar "table")))
(DTypeSig true "niHasKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "NameIndex") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "niHasKey" (PWild (PCon "NoEntries")) (EVar "False"))
(DFunDef false "niHasKey" ((PVar "name") (PCon "Entries" (PVar "table"))) (EApp (EApp (EVar "HM.has") (EVar "name")) (EVar "table")))
(DTypeSig true "niSize" (TyFun (TyApp (TyCon "NameIndex") (TyVar "a")) (TyCon "Int")))
(DFunDef false "niSize" ((PCon "NoEntries")) (ELit (LInt 0)))
(DFunDef false "niSize" ((PCon "Entries" (PVar "table"))) (EApp (EVar "HM.size") (EVar "table")))
(DTypeSig true "niPairs" (TyFun (TyApp (TyCon "NameIndex") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))
(DFunDef false "niPairs" ((PCon "NoEntries")) (EListLit))
(DFunDef false "niPairs" ((PCon "Entries" (PVar "table"))) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EVar "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EApp (EVar "HM.entries") (EVar "table"))))
(DTypeSig true "nsEmpty" (TyCon "NameSet"))
(DFunDef false "nsEmpty" () (EVar "NoNames"))
(DTypeSig true "nsFromNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "NameSet")))
(DFunDef false "nsFromNames" ((PList)) (EVar "NoNames"))
(DFunDef false "nsFromNames" ((PVar "names")) (EApp (EVar "Names") (EApp (EVar "HS.fromList") (EVar "names"))))
(DTypeSig true "nsHas" (TyFun (TyCon "String") (TyFun (TyCon "NameSet") (TyCon "Bool"))))
(DFunDef false "nsHas" (PWild (PCon "NoNames")) (EVar "False"))
(DFunDef false "nsHas" ((PVar "name") (PCon "Names" (PVar "table"))) (EApp (EApp (EVar "HS.has") (EVar "name")) (EVar "table")))
(DTypeSig true "nameTest" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "nameTest" ((PVar "names")) (EMatch (EApp (EApp (EVar "drop") (ELit (LInt 12))) (EVar "names")) (arm (PList) () (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "names")))) (arm PWild () (EBlock (DoLet false false (PVar "table") (EApp (EVar "nsFromNames") (EVar "names"))) (DoExpr (ELam ((PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EVar "table"))))))))
(DTypeSig true "nsSize" (TyFun (TyCon "NameSet") (TyCon "Int")))
(DFunDef false "nsSize" ((PCon "NoNames")) (ELit (LInt 0)))
(DFunDef false "nsSize" ((PCon "Names" (PVar "table"))) (EApp (EVar "HS.size") (EVar "table")))
(DTypeSig true "nsNames" (TyFun (TyCon "NameSet") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nsNames" ((PCon "NoNames")) (EListLit))
(DFunDef false "nsNames" ((PCon "Names" (PVar "table"))) (EApp (EVar "sort") (EApp (EVar "toList") (EVar "table"))))
# MARK
(DUse false (UseAlias ("hash_map") "HM"))
(DUse false (UseAlias ("hash_set") "HS"))
(DUse false (UseGroup ("list") ((mem "drop" false) (mem "sort" false) (mem "sortBy" false))))
(DUse false (UseGroup ("support" "util") ((mem "contains" false))))
(DData Abstract "NameIndex" ("a") ((variant "NoEntries" (ConPos)) (variant "Entries" (ConPos (TyApp (TyApp (TyCon "HM.HashMap") (TyCon "String")) (TyVar "a"))))) ())
(DData Abstract "NameSet" () ((variant "NoNames" (ConPos)) (variant "Names" (ConPos (TyApp (TyCon "HS.HashSet") (TyCon "String"))))) ())
(DTypeSig true "niEmpty" (TyApp (TyCon "NameIndex") (TyVar "a")))
(DFunDef false "niEmpty" () (EVar "NoEntries"))
(DTypeSig true "niFromPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyApp (TyCon "NameIndex") (TyVar "a"))))
(DFunDef false "niFromPairs" ((PList)) (EVar "NoEntries"))
(DFunDef false "niFromPairs" ((PVar "pairs")) (EApp (EVar "Entries") (EApp (EVar "HM.fromList") (EVar "pairs"))))
(DTypeSig true "niLookup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "NameIndex") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "niLookup" (PWild (PCon "NoEntries")) (EVar "None"))
(DFunDef false "niLookup" ((PVar "name") (PCon "Entries" (PVar "table"))) (EApp (EApp (EVar "HM.get") (EVar "name")) (EVar "table")))
(DTypeSig true "niHasKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "NameIndex") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "niHasKey" (PWild (PCon "NoEntries")) (EVar "False"))
(DFunDef false "niHasKey" ((PVar "name") (PCon "Entries" (PVar "table"))) (EApp (EApp (EVar "HM.has") (EVar "name")) (EVar "table")))
(DTypeSig true "niSize" (TyFun (TyApp (TyCon "NameIndex") (TyVar "a")) (TyCon "Int")))
(DFunDef false "niSize" ((PCon "NoEntries")) (ELit (LInt 0)))
(DFunDef false "niSize" ((PCon "Entries" (PVar "table"))) (EApp (EVar "HM.size") (EVar "table")))
(DTypeSig true "niPairs" (TyFun (TyApp (TyCon "NameIndex") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a")))))
(DFunDef false "niPairs" ((PCon "NoEntries")) (EListLit))
(DFunDef false "niPairs" ((PCon "Entries" (PVar "table"))) (EApp (EApp (EVar "sortBy") (ELam ((PVar "a") (PVar "b")) (EApp (EApp (EMethodRef "compare") (EApp (EVar "fst") (EVar "a"))) (EApp (EVar "fst") (EVar "b"))))) (EApp (EVar "HM.entries") (EVar "table"))))
(DTypeSig true "nsEmpty" (TyCon "NameSet"))
(DFunDef false "nsEmpty" () (EVar "NoNames"))
(DTypeSig true "nsFromNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "NameSet")))
(DFunDef false "nsFromNames" ((PList)) (EVar "NoNames"))
(DFunDef false "nsFromNames" ((PVar "names")) (EApp (EVar "Names") (EApp (EVar "HS.fromList") (EVar "names"))))
(DTypeSig true "nsHas" (TyFun (TyCon "String") (TyFun (TyCon "NameSet") (TyCon "Bool"))))
(DFunDef false "nsHas" (PWild (PCon "NoNames")) (EVar "False"))
(DFunDef false "nsHas" ((PVar "name") (PCon "Names" (PVar "table"))) (EApp (EApp (EVar "HS.has") (EVar "name")) (EVar "table")))
(DTypeSig true "nameTest" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "nameTest" ((PVar "names")) (EMatch (EApp (EApp (EVar "drop") (ELit (LInt 12))) (EVar "names")) (arm (PList) () (ELam ((PVar "n")) (EApp (EApp (EVar "contains") (EVar "n")) (EVar "names")))) (arm PWild () (EBlock (DoLet false false (PVar "table") (EApp (EVar "nsFromNames") (EVar "names"))) (DoExpr (ELam ((PVar "n")) (EApp (EApp (EVar "nsHas") (EVar "n")) (EVar "table"))))))))
(DTypeSig true "nsSize" (TyFun (TyCon "NameSet") (TyCon "Int")))
(DFunDef false "nsSize" ((PCon "NoNames")) (ELit (LInt 0)))
(DFunDef false "nsSize" ((PCon "Names" (PVar "table"))) (EApp (EVar "HS.size") (EVar "table")))
(DTypeSig true "nsNames" (TyFun (TyCon "NameSet") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "nsNames" ((PCon "NoNames")) (EListLit))
(DFunDef false "nsNames" ((PCon "Names" (PVar "table"))) (EApp (EVar "sort") (EApp (EMethodRef "toList") (EVar "table"))))
