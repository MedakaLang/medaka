# META
source_lines=43
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/index_maker.mdk — which compiler made an entry of the symbol index.
--
-- What a build keeps of a file is made by the code of `tools/agent_symbols.mdk` and
-- of every module it imports, however far, so the store names the maker of an
-- entry by a digest of them (`driver/source_closure.mdk`, `tools/index_store.mdk`).

import driver.source_closure.{MadeBy(..)}
import driver.source_closure as Closure
import hash_map.{HashMap}

-- What an entry of the index is made by.
export
indexMadeBy : MadeBy
indexMadeBy = MadeBy {
  mbRoots = ["compiler/tools/agent_symbols.mdk"],
  mbLeaves = [],
  mbRecord = "index-maker",
  mbLabel = "index",
}

-- What says which compiler wrote an entry, for a compiler that says [baked] of its
-- sources.
export
makerOf : String -> <IO> String
makerOf baked = Closure.makerOf indexMadeBy baked

-- `makerOf` for the sources under [root].
export
makerIn : String -> String -> <IO> String
makerIn baked root = Closure.makerIn indexMadeBy baked root

recordPath : String -> String
recordPath root = Closure.recordPath indexMadeBy root

-- The digest of what an entry is made by among [texts].
export
indexDigest : List (String, String) -> String
indexDigest texts = Closure.closureDigest indexMadeBy texts

-- The files the index code reaches by its imports among the sources [byPath].
export
closureOf : HashMap String String -> List String
closureOf byPath = Closure.closureOf indexMadeBy byPath
# DESUGAR
(DUse false (UseGroup ("driver" "source_closure") ((mem "MadeBy" true))))
(DUse false (UseAlias ("driver" "source_closure") "Closure"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DTypeSig true "indexMadeBy" (TyCon "MadeBy"))
(DFunDef false "indexMadeBy" () (ERecordCreate "MadeBy" ((fa "mbRoots" (EListLit (ELit (LString "compiler/tools/agent_symbols.mdk")))) (fa "mbLeaves" (EListLit)) (fa "mbRecord" (ELit (LString "index-maker"))) (fa "mbLabel" (ELit (LString "index"))))))
(DTypeSig true "makerOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "makerOf" ((PVar "baked")) (EApp (EApp (EVar "Closure.makerOf") (EVar "indexMadeBy")) (EVar "baked")))
(DTypeSig true "makerIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "makerIn" ((PVar "baked") (PVar "root")) (EApp (EApp (EApp (EVar "Closure.makerIn") (EVar "indexMadeBy")) (EVar "baked")) (EVar "root")))
(DTypeSig false "recordPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "recordPath" ((PVar "root")) (EApp (EApp (EVar "Closure.recordPath") (EVar "indexMadeBy")) (EVar "root")))
(DTypeSig true "indexDigest" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "indexDigest" ((PVar "texts")) (EApp (EApp (EVar "Closure.closureDigest") (EVar "indexMadeBy")) (EVar "texts")))
(DTypeSig true "closureOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closureOf" ((PVar "byPath")) (EApp (EApp (EVar "Closure.closureOf") (EVar "indexMadeBy")) (EVar "byPath")))
# MARK
(DUse false (UseGroup ("driver" "source_closure") ((mem "MadeBy" true))))
(DUse false (UseAlias ("driver" "source_closure") "Closure"))
(DUse false (UseGroup ("hash_map") ((mem "HashMap" false))))
(DTypeSig true "indexMadeBy" (TyCon "MadeBy"))
(DFunDef false "indexMadeBy" () (ERecordCreate "MadeBy" ((fa "mbRoots" (EListLit (ELit (LString "compiler/tools/agent_symbols.mdk")))) (fa "mbLeaves" (EListLit)) (fa "mbRecord" (ELit (LString "index-maker"))) (fa "mbLabel" (ELit (LString "index"))))))
(DTypeSig true "makerOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "makerOf" ((PVar "baked")) (EApp (EApp (EVar "Closure.makerOf") (EVar "indexMadeBy")) (EVar "baked")))
(DTypeSig true "makerIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "makerIn" ((PVar "baked") (PVar "root")) (EApp (EApp (EApp (EVar "Closure.makerIn") (EVar "indexMadeBy")) (EVar "baked")) (EVar "root")))
(DTypeSig false "recordPath" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "recordPath" ((PVar "root")) (EApp (EApp (EVar "Closure.recordPath") (EVar "indexMadeBy")) (EVar "root")))
(DTypeSig true "indexDigest" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))
(DFunDef false "indexDigest" ((PVar "texts")) (EApp (EApp (EVar "Closure.closureDigest") (EVar "indexMadeBy")) (EVar "texts")))
(DTypeSig true "closureOf" (TyFun (TyApp (TyApp (TyCon "HashMap") (TyCon "String")) (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "closureOf" ((PVar "byPath")) (EApp (EApp (EVar "Closure.closureOf") (EVar "indexMadeBy")) (EVar "byPath")))
