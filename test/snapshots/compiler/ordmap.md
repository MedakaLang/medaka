# META
source_lines=104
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
insertNames names m = fold (acc x => omInsert x () acc) m names

unitPairs : List String -> List (String, Unit)
unitPairs names = map (x => (x, ())) names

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
insertPairs pairs m = fold (acc (k, v) => omInsert k v acc) m pairs

-- The entries of [m] whose key is in [ids].
export
omRestrict : List String -> OrdMap a -> OrdMap a
omRestrict ids m = omFromPairs (restrictedPairs ids m) omEmpty

-- The entries of [m] for [ks], in the order of [ks], skipping a key it lacks.
export
restrictedPairs : List String -> OrdMap a -> List (String, a)
restrictedPairs ks m = filterMap (k => map (v => (k, v)) (omLookup k m)) ks

-- Whether no name of [names] is in [seen] or repeats among them.
export
omDistinct : List String -> OrdMap Unit -> Bool
omDistinct [] _ = True
omDistinct (n :: ns) seen =
  not (omHasKey n seen) && omDistinct ns (omInsert n () seen)

export
omDeleteAll : List String -> OrdMap a -> OrdMap a
omDeleteAll names m = fold (acc n => omDelete n acc) m names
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
(DFunDef false "insertNames" ((PVar "names") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "acc")))) (EVar "m")) (EVar "names")))
(DTypeSig false "unitPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Unit")))))
(DFunDef false "unitPairs" ((PVar "names")) (EApp (EApp (EVar "map") (ELam ((PVar "x")) (ETuple (EVar "x") (ELit LUnit)))) (EVar "names")))
(DTypeSig false "worthSorting" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "worthSorting" ((PCons PWild (PCons PWild (PCons PWild (PCons PWild (PCons PWild PWild)))))) (EVar "True"))
(DFunDef false "worthSorting" (PWild) (EVar "False"))
(DTypeSig true "omMapValues" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "b")))))
(DFunDef false "omMapValues" ((PVar "f") (PVar "m")) (EApp (EApp (EVar "mapWithKey") (ELam (PWild (PVar "v")) (EApp (EVar "f") (EVar "v")))) (EVar "m")))
(DTypeSig true "omFromPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omFromPairs" ((PVar "pairs") (PVar "m")) (EIf (EApp (EVar "worthSorting") (EVar "pairs")) (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EVar "pairs"))) (EVar "m")) (EIf (EVar "otherwise") (EApp (EApp (EVar "insertPairs") (EVar "pairs")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "insertPairs" ((PVar "pairs") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "m")) (EVar "pairs")))
(DTypeSig true "omRestrict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omRestrict" ((PVar "ids") (PVar "m")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "restrictedPairs") (EVar "ids")) (EVar "m"))) (EVar "omEmpty")))
(DTypeSig true "restrictedPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "restrictedPairs" ((PVar "ks") (PVar "m")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "k")) (EApp (EApp (EVar "map") (ELam ((PVar "v")) (ETuple (EVar "k") (EVar "v")))) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))) (EVar "ks")))
(DTypeSig true "omDistinct" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "omDistinct" ((PList) PWild) (EVar "True"))
(DFunDef false "omDistinct" ((PCons (PVar "n") (PVar "ns")) (PVar "seen")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen"))) (EApp (EApp (EVar "omDistinct") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig true "omDeleteAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omDeleteAll" ((PVar "names") (PVar "m")) (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EVar "omDelete") (EVar "n")) (EVar "acc")))) (EVar "m")) (EVar "names")))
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
(DFunDef false "insertNames" ((PVar "names") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "x")) (EApp (EApp (EApp (EVar "omInsert") (EVar "x")) (ELit LUnit)) (EVar "acc")))) (EVar "m")) (EVar "names")))
(DTypeSig false "unitPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Unit")))))
(DFunDef false "unitPairs" ((PVar "names")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "x")) (ETuple (EVar "x") (ELit LUnit)))) (EVar "names")))
(DTypeSig false "worthSorting" (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyCon "Bool")))
(DFunDef false "worthSorting" ((PCons PWild (PCons PWild (PCons PWild (PCons PWild (PCons PWild PWild)))))) (EVar "True"))
(DFunDef false "worthSorting" (PWild) (EVar "False"))
(DTypeSig true "omMapValues" (TyFun (TyFun (TyVar "a") (TyVar "b")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "b")))))
(DFunDef false "omMapValues" ((PVar "f") (PVar "m")) (EApp (EApp (EVar "mapWithKey") (ELam (PWild (PVar "v")) (EApp (EVar "f") (EVar "v")))) (EVar "m")))
(DTypeSig true "omFromPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omFromPairs" ((PVar "pairs") (PVar "m")) (EIf (EApp (EVar "worthSorting") (EVar "pairs")) (EApp (EApp (EVar "union") (EApp (EVar "fromList") (EVar "pairs"))) (EVar "m")) (EIf (EVar "otherwise") (EApp (EApp (EVar "insertPairs") (EVar "pairs")) (EVar "m")) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "insertPairs" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "insertPairs" ((PVar "pairs") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PTuple (PVar "k") (PVar "v"))) (EApp (EApp (EApp (EVar "omInsert") (EVar "k")) (EVar "v")) (EVar "acc")))) (EVar "m")) (EVar "pairs")))
(DTypeSig true "omRestrict" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omRestrict" ((PVar "ids") (PVar "m")) (EApp (EApp (EVar "omFromPairs") (EApp (EApp (EVar "restrictedPairs") (EVar "ids")) (EVar "m"))) (EVar "omEmpty")))
(DTypeSig true "restrictedPairs" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyVar "a"))))))
(DFunDef false "restrictedPairs" ((PVar "ks") (PVar "m")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "k")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "v")) (ETuple (EVar "k") (EVar "v")))) (EApp (EApp (EVar "omLookup") (EVar "k")) (EVar "m"))))) (EVar "ks")))
(DTypeSig true "omDistinct" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyCon "Unit")) (TyCon "Bool"))))
(DFunDef false "omDistinct" ((PList) PWild) (EVar "True"))
(DFunDef false "omDistinct" ((PCons (PVar "n") (PVar "ns")) (PVar "seen")) (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "omHasKey") (EVar "n")) (EVar "seen"))) (EApp (EApp (EVar "omDistinct") (EVar "ns")) (EApp (EApp (EApp (EVar "omInsert") (EVar "n")) (ELit LUnit)) (EVar "seen")))))
(DTypeSig true "omDeleteAll" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "OrdMap") (TyVar "a")) (TyApp (TyCon "OrdMap") (TyVar "a")))))
(DFunDef false "omDeleteAll" ((PVar "names") (PVar "m")) (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "acc") (PVar "n")) (EApp (EApp (EVar "omDelete") (EVar "n")) (EVar "acc")))) (EVar "m")) (EVar "names")))
