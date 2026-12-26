# META
source_lines=221
stages=DESUGAR,MARK
# SOURCE
-- Replacing a file's text: the text goes to a new file beside it, at the file's
-- permission bits, which is renamed over it.  The path then names the old text or
-- the new and never part of either, and another hard link to the old file keeps
-- the old text.
--
-- A symbolic link is followed: the file it names is replaced and the link stays.

import fs.{copyFile, errCode}
import support.path.{baseName, canonicalOrSelf, dirOf, hostTextAt, joinPath}
import temp.{createFileIn}

-- Replace the source file [path], whose text [seen] was read, with [text], as
-- `fmt --write`, `lint --fix` and `codemod --write` do.  A file that may not be
-- written is left as it is, though its directory would let another take its place,
-- and so is one that something else changed since it was read.
export
rewriteSource : String -> String -> String -> <IO> Result String Unit
rewriteSource path seen text = do
  let file = canonicalOrSelf path
  () <- appendFile file ""
  replaceWith file text (_ => unchanged file seen)

-- Whether [file] still holds [seen].
unchanged : String -> String -> <IO> Result String Unit
unchanged file seen = do
  now <- readFile file
  if now == seen then
    Ok ()
  else
    Err "changed since it was read; nothing was written"

-- Replace [file] with [text], once [ready] agrees just before the rename.
export
replaceWith : String ->
  String ->
  (Unit -> <IO> Result String Unit) ->
  <IO> Result String Unit
replaceWith file text ready = do
  mode <- fileMode file
  staged <- mapErr
    (display >> hostTextAt (parentOf file))
    (createFileIn (parentOf file))
  tidy staged (mapErr (hostTextAt staged) (staging file text ready mode staged))

-- The directory [file] is in.
parentOf : String -> String
parentOf file = match dirOf file
  "" => "/"
  dir => dir

-- [result] of staging in [staged], and when it failed that file removed.
tidy : String -> Result String Unit -> <IO> Result String Unit
tidy staged (Err why) =
  dropFile staged
  Err why
tidy _ done = done

staging : String ->
  String ->
  (Unit -> <IO> Result String Unit) ->
  Int ->
  String ->
  <IO> Result String Unit
staging file text ready mode staged = do
  () <- writeFileMode staged mode text
  () <- fsync staged
  () <- ready ()
  () <- rename staged file
  Ok (syncDir (parentOf file))

-- Cleanup is best effort: the write's own result stands.
dropFile : String -> <IO> Unit
dropFile path = match removeFile path
  Ok _ => ()
  Err _ => ()

syncDir : String -> <IO> Unit
syncDir dir = match fsync dir
  Ok _ => ()
  Err _ => ()

-- Put [text] at [path] as a whole: a file that is there is replaced as
-- `rewriteSource` replaces one, and one that is not is made.  A pipe or a device,
-- which has no text to replace, is written to.
export
writeWhole : String -> String -> <IO> Result String Unit
writeWhole path text = match statFile path
  Ok (_, _, True, _) => do
    let file = canonicalOrSelf path
    () <- mapErr (hostTextAt file) (appendFile file "")
    replaceWith file text (_ => Ok ())
  Ok _ => mapErr (hostTextAt path) (writeFile path text)
  Err _ =>
    if isSymlink path == Ok True then
      mapErr (hostTextAt path) (writeFile path text)
    else
      mapErr snd (placeTexts [(path, text)])

-- Put the finished file [made] at [target], in place of the file or the link
-- that has the name.  A file system of its own is no hindrance: the copy is made
-- beside [target] and renamed over it.
export
placeFile : String -> String -> <IO> Result String Unit
placeFile made target = match rename made target
  Ok _ => Ok ()
  Err why =>
    if errCode why == "EXDEV" then
      mapErr snd (inStaging target (dir => copiedOver made dir target))
    else
      Err (hostTextAt made why)

-- Copies [made] into the staging directory [dir] and renames the copy over
-- [target].
copiedOver : String -> String -> String -> <IO> Result (String, String) Unit
copiedOver made dir target = do
  let staged = joinPath dir (baseName target)
  () <- mapErr
    (why => (target, hostTextAt staged (display why)))
    (copyFile made staged)
  mapErr (why => (target, hostTextAt staged why)) (rename staged target)

-- Each text goes into a staging directory beside the first target and is then
-- renamed over its target, so a reader never sees a half-written file and a
-- write that fails before the renames leaves every target as it was.  The
-- directory is this writer's alone (`stagingDir`), so concurrent writers, even of
-- the same module, never share a staging file; it is removed on every path.  The
-- targets lie on one file system.
export
writeAllAtomically : List (String, String) -> <IO> Result String Unit
writeAllAtomically files =
  mapErr ((path, why) => "cannot write `\{path}`: \{why}") (placeTexts files)

-- `writeAllAtomically`, the error being the target at fault and the cause.
export
placeTexts : List (String, String) -> <IO> Result (String, String) Unit
placeTexts [] = Ok ()
placeTexts (files@((first, _) :: _)) = inStaging first (dir => do
  let staged =
    map
      ((target, text) => Staged {
        stStaging = joinPath dir (baseName target),
        stTarget = target,
        stText = text,
      })
      files
  _ <- traverse stageFile staged
  _ <- traverse moveFile staged
  Ok ())

-- `placeTexts` for the pages of an output directory: a page that is there and may
-- not be written is found before the first one is replaced.  A symbolic link of a
-- page's name is replaced, so that a link never chooses a file elsewhere.
export
placePages : List (String, String) -> <IO> Result (String, String) Unit
placePages files = do
  _ <- traverse (f => pageReady (fst f)) files
  placeTexts files

pageReady : String -> <IO> Result (String, String) Unit
pageReady path
  | isSymlink path == Ok True || not (fileExists path) = Ok ()
  | otherwise = mapErr (why => (path, why)) (appendFile path "")

-- [body] run in a new staging directory beside [first], which is removed after
-- it with what [body] left there.
inStaging : String ->
  (String -> <IO> Result (String, String) Unit) ->
  <IO> Result (String, String) Unit
inStaging first body = do
  dir <- stagingDir first
  emptied dir (body dir)

-- [result], once the staging directory [dir] is gone.
emptied : String ->
  Result (String, String) Unit ->
  <IO> Result (String, String) Unit
emptied dir result =
  each (n => dropFile (joinPath dir n)) (resultOr [] (listDir dir))
  bestEffort
    "every staging file was removed above, so the directory is non-empty only when one of those removals failed"
    (removeDir dir)
  result

-- The names tried before a staging directory is given up.  A name is taken
-- only by what a writer of this process id left behind when it was killed, or
-- by a writer of this id in another process namespace.
stagingTries : Int
stagingTries = 16

-- A new directory beside [first], named by this process and the first free
-- number below `stagingTries`.  `makeDir` fails on a name that is there, so a
-- directory it made belongs to this call alone; the caller removes it, so the
-- next call of this process finds the name free again.  No process is started
-- for it: a compiler writes hundreds of files a run, from a heap of gigabytes.
stagingDir : String -> <IO> Result (String, String) String
stagingDir first = go 0
  where
    go n =
      let dir = "\{first}.new.\{intToString (processIdRaw ())}.\{intToString n}"
      match makeDir dir
        Ok _ => Ok dir
        Err e =>
          if errCode e /= "EEXIST" || n + 1 >= stagingTries then
            Err (first, hostTextAt dir e)
          else
            go (n + 1)

-- One text on its way to its target through a staging file.
data Staged = Staged { stStaging : String, stTarget : String, stText : String }

stageFile : Staged -> <IO> Result (String, String) Unit
stageFile st =
  mapErr
    (why => (st.stTarget, hostTextAt st.stStaging why))
    (writeFile st.stStaging st.stText)

moveFile : Staged -> <IO> Result (String, String) Unit
moveFile st =
  mapErr
    (why => (st.stTarget, hostTextAt st.stStaging why))
    (rename st.stStaging st.stTarget)
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "copyFile" false) (mem "errCode" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseName" false) (mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DTypeSig true "rewriteSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "rewriteSource" ((PVar "path") (PVar "seen") (PVar "text")) (ELet false (PVar "file") (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "appendFile") (EVar "file")) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "replaceWith") (EVar "file")) (EVar "text")) (ELam (PWild) (EApp (EApp (EVar "unchanged") (EVar "file")) (EVar "seen"))))))))))
(DTypeSig false "unchanged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "unchanged" ((PVar "file") (PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "file"))) (ELam ((PVar "now")) (EIf (EBinOp "==" (EVar "now") (EVar "seen")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "changed since it was read; nothing was written")))))))
(DTypeSig true "replaceWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceWith" ((PVar "file") (PVar "text") (PVar "ready")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileMode") (EVar "file"))) (ELam ((PVar "mode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EBinOp ">>" (EVar "display") (EApp (EVar "hostTextAt") (EApp (EVar "parentOf") (EVar "file"))))) (EApp (EVar "createFileIn") (EApp (EVar "parentOf") (EVar "file"))))) (ELam ((PVar "staged")) (EApp (EApp (EVar "tidy") (EVar "staged")) (EApp (EApp (EVar "mapErr") (EApp (EVar "hostTextAt") (EVar "staged"))) (EApp (EApp (EApp (EApp (EApp (EVar "staging") (EVar "file")) (EVar "text")) (EVar "ready")) (EVar "mode")) (EVar "staged")))))))))
(DTypeSig false "parentOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentOf" ((PVar "file")) (EMatch (EApp (EVar "dirOf") (EVar "file")) (arm (PLit (LString "")) () (ELit (LString "/"))) (arm (PVar "dir") () (EVar "dir"))))
(DTypeSig false "tidy" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "tidy" ((PVar "staged") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "dropFile") (EVar "staged"))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidy" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "staging" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "staging" ((PVar "file") (PVar "text") (PVar "ready") (PVar "mode") (PVar "staged")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EVar "mode")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fsync") (EVar "staged"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ready") (ELit LUnit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EApp (EVar "syncDir") (EApp (EVar "parentOf") (EVar "file")))))))))))))))))))))
(DTypeSig false "dropFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dropFile" ((PVar "path")) (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "syncDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "syncDir" ((PVar "dir")) (EMatch (EApp (EVar "fsync") (EVar "dir")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig true "writeWhole" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeWhole" ((PVar "path") (PVar "text")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "True") PWild)) () (ELet false (PVar "file") (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "hostTextAt") (EVar "file"))) (EApp (EApp (EVar "appendFile") (EVar "file")) (ELit (LString ""))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "replaceWith") (EVar "file")) (EVar "text")) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "mapErr") (EApp (EVar "hostTextAt") (EVar "path"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")))) (arm (PCon "Err" PWild) () (EIf (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "mapErr") (EApp (EVar "hostTextAt") (EVar "path"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text"))) (EApp (EApp (EVar "mapErr") (EVar "snd")) (EApp (EVar "placeTexts") (EListLit (ETuple (EVar "path") (EVar "text")))))))))
(DTypeSig true "placeFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "placeFile" ((PVar "made") (PVar "target")) (EMatch (EApp (EApp (EVar "rename") (EVar "made")) (EVar "target")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "why")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "why")) (ELit (LString "EXDEV"))) (EApp (EApp (EVar "mapErr") (EVar "snd")) (EApp (EApp (EVar "inStaging") (EVar "target")) (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "copiedOver") (EVar "made")) (EVar "dir")) (EVar "target"))))) (EApp (EVar "Err") (EApp (EApp (EVar "hostTextAt") (EVar "made")) (EVar "why")))))))
(DTypeSig false "copiedOver" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))))
(DFunDef false "copiedOver" ((PVar "made") (PVar "dir") (PVar "target")) (ELet false (PVar "staged") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseName") (EVar "target"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EVar "target") (EApp (EApp (EVar "hostTextAt") (EVar "staged")) (EApp (EVar "display") (EVar "why")))))) (EApp (EApp (EVar "copyFile") (EVar "made")) (EVar "staged")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EVar "target") (EApp (EApp (EVar "hostTextAt") (EVar "staged")) (EVar "why"))))) (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "target")))))))))
(DTypeSig true "writeAllAtomically" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeAllAtomically" ((PVar "files")) (EApp (EApp (EVar "mapErr") (ELam ((PTuple (PVar "path") (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "placeTexts") (EVar "files"))))
(DTypeSig true "placeTexts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "placeTexts" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "placeTexts" ((PAs "files" (PCons (PTuple (PVar "first") PWild) PWild))) (EApp (EApp (EVar "inStaging") (EVar "first")) (ELam ((PVar "dir")) (ELet false (PVar "staged") (EApp (EApp (EVar "map") (ELam ((PTuple (PVar "target") (PVar "text"))) (ERecordCreate "Staged" ((fa "stStaging" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseName") (EVar "target")))) (fa "stTarget" (EVar "target")) (fa "stText" (EVar "text")))))) (EVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "stageFile")) (EVar "staged"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "moveFile")) (EVar "staged"))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit))))))))))
(DTypeSig true "placePages" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "placePages" ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "f")) (EApp (EVar "pageReady") (EApp (EVar "fst") (EVar "f"))))) (EVar "files"))) (ELam (PWild) (EApp (EVar "placeTexts") (EVar "files")))))
(DTypeSig false "pageReady" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "pageReady" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EVar "otherwise") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EVar "path") (EVar "why")))) (EApp (EApp (EVar "appendFile") (EVar "path")) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inStaging" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "inStaging" ((PVar "first") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stagingDir") (EVar "first"))) (ELam ((PVar "dir")) (EApp (EApp (EVar "emptied") (EVar "dir")) (EApp (EVar "body") (EVar "dir"))))))
(DTypeSig false "emptied" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "emptied" ((PVar "dir") (PVar "result")) (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "n")) (EApp (EVar "dropFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "n"))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "dir"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "every staging file was removed above, so the directory is non-empty only when one of those removals failed"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EVar "result"))))
(DTypeSig false "stagingTries" (TyCon "Int"))
(DFunDef false "stagingTries" () (ELit (LInt 16)))
(DTypeSig false "stagingDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "stagingDir" ((PVar "first")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "dir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ".new."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST"))) (EBinOp ">=" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "stagingTries"))) (EApp (EVar "Err") (ETuple (EVar "first") (EApp (EApp (EVar "hostTextAt") (EVar "dir")) (EVar "e")))) (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DData Private "Staged" () ((variant "Staged" (ConNamed (field "stStaging" (TyCon "String")) (field "stTarget" (TyCon "String")) (field "stText" (TyCon "String"))))) ())
(DTypeSig false "stageFile" (TyFun (TyCon "Staged") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "stageFile" ((PVar "st")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EFieldAccess (EVar "st") "stTarget") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "st") "stStaging")) (EVar "why"))))) (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "st") "stStaging")) (EFieldAccess (EVar "st") "stText"))))
(DTypeSig false "moveFile" (TyFun (TyCon "Staged") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "moveFile" ((PVar "st")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EFieldAccess (EVar "st") "stTarget") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "st") "stStaging")) (EVar "why"))))) (EApp (EApp (EVar "rename") (EFieldAccess (EVar "st") "stStaging")) (EFieldAccess (EVar "st") "stTarget"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("fs") ((mem "copyFile" false) (mem "errCode" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseName" false) (mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostTextAt" false) (mem "joinPath" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DTypeSig true "rewriteSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "rewriteSource" ((PVar "path") (PVar "seen") (PVar "text")) (ELet false (PVar "file") (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "appendFile") (EVar "file")) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "replaceWith") (EVar "file")) (EVar "text")) (ELam (PWild) (EApp (EApp (EVar "unchanged") (EVar "file")) (EVar "seen"))))))))))
(DTypeSig false "unchanged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "unchanged" ((PVar "file") (PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "file"))) (ELam ((PVar "now")) (EIf (EBinOp "==" (EVar "now") (EVar "seen")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "changed since it was read; nothing was written")))))))
(DTypeSig true "replaceWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceWith" ((PVar "file") (PVar "text") (PVar "ready")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileMode") (EVar "file"))) (ELam ((PVar "mode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EBinOp ">>" (EMethodRef "display") (EApp (EVar "hostTextAt") (EApp (EVar "parentOf") (EVar "file"))))) (EApp (EVar "createFileIn") (EApp (EVar "parentOf") (EVar "file"))))) (ELam ((PVar "staged")) (EApp (EApp (EVar "tidy") (EVar "staged")) (EApp (EApp (EVar "mapErr") (EApp (EVar "hostTextAt") (EVar "staged"))) (EApp (EApp (EApp (EApp (EApp (EVar "staging") (EVar "file")) (EVar "text")) (EVar "ready")) (EVar "mode")) (EVar "staged")))))))))
(DTypeSig false "parentOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentOf" ((PVar "file")) (EMatch (EApp (EVar "dirOf") (EVar "file")) (arm (PLit (LString "")) () (ELit (LString "/"))) (arm (PVar "dir") () (EVar "dir"))))
(DTypeSig false "tidy" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "tidy" ((PVar "staged") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "dropFile") (EVar "staged"))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidy" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "staging" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "staging" ((PVar "file") (PVar "text") (PVar "ready") (PVar "mode") (PVar "staged")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EVar "mode")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fsync") (EVar "staged"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ready") (ELit LUnit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EApp (EVar "syncDir") (EApp (EVar "parentOf") (EVar "file")))))))))))))))))))))
(DTypeSig false "dropFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dropFile" ((PVar "path")) (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "syncDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "syncDir" ((PVar "dir")) (EMatch (EApp (EVar "fsync") (EVar "dir")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig true "writeWhole" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "writeWhole" ((PVar "path") (PVar "text")) (EMatch (EApp (EVar "statFile") (EVar "path")) (arm (PCon "Ok" (PTuple PWild PWild (PCon "True") PWild)) () (ELet false (PVar "file") (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EApp (EVar "hostTextAt") (EVar "file"))) (EApp (EApp (EVar "appendFile") (EVar "file")) (ELit (LString ""))))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "replaceWith") (EVar "file")) (EVar "text")) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))))))))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "mapErr") (EApp (EVar "hostTextAt") (EVar "path"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text")))) (arm (PCon "Err" PWild) () (EIf (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EApp (EVar "mapErr") (EApp (EVar "hostTextAt") (EVar "path"))) (EApp (EApp (EVar "writeFile") (EVar "path")) (EVar "text"))) (EApp (EApp (EVar "mapErr") (EVar "snd")) (EApp (EVar "placeTexts") (EListLit (ETuple (EVar "path") (EVar "text")))))))))
(DTypeSig true "placeFile" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "placeFile" ((PVar "made") (PVar "target")) (EMatch (EApp (EApp (EVar "rename") (EVar "made")) (EVar "target")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" (PVar "why")) () (EIf (EBinOp "==" (EApp (EVar "errCode") (EVar "why")) (ELit (LString "EXDEV"))) (EApp (EApp (EVar "mapErr") (EVar "snd")) (EApp (EApp (EVar "inStaging") (EVar "target")) (ELam ((PVar "dir")) (EApp (EApp (EApp (EVar "copiedOver") (EVar "made")) (EVar "dir")) (EVar "target"))))) (EApp (EVar "Err") (EApp (EApp (EVar "hostTextAt") (EVar "made")) (EVar "why")))))))
(DTypeSig false "copiedOver" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))))
(DFunDef false "copiedOver" ((PVar "made") (PVar "dir") (PVar "target")) (ELet false (PVar "staged") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseName") (EVar "target"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EVar "target") (EApp (EApp (EVar "hostTextAt") (EVar "staged")) (EApp (EMethodRef "display") (EVar "why")))))) (EApp (EApp (EVar "copyFile") (EVar "made")) (EVar "staged")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EVar "target") (EApp (EApp (EVar "hostTextAt") (EVar "staged")) (EVar "why"))))) (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "target")))))))))
(DTypeSig true "writeAllAtomically" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "writeAllAtomically" ((PVar "files")) (EApp (EApp (EVar "mapErr") (ELam ((PTuple (PVar "path") (PVar "why"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot write `")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (EApp (EVar "placeTexts") (EVar "files"))))
(DTypeSig true "placeTexts" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "placeTexts" ((PList)) (EApp (EVar "Ok") (ELit LUnit)))
(DFunDef false "placeTexts" ((PAs "files" (PCons (PTuple (PVar "first") PWild) PWild))) (EApp (EApp (EVar "inStaging") (EVar "first")) (ELam ((PVar "dir")) (ELet false (PVar "staged") (EApp (EApp (EMethodRef "map") (ELam ((PTuple (PVar "target") (PVar "text"))) (ERecordCreate "Staged" ((fa "stStaging" (EApp (EApp (EVar "joinPath") (EVar "dir")) (EApp (EVar "baseName") (EVar "target")))) (fa "stTarget" (EVar "target")) (fa "stText" (EVar "text")))))) (EVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "stageFile")) (EVar "staged"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "moveFile")) (EVar "staged"))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit))))))))))
(DTypeSig true "placePages" (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "placePages" ((PVar "files")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "f")) (EApp (EVar "pageReady") (EApp (EVar "fst") (EVar "f"))))) (EVar "files"))) (ELam (PWild) (EApp (EVar "placeTexts") (EVar "files")))))
(DTypeSig false "pageReady" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "pageReady" ((PVar "path")) (EIf (EBinOp "||" (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))) (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path")))) (EApp (EVar "Ok") (ELit LUnit)) (EIf (EVar "otherwise") (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EVar "path") (EVar "why")))) (EApp (EApp (EVar "appendFile") (EVar "path")) (ELit (LString "")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "inStaging" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "inStaging" ((PVar "first") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "stagingDir") (EVar "first"))) (ELam ((PVar "dir")) (EApp (EApp (EVar "emptied") (EVar "dir")) (EApp (EVar "body") (EVar "dir"))))))
(DTypeSig false "emptied" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit"))))))
(DFunDef false "emptied" ((PVar "dir") (PVar "result")) (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "n")) (EApp (EVar "dropFile") (EApp (EApp (EVar "joinPath") (EVar "dir")) (EVar "n"))))) (EApp (EApp (EVar "resultOr") (EListLit)) (EApp (EVar "listDir") (EVar "dir"))))) (DoExpr (EApp (EApp (EVar "bestEffort") (ELit (LString "every staging file was removed above, so the directory is non-empty only when one of those removals failed"))) (EApp (EVar "removeDir") (EVar "dir")))) (DoExpr (EVar "result"))))
(DTypeSig false "stagingTries" (TyCon "Int"))
(DFunDef false "stagingTries" () (ELit (LInt 16)))
(DTypeSig false "stagingDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "String")))))
(DFunDef false "stagingDir" ((PVar "first")) (ELetGroup ((lgb "go" (clause ((PVar "n")) (EBlock (DoLet false false (PVar "dir") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "first"))) (ELit (LString ".new."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EApp (EVar "processIdRaw") (ELit LUnit))))) (ELit (LString "."))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "dir")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "dir"))) (arm (PCon "Err" (PVar "e")) () (EIf (EBinOp "||" (EBinOp "/=" (EApp (EVar "errCode") (EVar "e")) (ELit (LString "EEXIST"))) (EBinOp ">=" (EBinOp "+" (EVar "n") (ELit (LInt 1))) (EVar "stagingTries"))) (EApp (EVar "Err") (ETuple (EVar "first") (EApp (EApp (EVar "hostTextAt") (EVar "dir")) (EVar "e")))) (EApp (EVar "go") (EBinOp "+" (EVar "n") (ELit (LInt 1)))))))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DData Private "Staged" () ((variant "Staged" (ConNamed (field "stStaging" (TyCon "String")) (field "stTarget" (TyCon "String")) (field "stText" (TyCon "String"))))) ())
(DTypeSig false "stageFile" (TyFun (TyCon "Staged") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "stageFile" ((PVar "st")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EFieldAccess (EVar "st") "stTarget") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "st") "stStaging")) (EVar "why"))))) (EApp (EApp (EVar "writeFile") (EFieldAccess (EVar "st") "stStaging")) (EFieldAccess (EVar "st") "stText"))))
(DTypeSig false "moveFile" (TyFun (TyCon "Staged") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyTuple (TyCon "String") (TyCon "String"))) (TyCon "Unit")))))
(DFunDef false "moveFile" ((PVar "st")) (EApp (EApp (EVar "mapErr") (ELam ((PVar "why")) (ETuple (EFieldAccess (EVar "st") "stTarget") (EApp (EApp (EVar "hostTextAt") (EFieldAccess (EVar "st") "stStaging")) (EVar "why"))))) (EApp (EApp (EVar "rename") (EFieldAccess (EVar "st") "stStaging")) (EFieldAccess (EVar "st") "stTarget"))))
