# META
source_lines=212
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/repo_listing.mdk — what git holds under a directory, whichever repository
-- holds it.
--
-- One rule says which repositories are asked: the one the directory is in, and each one
-- that stands below it, which another records as its own and which is checked out, or
-- which is nested and neither tracked nor ignored, however deep one is inside the next.
-- git names a repository inside another as one entry and lists nothing of it, so a
-- question put to the outer one alone is not answered for the files of the inner.  Every
-- search of the change check for files, manifests or links reads one `Listing`.

import list.{partition}
import string.{any as anyChar, contains, split, splitOnce, stripSuffix, trim}
import support.util.{gitAsksOnly}

-- The paths are named from the directory asked about.  [lsRepos] are the repositories
-- with the paths each holds under the directory, tracked or neither tracked nor ignored,
-- without the repositories inside it; the first is the one the directory is in.
-- [lsOthers] are the paths that one does not track, a nested repository among them.
-- [lsLinks] are the paths a repository tracks as links, and [lsAbsent] the submodules
-- that are not checked out.
public export data Listing = Listing {
  lsRepos : List (String, List String),
  lsOthers : List String,
  lsLinks : List String,
  lsSubmodules : List String,
  lsAbsent : List String,
}

-- An entry of `git ls-files --stage --others`: the mode and the path of one that is
-- tracked, or the path of one that is not.
data Entry = Tracked String String | Other String

entryOf : String -> Entry
entryOf entry = match splitOnce "\t" entry
  Some (about, path) => match split " " about
    [mode, hash, _] if stringLength mode == 6 && stringLength hash >= 40 =>
      Tracked mode path
    _ => Other entry
  None => Other entry

-- The mode of a link in git's index, and of a submodule.
export
linkMode : String
linkMode = "120000"

export
gitlinkMode : String
gitlinkMode = "160000"

export
listingOf : String -> <IO> Result String Listing
listingOf dir = do
  entries <- gitNames dir [
    "ls-files", "--stage", "--others", "--exclude-standard", "-z"
  ]
  let at = namedFrom dir
  let (tracked, others) =
    partition
      (entry => match entry
        Tracked _ _ => True
        Other _ => False)
      (map entryOf entries)
  let ofMode wanted =
    filterMap
      (entry => match entry
        Tracked mode path if mode == wanted => Some (at path)
        _ => None)
      tracked
  let submodules = ofMode gitlinkMode
  -- git writes a `/` after a nested repository it does not track.
  let nested =
    filterMap
      (entry => match entry
        Other path => map at (stripSuffix "/" path)
        _ => None)
      others
  let names =
    filterMap
      (entry => match entry
        Tracked mode path if mode /= gitlinkMode => Some (at path)
        Other path if isNone (stripSuffix "/" path) => Some (at path)
        _ => None)
      (tracked ++ others)
  let (here, absent) = partition isRepository submodules
  inner <- traverse listingOf (here ++ filter isRepository nested)
  Ok Listing {
    lsRepos = (dir, names) :: flatMap (l => l.lsRepos) inner,
    lsOthers =
      filterMap
        (entry => match entry
          Other path => Some (at (optionOr path (stripSuffix "/" path)))
          _ => None)
        others,
    lsLinks = ofMode linkMode ++ flatMap (l => l.lsLinks) inner,
    lsSubmodules = submodules ++ flatMap (l => l.lsSubmodules) inner,
    lsAbsent = absent ++ flatMap (l => l.lsAbsent) inner,
  }

-- Every path of [listing], of all its repositories.
export
listedPaths : Listing -> List String
listedPaths listing = flatMap snd listing.lsRepos

-- The manifests git ignores by their own name, in every repository of
-- [listing].  A directory git ignores is listed as itself and not entered, so
-- a manifest inside one is not among them.
export
ignoredManifests : Listing -> <IO> Result String (List String)
ignoredManifests listing = map (flatMap identity) (traverse ignoredIn listing.lsRepos)
  where
    ignoredIn (repo, _) =
      map
        (map (namedFrom repo))
        (gitNames repo [
          "ls-files", "--others", "--ignored", "--exclude-standard",
          "--directory", "-z", "--", "medaka.toml", "*/medaka.toml"
        ])

-- [name], a path from [dir], as a path from where [dir] is named from.
export
namedFrom : String -> String -> String
namedFrom dir name = if dir == "." then name else "\{dir}/\{name}"

export
isDirectory : String -> <IO> Bool
isDirectory path = isOk (listDir path)

export
isLink : String -> <IO> Bool
isLink path = isSymlink path == Ok True

-- Whether [path] is a git repository of its own: a directory, not a link, that
-- holds a `.git`.
export
isRepository : String -> <IO> Bool
isRepository path =
  isDirectory path
    && not (isLink path)
    && (fileExists "\{path}/.git" || isDirectory "\{path}/.git")

-- ── asking git ──────────────────────────────────────────────────────────────

-- The names git prints for [args], run in [dir].
export
gitNames : String -> List String -> <IO> Result String (List String)
gitNames dir args = match gitRun dir args
  Ok (0, out, _) => Ok (namesIn out)
  Ok (_, _, err) if contains "ot a git repository" err => Err notInRepository
  Ok (_, _, err) =>
    Err "git could not say which files changed (\{firstLine err})"
  Err why => Err "git could not be run (\{why})"

-- Why git names nothing for a directory no repository holds.
export
notInRepository : String
notInRepository = "the working directory is not in a git repository"

-- Those of the absolute paths [paths], each in the repository at [repo] and in
-- none inside it, that git ignores, and those it cannot say that of.  git prints
-- a path with a quote, a backslash or a control character in another spelling, so
-- such a path is asked alone and the exit status read, as each is when one of
-- them has git refuse them all.
export
ignoredAmong : String -> List String -> <IO> List String
ignoredAmong repo paths =
  let (respelled, plain) = partition isRespelled paths
  let isAloneIgnored path = ignoredBy repo [path] /= Ok ""
  let printed =
    if isEmpty plain then
      []
    else match ignoredBy repo plain
      Ok said => filter (/= "") (split "\n" said)
      Err _ => filter isAloneIgnored plain
  printed ++ filter isAloneIgnored respelled

ignoredBy : String -> List String -> <IO> Result String String
ignoredBy repo paths =
  let asked = ["-c", "core.quotePath=false", "check-ignore", "--"] ++ paths
  match gitRun repo asked
    Ok (0, out, _) => Ok out
    Ok (1, _, _) => Ok ""
    Ok (_, _, err) =>
      Err "git could not say which files it ignores (\{firstLine err})"
    Err why => Err "git could not be run (\{why})"

isRespelled : String -> Bool
isRespelled = anyChar (c => c == '"' || c == '\\' || c < ' ' || c == '\u{7f}')

-- What `git rev-parse` prints for [what] in [dir].
export
gitSays : String -> String -> <IO> Option String
gitSays dir what = match gitRun dir ["rev-parse", what]
  Ok (0, said, _) => Some (trim said)
  _ => None

gitRun : String -> List String -> <IO> Result String (Int, String, String)
gitRun dir args =
  runCommand "git" (gitAsksOnly ++ asWritten ++ ["-C", dir] ++ args)

namesIn : String -> List String
namesIn out = filter (/= "") (split "\0" out)

-- A user's settings that change which names git prints, set as the calls
-- here read them: `diff.relative` leaves out the paths outside the directory
-- git is run in, and names the others from it.
asWritten : List String
asWritten = ["-c", "diff.relative=false"]

firstLine : String -> String
firstLine text = match split "\n" (trim text)
  first :: _ => first
  [] => ""
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("string") ((mem "any" false "anyChar") (mem "contains" false) (mem "split" false) (mem "splitOnce" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false))))
(DData Public "Listing" () ((variant "Listing" (ConNamed (field "lsRepos" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "lsOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "lsLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "lsSubmodules" (TyApp (TyCon "List") (TyCon "String"))) (field "lsAbsent" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "Entry" () ((variant "Tracked" (ConPos (TyCon "String") (TyCon "String"))) (variant "Other" (ConPos (TyCon "String")))) ())
(DTypeSig false "entryOf" (TyFun (TyCon "String") (TyCon "Entry")))
(DFunDef false "entryOf" ((PVar "entry")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "entry")) (arm (PCon "Some" (PTuple (PVar "about") (PVar "path"))) () (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "about")) (arm (PList (PVar "mode") (PVar "hash") PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "mode")) (ELit (LInt 6))) (EBinOp ">=" (EApp (EVar "stringLength") (EVar "hash")) (ELit (LInt 40)))))) (EApp (EApp (EVar "Tracked") (EVar "mode")) (EVar "path"))) (arm PWild () (EApp (EVar "Other") (EVar "entry"))))) (arm (PCon "None") () (EApp (EVar "Other") (EVar "entry")))))
(DTypeSig true "linkMode" (TyCon "String"))
(DFunDef false "linkMode" () (ELit (LString "120000")))
(DTypeSig true "gitlinkMode" (TyCon "String"))
(DFunDef false "gitlinkMode" () (ELit (LString "160000")))
(DTypeSig true "listingOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Listing")))))
(DFunDef false "listingOf" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--stage")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))) (ELam ((PVar "entries")) (ELet false (PVar "at") (EApp (EVar "namedFrom") (EVar "dir")) (ELet false (PTuple (PVar "tracked") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" PWild PWild) () (EVar "True")) (arm (PCon "Other" PWild) () (EVar "False"))))) (EApp (EApp (EVar "map") (EVar "entryOf")) (EVar "entries"))) (ELet false (PVar "ofMode") (ELam ((PVar "wanted")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" (PVar "mode") (PVar "path")) ((GBool (EBinOp "==" (EVar "mode") (EVar "wanted")))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "tracked"))) (ELet false (PVar "submodules") (EApp (EVar "ofMode") (EVar "gitlinkMode")) (ELet false (PVar "nested") (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Other" (PVar "path")) () (EApp (EApp (EVar "map") (EVar "at")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "others")) (ELet false (PVar "names") (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" (PVar "mode") (PVar "path")) ((GBool (EBinOp "/=" (EVar "mode") (EVar "gitlinkMode")))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm (PCon "Other" (PVar "path")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path"))))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EBinOp "++" (EVar "tracked") (EVar "others"))) (ELet false (PTuple (PVar "here") (PVar "absent")) (EApp (EApp (EVar "partition") (EVar "isRepository")) (EVar "submodules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "listingOf")) (EBinOp "++" (EVar "here") (EApp (EApp (EVar "filter") (EVar "isRepository")) (EVar "nested"))))) (ELam ((PVar "inner")) (EApp (EVar "Ok") (ERecordCreate "Listing" ((fa "lsRepos" (EBinOp "::" (ETuple (EVar "dir") (EVar "names")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsRepos"))) (EVar "inner")))) (fa "lsOthers" (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Other" (PVar "path")) () (EApp (EVar "Some") (EApp (EVar "at") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")))))) (arm PWild () (EVar "None"))))) (EVar "others"))) (fa "lsLinks" (EBinOp "++" (EApp (EVar "ofMode") (EVar "linkMode")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsLinks"))) (EVar "inner")))) (fa "lsSubmodules" (EBinOp "++" (EVar "submodules") (EApp (EApp (EVar "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsSubmodules"))) (EVar "inner")))) (fa "lsAbsent" (EBinOp "++" (EVar "absent") (EApp (EApp (EVar "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsAbsent"))) (EVar "inner")))))))))))))))))))
(DTypeSig true "listedPaths" (TyFun (TyCon "Listing") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "listedPaths" ((PVar "listing")) (EApp (EApp (EVar "flatMap") (EVar "snd")) (EFieldAccess (EVar "listing") "lsRepos")))
(DTypeSig true "ignoredManifests" (TyFun (TyCon "Listing") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ignoredManifests" ((PVar "listing")) (ELetGroup ((lgb "ignoredIn" (clause ((PTuple (PVar "repo") PWild)) (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "namedFrom") (EVar "repo")))) (EApp (EApp (EVar "gitNames") (EVar "repo")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "--directory")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml")))))))) (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (EVar "identity"))) (EApp (EApp (EVar "traverse") (EVar "ignoredIn")) (EFieldAccess (EVar "listing") "lsRepos")))))
(DTypeSig true "namedFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namedFrom" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig true "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "path"))))
(DTypeSig true "isLink" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLink" ((PVar "path")) (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))))
(DTypeSig true "isRepository" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRepository" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EBinOp "||" (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git")))) (EApp (EVar "isDirectory") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git")))))))
(DTypeSig true "gitNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitNames" ((PVar "dir") (PVar "args")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "dir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EVar "namesIn") (EVar "out")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "ot a git repository"))) (EVar "err")))) (EApp (EVar "Err") (EVar "notInRepository"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files changed (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))
(DTypeSig true "notInRepository" (TyCon "String"))
(DFunDef false "notInRepository" () (ELit (LString "the working directory is not in a git repository")))
(DTypeSig true "ignoredAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ignoredAmong" ((PVar "repo") (PVar "paths")) (EBlock (DoLet false false (PTuple (PVar "respelled") (PVar "plain")) (EApp (EApp (EVar "partition") (EVar "isRespelled")) (EVar "paths"))) (DoLet false true (PVar "isAloneIgnored") (ELam ((PVar "path")) (EBinOp "/=" (EApp (EApp (EVar "ignoredBy") (EVar "repo")) (EListLit (EVar "path"))) (EApp (EVar "Ok") (ELit (LString "")))))) (DoLet false false (PVar "printed") (EIf (EApp (EVar "isEmpty") (EVar "plain")) (EListLit) (EMatch (EApp (EApp (EVar "ignoredBy") (EVar "repo")) (EVar "plain")) (arm (PCon "Ok" (PVar "said")) () (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "said")))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "filter") (EVar "isAloneIgnored")) (EVar "plain")))))) (DoExpr (EBinOp "++" (EVar "printed") (EApp (EApp (EVar "filter") (EVar "isAloneIgnored")) (EVar "respelled"))))))
(DTypeSig false "ignoredBy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ignoredBy" ((PVar "repo") (PVar "paths")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "core.quotePath=false")) (ELit (LString "check-ignore")) (ELit (LString "--"))) (EVar "paths"))) (DoExpr (EMatch (EApp (EApp (EVar "gitRun") (EVar "repo")) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Ok" (PTuple (PLit (LInt 1)) PWild PWild)) () (EApp (EVar "Ok") (ELit (LString "")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files it ignores (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))))
(DTypeSig false "isRespelled" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRespelled" () (EApp (EVar "anyChar") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "\\")))) (EBinOp "<" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "c") (ELit (LChar "")))))))
(DTypeSig true "gitSays" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "gitSays" ((PVar "dir") (PVar "what")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (EVar "what"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "said") PWild)) () (EApp (EVar "Some") (EApp (EVar "trim") (EVar "said")))) (arm PWild () (EVar "None"))))
(DTypeSig false "gitRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "gitRun" ((PVar "dir") (PVar "args")) (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EVar "asWritten")) (EListLit (ELit (LString "-C")) (EVar "dir"))) (EVar "args"))))
(DTypeSig false "namesIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesIn" ((PVar "out")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))
(DTypeSig false "asWritten" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "asWritten" () (EListLit (ELit (LString "-c")) (ELit (LString "diff.relative=false"))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "trim") (EVar "text"))) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("string") ((mem "any" false "anyChar") (mem "contains" false) (mem "split" false) (mem "splitOnce" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false))))
(DData Public "Listing" () ((variant "Listing" (ConNamed (field "lsRepos" (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))) (field "lsOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "lsLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "lsSubmodules" (TyApp (TyCon "List") (TyCon "String"))) (field "lsAbsent" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "Entry" () ((variant "Tracked" (ConPos (TyCon "String") (TyCon "String"))) (variant "Other" (ConPos (TyCon "String")))) ())
(DTypeSig false "entryOf" (TyFun (TyCon "String") (TyCon "Entry")))
(DFunDef false "entryOf" ((PVar "entry")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "entry")) (arm (PCon "Some" (PTuple (PVar "about") (PVar "path"))) () (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "about")) (arm (PList (PVar "mode") (PVar "hash") PWild) ((GBool (EBinOp "&&" (EBinOp "==" (EApp (EVar "stringLength") (EVar "mode")) (ELit (LInt 6))) (EBinOp ">=" (EApp (EVar "stringLength") (EMethodRef "hash")) (ELit (LInt 40)))))) (EApp (EApp (EVar "Tracked") (EVar "mode")) (EVar "path"))) (arm PWild () (EApp (EVar "Other") (EVar "entry"))))) (arm (PCon "None") () (EApp (EVar "Other") (EVar "entry")))))
(DTypeSig true "linkMode" (TyCon "String"))
(DFunDef false "linkMode" () (ELit (LString "120000")))
(DTypeSig true "gitlinkMode" (TyCon "String"))
(DFunDef false "gitlinkMode" () (ELit (LString "160000")))
(DTypeSig true "listingOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Listing")))))
(DFunDef false "listingOf" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--stage")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))) (ELam ((PVar "entries")) (ELet false (PVar "at") (EApp (EVar "namedFrom") (EVar "dir")) (ELet false (PTuple (PVar "tracked") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" PWild PWild) () (EVar "True")) (arm (PCon "Other" PWild) () (EVar "False"))))) (EApp (EApp (EMethodRef "map") (EVar "entryOf")) (EVar "entries"))) (ELet false (PVar "ofMode") (ELam ((PVar "wanted")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" (PVar "mode") (PVar "path")) ((GBool (EBinOp "==" (EVar "mode") (EVar "wanted")))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "tracked"))) (ELet false (PVar "submodules") (EApp (EVar "ofMode") (EVar "gitlinkMode")) (ELet false (PVar "nested") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Other" (PVar "path")) () (EApp (EApp (EMethodRef "map") (EVar "at")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "others")) (ELet false (PVar "names") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" (PVar "mode") (PVar "path")) ((GBool (EBinOp "/=" (EVar "mode") (EVar "gitlinkMode")))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm (PCon "Other" (PVar "path")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path"))))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EBinOp "++" (EVar "tracked") (EVar "others"))) (ELet false (PTuple (PVar "here") (PVar "absent")) (EApp (EApp (EVar "partition") (EVar "isRepository")) (EVar "submodules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "listingOf")) (EBinOp "++" (EVar "here") (EApp (EApp (EMethodRef "filter") (EVar "isRepository")) (EVar "nested"))))) (ELam ((PVar "inner")) (EApp (EVar "Ok") (ERecordCreate "Listing" ((fa "lsRepos" (EBinOp "::" (ETuple (EVar "dir") (EVar "names")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsRepos"))) (EVar "inner")))) (fa "lsOthers" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Other" (PVar "path")) () (EApp (EVar "Some") (EApp (EVar "at") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")))))) (arm PWild () (EVar "None"))))) (EVar "others"))) (fa "lsLinks" (EBinOp "++" (EApp (EVar "ofMode") (EVar "linkMode")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsLinks"))) (EVar "inner")))) (fa "lsSubmodules" (EBinOp "++" (EVar "submodules") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsSubmodules"))) (EVar "inner")))) (fa "lsAbsent" (EBinOp "++" (EVar "absent") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsAbsent"))) (EVar "inner")))))))))))))))))))
(DTypeSig true "listedPaths" (TyFun (TyCon "Listing") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "listedPaths" ((PVar "listing")) (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EFieldAccess (EVar "listing") "lsRepos")))
(DTypeSig true "ignoredManifests" (TyFun (TyCon "Listing") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ignoredManifests" ((PVar "listing")) (ELetGroup ((lgb "ignoredIn" (clause ((PTuple (PVar "repo") PWild)) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "namedFrom") (EVar "repo")))) (EApp (EApp (EVar "gitNames") (EVar "repo")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "--directory")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml")))))))) (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (EVar "identity"))) (EApp (EApp (EMethodRef "traverse") (EVar "ignoredIn")) (EFieldAccess (EVar "listing") "lsRepos")))))
(DTypeSig true "namedFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namedFrom" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig true "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "path"))))
(DTypeSig true "isLink" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLink" ((PVar "path")) (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))))
(DTypeSig true "isRepository" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRepository" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EBinOp "||" (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git")))) (EApp (EVar "isDirectory") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git")))))))
(DTypeSig true "gitNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitNames" ((PVar "dir") (PVar "args")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "dir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EVar "namesIn") (EVar "out")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "ot a git repository"))) (EVar "err")))) (EApp (EVar "Err") (EVar "notInRepository"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files changed (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))
(DTypeSig true "notInRepository" (TyCon "String"))
(DFunDef false "notInRepository" () (ELit (LString "the working directory is not in a git repository")))
(DTypeSig true "ignoredAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ignoredAmong" ((PVar "repo") (PVar "paths")) (EBlock (DoLet false false (PTuple (PVar "respelled") (PVar "plain")) (EApp (EApp (EVar "partition") (EVar "isRespelled")) (EVar "paths"))) (DoLet false true (PVar "isAloneIgnored") (ELam ((PVar "path")) (EBinOp "/=" (EApp (EApp (EVar "ignoredBy") (EVar "repo")) (EListLit (EVar "path"))) (EApp (EVar "Ok") (ELit (LString "")))))) (DoLet false false (PVar "printed") (EIf (EApp (EMethodRef "isEmpty") (EVar "plain")) (EListLit) (EMatch (EApp (EApp (EVar "ignoredBy") (EVar "repo")) (EVar "plain")) (arm (PCon "Ok" (PVar "said")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "said")))) (arm (PCon "Err" PWild) () (EApp (EApp (EMethodRef "filter") (EVar "isAloneIgnored")) (EVar "plain")))))) (DoExpr (EBinOp "++" (EVar "printed") (EApp (EApp (EMethodRef "filter") (EVar "isAloneIgnored")) (EVar "respelled"))))))
(DTypeSig false "ignoredBy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ignoredBy" ((PVar "repo") (PVar "paths")) (EBlock (DoLet false false (PVar "asked") (EBinOp "++" (EListLit (ELit (LString "-c")) (ELit (LString "core.quotePath=false")) (ELit (LString "check-ignore")) (ELit (LString "--"))) (EVar "paths"))) (DoExpr (EMatch (EApp (EApp (EVar "gitRun") (EVar "repo")) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Ok" (PTuple (PLit (LInt 1)) PWild PWild)) () (EApp (EVar "Ok") (ELit (LString "")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files it ignores (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))))
(DTypeSig false "isRespelled" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRespelled" () (EApp (EVar "anyChar") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "\\")))) (EBinOp "<" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "c") (ELit (LChar "")))))))
(DTypeSig true "gitSays" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "gitSays" ((PVar "dir") (PVar "what")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (EVar "what"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "said") PWild)) () (EApp (EVar "Some") (EApp (EVar "trim") (EVar "said")))) (arm PWild () (EVar "None"))))
(DTypeSig false "gitRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "gitRun" ((PVar "dir") (PVar "args")) (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EVar "asWritten")) (EListLit (ELit (LString "-C")) (EVar "dir"))) (EVar "args"))))
(DTypeSig false "namesIn" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "namesIn" ((PVar "out")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))
(DTypeSig false "asWritten" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "asWritten" () (EListLit (ELit (LString "-c")) (ELit (LString "diff.relative=false"))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "trim") (EVar "text"))) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
