# META
source_lines=140
stages=DESUGAR,MARK
# SOURCE
{- | Private temporary files and directories, made in a directory you choose.

   `createFileIn` and `createDirIn` create an entry and return its path.
   The caller owns the entry and removes it when finished. Use `withFileIn`
   to remove a temporary file when a callback returns.

   The parent must already exist. A relative parent produces a relative
   path. Later operations reopen the entry by name, so use a parent where
   other users cannot rename your entries. Names come from operating-system
   entropy, independently of `setSeed`. As with `osEntropyBytes`, failure
   of the entropy source panics. Filesystem errors are returned in `Err`. -}

import bytes.{fromArrayAssumeByteDomain}
import io_error.{IoError, Kind(..), fromHostTextAt, new, newAt}
import hex as Hex
import path.{join}

tempName : Unit -> <Rand> String
tempName () =
  "medaka-" ++ Hex.encode (fromArrayAssumeByteDomain (osEntropyBytes 16))

-- Exclusive creation decides whether a candidate is free in one operation.
-- A bound on collisions prevents a faulty name source from looping forever.
tryNames : String ->
  (Unit -> <e> String) ->
  (String -> <e> Result String Bool) ->
  <e> Result IoError String
tryNames "" _ _ =
  Err (new InvalidInput "temporary entry requires a parent directory")
tryNames directory next create = go 16
  where
    go 0 =
      Err
        (newAt
          directory
          AlreadyExists
          "could not create a temporary entry after 16 name collisions")
    go remaining = do
      let path = join directory (next ())
      created <- mapErr (fromHostTextAt path) (create path)
      if created then Ok path else go (remaining - 1)

{- | Creates an empty file in `directory` and returns its path.
   The new file grants at most owner read and write permissions (`0600`).
   If a candidate name already exists, another name is tried without
   modifying the existing entry. The caller is responsible for removal.

   > map removeFile (createFileIn ".")
   Ok (Ok ()) -}
export
createFileIn : String -> <Rand, FileWrite> Result IoError String
createFileIn directory =
  tryNames directory tempName (path => createPrivateEntryRaw path False)

{- | Creates an empty directory in `directory` and returns its path.
   The new directory grants at most owner read, write, and search permissions
   (`0700`). The caller removes its contents and then the directory.

   > map removeDir (createDirIn ".")
   Ok (Ok ()) -}
export
createDirIn : String -> <Rand, FileWrite> Result IoError String
createDirIn directory =
  tryNames directory tempName (path => createPrivateEntryRaw path True)

{- | Creates a private temporary file, passes its path to `body`, and removes
   it when `body` returns. Leave the file at that path for cleanup.
   A callback error takes precedence over a removal error. If the callback
   succeeds and removal fails, the result is the removal error.

   > withFileIn "." (path => Ok (fileExists path))
   Ok True -}
export
withFileIn : String ->
  (String -> <e> Result IoError a) ->
  <Rand, FileWrite | e> Result IoError a
withFileIn directory body = do
  path <- createFileIn directory
  let outcome = body path
  let removed = mapErr (fromHostTextAt path) (removeFile path)
  value <- outcome
  map (_ => value) removed

prop "temporary entry creation retries collisions in order" (number : Int) =
  let collisions = bitAnd number 15
  let calls = Ref 0
  let names = Ref 0
  let result =
    tryNames
      "parent"
      (_ =>
        names := !names + 1
        intToString !names)
      (path =>
        calls := !calls + 1
        if path /= "parent/\{!calls}" then
          Err "unexpected candidate"
        else
          Ok (!calls > collisions))
  result == Ok "parent/\{collisions + 1}" && !calls == collisions + 1

prop "temporary entry creation bounds repeated collisions" (number : Int) =
  let calls = Ref 0
  let result =
    tryNames
      "parent"
      (_ => intToString number)
      (_ =>
        calls := !calls + 1
        Ok False)
  match result
    Err _ => !calls == 16
    Ok _ => False

prop "temporary entry creation stops on the first filesystem error" (number : Int) =
  let calls = Ref 0
  let reason = intToString number
  let result =
    tryNames
      "parent"
      (_ => "candidate")
      (_ =>
        calls := !calls + 1
        Err reason)
  mapErr (e => e.message) result == Err reason && !calls == 1

prop "an empty parent calls neither temporary-entry function" (number : Int) =
  let calls = Ref 0
  let result =
    tryNames
      ""
      (_ =>
        calls := !calls + 1
        intToString number)
      (_ =>
        calls := !calls + 1
        Ok True)
  match result
    Err _ => !calls == 0
    Ok _ => False
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "fromHostTextAt" false) (mem "new" false) (mem "newAt" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DTypeSig false "tempName" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "String"))))
(DFunDef false "tempName" ((PLit LUnit)) (EBinOp "++" (ELit (LString "medaka-")) (EApp (EVar "Hex.encode") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "osEntropyBytes") (ELit (LInt 16)))))))
(DTypeSig false "tryNames" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))))
(DFunDef false "tryNames" ((PLit (LString "")) PWild PWild) (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "InvalidInput")) (ELit (LString "temporary entry requires a parent directory")))))
(DFunDef false "tryNames" ((PVar "directory") (PVar "next") (PVar "create")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "directory")) (EVar "AlreadyExists")) (ELit (LString "could not create a temporary entry after 16 name collisions"))))) (clause ((PVar "remaining")) (ELet false (PVar "path") (EApp (EApp (EVar "join") (EVar "directory")) (EApp (EVar "next") (ELit LUnit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "create") (EVar "path")))) (ELam ((PVar "created")) (EIf (EVar "created") (EApp (EVar "Ok") (EVar "path")) (EApp (EVar "go") (EBinOp "-" (EVar "remaining") (ELit (LInt 1))))))))))) (EApp (EVar "go") (ELit (LInt 16)))))
(DTypeSig true "createFileIn" (TyFun (TyCon "String") (TyEffect ("Rand" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "createFileIn" ((PVar "directory")) (EApp (EApp (EApp (EVar "tryNames") (EVar "directory")) (EVar "tempName")) (ELam ((PVar "path")) (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "False")))))
(DTypeSig true "createDirIn" (TyFun (TyCon "String") (TyEffect ("Rand" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "createDirIn" ((PVar "directory")) (EApp (EApp (EApp (EVar "tryNames") (EVar "directory")) (EVar "tempName")) (ELam ((PVar "path")) (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "True")))))
(DTypeSig true "withFileIn" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyEffect ("Rand" "FileWrite") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a"))))))
(DFunDef false "withFileIn" ((PVar "directory") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "createFileIn") (EVar "directory"))) (ELam ((PVar "path")) (ELet false (PVar "outcome") (EApp (EVar "body") (EVar "path")) (ELet false (PVar "removed") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path"))) (EApp (EApp (EVar "$core.andThen") (EVar "outcome")) (ELam ((PVar "value")) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "value"))) (EVar "removed")))))))))
(DProp false "temporary entry creation retries collisions in order" ((pp "number" (TyCon "Int"))) (EBlock (DoLet false false (PVar "collisions") (EApp (EApp (EVar "bitAnd") (EVar "number")) (ELit (LInt 15)))) (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "names") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "tryNames") (ELit (LString "parent"))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "names")) (EBinOp "+" (EUnOp "!" (EVar "names")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "intToString") (EUnOp "!" (EVar "names"))))))) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "/=" (EVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "parent/")) (EApp (EVar "$core.display") (EUnOp "!" (EVar "calls")))) (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "unexpected candidate"))) (EApp (EVar "Ok") (EBinOp ">" (EUnOp "!" (EVar "calls")) (EVar "collisions"))))))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "result") (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "parent/")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "collisions") (ELit (LInt 1))))) (ELit (LString ""))))) (EBinOp "==" (EUnOp "!" (EVar "calls")) (EBinOp "+" (EVar "collisions") (ELit (LInt 1))))))))
(DProp false "temporary entry creation bounds repeated collisions" ((pp "number" (TyCon "Int"))) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "tryNames") (ELit (LString "parent"))) (ELam (PWild) (EApp (EVar "intToString") (EVar "number")))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Ok") (EVar "False"))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Err" PWild) () (EBinOp "==" (EUnOp "!" (EVar "calls")) (ELit (LInt 16)))) (arm (PCon "Ok" PWild) () (EVar "False"))))))
(DProp false "temporary entry creation stops on the first filesystem error" ((pp "number" (TyCon "Int"))) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "reason") (EApp (EVar "intToString") (EVar "number"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "tryNames") (ELit (LString "parent"))) (ELam (PWild) (ELit (LString "candidate")))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Err") (EVar "reason"))))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "message"))) (EVar "result")) (EApp (EVar "Err") (EVar "reason"))) (EBinOp "==" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))))))
(DProp false "an empty parent calls neither temporary-entry function" ((pp "number" (TyCon "Int"))) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "tryNames") (ELit (LString ""))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "intToString") (EVar "number")))))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Ok") (EVar "True"))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Err" PWild) () (EBinOp "==" (EUnOp "!" (EVar "calls")) (ELit (LInt 0)))) (arm (PCon "Ok" PWild) () (EVar "False"))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("bytes") ((mem "fromArrayAssumeByteDomain" false))))
(DUse false (UseGroup ("io_error") ((mem "IoError" false) (mem "Kind" true) (mem "fromHostTextAt" false) (mem "new" false) (mem "newAt" false))))
(DUse false (UseAlias ("hex") "Hex"))
(DUse false (UseGroup ("path") ((mem "join" false))))
(DTypeSig false "tempName" (TyFun (TyCon "Unit") (TyEffect ("Rand") None (TyCon "String"))))
(DFunDef false "tempName" ((PLit LUnit)) (EBinOp "++" (ELit (LString "medaka-")) (EApp (EVar "Hex.encode") (EApp (EVar "fromArrayAssumeByteDomain") (EApp (EVar "osEntropyBytes") (ELit (LInt 16)))))))
(DTypeSig false "tryNames" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect () (Some "e") (TyCon "String"))) (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))) (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))))
(DFunDef false "tryNames" ((PLit (LString "")) PWild PWild) (EApp (EVar "Err") (EApp (EApp (EVar "new") (EVar "InvalidInput")) (ELit (LString "temporary entry requires a parent directory")))))
(DFunDef false "tryNames" ((PVar "directory") (PVar "next") (PVar "create")) (ELetGroup ((lgb "go" (clause ((PLit (LInt 0))) (EApp (EVar "Err") (EApp (EApp (EApp (EVar "newAt") (EVar "directory")) (EVar "AlreadyExists")) (ELit (LString "could not create a temporary entry after 16 name collisions"))))) (clause ((PVar "remaining")) (ELet false (PVar "path") (EApp (EApp (EVar "join") (EVar "directory")) (EApp (EVar "next") (ELit LUnit))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "create") (EVar "path")))) (ELam ((PVar "created")) (EIf (EVar "created") (EApp (EVar "Ok") (EVar "path")) (EApp (EVar "go") (EBinOp "-" (EVar "remaining") (ELit (LInt 1))))))))))) (EApp (EVar "go") (ELit (LInt 16)))))
(DTypeSig true "createFileIn" (TyFun (TyCon "String") (TyEffect ("Rand" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "createFileIn" ((PVar "directory")) (EApp (EApp (EApp (EVar "tryNames") (EVar "directory")) (EVar "tempName")) (ELam ((PVar "path")) (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "False")))))
(DTypeSig true "createDirIn" (TyFun (TyCon "String") (TyEffect ("Rand" "FileWrite") None (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyCon "String")))))
(DFunDef false "createDirIn" ((PVar "directory")) (EApp (EApp (EApp (EVar "tryNames") (EVar "directory")) (EVar "tempName")) (ELam ((PVar "path")) (EApp (EApp (EVar "createPrivateEntryRaw") (EVar "path")) (EVar "True")))))
(DTypeSig true "withFileIn" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect () (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a")))) (TyEffect ("Rand" "FileWrite") (Some "e") (TyApp (TyApp (TyCon "Result") (TyCon "IoError")) (TyVar "a"))))))
(DFunDef false "withFileIn" ((PVar "directory") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "createFileIn") (EVar "directory"))) (ELam ((PVar "path")) (ELet false (PVar "outcome") (EApp (EVar "body") (EVar "path")) (ELet false (PVar "removed") (EApp (EApp (EVar "mapErr") (EApp (EVar "fromHostTextAt") (EVar "path"))) (EApp (EVar "removeFile") (EVar "path"))) (EApp (EApp (EVar "$core.andThen") (EVar "outcome")) (ELam ((PVar "value")) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "value"))) (EVar "removed")))))))))
(DProp false "temporary entry creation retries collisions in order" ((pp "number" (TyCon "Int"))) (EBlock (DoLet false false (PVar "collisions") (EApp (EApp (EVar "bitAnd") (EVar "number")) (ELit (LInt 15)))) (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "names") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "tryNames") (ELit (LString "parent"))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "names")) (EBinOp "+" (EUnOp "!" (EVar "names")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "intToString") (EUnOp "!" (EVar "names"))))))) (ELam ((PVar "path")) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EIf (EBinOp "/=" (EVar "path") (EBinOp "++" (EBinOp "++" (ELit (LString "parent/")) (EApp (EVar "$core.display") (EUnOp "!" (EVar "calls")))) (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "unexpected candidate"))) (EApp (EVar "Ok") (EBinOp ">" (EUnOp "!" (EVar "calls")) (EVar "collisions"))))))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EVar "result") (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (ELit (LString "parent/")) (EApp (EVar "$core.display") (EBinOp "+" (EVar "collisions") (ELit (LInt 1))))) (ELit (LString ""))))) (EBinOp "==" (EUnOp "!" (EVar "calls")) (EBinOp "+" (EVar "collisions") (ELit (LInt 1))))))))
(DProp false "temporary entry creation bounds repeated collisions" ((pp "number" (TyCon "Int"))) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "tryNames") (ELit (LString "parent"))) (ELam (PWild) (EApp (EVar "intToString") (EVar "number")))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Ok") (EVar "False"))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Err" PWild) () (EBinOp "==" (EUnOp "!" (EVar "calls")) (ELit (LInt 16)))) (arm (PCon "Ok" PWild) () (EVar "False"))))))
(DProp false "temporary entry creation stops on the first filesystem error" ((pp "number" (TyCon "Int"))) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "reason") (EApp (EVar "intToString") (EVar "number"))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "tryNames") (ELit (LString "parent"))) (ELam (PWild) (ELit (LString "candidate")))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Err") (EVar "reason"))))))) (DoExpr (EBinOp "&&" (EBinOp "==" (EApp (EApp (EVar "mapErr") (ELam ((PVar "e")) (EFieldAccess (EVar "e") "message"))) (EVar "result")) (EApp (EVar "Err") (EVar "reason"))) (EBinOp "==" (EUnOp "!" (EVar "calls")) (ELit (LInt 1)))))))
(DProp false "an empty parent calls neither temporary-entry function" ((pp "number" (TyCon "Int"))) (EBlock (DoLet false false (PVar "calls") (EApp (EVar "Ref") (ELit (LInt 0)))) (DoLet false false (PVar "result") (EApp (EApp (EApp (EVar "tryNames") (ELit (LString ""))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "intToString") (EVar "number")))))) (ELam (PWild) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "calls")) (EBinOp "+" (EUnOp "!" (EVar "calls")) (ELit (LInt 1))))) (DoExpr (EApp (EVar "Ok") (EVar "True"))))))) (DoExpr (EMatch (EVar "result") (arm (PCon "Err" PWild) () (EBinOp "==" (EUnOp "!" (EVar "calls")) (ELit (LInt 0)))) (arm (PCon "Ok" PWild) () (EVar "False"))))))
