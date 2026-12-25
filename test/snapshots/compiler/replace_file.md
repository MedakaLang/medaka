# META
source_lines=71
stages=DESUGAR,MARK
# SOURCE
-- Replacing a file's text: the text goes to a new file beside it, at the file's
-- permission bits, which is renamed over it.  The path then names the old text or
-- the new and never part of either, and another hard link to the old file keeps
-- the old text.
--
-- A symbolic link is followed: the file it names is replaced and the link stays.

import support.path.{canonicalOrSelf, dirOf}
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
  staged <- mapErr display (createFileIn (dirOf file))
  tidy staged (staging file text ready mode staged)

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
  Ok (syncDir (dirOf file))

-- Cleanup is best effort: the write's own result stands.
dropFile : String -> <IO> Unit
dropFile path = match removeFile path
  Ok _ => ()
  Err _ => ()

syncDir : String -> <IO> Unit
syncDir dir = match fsync dir
  Ok _ => ()
  Err _ => ()
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DTypeSig true "rewriteSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "rewriteSource" ((PVar "path") (PVar "seen") (PVar "text")) (ELet false (PVar "file") (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "appendFile") (EVar "file")) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "replaceWith") (EVar "file")) (EVar "text")) (ELam (PWild) (EApp (EApp (EVar "unchanged") (EVar "file")) (EVar "seen"))))))))))
(DTypeSig false "unchanged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "unchanged" ((PVar "file") (PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "file"))) (ELam ((PVar "now")) (EIf (EBinOp "==" (EVar "now") (EVar "seen")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "changed since it was read; nothing was written")))))))
(DTypeSig true "replaceWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceWith" ((PVar "file") (PVar "text") (PVar "ready")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileMode") (EVar "file"))) (ELam ((PVar "mode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EVar "display")) (EApp (EVar "createFileIn") (EApp (EVar "dirOf") (EVar "file"))))) (ELam ((PVar "staged")) (EApp (EApp (EVar "tidy") (EVar "staged")) (EApp (EApp (EApp (EApp (EApp (EVar "staging") (EVar "file")) (EVar "text")) (EVar "ready")) (EVar "mode")) (EVar "staged"))))))))
(DTypeSig false "tidy" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "tidy" ((PVar "staged") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "dropFile") (EVar "staged"))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidy" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "staging" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "staging" ((PVar "file") (PVar "text") (PVar "ready") (PVar "mode") (PVar "staged")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EVar "mode")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fsync") (EVar "staged"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ready") (ELit LUnit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EApp (EVar "syncDir") (EApp (EVar "dirOf") (EVar "file")))))))))))))))))))))
(DTypeSig false "dropFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dropFile" ((PVar "path")) (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "syncDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "syncDir" ((PVar "dir")) (EMatch (EApp (EVar "fsync") (EVar "dir")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DTypeSig true "rewriteSource" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "rewriteSource" ((PVar "path") (PVar "seen") (PVar "text")) (ELet false (PVar "file") (EApp (EVar "canonicalOrSelf") (EVar "path")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "appendFile") (EVar "file")) (ELit (LString "")))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EApp (EVar "replaceWith") (EVar "file")) (EVar "text")) (ELam (PWild) (EApp (EApp (EVar "unchanged") (EVar "file")) (EVar "seen"))))))))))
(DTypeSig false "unchanged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "unchanged" ((PVar "file") (PVar "seen")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "readFile") (EVar "file"))) (ELam ((PVar "now")) (EIf (EBinOp "==" (EVar "now") (EVar "seen")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (ELit (LString "changed since it was read; nothing was written")))))))
(DTypeSig true "replaceWith" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceWith" ((PVar "file") (PVar "text") (PVar "ready")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileMode") (EVar "file"))) (ELam ((PVar "mode")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "mapErr") (EMethodRef "display")) (EApp (EVar "createFileIn") (EApp (EVar "dirOf") (EVar "file"))))) (ELam ((PVar "staged")) (EApp (EApp (EVar "tidy") (EVar "staged")) (EApp (EApp (EApp (EApp (EApp (EVar "staging") (EVar "file")) (EVar "text")) (EVar "ready")) (EVar "mode")) (EVar "staged"))))))))
(DTypeSig false "tidy" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "tidy" ((PVar "staged") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "dropFile") (EVar "staged"))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidy" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "staging" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))) (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "staging" ((PVar "file") (PVar "text") (PVar "ready") (PVar "mode") (PVar "staged")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EVar "mode")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fsync") (EVar "staged"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "ready") (ELit LUnit))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EApp (EVar "syncDir") (EApp (EVar "dirOf") (EVar "file")))))))))))))))))))))
(DTypeSig false "dropFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dropFile" ((PVar "path")) (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "syncDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "syncDir" ((PVar "dir")) (EMatch (EApp (EVar "fsync") (EVar "dir")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
