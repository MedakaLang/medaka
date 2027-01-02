# META
source_lines=142
stages=DESUGAR,MARK
# SOURCE
-- The entry of a load: the names of the entries that are no file (`stdinEntry`,
-- `textEntry`), the text they are served from, and the file an entry path names
-- under the roots.

import support.path.{dirOf, baseOf, canonicalOrSelf}
import driver.package_graph.{entryDirOfRoots}
import string as Str
import list.{head, last}
import path as Path
import support.util.{
  startsWith,
}

import driver.source_read.{sourceNotUtf8Line}

-- The name `medaka run -` gives a program read from standard input: the entry
-- path every diagnostic shows, and the one entry `entryUnderRoots` accepts
-- without a file behind it.  Relative imports and the `medaka.toml` walk-up
-- resolve against the working directory, since it has no directory of its own.
export
stdinEntry : String
stdinEntry = "<stdin>"

-- The name a load gives a program text with no file and no directory behind
-- it, whose text the caller's `read` override serves.  Nothing of it is found
-- relative to the working directory, as `stdinEntry`'s is: `entryDirectory`
-- says what it has instead.
export
textEntry : String
textEntry = "<source>"

-- The path of a file the user typed: a file named `<source>` is spelled so that
-- the load does not read it as `textEntry`.
export
typedFile : String -> String
typedFile path = if path == textEntry then "./\{path}" else path

-- The directory the entry [entry] is found from, or `None` for `textEntry`,
-- which has none.  An entry with no directory is admitted under the stdlib
-- root, the last root of its load, and its imports resolve there; it reads no
-- `medaka.toml` and declares no dependency; its home is no root, so trust
-- grants it nothing; and it is judged as a file of no project.
export
entryDirectory : String -> Option String
entryDirectory entry = if entry == textEntry then None else Some (dirOf entry)

-- The whole program text from standard input, or why there is none.  A failed
-- read stops the process (`E-STDIN-READ`) before this sees it, so an empty
-- result is an empty stream.  `readAll` decodes lossily, so a U+FFFD in the
-- text is refused the way a non-UTF-8 source file is (a program that spells
-- U+FFFD itself is refused too; write it as an escape).
export
readStdinProgram : Unit -> <Stdin> Result String String
readStdinProgram _ =
  let text = readAll ()
  if text == "" then
    Err
      "\{stdinEntry}: standard input is empty, so there is no program text to run"
  else if Str.contains "\u{fffd}" text then
    Err (sourceNotUtf8Line stdinEntry)
  else
    Ok text

-- The loader `read` override serving `text` for the stdin entry only.
export
stdinReadOverride : String -> String -> Option String
stdinReadOverride text path = if path == stdinEntry then Some text else None

-- The loader `read` override serving `text` for the file `held` only.  A verb
-- that has read its target hands the load those bytes, so the load parses the
-- text the verb renders its diagnostics from and the file is read once.  The
-- load reads any other spelling of the file from disk.
export
heldSourceOverride : String -> String -> String -> Option String
heldSourceOverride held text path = if path == held then Some text else None

-- The root a typed entry path lies under, the first that holds it.  The entry's
-- id is derived from its path (`moduleIdOfPath`), so an entry file with an
-- interior dot (`probe.perm.mdk`) carries the id `probe.perm`, which as an import
-- would read as the nested path `probe/perm.mdk`.  The entry is a file the user
-- named, so that file wins when it lies under a root; an import never gets this,
-- so `import probe.perm` still means `probe/perm.mdk`.  An entry with no
-- directory (`entryDirectory`) lies under the stdlib root, with no file.
export
entryUnderRoots : List String -> String -> <IO> Option (String, String)
entryUnderRoots roots entry = match entryDirectory entry
  Some _ => fileUnderRoots roots entry
  None => map (r => (entry, r)) (last roots)

-- `entryUnderRoots` for an entry with a directory.
fileUnderRoots : List String -> String -> <IO> Option (String, String)
fileUnderRoots [] _ = None
fileUnderRoots (r :: rs) entry =
  let under = entryUnder r entry
  if entry /= "" && under && (entry == stdinEntry || fileExists entry) then
    Some (entry, r)
  else
    fileUnderRoots rs entry

-- Whether the root `r` holds the entry path `entry` as the user typed it:
-- `entry` is below `r`, or both are relative and `r` is the working directory
-- or a directory above it that `entry` does not leave, as `..` holds `x.mdk`
-- and `../y.mdk`, and not `../../z.mdk`.
export
entryUnder : String -> String -> Bool
entryUnder r entry = match Str.stripPrefix "\{r}/" entry
  Some rest => not (startsWith "../" rest)
  None =>
    not (startsWith "/" r)
      && not (startsWith "/" entry)
      && holdsFrom
        (Path.segments (Path.normalize r))
        (Path.segments (Path.normalize entry))

-- `entryUnder` of two normalized relative paths, as their segments.
holdsFrom : List String -> List String -> Bool
holdsFrom ["."] entry = head entry /= Some ".."
holdsFrom (".." :: up) (".." :: rest) =
  holdsFrom (if isEmpty up then ["."] else up) rest
holdsFrom up _ = all (== "..") up

-- The file a load over [roots] (the stdlib root last) reads as the entry
-- [entry]: the real file, spelled under the directory its package is found
-- from (`entryDirOf`), when that is another directory than the entry's own and
-- a root holds that spelling; else [entry] as typed.  Roots derived from that
-- directory (`targetSearchRoots`) always hold it.
export
entryFileOf : List String -> String -> <IO> String
entryFileOf roots entry =
  entryFileFrom (entryDirOfRoots roots entry) roots entry

-- `entryFileOf` for the directory [home] its package is found from.
export
entryFileFrom : String -> List String -> String -> <IO> String
entryFileFrom home roots entry =
  if home == dirOf entry then
    entry
  else
    let file = "\{home}/\{baseOf (canonicalOrSelf entry)}"
    match entryUnderRoots roots file
      Some _ => file
      None => entry
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false))))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "sourceNotUtf8Line" false))))
(DTypeSig true "stdinEntry" (TyCon "String"))
(DFunDef false "stdinEntry" () (ELit (LString "<stdin>")))
(DTypeSig true "textEntry" (TyCon "String"))
(DFunDef false "textEntry" () (ELit (LString "<source>")))
(DTypeSig true "typedFile" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typedFile" ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))) (EVar "path")))
(DTypeSig true "entryDirectory" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "entryDirectory" ((PVar "entry")) (EIf (EBinOp "==" (EVar "entry") (EVar "textEntry")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "dirOf") (EVar "entry")))))
(DTypeSig true "readStdinProgram" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readStdinProgram" (PWild) (EBlock (DoLet false false (PVar "text") (EApp (EVar "readAll") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdinEntry"))) (ELit (LString ": standard input is empty, so there is no program text to run")))) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "�"))) (EVar "text")) (EApp (EVar "Err") (EApp (EVar "sourceNotUtf8Line") (EVar "stdinEntry"))) (EApp (EVar "Ok") (EVar "text")))))))
(DTypeSig true "stdinReadOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdinReadOverride" ((PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig true "heldSourceOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "heldSourceOverride" ((PVar "held") (PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "held")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig true "entryUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "entryUnderRoots" ((PVar "roots") (PVar "entry")) (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "fileUnderRoots") (EVar "roots")) (EVar "entry"))) (arm (PCon "None") () (EApp (EApp (EVar "map") (ELam ((PVar "r")) (ETuple (EVar "entry") (EVar "r")))) (EApp (EVar "last") (EVar "roots"))))))
(DTypeSig false "fileUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "fileUnderRoots" ((PList) PWild) (EVar "None"))
(DFunDef false "fileUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "entry")) (EBlock (DoLet false false (PVar "under") (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "entry") (ELit (LString ""))) (EVar "under")) (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "fileExists") (EVar "entry")))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "r"))) (EApp (EApp (EVar "fileUnderRoots") (EVar "rs")) (EVar "entry"))))))
(DTypeSig true "entryUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "entryUnder" ((PVar "r") (PVar "entry")) (EMatch (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/")))) (EVar "entry")) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "../"))) (EVar "rest")))) (arm (PCon "None") () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "r"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "entry")))) (EApp (EApp (EVar "holdsFrom") (EApp (EVar "Path.segments") (EApp (EVar "Path.normalize") (EVar "r")))) (EApp (EVar "Path.segments") (EApp (EVar "Path.normalize") (EVar "entry"))))))))
(DTypeSig false "holdsFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "holdsFrom" ((PList (PLit (LString "."))) (PVar "entry")) (EBinOp "/=" (EApp (EVar "head") (EVar "entry")) (EApp (EVar "Some") (ELit (LString "..")))))
(DFunDef false "holdsFrom" ((PCons (PLit (LString "..")) (PVar "up")) (PCons (PLit (LString "..")) (PVar "rest"))) (EApp (EApp (EVar "holdsFrom") (EIf (EApp (EVar "isEmpty") (EVar "up")) (EListLit (ELit (LString "."))) (EVar "up"))) (EVar "rest")))
(DFunDef false "holdsFrom" ((PVar "up") PWild) (EApp (EApp (EVar "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EVar "up")))
(DTypeSig true "entryFileOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "entryFileOf" ((PVar "roots") (PVar "entry")) (EApp (EApp (EApp (EVar "entryFileFrom") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "entry")))
(DTypeSig true "entryFileFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "entryFileFrom" ((PVar "home") (PVar "roots") (PVar "entry")) (EIf (EBinOp "==" (EVar "home") (EApp (EVar "dirOf") (EVar "entry"))) (EVar "entry") (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EApp (EVar "canonicalOrSelf") (EVar "entry"))))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "file")) (arm (PCon "Some" PWild) () (EVar "file")) (arm (PCon "None") () (EVar "entry")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false) (mem "baseOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "entryDirOfRoots" false))))
(DUse false (UseAlias ("string") "Str"))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "last" false))))
(DUse false (UseAlias ("path") "Path"))
(DUse false (UseGroup ("support" "util") ((mem "startsWith" false))))
(DUse false (UseGroup ("driver" "source_read") ((mem "sourceNotUtf8Line" false))))
(DTypeSig true "stdinEntry" (TyCon "String"))
(DFunDef false "stdinEntry" () (ELit (LString "<stdin>")))
(DTypeSig true "textEntry" (TyCon "String"))
(DFunDef false "textEntry" () (ELit (LString "<source>")))
(DTypeSig true "typedFile" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "typedFile" ((PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "textEntry")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))) (EVar "path")))
(DTypeSig true "entryDirectory" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "entryDirectory" ((PVar "entry")) (EIf (EBinOp "==" (EVar "entry") (EVar "textEntry")) (EVar "None") (EApp (EVar "Some") (EApp (EVar "dirOf") (EVar "entry")))))
(DTypeSig true "readStdinProgram" (TyFun (TyCon "Unit") (TyEffect ("Stdin") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "readStdinProgram" (PWild) (EBlock (DoLet false false (PVar "text") (EApp (EVar "readAll") (ELit LUnit))) (DoExpr (EIf (EBinOp "==" (EVar "text") (ELit (LString ""))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "stdinEntry"))) (ELit (LString ": standard input is empty, so there is no program text to run")))) (EIf (EApp (EApp (EVar "Str.contains") (ELit (LString "�"))) (EVar "text")) (EApp (EVar "Err") (EApp (EVar "sourceNotUtf8Line") (EVar "stdinEntry"))) (EApp (EVar "Ok") (EVar "text")))))))
(DTypeSig true "stdinReadOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "stdinReadOverride" ((PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "stdinEntry")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig true "heldSourceOverride" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "heldSourceOverride" ((PVar "held") (PVar "text") (PVar "path")) (EIf (EBinOp "==" (EVar "path") (EVar "held")) (EApp (EVar "Some") (EVar "text")) (EVar "None")))
(DTypeSig true "entryUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "entryUnderRoots" ((PVar "roots") (PVar "entry")) (EMatch (EApp (EVar "entryDirectory") (EVar "entry")) (arm (PCon "Some" PWild) () (EApp (EApp (EVar "fileUnderRoots") (EVar "roots")) (EVar "entry"))) (arm (PCon "None") () (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (ETuple (EVar "entry") (EVar "r")))) (EApp (EVar "last") (EVar "roots"))))))
(DTypeSig false "fileUnderRoots" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "fileUnderRoots" ((PList) PWild) (EVar "None"))
(DFunDef false "fileUnderRoots" ((PCons (PVar "r") (PVar "rs")) (PVar "entry")) (EBlock (DoLet false false (PVar "under") (EApp (EApp (EVar "entryUnder") (EVar "r")) (EVar "entry"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "entry") (ELit (LString ""))) (EVar "under")) (EBinOp "||" (EBinOp "==" (EVar "entry") (EVar "stdinEntry")) (EApp (EVar "fileExists") (EVar "entry")))) (EApp (EVar "Some") (ETuple (EVar "entry") (EVar "r"))) (EApp (EApp (EVar "fileUnderRoots") (EVar "rs")) (EVar "entry"))))))
(DTypeSig true "entryUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "entryUnder" ((PVar "r") (PVar "entry")) (EMatch (EApp (EApp (EVar "Str.stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "r"))) (ELit (LString "/")))) (EVar "entry")) (arm (PCon "Some" (PVar "rest")) () (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "../"))) (EVar "rest")))) (arm (PCon "None") () (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "r"))) (EApp (EVar "not") (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "entry")))) (EApp (EApp (EVar "holdsFrom") (EApp (EVar "Path.segments") (EApp (EVar "Path.normalize") (EVar "r")))) (EApp (EVar "Path.segments") (EApp (EVar "Path.normalize") (EVar "entry"))))))))
(DTypeSig false "holdsFrom" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Bool"))))
(DFunDef false "holdsFrom" ((PList (PLit (LString "."))) (PVar "entry")) (EBinOp "/=" (EApp (EVar "head") (EVar "entry")) (EApp (EVar "Some") (ELit (LString "..")))))
(DFunDef false "holdsFrom" ((PCons (PLit (LString "..")) (PVar "up")) (PCons (PLit (LString "..")) (PVar "rest"))) (EApp (EApp (EVar "holdsFrom") (EIf (EApp (EMethodRef "isEmpty") (EVar "up")) (EListLit (ELit (LString "."))) (EVar "up"))) (EVar "rest")))
(DFunDef false "holdsFrom" ((PVar "up") PWild) (EApp (EApp (EDictApp "all") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EVar "up")))
(DTypeSig true "entryFileOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String")))))
(DFunDef false "entryFileOf" ((PVar "roots") (PVar "entry")) (EApp (EApp (EApp (EVar "entryFileFrom") (EApp (EApp (EVar "entryDirOfRoots") (EVar "roots")) (EVar "entry"))) (EVar "roots")) (EVar "entry")))
(DTypeSig true "entryFileFrom" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "entryFileFrom" ((PVar "home") (PVar "roots") (PVar "entry")) (EIf (EBinOp "==" (EVar "home") (EApp (EVar "dirOf") (EVar "entry"))) (EVar "entry") (EBlock (DoLet false false (PVar "file") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "home"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EApp (EVar "canonicalOrSelf") (EVar "entry"))))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EApp (EVar "entryUnderRoots") (EVar "roots")) (EVar "file")) (arm (PCon "Some" PWild) () (EVar "file")) (arm (PCon "None") () (EVar "entry")))))))
