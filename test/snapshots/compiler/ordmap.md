# META
source_lines=99
stages=DESUGAR,MARK
# SOURCE
-- `OrdMap a` is a transparent alias for `Map String a` (stdlib/map.mdk).
-- Type-alias expansion now works end-to-end (see
-- `archive/design/TYPE-ALIAS-EXPANSION-DESIGN.md` §10 AS-BUILT), so the old
-- `data OrdMap a = OEmpty | OMap (Map String a)` wrapper is no longer needed.
-- The `om*` helpers below keep the String-keyed interface used by compiler callers.

import map.{
  Map, get, has, insert, size, delete, keys, mapWithKey, fromList, union
}

export type OrdMap a = Map String a

export
omEmpty : OrdMap a
omEmpty = Map.empty

export
omSize : OrdMap a -> Int
omSize m = size m

export
omInsert : String -> a -> OrdMap a -> OrdMap a
omInsert k v m = insert k v m

export
omLookup : String -> OrdMap a -> Option a
omLookup k m = get k m

export
omHasKey : String -> OrdMap a -> Bool
omHasKey k m = has k m

export
omDelete : String -> OrdMap a -> OrdMap a
omDelete k m = delete k m

-- Materialize the key set, sorted ascending. Only for the (rare) sites that
-- need to iterate a whole OrdMap-backed set rather than test membership
-- (e.g. an error-path "did you mean" candidate list) — the O(n) cost is fine
-- there precisely because it is off the hot membership-testing path.
export
omKeys : OrdMap a -> List String
omKeys m = keys m

-- Build a membership set from a name list.
export
omFromNames : List String -> OrdMap Unit -> OrdMap Unit
omFromNames names m
  | worthSorting names = union (fromList (unitPairs names)) m
  | otherwise = insertNames names m

insertNames : List String -> OrdMap Unit -> OrdMap Unit
insertNames [] m = m
insertNames (x :: rest) m = insertNames rest (omInsert x () m)

unitPairs : List String -> List (String, Unit)
unitPairs [] = []
unitPairs (x :: rest) = (x, ()) :: unitPairs rest

-- `fromList` sorts the whole list once and builds the tree from the sorted
-- pairs, which allocates one node per key where an insert copies a path, and
-- `union` keeps its first map's value for a shared key, as a later insert would.
-- Below five entries the inserts are the cheaper of the two.
worthSorting : List a -> Bool
worthSorting (_ :: _ :: _ :: _ :: _ :: _) = True
worthSorting _ = False

-- Transform every value in place, preserving the exact tree shape and key set
-- (structural `mapWithKey`, key ignored).  Used to finalise per-key list buckets
-- that were built by prepend — one `reverseL` per bucket restores insert order.
export
omMapValues : (a -> b) -> OrdMap a -> OrdMap b
omMapValues f m = mapWithKey (_ v => f v) m

-- Generic key-value index.  NOTE: to memoise an assoc list whose
-- first-match semantics matter, insert the list REVERSED so the first list
-- entry wins on a duplicate key (the caller does the reverse).
export
omFromPairs : List (String, a) -> OrdMap a -> OrdMap a
omFromPairs pairs m
  | worthSorting pairs = union (fromList pairs) m
  | otherwise = insertPairs pairs m

insertPairs : List (String, a) -> OrdMap a -> OrdMap a
insertPairs [] m = m
insertPairs ((k, v) :: rest) m = insertPairs rest (omInsert k v m)

-- The entries of [m] whose key is in [ids].
export
omRestrict : List String -> OrdMap a -> OrdMap a
omRestrict ids m = omFromPairs (restrictedPairs ids m) omEmpty

-- The entries of [m] for [ks], in the order of [ks], skipping a key it lacks.
export
restrictedPairs : List String -> OrdMap a -> List (String, a)
restrictedPairs [] _ = []
restrictedPairs (k :: ks) m = match omLookup k m
  Some v => (k, v) :: restrictedPairs ks m
  None => restrictedPairs ks m
# DESUGAR
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "get" false) (mem "has" false) (mem "insert" false) (mem "size" false) (mem "delete" false) (mem "keys" false) (mem "mapWithKey" false) (mem "fromList" false) (mem "union" false))))
(DUse false (UseAlias ("map") "Map"))
(DTypeAlias true "OrdMap" ("a") (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyVar "a")))
(DTypeSig true "omEmpty" (TyApp (TyCon "OrdMap") (TyVar "a")))
(DFunDef false "omEmpty" () (EVar "Map.empty"))
(DTypeSig true "omSize" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyCon "Int")))
(DFunDef false "omSize" ((PVar "m")) (EApp (EVar "size") (EVar "m")))
(DTypeSig true "omInsert" (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a"))))))
(DFunDef false "omInsert" ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "m")))
(DTypeSig true "omLookup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "omLookup" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "get") (EVar "k")) (EVar "m")))
(DTypeSig true "omHasKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "omHasKey" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "has") (EVar "k")) (EVar "m")))
(DTypeSig true "omDelete" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omDelete" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "delete") (EVar "k")) (EVar "m")))
(DTypeSig true "omKeys" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "omKeys" ((PVar "m")) (EApp (EVar "keys") (EVar "m")))
(DTypeSig true "omFromNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "omFromNames" ((PVar "names") (PVar "m")) (EIf (EApp (EVar "worthSorting") (EVar "names")) (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EApp (EVar "unitPairs") (EVar "names")))) (EVar "m")) (EIf (EVar "otherwise") (EApp (EApp (EVar "insertNames") (EVar "names")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "insertNames" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "insertNames" ((PCons (PVar "x") (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "insertNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m"))))
(DTypeSig false "unitPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Unit")))))
(DFunDef false "unitPairs" ((PList)) (EListLit))
(DFunDef false "unitPairs" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "x") (ELit LUnit)) (EApp (EVar "unitPairs") (EVar "rest"))))
(DTypeSig false "worthSorting" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "worthSorting" ((PCons PWild (PCons PWild (PCons PWild (PCons PWild (PCons PWild PWild)))))) (EVar "True"))
(DFunDef false "worthSorting" (PWild) (EVar "False"))
(DTypeSig true "omMapValues" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "b")))))
(DFunDef false "omMapValues" ((PVar "f") (PVar "m")) (EApp (EApp (EVar "mapWithKey") (ELam (PWild (PVar "v")) (EApp (EVar "f") (EVar "v")))) (EVar "m")))
(DTypeSig true "omFromPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omFromPairs" ((PVar "pairs") (PVar "m")) (EIf (EApp (EVar "worthSorting") (EVar "pairs")) (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EVar "pairs"))) (EVar "m")) (EIf (EVar "otherwise") (EApp (EApp (EVar "insertPairs") (EVar "pairs")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "insertPairs" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "insertPairs" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "insertPairs") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "v")) (EVar "m"))))
(DTypeSig true "omRestrict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omRestrict" ((PVar "ids") (PVar "m")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "restrictedPairs") (EVar "ids")) (EVar "m"))) (EVar "omEmpty")))
(DTypeSig true "restrictedPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "restrictedPairs" ((PList) PWild) (EListLit))
(DFunDef false "restrictedPairs" ((PCons (PVar "k") (PVar "ks")) (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "restrictedPairs") (EVar "ks")) (EVar "m")))) (arm (PCon "None") () (EApp (EApp (EVar "restrictedPairs") (EVar "ks")) (EVar "m")))))
# MARK
(DUse false (UseGroup ("map") ((mem "Map" false) (mem "get" false) (mem "has" false) (mem "insert" false) (mem "size" false) (mem "delete" false) (mem "keys" false) (mem "mapWithKey" false) (mem "fromList" false) (mem "union" false))))
(DUse false (UseAlias ("map") "Map"))
(DTypeAlias true "OrdMap" ("a") (TyApp (TyApp (TyCon "Map") (TyCon "String")) (TyVar "a")))
(DTypeSig true "omEmpty" (TyApp (TyCon "OrdMap") (TyVar "a")))
(DFunDef false "omEmpty" () (EVar "Map.empty"))
(DTypeSig true "omSize" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyCon "Int")))
(DFunDef false "omSize" ((PVar "m")) (EApp (EVar "size") (EVar "m")))
(DTypeSig true "omInsert" (TyFun (TyCon "String") (TyFun (TyVar "a") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a"))))))
(DFunDef false "omInsert" ((PVar "k") (PVar "v") (PVar "m")) (EApp (EApp (EApp (EVar "insert") (EVar "k")) (EVar "v")) (EVar "m")))
(DTypeSig true "omLookup" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "Option") (TyVar "a")))))
(DFunDef false "omLookup" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "get") (EVar "k")) (EVar "m")))
(DTypeSig true "omHasKey" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyCon "Bool"))))
(DFunDef false "omHasKey" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "has") (EVar "k")) (EVar "m")))
(DTypeSig true "omDelete" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omDelete" ((PVar "k") (PVar "m")) (EApp (EApp (EVar "delete") (EVar "k")) (EVar "m")))
(DTypeSig true "omKeys" (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "omKeys" ((PVar "m")) (EApp (EVar "keys") (EVar "m")))
(DTypeSig true "omFromNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "omFromNames" ((PVar "names") (PVar "m")) (EIf (EApp (EVar "worthSorting") (EVar "names")) (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EApp (EVar "unitPairs") (EVar "names")))) (EVar "m")) (EIf (EVar "otherwise") (EApp (EApp (EVar "insertNames") (EVar "names")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertNames" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyApp (TyCon "OrdMap") (TyCon "Unit")))))
(DFunDef false "insertNames" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "insertNames" ((PCons (PVar "x") (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "insertNames") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "m"))))
(DTypeSig false "unitPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Unit")))))
(DFunDef false "unitPairs" ((PList)) (EListLit))
(DFunDef false "unitPairs" ((PCons (PVar "x") (PVar "rest"))) (EBinOp "::" (ETuple (EVar "x") (ELit LUnit)) (EApp (EVar "unitPairs") (EVar "rest"))))
(DTypeSig false "worthSorting" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "worthSorting" ((PCons PWild (PCons PWild (PCons PWild (PCons PWild (PCons PWild PWild)))))) (EVar "True"))
(DFunDef false "worthSorting" (PWild) (EVar "False"))
(DTypeSig true "omMapValues" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "b")))))
(DFunDef false "omMapValues" ((PVar "f") (PVar "m")) (EApp (EApp (EVar "mapWithKey") (ELam (PWild (PVar "v")) (EApp (EVar "f") (EVar "v")))) (EVar "m")))
(DTypeSig true "omFromPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omFromPairs" ((PVar "pairs") (PVar "m")) (EIf (EApp (EVar "worthSorting") (EVar "pairs")) (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EVar "pairs"))) (EVar "m")) (EIf (EVar "otherwise") (EApp (EApp (EVar "insertPairs") (EVar "pairs")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "insertPairs" ((PList) (PVar "m")) (EVar "m"))
(DFunDef false "insertPairs" ((PCons (PTuple (PVar "k") (PVar "v")) (PVar "rest")) (PVar "m")) (EApp (EApp (EVar "insertPairs") (EVar "rest")) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "v")) (EVar "m"))))
(DTypeSig true "omRestrict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omRestrict" ((PVar "ids") (PVar "m")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "restrictedPairs") (EVar "ids")) (EVar "m"))) (EVar "omEmpty")))
(DTypeSig true "restrictedPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "restrictedPairs" ((PList) PWild) (EListLit))
(DFunDef false "restrictedPairs" ((PCons (PVar "k") (PVar "ks")) (PVar "m")) (EMatch (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m")) (arm (PCon "Some" (PVar "v")) () (EBinOp "::" (ETuple (EVar "k") (EVar "v")) (EApp (EApp (EVar "restrictedPairs") (EVar "ks")) (EVar "m")))) (arm (PCon "None") () (EApp (EApp (EVar "restrictedPairs") (EVar "ks")) (EVar "m")))))
