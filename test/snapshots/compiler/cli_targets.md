# META
source_lines=141
stages=DESUGAR,MARK
# SOURCE
-- compiler/support/cli_targets.mdk — the shared CLI TARGET walk.
--
-- Turning a user-supplied path into the concrete list of `.mdk` files a verb
-- operates on is one behavior, not five: `lint`, `fmt`, `codemod`, `test` and
-- `snapshot` all expand a directory argument through this walk, so a change to
-- what counts as a target (the listDir dir/file discriminator, the dot-entry
-- skip, the sort) reaches every one of them at once.  It lives under
-- `support/` rather than beside any one verb because it has those five
-- consumers and no owning stage.
--
-- No argv lives here.  Flag vocabulary, rejection and help text stay with each
-- verb.  That is a convention, not something a gate enforces from this side:
-- `test/diff_compiler_cli_reject_floor.sh`'s unrouted-arm scan reads all of
-- `compiler/` except `entries/`, so it would see a flag literal here too.
--
-- The diagnostics still say "medaka lint:" because that is the wording every
-- caller shipped before the walk was shared; changing it would change bytes.

import support.path.{pathFailure}
import support.util.{endsWith, sortUniqS, startsWith}

-- #1173: a lint target that is neither a listable directory nor a readable
-- file would otherwise fall through `expandLintTarget`'s `Err _ => [target]` arm as a
-- literal path, which `lintFileDiagTriple` then reads via `readFileSafe` — the
-- same "" -on-error helper `checkJsonFile` uses — so a nonexistent path parses
-- as EMPTY SOURCE and reports a clean 0-diagnostic result at exit 0. Fail
-- loudly up front instead (mirrors `assertSnapshotTargetsExist` in
-- `compiler/driver/medaka_cli.mdk`).
export
lintTargetExists : String -> <IO> Bool
lintTargetExists t = match listDir t
  Ok _ => True
  Err _ => fileExists t

-- One target: a listable path is a directory (recursively collect its .mdk
-- files); otherwise a literal file path, kept as-is.
export
expandLintTarget : String -> <IO> List String
expandLintTarget target = match listDir target
  Ok _ => collectMdkFiles target
  Err _ => [target]

-- Join a directory path with an entry name (handles trailing slash).
-- `path.join` also drops a leading slash on the name and answers the other
-- side for an empty one; `rule-stdlib-reimpl` matches the signature alone.
export
lintPathJoin : String -> String -> String
-- lint-disable-next-line rule-stdlib-reimpl
lintPathJoin dir name =
  if endsWith "/" dir then dir ++ name else "\{dir}/\{name}"

-- How far a walk goes down: into every directory, or into no project from inside
-- another, by where the walk stands.
data Reach = EveryDirectory | OutsideProjects | InsideProject

-- What a walk of a directory came to: a source file, or a directory out of its
-- reach, which is no failure.
-- lint-disable-next-line rule-clone-type
data Walked = Source String | Unentered String

-- Recursively collect every `.mdk` file under `dir`, sorted (deterministic).
-- Walks SUBDIRECTORIES; skips dot-entries (dotfiles AND dot-directories like
-- `.git`/`.claude`).  A failed top-level `listDir` reports once and yields [].
-- A link to a directory is followed, except back into a directory the walk
-- is already inside: the host gives up on such a loop only some forty levels
-- down, and every level would collect the whole tree again.
export
collectMdkFiles : String -> <IO> List String
collectMdkFiles dir = fst (splitWalked (walkFrom EveryDirectory dir))

-- One target of `medaka test`: its files, and the projects under it whose files
-- are left out.  [inProject] says whether the target is in a project, its own
-- directory included.  A directory with a `medaka.toml` is another project than
-- the one it lies in, and its tests are its own: run with that one's, a vendored
-- library's doctests would run with the authority and in the directory of
-- whoever tests the application.  Projects side by side under a target that is
-- in none are each entered.
export
expandTestTarget : Bool -> String -> <IO> (List String, List String)
expandTestTarget inProject target = match listDir target
  Ok _ =>
    let reach = if inProject then InsideProject else OutsideProjects
    splitWalked (walkFrom reach target)
  Err _ => ([target], [])

splitWalked : List Walked -> (List String, List String)
splitWalked walked =
  let source w = match w
    Source file => Some file
    Unentered _ => None
  let unentered w = match w
    Source _ => None
    Unentered dir => Some dir
  (
    sortUniqS (filterMap source walked),
    sortUniqS (filterMap unentered walked),
  )

walkFrom : Reach -> String -> <IO> List Walked
walkFrom reach dir = match listDir dir
  Err msg =>
    ePutStrLn (pathFailure "medaka lint: cannot list directory" dir msg)
    []
  Ok _ => walkDir reach [] dir

-- [inside] holds the resolved paths of the directories from the root of the
-- walk down to [dir]'s parent.
walkDir : Reach -> List String -> String -> <IO> List Walked
walkDir reach inside dir = match listDir dir
  Err _ => []
  Ok entries =>
    let names = filterNonDot entries
    match canonicalizePath dir
      Ok real =>
        if elem real inside then
          []
        else
          flatMap (walkEntry reach (real :: inside) dir) names
      Err _ => flatMap (walkEntry reach inside dir) names

-- One entry: a listable path is a subdirectory (recurse); otherwise a file,
-- kept iff it ends in `.mdk`.  Mirrors the dir/file discriminator used elsewhere
-- (listDir Ok = dir, Err = file).
walkEntry : Reach -> List String -> String -> String -> <IO> List Walked
walkEntry reach above dir name =
  let full = lintPathJoin dir name
  match listDir full
    Ok _ =>
      let isProject = fileExists (lintPathJoin full "medaka.toml")
      match reach
        InsideProject if isProject => [Unentered full]
        OutsideProjects if isProject => walkDir InsideProject above full
        _ => walkDir reach above full
    Err _ => if endsWith ".mdk" name then [Source full] else []

-- Drop dot-entries (dotfiles and dot-directories) from a listDir result.
filterNonDot : List String -> List String
filterNonDot [] = []
filterNonDot (n :: rest)
  | startsWith "." n = filterNonDot rest
  | otherwise = n :: filterNonDot rest
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "pathFailure" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "sortUniqS" false) (mem "startsWith" false))))
(DTypeSig true "lintTargetExists" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "lintTargetExists" ((PVar "t")) (EMatch (EApp (EVar "listDir") (EVar "t")) (arm (PCon "Ok" PWild) () (EVar "True")) (arm (PCon "Err" PWild) () (EApp (EVar "fileExists") (EVar "t")))))
(DTypeSig true "expandLintTarget" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "expandLintTarget" ((PVar "target")) (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Ok" PWild) () (EApp (EVar "collectMdkFiles") (EVar "target"))) (arm (PCon "Err" PWild) () (EListLit (EVar "target")))))
(DTypeSig true "lintPathJoin" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lintPathJoin" ((PVar "dir") (PVar "name")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "dir")) (EBinOp "++" (EVar "dir") (EVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DData Private "Reach" () ((variant "EveryDirectory" (ConPos)) (variant "OutsideProjects" (ConPos)) (variant "InsideProject" (ConPos))) ())
(DData Private "Walked" () ((variant "Source" (ConPos (TyCon "String"))) (variant "Unentered" (ConPos (TyCon "String")))) ())
(DTypeSig true "collectMdkFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "collectMdkFiles" ((PVar "dir")) (EApp (EVar "fst") (EApp (EVar "splitWalked") (EApp (EApp (EVar "walkFrom") (EVar "EveryDirectory")) (EVar "dir")))))
(DTypeSig true "expandTestTarget" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "expandTestTarget" ((PVar "inProject") (PVar "target")) (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "reach") (EIf (EVar "inProject") (EVar "InsideProject") (EVar "OutsideProjects"))) (DoExpr (EApp (EVar "splitWalked") (EApp (EApp (EVar "walkFrom") (EVar "reach")) (EVar "target")))))) (arm (PCon "Err" PWild) () (ETuple (EListLit (EVar "target")) (EListLit)))))
(DTypeSig false "splitWalked" (TyFun (TyApp (TyCon "List") (TyCon "Walked")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitWalked" ((PVar "walked")) (EBlock (DoLet false true (PVar "source") (ELam ((PVar "w")) (EMatch (EVar "w") (arm (PCon "Source" (PVar "file")) () (EApp (EVar "Some") (EVar "file"))) (arm (PCon "Unentered" PWild) () (EVar "None"))))) (DoLet false true (PVar "unentered") (ELam ((PVar "w")) (EMatch (EVar "w") (arm (PCon "Source" PWild) () (EVar "None")) (arm (PCon "Unentered" (PVar "dir")) () (EApp (EVar "Some") (EVar "dir")))))) (DoExpr (ETuple (EApp (EVar "sortUniqS") (EApp (EApp (EVar "filterMap") (EVar "source")) (EVar "walked"))) (EApp (EVar "sortUniqS") (EApp (EApp (EVar "filterMap") (EVar "unentered")) (EVar "walked")))))))
(DTypeSig false "walkFrom" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Walked"))))))
(DFunDef false "walkFrom" ((PVar "reach") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka lint: cannot list directory"))) (EVar "dir")) (EVar "msg")))) (DoExpr (EListLit)))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "walkDir") (EVar "reach")) (EListLit)) (EVar "dir")))))
(DTypeSig false "walkDir" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Walked")))))))
(DFunDef false "walkDir" ((PVar "reach") (PVar "inside") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "entries")) () (EBlock (DoLet false false (PVar "names") (EApp (EVar "filterNonDot") (EVar "entries"))) (DoExpr (EMatch (EApp (EVar "canonicalizePath") (EVar "dir")) (arm (PCon "Ok" (PVar "real")) () (EIf (EApp (EApp (EVar "elem") (EVar "real")) (EVar "inside")) (EListLit) (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "walkEntry") (EVar "reach")) (EBinOp "::" (EVar "real") (EVar "inside"))) (EVar "dir"))) (EVar "names")))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "flatMap") (EApp (EApp (EApp (EVar "walkEntry") (EVar "reach")) (EVar "inside")) (EVar "dir"))) (EVar "names")))))))))
(DTypeSig false "walkEntry" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Walked"))))))))
(DFunDef false "walkEntry" ((PVar "reach") (PVar "above") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "lintPathJoin") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "isProject") (EApp (EVar "fileExists") (EApp (EApp (EVar "lintPathJoin") (EVar "full")) (ELit (LString "medaka.toml"))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "InsideProject") ((GBool (EVar "isProject"))) (EListLit (EApp (EVar "Unentered") (EVar "full")))) (arm (PCon "OutsideProjects") ((GBool (EVar "isProject"))) (EApp (EApp (EApp (EVar "walkDir") (EVar "InsideProject")) (EVar "above")) (EVar "full"))) (arm PWild () (EApp (EApp (EApp (EVar "walkDir") (EVar "reach")) (EVar "above")) (EVar "full"))))))) (arm (PCon "Err" PWild) () (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EListLit (EApp (EVar "Source") (EVar "full"))) (EListLit)))))))
(DTypeSig false "filterNonDot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "filterNonDot" ((PList)) (EListLit))
(DFunDef false "filterNonDot" ((PCons (PVar "n") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "n")) (EApp (EVar "filterNonDot") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "n") (EApp (EVar "filterNonDot") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "pathFailure" false))))
(DUse false (UseGroup ("support" "util") ((mem "endsWith" false) (mem "sortUniqS" false) (mem "startsWith" false))))
(DTypeSig true "lintTargetExists" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "lintTargetExists" ((PVar "t")) (EMatch (EApp (EVar "listDir") (EVar "t")) (arm (PCon "Ok" PWild) () (EVar "True")) (arm (PCon "Err" PWild) () (EApp (EVar "fileExists") (EVar "t")))))
(DTypeSig true "expandLintTarget" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "expandLintTarget" ((PVar "target")) (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Ok" PWild) () (EApp (EVar "collectMdkFiles") (EVar "target"))) (arm (PCon "Err" PWild) () (EListLit (EVar "target")))))
(DTypeSig true "lintPathJoin" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "lintPathJoin" ((PVar "dir") (PVar "name")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "/"))) (EVar "dir")) (EBinOp "++" (EVar "dir") (EVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DData Private "Reach" () ((variant "EveryDirectory" (ConPos)) (variant "OutsideProjects" (ConPos)) (variant "InsideProject" (ConPos))) ())
(DData Private "Walked" () ((variant "Source" (ConPos (TyCon "String"))) (variant "Unentered" (ConPos (TyCon "String")))) ())
(DTypeSig true "collectMdkFiles" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "collectMdkFiles" ((PVar "dir")) (EApp (EVar "fst") (EApp (EVar "splitWalked") (EApp (EApp (EVar "walkFrom") (EVar "EveryDirectory")) (EVar "dir")))))
(DTypeSig true "expandTestTarget" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyEffect ("IO") None (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "expandTestTarget" ((PVar "inProject") (PVar "target")) (EMatch (EApp (EVar "listDir") (EVar "target")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "reach") (EIf (EVar "inProject") (EVar "InsideProject") (EVar "OutsideProjects"))) (DoExpr (EApp (EVar "splitWalked") (EApp (EApp (EVar "walkFrom") (EVar "reach")) (EVar "target")))))) (arm (PCon "Err" PWild) () (ETuple (EListLit (EVar "target")) (EListLit)))))
(DTypeSig false "splitWalked" (TyFun (TyApp (TyCon "List") (TyCon "Walked")) (TyTuple (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "splitWalked" ((PVar "walked")) (EBlock (DoLet false true (PVar "source") (ELam ((PVar "w")) (EMatch (EVar "w") (arm (PCon "Source" (PVar "file")) () (EApp (EVar "Some") (EVar "file"))) (arm (PCon "Unentered" PWild) () (EVar "None"))))) (DoLet false true (PVar "unentered") (ELam ((PVar "w")) (EMatch (EVar "w") (arm (PCon "Source" PWild) () (EVar "None")) (arm (PCon "Unentered" (PVar "dir")) () (EApp (EVar "Some") (EVar "dir")))))) (DoExpr (ETuple (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "filterMap") (EVar "source")) (EVar "walked"))) (EApp (EVar "sortUniqS") (EApp (EApp (EMethodRef "filterMap") (EVar "unentered")) (EVar "walked")))))))
(DTypeSig false "walkFrom" (TyFun (TyCon "Reach") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Walked"))))))
(DFunDef false "walkFrom" ((PVar "reach") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" (PVar "msg")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EApp (EApp (EVar "pathFailure") (ELit (LString "medaka lint: cannot list directory"))) (EVar "dir")) (EVar "msg")))) (DoExpr (EListLit)))) (arm (PCon "Ok" PWild) () (EApp (EApp (EApp (EVar "walkDir") (EVar "reach")) (EListLit)) (EVar "dir")))))
(DTypeSig false "walkDir" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Walked")))))))
(DFunDef false "walkDir" ((PVar "reach") (PVar "inside") (PVar "dir")) (EMatch (EApp (EVar "listDir") (EVar "dir")) (arm (PCon "Err" PWild) () (EListLit)) (arm (PCon "Ok" (PVar "entries")) () (EBlock (DoLet false false (PVar "names") (EApp (EVar "filterNonDot") (EVar "entries"))) (DoExpr (EMatch (EApp (EVar "canonicalizePath") (EVar "dir")) (arm (PCon "Ok" (PVar "real")) () (EIf (EApp (EApp (EDictApp "elem") (EVar "real")) (EVar "inside")) (EListLit) (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "walkEntry") (EVar "reach")) (EBinOp "::" (EVar "real") (EVar "inside"))) (EVar "dir"))) (EVar "names")))) (arm (PCon "Err" PWild) () (EApp (EApp (EDictApp "flatMap") (EApp (EApp (EApp (EVar "walkEntry") (EVar "reach")) (EVar "inside")) (EVar "dir"))) (EVar "names")))))))))
(DTypeSig false "walkEntry" (TyFun (TyCon "Reach") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "Walked"))))))))
(DFunDef false "walkEntry" ((PVar "reach") (PVar "above") (PVar "dir") (PVar "name")) (EBlock (DoLet false false (PVar "full") (EApp (EApp (EVar "lintPathJoin") (EVar "dir")) (EVar "name"))) (DoExpr (EMatch (EApp (EVar "listDir") (EVar "full")) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "isProject") (EApp (EVar "fileExists") (EApp (EApp (EVar "lintPathJoin") (EVar "full")) (ELit (LString "medaka.toml"))))) (DoExpr (EMatch (EVar "reach") (arm (PCon "InsideProject") ((GBool (EVar "isProject"))) (EListLit (EApp (EVar "Unentered") (EVar "full")))) (arm (PCon "OutsideProjects") ((GBool (EVar "isProject"))) (EApp (EApp (EApp (EVar "walkDir") (EVar "InsideProject")) (EVar "above")) (EVar "full"))) (arm PWild () (EApp (EApp (EApp (EVar "walkDir") (EVar "reach")) (EVar "above")) (EVar "full"))))))) (arm (PCon "Err" PWild) () (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "name")) (EListLit (EApp (EVar "Source") (EVar "full"))) (EListLit)))))))
(DTypeSig false "filterNonDot" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "filterNonDot" ((PList)) (EListLit))
(DFunDef false "filterNonDot" ((PCons (PVar "n") (PVar "rest"))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "."))) (EVar "n")) (EApp (EVar "filterNonDot") (EVar "rest")) (EIf (EVar "otherwise") (EBinOp "::" (EVar "n") (EApp (EVar "filterNonDot") (EVar "rest"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
