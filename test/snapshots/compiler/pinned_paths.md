# META
source_lines=80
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
-- The repo root is found by walking up from the target looking for
-- `test/pinned_paths.txt`, not by `medaka.toml`: the list spans `compiler/`,
-- `pds/`, `stdlib/` and more, and the nearest manifest is a sub-project's.
--
-- No argv and no verb names live here; flag vocabulary stays with each verb.

import string.{lines, stripPrefix, trim}
import support.path.{dirOf}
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
-- exist: a missing path comes back from `canonicalizePath` unchanged, so it is
-- looked up as spelled.  A list that is present but unreadable refuses
-- (fail closed).
export
pinnedRefusal : String -> <IO> Option String
pinnedRefusal target =
  let canon = canonicalizePath target
  -- The Some arm reads a file, an effect an Option bind cannot carry.
  -- lint-disable-next-line rule-passthrough-arm
  match findRoot (parentDir canon)
    None => None
    Some root => match readFile "\{rootPrefix root}\{pinnedListPath}"
      Err e => Some (unreadableMessage target e)
      Ok text =>
        let rel = relativeTo root canon
        if omHasKey rel (pinnedSet (parsePinnedList text)) then
          Some (pinnedMessage target)
        else
          None

-- The directory holding `test/pinned_paths.txt`, walking up to `/`.
findRoot : String -> <IO> Option String
findRoot dir =
  if fileExists "\{rootPrefix dir}\{pinnedListPath}" then
    Some dir
  else if dir == "/" then
    None
  else
    findRoot (parentDir dir)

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
  "\{target} is byte-pinned (listed in \{pinnedListPath}) and was not rewritten. Edit it by hand, then re-pin it with test/pinned_paths.sh."

unreadableMessage : String -> String -> String
unreadableMessage target err =
  "cannot read \{pinnedListPath} (\{err}), so \{target} was not rewritten. Fix the list, or edit the file by hand and re-pin it with test/pinned_paths.sh."
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DTypeSig true "pinnedListPath" (TyCon "String"))
(DFunDef false "pinnedListPath" () (ELit (LString "test/pinned_paths.txt")))
(DTypeSig true "parsePinnedList" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "parsePinnedList" ((PVar "text")) (EApp (EApp (EVar "filter") (ELam ((PVar "_s")) (EBinOp "/=" (EVar "_s") (ELit (LString ""))))) (EApp (EApp (EVar "map") (EVar "trim")) (EApp (EVar "lines") (EVar "text")))))
(DTypeSig false "pinnedSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "pinnedSet" ((PVar "paths")) (EApp (EApp (EVar "omFromNames") (EVar "paths")) (EVar "omEmpty")))
(DTypeSig true "pinnedRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedRefusal" ((PVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalizePath") (EVar "target"))) (DoExpr (EMatch (EApp (EVar "findRoot") (EApp (EVar "parentDir") (EVar "canon"))) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "root")) () (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootPrefix") (EVar "root")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString "")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "unreadableMessage") (EVar "target")) (EVar "e")))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relativeTo") (EVar "root")) (EVar "canon"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "rel")) (EApp (EVar "pinnedSet") (EApp (EVar "parsePinnedList") (EVar "text")))) (EApp (EVar "Some") (EApp (EVar "pinnedMessage") (EVar "target"))) (EVar "None")))))))))))
(DTypeSig false "findRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findRoot" ((PVar "dir")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootPrefix") (EVar "dir")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString "")))) (EApp (EVar "Some") (EVar "dir")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EVar "None") (EApp (EVar "findRoot") (EApp (EVar "parentDir") (EVar "dir"))))))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" ((PVar "p")) (EMatch (EApp (EVar "dirOf") (EVar "p")) (arm (PLit (LString "")) () (ELit (LString "/"))) (arm (PVar "d") () (EVar "d"))))
(DTypeSig false "rootPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rootPrefix" ((PVar "root")) (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))))
(DTypeSig false "relativeTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relativeTo" ((PVar "root") (PVar "canon")) (EApp (EApp (EVar "optionOr") (EVar "canon")) (EApp (EApp (EVar "stripPrefix") (EApp (EVar "rootPrefix") (EVar "root"))) (EVar "canon"))))
(DTypeSig false "pinnedMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pinnedMessage" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " is byte-pinned (listed in "))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString ") and was not rewritten. Edit it by hand, then re-pin it with test/pinned_paths.sh."))))
(DTypeSig false "unreadableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unreadableMessage" ((PVar "target") (PVar "err")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read ")) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "), so "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " was not rewritten. Fix the list, or edit the file by hand and re-pin it with test/pinned_paths.sh."))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("string") ((mem "lines" false) (mem "stripPrefix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromNames" false) (mem "omHasKey" false))))
(DTypeSig true "pinnedListPath" (TyCon "String"))
(DFunDef false "pinnedListPath" () (ELit (LString "test/pinned_paths.txt")))
(DTypeSig true "parsePinnedList" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "parsePinnedList" ((PVar "text")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "_s")) (EBinOp "/=" (EVar "_s") (ELit (LString ""))))) (EApp (EApp (EMethodRef "map") (EVar "trim")) (EApp (EVar "lines") (EVar "text")))))
(DTypeSig false "pinnedSet" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "OrdMap") (TyCon "Unit"))))
(DFunDef false "pinnedSet" ((PVar "paths")) (EApp (EApp (EVar "omFromNames") (EVar "paths")) (EVar "omEmpty")))
(DTypeSig true "pinnedRefusal" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "pinnedRefusal" ((PVar "target")) (EBlock (DoLet false false (PVar "canon") (EApp (EVar "canonicalizePath") (EVar "target"))) (DoExpr (EMatch (EApp (EVar "findRoot") (EApp (EVar "parentDir") (EVar "canon"))) (arm (PCon "None") () (EVar "None")) (arm (PCon "Some" (PVar "root")) () (EMatch (EApp (EVar "readFile") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootPrefix") (EVar "root")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString "")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Some") (EApp (EApp (EVar "unreadableMessage") (EVar "target")) (EVar "e")))) (arm (PCon "Ok" (PVar "text")) () (EBlock (DoLet false false (PVar "rel") (EApp (EApp (EVar "relativeTo") (EVar "root")) (EVar "canon"))) (DoExpr (EIf (EApp (EApp (EVar "omHasKey") (EVar "rel")) (EApp (EVar "pinnedSet") (EApp (EVar "parsePinnedList") (EVar "text")))) (EApp (EVar "Some") (EApp (EVar "pinnedMessage") (EVar "target"))) (EVar "None")))))))))))
(DTypeSig false "findRoot" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "findRoot" ((PVar "dir")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "rootPrefix") (EVar "dir")))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString "")))) (EApp (EVar "Some") (EVar "dir")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EVar "None") (EApp (EVar "findRoot") (EApp (EVar "parentDir") (EVar "dir"))))))
(DTypeSig false "parentDir" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "parentDir" ((PVar "p")) (EMatch (EApp (EVar "dirOf") (EVar "p")) (arm (PLit (LString "")) () (ELit (LString "/"))) (arm (PVar "d") () (EVar "d"))))
(DTypeSig false "rootPrefix" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "rootPrefix" ((PVar "root")) (EIf (EBinOp "==" (EVar "root") (ELit (LString "/"))) (ELit (LString "/")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/")))))
(DTypeSig false "relativeTo" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "relativeTo" ((PVar "root") (PVar "canon")) (EApp (EApp (EVar "optionOr") (EVar "canon")) (EApp (EApp (EVar "stripPrefix") (EApp (EVar "rootPrefix") (EVar "root"))) (EVar "canon"))))
(DTypeSig false "pinnedMessage" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "pinnedMessage" ((PVar "target")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " is byte-pinned (listed in "))) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString ") and was not rewritten. Edit it by hand, then re-pin it with test/pinned_paths.sh."))))
(DTypeSig false "unreadableMessage" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unreadableMessage" ((PVar "target") (PVar "err")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "cannot read ")) (EApp (EVar "$core.display") (EVar "pinnedListPath"))) (ELit (LString " ("))) (EApp (EVar "$core.display") (EVar "err"))) (ELit (LString "), so "))) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString " was not rewritten. Fix the list, or edit the file by hand and re-pin it with test/pinned_paths.sh."))))
