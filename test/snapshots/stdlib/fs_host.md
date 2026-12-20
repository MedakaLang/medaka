# META
source_lines=106
stages=DESUGAR,MARK
# SOURCE
{- | The file primitives under a second name, for `fs` to call.

   `fs` defines `readFile`, `writeFile` and the rest with a typed error, so
   inside `fs` those names are its own and the primitives cannot be written.
   Each function here is the primitive, with its `Result String`. A program
   calls `fs`, or the primitive by its own name. -}

{- | The primitive `readFile`. -}
export
readFileRaw : (path : String) -> <FileRead path> Result String String
readFileRaw path = readFile path

{- | The primitive `readFileBytes`. -}
export
readFileBytesRaw : (path : String) -> <FileRead path> Result String (Array Int)
readFileBytesRaw path = readFileBytes path

{- | The primitive `writeFile`. -}
export
writeFileRaw : (path : String) -> String -> <FileWrite path> Result String Unit
writeFileRaw path text = writeFile path text

{- | The primitive `writeFileBytes`. -}
export
writeFileBytesRaw : (path : String) ->
  Array Int ->
  <FileWrite path> Result String Unit
writeFileBytesRaw path content = writeFileBytes path content

{- | The primitive `appendFile`. -}
export
appendFileRaw : (path : String) -> String -> <FileWrite path> Result String Unit
appendFileRaw path text = appendFile path text

{- | The primitive `listDir`. -}
export
listDirRaw : (path : String) -> <FileRead path> Result String (List String)
listDirRaw path = listDir path

{- | The primitive `makeDir`. -}
export
makeDirRaw : (path : String) -> <FileWrite path> Result String Unit
makeDirRaw path = makeDir path

{- | The primitive `removeFile`. -}
export
removeFileRaw : (path : String) -> <FileWrite path> Result String Unit
removeFileRaw path = removeFile path

{- | The primitive `removeDir`. -}
export
removeDirRaw : (path : String) -> <FileWrite path> Result String Unit
removeDirRaw path = removeDir path

{- | The primitive `rename`. -}
export
renameRaw : (src : String) ->
  (dst : String) ->
  <FileWrite src, FileWrite dst> Result String Unit
renameRaw src dst = rename src dst

{- | The primitive `renameLink`. -}
export
renameLinkRaw : (src : String) ->
  (dst : String) ->
  <FileWrite src, FileWrite dst, FileLink> Result String Unit
renameLinkRaw src dst = renameLink src dst

{- | The primitive `canonicalizePath`. -}
export
canonicalizePathRaw : (path : String) -> <FileRead path> Result String String
canonicalizePathRaw path = canonicalizePath path

{- | The primitive `readLink`. -}
export
readLinkRaw : (path : String) -> <FileRead path> Result String String
readLinkRaw path = readLink path

{- | The primitive `createSymlink`. -}
export
createSymlinkRaw : (target : String) ->
  (path : String) ->
  <FileWrite path, FileLink> Result String Unit
createSymlinkRaw target path = createSymlink target path

{- | The primitive `fileMode`. -}
export
fileModeRaw : (path : String) -> <FileRead path> Result String Int
fileModeRaw path = fileMode path

{- | The primitive `setFileMode`. -}
export
setFileModeRaw : (path : String) -> Int -> <FileWrite path> Result String Unit
setFileModeRaw path mode = setFileMode path mode

{- | The primitive `setModifiedTime`. -}
export
setModifiedTimeRaw : (path : String) ->
  Float ->
  <FileWrite path> Result String Unit
setModifiedTimeRaw path seconds = setModifiedTime path seconds

{- | The primitive `fsync`. -}
export
fsyncRaw : (path : String) -> <FileWrite path> Result String Unit
fsyncRaw path = fsync path
# DESUGAR
(DTypeSig true "readFileRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readFileRaw" ((PVar "path")) (EApp (EVar "readFile") (EVar "path")))
(DTypeSig true "readFileBytesRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DFunDef false "readFileBytesRaw" ((PVar "path")) (EApp (EVar "readFileBytes") (EVar "path")))
(DTypeSig true "writeFileRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeFileRaw" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")))
(DTypeSig true "writeFileBytesRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeFileBytesRaw" ((PVar "path") (PVar "content")) (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "content")))
(DTypeSig true "appendFileRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "appendFileRaw" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "appendFile") (EVar "path")) (EVar "text")))
(DTypeSig true "listDirRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "listDirRaw" ((PVar "path")) (EApp (EVar "listDir") (EVar "path")))
(DTypeSig true "makeDirRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "makeDirRaw" ((PVar "path")) (EApp (EVar "makeDir") (EVar "path")))
(DTypeSig true "removeFileRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeFileRaw" ((PVar "path")) (EApp (EVar "removeFile") (EVar "path")))
(DTypeSig true "removeDirRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeDirRaw" ((PVar "path")) (EApp (EVar "removeDir") (EVar "path")))
(DTypeSig true "renameRaw" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "renameRaw" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "rename") (EVar "src")) (EVar "dst")))
(DTypeSig true "renameLinkRaw" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "renameLinkRaw" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "renameLink") (EVar "src")) (EVar "dst")))
(DTypeSig true "canonicalizePathRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "canonicalizePathRaw" ((PVar "path")) (EApp (EVar "canonicalizePath") (EVar "path")))
(DTypeSig true "readLinkRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readLinkRaw" ((PVar "path")) (EApp (EVar "readLink") (EVar "path")))
(DTypeSig true "createSymlinkRaw" (TyFun (TyNamed "target" (TyCon "String")) (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "createSymlinkRaw" ((PVar "target") (PVar "path")) (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "path")))
(DTypeSig true "fileModeRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "fileModeRaw" ((PVar "path")) (EApp (EVar "fileMode") (EVar "path")))
(DTypeSig true "setFileModeRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "setFileModeRaw" ((PVar "path") (PVar "mode")) (EApp (EApp (EVar "setFileMode") (EVar "path")) (EVar "mode")))
(DTypeSig true "setModifiedTimeRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Float") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "setModifiedTimeRaw" ((PVar "path") (PVar "seconds")) (EApp (EApp (EVar "setModifiedTime") (EVar "path")) (EVar "seconds")))
(DTypeSig true "fsyncRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "fsyncRaw" ((PVar "path")) (EApp (EVar "fsync") (EVar "path")))
# MARK
(DTypeSig true "readFileRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readFileRaw" ((PVar "path")) (EApp (EVar "readFile") (EVar "path")))
(DTypeSig true "readFileBytesRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "Array") (TyCon "Int"))))))
(DFunDef false "readFileBytesRaw" ((PVar "path")) (EApp (EVar "readFileBytes") (EVar "path")))
(DTypeSig true "writeFileRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeFileRaw" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")))
(DTypeSig true "writeFileBytesRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyApp (TyCon "Array") (TyCon "Int")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeFileBytesRaw" ((PVar "path") (PVar "content")) (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EVar "content")))
(DTypeSig true "appendFileRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "String") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "appendFileRaw" ((PVar "path") (PVar "text")) (EApp (EApp (EVar "appendFile") (EVar "path")) (EVar "text")))
(DTypeSig true "listDirRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "listDirRaw" ((PVar "path")) (EApp (EVar "listDir") (EVar "path")))
(DTypeSig true "makeDirRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "makeDirRaw" ((PVar "path")) (EApp (EVar "makeDir") (EVar "path")))
(DTypeSig true "removeFileRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeFileRaw" ((PVar "path")) (EApp (EVar "removeFile") (EVar "path")))
(DTypeSig true "removeDirRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "removeDirRaw" ((PVar "path")) (EApp (EVar "removeDir") (EVar "path")))
(DTypeSig true "renameRaw" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "renameRaw" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "rename") (EVar "src")) (EVar "dst")))
(DTypeSig true "renameLinkRaw" (TyFun (TyNamed "src" (TyCon "String")) (TyFun (TyNamed "dst" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "src")) (atom "FileWrite" (name "dst")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "renameLinkRaw" ((PVar "src") (PVar "dst")) (EApp (EApp (EVar "renameLink") (EVar "src")) (EVar "dst")))
(DTypeSig true "canonicalizePathRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "canonicalizePathRaw" ((PVar "path")) (EApp (EVar "canonicalizePath") (EVar "path")))
(DTypeSig true "readLinkRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readLinkRaw" ((PVar "path")) (EApp (EVar "readLink") (EVar "path")))
(DTypeSig true "createSymlinkRaw" (TyFun (TyNamed "target" (TyCon "String")) (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path")) "FileLink") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "createSymlinkRaw" ((PVar "target") (PVar "path")) (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "path")))
(DTypeSig true "fileModeRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileRead" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Int")))))
(DFunDef false "fileModeRaw" ((PVar "path")) (EApp (EVar "fileMode") (EVar "path")))
(DTypeSig true "setFileModeRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Int") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "setFileModeRaw" ((PVar "path") (PVar "mode")) (EApp (EApp (EVar "setFileMode") (EVar "path")) (EVar "mode")))
(DTypeSig true "setModifiedTimeRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyFun (TyCon "Float") (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "setModifiedTimeRaw" ((PVar "path") (PVar "seconds")) (EApp (EApp (EVar "setModifiedTime") (EVar "path")) (EVar "seconds")))
(DTypeSig true "fsyncRaw" (TyFun (TyNamed "path" (TyCon "String")) (TyEffect ((atom "FileWrite" (name "path"))) None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "fsyncRaw" ((PVar "path")) (EApp (EVar "fsync") (EVar "path")))
