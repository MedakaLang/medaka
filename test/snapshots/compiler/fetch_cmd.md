# META
source_lines=286
stages=DESUGAR,MARK
# SOURCE
{- fetch_cmd.mdk: `medaka fetch [<path>]`, the one verb that fills the package
   cache.

   The work list is the project's package graph: every git line it reports
   not fetched.  An entry is made in a directory of its own under the
   cache's `pkg/`, checked against the pinned commit, stripped of `.git` and
   renamed into place, so no other verb ever sees half of one.  The graph is
   read again after each round, because a fetched package may declare git
   lines of its own.

   Nothing from a package runs: only `https://`, `ssh://` and `file://`
   sources reach `git` (the reader rejects the rest, and `git` is told the same),
   the source follows `--`, no submodule is updated, no hook runs and nothing
   prompts. -}

import driver.loader.{
  LoadError(..), loadErrorMessage, packageFaultsOf, targetSearchRoots
}
import driver.package_graph.{
  DepLine(..), DepSource(..), PackageError(..), entryFetched, packageCacheRoot
}
import list.{partition}
import string.{trimAscii}
import support.path.{dirOf}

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
    let path = canonicalizePath target
    let entry = if isDir then "\{path}/medaka.toml" else path
    rounds entry (targetSearchRoots stdlibDir entry)

-- Read the graph, fetch what it lacks, and read it again until it lacks
-- nothing.  A graph with a fault other than a missing entry is printed whole
-- and nothing is fetched into it.
rounds : String -> List String -> <IO> Int
rounds entry roots = go 0
  where
    -- [done] is the number of entries made so far.
    go done = match packageFaultsOf entry roots
      None => finished done
      Some (LoadPackages errs notes) => match partition isNotFetched errs
        (missing@(_ :: _), []) => fetchAll missing done
        _ =>
          ePutStrLn (loadErrorMessage (LoadPackages errs notes))
          1
      Some other =>
        ePutStrLn (loadErrorMessage other)
        1
    fetchAll missing done =
      if gitPresent () then
        let results = map fetchLine (flatMap notFetchedLine missing)
        let fresh = fold (n r => n + madeOne r) 0 results
        match flatMap failureOf results
          [] => go (done + fresh)
          failures =>
            traverseUnit ePutStrLn failures
            reportRemaining entry roots
      else
        ePutStrLn
          "medaka fetch: `git` is not installed, or is not on PATH; it is what fetches a git dependency."
        1

isNotFetched : PackageError -> Bool
isNotFetched (NotFetched _) = True
isNotFetched _ = False

notFetchedLine : PackageError -> List DepLine
notFetchedLine (NotFetched l) = [l]
notFetchedLine _ = []

madeOne : Result String Bool -> Int
madeOne (Ok True) = 1
madeOne _ = 0

failureOf : Result String Bool -> List String
failureOf (Err msg) = [msg]
failureOf (Ok _) = []

traverseUnit : (a -> <IO> Unit) -> List a -> <IO> Unit
traverseUnit _ [] = ()
traverseUnit f (x :: xs) =
  f x
  traverseUnit f xs

-- The faults a failed fetch left, worded as `check` words them.
reportRemaining : String -> List String -> <IO> Int
reportRemaining entry roots =
  match packageFaultsOf entry roots
    Some e => ePutStrLn (loadErrorMessage e)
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

-- Whether `git` can be started.
gitPresent : Unit -> <IO> Bool
gitPresent _ = match runCommand "git" ["--version"]
  Ok (0, _, _) => True
  _ => False

-- `Ok True` when this run made the entry of [l], `Ok False` when it was there
-- already (another fetch made it first), `Err` with what to tell the user.
fetchLine : DepLine -> <IO> Result String Bool
fetchLine l = match (l.dlSource, packageCacheRoot ())
  (GitSource url commit, Some pkg) =>
    putStrLn "medaka fetch: fetching `\{l.dlName}` (\{l.dlPath})"
    match prepare pkg url commit l.dlRoot
      Ok made => Ok made
      Err why =>
        Err
          "medaka fetch: could not fetch `\{l.dlName}`: commit \{commit} of \{url}: \{why}"
  _ =>
    Err "medaka fetch: `\{l.dlName}` is not a git source with a cache directory"

-- Make the cache entry [entry] of [commit] of the repository at [url], in a
-- directory of its own under the package cache [pkg].  Only a line the graph
-- reports not fetched comes here, so whether the entry is there is not asked
-- again; an empty directory in its place is replaced.
prepare : String -> String -> String -> String -> <IO> Result String Bool
prepare pkg url commit entry = do
  run "mkdir" ["-p", "--", pkg]
  out <- run "mktemp" ["-d", "\{pkg}/.fetch@XXXXXXXX"]
  tidyRepoDir entry (inScratch (trimAscii out) url commit entry)

-- [result] of a fetch of [entry], and when it failed the directory of its
-- repository removed if it holds nothing, so that a failure leaves no debris in
-- the cache.  `rmdir` refuses a directory that holds an entry.
tidyRepoDir : String -> Result String Bool -> <IO> Result String Bool
tidyRepoDir entry (Err why) =
  removeEmpty (dirOf entry)
  Err why
tidyRepoDir _ done = done

removeEmpty : String -> <IO> Unit
removeEmpty dir = match run "rmdir" ["--", dir]
  Ok _ => ()
  Err _ => ()

-- Make the entry in [scratch] and put it in place, and leave nothing of
-- [scratch] behind.  Its name holds a character that a cache entry's
-- repository segment never does, so it cannot be mistaken for an entry.
inScratch : String -> String -> String -> String -> <IO> Result String Bool
inScratch scratch url commit entry =
  let result = madeIn scratch url commit entry
  discard scratch
  result

madeIn : String -> String -> String -> String -> <IO> Result String Bool
madeIn scratch url commit entry = do
  fillScratch scratch url commit
  place scratch entry

discard : String -> <IO> Unit
discard dir = match run "rm" ["-rf", "--", dir]
  Ok _ => ()
  Err _ => ()

-- The standard output of [program] run with [argv], or why it failed: its
-- standard error, or the host's message when it could not be started.
run : String -> List String -> <IO> Result String String
run program argv = match runCommand program argv
  Ok (0, out, _) => Ok out
  Ok (_, _, err) => Err (trimAscii err)
  Err e => Err e

-- Rename the finished scratch tree to [entry].  A rename that fails because the
-- entry is now fetched means another fetch made it first.
place : String -> String -> <IO> Result String Bool
place scratch entry = do
  run "chmod" ["755", "--", scratch]
  placeAt scratch entry

-- The repository's directory is made at the rename and again at the retry,
-- because another fetch of the same repository that failed removes it when it
-- is empty, which can be between the two.
placeAt : String -> String -> <IO> Result String Bool
placeAt scratch entry = go 2
  where
    go attempts = match renameInto scratch entry
      Ok _ => Ok True
      Err why =>
        if entryFetched entry then
          Ok False
        else if attempts > 1 then
          go (attempts - 1)
        else
          Err why

renameInto : String -> String -> <IO> Result String Unit
renameInto scratch entry = do
  run "mkdir" ["-p", "--", dirOf entry]
  rename scratch entry

-- The tree of [commit] of [url] in [dir], and no `.git`.  The commit may be one
-- that no branch points at, which a server may refuse to send by itself; then
-- every branch and tag is fetched and the commit looked for among them.
fillScratch : String -> String -> String -> <IO> Result String Unit
fillScratch dir url commit = do
  git dir ["init", "-q", "--template="]
  fetchCommit dir url commit
  git dir ["checkout", "-q", "--detach", commit, "--"]
  out <- git dir ["rev-parse", "HEAD"]
  let head = trimAscii out
  if head == commit then do
    run "rm" ["-rf", "--", "\{dir}/.git"]
    Ok ()
  else
    Err "the checkout is at \{head}, not the pinned commit"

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
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "loadErrorMessage" false) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "DepSource" true) (mem "PackageError" true) (mem "entryFetched" false) (mem "packageCacheRoot" false))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DTypeSig true "runFetch" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "runFetch" ((PVar "stdlibDir") (PList)) (EApp (EApp (EVar "fetchProject") (EVar "stdlibDir")) (ELit (LString "."))))
(DFunDef false "runFetch" ((PVar "stdlibDir") (PList (PVar "t"))) (EApp (EApp (EVar "fetchProject") (EVar "stdlibDir")) (EVar "t")))
(DFunDef false "runFetch" (PWild PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka fetch [<path>]")))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "fetchProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "fetchProject" ((PVar "stdlibDir") (PVar "target")) (EMatch (EApp (EVar "statFile") (EVar "target")) (arm (PCon "Err" PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": no such file or directory"))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild PWild)) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "canonicalizePath") (EVar "target"))) (DoLet false false (PVar "entry") (EIf (EVar "isDir") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/medaka.toml"))) (EVar "path"))) (DoExpr (EApp (EApp (EVar "rounds") (EVar "entry")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))))))))
(DTypeSig false "rounds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "rounds" ((PVar "entry") (PVar "roots")) (ELetGroup ((lgb "go" (clause ((PVar "done")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EVar "roots")) (arm (PCon "None") () (EApp (EVar "finished") (EVar "done"))) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) () (EMatch (EApp (EApp (EVar "partition") (EVar "isNotFetched")) (EVar "errs")) (arm (PTuple (PAs "missing" (PCons PWild PWild)) (PList)) () (EApp (EApp (EVar "fetchAll") (EVar "missing")) (EVar "done"))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes"))))) (DoExpr (ELit (LInt 1))))))) (arm (PCon "Some" (PVar "other")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EVar "other")))) (DoExpr (ELit (LInt 1)))))))) (lgb "fetchAll" (clause ((PVar "missing") (PVar "done")) (EIf (EApp (EVar "gitPresent") (ELit LUnit)) (EBlock (DoLet false false (PVar "results") (EApp (EApp (EVar "map") (EVar "fetchLine")) (EApp (EApp (EVar "flatMap") (EVar "notFetchedLine")) (EVar "missing")))) (DoLet false false (PVar "fresh") (EApp (EApp (EApp (EVar "fold") (ELam ((PVar "n") (PVar "r")) (EBinOp "+" (EVar "n") (EApp (EVar "madeOne") (EVar "r"))))) (ELit (LInt 0))) (EVar "results"))) (DoExpr (EMatch (EApp (EApp (EVar "flatMap") (EVar "failureOf")) (EVar "results")) (arm (PList) () (EApp (EVar "go") (EBinOp "+" (EVar "done") (EVar "fresh")))) (arm (PVar "failures") () (EBlock (DoExpr (EApp (EApp (EVar "traverseUnit") (EVar "ePutStrLn")) (EVar "failures"))) (DoExpr (EApp (EApp (EVar "reportRemaining") (EVar "entry")) (EVar "roots")))))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka fetch: `git` is not installed, or is not on PATH; it is what fetches a git dependency.")))) (DoExpr (ELit (LInt 1)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "isNotFetched" (TyFun (TyCon "PackageError") (TyCon "Bool")))
(DFunDef false "isNotFetched" ((PCon "NotFetched" PWild)) (EVar "True"))
(DFunDef false "isNotFetched" (PWild) (EVar "False"))
(DTypeSig false "notFetchedLine" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "DepLine"))))
(DFunDef false "notFetchedLine" ((PCon "NotFetched" (PVar "l"))) (EListLit (EVar "l")))
(DFunDef false "notFetchedLine" (PWild) (EListLit))
(DTypeSig false "madeOne" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "madeOne" ((PCon "Ok" (PCon "True"))) (ELit (LInt 1)))
(DFunDef false "madeOne" (PWild) (ELit (LInt 0)))
(DTypeSig false "failureOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failureOf" ((PCon "Err" (PVar "msg"))) (EListLit (EVar "msg")))
(DFunDef false "failureOf" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig false "traverseUnit" (TyFun (TyFun (TyVar "a") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "traverseUnit" (PWild (PList)) (ELit LUnit))
(DFunDef false "traverseUnit" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBlock (DoExpr (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "traverseUnit") (EVar "f")) (EVar "xs")))))
(DTypeSig false "reportRemaining" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "reportRemaining" ((PVar "entry") (PVar "roots")) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EVar "roots")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EVar "e")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "finished" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "finished" ((PLit (LInt 0))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka fetch: nothing to fetch.")))) (DoExpr (ELit (LInt 0)))))
(DFunDef false "finished" ((PVar "n")) (EBlock (DoLet false false (PVar "cache") (EApp (EApp (EVar "optionOr") (ELit (LString "the package cache"))) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: fetched ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " into "))) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "."))))) (DoExpr (ELit (LInt 0)))))
(DTypeSig false "gitPresent" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "gitPresent" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "fetchLine" (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "fetchLine" ((PVar "l")) (EMatch (ETuple (EFieldAccess (EVar "l") "dlSource") (EApp (EVar "packageCacheRoot") (ELit LUnit))) (arm (PTuple (PCon "GitSource" (PVar "url") (PVar "commit")) (PCon "Some" (PVar "pkg"))) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: fetching `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString ")"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "pkg")) (EVar "url")) (EVar "commit")) (EFieldAccess (EVar "l") "dlRoot")) (arm (PCon "Ok" (PVar "made")) () (EApp (EVar "Ok") (EVar "made"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: could not fetch `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "`: commit "))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is not a git source with a cache directory")))))))
(DTypeSig false "prepare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "prepare" ((PVar "pkg") (PVar "url") (PVar "commit") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EVar "pkg")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/.fetch@XXXXXXXX")))))) (ELam ((PVar "out")) (EApp (EApp (EVar "tidyRepoDir") (EVar "entry")) (EApp (EApp (EApp (EApp (EVar "inScratch") (EApp (EVar "trimAscii") (EVar "out"))) (EVar "url")) (EVar "commit")) (EVar "entry"))))))))
(DTypeSig false "tidyRepoDir" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "tidyRepoDir" ((PVar "entry") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "removeEmpty") (EApp (EVar "dirOf") (EVar "entry")))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidyRepoDir" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "removeEmpty" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "removeEmpty" ((PVar "dir")) (EMatch (EApp (EApp (EVar "run") (ELit (LString "rmdir"))) (EListLit (ELit (LString "--")) (EVar "dir"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "inScratch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "inScratch" ((PVar "scratch") (PVar "url") (PVar "commit") (PVar "entry")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EVar "madeIn") (EVar "scratch")) (EVar "url")) (EVar "commit")) (EVar "entry"))) (DoExpr (EApp (EVar "discard") (EVar "scratch"))) (DoExpr (EVar "result"))))
(DTypeSig false "madeIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "madeIn" ((PVar "scratch") (PVar "url") (PVar "commit") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fillScratch") (EVar "scratch")) (EVar "url")) (EVar "commit"))) (ELam (PWild) (EApp (EApp (EVar "place") (EVar "scratch")) (EVar "entry")))))
(DTypeSig false "discard" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "discard" ((PVar "dir")) (EMatch (EApp (EApp (EVar "run") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (ELit (LString "--")) (EVar "dir"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "run" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "run" ((PVar "program") (PVar "argv")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "argv")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig false "place" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "place" ((PVar "scratch") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "chmod"))) (EListLit (ELit (LString "755")) (ELit (LString "--")) (EVar "scratch")))) (ELam (PWild) (EApp (EApp (EVar "placeAt") (EVar "scratch")) (EVar "entry")))))
(DTypeSig false "placeAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "placeAt" ((PVar "scratch") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PVar "attempts")) (EMatch (EApp (EApp (EVar "renameInto") (EVar "scratch")) (EVar "entry")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "True"))) (arm (PCon "Err" (PVar "why")) () (EIf (EApp (EVar "entryFetched") (EVar "entry")) (EApp (EVar "Ok") (EVar "False")) (EIf (EBinOp ">" (EVar "attempts") (ELit (LInt 1))) (EApp (EVar "go") (EBinOp "-" (EVar "attempts") (ELit (LInt 1)))) (EApp (EVar "Err") (EVar "why"))))))))) (EApp (EVar "go") (ELit (LInt 2)))))
(DTypeSig false "renameInto" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "renameInto" ((PVar "scratch") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EApp (EVar "dirOf") (EVar "entry"))))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "scratch")) (EVar "entry")))))
(DTypeSig false "fillScratch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "fillScratch" ((PVar "dir") (PVar "url") (PVar "commit")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "init")) (ELit (LString "-q")) (ELit (LString "--template="))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fetchCommit") (EVar "dir")) (EVar "url")) (EVar "commit"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "checkout")) (ELit (LString "-q")) (ELit (LString "--detach")) (EVar "commit") (ELit (LString "--"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "HEAD"))))) (ELam ((PVar "out")) (ELet false (PVar "head") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "head") (EVar "commit")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (ELit (LString "--")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.git")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the checkout is at ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ", not the pinned commit")))))))))))))))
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
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "loadErrorMessage" false) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepLine" true) (mem "DepSource" true) (mem "PackageError" true) (mem "entryFetched" false) (mem "packageCacheRoot" false))))
(DUse false (UseGroup ("list") ((mem "partition" false))))
(DUse false (UseGroup ("string") ((mem "trimAscii" false))))
(DUse false (UseGroup ("support" "path") ((mem "dirOf" false))))
(DTypeSig true "runFetch" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "runFetch" ((PVar "stdlibDir") (PList)) (EApp (EApp (EVar "fetchProject") (EVar "stdlibDir")) (ELit (LString "."))))
(DFunDef false "runFetch" ((PVar "stdlibDir") (PList (PVar "t"))) (EApp (EApp (EVar "fetchProject") (EVar "stdlibDir")) (EVar "t")))
(DFunDef false "runFetch" (PWild PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "Usage: medaka fetch [<path>]")))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "fetchProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "fetchProject" ((PVar "stdlibDir") (PVar "target")) (EMatch (EApp (EVar "statFile") (EVar "target")) (arm (PCon "Err" PWild) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: ")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString ": no such file or directory"))))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" (PTuple PWild (PVar "isDir") PWild PWild)) () (EBlock (DoLet false false (PVar "path") (EApp (EVar "canonicalizePath") (EVar "target"))) (DoLet false false (PVar "entry") (EIf (EVar "isDir") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/medaka.toml"))) (EVar "path"))) (DoExpr (EApp (EApp (EVar "rounds") (EVar "entry")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))))))))
(DTypeSig false "rounds" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "rounds" ((PVar "entry") (PVar "roots")) (ELetGroup ((lgb "go" (clause ((PVar "done")) (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EVar "roots")) (arm (PCon "None") () (EApp (EVar "finished") (EVar "done"))) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) () (EMatch (EApp (EApp (EVar "partition") (EVar "isNotFetched")) (EVar "errs")) (arm (PTuple (PAs "missing" (PCons PWild PWild)) (PList)) () (EApp (EApp (EVar "fetchAll") (EVar "missing")) (EVar "done"))) (arm PWild () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes"))))) (DoExpr (ELit (LInt 1))))))) (arm (PCon "Some" (PVar "other")) () (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EVar "other")))) (DoExpr (ELit (LInt 1)))))))) (lgb "fetchAll" (clause ((PVar "missing") (PVar "done")) (EIf (EApp (EVar "gitPresent") (ELit LUnit)) (EBlock (DoLet false false (PVar "results") (EApp (EApp (EMethodRef "map") (EVar "fetchLine")) (EApp (EApp (EDictApp "flatMap") (EVar "notFetchedLine")) (EVar "missing")))) (DoLet false false (PVar "fresh") (EApp (EApp (EApp (EMethodRef "fold") (ELam ((PVar "n") (PVar "r")) (EBinOp "+" (EVar "n") (EApp (EVar "madeOne") (EVar "r"))))) (ELit (LInt 0))) (EVar "results"))) (DoExpr (EMatch (EApp (EApp (EDictApp "flatMap") (EVar "failureOf")) (EVar "results")) (arm (PList) () (EApp (EVar "go") (EBinOp "+" (EVar "done") (EVar "fresh")))) (arm (PVar "failures") () (EBlock (DoExpr (EApp (EApp (EVar "traverseUnit") (EVar "ePutStrLn")) (EVar "failures"))) (DoExpr (EApp (EApp (EVar "reportRemaining") (EVar "entry")) (EVar "roots")))))))) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka fetch: `git` is not installed, or is not on PATH; it is what fetches a git dependency.")))) (DoExpr (ELit (LInt 1)))))))) (EApp (EVar "go") (ELit (LInt 0)))))
(DTypeSig false "isNotFetched" (TyFun (TyCon "PackageError") (TyCon "Bool")))
(DFunDef false "isNotFetched" ((PCon "NotFetched" PWild)) (EVar "True"))
(DFunDef false "isNotFetched" (PWild) (EVar "False"))
(DTypeSig false "notFetchedLine" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyCon "DepLine"))))
(DFunDef false "notFetchedLine" ((PCon "NotFetched" (PVar "l"))) (EListLit (EVar "l")))
(DFunDef false "notFetchedLine" (PWild) (EListLit))
(DTypeSig false "madeOne" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")) (TyCon "Int")))
(DFunDef false "madeOne" ((PCon "Ok" (PCon "True"))) (ELit (LInt 1)))
(DFunDef false "madeOne" (PWild) (ELit (LInt 0)))
(DTypeSig false "failureOf" (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")) (TyApp (TyCon "List") (TyCon "String"))))
(DFunDef false "failureOf" ((PCon "Err" (PVar "msg"))) (EListLit (EVar "msg")))
(DFunDef false "failureOf" ((PCon "Ok" PWild)) (EListLit))
(DTypeSig false "traverseUnit" (TyFun (TyFun (TyVar "a") (TyEffect ("IO") None (TyCon "Unit"))) (TyFun (TyApp (TyCon "List") (TyVar "a")) (TyEffect ("IO") None (TyCon "Unit")))))
(DFunDef false "traverseUnit" (PWild (PList)) (ELit LUnit))
(DFunDef false "traverseUnit" ((PVar "f") (PCons (PVar "x") (PVar "xs"))) (EBlock (DoExpr (EApp (EVar "f") (EVar "x"))) (DoExpr (EApp (EApp (EVar "traverseUnit") (EVar "f")) (EVar "xs")))))
(DTypeSig false "reportRemaining" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "reportRemaining" ((PVar "entry") (PVar "roots")) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EVar "roots")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EVar "e")))) (arm (PCon "None") () (ELit LUnit)))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "finished" (TyFun (TyCon "Int") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "finished" ((PLit (LInt 0))) (EBlock (DoExpr (EApp (EVar "putStrLn") (ELit (LString "medaka fetch: nothing to fetch.")))) (DoExpr (ELit (LInt 0)))))
(DFunDef false "finished" ((PVar "n")) (EBlock (DoLet false false (PVar "cache") (EApp (EApp (EVar "optionOr") (ELit (LString "the package cache"))) (EApp (EVar "packageCacheRoot") (ELit LUnit)))) (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: fetched ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " into "))) (EApp (EVar "$core.display") (EVar "cache"))) (ELit (LString "."))))) (DoExpr (ELit (LInt 0)))))
(DTypeSig false "gitPresent" (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "gitPresent" (PWild) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EListLit (ELit (LString "--version")))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) PWild PWild)) () (EVar "True")) (arm PWild () (EVar "False"))))
(DTypeSig false "fetchLine" (TyFun (TyCon "DepLine") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")))))
(DFunDef false "fetchLine" ((PVar "l")) (EMatch (ETuple (EFieldAccess (EVar "l") "dlSource") (EApp (EVar "packageCacheRoot") (ELit LUnit))) (arm (PTuple (PCon "GitSource" (PVar "url") (PVar "commit")) (PCon "Some" (PVar "pkg"))) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: fetching `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` ("))) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlPath"))) (ELit (LString ")"))))) (DoExpr (EMatch (EApp (EApp (EApp (EApp (EVar "prepare") (EVar "pkg")) (EVar "url")) (EVar "commit")) (EFieldAccess (EVar "l") "dlRoot")) (arm (PCon "Ok" (PVar "made")) () (EApp (EVar "Ok") (EVar "made"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: could not fetch `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "`: commit "))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))))))) (arm PWild () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka fetch: `")) (EApp (EVar "$core.display") (EFieldAccess (EVar "l") "dlName"))) (ELit (LString "` is not a git source with a cache directory")))))))
(DTypeSig false "prepare" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "prepare" ((PVar "pkg") (PVar "url") (PVar "commit") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EVar "pkg")))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mktemp"))) (EListLit (ELit (LString "-d")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "pkg"))) (ELit (LString "/.fetch@XXXXXXXX")))))) (ELam ((PVar "out")) (EApp (EApp (EVar "tidyRepoDir") (EVar "entry")) (EApp (EApp (EApp (EApp (EVar "inScratch") (EApp (EVar "trimAscii") (EVar "out"))) (EVar "url")) (EVar "commit")) (EVar "entry"))))))))
(DTypeSig false "tidyRepoDir" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "tidyRepoDir" ((PVar "entry") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "removeEmpty") (EApp (EVar "dirOf") (EVar "entry")))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidyRepoDir" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "removeEmpty" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "removeEmpty" ((PVar "dir")) (EMatch (EApp (EApp (EVar "run") (ELit (LString "rmdir"))) (EListLit (ELit (LString "--")) (EVar "dir"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "inScratch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "inScratch" ((PVar "scratch") (PVar "url") (PVar "commit") (PVar "entry")) (EBlock (DoLet false false (PVar "result") (EApp (EApp (EApp (EApp (EVar "madeIn") (EVar "scratch")) (EVar "url")) (EVar "commit")) (EVar "entry"))) (DoExpr (EApp (EDictApp "discard") (EVar "scratch"))) (DoExpr (EVar "result"))))
(DTypeSig false "madeIn" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))))
(DFunDef false "madeIn" ((PVar "scratch") (PVar "url") (PVar "commit") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fillScratch") (EVar "scratch")) (EVar "url")) (EVar "commit"))) (ELam (PWild) (EApp (EApp (EVar "place") (EVar "scratch")) (EVar "entry")))))
(DTypeSig false "discard" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "discard" ((PVar "dir")) (EMatch (EApp (EApp (EVar "run") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (ELit (LString "--")) (EVar "dir"))) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "run" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "run" ((PVar "program") (PVar "argv")) (EMatch (EApp (EApp (EVar "runCommand") (EVar "program")) (EVar "argv")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EVar "out"))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EApp (EVar "trimAscii") (EVar "err")))) (arm (PCon "Err" (PVar "e")) () (EApp (EVar "Err") (EVar "e")))))
(DTypeSig false "place" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "place" ((PVar "scratch") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "chmod"))) (EListLit (ELit (LString "755")) (ELit (LString "--")) (EVar "scratch")))) (ELam (PWild) (EApp (EApp (EVar "placeAt") (EVar "scratch")) (EVar "entry")))))
(DTypeSig false "placeAt" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Bool"))))))
(DFunDef false "placeAt" ((PVar "scratch") (PVar "entry")) (ELetGroup ((lgb "go" (clause ((PVar "attempts")) (EMatch (EApp (EApp (EVar "renameInto") (EVar "scratch")) (EVar "entry")) (arm (PCon "Ok" PWild) () (EApp (EVar "Ok") (EVar "True"))) (arm (PCon "Err" (PVar "why")) () (EIf (EApp (EVar "entryFetched") (EVar "entry")) (EApp (EVar "Ok") (EVar "False")) (EIf (EBinOp ">" (EVar "attempts") (ELit (LInt 1))) (EApp (EVar "go") (EBinOp "-" (EVar "attempts") (ELit (LInt 1)))) (EApp (EVar "Err") (EVar "why"))))))))) (EApp (EVar "go") (ELit (LInt 2)))))
(DTypeSig false "renameInto" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "renameInto" ((PVar "scratch") (PVar "entry")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "mkdir"))) (EListLit (ELit (LString "-p")) (ELit (LString "--")) (EApp (EVar "dirOf") (EVar "entry"))))) (ELam (PWild) (EApp (EApp (EVar "rename") (EVar "scratch")) (EVar "entry")))))
(DTypeSig false "fillScratch" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "fillScratch" ((PVar "dir") (PVar "url") (PVar "commit")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "init")) (ELit (LString "-q")) (ELit (LString "--template="))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "fetchCommit") (EVar "dir")) (EVar "url")) (EVar "commit"))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "checkout")) (ELit (LString "-q")) (ELit (LString "--detach")) (EVar "commit") (ELit (LString "--"))))) (ELam (PWild) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "git") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "HEAD"))))) (ELam ((PVar "out")) (ELet false (PVar "head") (EApp (EVar "trimAscii") (EVar "out")) (EIf (EBinOp "==" (EVar "head") (EVar "commit")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "run") (ELit (LString "rm"))) (EListLit (ELit (LString "-rf")) (ELit (LString "--")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.git")))))) (ELam (PWild) (EApp (EVar "Ok") (ELit LUnit)))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the checkout is at ")) (EApp (EVar "$core.display") (EVar "head"))) (ELit (LString ", not the pinned commit")))))))))))))))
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
