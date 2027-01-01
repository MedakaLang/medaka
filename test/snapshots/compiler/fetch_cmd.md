# META
source_lines=461
stages=DESUGAR,MARK
# SOURCE
{- fetch_cmd.mdk: `medaka fetch [<path>]`, the verb that fills the package cache
   from a project's manifest; `medaka add` fills it for the one entry it writes.

   The work list is the project's package graph: every git line it reports
   not fetched.  An entry is made in a directory of its own under the
   cache's `pkg/`, checked against the pinned commit, stripped of `.git` and
   renamed into place, so no other verb ever sees half of one.  The graph is
   read again after each round, because a fetched package may declare git
   lines of its own.

   Nothing from a package runs: only `https://`, `ssh://` and `file://`
   sources reach `git` (the reader rejects the rest, and `git` is told the same),
   the source follows `--`, no submodule is updated, no hook runs and nothing
   prompts.  This module is the one that runs a networked `git`: `medaka add`
   asks it for a repository's refs (`remoteRefs`) and for one entry
   (`fetchEntry`). -}

import support.path.{hostText, baseOf, dirOf, canonicalOrSelf}
import driver.load_error.{LoadError(..), codedLoadErrorMessage}
import driver.load_graph.{packageFaultsOf}
import driver.search_roots.{targetSearchRoots}
import driver.package_graph.{
  DepLine(..),
  DepSource(..),
  PackageError(..),
  entryFetched,
  gitCacheEntry,
  packageCacheRoot,
}
import args.{ArgSpec, spec, withStrictDash}
import list.{partition, reverse, zip}
import string.{endsWith, lines, split, stripSuffix, trimAscii}
import support.ordmap.{OrdMap, omEmpty, omFromPairs, omLookup}

export
fetchHelpText : String
fetchHelpText = stringConcat [
  "medaka fetch — Fetch a project's git dependencies into the package cache\n\n",
  "Usage:\n  medaka fetch [<path>]\n\n",
  "  <path>  a file or directory in the project (default: the working directory)\n\n",
  "Makes every `git+<url>#<commit>` dependency of the project, and of the\n",
  "packages they fetch in turn, present in the package cache: the `pkg/`\n",
  "directory of the cache, located as the build cache is (`$MEDAKA_CACHE_DIR`,\n",
  "else `$XDG_CACHE_HOME/medaka`, else `$HOME/.cache/medaka`). An entry holds\n",
  "the repository's tree at the pinned commit and nothing else. A second run\n",
  "fetches nothing. Exit 0 when no dependency is missing, else 1.\n\n",
  "Nothing a package contains runs: only https://, ssh:// and file:// sources\n",
  "reach git, no hook or submodule is used, and git never prompts. A project\n",
  "whose dependencies have any other fault is reported and nothing is fetched.\n",
]

-- `fetch` takes no flags, so its roster renders "none".
export
fetchArgSpec : ArgSpec
fetchArgSpec = withStrictDash (spec "fetch" [])

-- Fetch every git entry the project of [target] needs, [stdlibDir] being the
-- stdlib root the project is judged against.  [target] is a file or directory
-- in the project, "." when none is given.  The exit code: 0 when the graph
-- has no fault left, 1 otherwise.
export
runFetch : String -> List String -> <IO> Int
runFetch stdlibDir [] = fetchProject stdlibDir "."
runFetch stdlibDir [t] = fetchProject stdlibDir t
runFetch _ _ =
  ePutStrLn "Usage: medaka fetch [<path>]"
  1

fetchProject : String -> String -> <IO> Int
fetchProject stdlibDir target = match statFile target
  Err _ =>
    ePutStrLn "medaka fetch: \{target}: no such file or directory"
    1
  Ok (_, isDir, _, _) =>
    let entry =
      if isDir then
        "\{canonicalOrSelf target}/medaka.toml"
      else
        inRealDir target
    rounds entry (targetSearchRoots stdlibDir entry)

-- The file [target] with the directory it is in made canonical and the file's
-- own name kept, so that a symlinked source file is looked for in the project
-- of the directory it is written in, as `check` looks.
inRealDir : String -> <IO> String
inRealDir target =
  let dir = canonicalOrSelf (if dirOf target == "" then "/" else dirOf target)
  if dir == "/" then "/\{baseOf target}" else "\{dir}/\{baseOf target}"

-- Read the graph, fetch what it lacks, and read it again until it lacks
-- nothing.  A graph with a fault other than a missing entry is printed whole
-- and nothing is fetched into it.  An entry this run made that the graph still
-- finds missing is a commit with an empty tree, which no second fetch fills.
rounds : String -> List String -> <IO> Int
rounds entry roots = go 0 []
  where
    -- [done] is the number of entries made so far, [made] their directories.
    go done made = match packageFaultsOf entry roots
      None => finished done
      Some (LoadPackages errs notes) => match partition isNotFetched errs
        (missing@(_ :: _), []) =>
          match (filter
            (l => any (== l.dlRoot) made)
            (flatMap notFetchedLine missing))
            [] => fetchAll missing done made
            empty =>
              each (l => ePutStrLn (emptyTreeFault l)) empty
              1
        _ =>
          ePutStrLn (codedLoadErrorMessage (LoadPackages errs notes))
          1
      Some other =>
        ePutStrLn (codedLoadErrorMessage other)
        1
    fetchAll missing done made =
      if gitPresent () then
        let lines = flatMap notFetchedLine missing
        let results = map fetchLine lines
        let fresh = flatMap madeRoot (zip lines results)
        match flatMap failureOf results
          [] => go (done + length fresh) (fresh ++ made)
          failures =>
            each ePutStrLn failures
            reportRemaining entry roots
      else
        ePutStrLn "medaka fetch: \{noGit}"
        1

export
isNotFetched : PackageError -> Bool
isNotFetched (NotFetched _) = True
isNotFetched _ = False

notFetchedLine : PackageError -> List DepLine
notFetchedLine (NotFetched l) = [l]
notFetchedLine _ = []

-- The directory of the entry a fetch of [l] made, if it did.
madeRoot : (DepLine, Result String Fetched) -> List String
madeRoot (l, Ok Made) = [l.dlRoot]
madeRoot _ = []

-- What `fetch` says of a line whose entry it made and the graph still reads as
-- missing: an empty directory is how the graph reads a tree of nothing.
emptyTreeFault : DepLine -> String
emptyTreeFault l =
  fetchFault
    l
    "the commit's tree is empty, so there is nothing to put in the cache"

failureOf : Result String Fetched -> List String
failureOf (Err msg) = [msg]
failureOf (Ok _) = []

-- The faults a failed fetch left, worded as `check` words them.
reportRemaining : String -> List String -> <IO> Int
reportRemaining entry roots =
  match packageFaultsOf entry roots
    Some e => ePutStrLn (codedLoadErrorMessage e)
    None => ()
  1

finished : Int -> <IO> Int
finished 0 =
  putStrLn "medaka fetch: nothing to fetch."
  0
finished n =
  let cache = optionOr "the package cache" (packageCacheRoot ())
  putStrLn "medaka fetch: fetched \{intToString n} into \{cache}."
  0

-- ── one entry ────────────────────────────────────────────────────────────────

-- The refs of the repository at [url], each with the commit it names, from
-- `git ls-remote`.  An annotated tag names the commit it tags, not its own
-- object.  The list is as the remote advertises it: a ref name is matched whole
-- by the caller, never by `ls-remote`'s patterns.  `git` runs in a repository
-- of its own made for it, as a fetch does, so no configuration of the working
-- directory's repository rewrites the URL.
export
remoteRefs : String -> <IO> Result String (List (String, String))
remoteRefs url = match packageCacheRoot ()
  None => Err "no cache directory applies"
  Some pkg =>
    if gitPresent () then
      map peeled (inScratch pkg (dir => listRefs dir url))
    else
      Err noGit

listRefs : String -> String -> <IO> Result String String
listRefs dir url = do
  git dir ["init", "-q", "--template="]
  git dir ["ls-remote", "--", url]

noGit : String
noGit =
  "`git` is not installed, or is not on PATH; it is what fetches a git dependency."

-- The refs of `ls-remote`'s output [out], tab-separated `<commit> <ref>` lines:
-- a line `<ref>^{}` is the commit the annotated tag `<ref>` tags, and replaces
-- that tag's own line.
peeled : String -> List (String, String)
peeled out =
  let pairs = flatMap refPair (lines out)
  let tagged = omFromPairs (reverse (flatMap peeledPair pairs)) omEmpty
  flatMap (keepRef tagged) pairs

refPair : String -> List (String, String)
refPair line = match split "\t" line
  [commit, name] => [(name, commit)]
  _ => []

peeledPair : (String, String) -> List (String, String)
peeledPair (name, commit) = match stripSuffix "^{}" name
  Some tag => [(tag, commit)]
  None => []

keepRef : OrdMap String -> (String, String) -> List (String, String)
keepRef tagged (name, commit) =
  if endsWith "^{}" name then
    []
  else
    [(name, optionOr commit (omLookup name tagged))]

-- The cache entry of commit [commit] of the repository at [url]: its
-- directory, or why it could not be made.  The commit is the one a manifest
-- line would pin.  It is fetched from [url] even when the cache holds the
-- entry, which another URL may have made, so that a URL that does not serve
-- the commit is refused; a tree fetched for an entry already there is
-- discarded.
export
fetchEntry : String -> String -> <IO> Result String String
fetchEntry url commit = match packageCacheRoot ()
  None => Err "no cache directory applies"
  Some pkg =>
    let entry = gitCacheEntry pkg url commit
    if gitPresent () then
      map
        (_ => entry)
        (prepare pkg Pin { pinUrl = url, pinCommit = commit, pinEntry = entry })
    else
      Err noGit

-- Whether `git` can be started.
gitPresent : Unit -> <IO> Bool
gitPresent _ = match runCommand "git" ["--version"]
  Ok (0, _, _) => True
  _ => False

-- The commit of the repository at a URL that a line names, and the cache entry
-- it is made into.
data Pin = Pin { pinUrl : String, pinCommit : String, pinEntry : String }

-- What a fetch of one entry did: this run made it, or it was there already,
-- made before or by another fetch first.
data Fetched = Made | AlreadyThere

-- The fault of a fetch of [l] that came to nothing, for the reason [why].
fetchFault : DepLine -> String -> String
fetchFault l why = match l.dlSource
  GitSource url commit =>
    "medaka fetch: could not fetch `\{l.dlName}`: commit \{commit} of \{url}: \{why}"
  _ => "medaka fetch: could not fetch `\{l.dlName}`: \{why}"

-- `Ok` with what the fetch did to the entry of [l], `Err` with what to tell the
-- user.
fetchLine : DepLine -> <IO> Result String Fetched
fetchLine l = match (l.dlSource, packageCacheRoot ())
  (GitSource url commit, Some pkg) =>
    putStrLn "medaka fetch: fetching `\{l.dlName}` (\{l.dlPath})"
    match prepare pkg Pin {
      pinUrl = url,
      pinCommit = commit,
      pinEntry = l.dlRoot,
    }
      Ok made => Ok made
      Err why => Err (fetchFault l why)
  _ =>
    Err "medaka fetch: `\{l.dlName}` is not a git source with a cache directory"

-- Make the cache entry [pin] names, in a directory of its own under the
-- package cache [pkg].  Whether the entry is there is not asked first: an
-- empty directory in its place is replaced, and a tree fetched for an entry
-- that is there is discarded.
prepare : String -> Pin -> <IO> Result String Fetched
prepare pkg pin =
  tidyRepoDir pin.pinEntry (inScratch pkg (scratch => madeIn scratch pin))

-- [result] of a fetch of [entry], and when it failed the directory of its
-- repository removed if it holds nothing, so that a failure leaves no debris in
-- the cache.  `rmdir` refuses a directory that holds an entry.
tidyRepoDir : String -> Result String Fetched -> <IO> Result String Fetched
tidyRepoDir entry (Err why) =
  removeEmpty (dirOf entry)
  Err why
tidyRepoDir _ done = done

removeEmpty : String -> <IO> Unit
removeEmpty dir = match run "rmdir" ["--", dir]
  Ok _ => ()
  Err _ => ()

-- [body] run in a new scratch directory under the package cache [pkg], and
-- nothing of that directory left behind.  Its name holds a character that a
-- cache entry's repository segment never does, so it cannot be mistaken for an
-- entry.
inScratch : String -> (String -> <IO> Result String a) -> <IO> Result String a
inScratch pkg body = do
  run "mkdir" ["-p", "--", pkg]
  out <- run "mktemp" ["-d", "\{pkg}/.fetch@XXXXXXXX"]
  ranIn (trimAscii out) body

ranIn : String -> (String -> <IO> Result String a) -> <IO> Result String a
ranIn scratch body =
  let result = body scratch
  discard scratch
  result

madeIn : String -> Pin -> <IO> Result String Fetched
madeIn scratch pin = do
  fillScratch scratch pin
  place scratch pin.pinEntry

-- Cleanup is best effort: a scratch directory that cannot be removed is left
-- where it is, and the fetch's own result stands.
discard : String -> <IO> Unit
discard dir = match run "rm" ["-rf", "--", dir]
  Ok _ => ()
  Err _ => ()

-- The standard output of [program] run with [argv], or why it failed: its
-- standard error, or the host's message when it could not be started.
run : String -> List String -> <IO> Result String String
run program argv = do
  (code, out, err) <- runCommand program argv
  if code == 0 then Ok out else Err (trimAscii err)

-- Rename the finished scratch tree to [entry], its files read-only, since a
-- commit's text never changes; its directories stay writable, so that an entry
-- can be removed and fetched again.  A rename that fails because the
-- entry is fetched means it was there already, or another fetch made it first.
place : String -> String -> <IO> Result String Fetched
place scratch entry = do
  run "chmod" ["755", "--", scratch]
  run "find" [
    scratch,
    "-type",
    "f",
    "-exec",
    "chmod",
    "a-w",
    "--",
    "{}",
    "+",
  ]
  placeAt scratch entry

-- The repository's directory is made at each try, because another fetch of the
-- same repository that failed removes it when it is empty, which can be between
-- the making and the rename.  Each lost try is another fetch that failed in that
-- window, so a few tries outlast any run of them; a rename that fails for a
-- reason of its own fails every time.
placeAt : String -> String -> <IO> Result String Fetched
placeAt scratch entry = go 8
  where
    go attempts = match renameInto scratch entry
      Ok _ => Ok Made
      Err why =>
        if entryFetched entry then
          Ok AlreadyThere
        else if attempts > 1 then
          go (attempts - 1)
        else
          Err why

renameInto : String -> String -> <IO> Result String Unit
renameInto scratch entry = do
  run "mkdir" ["-p", "--", dirOf entry]
  mapErr hostText (rename scratch entry)

-- The tree of [commit] of [url] in [dir], and no `.git`.  The commit may be one
-- that no branch points at, which a server may refuse to send by itself; then
-- every branch and tag is fetched and the commit looked for among them.
fillScratch : String -> Pin -> <IO> Result String Unit
fillScratch dir pin = do
  git dir ["init", "-q", "--template="]
  verbatimCheckout dir
  fetchCommit dir pin.pinUrl pin.pinCommit
  git dir ["checkout", "-q", "--detach", pin.pinCommit, "--"]
  out <- git dir ["rev-parse", "HEAD"]
  let head = trimAscii out
  if head == pin.pinCommit then do
    run "rm" ["-rf", "--", "\{dir}/.git"]
    Ok ()
  else
    Err "the checkout is at \{head}, not the pinned commit"

-- Has [dir] check files out with the bytes the commit holds.  This file is the
-- attribute source git reads over every other, so no filter the user configured
-- runs on a package's files, and the entry is the same on every machine.
verbatimCheckout : String -> <IO> Result String Unit
verbatimCheckout dir = do
  run "mkdir" ["-p", "--", "\{dir}/.git/info"]
  mapErr
    hostText
    (writeFile
      "\{dir}/.git/info/attributes"
      "* -filter -text -ident -working-tree-encoding\n")

fetchCommit : String -> String -> String -> <IO> Result String Unit
fetchCommit dir url commit =
  match git dir ["fetch", "-q", "--no-tags", "--depth", "1", "--", url, commit]
    Ok _ => Ok ()
    Err _ => fetchEverything dir url

fetchEverything : String -> String -> <IO> Result String Unit
fetchEverything dir url =
  let refs =
    ["+refs/heads/*:refs/remotes/origin/*", "+refs/tags/*:refs/remotes/tags/*"]
  map (_ => ()) (git dir (["fetch", "-q", "--no-tags", "--", url] ++ refs))

-- A `git` run in [dir]: its standard output, or why it failed.  The
-- environment names no repository and no prompt; the configuration allows
-- three transports, runs no hook, and checks a committed symlink out as a file
-- holding its target, so that an entry holds nothing that points outside it.
git : String -> List String -> <IO> Result String String
git dir args = run "env" (gitEnv ++ ["git", "-C", dir] ++ gitConfig ++ args)

gitEnv : List String
gitEnv = [
  "-u",
  "GIT_DIR",
  "-u",
  "GIT_WORK_TREE",
  "-u",
  "GIT_INDEX_FILE",
  "-u",
  "GIT_OBJECT_DIRECTORY",
  "-u",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES",
  "GIT_TERMINAL_PROMPT=0",
  "GIT_ALLOW_PROTOCOL=https:ssh:file",
]

gitConfig : List String
gitConfig = [
  "-c",
  "protocol.allow=never",
  "-c",
  "protocol.https.allow=always",
  "-c",
  "protocol.ssh.allow=always",
  "-c",
  "protocol.file.allow=always",
  "-c",
  "core.hooksPath=/dev/null",
  "-c",
  "submodule.recurse=false",
  "-c",
  "core.symlinks=false",
]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "baseOf" false) (mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true) (mem "codedLoadErrorMessage" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "DepSource" true) (mem "PackageError" true) (mem "entryFetched" false) (mem "gitCacheEntry" false) (mem "packageCacheRoot" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "lines" false) (mem "split" false) (mem "stripSuffix" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DTypeSig true "fetchHelpText" (TyCon "String"))
(DFunDef false "fetchHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka fetch — Fetch a project's git dependencies into the package cache\n\n")) (ELit (LString "Usage:\n  medaka fetch [<path>]\n\n")) (ELit (LString "  <path>  a file or directory in the project (default: the working directory)\n\n")) (ELit (LString "Makes every `git+<url>#<commit>` dependency of the project, and of the\n")) (ELit (LString "packages they fetch in turn, present in the package cache: the `pkg/`\n")) (ELit (LString "directory of the cache, located as the build cache is (`$MEDAKA_CACHE_DIR`,\n")) (ELit (LString "else `$XDG_CACHE_HOME/medaka`, else `$HOME/.cache/medaka`). An entry holds\n")) (ELit (LString "the repository's tree at the pinned commit and nothing else. A second run\n")) (ELit (LString "fetches nothing. Exit 0 when no dependency is missing, else 1.\n\n")) (ELit (LString "Nothing a package contains runs: only https://, ssh:// and file:// sources\n")) (ELit (LString "reach git, no hook or submodule is used, and git never prompts. A project\n")) (ELit (LString "whose dependencies have any other fault is reported and nothing is fetched.\n")))))
(DTypeSig true "fetchArgSpec" (TyCon "ArgSpec"))
(DFunDef false "fetchArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "fetch"))) (EListLit))))
(DTypeSig true "runFetch" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "runFetch" ((PVar "stdlibDir") (PList)) (EApp (EApp (EVar "fetchProject") (EVar "stdlibDir")) (ELit (LString "."))))
(DFunDef false "runFetch" ((PVar "stdlibDir") (PList (PVar "t"))) (EApp (EApp (EVar "fetchProject") (EVar "stdlibDir")) (EVar "t")))
(DFunDef false "runFetch" (PWild PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka fetch [<path>]")))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "fetchProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "fetchProject" ((PVar "stdlibDir") (PVar "target")) (EMatch (EApp (EVar "statFile") (EVar "target")) (arm (PCon "Err" PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": no such file or directory"))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild PWild)) () (EBlock (DoLet false false (PVar "entry") (EIf (EVar "isDir") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "target")))) (ELit (LString "/medaka.toml"))) (EApp (EVar "inRealDir") (EVar "target")))) (DoExpr (EApp (EApp (EVar "rounds") (EVar "entry")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))))))))
(DTypeSig false "inRealDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "inRealDir" ((PVar "target")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "canonicalOrSelf") (EIf (EBinOp "==" (EApp (EVar "dirOf") (EVar "target")) (ELit (LString ""))) (ELit (LString "/")) (EApp (EVar "dirOf") (EVar "target"))))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "target")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "target")))) (ELit (LString "")))))))
(DTypeSig false "rounds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "rounds" ((PVar "entry") (PVar "roots")) (ELetGroup ((lgb "go" (clause ((PVar "done") (PVar "made")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EVar "roots")) (arm (PCon "None") () (EApp (EVar "finished") (EVar "done"))) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) () (EMatch (EApp (EApp (EVar "partition") (EVar "isNotFetched")) (EVar "errs")) (arm (PTuple (PAs "missing" (PCons PWild PWild)) (PList)) () (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "l")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "l") "dlRoot")))) (EVar "made")))) (EApp (EApp (EVar "flatMap") (EVar "notFetchedLine")) (EVar "missing"))) (arm (PList) () (EApp (EApp (EApp (EVar "fetchAll") (EVar "missing")) (EVar "done")) (EVar "made"))) (arm (PVar "empty") () (EBlock (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "l")) (EApp (EVar "ePutStrLn") (EApp (EVar "emptyTreeFault") (EVar "l"))))) (EVar "empty"))) (DoExpr (ELit (LInt 1))))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "codedLoadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes"))))) (DoExpr (ELit (LInt 1))))))) (arm (PCon "Some" (PVar "other")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "codedLoadErrorMessage") (EVar "other")))) (DoExpr (ELit (LInt 1)))))))) (lgb "fetchAll" (clause ((PVar "missing") (PVar "done") (PVar "made")) (EIf (EApp (EVar "gitPresent") (ELit LUnit)) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EVar "flatMap") (EVar "notFetchedLine")) (EVar "missing"))) (DoLet false false (PVar "results") (EApp (EApp (EVar "map") (EVar "fetchLine")) (EVar "lines"))) (DoLet false false (PVar "fresh") (EApp (EApp (EVar "flatMap") (EVar "madeRoot")) (EApp (EApp (EVar "zip") (EVar "lines")) (EVar "results")))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EVar "failureOf")) (EVar "results")) (arm (PList) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "done") (EApp (EVar "length") (EVar "fresh")))) (EBinOp "++" (EVar "fresh") (EVar "made")))) (arm (PVar "failures") () (EBlock (DoExpr (EApp (EApp (EVar "each") (EVar "ePutStrLn")) (EVar "failures"))) (DoExpr (EApp (EApp (EVar "reportRemaining") (EVar "entry")) (EVar "roots")))))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: ")) (EApp (EVar "$core.display") (EVar "noGit"))) (ELit (LString ""))))) (DoExpr (ELit (LInt 1)))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig true "isNotFetched" (TyFun (TyCon "PackageError") (TyCon "Bool")))
(DFunDef false "isNotFetched" ((PCon "NotFetched" PWild)) (EVar "True"))
(DFunDef false "isNotFetched" (PWild) (EVar "False"))
(DTypeSig false "notFetchedLine" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "DepLine"))))
(DFunDef false "notFetchedLine" ((PCon "NotFetched" (PVar "l"))) (EListLit (EVar "l")))
(DFunDef false "notFetchedLine" (PWild) (EListLit))
(DTypeSig false "madeRoot" (TyFun (TyTuple (TyCon "DepLine") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "madeRoot" ((PTuple (PVar "l") (PCon "Ok" (PCon "Made")))) (EListLit (EFieldAccess (EVar "l") "dlRoot")))
(DFunDef false "madeRoot" (PWild) (EListLit))
(DTypeSig false "emptyTreeFault" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "emptyTreeFault" ((PVar "l")) (EApp (EApp (EVar "fetchFault") (EVar "l")) (ELit (LString "the commit's tree is empty, so there is nothing to put in the cache"))))
(DTypeSig false "failureOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failureOf" ((PCon "Err" (PVar "msg"))) (EListLit (EVar "msg")))
(DFunDef false "failureOf" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig false "reportRemaining" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "reportRemaining" ((PVar "entry") (PVar "roots")) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EVar "roots")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "ePutStrLn") (EApp (EVar "codedLoadErrorMessage") (EVar "e")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "finished" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "finished" ((PLit (LInt 0))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka fetch: nothing to fetch.")))) (DoExpr (ELit (LInt 0)))))
(DFunDef false "finished" ((PVar "n")) (EBlock (DoLet false false (PVar "cache") (EApp (EApp (EVar "optionOr") (ELit (LString "the package cache"))) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: fetched ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " into "))) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "."))))) (DoExpr (ELit (LInt 0)))))
(DTypeSig true "remoteRefs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "remoteRefs" ((PVar "url")) (EMatch (EApp (EVar "packageCacheRoot") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "no cache directory applies")))) (arm (PCon "Some" (PVar "pkg")) () (EIf (EApp (EVar "gitPresent") (ELit LUnit)) (EApp (EApp (EVar "map") (EVar "peeled")) (EApp (EApp (EVar "inScratch") (EVar "pkg")) (ELam ((PVar "dir")) (EApp (EApp (EVar "listRefs") (EVar "dir")) (EVar "url"))))) (EApp (EVar "Err") (EVar "noGit"))))))
(DTypeSig false "listRefs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "listRefs" ((PVar "dir") (PVar "url")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "init")) (ELit (LString "-q")) (ELit (LString "--template="))))) (ELam (PWild) (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "ls-remote")) (ELit (LString "--")) (EVar "url"))))))
(DTypeSig false "noGit" (TyCon "String"))
(DFunDef false "noGit" () (ELit (LString "`git` is not installed, or is not on PATH; it is what fetches a git dependency.")))
(DTypeSig false "peeled" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "peeled" ((PVar "out")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EVar "flatMap") (EVar "refPair")) (EApp (EVar "lines") (EVar "out")))) (DoLet false false (PVar "tagged") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverse") (EApp (EApp (EVar "flatMap") (EVar "peeledPair")) (EVar "pairs")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EVar "flatMap") (EApp (EVar "keepRef") (EVar "tagged"))) (EVar "pairs")))))
(DTypeSig false "refPair" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "refPair" ((PVar "line")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "commit") (PVar "name")) () (EListLit (ETuple (EVar "name") (EVar "commit")))) (arm PWild () (EListLit))))
(DTypeSig false "peeledPair" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "peeledPair" ((PTuple (PVar "name") (PVar "commit"))) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "^{}"))) (EVar "name")) (arm (PCon "Some" (PVar "tag")) () (EListLit (ETuple (EVar "tag") (EVar "commit")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "keepRef" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "keepRef" ((PVar "tagged") (PTuple (PVar "name") (PVar "commit"))) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "^{}"))) (EVar "name")) (EListLit) (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "optionOr") (EVar "commit")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "tagged")))))))
(DTypeSig true "fetchEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "fetchEntry" ((PVar "url") (PVar "commit")) (EMatch (EApp (EVar "packageCacheRoot") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "no cache directory applies")))) (arm (PCon "Some" (PVar "pkg")) () (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "gitCacheEntry") (EVar "pkg")) (EVar "url")) (EVar "commit"))) (DoExpr (EIf (EApp (EVar "gitPresent") (ELit LUnit)) (EApp (EApp (EVar "map") (ELam (PWild) (EVar "entry"))) (EApp (EApp (EVar "prepare") (EVar "pkg")) (ERecordCreate "Pin" ((fa "pinUrl" (EVar "url")) (fa "pinCommit" (EVar "commit")) (fa "pinEntry" (EVar "entry")))))) (EApp (EVar "Err") (EVar "noGit"))))))))
(DTypeSig false "gitPresent" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "gitPresent" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DData Private "Pin" () ((variant "Pin" (ConNamed (field "pinUrl" (TyCon "String")) (field "pinCommit" (TyCon "String")) (field "pinEntry" (TyCon "String"))))) ())
(DData Private "Fetched" () ((variant "Made" (ConPos)) (variant "AlreadyThere" (ConPos))) ())
(DTypeSig false "fetchFault" (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fetchFault" ((PVar "l") (PVar "why")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" (PVar "url") (PVar "commit")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: could not fetch `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "`: commit "))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: could not fetch `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))
(DTypeSig false "fetchLine" (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched")))))
(DFunDef false "fetchLine" ((PVar "l")) (EMatch (ETuple (EFieldAccess (EVar "l") "dlSource") (EApp (EVar "packageCacheRoot") (ELit LUnit))) (arm (PTuple (PCon "GitSource" (PVar "url") (PVar "commit")) (PCon "Some" (PVar "pkg"))) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: fetching `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString ")"))))) (DoExpr (EMatch (EApp (EApp (EVar "prepare") (EVar "pkg")) (ERecordCreate "Pin" ((fa "pinUrl" (EVar "url")) (fa "pinCommit" (EVar "commit")) (fa "pinEntry" (EFieldAccess (EVar "l") "dlRoot"))))) (arm (PCon "Ok" (PVar "made")) () (EApp (EVar "Ok") (EVar "made"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EVar "fetchFault") (EVar "l")) (EVar "why")))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is not a git source with a cache directory")))))))
(DTypeSig false "prepare" (TyFun (TyCon "String") (TyFun (TyCon "Pin") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "prepare" ((PVar "pkg") (PVar "pin")) (EApp (EApp (EVar "tidyRepoDir") (EFieldAccess (EVar "pin") "pinEntry")) (EApp (EApp (EVar "inScratch") (EVar "pkg")) (ELam ((PVar "scratch")) (EApp (EApp (EVar "madeIn") (EVar "scratch")) (EVar "pin"))))))
(DTypeSig false "tidyRepoDir" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "tidyRepoDir" ((PVar "entry") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "removeEmpty") (EApp (EVar "dirOf") (EVar "entry")))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidyRepoDir" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "removeEmpty" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "removeEmpty" ((PVar "dir")) (EMatch (EApp (EApp (EVar "run") (ELit (LString "rmdir"))) (EListLit (ELit (LString "--")) (EVar "dir"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "inScratch" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "inScratch" ((PVar "pkg") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EVar "pkg")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/.fetch@XXXXXXXX")))))) (ELam ((PVar "out")) (EApp (EApp (EVar "ranIn") (EApp (EVar "trimAscii") (EVar "out"))) (EVar "body")))))))
(DTypeSig false "ranIn" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "ranIn" ((PVar "scratch") (PVar "body")) (EBlock (DoLet false false (PVar "result") (EApp (EVar "body") (EVar "scratch"))) (DoExpr (EApp (EVar "discard") (EVar "scratch"))) (DoExpr (EVar "result"))))
(DTypeSig false "madeIn" (TyFun (TyCon "String") (TyFun (TyCon "Pin") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "madeIn" ((PVar "scratch") (PVar "pin")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "fillScratch") (EVar "scratch")) (EVar "pin"))) (ELam (PWild) (EApp (EApp (EVar "place") (EVar "scratch")) (EFieldAccess (EVar "pin") "pinEntry")))))
(DTypeSig false "discard" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "discard" ((PVar "dir")) (EMatch (EApp (EApp (EVar "run") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (ELit (LString "--")) (EVar "dir"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "run" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "run" ((PVar "program") (PVar "argv")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "argv"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") (PVar "out") (PVar "err")) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Ok") (EVar "out")) (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err")))))))))
(DTypeSig false "place" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "place" ((PVar "scratch") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "chmod"))) (EListLit (ELit (LString "755")) (ELit (LString "--")) (EVar "scratch")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "find"))) (EListLit (EVar "scratch") (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "-exec")) (ELit (LString "chmod")) (ELit (LString "a-w")) (ELit (LString "--")) (ELit (LString "{}")) (ELit (LString "+"))))) (ELam (PWild) (EApp (EApp (EVar "placeAt") (EVar "scratch")) (EVar "entry")))))))
(DTypeSig false "placeAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "placeAt" ((PVar "scratch") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PVar "attempts")) (EMatch (EApp (EApp (EVar "renameInto") (EVar "scratch")) (EVar "entry")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "Made"))) (arm (PCon "Err" (PVar "why")) () (EIf (EApp (EVar "entryFetched") (EVar "entry")) (EApp (EVar "Ok") (EVar "AlreadyThere")) (EIf (EBinOp ">" (EVar "attempts") (ELit (LInt 1))) (EApp (EVar "go") (EBinOp "-" (EVar "attempts") (ELit (LInt 1)))) (EApp (EVar "Err") (EVar "why"))))))))) (EApp (EVar "go") (ELit (LInt 8)))))
(DTypeSig false "renameInto" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "renameInto" ((PVar "scratch") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EApp (EVar "dirOf") (EVar "entry"))))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EApp (EVar "rename") (EVar "scratch")) (EVar "entry"))))))
(DTypeSig false "fillScratch" (TyFun (TyCon "String") (TyFun (TyCon "Pin") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "fillScratch" ((PVar "dir") (PVar "pin")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "init")) (ELit (LString "-q")) (ELit (LString "--template="))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "verbatimCheckout") (EVar "dir"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fetchCommit") (EVar "dir")) (EFieldAccess (EVar "pin") "pinUrl")) (EFieldAccess (EVar "pin") "pinCommit"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "checkout")) (ELit (LString "-q")) (ELit (LString "--detach")) (EFieldAccess (EVar "pin") "pinCommit") (ELit (LString "--"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "HEAD"))))) (ELam ((PVar "out")) (ELet false (PVar "head") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "head") (EFieldAccess (EVar "pin") "pinCommit")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (ELit (LString "--")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.git")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the checkout is at ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ", not the pinned commit")))))))))))))))))
(DTypeSig false "verbatimCheckout" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "verbatimCheckout" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.git/info")))))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.git/info/attributes")))) (ELit (LString "* -filter -text -ident -working-tree-encoding\n")))))))
(DTypeSig false "fetchCommit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "fetchCommit" ((PVar "dir") (PVar "url") (PVar "commit")) (EMatch (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "fetch")) (ELit (LString "-q")) (ELit (LString "--no-tags")) (ELit (LString "--depth")) (ELit (LString "1")) (ELit (LString "--")) (EVar "url") (EVar "commit"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "fetchEverything") (EVar "dir")) (EVar "url")))))
(DTypeSig false "fetchEverything" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "fetchEverything" ((PVar "dir") (PVar "url")) (EBlock (DoLet false false (PVar "refs") (EListLit (ELit (LString "+refs/heads/*:refs/remotes/origin/*")) (ELit (LString "+refs/tags/*:refs/remotes/tags/*")))) (DoExpr (EApp (EApp (EVar "map") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "git") (EVar "dir")) (EBinOp "++" (EListLit (ELit (LString "fetch")) (ELit (LString "-q")) (ELit (LString "--no-tags")) (ELit (LString "--")) (EVar "url")) (EVar "refs")))))))
(DTypeSig false "git" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "git" ((PVar "dir") (PVar "args")) (EApp (EApp (EVar "run") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "gitEnv") (EListLit (ELit (LString "git")) (ELit (LString "-C")) (EVar "dir"))) (EVar "gitConfig")) (EVar "args"))))
(DTypeSig false "gitEnv" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gitEnv" () (EListLit (ELit (LString "-u")) (ELit (LString "GIT_DIR")) (ELit (LString "-u")) (ELit (LString "GIT_WORK_TREE")) (ELit (LString "-u")) (ELit (LString "GIT_INDEX_FILE")) (ELit (LString "-u")) (ELit (LString "GIT_OBJECT_DIRECTORY")) (ELit (LString "-u")) (ELit (LString "GIT_ALTERNATE_OBJECT_DIRECTORIES")) (ELit (LString "GIT_TERMINAL_PROMPT=0")) (ELit (LString "GIT_ALLOW_PROTOCOL=https:ssh:file"))))
(DTypeSig false "gitConfig" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gitConfig" () (EListLit (ELit (LString "-c")) (ELit (LString "protocol.allow=never")) (ELit (LString "-c")) (ELit (LString "protocol.https.allow=always")) (ELit (LString "-c")) (ELit (LString "protocol.ssh.allow=always")) (ELit (LString "-c")) (ELit (LString "protocol.file.allow=always")) (ELit (LString "-c")) (ELit (LString "core.hooksPath=/dev/null")) (ELit (LString "-c")) (ELit (LString "submodule.recurse=false")) (ELit (LString "-c")) (ELit (LString "core.symlinks=false"))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("support" "path") ((mem "hostText" false) (mem "baseOf" false) (mem "dirOf" false) (mem "canonicalOrSelf" false))))
(DUse false (UseGroup ("driver" "load_error") ((mem "LoadError" true) (mem "codedLoadErrorMessage" false))))
(DUse false (UseGroup ("driver" "load_graph") ((mem "packageFaultsOf" false))))
(DUse false (UseGroup ("driver" "search_roots") ((mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "DepSource" true) (mem "PackageError" true) (mem "entryFetched" false) (mem "gitCacheEntry" false) (mem "packageCacheRoot" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("list") ((mem "partition" false) (mem "reverse" false) (mem "zip" false))))
(DUse false (UseGroup ("string") ((mem "endsWith" false) (mem "lines" false) (mem "split" false) (mem "stripSuffix" false) (mem "trimAscii" false))))
(DUse false (UseGroup ("support" "ordmap") ((mem "OrdMap" false) (mem "omEmpty" false) (mem "omFromPairs" false) (mem "omLookup" false))))
(DTypeSig true "fetchHelpText" (TyCon "String"))
(DFunDef false "fetchHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka fetch — Fetch a project's git dependencies into the package cache\n\n")) (ELit (LString "Usage:\n  medaka fetch [<path>]\n\n")) (ELit (LString "  <path>  a file or directory in the project (default: the working directory)\n\n")) (ELit (LString "Makes every `git+<url>#<commit>` dependency of the project, and of the\n")) (ELit (LString "packages they fetch in turn, present in the package cache: the `pkg/`\n")) (ELit (LString "directory of the cache, located as the build cache is (`$MEDAKA_CACHE_DIR`,\n")) (ELit (LString "else `$XDG_CACHE_HOME/medaka`, else `$HOME/.cache/medaka`). An entry holds\n")) (ELit (LString "the repository's tree at the pinned commit and nothing else. A second run\n")) (ELit (LString "fetches nothing. Exit 0 when no dependency is missing, else 1.\n\n")) (ELit (LString "Nothing a package contains runs: only https://, ssh:// and file:// sources\n")) (ELit (LString "reach git, no hook or submodule is used, and git never prompts. A project\n")) (ELit (LString "whose dependencies have any other fault is reported and nothing is fetched.\n")))))
(DTypeSig true "fetchArgSpec" (TyCon "ArgSpec"))
(DFunDef false "fetchArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "fetch"))) (EListLit))))
(DTypeSig true "runFetch" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "runFetch" ((PVar "stdlibDir") (PList)) (EApp (EApp (EVar "fetchProject") (EVar "stdlibDir")) (ELit (LString "."))))
(DFunDef false "runFetch" ((PVar "stdlibDir") (PList (PVar "t"))) (EApp (EApp (EVar "fetchProject") (EVar "stdlibDir")) (EVar "t")))
(DFunDef false "runFetch" (PWild PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka fetch [<path>]")))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "fetchProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "fetchProject" ((PVar "stdlibDir") (PVar "target")) (EMatch (EApp (EVar "statFile") (EVar "target")) (arm (PCon "Err" PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": no such file or directory"))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild PWild)) () (EBlock (DoLet false false (PVar "entry") (EIf (EVar "isDir") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "target")))) (ELit (LString "/medaka.toml"))) (EApp (EVar "inRealDir") (EVar "target")))) (DoExpr (EApp (EApp (EVar "rounds") (EVar "entry")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))))))))
(DTypeSig false "inRealDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "inRealDir" ((PVar "target")) (EBlock (DoLet false false (PVar "dir") (EApp (EVar "canonicalOrSelf") (EIf (EBinOp "==" (EApp (EVar "dirOf") (EVar "target")) (ELit (LString ""))) (ELit (LString "/")) (EApp (EVar "dirOf") (EVar "target"))))) (DoExpr (EIf (EBinOp "==" (EVar "dir") (ELit (LString "/"))) (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "target")))) (ELit (LString ""))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EVar "baseOf") (EVar "target")))) (ELit (LString "")))))))
(DTypeSig false "rounds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "rounds" ((PVar "entry") (PVar "roots")) (ELetGroup ((lgb "go" (clause ((PVar "done") (PVar "made")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EVar "roots")) (arm (PCon "None") () (EApp (EVar "finished") (EVar "done"))) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) () (EMatch (EApp (EApp (EVar "partition") (EVar "isNotFetched")) (EVar "errs")) (arm (PTuple (PAs "missing" (PCons PWild PWild)) (PList)) () (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "l")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EFieldAccess (EVar "l") "dlRoot")))) (EVar "made")))) (EApp (EApp (EDictApp "flatMap") (EVar "notFetchedLine")) (EVar "missing"))) (arm (PList) () (EApp (EApp (EApp (EVar "fetchAll") (EVar "missing")) (EVar "done")) (EVar "made"))) (arm (PVar "empty") () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "l")) (EApp (EVar "ePutStrLn") (EApp (EVar "emptyTreeFault") (EVar "l"))))) (EMethodRef "empty"))) (DoExpr (ELit (LInt 1))))))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "codedLoadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes"))))) (DoExpr (ELit (LInt 1))))))) (arm (PCon "Some" (PVar "other")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "codedLoadErrorMessage") (EVar "other")))) (DoExpr (ELit (LInt 1)))))))) (lgb "fetchAll" (clause ((PVar "missing") (PVar "done") (PVar "made")) (EIf (EApp (EVar "gitPresent") (ELit LUnit)) (EBlock (DoLet false false (PVar "lines") (EApp (EApp (EDictApp "flatMap") (EVar "notFetchedLine")) (EVar "missing"))) (DoLet false false (PVar "results") (EApp (EApp (EMethodRef "map") (EVar "fetchLine")) (EVar "lines"))) (DoLet false false (PVar "fresh") (EApp (EApp (EDictApp "flatMap") (EVar "madeRoot")) (EApp (EApp (EVar "zip") (EVar "lines")) (EVar "results")))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "failureOf")) (EVar "results")) (arm (PList) () (EApp (EApp (EVar "go") (EBinOp "+" (EVar "done") (EApp (EMethodRef "length") (EVar "fresh")))) (EBinOp "++" (EVar "fresh") (EVar "made")))) (arm (PVar "failures") () (EBlock (DoExpr (EApp (EApp (EDictApp "each") (EVar "ePutStrLn")) (EVar "failures"))) (DoExpr (EApp (EApp (EVar "reportRemaining") (EVar "entry")) (EVar "roots")))))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: ")) (EApp (EVar "$core.display") (EVar "noGit"))) (ELit (LString ""))))) (DoExpr (ELit (LInt 1)))))))) (EApp (EApp (EVar "go") (ELit (LInt 0))) (EListLit))))
(DTypeSig true "isNotFetched" (TyFun (TyCon "PackageError") (TyCon "Bool")))
(DFunDef false "isNotFetched" ((PCon "NotFetched" PWild)) (EVar "True"))
(DFunDef false "isNotFetched" (PWild) (EVar "False"))
(DTypeSig false "notFetchedLine" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "DepLine"))))
(DFunDef false "notFetchedLine" ((PCon "NotFetched" (PVar "l"))) (EListLit (EVar "l")))
(DFunDef false "notFetchedLine" (PWild) (EListLit))
(DTypeSig false "madeRoot" (TyFun (TyTuple (TyCon "DepLine") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "madeRoot" ((PTuple (PVar "l") (PCon "Ok" (PCon "Made")))) (EListLit (EFieldAccess (EVar "l") "dlRoot")))
(DFunDef false "madeRoot" (PWild) (EListLit))
(DTypeSig false "emptyTreeFault" (TyFun (TyCon "DepLine") (TyCon "String")))
(DFunDef false "emptyTreeFault" ((PVar "l")) (EApp (EApp (EVar "fetchFault") (EVar "l")) (ELit (LString "the commit's tree is empty, so there is nothing to put in the cache"))))
(DTypeSig false "failureOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failureOf" ((PCon "Err" (PVar "msg"))) (EListLit (EVar "msg")))
(DFunDef false "failureOf" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig false "reportRemaining" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "reportRemaining" ((PVar "entry") (PVar "roots")) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EVar "roots")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "ePutStrLn") (EApp (EVar "codedLoadErrorMessage") (EVar "e")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "finished" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "finished" ((PLit (LInt 0))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka fetch: nothing to fetch.")))) (DoExpr (ELit (LInt 0)))))
(DFunDef false "finished" ((PVar "n")) (EBlock (DoLet false false (PVar "cache") (EApp (EApp (EVar "optionOr") (ELit (LString "the package cache"))) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: fetched ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " into "))) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "."))))) (DoExpr (ELit (LInt 0)))))
(DTypeSig true "remoteRefs" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))))
(DFunDef false "remoteRefs" ((PVar "url")) (EMatch (EApp (EVar "packageCacheRoot") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "no cache directory applies")))) (arm (PCon "Some" (PVar "pkg")) () (EIf (EApp (EVar "gitPresent") (ELit LUnit)) (EApp (EApp (EMethodRef "map") (EVar "peeled")) (EApp (EApp (EVar "inScratch") (EVar "pkg")) (ELam ((PVar "dir")) (EApp (EApp (EVar "listRefs") (EVar "dir")) (EVar "url"))))) (EApp (EVar "Err") (EVar "noGit"))))))
(DTypeSig false "listRefs" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "listRefs" ((PVar "dir") (PVar "url")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "init")) (ELit (LString "-q")) (ELit (LString "--template="))))) (ELam (PWild) (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "ls-remote")) (ELit (LString "--")) (EVar "url"))))))
(DTypeSig false "noGit" (TyCon "String"))
(DFunDef false "noGit" () (ELit (LString "`git` is not installed, or is not on PATH; it is what fetches a git dependency.")))
(DTypeSig false "peeled" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "peeled" ((PVar "out")) (EBlock (DoLet false false (PVar "pairs") (EApp (EApp (EDictApp "flatMap") (EVar "refPair")) (EApp (EVar "lines") (EVar "out")))) (DoLet false false (PVar "tagged") (EApp (EApp (EVar "omFromPairs") (EApp (EVar "reverse") (EApp (EApp (EDictApp "flatMap") (EVar "peeledPair")) (EVar "pairs")))) (EVar "omEmpty"))) (DoExpr (EApp (EApp (EDictApp "flatMap") (EApp (EVar "keepRef") (EVar "tagged"))) (EVar "pairs")))))
(DTypeSig false "refPair" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "refPair" ((PVar "line")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "line")) (arm (PList (PVar "commit") (PVar "name")) () (EListLit (ETuple (EVar "name") (EVar "commit")))) (arm PWild () (EListLit))))
(DTypeSig false "peeledPair" (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String")))))
(DFunDef false "peeledPair" ((PTuple (PVar "name") (PVar "commit"))) (EMatch (EApp (EApp (EVar "stripSuffix") (ELit (LString "^{}"))) (EVar "name")) (arm (PCon "Some" (PVar "tag")) () (EListLit (ETuple (EVar "tag") (EVar "commit")))) (arm (PCon "None") () (EListLit))))
(DTypeSig false "keepRef" (TyFun (TyApp (TyCon "OrdMap") (TyCon "String")) (TyFun (TyTuple (TyCon "String") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))))))
(DFunDef false "keepRef" ((PVar "tagged") (PTuple (PVar "name") (PVar "commit"))) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString "^{}"))) (EVar "name")) (EListLit) (EListLit (ETuple (EVar "name") (EApp (EApp (EVar "optionOr") (EVar "commit")) (EApp (EApp (EVar "omLookup") (EVar "name")) (EVar "tagged")))))))
(DTypeSig true "fetchEntry" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "fetchEntry" ((PVar "url") (PVar "commit")) (EMatch (EApp (EVar "packageCacheRoot") (ELit LUnit)) (arm (PCon "None") () (EApp (EVar "Err") (ELit (LString "no cache directory applies")))) (arm (PCon "Some" (PVar "pkg")) () (EBlock (DoLet false false (PVar "entry") (EApp (EApp (EApp (EVar "gitCacheEntry") (EVar "pkg")) (EVar "url")) (EVar "commit"))) (DoExpr (EIf (EApp (EVar "gitPresent") (ELit LUnit)) (EApp (EApp (EMethodRef "map") (ELam (PWild) (EVar "entry"))) (EApp (EApp (EVar "prepare") (EVar "pkg")) (ERecordCreate "Pin" ((fa "pinUrl" (EVar "url")) (fa "pinCommit" (EVar "commit")) (fa "pinEntry" (EVar "entry")))))) (EApp (EVar "Err") (EVar "noGit"))))))))
(DTypeSig false "gitPresent" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "gitPresent" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DData Private "Pin" () ((variant "Pin" (ConNamed (field "pinUrl" (TyCon "String")) (field "pinCommit" (TyCon "String")) (field "pinEntry" (TyCon "String"))))) ())
(DData Private "Fetched" () ((variant "Made" (ConPos)) (variant "AlreadyThere" (ConPos))) ())
(DTypeSig false "fetchFault" (TyFun (TyCon "DepLine") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "fetchFault" ((PVar "l") (PVar "why")) (EMatch (EFieldAccess (EVar "l") "dlSource") (arm (PCon "GitSource" (PVar "url") (PVar "commit")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: could not fetch `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "`: commit "))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: could not fetch `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "`: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))
(DTypeSig false "fetchLine" (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched")))))
(DFunDef false "fetchLine" ((PVar "l")) (EMatch (ETuple (EFieldAccess (EVar "l") "dlSource") (EApp (EVar "packageCacheRoot") (ELit LUnit))) (arm (PTuple (PCon "GitSource" (PVar "url") (PVar "commit")) (PCon "Some" (PVar "pkg"))) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: fetching `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString ")"))))) (DoExpr (EMatch (EApp (EApp (EVar "prepare") (EVar "pkg")) (ERecordCreate "Pin" ((fa "pinUrl" (EVar "url")) (fa "pinCommit" (EVar "commit")) (fa "pinEntry" (EFieldAccess (EVar "l") "dlRoot"))))) (arm (PCon "Ok" (PVar "made")) () (EApp (EVar "Ok") (EVar "made"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EApp (EApp (EVar "fetchFault") (EVar "l")) (EVar "why")))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is not a git source with a cache directory")))))))
(DTypeSig false "prepare" (TyFun (TyCon "String") (TyFun (TyCon "Pin") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "prepare" ((PVar "pkg") (PVar "pin")) (EApp (EApp (EVar "tidyRepoDir") (EFieldAccess (EVar "pin") "pinEntry")) (EApp (EApp (EVar "inScratch") (EVar "pkg")) (ELam ((PVar "scratch")) (EApp (EApp (EVar "madeIn") (EVar "scratch")) (EVar "pin"))))))
(DTypeSig false "tidyRepoDir" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "tidyRepoDir" ((PVar "entry") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "removeEmpty") (EApp (EVar "dirOf") (EVar "entry")))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidyRepoDir" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "removeEmpty" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "removeEmpty" ((PVar "dir")) (EMatch (EApp (EApp (EVar "run") (ELit (LString "rmdir"))) (EListLit (ELit (LString "--")) (EVar "dir"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "inScratch" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "inScratch" ((PVar "pkg") (PVar "body")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EVar "pkg")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/.fetch@XXXXXXXX")))))) (ELam ((PVar "out")) (EApp (EApp (EVar "ranIn") (EApp (EVar "trimAscii") (EVar "out"))) (EVar "body")))))))
(DTypeSig false "ranIn" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a")))) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyVar "a"))))))
(DFunDef false "ranIn" ((PVar "scratch") (PVar "body")) (EBlock (DoLet false false (PVar "result") (EApp (EVar "body") (EVar "scratch"))) (DoExpr (EApp (EDictApp "discard") (EVar "scratch"))) (DoExpr (EVar "result"))))
(DTypeSig false "madeIn" (TyFun (TyCon "String") (TyFun (TyCon "Pin") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "madeIn" ((PVar "scratch") (PVar "pin")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "fillScratch") (EVar "scratch")) (EVar "pin"))) (ELam (PWild) (EApp (EApp (EVar "place") (EVar "scratch")) (EFieldAccess (EVar "pin") "pinEntry")))))
(DTypeSig false "discard" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "discard" ((PVar "dir")) (EMatch (EApp (EApp (EVar "run") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (ELit (LString "--")) (EVar "dir"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "run" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "run" ((PVar "program") (PVar "argv")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "argv"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PTuple (PVar "code") (PVar "out") (PVar "err")) () (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (EApp (EVar "Ok") (EVar "out")) (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err")))))))))
(DTypeSig false "place" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "place" ((PVar "scratch") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "chmod"))) (EListLit (ELit (LString "755")) (ELit (LString "--")) (EVar "scratch")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "find"))) (EListLit (EVar "scratch") (ELit (LString "-type")) (ELit (LString "f")) (ELit (LString "-exec")) (ELit (LString "chmod")) (ELit (LString "a-w")) (ELit (LString "--")) (ELit (LString "{}")) (ELit (LString "+"))))) (ELam (PWild) (EApp (EApp (EVar "placeAt") (EVar "scratch")) (EVar "entry")))))))
(DTypeSig false "placeAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Fetched"))))))
(DFunDef false "placeAt" ((PVar "scratch") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PVar "attempts")) (EMatch (EApp (EApp (EVar "renameInto") (EVar "scratch")) (EVar "entry")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "Made"))) (arm (PCon "Err" (PVar "why")) () (EIf (EApp (EVar "entryFetched") (EVar "entry")) (EApp (EVar "Ok") (EVar "AlreadyThere")) (EIf (EBinOp ">" (EVar "attempts") (ELit (LInt 1))) (EApp (EVar "go") (EBinOp "-" (EVar "attempts") (ELit (LInt 1)))) (EApp (EVar "Err") (EVar "why"))))))))) (EApp (EVar "go") (ELit (LInt 8)))))
(DTypeSig false "renameInto" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "renameInto" ((PVar "scratch") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EApp (EVar "dirOf") (EVar "entry"))))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EApp (EVar "rename") (EVar "scratch")) (EVar "entry"))))))
(DTypeSig false "fillScratch" (TyFun (TyCon "String") (TyFun (TyCon "Pin") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "fillScratch" ((PVar "dir") (PVar "pin")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "init")) (ELit (LString "-q")) (ELit (LString "--template="))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "verbatimCheckout") (EVar "dir"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fetchCommit") (EVar "dir")) (EFieldAccess (EVar "pin") "pinUrl")) (EFieldAccess (EVar "pin") "pinCommit"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "checkout")) (ELit (LString "-q")) (ELit (LString "--detach")) (EFieldAccess (EVar "pin") "pinCommit") (ELit (LString "--"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "HEAD"))))) (ELam ((PVar "out")) (ELet false (PVar "head") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "head") (EFieldAccess (EVar "pin") "pinCommit")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (ELit (LString "--")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.git")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the checkout is at ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ", not the pinned commit")))))))))))))))))
(DTypeSig false "verbatimCheckout" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))
(DFunDef false "verbatimCheckout" ((PVar "dir")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.git/info")))))) (ELam (PWild) (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EApp (EVar "writeFile") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.git/info/attributes")))) (ELit (LString "* -filter -text -ident -working-tree-encoding\n")))))))
(DTypeSig false "fetchCommit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "fetchCommit" ((PVar "dir") (PVar "url") (PVar "commit")) (EMatch (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "fetch")) (ELit (LString "-q")) (ELit (LString "--no-tags")) (ELit (LString "--depth")) (ELit (LString "1")) (ELit (LString "--")) (EVar "url") (EVar "commit"))) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (ELit LUnit))) (arm (PCon "Err" PWild) () (EApp (EApp (EVar "fetchEverything") (EVar "dir")) (EVar "url")))))
(DTypeSig false "fetchEverything" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "fetchEverything" ((PVar "dir") (PVar "url")) (EBlock (DoLet false false (PVar "refs") (EListLit (ELit (LString "+refs/heads/*:refs/remotes/origin/*")) (ELit (LString "+refs/tags/*:refs/remotes/tags/*")))) (DoExpr (EApp (EApp (EMethodRef "map") (ELam (PWild) (ELit LUnit))) (EApp (EApp (EVar "git") (EVar "dir")) (EBinOp "++" (EListLit (ELit (LString "fetch")) (ELit (LString "-q")) (ELit (LString "--no-tags")) (ELit (LString "--")) (EVar "url")) (EVar "refs")))))))
(DTypeSig false "git" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "git" ((PVar "dir") (PVar "args")) (EApp (EApp (EVar "run") (ELit (LString "env"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "gitEnv") (EListLit (ELit (LString "git")) (ELit (LString "-C")) (EVar "dir"))) (EVar "gitConfig")) (EVar "args"))))
(DTypeSig false "gitEnv" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gitEnv" () (EListLit (ELit (LString "-u")) (ELit (LString "GIT_DIR")) (ELit (LString "-u")) (ELit (LString "GIT_WORK_TREE")) (ELit (LString "-u")) (ELit (LString "GIT_INDEX_FILE")) (ELit (LString "-u")) (ELit (LString "GIT_OBJECT_DIRECTORY")) (ELit (LString "-u")) (ELit (LString "GIT_ALTERNATE_OBJECT_DIRECTORIES")) (ELit (LString "GIT_TERMINAL_PROMPT=0")) (ELit (LString "GIT_ALLOW_PROTOCOL=https:ssh:file"))))
(DTypeSig false "gitConfig" (TyApp (TyCon "List") (TyCon "String")))
(DFunDef false "gitConfig" () (EListLit (ELit (LString "-c")) (ELit (LString "protocol.allow=never")) (ELit (LString "-c")) (ELit (LString "protocol.https.allow=always")) (ELit (LString "-c")) (ELit (LString "protocol.ssh.allow=always")) (ELit (LString "-c")) (ELit (LString "protocol.file.allow=always")) (ELit (LString "-c")) (ELit (LString "core.hooksPath=/dev/null")) (ELit (LString "-c")) (ELit (LString "submodule.recurse=false")) (ELit (LString "-c")) (ELit (LString "core.symlinks=false"))))
