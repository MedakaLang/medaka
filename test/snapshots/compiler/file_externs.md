# META
source_lines=212
stages=DESUGAR,MARK
# SOURCE
-- The externs that read, write, make or remove a file by its path.

import eval.array_externs.{doSetRef}
import eval.marshal.{
  tokenErr, resultToValue, unitResultToValue, vStringList, vIntArray, unIntArray
}
import eval.value.{Value(..)}

export
pReadFile : Value e -> <FileRead | e> Value e
pReadFile (VString path) = match readFile path
  Ok s => VCon "Ok" [VString s]
  Err m => VCon "Err" [VString m]
pReadFile _ = panic "readFile: not a String"

-- The tree evaluator has no pool: a start makes the blocking read and answers a
-- job that holds its result, so no take finds one in flight.  The texts of a
-- second take and of a take after a cancel are `mdk_read_job_take`'s.
startedRead : Value e -> Value e
startedRead result = VCon "Ok" [VCon "Some" [VRef (Ref result)]]

export
pReadFileStart : Value e -> <FileRead | e> Value e
pReadFileStart path = startedRead (pReadFile path)

export
pReadFileBlockStart : Value e -> <FileRead | e> Value e
pReadFileBlockStart (VString path) =
  startedRead (resultToValue (map VByteBlock (readFileBytes path)))
pReadFileBlockStart _ = panic "readFileBlockStartRaw: not a String"

-- A job's cell holds the result not yet taken, or one of these two.
jobTaken : Value e
jobTaken = VCon "$taken" []

jobCancelled : Value e
jobCancelled = VCon "$cancelled" []

export
pReadJobTake : Value e -> <e> Value e
pReadJobTake (VRef cell) =
  let held = !cell
  let answer = match held
    VCon "$cancelled" _ => tokenErr "ECANCELED" "the read was cancelled"
    VCon "$taken" _ =>
      tokenErr "EINVAL" "the result of the read was taken before"
    result =>
      let _ = doSetRef cell jobTaken
      result
  VCon "Some" [answer]
pReadJobTake _ = panic "readJobTakeRaw: not a read job"

export
pReadJobCancel : Value e -> <e> Value e
pReadJobCancel (VRef cell) =
  let _ = doSetRef cell jobCancelled
  VBool True
pReadJobCancel _ = panic "readJobCancelRaw: not a read job"

export
pHashFile : Value e -> <FileRead | e> Value e
pHashFile (VString path) = match hashFile path
  Ok s => VCon "Ok" [VString s]
  Err m => VCon "Err" [VString m]
pHashFile _ = panic "hashFile: not a String"

export
pCopyFile : Value e -> Value e -> <FileRead, FileWrite | e> Value e
pCopyFile (VString src) (VString dst) = unitResultToValue (copyFileRaw src dst)
pCopyFile _ _ = panic "copyFileRaw: expected String String"

export
pReadFileBytes : Value e -> <FileRead | e> Value e
pReadFileBytes (VString path) =
  resultToValue (map vIntArray (readFileBytes path))
pReadFileBytes _ = panic "readFileBytes: not a String"

export
pFileExists : Value e -> <FileRead | e> Value e
pFileExists (VString path) = VBool (fileExists path)
pFileExists _ = panic "fileExists: not a String"

export
pPathEntryExists : Value e -> <FileRead | e> Value e
pPathEntryExists (VString path) = VBool (pathEntryExists path)
pPathEntryExists _ = panic "pathEntryExists: not a String"

export
pFileMode : Value e -> <FileRead | e> Value e
pFileMode (VString path) = resultToValue (map VInt (fileMode path))
pFileMode _ = panic "fileMode: not a String"

export
pIsSymlink : Value e -> <FileRead | e> Value e
pIsSymlink (VString path) = resultToValue (map VBool (isSymlink path))
pIsSymlink _ = panic "isSymlink: not a String"

export
pSetFileMode : Value e -> Value e -> <FileWrite | e> Value e
pSetFileMode (VString path) (VInt mode) =
  unitResultToValue (setFileMode path mode)
pSetFileMode _ _ = panic "setFileMode: expected String Int"

export
pMakeTempDir : Value e -> <FileWrite | e> Value e
pMakeTempDir (VString prefix) = resultToValue (map VString (makeTempDir prefix))
pMakeTempDir _ = panic "makeTempDir: not a String"

export
pReadLink : Value e -> <FileRead | e> Value e
pReadLink (VString path) = resultToValue (map VString (readLink path))
pReadLink _ = panic "readLink: not a String"

export
pCreateSymlink : Value e -> Value e -> <FileWrite, FileLink | e> Value e
pCreateSymlink (VString target) (VString path) =
  unitResultToValue (createSymlink target path)
pCreateSymlink _ _ = panic "createSymlink: expected String String"

export
pSetModifiedTime : Value e -> Value e -> <FileWrite | e> Value e
pSetModifiedTime (VString path) (VFloat seconds) =
  unitResultToValue (setModifiedTime path seconds)
pSetModifiedTime _ _ = panic "setModifiedTime: expected String Float"

export
pCanonicalizePath : Value e -> <FileRead | e> Value e
pCanonicalizePath (VString path) =
  resultToValue (map VString (canonicalizePath path))
pCanonicalizePath _ = panic "canonicalizePath: not a String"

export
pListDir : Value e -> <FileRead | e> Value e
pListDir (VString path) = resultToValue (map vStringList (listDir path))
pListDir _ = panic "listDir: not a String"

-- Its size, whether it is a directory, whether it is a file, and its modification time.
export
pStatFile : Value e -> <FileRead | e> Value e
pStatFile (VString path) = resultToValue (map statTuple (statFile path))
pStatFile _ = panic "statFile: not a String"

statTuple : (Int, Bool, Bool, Float) -> Value e
statTuple (sz, isDir, isFile, mtime) =
  VTuple [VInt sz, VBool isDir, VBool isFile, VFloat mtime]

export
pWriteFile : Value e -> Value e -> <FileWrite | e> Value e
pWriteFile (VString path) (VString s) = unitResultToValue (writeFile path s)
pWriteFile _ _ = panic "writeFile: expected String String"

export
pWriteFileBytes : Value e -> Value e -> <FileWrite | e> Value e
pWriteFileBytes (VString path) bs =
  unitResultToValue (writeFileBytes path (unIntArray bs))
pWriteFileBytes _ _ = panic "writeFileBytes: expected String (Array Int)"

export
pWriteFileMode : Value e -> Value e -> Value e -> <FileWrite | e> Value e
pWriteFileMode (VString path) (VInt mode) (VString s) =
  unitResultToValue (writeFileMode path mode s)
pWriteFileMode _ _ _ = panic "writeFileMode: expected String Int String"

export
pAppendFile : Value e -> Value e -> <FileWrite | e> Value e
pAppendFile (VString path) (VString s) = unitResultToValue (appendFile path s)
pAppendFile _ _ = panic "appendFile: expected String String"

export
pAppendFileExceptStdout : Value e -> Value e -> <FileWrite | e> Value e
pAppendFileExceptStdout (VString path) (VString s) =
  unitResultToValue (appendFileExceptStdout path s)
pAppendFileExceptStdout _ _ =
  panic "appendFileExceptStdout: expected String String"

export
pCreatePrivateEntry : Value e -> Value e -> <FileWrite | e> Value e
pCreatePrivateEntry (VString path) (VBool directory) =
  match createPrivateEntryRaw path directory
    Ok created => VCon "Ok" [VBool created]
    Err reason => VCon "Err" [VString reason]
pCreatePrivateEntry _ _ = panic "createPrivateEntryRaw: expected String Bool"

export
pMakeDir : Value e -> <FileWrite | e> Value e
pMakeDir (VString path) = unitResultToValue (makeDir path)
pMakeDir _ = panic "makeDir: not a String"

export
pRemoveFile : Value e -> <FileWrite | e> Value e
pRemoveFile (VString path) = unitResultToValue (removeFile path)
pRemoveFile _ = panic "removeFile: not a String"

export
pRemoveDir : Value e -> <FileWrite | e> Value e
pRemoveDir (VString path) = unitResultToValue (removeDir path)
pRemoveDir _ = panic "removeDir: not a String"

export
pRename : Value e -> Value e -> <FileWrite | e> Value e
pRename (VString old) (VString new) = unitResultToValue (rename old new)
pRename _ _ = panic "rename: expected String String"

export
pRenameLink : Value e -> Value e -> <FileWrite, FileLink | e> Value e
pRenameLink (VString old) (VString new) = unitResultToValue (renameLink old new)
pRenameLink _ _ = panic "renameLink: expected String String"

export
pFsync : Value e -> <FileWrite | e> Value e
pFsync (VString path) = unitResultToValue (fsync path)
pFsync _ = panic "fsync: expected String"
# DESUGAR
(DUse false (UseGroup ("eval" "array_externs") ((mem "doSetRef" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "tokenErr" false) (mem "resultToValue" false) (mem "unitResultToValue" false) (mem "vStringList" false) (mem "vIntArray" false) (mem "unIntArray" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DTypeSig true "pReadFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadFile" ((PCon "VString" (PVar "path"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "s")) () (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EVar "VString") (EVar "s"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "m")))))))
(DFunDef false "pReadFile" (PWild) (EApp (EVar "panic") (ELit (LString "readFile: not a String"))))
(DTypeSig false "startedRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "startedRead" ((PVar "result")) (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EApp (EVar "VRef") (EApp (EVar "Ref") (EVar "result"))))))))
(DTypeSig true "pReadFileStart" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadFileStart" ((PVar "path")) (EApp (EVar "startedRead") (EApp (EVar "pReadFile") (EVar "path"))))
(DTypeSig true "pReadFileBlockStart" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadFileBlockStart" ((PCon "VString" (PVar "path"))) (EApp (EVar "startedRead") (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "VByteBlock")) (EApp (EVar "readFileBytes") (EVar "path"))))))
(DFunDef false "pReadFileBlockStart" (PWild) (EApp (EVar "panic") (ELit (LString "readFileBlockStartRaw: not a String"))))
(DTypeSig false "jobTaken" (TyApp (TyCon "Value") (TyVar "e")))
(DFunDef false "jobTaken" () (EApp (EApp (EVar "VCon") (ELit (LString "$taken"))) (EListLit)))
(DTypeSig false "jobCancelled" (TyApp (TyCon "Value") (TyVar "e")))
(DFunDef false "jobCancelled" () (EApp (EApp (EVar "VCon") (ELit (LString "$cancelled"))) (EListLit)))
(DTypeSig true "pReadJobTake" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadJobTake" ((PCon "VRef" (PVar "cell"))) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "cell"))) (DoLet false false (PVar "answer") (EMatch (EVar "held") (arm (PCon "VCon" (PLit (LString "$cancelled")) PWild) () (EApp (EApp (EVar "tokenErr") (ELit (LString "ECANCELED"))) (ELit (LString "the read was cancelled")))) (arm (PCon "VCon" (PLit (LString "$taken")) PWild) () (EApp (EApp (EVar "tokenErr") (ELit (LString "EINVAL"))) (ELit (LString "the result of the read was taken before")))) (arm (PVar "result") () (EBlock (DoLet false false PWild (EApp (EApp (EVar "doSetRef") (EVar "cell")) (EVar "jobTaken"))) (DoExpr (EVar "result")))))) (DoExpr (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EVar "answer"))))))
(DFunDef false "pReadJobTake" (PWild) (EApp (EVar "panic") (ELit (LString "readJobTakeRaw: not a read job"))))
(DTypeSig true "pReadJobCancel" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadJobCancel" ((PCon "VRef" (PVar "cell"))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "doSetRef") (EVar "cell")) (EVar "jobCancelled"))) (DoExpr (EApp (EVar "VBool") (EVar "True")))))
(DFunDef false "pReadJobCancel" (PWild) (EApp (EVar "panic") (ELit (LString "readJobCancelRaw: not a read job"))))
(DTypeSig true "pHashFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashFile" ((PCon "VString" (PVar "path"))) (EMatch (EApp (EVar "hashFile") (EVar "path")) (arm (PCon "Ok" (PVar "s")) () (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EVar "VString") (EVar "s"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "m")))))))
(DFunDef false "pHashFile" (PWild) (EApp (EVar "panic") (ELit (LString "hashFile: not a String"))))
(DTypeSig true "pCopyFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pCopyFile" ((PCon "VString" (PVar "src")) (PCon "VString" (PVar "dst"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "copyFileRaw") (EVar "src")) (EVar "dst"))))
(DFunDef false "pCopyFile" (PWild PWild) (EApp (EVar "panic") (ELit (LString "copyFileRaw: expected String String"))))
(DTypeSig true "pReadFileBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadFileBytes" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "vIntArray")) (EApp (EVar "readFileBytes") (EVar "path")))))
(DFunDef false "pReadFileBytes" (PWild) (EApp (EVar "panic") (ELit (LString "readFileBytes: not a String"))))
(DTypeSig true "pFileExists" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileExists" ((PCon "VString" (PVar "path"))) (EApp (EVar "VBool") (EApp (EVar "fileExists") (EVar "path"))))
(DFunDef false "pFileExists" (PWild) (EApp (EVar "panic") (ELit (LString "fileExists: not a String"))))
(DTypeSig true "pPathEntryExists" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pPathEntryExists" ((PCon "VString" (PVar "path"))) (EApp (EVar "VBool") (EApp (EVar "pathEntryExists") (EVar "path"))))
(DFunDef false "pPathEntryExists" (PWild) (EApp (EVar "panic") (ELit (LString "pathEntryExists: not a String"))))
(DTypeSig true "pFileMode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileMode" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "VInt")) (EApp (EVar "fileMode") (EVar "path")))))
(DFunDef false "pFileMode" (PWild) (EApp (EVar "panic") (ELit (LString "fileMode: not a String"))))
(DTypeSig true "pIsSymlink" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIsSymlink" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "VBool")) (EApp (EVar "isSymlink") (EVar "path")))))
(DFunDef false "pIsSymlink" (PWild) (EApp (EVar "panic") (ELit (LString "isSymlink: not a String"))))
(DTypeSig true "pSetFileMode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetFileMode" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "mode"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "setFileMode") (EVar "path")) (EVar "mode"))))
(DFunDef false "pSetFileMode" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setFileMode: expected String Int"))))
(DTypeSig true "pMakeTempDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pMakeTempDir" ((PCon "VString" (PVar "prefix"))) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "VString")) (EApp (EVar "makeTempDir") (EVar "prefix")))))
(DFunDef false "pMakeTempDir" (PWild) (EApp (EVar "panic") (ELit (LString "makeTempDir: not a String"))))
(DTypeSig true "pReadLink" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadLink" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "VString")) (EApp (EVar "readLink") (EVar "path")))))
(DFunDef false "pReadLink" (PWild) (EApp (EVar "panic") (ELit (LString "readLink: not a String"))))
(DTypeSig true "pCreateSymlink" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite" "FileLink") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pCreateSymlink" ((PCon "VString" (PVar "target")) (PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "path"))))
(DFunDef false "pCreateSymlink" (PWild PWild) (EApp (EVar "panic") (ELit (LString "createSymlink: expected String String"))))
(DTypeSig true "pSetModifiedTime" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetModifiedTime" ((PCon "VString" (PVar "path")) (PCon "VFloat" (PVar "seconds"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "setModifiedTime") (EVar "path")) (EVar "seconds"))))
(DFunDef false "pSetModifiedTime" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setModifiedTime: expected String Float"))))
(DTypeSig true "pCanonicalizePath" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCanonicalizePath" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "VString")) (EApp (EVar "canonicalizePath") (EVar "path")))))
(DFunDef false "pCanonicalizePath" (PWild) (EApp (EVar "panic") (ELit (LString "canonicalizePath: not a String"))))
(DTypeSig true "pListDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pListDir" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "vStringList")) (EApp (EVar "listDir") (EVar "path")))))
(DFunDef false "pListDir" (PWild) (EApp (EVar "panic") (ELit (LString "listDir: not a String"))))
(DTypeSig true "pStatFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStatFile" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EVar "map") (EVar "statTuple")) (EApp (EVar "statFile") (EVar "path")))))
(DFunDef false "pStatFile" (PWild) (EApp (EVar "panic") (ELit (LString "statFile: not a String"))))
(DTypeSig false "statTuple" (TyFun (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Bool") (TyCon "Float")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "statTuple" ((PTuple (PVar "sz") (PVar "isDir") (PVar "isFile") (PVar "mtime"))) (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "sz")) (EApp (EVar "VBool") (EVar "isDir")) (EApp (EVar "VBool") (EVar "isFile")) (EApp (EVar "VFloat") (EVar "mtime")))))
(DTypeSig true "pWriteFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pWriteFile" ((PCon "VString" (PVar "path")) (PCon "VString" (PVar "s"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "s"))))
(DFunDef false "pWriteFile" (PWild PWild) (EApp (EVar "panic") (ELit (LString "writeFile: expected String String"))))
(DTypeSig true "pWriteFileBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pWriteFileBytes" ((PCon "VString" (PVar "path")) (PVar "bs")) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EApp (EVar "unIntArray") (EVar "bs")))))
(DFunDef false "pWriteFileBytes" (PWild PWild) (EApp (EVar "panic") (ELit (LString "writeFileBytes: expected String (Array Int)"))))
(DTypeSig true "pWriteFileMode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pWriteFileMode" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "mode")) (PCon "VString" (PVar "s"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EApp (EVar "writeFileMode") (EVar "path")) (EVar "mode")) (EVar "s"))))
(DFunDef false "pWriteFileMode" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "writeFileMode: expected String Int String"))))
(DTypeSig true "pAppendFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pAppendFile" ((PCon "VString" (PVar "path")) (PCon "VString" (PVar "s"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "appendFile") (EVar "path")) (EVar "s"))))
(DFunDef false "pAppendFile" (PWild PWild) (EApp (EVar "panic") (ELit (LString "appendFile: expected String String"))))
(DTypeSig true "pAppendFileExceptStdout" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pAppendFileExceptStdout" ((PCon "VString" (PVar "path")) (PCon "VString" (PVar "s"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "appendFileExceptStdout") (EVar "path")) (EVar "s"))))
(DFunDef false "pAppendFileExceptStdout" (PWild PWild) (EApp (EVar "panic") (ELit (LString "appendFileExceptStdout: expected String String"))))
(DTypeSig true "pCreatePrivateEntry" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pCreatePrivateEntry" ((PCon "VString" (PVar "path")) (PCon "VBool" (PVar "directory"))) (EMatch (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "directory")) (arm (PCon "Ok" (PVar "created")) () (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EVar "VBool") (EVar "created"))))) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "reason")))))))
(DFunDef false "pCreatePrivateEntry" (PWild PWild) (EApp (EVar "panic") (ELit (LString "createPrivateEntryRaw: expected String Bool"))))
(DTypeSig true "pMakeDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pMakeDir" ((PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EVar "makeDir") (EVar "path"))))
(DFunDef false "pMakeDir" (PWild) (EApp (EVar "panic") (ELit (LString "makeDir: not a String"))))
(DTypeSig true "pRemoveFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pRemoveFile" ((PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EVar "removeFile") (EVar "path"))))
(DFunDef false "pRemoveFile" (PWild) (EApp (EVar "panic") (ELit (LString "removeFile: not a String"))))
(DTypeSig true "pRemoveDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pRemoveDir" ((PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EVar "removeDir") (EVar "path"))))
(DFunDef false "pRemoveDir" (PWild) (EApp (EVar "panic") (ELit (LString "removeDir: not a String"))))
(DTypeSig true "pRename" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRename" ((PCon "VString" (PVar "old")) (PCon "VString" (PVar "new"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "rename") (EVar "old")) (EVar "new"))))
(DFunDef false "pRename" (PWild PWild) (EApp (EVar "panic") (ELit (LString "rename: expected String String"))))
(DTypeSig true "pRenameLink" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite" "FileLink") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRenameLink" ((PCon "VString" (PVar "old")) (PCon "VString" (PVar "new"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "renameLink") (EVar "old")) (EVar "new"))))
(DFunDef false "pRenameLink" (PWild PWild) (EApp (EVar "panic") (ELit (LString "renameLink: expected String String"))))
(DTypeSig true "pFsync" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFsync" ((PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EVar "fsync") (EVar "path"))))
(DFunDef false "pFsync" (PWild) (EApp (EVar "panic") (ELit (LString "fsync: expected String"))))
# MARK
(DUse false (UseGroup ("eval" "array_externs") ((mem "doSetRef" false))))
(DUse false (UseGroup ("eval" "marshal") ((mem "tokenErr" false) (mem "resultToValue" false) (mem "unitResultToValue" false) (mem "vStringList" false) (mem "vIntArray" false) (mem "unIntArray" false))))
(DUse false (UseGroup ("eval" "value") ((mem "Value" true))))
(DTypeSig true "pReadFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadFile" ((PCon "VString" (PVar "path"))) (EMatch (EApp (EVar "readFile") (EVar "path")) (arm (PCon "Ok" (PVar "s")) () (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EVar "VString") (EVar "s"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "m")))))))
(DFunDef false "pReadFile" (PWild) (EApp (EVar "panic") (ELit (LString "readFile: not a String"))))
(DTypeSig false "startedRead" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "startedRead" ((PVar "result")) (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EApp (EVar "VRef") (EApp (EVar "Ref") (EVar "result"))))))))
(DTypeSig true "pReadFileStart" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadFileStart" ((PVar "path")) (EApp (EVar "startedRead") (EApp (EVar "pReadFile") (EVar "path"))))
(DTypeSig true "pReadFileBlockStart" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadFileBlockStart" ((PCon "VString" (PVar "path"))) (EApp (EVar "startedRead") (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "VByteBlock")) (EApp (EVar "readFileBytes") (EVar "path"))))))
(DFunDef false "pReadFileBlockStart" (PWild) (EApp (EVar "panic") (ELit (LString "readFileBlockStartRaw: not a String"))))
(DTypeSig false "jobTaken" (TyApp (TyCon "Value") (TyVar "e")))
(DFunDef false "jobTaken" () (EApp (EApp (EVar "VCon") (ELit (LString "$taken"))) (EListLit)))
(DTypeSig false "jobCancelled" (TyApp (TyCon "Value") (TyVar "e")))
(DFunDef false "jobCancelled" () (EApp (EApp (EVar "VCon") (ELit (LString "$cancelled"))) (EListLit)))
(DTypeSig true "pReadJobTake" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadJobTake" ((PCon "VRef" (PVar "cell"))) (EBlock (DoLet false false (PVar "held") (EUnOp "!" (EVar "cell"))) (DoLet false false (PVar "answer") (EMatch (EVar "held") (arm (PCon "VCon" (PLit (LString "$cancelled")) PWild) () (EApp (EApp (EVar "tokenErr") (ELit (LString "ECANCELED"))) (ELit (LString "the read was cancelled")))) (arm (PCon "VCon" (PLit (LString "$taken")) PWild) () (EApp (EApp (EVar "tokenErr") (ELit (LString "EINVAL"))) (ELit (LString "the result of the read was taken before")))) (arm (PVar "result") () (EBlock (DoLet false false PWild (EApp (EApp (EVar "doSetRef") (EVar "cell")) (EVar "jobTaken"))) (DoExpr (EVar "result")))))) (DoExpr (EApp (EApp (EVar "VCon") (ELit (LString "Some"))) (EListLit (EVar "answer"))))))
(DFunDef false "pReadJobTake" (PWild) (EApp (EVar "panic") (ELit (LString "readJobTakeRaw: not a read job"))))
(DTypeSig true "pReadJobCancel" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect () (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadJobCancel" ((PCon "VRef" (PVar "cell"))) (EBlock (DoLet false false PWild (EApp (EApp (EVar "doSetRef") (EVar "cell")) (EVar "jobCancelled"))) (DoExpr (EApp (EVar "VBool") (EVar "True")))))
(DFunDef false "pReadJobCancel" (PWild) (EApp (EVar "panic") (ELit (LString "readJobCancelRaw: not a read job"))))
(DTypeSig true "pHashFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pHashFile" ((PCon "VString" (PVar "path"))) (EMatch (EApp (EVar "hashFile") (EVar "path")) (arm (PCon "Ok" (PVar "s")) () (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EVar "VString") (EVar "s"))))) (arm (PCon "Err" (PVar "m")) () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "m")))))))
(DFunDef false "pHashFile" (PWild) (EApp (EVar "panic") (ELit (LString "hashFile: not a String"))))
(DTypeSig true "pCopyFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead" "FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pCopyFile" ((PCon "VString" (PVar "src")) (PCon "VString" (PVar "dst"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "copyFileRaw") (EVar "src")) (EVar "dst"))))
(DFunDef false "pCopyFile" (PWild PWild) (EApp (EVar "panic") (ELit (LString "copyFileRaw: expected String String"))))
(DTypeSig true "pReadFileBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadFileBytes" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "vIntArray")) (EApp (EVar "readFileBytes") (EVar "path")))))
(DFunDef false "pReadFileBytes" (PWild) (EApp (EVar "panic") (ELit (LString "readFileBytes: not a String"))))
(DTypeSig true "pFileExists" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileExists" ((PCon "VString" (PVar "path"))) (EApp (EVar "VBool") (EApp (EVar "fileExists") (EVar "path"))))
(DFunDef false "pFileExists" (PWild) (EApp (EVar "panic") (ELit (LString "fileExists: not a String"))))
(DTypeSig true "pPathEntryExists" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pPathEntryExists" ((PCon "VString" (PVar "path"))) (EApp (EVar "VBool") (EApp (EVar "pathEntryExists") (EVar "path"))))
(DFunDef false "pPathEntryExists" (PWild) (EApp (EVar "panic") (ELit (LString "pathEntryExists: not a String"))))
(DTypeSig true "pFileMode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFileMode" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "VInt")) (EApp (EVar "fileMode") (EVar "path")))))
(DFunDef false "pFileMode" (PWild) (EApp (EVar "panic") (ELit (LString "fileMode: not a String"))))
(DTypeSig true "pIsSymlink" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pIsSymlink" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "VBool")) (EApp (EVar "isSymlink") (EVar "path")))))
(DFunDef false "pIsSymlink" (PWild) (EApp (EVar "panic") (ELit (LString "isSymlink: not a String"))))
(DTypeSig true "pSetFileMode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetFileMode" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "mode"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "setFileMode") (EVar "path")) (EVar "mode"))))
(DFunDef false "pSetFileMode" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setFileMode: expected String Int"))))
(DTypeSig true "pMakeTempDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pMakeTempDir" ((PCon "VString" (PVar "prefix"))) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "VString")) (EApp (EVar "makeTempDir") (EVar "prefix")))))
(DFunDef false "pMakeTempDir" (PWild) (EApp (EVar "panic") (ELit (LString "makeTempDir: not a String"))))
(DTypeSig true "pReadLink" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pReadLink" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "VString")) (EApp (EVar "readLink") (EVar "path")))))
(DFunDef false "pReadLink" (PWild) (EApp (EVar "panic") (ELit (LString "readLink: not a String"))))
(DTypeSig true "pCreateSymlink" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite" "FileLink") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pCreateSymlink" ((PCon "VString" (PVar "target")) (PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "createSymlink") (EVar "target")) (EVar "path"))))
(DFunDef false "pCreateSymlink" (PWild PWild) (EApp (EVar "panic") (ELit (LString "createSymlink: expected String String"))))
(DTypeSig true "pSetModifiedTime" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pSetModifiedTime" ((PCon "VString" (PVar "path")) (PCon "VFloat" (PVar "seconds"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "setModifiedTime") (EVar "path")) (EVar "seconds"))))
(DFunDef false "pSetModifiedTime" (PWild PWild) (EApp (EVar "panic") (ELit (LString "setModifiedTime: expected String Float"))))
(DTypeSig true "pCanonicalizePath" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pCanonicalizePath" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "VString")) (EApp (EVar "canonicalizePath") (EVar "path")))))
(DFunDef false "pCanonicalizePath" (PWild) (EApp (EVar "panic") (ELit (LString "canonicalizePath: not a String"))))
(DTypeSig true "pListDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pListDir" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "vStringList")) (EApp (EVar "listDir") (EVar "path")))))
(DFunDef false "pListDir" (PWild) (EApp (EVar "panic") (ELit (LString "listDir: not a String"))))
(DTypeSig true "pStatFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileRead") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pStatFile" ((PCon "VString" (PVar "path"))) (EApp (EVar "resultToValue") (EApp (EApp (EMethodRef "map") (EVar "statTuple")) (EApp (EVar "statFile") (EVar "path")))))
(DFunDef false "pStatFile" (PWild) (EApp (EVar "panic") (ELit (LString "statFile: not a String"))))
(DTypeSig false "statTuple" (TyFun (TyTuple (TyCon "Int") (TyCon "Bool") (TyCon "Bool") (TyCon "Float")) (TyApp (TyCon "Value") (TyVar "e"))))
(DFunDef false "statTuple" ((PTuple (PVar "sz") (PVar "isDir") (PVar "isFile") (PVar "mtime"))) (EApp (EVar "VTuple") (EListLit (EApp (EVar "VInt") (EVar "sz")) (EApp (EVar "VBool") (EVar "isDir")) (EApp (EVar "VBool") (EVar "isFile")) (EApp (EVar "VFloat") (EVar "mtime")))))
(DTypeSig true "pWriteFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pWriteFile" ((PCon "VString" (PVar "path")) (PCon "VString" (PVar "s"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "s"))))
(DFunDef false "pWriteFile" (PWild PWild) (EApp (EVar "panic") (ELit (LString "writeFile: expected String String"))))
(DTypeSig true "pWriteFileBytes" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pWriteFileBytes" ((PCon "VString" (PVar "path")) (PVar "bs")) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "writeFileBytes") (EVar "path")) (EApp (EVar "unIntArray") (EVar "bs")))))
(DFunDef false "pWriteFileBytes" (PWild PWild) (EApp (EVar "panic") (ELit (LString "writeFileBytes: expected String (Array Int)"))))
(DTypeSig true "pWriteFileMode" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))))
(DFunDef false "pWriteFileMode" ((PCon "VString" (PVar "path")) (PCon "VInt" (PVar "mode")) (PCon "VString" (PVar "s"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EApp (EVar "writeFileMode") (EVar "path")) (EVar "mode")) (EVar "s"))))
(DFunDef false "pWriteFileMode" (PWild PWild PWild) (EApp (EVar "panic") (ELit (LString "writeFileMode: expected String Int String"))))
(DTypeSig true "pAppendFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pAppendFile" ((PCon "VString" (PVar "path")) (PCon "VString" (PVar "s"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "appendFile") (EVar "path")) (EVar "s"))))
(DFunDef false "pAppendFile" (PWild PWild) (EApp (EVar "panic") (ELit (LString "appendFile: expected String String"))))
(DTypeSig true "pAppendFileExceptStdout" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pAppendFileExceptStdout" ((PCon "VString" (PVar "path")) (PCon "VString" (PVar "s"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "appendFileExceptStdout") (EVar "path")) (EVar "s"))))
(DFunDef false "pAppendFileExceptStdout" (PWild PWild) (EApp (EVar "panic") (ELit (LString "appendFileExceptStdout: expected String String"))))
(DTypeSig true "pCreatePrivateEntry" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pCreatePrivateEntry" ((PCon "VString" (PVar "path")) (PCon "VBool" (PVar "directory"))) (EMatch (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "directory")) (arm (PCon "Ok" (PVar "created")) () (EApp (EApp (EVar "VCon") (ELit (LString "Ok"))) (EListLit (EApp (EVar "VBool") (EVar "created"))))) (arm (PCon "Err" (PVar "reason")) () (EApp (EApp (EVar "VCon") (ELit (LString "Err"))) (EListLit (EApp (EVar "VString") (EVar "reason")))))))
(DFunDef false "pCreatePrivateEntry" (PWild PWild) (EApp (EVar "panic") (ELit (LString "createPrivateEntryRaw: expected String Bool"))))
(DTypeSig true "pMakeDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pMakeDir" ((PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EVar "makeDir") (EVar "path"))))
(DFunDef false "pMakeDir" (PWild) (EApp (EVar "panic") (ELit (LString "makeDir: not a String"))))
(DTypeSig true "pRemoveFile" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pRemoveFile" ((PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EVar "removeFile") (EVar "path"))))
(DFunDef false "pRemoveFile" (PWild) (EApp (EVar "panic") (ELit (LString "removeFile: not a String"))))
(DTypeSig true "pRemoveDir" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pRemoveDir" ((PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EVar "removeDir") (EVar "path"))))
(DFunDef false "pRemoveDir" (PWild) (EApp (EVar "panic") (ELit (LString "removeDir: not a String"))))
(DTypeSig true "pRename" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRename" ((PCon "VString" (PVar "old")) (PCon "VString" (PVar "new"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "rename") (EVar "old")) (EVar "new"))))
(DFunDef false "pRename" (PWild PWild) (EApp (EVar "panic") (ELit (LString "rename: expected String String"))))
(DTypeSig true "pRenameLink" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite" "FileLink") (Some "e") (TyApp (TyCon "Value") (TyVar "e"))))))
(DFunDef false "pRenameLink" ((PCon "VString" (PVar "old")) (PCon "VString" (PVar "new"))) (EApp (EVar "unitResultToValue") (EApp (EApp (EVar "renameLink") (EVar "old")) (EVar "new"))))
(DFunDef false "pRenameLink" (PWild PWild) (EApp (EVar "panic") (ELit (LString "renameLink: expected String String"))))
(DTypeSig true "pFsync" (TyFun (TyApp (TyCon "Value") (TyVar "e")) (TyEffect ("FileWrite") (Some "e") (TyApp (TyCon "Value") (TyVar "e")))))
(DFunDef false "pFsync" ((PCon "VString" (PVar "path"))) (EApp (EVar "unitResultToValue") (EApp (EVar "fsync") (EVar "path"))))
(DFunDef false "pFsync" (PWild) (EApp (EVar "panic") (ELit (LString "fsync: expected String"))))
