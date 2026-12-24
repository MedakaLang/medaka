# META
source_lines=117
stages=DESUGAR,MARK
# SOURCE
-- compiler/support/pinned_paths.mdk — the one reader of `test/pinned_paths.txt`.
--
-- Some files are byte-pinned: a golden or a hash names their exact bytes, so a
-- verb that rewrites source (`lint --fix`, `fmt --write`, `codemod`) must leave
-- them alone.  The pinned list is a repo-relative path per line; three verbs ask
-- the same question of it, so the lookup and the refusal wording live here
-- rather than beside any one of them.
--
-- Every `test/pinned_paths.txt` on the way up from the target to `/` is
-- consulted, each list's entries relative to its own directory, so a nested
-- unrelated list cannot unpin a subtree.  The nearest manifest is not the
-- anchor: the lists span `compiler/`, `pds/`, `stdlib/` and more.
--
-- The guard fails closed wherever it cannot establish where the lists are: an
-- unreadable list, a `test/` directory it cannot look into, and a target
-- `canonicalizePath` cannot resolve all refuse.
--
-- The guard compares paths, not files.  Another hard link to a listed file is
-- rewritten without it: the verbs replace a file rather than write into it
-- (`support/replace_file.mdk`), so the link gets a file of its own.  A bind mount
-- of a listed file has its own canonical path and is not covered, because
-- `statFile` reports no inode or device.
--
-- No argv and no verb names live here; flag vocabulary stays with each verb.

import support.path.{hostTextAt, dirOf, canonicalOrSelf}
import string.{lines, stripPrefix, trim}
import support.ordmap.{OrdMap, omEmpty, omFromNames, omHasKey}

export
pinnedListPath : String
pinnedListPath = "test/pinned_paths.txt"

-- One repo-relative path per non-blank line.  The file has no comment syntax.
export
parsePinnedList : String -> List String
parsePinnedList text = filter (/= "") (map trim (lines text))

pinnedSet : List String -> OrdMap Unit
pinnedSet paths = omFromNames paths omEmpty

-- Why the target is not rewritten, or `None` when it may be.  `target` must
-- exist: `canonicalOrSelf` hands back a missing path unchanged, and a path
-- the guard cannot resolve is refused rather than looked up as spelled.
export
pinnedRefusal : String -> <IO> Option String
pinnedRefusal target =
  let canon = canonicalOrSelf target
  if fileExists canon then
    refusalAbove target canon (parentDir canon)
  else
    Some (unresolvedMessage target)

refusalAbove : String -> String -> String -> <IO> Option String
refusalAbove target canon start = go start
  where
    go dir = match refusalAt target canon dir
      Some m => Some m
      None => if dir == "/" then None else go (parentDir dir)

-- The verdict of the list in `dir/test`, if there is one.
refusalAt : String -> String -> String -> <IO> Option String
refusalAt target canon dir =
  let testDir = "\{rootPrefix dir}test"
  if not (fileExists testDir) then
    None
  else match statFile testDir
    Err _ => Some (unlistableMessage target testDir)
    Ok (_, isDir, _, _) =>
      if not isDir then
        None
      else match listDir testDir
        Err _ => Some (unlistableMessage target testDir)
        Ok names =>
          if elem "pinned_paths.txt" names then
            listVerdict target canon dir
          else
            None

listVerdict : String -> String -> String -> <IO> Option String
listVerdict target canon dir =
  let listPath = "\{rootPrefix dir}\{pinnedListPath}"
  match readFile listPath
    Err e => Some (unreadableMessage target (hostTextAt listPath e))
    Ok text =>
      if omHasKey (relativeTo dir canon) (pinnedSet (parsePinnedList text)) then
        Some (pinnedMessage target)
      else
        None

-- `dirOf "/x"` is "", which stands for the root.
parentDir : String -> String
parentDir p = match dirOf p
  "" => "/"
  d => d

rootPrefix : String -> String
rootPrefix root = if root == "/" then "/" else "\{root}/"

relativeTo : String -> String -> String
relativeTo root canon = optionOr canon (stripPrefix (rootPrefix root) canon)

pinnedMessage : String -> String
pinnedMessage target =
  "\{target} is byte-pinned (listed in \{pinnedListPath}) and was not rewritten. Edit it by hand, then update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."

unreadableMessage : String -> String -> String
unreadableMessage target err =
  "cannot read \{pinnedListPath} (\{err}), so \{target} was not rewritten. Fix the list, or edit the file by hand and update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."

unlistableMessage : String -> String -> String
unlistableMessage target testDir =
  "cannot look in \{testDir} for \{pinnedListPath}, so \{target} was not rewritten. Fix the directory, or edit the file by hand and update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."

unresolvedMessage : String -> String
unresolvedMessage target =
  "cannot resolve \{target}, so whether it is listed in \{pinnedListPath} is unknown and it was not rewritten."
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DTypeSig true "pinnedListPath" (TyCon "String"))
(DFunDef false "pinnedListPath" () (ELit (LString "test/pinned_paths.txt")))
(DTypeSig true "parsePinnedList" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "parsePinnedList" ((PVar "text")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "lines") (EVar "text")))))
(DTypeSig false "pinnedSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "pinnedSet" ((PVar "paths")) (EApp (EApp (EVar "omFromNames") (EVar "paths")) (EVar "omEmpty")))
(DTypeSig true "pinnedRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedRefusal" ((PVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "canon")) (EApp (EApp (EApp (EVar "refusalAbove") (EVar "target")) (EVar "canon")) (EApp (EVar "parentDir") (EVar "canon"))) (EApp (EVar "Some") (EApp (EVar "unresolvedMessage") (EVar "target")))))))
(DTypeSig false "refusalAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "refusalAbove" ((PVar "target") (PVar "canon") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "refusalAt") (EVar "target")) (EVar "canon")) (EVar "dir")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EVar "None") (EApp (EVar "go") (EApp (EVar "parentDir") (EVar "dir"))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "refusalAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "refusalAt" ((PVar "target") (PVar "canon") (PVar "dir")) (EBlock (DoLet false false (PVar "testDir") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootPrefix") (EVar "dir")))) (ELit (LString "test")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "testDir"))) (EVar "None") (EMatch (EApp (EVar "statFile") (EVar "testDir")) (arm (PCon "Err" PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "unlistableMessage") (EVar "target")) (EVar "testDir")))) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild PWild)) () (EIf (EApp (EVar "not") (EVar "isDir")) (EVar "None") (EMatch (EApp (EVar "listDir") (EVar "testDir")) (arm (PCon "Err" PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "unlistableMessage") (EVar "target")) (EVar "testDir")))) (arm (PCon "Ok" (PVar "names")) () (EIf (EApp (EApp (EVar "elem") (ELit (LString "pinned_paths.txt"))) (EVar "names")) (EApp (EApp (EApp (EVar "listVerdict") (EVar "target")) (EVar "canon")) (EVar "dir")) (EVar "None")))))))))))
(DTypeSig false "listVerdict" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "listVerdict" ((PVar "target") (PVar "canon") (PVar "dir")) (EBlock (DoLet false false (PVar "listPath") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootPrefix") (EVar "dir")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "listPath")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "unreadableMessage") (EVar "target")) (EApp (EApp (EVar "hostTextAt") (EVar "listPath")) (EVar "e"))))) (arm (PCon "Ok" (PVar "text")) () (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "relativeTo") (EVar "dir")) (EVar "canon"))) (EApp (EVar "pinnedSet") (EApp (EVar "parsePinnedList") (EVar "text")))) (EApp (EVar "Some") (EApp (EVar "pinnedMessage") (EVar "target"))) (EVar "None")))))))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" ((PVar "p")) (EMatch (EApp (EVar "dirOf") (EVar "p")) (arm (PLit (LString "")) () (ELit (LString "/"))) (arm (PVar "d") () (EVar "d"))))
(DTypeSig false "rootPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rootPrefix" ((PVar "root")) (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))))
(DTypeSig false "relativeTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relativeTo" ((PVar "root") (PVar "canon")) (EApp (EApp (EVar "optionOr") (EVar "canon")) (EApp (EApp (EVar "stripPrefix") (EApp (EVar "rootPrefix") (EVar "root"))) (EVar "canon"))))
(DTypeSig false "pinnedMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pinnedMessage" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " is byte-pinned (listed in "))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString ") and was not rewritten. Edit it by hand, then update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."))))
(DTypeSig false "unreadableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unreadableMessage" ((PVar "target") (PVar "err")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read ")) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "), so "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " was not rewritten. Fix the list, or edit the file by hand and update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."))))
(DTypeSig false "unlistableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unlistableMessage" ((PVar "target") (PVar "testDir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot look in ")) (EApp (EVar "$core.display") (EVar "testDir"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString ", so "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " was not rewritten. Fix the directory, or edit the file by hand and update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."))))
(DTypeSig false "unresolvedMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unresolvedMessage" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ", so whether it is listed in "))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString " is unknown and it was not rewritten."))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostTextAt" false) (mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DTypeSig true "pinnedListPath" (TyCon "String"))
(DFunDef false "pinnedListPath" () (ELit (LString "test/pinned_paths.txt")))
(DTypeSig true "parsePinnedList" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "parsePinnedList" ((PVar "text")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "lines") (EVar "text")))))
(DTypeSig false "pinnedSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "pinnedSet" ((PVar "paths")) (EApp (EApp (EVar "omFromNames") (EVar "paths")) (EVar "omEmpty")))
(DTypeSig true "pinnedRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedRefusal" ((PVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "canon")) (EApp (EApp (EApp (EVar "refusalAbove") (EVar "target")) (EVar "canon")) (EApp (EVar "parentDir") (EVar "canon"))) (EApp (EVar "Some") (EApp (EVar "unresolvedMessage") (EVar "target")))))))
(DTypeSig false "refusalAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "refusalAbove" ((PVar "target") (PVar "canon") (PVar "start")) (ELetGroup ((lgb "go" (clause ((PVar "dir")) (EMatch (EApp (EApp (EApp (EVar "refusalAt") (EVar "target")) (EVar "canon")) (EVar "dir")) (arm (PCon "Some" (PVar "m")) () (EApp (EVar "Some") (EVar "m"))) (arm (PCon "None") () (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EVar "None") (EApp (EVar "go") (EApp (EVar "parentDir") (EVar "dir"))))))))) (EApp (EVar "go") (EVar "start"))))
(DTypeSig false "refusalAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "refusalAt" ((PVar "target") (PVar "canon") (PVar "dir")) (EBlock (DoLet false false (PVar "testDir") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootPrefix") (EVar "dir")))) (ELit (LString "test")))) (DoExpr (EIf (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "testDir"))) (EVar "None") (EMatch (EApp (EVar "statFile") (EVar "testDir")) (arm (PCon "Err" PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "unlistableMessage") (EVar "target")) (EVar "testDir")))) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild PWild)) () (EIf (EApp (EVar "not") (EVar "isDir")) (EVar "None") (EMatch (EApp (EVar "listDir") (EVar "testDir")) (arm (PCon "Err" PWild) () (EApp (EVar "Some") (EApp (EApp (EVar "unlistableMessage") (EVar "target")) (EVar "testDir")))) (arm (PCon "Ok" (PVar "names")) () (EIf (EApp (EApp (EDictApp "elem") (ELit (LString "pinned_paths.txt"))) (EVar "names")) (EApp (EApp (EApp (EVar "listVerdict") (EVar "target")) (EVar "canon")) (EVar "dir")) (EVar "None")))))))))))
(DTypeSig false "listVerdict" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))))
(DFunDef false "listVerdict" ((PVar "target") (PVar "canon") (PVar "dir")) (EBlock (DoLet false false (PVar "listPath") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootPrefix") (EVar "dir")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString "")))) (DoExpr (EMatch (EApp (EVar "readFile") (EVar "listPath")) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "unreadableMessage") (EVar "target")) (EApp (EApp (EVar "hostTextAt") (EVar "listPath")) (EVar "e"))))) (arm (PCon "Ok" (PVar "text")) () (EIf (EApp (EApp (EVar "omHasKey") (EApp (EApp (EVar "relativeTo") (EVar "dir")) (EVar "canon"))) (EApp (EVar "pinnedSet") (EApp (EVar "parsePinnedList") (EVar "text")))) (EApp (EVar "Some") (EApp (EVar "pinnedMessage") (EVar "target"))) (EVar "None")))))))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" ((PVar "p")) (EMatch (EApp (EVar "dirOf") (EVar "p")) (arm (PLit (LString "")) () (ELit (LString "/"))) (arm (PVar "d") () (EVar "d"))))
(DTypeSig false "rootPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rootPrefix" ((PVar "root")) (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))))
(DTypeSig false "relativeTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relativeTo" ((PVar "root") (PVar "canon")) (EApp (EApp (EVar "optionOr") (EVar "canon")) (EApp (EApp (EVar "stripPrefix") (EApp (EVar "rootPrefix") (EVar "root"))) (EVar "canon"))))
(DTypeSig false "pinnedMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pinnedMessage" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " is byte-pinned (listed in "))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString ") and was not rewritten. Edit it by hand, then update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."))))
(DTypeSig false "unreadableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unreadableMessage" ((PVar "target") (PVar "err")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read ")) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "), so "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " was not rewritten. Fix the list, or edit the file by hand and update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."))))
(DTypeSig false "unlistableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unlistableMessage" ((PVar "target") (PVar "testDir")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot look in ")) (EApp (EVar "$core.display") (EVar "testDir"))) (ELit (LString " for "))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString ", so "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " was not rewritten. Fix the directory, or edit the file by hand and update the pin in the gate or receipt that names it (test/pinned_paths.sh derives the list)."))))
(DTypeSig false "unresolvedMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unresolvedMessage" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot resolve ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ", so whether it is listed in "))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString " is unknown and it was not rewritten."))))
