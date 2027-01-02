# META
source_lines=513
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/repo_listing.mdk — what git holds under a directory and what of it
-- differs from a commit, whichever repository holds it.
--
-- One rule says which repositories are asked: the one the directory is in, and each one
-- that stands below it, which another records as its own and which is checked out, or
-- which is nested and neither tracked nor ignored, however deep one is inside the next.
-- git names a repository inside another as one entry and lists nothing of it, so a
-- question put to the outer one alone is not answered for the files of the inner.  Every
-- search of the change check for files, manifests or links reads one `Listing`.
--
-- Every `git` command of the change check is started by `gitRun`, which fixes what of a
-- user's or a repository's configuration, and of the environment, changes an answer.
-- Whether an inner repository differs is never read from the outer one's answer, since
-- git takes that from settings of the repositories between them.

import hash_map as H
import list.{partition}
import string.{
  any as anyChar, contains, split, splitOnce, stripPrefix, stripSuffix, trim
}
import support.path.{dirOf}
import support.util.{gitAsksOnly}

-- A repository with the paths it holds under the directory asked about.  [rpPaths] are
-- those it tracks, without the repositories inside it, and those of [rpOthers] that are
-- none.  [rpOthers] are the paths it neither tracks nor ignores, a nested repository
-- among them, and [rpSubmodules] the repositories it records as its own.
public export data Repo = Repo {
  rpAt : String,
  rpPaths : List String,
  rpOthers : List String,
  rpSubmodules : List String,
}

-- The paths are named from the directory asked about.  [lsRepos] are the repositories,
-- the one the directory is in first and each before those inside it.  [lsLinks] are the
-- paths a repository tracks as links, [lsAbsent] the submodules that are not checked
-- out, and [lsUncompared] the paths that are there and that git is told not to compare
-- with what it holds (`--assume-unchanged`, `--skip-worktree`, `core.ignoreStat`).
public export data Listing = Listing {
  lsRepos : List Repo,
  lsLinks : List String,
  lsAbsent : List String,
  lsUncompared : List String,
}

-- An entry of `git ls-files -v --stage --others`: the tag, the mode and the path of one
-- that is tracked, or the path of one that is not.
data Entry = Tracked String String String | Other String

entryOf : String -> Option Entry
entryOf entry = do
  (tag, rest) <- splitOnce " " entry
  if tag == "?" then
    Some (Other rest)
  else do
    (about, path) <- splitOnce "\t" rest
    (mode, _) <- splitOnce " " about
    Some (Tracked tag mode path)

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
  names <- gitNames dir [
    "ls-files", "-v", "--stage", "--others", "--exclude-standard", "-z"
  ]
  let at = namedFrom dir
  let (tracked, others) =
    partition
      (entry => match entry
        Tracked _ _ _ => True
        Other _ => False)
      (filterMap entryOf names)
  let ofMode wanted =
    filterMap
      (entry => match entry
        Tracked _ mode path if mode == wanted => Some (at path)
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
  let paths =
    filterMap
      (entry => match entry
        Tracked _ mode path if mode /= gitlinkMode => Some (at path)
        Other path if isNone (stripSuffix "/" path) => Some (at path)
        _ => None)
      (tracked ++ others)
  let uncompared =
    filterMap
      (entry => match entry
        Tracked tag _ path if tag == "S" || anyChar isAsciiLower tag =>
          Some (at path)
        _ => None)
      tracked
  let (here, absent) = partition isRepository submodules
  inner <- traverse listingOf (here ++ filter isRepository nested)
  let repo = Repo {
    rpAt = dir,
    rpPaths = paths,
    rpOthers =
      filterMap
        (entry => match entry
          Other path => Some (at (optionOr path (stripSuffix "/" path)))
          _ => None)
        others,
    rpSubmodules = submodules,
  }
  Ok Listing {
    lsRepos = repo :: flatMap (l => l.lsRepos) inner,
    lsLinks = ofMode linkMode ++ flatMap (l => l.lsLinks) inner,
    lsAbsent = absent ++ flatMap (l => l.lsAbsent) inner,
    lsUncompared =
      filter pathEntryExists uncompared ++ flatMap (l => l.lsUncompared) inner,
  }

isAsciiLower : Char -> Bool
isAsciiLower c = c >= 'a' && c <= 'z'

-- [listing], of the directory [above], as the listing of [dir]: the paths under
-- the directory [here] of it, each named from [dir], which is [here] as the caller writes it.
export
listingBelow : String -> String -> String -> Listing -> Listing
listingBelow above here dir listing =
  if here == above && dir == above then
    listing
  else
    let below = filterMap (nameBelow here dir)
    let repoBelow repo = { repo |
      rpAt = optionOr dir (nameBelow here dir repo.rpAt),
      rpPaths = below repo.rpPaths,
      rpOthers = below repo.rpOthers,
      rpSubmodules = below repo.rpSubmodules,
    }
    Listing {
      lsRepos =
        map
          repoBelow
          (filter
            (repo => repo.rpAt == above || isUnder here repo.rpAt)
            listing.lsRepos),
      lsLinks = below listing.lsLinks,
      lsAbsent = below listing.lsAbsent,
      lsUncompared = below listing.lsUncompared,
    }

-- The absolute path [path] as a path from [dir], which is the directory [here], or
-- None when it is not under it.
export
nameBelow : String -> String -> String -> Option String
nameBelow here dir path = map (namedFrom dir) (stripPrefix "\{here}/" path)

-- Every path of [listing], of all its repositories.
export
listedPaths : Listing -> List String
listedPaths listing = flatMap (repo => repo.rpPaths) listing.lsRepos

-- The manifests git ignores by their own name, in every repository of
-- [listing].  A directory git ignores is listed as itself and not entered, so
-- a manifest inside one is not among them.
export
ignoredManifests : Listing -> <IO> Result String (List String)
ignoredManifests listing = map (flatMap identity) (traverse ignoredIn listing.lsRepos)
  where
    ignoredIn repo =
      map
        (map (namedFrom repo.rpAt))
        (gitNames repo.rpAt [
          "ls-files", "--others", "--ignored", "--exclude-standard",
          "--directory", "-z", "--", "medaka.toml", "*/medaka.toml"
        ])

{- | The directories under [dir] that git ignores whole and that hold nothing a load
   reads: no source, no manifest, and no repository of its own, whose files git does
   not list.  None where git cannot say. -}
export
ignoredWithoutSources : String -> <IO> List String
ignoredWithoutSources dir =
  let ignored more =
    gitNames
      dir
      (["ls-files", "--others", "--ignored", "--exclude-standard", "-z"]
        ++ more)
  match (ignored ["--directory"], ignored [])
    (Ok whole, Ok files) =>
      let held = H.new ()
      let isRead path =
        any (end => isSome (stripSuffix end path)) [".mdk", "medaka.toml", "/"]
      each (path => holdAbove held (dirOf path)) (filter isRead files)
      let isQuiet path = path /= "." && isNone (H.get path held)
      map (namedFrom dir) (filter isQuiet (filterMap (stripSuffix "/") whole))
    _ => []

-- Marks the directory [dir] in [held], and those above it.
holdAbove : H.HashMap String Unit -> String -> Unit
holdAbove held dir =
  if dir /= "." && dir /= "" && isNone (H.get dir held) then
    H.insertInPlace dir () held
    holdAbove held (dirOf dir)

-- ── what differs ────────────────────────────────────────────────────────────

-- A path that differs from a commit, or that no commit holds, and the mode the commit
-- holds it with, if it does.
public export data Difference = Difference {
  diPath : String,
  diWas : Option String,
}

-- The paths of the repository at [repo] that differ from its commit [commit], now and
-- not in the index.  A path that was renamed is two, its old name and its new.  A
-- submodule differs when another commit of it is checked out, and what is edited in it
-- is left to the questions put to it.
differencesIn : String -> String -> <IO> Result String (List Difference)
differencesIn repo commit = map pairs (gitNames repo ["diff", "--raw", "--no-abbrev", "-z", "--no-renames", "--no-ext-diff", "--no-color", "--ignore-submodules=dirty", commit, "--"])
  where
    pairs (about :: path :: rest) =
      Difference { diPath = namedFrom repo path, diWas = modeBefore about }
        :: pairs rest
    pairs _ = []

-- The mode a commit holds a path with, from the line `git diff --raw` prints of it.  A
-- path of a merge left open is written with no mode, and a commit holds it.
modeBefore : String -> Option String
modeBefore about = match split " " about
  [_, _, _, _, "U"] => Some ""
  was :: _ if was /= ":000000" => stripPrefix ":" was
  _ => None

-- What differs from the commit [commit] in the repository [listing] is of, asked from
-- its top directory: the paths it says differ, those it does not track, and each
-- submodule in which, or in a repository inside which, something does.
export
differencesFrom : String -> Listing -> <IO> Result String (List Difference)
differencesFrom commit listing = match listing.lsRepos
  [] => Ok []
  home :: inner => do
    said <- differencesIn home.rpAt commit
    let others =
      map (path => Difference { diPath = path, diWas = None }) home.rpOthers
    let listed = H.fromList (map (d => (d.diPath, ())) said)
    edited <- traverse
      (submodule =>
        if isSome (H.get submodule listed) then
          Ok None
        else do
          differs <- anyEdited
            (filter (repo => isUnder submodule repo.rpAt) inner)
          if differs then
            Ok
              (Some Difference { diPath = submodule, diWas = Some gitlinkMode })
          else
            Ok None)
      home.rpSubmodules
    Ok (said ++ filterMap identity edited ++ others)

-- Whether something in one of [repos] differs from the commit that is checked out in
-- it, the submodules of each being among them.
anyEdited : List Repo -> <IO> Result String Bool
anyEdited [] = Ok False
anyEdited (repo :: rest) =
  if not (isEmpty repo.rpOthers) then
    Ok True
  else do
    last <- baseNamed repo.rpAt None
    found <- differencesIn repo.rpAt last.bsTree
    if isEmpty found then anyEdited rest else Ok True

-- What a change is counted from: [bsTree], the id of a commit or of git's empty tree,
-- and what an answer calls it.  [bsUnborn] is set for the empty tree, which stands for
-- the last commit where there is none.
public export data Base = Base {
  bsTree : String,
  bsName : String,
  bsUnborn : Bool,
} deriving (Eq, Debug)

-- The commit [since] names in the repository of the directory [dir], and the last one
-- when it is None.
export
baseNamed : String -> Option String -> <IO> Result String Base
baseNamed dir since =
  let named = optionOr "HEAD" since
  let ofCommit commit =
    Base { bsTree = commit, bsName = named, bsUnborn = False }
  match map ofCommit (commitNamed dir named)
    Err why if isNone since
      && isUnborn
        dir => match gitLine dir ["hash-object", "-t", "tree", "/dev/null"]
      Some tree =>
        Ok Base { bsTree = tree, bsName = "the empty tree", bsUnborn = True }
      None => Err why
    found => found

-- Whether the branch checked out in [dir] has no commit yet.  A branch whose ref git
-- cannot read fails the first question, so it is not taken for a new one.
isUnborn : String -> <IO> Bool
isUnborn dir =
  isSome (gitLine dir ["symbolic-ref", "--quiet", "HEAD"])
    && isNone (gitLine dir ["rev-parse", "--verify", "--quiet", "HEAD"])

-- Why which files changed is not known, for a command that was given `--since` [since],
-- and what to call instead; [files] is the command with files.
export
changeUnknown : Option String -> String -> String -> String
changeUnknown since files why =
  let other =
    if isSome since then
      "Give `--since` a commit, such as `origin/main`, or name the files"
    else
      "Name the files"
  "\{why}, so which files changed is not known. \{other}: `\{files}`"

-- The commit that [since] names in the repository of the directory [dir].  git reads a
-- range as two commits to compare with each other, which says nothing of the files as
-- they are.
commitNamed : String -> String -> <IO> Result String String
commitNamed dir since =
  if startsDash since || trim since == "" then
    Err "`\{since}` names no commit: give one, such as `HEAD` or `origin/main`"
  else match gitLine dir ["rev-parse", "--verify", since]
    Some named if isNone (stripPrefix "^" named) =>
      optionOr
        (Err "`\{since}` names no commit")
        (map
          Ok
          (gitLine dir [
            "rev-parse",
            "--verify",
            "--quiet",
            "\{named}^{commit}",
          ]))
    _ => Err (notOneCommit since)

startsDash : String -> Bool
startsDash since = isSome (stripPrefix "-" since)

notOneCommit : String -> String
notOneCommit since = match (splitOnce "..." since, splitOnce ".." since)
  (Some (from, to), _) =>
    "`\{since}` is a range and not one commit: for what differs from where the two parted, give the commit that `git merge-base \{orHead from} \{orHead to}` prints"
  (None, Some (from, _)) =>
    "`\{since}` is a range and not one commit: give `\{orHead from}`"
  _ => "`\{since}` names no commit of the repository"

orHead : String -> String
orHead "" = "HEAD"
orHead named = named

-- ── paths ───────────────────────────────────────────────────────────────────

-- [name], a path from [dir], as a path from where [dir] is named from.
export
namedFrom : String -> String -> String
namedFrom dir name = if dir == "." then name else "\{dir}/\{name}"

-- Whether [path] is, or is under, the directory [above].
export
isUnder : String -> String -> Bool
isUnder above path = path == above || isSome (stripPrefix "\{above}/" path)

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
  isDirectory path && not (isLink path) && pathEntryExists "\{path}/.git"

-- ── asking git ──────────────────────────────────────────────────────────────

-- The names git prints for [args], run in [dir].
export
gitNames : String -> List String -> <IO> Result String (List String)
gitNames dir args = match gitRun dir args
  Ok (0, out, _) => Ok (filter (/= "") (split "\0" out))
  Ok (_, _, err) if contains "ot a git repository" err => Err notInRepository
  Ok (_, _, err) =>
    Err "git could not say which files changed (\{firstLine err})"
  Err why => Err "git could not be run (\{why})"

-- Why git names nothing for a directory no repository holds.
export
notInRepository : String
notInRepository = "the working directory is not in a git repository"

-- The top directory of the repository the directory [dir] is in, as the system
-- resolves it.
export
topOf : String -> <IO> Result String String
topOf dir = match gitNames dir ["rev-parse", "--show-toplevel"]
  Ok (said :: _) =>
    let top = withoutNewline said
    Ok (resultOr top (canonicalizePath top))
  Ok [] => Err notInRepository
  Err why => Err why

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
ignoredBy repo paths = match gitRun repo (["check-ignore", "--"] ++ paths)
  Ok (0, out, _) => Ok out
  Ok (1, _, _) => Ok ""
  Ok (_, _, err) =>
    Err "git could not say which files it ignores (\{firstLine err})"
  Err why => Err "git could not be run (\{why})"

isRespelled : String -> Bool
isRespelled = anyChar (c => c == '"' || c == '\\' || c < ' ' || c == '\u{7f}')

-- The line git prints for [args] in [dir], or None when it fails.
export
gitLine : String -> List String -> <IO> Option String
gitLine dir args = match gitRun dir args
  Ok (0, said, _) => Some (withoutNewline said)
  _ => None

-- The name of a directory can end in a space, which is part of it.
withoutNewline : String -> String
withoutNewline said = optionOr said (stripSuffix "\n" said)

gitRun : String -> List String -> <IO> Result String (Int, String, String)
gitRun dir args =
  runCommand
    "env"
    (plainEnvironment
      ++ ["git", "--no-replace-objects"]
      ++ gitAsksOnly
      ++ asWritten
      ++ ["-C", dir]
      ++ args)

-- The variables that name another repository than the directory's own, as a hook is
-- given, or that change what a path given to git matches, are unset.  The messages are
-- git's own words, and a question takes no lock.
plainEnvironment : List String
plainEnvironment =
  flatMap
      (name => ["-u", name])
      [
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_INDEX_FILE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_LITERAL_PATHSPECS",
        "GIT_GLOB_PATHSPECS",
        "GIT_NOGLOB_PATHSPECS",
        "GIT_ICASE_PATHSPECS",
      ]
    ++ ["LC_ALL=C", "GIT_OPTIONAL_LOCKS=0"]

-- The settings that change which paths `diff`, `ls-files`, `check-ignore`, `ls-tree` and
-- `rev-parse` print, how they are written, or whether git answers at all, and that no
-- option of the command sets.  `diff.relative` leaves out the paths outside the
-- directory git is run in, `diff.orderFile` can name a file that is not there, and the
-- last three decide when git compares the texts.
asWritten : List String
asWritten =
  flatMap
    (setting => ["-c", setting])
    [
      "diff.relative=false",
      "diff.orderFile=/dev/null",
      "core.quotePath=false",
      "diff.autoRefreshIndex=true",
      "core.checkStat=default",
      "core.trustctime=true",
    ]

firstLine : String -> String
firstLine text = match split "\n" (trim text)
  first :: _ => first
  [] => ""
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("string") ((mem "any" false "anyChar") (mem "contains" false) (mem "split" false) (mem "splitOnce" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false))))
(DData Public "Repo" () ((variant "Repo" (ConNamed (field "rpAt" (TyCon "String")) (field "rpPaths" (TyApp (TyCon "List") (TyCon "String"))) (field "rpOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "rpSubmodules" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Listing" () ((variant "Listing" (ConNamed (field "lsRepos" (TyApp (TyCon "List") (TyCon "Repo"))) (field "lsLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "lsAbsent" (TyApp (TyCon "List") (TyCon "String"))) (field "lsUncompared" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "Entry" () ((variant "Tracked" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "Other" (ConPos (TyCon "String")))) ())
(DTypeSig false "entryOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Entry"))))
(DFunDef false "entryOf" ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " "))) (EVar "entry"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "tag") (PVar "rest")) () (EIf (EBinOp "==" (EVar "tag") (ELit (LString "?"))) (EApp (EVar "Some") (EApp (EVar "Other") (EVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "about") (PVar "path")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " "))) (EVar "about"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "mode") PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Tracked") (EVar "tag")) (EVar "mode")) (EVar "path")))))))))))))))))
(DTypeSig true "linkMode" (TyCon "String"))
(DFunDef false "linkMode" () (ELit (LString "120000")))
(DTypeSig true "gitlinkMode" (TyCon "String"))
(DFunDef false "gitlinkMode" () (ELit (LString "160000")))
(DTypeSig true "listingOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Listing")))))
(DFunDef false "listingOf" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "-v")) (ELit (LString "--stage")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))) (ELam ((PVar "names")) (ELet false (PVar "at") (EApp (EVar "namedFrom") (EVar "dir")) (ELet false (PTuple (PVar "tracked") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" PWild PWild PWild) () (EVar "True")) (arm (PCon "Other" PWild) () (EVar "False"))))) (EApp (EApp (EVar "filterMap") (EVar "entryOf")) (EVar "names"))) (ELet false (PVar "ofMode") (ELam ((PVar "wanted")) (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" PWild (PVar "mode") (PVar "path")) ((GBool (EBinOp "==" (EVar "mode") (EVar "wanted")))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "tracked"))) (ELet false (PVar "submodules") (EApp (EVar "ofMode") (EVar "gitlinkMode")) (ELet false (PVar "nested") (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Other" (PVar "path")) () (EApp (EApp (EVar "map") (EVar "at")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "others")) (ELet false (PVar "paths") (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" PWild (PVar "mode") (PVar "path")) ((GBool (EBinOp "/=" (EVar "mode") (EVar "gitlinkMode")))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm (PCon "Other" (PVar "path")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path"))))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EBinOp "++" (EVar "tracked") (EVar "others"))) (ELet false (PVar "uncompared") (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" (PVar "tag") PWild (PVar "path")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "S"))) (EApp (EApp (EVar "anyChar") (EVar "isAsciiLower")) (EVar "tag"))))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "tracked")) (ELet false (PTuple (PVar "here") (PVar "absent")) (EApp (EApp (EVar "partition") (EVar "isRepository")) (EVar "submodules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (EVar "listingOf")) (EBinOp "++" (EVar "here") (EApp (EApp (EVar "filter") (EVar "isRepository")) (EVar "nested"))))) (ELam ((PVar "inner")) (ELet false (PVar "repo") (ERecordCreate "Repo" ((fa "rpAt" (EVar "dir")) (fa "rpPaths" (EVar "paths")) (fa "rpOthers" (EApp (EApp (EVar "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Other" (PVar "path")) () (EApp (EVar "Some") (EApp (EVar "at") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")))))) (arm PWild () (EVar "None"))))) (EVar "others"))) (fa "rpSubmodules" (EVar "submodules")))) (EApp (EVar "Ok") (ERecordCreate "Listing" ((fa "lsRepos" (EBinOp "::" (EVar "repo") (EApp (EApp (EVar "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsRepos"))) (EVar "inner")))) (fa "lsLinks" (EBinOp "++" (EApp (EVar "ofMode") (EVar "linkMode")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsLinks"))) (EVar "inner")))) (fa "lsAbsent" (EBinOp "++" (EVar "absent") (EApp (EApp (EVar "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsAbsent"))) (EVar "inner")))) (fa "lsUncompared" (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "pathEntryExists")) (EVar "uncompared")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsUncompared"))) (EVar "inner")))))))))))))))))))))
(DTypeSig false "isAsciiLower" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAsciiLower" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "z")))))
(DTypeSig true "listingBelow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Listing") (TyCon "Listing"))))))
(DFunDef false "listingBelow" ((PVar "above") (PVar "here") (PVar "dir") (PVar "listing")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "here") (EVar "above")) (EBinOp "==" (EVar "dir") (EVar "above"))) (EVar "listing") (EBlock (DoLet false false (PVar "below") (EApp (EVar "filterMap") (EApp (EApp (EVar "nameBelow") (EVar "here")) (EVar "dir")))) (DoLet false true (PVar "repoBelow") (ELam ((PVar "repo")) (ERecordUpdate (EVar "repo") ((fa "rpAt" (EApp (EApp (EVar "optionOr") (EVar "dir")) (EApp (EApp (EApp (EVar "nameBelow") (EVar "here")) (EVar "dir")) (EFieldAccess (EVar "repo") "rpAt")))) (fa "rpPaths" (EApp (EVar "below") (EFieldAccess (EVar "repo") "rpPaths"))) (fa "rpOthers" (EApp (EVar "below") (EFieldAccess (EVar "repo") "rpOthers"))) (fa "rpSubmodules" (EApp (EVar "below") (EFieldAccess (EVar "repo") "rpSubmodules"))))))) (DoExpr (ERecordCreate "Listing" ((fa "lsRepos" (EApp (EApp (EVar "map") (EVar "repoBelow")) (EApp (EApp (EVar "filter") (ELam ((PVar "repo")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "repo") "rpAt") (EVar "above")) (EApp (EApp (EVar "isUnder") (EVar "here")) (EFieldAccess (EVar "repo") "rpAt"))))) (EFieldAccess (EVar "listing") "lsRepos")))) (fa "lsLinks" (EApp (EVar "below") (EFieldAccess (EVar "listing") "lsLinks"))) (fa "lsAbsent" (EApp (EVar "below") (EFieldAccess (EVar "listing") "lsAbsent"))) (fa "lsUncompared" (EApp (EVar "below") (EFieldAccess (EVar "listing") "lsUncompared")))))))))
(DTypeSig true "nameBelow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nameBelow" ((PVar "here") (PVar "dir") (PVar "path")) (EApp (EApp (EVar "map") (EApp (EVar "namedFrom") (EVar "dir"))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig true "listedPaths" (TyFun (TyCon "Listing") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "listedPaths" ((PVar "listing")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "repo")) (EFieldAccess (EVar "repo") "rpPaths"))) (EFieldAccess (EVar "listing") "lsRepos")))
(DTypeSig true "ignoredManifests" (TyFun (TyCon "Listing") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ignoredManifests" ((PVar "listing")) (ELetGroup ((lgb "ignoredIn" (clause ((PVar "repo")) (EApp (EApp (EVar "map") (EApp (EVar "map") (EApp (EVar "namedFrom") (EFieldAccess (EVar "repo") "rpAt")))) (EApp (EApp (EVar "gitNames") (EFieldAccess (EVar "repo") "rpAt")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "--directory")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml")))))))) (EApp (EApp (EVar "map") (EApp (EVar "flatMap") (EVar "identity"))) (EApp (EApp (EVar "traverse") (EVar "ignoredIn")) (EFieldAccess (EVar "listing") "lsRepos")))))
(DTypeSig true "ignoredWithoutSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ignoredWithoutSources" ((PVar "dir")) (EBlock (DoLet false true (PVar "ignored") (ELam ((PVar "more")) (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))) (EVar "more"))))) (DoExpr (EMatch (ETuple (EApp (EVar "ignored") (EListLit (ELit (LString "--directory")))) (EApp (EVar "ignored") (EListLit))) (arm (PTuple (PCon "Ok" (PVar "whole")) (PCon "Ok" (PVar "files"))) () (EBlock (DoLet false false (PVar "held") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false true (PVar "isRead") (ELam ((PVar "path")) (EApp (EApp (EVar "any") (ELam ((PVar "end")) (EApp (EVar "isSome") (EApp (EApp (EVar "stripSuffix") (EVar "end")) (EVar "path"))))) (EListLit (ELit (LString ".mdk")) (ELit (LString "medaka.toml")) (ELit (LString "/")))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "path")) (EApp (EApp (EVar "holdAbove") (EVar "held")) (EApp (EVar "dirOf") (EVar "path"))))) (EApp (EApp (EVar "filter") (EVar "isRead")) (EVar "files")))) (DoLet false true (PVar "isQuiet") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "/=" (EVar "path") (ELit (LString "."))) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "path")) (EVar "held")))))) (DoExpr (EApp (EApp (EVar "map") (EApp (EVar "namedFrom") (EVar "dir"))) (EApp (EApp (EVar "filter") (EVar "isQuiet")) (EApp (EApp (EVar "filterMap") (EApp (EVar "stripSuffix") (ELit (LString "/")))) (EVar "whole"))))))) (arm PWild () (EListLit))))))
(DTypeSig false "holdAbove" (TyFun (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "holdAbove" ((PVar "held") (PVar "dir")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "dir") (ELit (LString "."))) (EBinOp "/=" (EVar "dir") (ELit (LString "")))) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "dir")) (EVar "held")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "dir")) (ELit LUnit)) (EVar "held"))) (DoExpr (EApp (EApp (EVar "holdAbove") (EVar "held")) (EApp (EVar "dirOf") (EVar "dir"))))) (ELit LUnit)))
(DData Public "Difference" () ((variant "Difference" (ConNamed (field "diPath" (TyCon "String")) (field "diWas" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "differencesIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Difference")))))))
(DFunDef false "differencesIn" ((PVar "repo") (PVar "commit")) (ELetGroup ((lgb "pairs" (clause ((PCons (PVar "about") (PCons (PVar "path") (PVar "rest")))) (EBinOp "::" (ERecordCreate "Difference" ((fa "diPath" (EApp (EApp (EVar "namedFrom") (EVar "repo")) (EVar "path"))) (fa "diWas" (EApp (EVar "modeBefore") (EVar "about"))))) (EApp (EVar "pairs") (EVar "rest")))) (clause (PWild) (EListLit)))) (EApp (EApp (EVar "map") (EVar "pairs")) (EApp (EApp (EVar "gitNames") (EVar "repo")) (EListLit (ELit (LString "diff")) (ELit (LString "--raw")) (ELit (LString "--no-abbrev")) (ELit (LString "-z")) (ELit (LString "--no-renames")) (ELit (LString "--no-ext-diff")) (ELit (LString "--no-color")) (ELit (LString "--ignore-submodules=dirty")) (EVar "commit") (ELit (LString "--")))))))
(DTypeSig false "modeBefore" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "modeBefore" ((PVar "about")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "about")) (arm (PList PWild PWild PWild PWild (PLit (LString "U"))) () (EApp (EVar "Some") (ELit (LString "")))) (arm (PCons (PVar "was") PWild) ((GBool (EBinOp "/=" (EVar "was") (ELit (LString ":000000"))))) (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EVar "was"))) (arm PWild () (EVar "None"))))
(DTypeSig true "differencesFrom" (TyFun (TyCon "String") (TyFun (TyCon "Listing") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Difference")))))))
(DFunDef false "differencesFrom" ((PVar "commit") (PVar "listing")) (EMatch (EFieldAccess (EVar "listing") "lsRepos") (arm (PList) () (EApp (EVar "Ok") (EListLit))) (arm (PCons (PVar "home") (PVar "inner")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "differencesIn") (EFieldAccess (EVar "home") "rpAt")) (EVar "commit"))) (ELam ((PVar "said")) (ELet false (PVar "others") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (ERecordCreate "Difference" ((fa "diPath" (EVar "path")) (fa "diWas" (EVar "None")))))) (EFieldAccess (EVar "home") "rpOthers")) (ELet false (PVar "listed") (EApp (EVar "H.fromList") (EApp (EApp (EVar "map") (ELam ((PVar "d")) (ETuple (EFieldAccess (EVar "d") "diPath") (ELit LUnit)))) (EVar "said"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "traverse") (ELam ((PVar "submodule")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EVar "submodule")) (EVar "listed"))) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "anyEdited") (EApp (EApp (EVar "filter") (ELam ((PVar "repo")) (EApp (EApp (EVar "isUnder") (EVar "submodule")) (EFieldAccess (EVar "repo") "rpAt")))) (EVar "inner")))) (ELam ((PVar "differs")) (EIf (EVar "differs") (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordCreate "Difference" ((fa "diPath" (EVar "submodule")) (fa "diWas" (EApp (EVar "Some") (EVar "gitlinkMode"))))))) (EApp (EVar "Ok") (EVar "None")))))))) (EFieldAccess (EVar "home") "rpSubmodules"))) (ELam ((PVar "edited")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EVar "said") (EApp (EApp (EVar "filterMap") (EVar "identity")) (EVar "edited"))) (EVar "others"))))))))))))
(DTypeSig false "anyEdited" (TyFun (TyApp (TyCon "List") (TyCon "Repo")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "anyEdited" ((PList)) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "anyEdited" ((PCons (PVar "repo") (PVar "rest"))) (EIf (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "repo") "rpOthers"))) (EApp (EVar "Ok") (EVar "True")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "baseNamed") (EFieldAccess (EVar "repo") "rpAt")) (EVar "None"))) (ELam ((PVar "last")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "differencesIn") (EFieldAccess (EVar "repo") "rpAt")) (EFieldAccess (EVar "last") "bsTree"))) (ELam ((PVar "found")) (EIf (EApp (EVar "isEmpty") (EVar "found")) (EApp (EVar "anyEdited") (EVar "rest")) (EApp (EVar "Ok") (EVar "True")))))))))
(DData Public "Base" () ((variant "Base" (ConNamed (field "bsTree" (TyCon "String")) (field "bsName" (TyCon "String")) (field "bsUnborn" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "Base")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Base" ((rf "bsTree" (PVar "$der$a0")) (rf "bsName" (PVar "$der$a1")) (rf "bsUnborn" (PVar "$der$a2"))) false) (PRec "Base" ((rf "bsTree" (PVar "$der$b0")) (rf "bsName" (PVar "$der$b1")) (rf "bsUnborn" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Base")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Base" ((rf "bsTree" (PVar "$der$a0")) (rf "bsName" (PVar "$der$a1")) (rf "bsUnborn" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Base {")) (ELit (LString " bsTree = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", bsName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", bsUnborn = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "baseNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Base"))))))
(DFunDef false "baseNamed" ((PVar "dir") (PVar "since")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EVar "since"))) (DoLet false true (PVar "ofCommit") (ELam ((PVar "commit")) (ERecordCreate "Base" ((fa "bsTree" (EVar "commit")) (fa "bsName" (EVar "named")) (fa "bsUnborn" (EVar "False")))))) (DoExpr (EMatch (EApp (EApp (EVar "map") (EVar "ofCommit")) (EApp (EApp (EVar "commitNamed") (EVar "dir")) (EVar "named"))) (arm (PCon "Err" (PVar "why")) ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EVar "since")) (EApp (EVar "isUnborn") (EVar "dir"))))) (EMatch (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "hash-object")) (ELit (LString "-t")) (ELit (LString "tree")) (ELit (LString "/dev/null")))) (arm (PCon "Some" (PVar "tree")) () (EApp (EVar "Ok") (ERecordCreate "Base" ((fa "bsTree" (EVar "tree")) (fa "bsName" (ELit (LString "the empty tree"))) (fa "bsUnborn" (EVar "True")))))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "why"))))) (arm (PVar "found") () (EVar "found"))))))
(DTypeSig false "isUnborn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isUnborn" ((PVar "dir")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "symbolic-ref")) (ELit (LString "--quiet")) (ELit (LString "HEAD"))))) (EApp (EVar "isNone") (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--verify")) (ELit (LString "--quiet")) (ELit (LString "HEAD")))))))
(DTypeSig true "changeUnknown" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "changeUnknown" ((PVar "since") (PVar "files") (PVar "why")) (EBlock (DoLet false false (PVar "other") (EIf (EApp (EVar "isSome") (EVar "since")) (ELit (LString "Give `--since` a commit, such as `origin/main`, or name the files")) (ELit (LString "Name the files")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so which files changed is not known. "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "files"))) (ELit (LString "`"))))))
(DTypeSig false "commitNamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "commitNamed" ((PVar "dir") (PVar "since")) (EIf (EBinOp "||" (EApp (EVar "startsDash") (EVar "since")) (EBinOp "==" (EApp (EVar "trim") (EVar "since")) (ELit (LString "")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` names no commit: give one, such as `HEAD` or `origin/main`")))) (EMatch (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--verify")) (EVar "since"))) (arm (PCon "Some" (PVar "named")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "stripPrefix") (ELit (LString "^"))) (EVar "named"))))) (EApp (EApp (EVar "optionOr") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` names no commit"))))) (EApp (EApp (EVar "map") (EVar "Ok")) (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--verify")) (ELit (LString "--quiet")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString "^{commit}")))))))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "notOneCommit") (EVar "since")))))))
(DTypeSig false "startsDash" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsDash" ((PVar "since")) (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (ELit (LString "-"))) (EVar "since"))))
(DTypeSig false "notOneCommit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "notOneCommit" ((PVar "since")) (EMatch (ETuple (EApp (EApp (EVar "splitOnce") (ELit (LString "..."))) (EVar "since")) (EApp (EApp (EVar "splitOnce") (ELit (LString ".."))) (EVar "since"))) (arm (PTuple (PCon "Some" (PTuple (PVar "from") (PVar "to"))) PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` is a range and not one commit: for what differs from where the two parted, give the commit that `git merge-base "))) (EApp (EVar "$core.display") (EApp (EVar "orHead") (EVar "from")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "orHead") (EVar "to")))) (ELit (LString "` prints")))) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PVar "from") PWild))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` is a range and not one commit: give `"))) (EApp (EVar "$core.display") (EApp (EVar "orHead") (EVar "from")))) (ELit (LString "`")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` names no commit of the repository"))))))
(DTypeSig false "orHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "orHead" ((PLit (LString ""))) (ELit (LString "HEAD")))
(DFunDef false "orHead" ((PVar "named")) (EVar "named"))
(DTypeSig true "namedFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namedFrom" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig true "isUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isUnder" ((PVar "above") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "above")) (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "path")))))
(DTypeSig true "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "path"))))
(DTypeSig true "isLink" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLink" ((PVar "path")) (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))))
(DTypeSig true "isRepository" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRepository" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EApp (EVar "pathEntryExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git"))))))
(DTypeSig true "gitNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitNames" ((PVar "dir") (PVar "args")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "dir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "ot a git repository"))) (EVar "err")))) (EApp (EVar "Err") (EVar "notInRepository"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files changed (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))
(DTypeSig true "notInRepository" (TyCon "String"))
(DFunDef false "notInRepository" () (ELit (LString "the working directory is not in a git repository")))
(DTypeSig true "topOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "topOf" ((PVar "dir")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel")))) (arm (PCon "Ok" (PCons (PVar "said") PWild)) () (EBlock (DoLet false false (PVar "top") (EApp (EVar "withoutNewline") (EVar "said"))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "resultOr") (EVar "top")) (EApp (EVar "canonicalizePath") (EVar "top"))))))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EVar "notInRepository"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EVar "why")))))
(DTypeSig true "ignoredAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ignoredAmong" ((PVar "repo") (PVar "paths")) (EBlock (DoLet false false (PTuple (PVar "respelled") (PVar "plain")) (EApp (EApp (EVar "partition") (EVar "isRespelled")) (EVar "paths"))) (DoLet false true (PVar "isAloneIgnored") (ELam ((PVar "path")) (EBinOp "/=" (EApp (EApp (EVar "ignoredBy") (EVar "repo")) (EListLit (EVar "path"))) (EApp (EVar "Ok") (ELit (LString "")))))) (DoLet false false (PVar "printed") (EIf (EApp (EVar "isEmpty") (EVar "plain")) (EListLit) (EMatch (EApp (EApp (EVar "ignoredBy") (EVar "repo")) (EVar "plain")) (arm (PCon "Ok" (PVar "said")) () (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "said")))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "filter") (EVar "isAloneIgnored")) (EVar "plain")))))) (DoExpr (EBinOp "++" (EVar "printed") (EApp (EApp (EVar "filter") (EVar "isAloneIgnored")) (EVar "respelled"))))))
(DTypeSig false "ignoredBy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ignoredBy" ((PVar "repo") (PVar "paths")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "repo")) (EBinOp "++" (EListLit (ELit (LString "check-ignore")) (ELit (LString "--"))) (EVar "paths"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Ok" (PTuple (PLit (LInt 1)) PWild PWild)) () (EApp (EVar "Ok") (ELit (LString "")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files it ignores (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))
(DTypeSig false "isRespelled" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRespelled" () (EApp (EVar "anyChar") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "\\")))) (EBinOp "<" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "c") (ELit (LChar "")))))))
(DTypeSig true "gitLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "gitLine" ((PVar "dir") (PVar "args")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "dir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "said") PWild)) () (EApp (EVar "Some") (EApp (EVar "withoutNewline") (EVar "said")))) (arm PWild () (EVar "None"))))
(DTypeSig false "withoutNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutNewline" ((PVar "said")) (EApp (EApp (EVar "optionOr") (EVar "said")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "\n"))) (EVar "said"))))
(DTypeSig false "gitRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "gitRun" ((PVar "dir") (PVar "args")) (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "plainEnvironment") (EListLit (ELit (LString "git")) (ELit (LString "--no-replace-objects")))) (EVar "gitAsksOnly")) (EVar "asWritten")) (EListLit (ELit (LString "-C")) (EVar "dir"))) (EVar "args"))))
(DTypeSig false "plainEnvironment" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "plainEnvironment" () (EBinOp "++" (EApp (EApp (EVar "flatMap") (ELam ((PVar "name")) (EListLit (ELit (LString "-u")) (EVar "name")))) (EListLit (ELit (LString "GIT_DIR")) (ELit (LString "GIT_WORK_TREE")) (ELit (LString "GIT_INDEX_FILE")) (ELit (LString "GIT_COMMON_DIR")) (ELit (LString "GIT_OBJECT_DIRECTORY")) (ELit (LString "GIT_ALTERNATE_OBJECT_DIRECTORIES")) (ELit (LString "GIT_LITERAL_PATHSPECS")) (ELit (LString "GIT_GLOB_PATHSPECS")) (ELit (LString "GIT_NOGLOB_PATHSPECS")) (ELit (LString "GIT_ICASE_PATHSPECS")))) (EListLit (ELit (LString "LC_ALL=C")) (ELit (LString "GIT_OPTIONAL_LOCKS=0")))))
(DTypeSig false "asWritten" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "asWritten" () (EApp (EApp (EVar "flatMap") (ELam ((PVar "setting")) (EListLit (ELit (LString "-c")) (EVar "setting")))) (EListLit (ELit (LString "diff.relative=false")) (ELit (LString "diff.orderFile=/dev/null")) (ELit (LString "core.quotePath=false")) (ELit (LString "diff.autoRefreshIndex=true")) (ELit (LString "core.checkStat=default")) (ELit (LString "core.trustctime=true")))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "trim") (EVar "text"))) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseAlias ("hash_map") "H"))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("string") ((mem "any" false "anyChar") (mem "contains" false) (mem "split" false) (mem "splitOnce" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false))))
(DData Public "Repo" () ((variant "Repo" (ConNamed (field "rpAt" (TyCon "String")) (field "rpPaths" (TyApp (TyCon "List") (TyCon "String"))) (field "rpOthers" (TyApp (TyCon "List") (TyCon "String"))) (field "rpSubmodules" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Public "Listing" () ((variant "Listing" (ConNamed (field "lsRepos" (TyApp (TyCon "List") (TyCon "Repo"))) (field "lsLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "lsAbsent" (TyApp (TyCon "List") (TyCon "String"))) (field "lsUncompared" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "Entry" () ((variant "Tracked" (ConPos (TyCon "String") (TyCon "String") (TyCon "String"))) (variant "Other" (ConPos (TyCon "String")))) ())
(DTypeSig false "entryOf" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "Entry"))))
(DFunDef false "entryOf" ((PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " "))) (EVar "entry"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "tag") (PVar "rest")) () (EIf (EBinOp "==" (EVar "tag") (ELit (LString "?"))) (EApp (EVar "Some") (EApp (EVar "Other") (EVar "rest"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString "\t"))) (EVar "rest"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "about") (PVar "path")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "splitOnce") (ELit (LString " "))) (EVar "about"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "mode") PWild) () (EApp (EVar "Some") (EApp (EApp (EApp (EVar "Tracked") (EVar "tag")) (EVar "mode")) (EVar "path")))))))))))))))))
(DTypeSig true "linkMode" (TyCon "String"))
(DFunDef false "linkMode" () (ELit (LString "120000")))
(DTypeSig true "gitlinkMode" (TyCon "String"))
(DFunDef false "gitlinkMode" () (ELit (LString "160000")))
(DTypeSig true "listingOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Listing")))))
(DFunDef false "listingOf" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "-v")) (ELit (LString "--stage")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))) (ELam ((PVar "names")) (ELet false (PVar "at") (EApp (EVar "namedFrom") (EVar "dir")) (ELet false (PTuple (PVar "tracked") (PVar "others")) (EApp (EApp (EVar "partition") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" PWild PWild PWild) () (EVar "True")) (arm (PCon "Other" PWild) () (EVar "False"))))) (EApp (EApp (EMethodRef "filterMap") (EVar "entryOf")) (EVar "names"))) (ELet false (PVar "ofMode") (ELam ((PVar "wanted")) (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" PWild (PVar "mode") (PVar "path")) ((GBool (EBinOp "==" (EVar "mode") (EVar "wanted")))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "tracked"))) (ELet false (PVar "submodules") (EApp (EVar "ofMode") (EVar "gitlinkMode")) (ELet false (PVar "nested") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Other" (PVar "path")) () (EApp (EApp (EMethodRef "map") (EVar "at")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "others")) (ELet false (PVar "paths") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" PWild (PVar "mode") (PVar "path")) ((GBool (EBinOp "/=" (EVar "mode") (EVar "gitlinkMode")))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm (PCon "Other" (PVar "path")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path"))))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EBinOp "++" (EVar "tracked") (EVar "others"))) (ELet false (PVar "uncompared") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Tracked" (PVar "tag") PWild (PVar "path")) ((GBool (EBinOp "||" (EBinOp "==" (EVar "tag") (ELit (LString "S"))) (EApp (EApp (EVar "anyChar") (EVar "isAsciiLower")) (EVar "tag"))))) (EApp (EVar "Some") (EApp (EVar "at") (EVar "path")))) (arm PWild () (EVar "None"))))) (EVar "tracked")) (ELet false (PTuple (PVar "here") (PVar "absent")) (EApp (EApp (EVar "partition") (EVar "isRepository")) (EVar "submodules")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (EVar "listingOf")) (EBinOp "++" (EVar "here") (EApp (EApp (EMethodRef "filter") (EVar "isRepository")) (EVar "nested"))))) (ELam ((PVar "inner")) (ELet false (PVar "repo") (ERecordCreate "Repo" ((fa "rpAt" (EVar "dir")) (fa "rpPaths" (EVar "paths")) (fa "rpOthers" (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "entry")) (EMatch (EVar "entry") (arm (PCon "Other" (PVar "path")) () (EApp (EVar "Some") (EApp (EVar "at") (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "path")))))) (arm PWild () (EVar "None"))))) (EVar "others"))) (fa "rpSubmodules" (EVar "submodules")))) (EApp (EVar "Ok") (ERecordCreate "Listing" ((fa "lsRepos" (EBinOp "::" (EVar "repo") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsRepos"))) (EVar "inner")))) (fa "lsLinks" (EBinOp "++" (EApp (EVar "ofMode") (EVar "linkMode")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsLinks"))) (EVar "inner")))) (fa "lsAbsent" (EBinOp "++" (EVar "absent") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsAbsent"))) (EVar "inner")))) (fa "lsUncompared" (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "pathEntryExists")) (EVar "uncompared")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "l")) (EFieldAccess (EVar "l") "lsUncompared"))) (EVar "inner")))))))))))))))))))))
(DTypeSig false "isAsciiLower" (TyFun (TyCon "Char") (TyCon "Bool")))
(DFunDef false "isAsciiLower" ((PVar "c")) (EBinOp "&&" (EBinOp ">=" (EVar "c") (ELit (LChar "a"))) (EBinOp "<=" (EVar "c") (ELit (LChar "z")))))
(DTypeSig true "listingBelow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Listing") (TyCon "Listing"))))))
(DFunDef false "listingBelow" ((PVar "above") (PVar "here") (PVar "dir") (PVar "listing")) (EIf (EBinOp "&&" (EBinOp "==" (EVar "here") (EVar "above")) (EBinOp "==" (EVar "dir") (EVar "above"))) (EVar "listing") (EBlock (DoLet false false (PVar "below") (EApp (EMethodRef "filterMap") (EApp (EApp (EVar "nameBelow") (EVar "here")) (EVar "dir")))) (DoLet false true (PVar "repoBelow") (ELam ((PVar "repo")) (ERecordUpdate (EVar "repo") ((fa "rpAt" (EApp (EApp (EVar "optionOr") (EVar "dir")) (EApp (EApp (EApp (EVar "nameBelow") (EVar "here")) (EVar "dir")) (EFieldAccess (EVar "repo") "rpAt")))) (fa "rpPaths" (EApp (EVar "below") (EFieldAccess (EVar "repo") "rpPaths"))) (fa "rpOthers" (EApp (EVar "below") (EFieldAccess (EVar "repo") "rpOthers"))) (fa "rpSubmodules" (EApp (EVar "below") (EFieldAccess (EVar "repo") "rpSubmodules"))))))) (DoExpr (ERecordCreate "Listing" ((fa "lsRepos" (EApp (EApp (EMethodRef "map") (EVar "repoBelow")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "repo")) (EBinOp "||" (EBinOp "==" (EFieldAccess (EVar "repo") "rpAt") (EVar "above")) (EApp (EApp (EVar "isUnder") (EVar "here")) (EFieldAccess (EVar "repo") "rpAt"))))) (EFieldAccess (EVar "listing") "lsRepos")))) (fa "lsLinks" (EApp (EVar "below") (EFieldAccess (EVar "listing") "lsLinks"))) (fa "lsAbsent" (EApp (EVar "below") (EFieldAccess (EVar "listing") "lsAbsent"))) (fa "lsUncompared" (EApp (EVar "below") (EFieldAccess (EVar "listing") "lsUncompared")))))))))
(DTypeSig true "nameBelow" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "nameBelow" ((PVar "here") (PVar "dir") (PVar "path")) (EApp (EApp (EMethodRef "map") (EApp (EVar "namedFrom") (EVar "dir"))) (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "here"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig true "listedPaths" (TyFun (TyCon "Listing") (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "listedPaths" ((PVar "listing")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "repo")) (EFieldAccess (EVar "repo") "rpPaths"))) (EFieldAccess (EVar "listing") "lsRepos")))
(DTypeSig true "ignoredManifests" (TyFun (TyCon "Listing") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ignoredManifests" ((PVar "listing")) (ELetGroup ((lgb "ignoredIn" (clause ((PVar "repo")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "map") (EApp (EVar "namedFrom") (EFieldAccess (EVar "repo") "rpAt")))) (EApp (EApp (EVar "gitNames") (EFieldAccess (EVar "repo") "rpAt")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "--directory")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml")))))))) (EApp (EApp (EMethodRef "map") (EApp (EDictApp "flatMap") (EVar "identity"))) (EApp (EApp (EMethodRef "traverse") (EVar "ignoredIn")) (EFieldAccess (EVar "listing") "lsRepos")))))
(DTypeSig true "ignoredWithoutSources" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "ignoredWithoutSources" ((PVar "dir")) (EBlock (DoLet false true (PVar "ignored") (ELam ((PVar "more")) (EApp (EApp (EVar "gitNames") (EVar "dir")) (EBinOp "++" (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--ignored")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))) (EVar "more"))))) (DoExpr (EMatch (ETuple (EApp (EVar "ignored") (EListLit (ELit (LString "--directory")))) (EApp (EVar "ignored") (EListLit))) (arm (PTuple (PCon "Ok" (PVar "whole")) (PCon "Ok" (PVar "files"))) () (EBlock (DoLet false false (PVar "held") (EApp (EVar "H.new") (ELit LUnit))) (DoLet false true (PVar "isRead") (ELam ((PVar "path")) (EApp (EApp (EDictApp "any") (ELam ((PVar "end")) (EApp (EVar "isSome") (EApp (EApp (EVar "stripSuffix") (EVar "end")) (EVar "path"))))) (EListLit (ELit (LString ".mdk")) (ELit (LString "medaka.toml")) (ELit (LString "/")))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "path")) (EApp (EApp (EVar "holdAbove") (EVar "held")) (EApp (EVar "dirOf") (EVar "path"))))) (EApp (EApp (EMethodRef "filter") (EVar "isRead")) (EVar "files")))) (DoLet false true (PVar "isQuiet") (ELam ((PVar "path")) (EBinOp "&&" (EBinOp "/=" (EVar "path") (ELit (LString "."))) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "path")) (EVar "held")))))) (DoExpr (EApp (EApp (EMethodRef "map") (EApp (EVar "namedFrom") (EVar "dir"))) (EApp (EApp (EMethodRef "filter") (EVar "isQuiet")) (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "stripSuffix") (ELit (LString "/")))) (EVar "whole"))))))) (arm PWild () (EListLit))))))
(DTypeSig false "holdAbove" (TyFun (TyApp (TyApp (TyCon "H.HashMap") (TyCon "String")) (TyCon "Unit")) (TyFun (TyCon "String") (TyCon "Unit"))))
(DFunDef false "holdAbove" ((PVar "held") (PVar "dir")) (EIf (EBinOp "&&" (EBinOp "&&" (EBinOp "/=" (EVar "dir") (ELit (LString "."))) (EBinOp "/=" (EVar "dir") (ELit (LString "")))) (EApp (EVar "isNone") (EApp (EApp (EVar "H.get") (EVar "dir")) (EVar "held")))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "H.insertInPlace") (EVar "dir")) (ELit LUnit)) (EVar "held"))) (DoExpr (EApp (EApp (EVar "holdAbove") (EVar "held")) (EApp (EVar "dirOf") (EVar "dir"))))) (ELit LUnit)))
(DData Public "Difference" () ((variant "Difference" (ConNamed (field "diPath" (TyCon "String")) (field "diWas" (TyApp (TyCon "Option") (TyCon "String")))))) ())
(DTypeSig false "differencesIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Difference")))))))
(DFunDef false "differencesIn" ((PVar "repo") (PVar "commit")) (ELetGroup ((lgb "pairs" (clause ((PCons (PVar "about") (PCons (PVar "path") (PVar "rest")))) (EBinOp "::" (ERecordCreate "Difference" ((fa "diPath" (EApp (EApp (EVar "namedFrom") (EVar "repo")) (EVar "path"))) (fa "diWas" (EApp (EVar "modeBefore") (EVar "about"))))) (EApp (EVar "pairs") (EVar "rest")))) (clause (PWild) (EListLit)))) (EApp (EApp (EMethodRef "map") (EVar "pairs")) (EApp (EApp (EVar "gitNames") (EVar "repo")) (EListLit (ELit (LString "diff")) (ELit (LString "--raw")) (ELit (LString "--no-abbrev")) (ELit (LString "-z")) (ELit (LString "--no-renames")) (ELit (LString "--no-ext-diff")) (ELit (LString "--no-color")) (ELit (LString "--ignore-submodules=dirty")) (EVar "commit") (ELit (LString "--")))))))
(DTypeSig false "modeBefore" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "modeBefore" ((PVar "about")) (EMatch (EApp (EApp (EVar "split") (ELit (LString " "))) (EVar "about")) (arm (PList PWild PWild PWild PWild (PLit (LString "U"))) () (EApp (EVar "Some") (ELit (LString "")))) (arm (PCons (PVar "was") PWild) ((GBool (EBinOp "/=" (EVar "was") (ELit (LString ":000000"))))) (EApp (EApp (EVar "stripPrefix") (ELit (LString ":"))) (EVar "was"))) (arm PWild () (EVar "None"))))
(DTypeSig true "differencesFrom" (TyFun (TyCon "String") (TyFun (TyCon "Listing") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "Difference")))))))
(DFunDef false "differencesFrom" ((PVar "commit") (PVar "listing")) (EMatch (EFieldAccess (EVar "listing") "lsRepos") (arm (PList) () (EApp (EVar "Ok") (EListLit))) (arm (PCons (PVar "home") (PVar "inner")) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "differencesIn") (EFieldAccess (EVar "home") "rpAt")) (EVar "commit"))) (ELam ((PVar "said")) (ELet false (PVar "others") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (ERecordCreate "Difference" ((fa "diPath" (EVar "path")) (fa "diWas" (EVar "None")))))) (EFieldAccess (EVar "home") "rpOthers")) (ELet false (PVar "listed") (EApp (EVar "H.fromList") (EApp (EApp (EMethodRef "map") (ELam ((PVar "d")) (ETuple (EFieldAccess (EVar "d") "diPath") (ELit LUnit)))) (EVar "said"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EMethodRef "traverse") (ELam ((PVar "submodule")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "H.get") (EVar "submodule")) (EVar "listed"))) (EApp (EVar "Ok") (EVar "None")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "anyEdited") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "repo")) (EApp (EApp (EVar "isUnder") (EVar "submodule")) (EFieldAccess (EVar "repo") "rpAt")))) (EVar "inner")))) (ELam ((PVar "differs")) (EIf (EVar "differs") (EApp (EVar "Ok") (EApp (EVar "Some") (ERecordCreate "Difference" ((fa "diPath" (EVar "submodule")) (fa "diWas" (EApp (EVar "Some") (EVar "gitlinkMode"))))))) (EApp (EVar "Ok") (EVar "None")))))))) (EFieldAccess (EVar "home") "rpSubmodules"))) (ELam ((PVar "edited")) (EApp (EVar "Ok") (EBinOp "++" (EBinOp "++" (EVar "said") (EApp (EApp (EMethodRef "filterMap") (EVar "identity")) (EVar "edited"))) (EVar "others"))))))))))))
(DTypeSig false "anyEdited" (TyFun (TyApp (TyCon "List") (TyCon "Repo")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "anyEdited" ((PList)) (EApp (EVar "Ok") (EVar "False")))
(DFunDef false "anyEdited" ((PCons (PVar "repo") (PVar "rest"))) (EIf (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "repo") "rpOthers"))) (EApp (EVar "Ok") (EVar "True")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "baseNamed") (EFieldAccess (EVar "repo") "rpAt")) (EVar "None"))) (ELam ((PVar "last")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "differencesIn") (EFieldAccess (EVar "repo") "rpAt")) (EFieldAccess (EVar "last") "bsTree"))) (ELam ((PVar "found")) (EIf (EApp (EMethodRef "isEmpty") (EVar "found")) (EApp (EVar "anyEdited") (EVar "rest")) (EApp (EVar "Ok") (EVar "True")))))))))
(DData Public "Base" () ((variant "Base" (ConNamed (field "bsTree" (TyCon "String")) (field "bsName" (TyCon "String")) (field "bsUnborn" (TyCon "Bool"))))) ())
(DImpl true "Eq" ((TyCon "Base")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Base" ((rf "bsTree" (PVar "$der$a0")) (rf "bsName" (PVar "$der$a1")) (rf "bsUnborn" (PVar "$der$a2"))) false) (PRec "Base" ((rf "bsTree" (PVar "$der$b0")) (rf "bsName" (PVar "$der$b1")) (rf "bsUnborn" (PVar "$der$b2"))) false)) () (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))))))))
(DImpl true "Debug" ((TyCon "Base")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Base" ((rf "bsTree" (PVar "$der$a0")) (rf "bsName" (PVar "$der$a1")) (rf "bsUnborn" (PVar "$der$a2"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Base {")) (ELit (LString " bsTree = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", bsName = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", bsUnborn = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString " }"))))))))
(DTypeSig true "baseNamed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Base"))))))
(DFunDef false "baseNamed" ((PVar "dir") (PVar "since")) (EBlock (DoLet false false (PVar "named") (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EVar "since"))) (DoLet false true (PVar "ofCommit") (ELam ((PVar "commit")) (ERecordCreate "Base" ((fa "bsTree" (EVar "commit")) (fa "bsName" (EVar "named")) (fa "bsUnborn" (EVar "False")))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "map") (EVar "ofCommit")) (EApp (EApp (EVar "commitNamed") (EVar "dir")) (EVar "named"))) (arm (PCon "Err" (PVar "why")) ((GBool (EBinOp "&&" (EApp (EVar "isNone") (EVar "since")) (EApp (EVar "isUnborn") (EVar "dir"))))) (EMatch (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "hash-object")) (ELit (LString "-t")) (ELit (LString "tree")) (ELit (LString "/dev/null")))) (arm (PCon "Some" (PVar "tree")) () (EApp (EVar "Ok") (ERecordCreate "Base" ((fa "bsTree" (EVar "tree")) (fa "bsName" (ELit (LString "the empty tree"))) (fa "bsUnborn" (EVar "True")))))) (arm (PCon "None") () (EApp (EVar "Err") (EVar "why"))))) (arm (PVar "found") () (EVar "found"))))))
(DTypeSig false "isUnborn" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isUnborn" ((PVar "dir")) (EBinOp "&&" (EApp (EVar "isSome") (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "symbolic-ref")) (ELit (LString "--quiet")) (ELit (LString "HEAD"))))) (EApp (EVar "isNone") (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--verify")) (ELit (LString "--quiet")) (ELit (LString "HEAD")))))))
(DTypeSig true "changeUnknown" (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "changeUnknown" ((PVar "since") (PVar "files") (PVar "why")) (EBlock (DoLet false false (PVar "other") (EIf (EApp (EVar "isSome") (EVar "since")) (ELit (LString "Give `--since` a commit, such as `origin/main`, or name the files")) (ELit (LString "Name the files")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ", so which files changed is not known. "))) (EApp (EVar "$core.display") (EVar "other"))) (ELit (LString ": `"))) (EApp (EVar "$core.display") (EVar "files"))) (ELit (LString "`"))))))
(DTypeSig false "commitNamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "commitNamed" ((PVar "dir") (PVar "since")) (EIf (EBinOp "||" (EApp (EVar "startsDash") (EVar "since")) (EBinOp "==" (EApp (EVar "trim") (EVar "since")) (ELit (LString "")))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` names no commit: give one, such as `HEAD` or `origin/main`")))) (EMatch (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--verify")) (EVar "since"))) (arm (PCon "Some" (PVar "named")) ((GBool (EApp (EVar "isNone") (EApp (EApp (EVar "stripPrefix") (ELit (LString "^"))) (EVar "named"))))) (EApp (EApp (EVar "optionOr") (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` names no commit"))))) (EApp (EApp (EMethodRef "map") (EVar "Ok")) (EApp (EApp (EVar "gitLine") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--verify")) (ELit (LString "--quiet")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "named"))) (ELit (LString "^{commit}")))))))) (arm PWild () (EApp (EVar "Err") (EApp (EVar "notOneCommit") (EVar "since")))))))
(DTypeSig false "startsDash" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "startsDash" ((PVar "since")) (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (ELit (LString "-"))) (EVar "since"))))
(DTypeSig false "notOneCommit" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "notOneCommit" ((PVar "since")) (EMatch (ETuple (EApp (EApp (EVar "splitOnce") (ELit (LString "..."))) (EVar "since")) (EApp (EApp (EVar "splitOnce") (ELit (LString ".."))) (EVar "since"))) (arm (PTuple (PCon "Some" (PTuple (PVar "from") (PVar "to"))) PWild) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` is a range and not one commit: for what differs from where the two parted, give the commit that `git merge-base "))) (EApp (EVar "$core.display") (EApp (EVar "orHead") (EVar "from")))) (ELit (LString " "))) (EApp (EVar "$core.display") (EApp (EVar "orHead") (EVar "to")))) (ELit (LString "` prints")))) (arm (PTuple (PCon "None") (PCon "Some" (PTuple (PVar "from") PWild))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` is a range and not one commit: give `"))) (EApp (EVar "$core.display") (EApp (EVar "orHead") (EVar "from")))) (ELit (LString "`")))) (arm PWild () (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "since"))) (ELit (LString "` names no commit of the repository"))))))
(DTypeSig false "orHead" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "orHead" ((PLit (LString ""))) (ELit (LString "HEAD")))
(DFunDef false "orHead" ((PVar "named")) (EVar "named"))
(DTypeSig true "namedFrom" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "namedFrom" ((PVar "dir") (PVar "name")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "name") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "")))))
(DTypeSig true "isUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isUnder" ((PVar "above") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "above")) (EApp (EVar "isSome") (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "path")))))
(DTypeSig true "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "path"))))
(DTypeSig true "isLink" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLink" ((PVar "path")) (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))))
(DTypeSig true "isRepository" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isRepository" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))) (EApp (EVar "pathEntryExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/.git"))))))
(DTypeSig true "gitNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitNames" ((PVar "dir") (PVar "args")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "dir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "ot a git repository"))) (EVar "err")))) (EApp (EVar "Err") (EVar "notInRepository"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files changed (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))
(DTypeSig true "notInRepository" (TyCon "String"))
(DFunDef false "notInRepository" () (ELit (LString "the working directory is not in a git repository")))
(DTypeSig true "topOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "topOf" ((PVar "dir")) (EMatch (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel")))) (arm (PCon "Ok" (PCons (PVar "said") PWild)) () (EBlock (DoLet false false (PVar "top") (EApp (EVar "withoutNewline") (EVar "said"))) (DoExpr (EApp (EVar "Ok") (EApp (EApp (EVar "resultOr") (EVar "top")) (EApp (EVar "canonicalizePath") (EVar "top"))))))) (arm (PCon "Ok" (PList)) () (EApp (EVar "Err") (EVar "notInRepository"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EVar "why")))))
(DTypeSig true "ignoredAmong" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "ignoredAmong" ((PVar "repo") (PVar "paths")) (EBlock (DoLet false false (PTuple (PVar "respelled") (PVar "plain")) (EApp (EApp (EVar "partition") (EVar "isRespelled")) (EVar "paths"))) (DoLet false true (PVar "isAloneIgnored") (ELam ((PVar "path")) (EBinOp "/=" (EApp (EApp (EVar "ignoredBy") (EVar "repo")) (EListLit (EVar "path"))) (EApp (EVar "Ok") (ELit (LString "")))))) (DoLet false false (PVar "printed") (EIf (EApp (EMethodRef "isEmpty") (EVar "plain")) (EListLit) (EMatch (EApp (EApp (EVar "ignoredBy") (EVar "repo")) (EVar "plain")) (arm (PCon "Ok" (PVar "said")) () (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "said")))) (arm (PCon "Err" PWild) () (EApp (EApp (EMethodRef "filter") (EVar "isAloneIgnored")) (EVar "plain")))))) (DoExpr (EBinOp "++" (EVar "printed") (EApp (EApp (EMethodRef "filter") (EVar "isAloneIgnored")) (EVar "respelled"))))))
(DTypeSig false "ignoredBy" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "ignoredBy" ((PVar "repo") (PVar "paths")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "repo")) (EBinOp "++" (EListLit (ELit (LString "check-ignore")) (ELit (LString "--"))) (EVar "paths"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Ok" (PTuple (PLit (LInt 1)) PWild PWild)) () (EApp (EVar "Ok") (ELit (LString "")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files it ignores (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))
(DTypeSig false "isRespelled" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isRespelled" () (EApp (EVar "anyChar") (ELam ((PVar "c")) (EBinOp "||" (EBinOp "||" (EBinOp "||" (EBinOp "==" (EVar "c") (ELit (LChar "\""))) (EBinOp "==" (EVar "c") (ELit (LChar "\\")))) (EBinOp "<" (EVar "c") (ELit (LChar " ")))) (EBinOp "==" (EVar "c") (ELit (LChar "")))))))
(DTypeSig true "gitLine" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "gitLine" ((PVar "dir") (PVar "args")) (EMatch (EApp (EApp (EVar "gitRun") (EVar "dir")) (EVar "args")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "said") PWild)) () (EApp (EVar "Some") (EApp (EVar "withoutNewline") (EVar "said")))) (arm PWild () (EVar "None"))))
(DTypeSig false "withoutNewline" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "withoutNewline" ((PVar "said")) (EApp (EApp (EVar "optionOr") (EVar "said")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "\n"))) (EVar "said"))))
(DTypeSig false "gitRun" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "Int") (TyCon "String") (TyCon "String")))))))
(DFunDef false "gitRun" ((PVar "dir") (PVar "args")) (EApp (EApp (EVar "runCommand") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "plainEnvironment") (EListLit (ELit (LString "git")) (ELit (LString "--no-replace-objects")))) (EVar "gitAsksOnly")) (EVar "asWritten")) (EListLit (ELit (LString "-C")) (EVar "dir"))) (EVar "args"))))
(DTypeSig false "plainEnvironment" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "plainEnvironment" () (EBinOp "++" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "name")) (EListLit (ELit (LString "-u")) (EVar "name")))) (EListLit (ELit (LString "GIT_DIR")) (ELit (LString "GIT_WORK_TREE")) (ELit (LString "GIT_INDEX_FILE")) (ELit (LString "GIT_COMMON_DIR")) (ELit (LString "GIT_OBJECT_DIRECTORY")) (ELit (LString "GIT_ALTERNATE_OBJECT_DIRECTORIES")) (ELit (LString "GIT_LITERAL_PATHSPECS")) (ELit (LString "GIT_GLOB_PATHSPECS")) (ELit (LString "GIT_NOGLOB_PATHSPECS")) (ELit (LString "GIT_ICASE_PATHSPECS")))) (EListLit (ELit (LString "LC_ALL=C")) (ELit (LString "GIT_OPTIONAL_LOCKS=0")))))
(DTypeSig false "asWritten" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "asWritten" () (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "setting")) (EListLit (ELit (LString "-c")) (EVar "setting")))) (EListLit (ELit (LString "diff.relative=false")) (ELit (LString "diff.orderFile=/dev/null")) (ELit (LString "core.quotePath=false")) (ELit (LString "diff.autoRefreshIndex=true")) (ELit (LString "core.checkStat=default")) (ELit (LString "core.trustctime=true")))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "trim") (EVar "text"))) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
