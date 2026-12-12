# META
source_lines=37
stages=DESUGAR,MARK
# SOURCE
{- | Owner-only file permissions and private file writes. -}

{- | The permission bits of a file only its owner may read or write:
   `rw-------`, `0600` as the chmod command spells it.

   `writeFilePrivate` writes at this mode, and `isPrivateMode` accepts it. -}
export
ownerOnlyMode : Int
ownerOnlyMode = 384

{- | Whether permission bits keep a file to its owner, with no group or
   other bit set.

   A secret at any wider mode is readable by another account on the same
   host, so a program that reads one should refuse it. `fileMode` reads a
   path's bits.

   > isPrivateMode ownerOnlyMode
   True
   > isPrivateMode 420
   False
   > isPrivateMode 448
   True -}
export
isPrivateMode : Int -> Bool
isPrivateMode mode = bitAnd mode 63 == 0

{- | Writes a string to a file that only its owner may read or write, at
   `ownerOnlyMode`.

   The contents never exist at a wider mode: an existing file at a wider one
   is narrowed before they are written. Use it for a secret. -}
export
writeFilePrivate : (path : String) ->
  String ->
  <FileWrite path> Result String Unit
writeFilePrivate path content = writeFileMode path ownerOnlyMode content
# DESUGAR
(DTypeSig true "ownerOnlyMode" (TyCon "Int"))
(DFunDef false "ownerOnlyMode" () (ELit (LInt 384)))
(DTypeSig true "isPrivateMode" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isPrivateMode" ((PVar "mode")) (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 63))) (ELit (LInt 0))))
(DTypeSig true "writeFilePrivate" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeFilePrivate" ((PVar "path") (PVar "content")) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "path")) (EVar "ownerOnlyMode")) (EVar "content")))
# MARK
(DTypeSig true "ownerOnlyMode" (TyCon "Int"))
(DFunDef false "ownerOnlyMode" () (ELit (LInt 384)))
(DTypeSig true "isPrivateMode" (TyFun (TyCon "Int") (TyCon "Bool")))
(DFunDef false "isPrivateMode" ((PVar "mode")) (EBinOp "==" (EApp (EApp (EVar "bitAnd") (EVar "mode")) (ELit (LInt 63))) (ELit (LInt 0))))
(DTypeSig true "writeFilePrivate" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeFilePrivate" ((PVar "path") (PVar "content")) (EApp (EApp (EApp (EVar "writeFileMode") (EVar "path")) (EVar "ownerOnlyMode")) (EVar "content")))
