# META
source_lines=559
stages=DESUGAR,MARK
# SOURCE
{- add_cmd.mdk: `medaka add <url>[@<ref>]`, the one verb that writes a git
   dependency into a project's `medaka.toml`.

   The ref is turned into a full commit from the remote's own refs, read by an
   `ls-remote` that runs in a scratch repository of its own, so that no
   configuration of the working directory's repository rewrites the URL.  That
   one entry is fetched from the URL even when the cache holds it, and it is
   named by its package's `[package] name`, which `add` refuses when it is not
   a dependency name or is a reserved word.  A lock held over the
   manifest (a directory `medaka.toml.lock` that only one `add` can make) is
   refused before any of that.  Then, holding the lock, the line is written by
   the graph's editor and judged by the graph, the project's cache is filled
   as `medaka fetch` fills it, and the graph is judged again: the manifest is
   put back, byte for byte, when the graph finds a fault at the line, or when
   the project had no fault before the write and has one after it (an entry
   not fetched yet is no fault), whether the judge sees it before the fill or
   only once the fill has read what it fetched.  A project that had a fault
   before keeps a line its faults are not at.  The lock is given back on every
   path.  An `add` killed by a signal can leave the lock and a `.fetch@…`
   directory under the cache's `pkg/`; both are safe to remove.

   Every networked `git` is `tools/fetch_cmd.mdk`'s; nothing a package contains
   runs. -}

import driver.loader.{
  LoadError(..), loadErrorMessage, packageFaultsOf, targetSearchRoots
}
import driver.package_graph.{
  DepChange(..),
  DepEdit(..),
  DepEditFault(..),
  DepLine(..),
  NewDep(..),
  PackageError(..),
  Unread(..),
  allowedTransport,
  badValue,
  findManifestDir,
  isCommitId,
  isName,
  readPackageName,
  setDependencyLine,
}
import frontend.parser.{parseResult}
import tools.fetch_cmd.{fetchEntry, isNotFetched, remoteRefs, runFetch}
import args.{ArgSpec, spec, withStrictDash}
import list.{findMap, lookup}
import string.{
  contains,
  indexOf,
  lastIndexOf,
  replaceAll,
  startsWith,
  stripPrefix,
  toChars,
  trimAscii,
  unwords,
}
import support.char.{isHexDigit}
import support.manifest.{ManifestLine(..), linesOfKey, readManifestAt}
import support.path.{canonicalOrSelf, dirOf, hostText}
import temp.{createFileIn}

export
addHelpText : String
addHelpText = stringConcat [
  "medaka add — Pin a git dependency in the project's medaka.toml and fetch it\n\n",
  "Usage:\n  medaka add <url>[@<ref>]\n\n",
  "  <url>  an https://, ssh:// or file:// repository (a leading `git+` is accepted)\n",
  "  <ref>  HEAD (the default), a branch, a tag, refs/heads/<name>, refs/tags/<name>,\n",
  "         or a full 40-digit commit\n\n",
  "Writes `<name> = \"git+<url>#<commit>\"` under `[dependencies]` of the\n",
  "medaka.toml at or above the working directory, <name> being the package's own\n",
  "`[package] name`, and fetches the commit and what it needs, as `medaka fetch`\n",
  "does. A branch or tag is looked up in the repository and written as the commit\n",
  "it names; an annotated tag names the commit it tags. A ref written in full,\n",
  "refs/heads/<name> or refs/tags/<name>, names exactly that ref. The commit is\n",
  "fetched from <url> even when the cache holds it, so a URL that does not serve\n",
  "it is refused. A dependency already on that name is moved to the new commit.\n",
  "A package whose name is not a dependency name or is a reserved\n",
  "word is refused, and the line is left for you to write under a name you choose.\n\n",
  "While it writes and fills the cache, `add` holds the directory\n",
  "medaka.toml.lock beside the manifest; a second `add` is refused, before it\n",
  "touches the network, until it is given back. An `add` killed by a signal can\n",
  "leave that directory (remove it with rmdir) and a .fetch@... directory under\n",
  "the cache's pkg/ (both are safe to remove). The manifest is put back as it\n",
  "was when the project's graph finds a fault at the line, or when the project\n",
  "had no fault before and has one after, as the graph reads it once the cache\n",
  "is filled (a dependency not fetched yet is no fault).\n",
  "Exit 0 when the project has no fault left, else 1.\n\n",
  "Nothing a package contains runs: only https://, ssh:// and file:// sources\n",
  "reach git, no hook or submodule is used, and git never prompts.\n",
]

-- `add` takes no flags, so its roster renders "none".
export
addArgSpec : ArgSpec
addArgSpec = withStrictDash (spec "add" [])

usageLine : String
usageLine = "Usage: medaka add <url>[@<ref>]"

-- Add the git dependency [arg] (`<url>[@<ref>]`) to the project of the working
-- directory, [stdlibDir] being the stdlib root the project is judged against.
-- The exit code: 0 when the project's graph has no fault left, 1 otherwise.
export
runAdd : String -> List String -> <IO> Int
runAdd stdlibDir [arg] = match splitArg arg
  Err why => refuse why
  Ok (url, ref) => match findManifestDir "."
    None =>
      refuse
        "no medaka.toml in \{canonicalOrSelf "."} or any directory above it; `medaka new <name>` makes a project, and `add` makes no manifest"
    Some dir => match heldLock dir
      Some why => refuse why
      None => match resolve url ref
        Ok commit => addCommit stdlibDir dir url commit
        Err why => refuse why
runAdd _ _ =
  ePutStrLn usageLine
  1

refuse : String -> <IO> Int
refuse why =
  complain why
  1

complain : String -> <IO> Unit
complain why = ePutStrLn "medaka add: \{why}"

-- ── the argument ─────────────────────────────────────────────────────────────

-- The URL and the ref of `<url>[@<ref>]`.  The ref is what follows the last
-- `@` after the URL's authority, so `ssh://git@host/x.git` has none.  An
-- argument that `git` could read as an option, or that is not a transport the
-- graph reads, is refused here, before any `git` runs.
splitArg : String -> Result String (String, Option String)
splitArg arg
  | startsWith "-" arg =
    Err "`\{arg}` starts with `-`: a repository URL is never an option"
  | contains "#" arg =
    Err
      "a `#` in the argument: write the ref after `@`, as `<url>@<ref>`; the commit is looked up, never typed after `#`"
  | otherwise = withoutGit (optionOr arg (stripPrefix "git+" arg))

withoutGit : String -> Result String (String, Option String)
withoutGit bare
  | not (allowedTransport bare) =
    Err "`\{bare}` is not an https://, ssh:// or file:// URL"
  | otherwise = refOf (cutRef bare)

refOf : (String, Option String) -> Result String (String, Option String)
refOf (url, _)
  | badValue url = Err (unwritable "the URL")
refOf (url, Some "") = Err "an empty ref after `@` in `\{url}@`"
refOf (_, Some ref)
  | startsWith "-" ref =
    Err "the ref `\{ref}` starts with `-`: a ref is never an option"
  | badValue ref = Err (unwritable "the ref")
refOf pair = Ok pair

-- What is said of a URL or ref [what] that the editor's own value rule
-- refuses, as `setDependencyLine` would after the fetch.
unwritable : String -> String
unwritable what =
  "\{what} cannot be written in a manifest line: it holds a quote, a backslash or a control character"

-- [s] cut at the last `@` that follows its authority.
cutRef : String -> (String, Option String)
cutRef s = match lastIndexOf "@" s
  Some i =>
    if i > authorityEnd s then
      (stringSlice 0 i s, Some (stringSlice (i + 1) (stringLength s) s))
    else
      (s, None)
  None => (s, None)

-- The index of the `/` that ends the authority of [s], or its length when
-- there is none.
authorityEnd : String -> Int
authorityEnd s = match indexOf "://" s
  None => stringLength s
  Some i =>
    let from = i + 3
    match indexOf "/" (stringSlice from (stringLength s) s)
      Some j => from + j
      None => stringLength s

-- ── the ref ──────────────────────────────────────────────────────────────────

-- The commit [ref] of [url] names, asking the remote unless it is one already.
resolve : String -> Option String -> <IO> Result String String
resolve _ (Some ref)
  | isCommitId ref = Ok ref
resolve url ref = match remoteRefs url
  Err why => Err "could not list the refs of \{url}: \{why}"
  Ok refs => resolveRef url (optionOr "HEAD" ref) refs

-- The commit [ref] names among [refs], the remote's `(ref name, commit)` pairs:
-- `HEAD`, a full `refs/heads/<name>` or `refs/tags/<name>`, or a short name that
-- is exactly `refs/heads/<ref>` or exactly `refs/tags/<ref>`, never a tail
-- match.  A short name that is a branch and a tag at two commits is refused.
resolveRef : String -> String -> List (String, String) -> Result String String
resolveRef url "HEAD" refs = match lookup "HEAD" refs
  Some commit => commitOf url commit
  None => Err "\{url} advertises no HEAD; name a branch, a tag or a commit"
resolveRef url ref refs
  | isQualified ref = match lookup ref refs
    Some commit => commitOf url commit
    None => Err "`\{ref}` names no ref of \{url}"
resolveRef url ref refs = match (
  lookup "refs/heads/\{ref}" refs,
  lookup "refs/tags/\{ref}" refs,
)
  (Some branch, Some tag) =>
    if branch == tag then
      commitOf url branch
    else
      Err
        "`\{ref}` is both a branch (\{branch}) and a tag (\{tag}) of \{url}; write the commit you mean in full"
  (Some branch, None) => commitOf url branch
  (None, Some tag) => commitOf url tag
  (None, None) => Err (unknownRef url ref)

-- Whether [ref] spells a branch or a tag in full.  It then names that ref and
-- no other, even where a branch is called `refs/tags/<name>`.
isQualified : String -> Bool
isQualified ref = startsWith "refs/heads/" ref || startsWith "refs/tags/" ref

unknownRef : String -> String -> String
unknownRef url ref =
  if isHexName ref then
    "`\{ref}` names no branch or tag of \{url}; a commit is written in full, as 40 lowercase hex digits"
  else
    "`\{ref}` is not HEAD, a branch (refs/heads/\{ref}) or a tag (refs/tags/\{ref}) of \{url}"

isHexName : String -> Bool
isHexName s = stringLength s > 0 && all isHexDigit (toChars s)

-- A commit the remote names, if it is one the graph can pin.
commitOf : String -> String -> Result String String
commitOf url commit =
  if isCommitId commit then
    Ok commit
  else
    Err "\{url} names `\{commit}`, which is not a 40-digit lowercase hex commit"

-- ── the line ─────────────────────────────────────────────────────────────────

-- Fetch [commit] of [url], name it, write the line and fill the cache.
addCommit : String -> String -> String -> String -> <IO> Int
addCommit stdlibDir dir url commit = match fetchEntry url commit
  Err why => refuse "could not fetch object \{commit} of \{url}: \{why}"
  Ok entry =>
    putStrLn "medaka add: \{url} at \{commit}"
    match readPackageName entry
      Some key => match unusable key
        Some why =>
          refuse (byHand "the package's name `\{key}` \{why}" url commit)
        None => write stdlibDir dir key "git+\{url}#\{commit}"
      None => refuse (unnamed entry url commit)

-- Why a name the graph accepts is one `add` will not write, if it is: a
-- reserved word, which no `import <name>.x` can spell.  A name the graph
-- refuses is the editor's.
unusable : String -> Option String
unusable key
  | not (isName key) = None
  | isErr (parseResult "import \{key}.x") =
    Some
      "is a reserved word of the language, so `import \{key}.x` cannot be written"
  | otherwise = None

-- [why] the package at [url] is not added under the name it gives itself, and
-- the line to write by hand under a name of one's own choosing.
byHand : String -> String -> String -> String
byHand why url commit =
  "\{why}. Nothing was written; add the line by hand under `[dependencies]`, with a name of your own choosing: <name> = \"git+\{url}#\{commit}\""

-- What `add` says of a package it cannot name: a manifest's `name` line the
-- reader refuses is named, since the package does have a name line.
unnamed : String -> String -> String -> <IO> String
unnamed entry url commit =
  let why =
    if fileExists "\{entry}/medaka.toml" then
      let refused = match refusedName (optionOr [] (readManifestAt entry))
        Some (n, text) =>
          " (line \{intToString n}, `\{trimAscii text}`, is not read)"
        None => ""
      "its medaka.toml has no `[package] name` line the reader reads\{refused}; a `name` line must be `name = \"<name>\"`, in double quotes"
    else
      "it has no medaka.toml"
  "the package at \{url} cannot be named: \{why}. Nothing was written; add the line by hand under `[dependencies]`, naming the package as its code is imported: <name> = \"git+\{url}#\{commit}\""

-- The number and text of the first `name` line of `[package]` that the reader
-- refuses, if there is one.
refusedName : List ManifestLine -> Option (Int, String)
refusedName ls = findMap refusedLine (linesOfKey (== "package") "name" ls)

refusedLine : ManifestLine -> Option (Int, String)
refusedLine (RefusedLine n text _ _) = Some (n, text)
refusedLine _ = None

-- Write `[key] = "[value]"` into the project's manifest and fill the cache.
-- The manifest is read, edited, written, judged, the cache filled and the graph
-- judged again holding its lock, a directory beside it that only one `add` can
-- make; the lock is given back on every path.
write : String -> String -> String -> String -> <IO> Int
write stdlibDir dir key value =
  let file = manifestOf dir
  let lock = lockOf file
  match makeDir lock
    Err why => refuse (lockHeld file lock why)
    Ok _ =>
      let code = edited stdlibDir dir file key value
      unlock lock
      code

-- The manifest of the project at [dir], as the lock and the editor name it.
manifestOf : String -> <IO> String
manifestOf dir = canonicalOrSelf "\{dir}/medaka.toml"

lockOf : String -> String
lockOf file = "\{file}.lock"

-- Why `add` stops at the lock of the project at [dir], when another holds it.
heldLock : String -> <IO> Option String
heldLock dir =
  let file = manifestOf dir
  let lock = lockOf file
  if fileExists lock then Some (staleLock file lock) else None

-- Why `add` could not take the lock [lock] of [file].  A lock left by an `add`
-- that was killed stays until it is removed, as git's `index.lock` does.
lockHeld : String -> String -> String -> <IO> String
lockHeld file lock why =
  if fileExists lock then
    staleLock file lock
  else
    "could not make the lock \{lock}: \{hostText why}"

-- The lock is a directory, so `rm` without `-r` does not remove it.
staleLock : String -> String -> String
staleLock file lock =
  "another medaka add is writing \{file}; if none is running, remove \{lock} with rmdir \{shellWord lock}"

-- [s] as one word of a shell command line.
shellWord : String -> String
shellWord s =
  if contains " " s || contains "'" s then
    "'\{replaceAll "'" "'\\''" s}'"
  else
    s

unlock : String -> <IO> Unit
unlock lock = match removeDir lock
  Ok _ => ()
  Err why =>
    ePutStrLn
      "medaka add: could not delete the lock \{lock}: \{hostText why}; delete it before the next medaka add"

-- Edit [file] to hold `[key] = "[value]"`, judge it, fill the cache and judge
-- again: the exit code, `add` having said why when it stopped.
edited : String -> String -> String -> String -> String -> <IO> Int
edited stdlibDir dir file key value = match readFile file
  Err why => refuse "could not read \{file}: \{hostText why}"
  Ok text =>
    match setDependencyLine text NewDep { ndName = key, ndValue = value }
      Err fault =>
        faulted stdlibDir dir file key fault
        1
      Ok edit => match edit.deChange
        Unchanged =>
          putStrLn "medaka add: `\{key}` already is \{value}; nothing written"
          runFetch stdlibDir [dir]
        change =>
          let wasClean = clean stdlibDir dir
          match replaceText file text edit.deText
            Err why => refuse why
            Ok _ => match judged stdlibDir dir file text edit wasClean
              False => 1
              True =>
                putStrLn (said key value file edit.deLine change)
                filled stdlibDir dir file text edit wasClean

said : String -> String -> String -> Int -> DepChange -> String
said key value file line (Replaced old) =
  "medaka add: replaced \{old} with \{value} for `\{key}` at \{file}:\{intToString line}"
said key value file line _ =
  "medaka add: added `\{key}` = \{value} at \{file}:\{intToString line}"

-- Why the editor wrote nothing.
faulted : String -> String -> String -> String -> DepEditFault -> <IO> Unit
faulted _ _ file _ (DuplicateKey ls) =
  complain
    "a dependency is declared twice in \{file} (lines \{unwords (map intToString ls)}): keep one"
faulted _ _ _ _ BadValue = complain (unwritable "the URL")
faulted _ _ _ key BadKey =
  complain
    "the package's name `\{key}` is not a dependency name (one import segment: a letter or `_`, then letters, digits and `_`; not `_` alone)"
faulted _ _ file key (TailAfterValue n t) =
  complain
    "the line of `\{key}` in \{file}:\{intToString n} has text after its value (`\{t}`); delete it or correct the line, then run medaka add again"
faulted stdlibDir dir file _ ReaderFault =
  match faultsOf stdlibDir dir
    Some e => ePutStrLn (loadErrorMessage e)
    None =>
      ePutStrLn
        "medaka add: \{file} has a dependency line the reader refuses; `medaka check` names it"
  ePutStrLn "medaka add: nothing was written"

-- The entry the graph is judged from: the project's manifest, as `fetch`
-- names it.
judgeEntry : String -> <IO> String
judgeEntry dir = "\{canonicalOrSelf dir}/medaka.toml"

-- The faults of the graph of the project at [dir], as `check` finds them.
faultsOf : String -> String -> <IO> Option LoadError
faultsOf stdlibDir dir =
  let entry = judgeEntry dir
  packageFaultsOf entry (targetSearchRoots stdlibDir entry)

-- Whether the project at [dir] has no fault but entries not fetched yet.
clean : String -> String -> <IO> Bool
clean stdlibDir dir = match faultsOf stdlibDir dir
  None => True
  Some (LoadPackages errs _) => all isNotFetched errs
  Some _ => False

-- Judge the written line: it is taken back for a fault at it, and, when the
-- project [wasClean] before the write, for any fault but an entry not fetched
-- yet.  Whether the line stays.
judged : String -> String -> String -> String -> DepEdit -> Bool -> <IO> Bool
judged stdlibDir dir file before edit wasClean = match faultsOf stdlibDir dir
  Some (LoadPackages errs notes) =>
    if any (rejects wasClean (judgeEntry dir) edit.deLine) errs then
      takenBack file before edit (LoadPackages errs notes)
      False
    else
      True
  _ => True

-- Fill the cache as `medaka fetch` does, and judge the graph again: the fill
-- reads the manifests of the entries it fetches, which the first judge could
-- not.  The fill has printed the faults it found; the line is put back when one
-- of them is the line's or, in a project that [wasClean], any is.  The exit
-- code.
filled : String -> String -> String -> String -> DepEdit -> Bool -> <IO> Int
filled stdlibDir dir file before edit wasClean =
  let code = runFetch stdlibDir [dir]
  if code == 0 then
    0
  else match faultsOf stdlibDir dir
    Some (LoadPackages errs _) =>
      if any (rejects wasClean (judgeEntry dir) edit.deLine) errs then
        restored file before edit
        1
      else
        code
    _ => code

-- Whether [err] takes back the line written at line [n] of [manifest].
rejects : Bool -> String -> Int -> PackageError -> Bool
rejects wasClean manifest n err =
  atLine manifest n err || wasClean && not (isNotFetched err)

-- Whether [err] is at line [n] of [manifest].
atLine : String -> Int -> PackageError -> Bool
atLine manifest n err = any (== (manifest, n)) (sitesOf err)

-- The (manifest, line) of each line [err] is at.
sitesOf : PackageError -> List (String, Int)
sitesOf (TwoRoots a b) = [siteOf a, siteOf b]
sitesOf (ShadowingName l _) = [siteOf l]
sitesOf (MissingDirectory l) = [siteOf l]
sitesOf (NotADirectory l) = [siteOf l]
sitesOf (BadForm l _) = [siteOf l]
sitesOf (NotFetched l) = [siteOf l]
sitesOf (NoCacheDirectory l) = [siteOf l]
sitesOf (LeavesEntry l _) = [siteOf l]
sitesOf (UnreadLine u) = [(u.urManifest, u.urLine)]

siteOf : DepLine -> (String, Int)
siteOf l = (l.dlManifest, l.dlLine)

-- Put [before], the manifest as it was read, back over [edit]'s text, and say
-- what the graph found.
takenBack : String -> String -> DepEdit -> LoadError -> <IO> Unit
takenBack file before edit e =
  ePutStrLn (loadErrorMessage (withoutNotFetched e))
  restored file before edit

-- Put [before] back over [edit]'s text, and say so.
restored : String -> String -> DepEdit -> <IO> Unit
restored file before edit = match replaceText file edit.deText before
  Ok _ => ePutStrLn "medaka add: the line was rejected and has been taken back"
  Err why =>
    ePutStrLn
      "medaka add: the line was rejected, and could not be taken back: \{why}"

-- [e] without its entries not fetched, unless nothing else is left.  The
-- `medaka fetch` they advise is for a dependency of the line just taken back.
withoutNotFetched : LoadError -> LoadError
withoutNotFetched (LoadPackages errs notes) =
  match filter (err => not (isNotFetched err)) errs
    [] => LoadPackages errs notes
    shown => LoadPackages shown notes
withoutNotFetched e = e

-- ── the write ────────────────────────────────────────────────────────────────

-- Replace the manifest [file], which must still hold [seen], with [text]: the
-- text goes to a file of its own beside it, at the manifest's mode, and is
-- renamed over it, so the manifest is the old text or the new and never part
-- of either.  A manifest that changed since it was read is left as it is.
replaceText : String -> String -> String -> <IO> Result String Unit
replaceText file seen text = mapErr hostText (stageReplace file seen text)

stageReplace : String -> String -> String -> <IO> Result String Unit
stageReplace file seen text = do
  mode <- fileMode file
  staged <- createFileIn (dirOf file)
  tidy staged (staging file seen text mode staged)

-- [result] of staging in [staged], and when it failed that file removed.
tidy : String -> Result String Unit -> <IO> Result String Unit
tidy staged (Err why) =
  dropFile staged
  Err why
tidy _ done = done

staging : String -> String -> String -> Int -> String -> <IO> Result String Unit
staging file seen text mode staged = do
  () <- writeFileMode staged mode text
  () <- fsync staged
  () <- unchanged file seen
  () <- rename staged file
  Ok (syncDir (dirOf file))

-- Whether [file] still holds [seen].
unchanged : String -> String -> <IO> Result String Unit
unchanged file seen = match readFile file
  Ok now =>
    if now == seen then
      Ok ()
    else
      Err "\{file} changed while medaka add ran; nothing was written"
  Err why => Err "could not read \{file} again: \{why}"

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
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "loadErrorMessage" false) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepChange" true) (mem "DepEdit" true) (mem "DepEditFault" true) (mem "DepLine" true) (mem "NewDep" true) (mem "PackageError" true) (mem "Unread" true) (mem "allowedTransport" false) (mem "badValue" false) (mem "findManifestDir" false) (mem "isCommitId" false) (mem "isName" false) (mem "readPackageName" false) (mem "setDependencyLine" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("tools" "fetch_cmd") ((mem "fetchEntry" false) (mem "isNotFetched" false) (mem "remoteRefs" false) (mem "runFetch" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "indexOf" false) (mem "lastIndexOf" false) (mem "replaceAll" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "toChars" false) (mem "trimAscii" false) (mem "unwords" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "linesOfKey" false) (mem "readManifestAt" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostText" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DTypeSig true "addHelpText" (TyCon "String"))
(DFunDef false "addHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka add — Pin a git dependency in the project's medaka.toml and fetch it\n\n")) (ELit (LString "Usage:\n  medaka add <url>[@<ref>]\n\n")) (ELit (LString "  <url>  an https://, ssh:// or file:// repository (a leading `git+` is accepted)\n")) (ELit (LString "  <ref>  HEAD (the default), a branch, a tag, refs/heads/<name>, refs/tags/<name>,\n")) (ELit (LString "         or a full 40-digit commit\n\n")) (ELit (LString "Writes `<name> = \"git+<url>#<commit>\"` under `[dependencies]` of the\n")) (ELit (LString "medaka.toml at or above the working directory, <name> being the package's own\n")) (ELit (LString "`[package] name`, and fetches the commit and what it needs, as `medaka fetch`\n")) (ELit (LString "does. A branch or tag is looked up in the repository and written as the commit\n")) (ELit (LString "it names; an annotated tag names the commit it tags. A ref written in full,\n")) (ELit (LString "refs/heads/<name> or refs/tags/<name>, names exactly that ref. The commit is\n")) (ELit (LString "fetched from <url> even when the cache holds it, so a URL that does not serve\n")) (ELit (LString "it is refused. A dependency already on that name is moved to the new commit.\n")) (ELit (LString "A package whose name is not a dependency name or is a reserved\n")) (ELit (LString "word is refused, and the line is left for you to write under a name you choose.\n\n")) (ELit (LString "While it writes and fills the cache, `add` holds the directory\n")) (ELit (LString "medaka.toml.lock beside the manifest; a second `add` is refused, before it\n")) (ELit (LString "touches the network, until it is given back. An `add` killed by a signal can\n")) (ELit (LString "leave that directory (remove it with rmdir) and a .fetch@... directory under\n")) (ELit (LString "the cache's pkg/ (both are safe to remove). The manifest is put back as it\n")) (ELit (LString "was when the project's graph finds a fault at the line, or when the project\n")) (ELit (LString "had no fault before and has one after, as the graph reads it once the cache\n")) (ELit (LString "is filled (a dependency not fetched yet is no fault).\n")) (ELit (LString "Exit 0 when the project has no fault left, else 1.\n\n")) (ELit (LString "Nothing a package contains runs: only https://, ssh:// and file:// sources\n")) (ELit (LString "reach git, no hook or submodule is used, and git never prompts.\n")))))
(DTypeSig true "addArgSpec" (TyCon "ArgSpec"))
(DFunDef false "addArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "add"))) (EListLit))))
(DTypeSig false "usageLine" (TyCon "String"))
(DFunDef false "usageLine" () (ELit (LString "Usage: medaka add <url>[@<ref>]")))
(DTypeSig true "runAdd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "runAdd" ((PVar "stdlibDir") (PList (PVar "arg"))) (EMatch (EApp (EVar "splitArg") (EVar "arg")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EVar "why"))) (arm (PCon "Ok" (PTuple (PVar "url") (PVar "ref"))) () (EMatch (EApp (EVar "findManifestDir") (ELit (LString "."))) (arm (PCon "None") () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "no medaka.toml in ")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (ELit (LString "."))))) (ELit (LString " or any directory above it; `medaka new <name>` makes a project, and `add` makes no manifest"))))) (arm (PCon "Some" (PVar "dir")) () (EMatch (EApp (EVar "heldLock") (EVar "dir")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "refuse") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "resolve") (EVar "url")) (EVar "ref")) (arm (PCon "Ok" (PVar "commit")) () (EApp (EApp (EApp (EApp (EVar "addCommit") (EVar "stdlibDir")) (EVar "dir")) (EVar "url")) (EVar "commit"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EVar "why")))))))))))
(DFunDef false "runAdd" (PWild PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "usageLine"))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "refuse" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "refuse" ((PVar "why")) (EBlock (DoExpr (EApp (EVar "complain") (EVar "why"))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "complain" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "complain" ((PVar "why")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))
(DTypeSig false "splitArg" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "splitArg" ((PVar "arg")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "arg")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` starts with `-`: a repository URL is never an option")))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "#"))) (EVar "arg")) (EApp (EVar "Err") (ELit (LString "a `#` in the argument: write the ref after `@`, as `<url>@<ref>`; the commit is looked up, never typed after `#`"))) (EIf (EVar "otherwise") (EApp (EVar "withoutGit") (EApp (EApp (EVar "optionOr") (EVar "arg")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "git+"))) (EVar "arg")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "withoutGit" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "withoutGit" ((PVar "bare")) (EIf (EApp (EVar "not") (EApp (EVar "allowedTransport") (EVar "bare"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString "` is not an https://, ssh:// or file:// URL")))) (EIf (EVar "otherwise") (EApp (EVar "refOf") (EApp (EVar "cutRef") (EVar "bare"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refOf" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "refOf" ((PTuple (PVar "url") PWild)) (EIf (EApp (EVar "badValue") (EVar "url")) (EApp (EVar "Err") (EApp (EVar "unwritable") (ELit (LString "the URL")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refOf" ((PTuple (PVar "url") (PCon "Some" (PLit (LString ""))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "an empty ref after `@` in `")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "@`")))))
(DFunDef false "refOf" ((PTuple PWild (PCon "Some" (PVar "ref")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "ref")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the ref `")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` starts with `-`: a ref is never an option")))) (EIf (EApp (EVar "badValue") (EVar "ref")) (EApp (EVar "Err") (EApp (EVar "unwritable") (ELit (LString "the ref")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "refOf" ((PVar "pair")) (EApp (EVar "Ok") (EVar "pair")))
(DTypeSig false "unwritable" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unwritable" ((PVar "what")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " cannot be written in a manifest line: it holds a quote, a backslash or a control character"))))
(DTypeSig false "cutRef" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "cutRef" ((PVar "s")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "@"))) (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EIf (EBinOp ">" (EVar "i") (EApp (EVar "authorityEnd") (EVar "s"))) (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (ETuple (EVar "s") (EVar "None")))) (arm (PCon "None") () (ETuple (EVar "s") (EVar "None")))))
(DTypeSig false "authorityEnd" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "authorityEnd" ((PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "://"))) (EVar "s")) (arm (PCon "None") () (EApp (EVar "stringLength") (EVar "s"))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "from") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (DoExpr (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "/"))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (arm (PCon "Some" (PVar "j")) () (EBinOp "+" (EVar "from") (EVar "j"))) (arm (PCon "None") () (EApp (EVar "stringLength") (EVar "s")))))))))
(DTypeSig false "resolve" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "resolve" (PWild (PCon "Some" (PVar "ref"))) (EIf (EApp (EVar "isCommitId") (EVar "ref")) (EApp (EVar "Ok") (EVar "ref")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "resolve" ((PVar "url") (PVar "ref")) (EMatch (EApp (EVar "remoteRefs") (EVar "url")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not list the refs of ")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "refs")) () (EApp (EApp (EApp (EVar "resolveRef") (EVar "url")) (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EVar "ref"))) (EVar "refs")))))
(DTypeSig false "resolveRef" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "resolveRef" ((PVar "url") (PLit (LString "HEAD")) (PVar "refs")) (EMatch (EApp (EApp (EVar "lookup") (ELit (LString "HEAD"))) (EVar "refs")) (arm (PCon "Some" (PVar "commit")) () (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "commit"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString " advertises no HEAD; name a branch, a tag or a commit")))))))
(DFunDef false "resolveRef" ((PVar "url") (PVar "ref") (PVar "refs")) (EIf (EApp (EVar "isQualified") (EVar "ref")) (EMatch (EApp (EApp (EVar "lookup") (EVar "ref")) (EVar "refs")) (arm (PCon "Some" (PVar "commit")) () (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "commit"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` names no ref of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "resolveRef" ((PVar "url") (PVar "ref") (PVar "refs")) (EMatch (ETuple (EApp (EApp (EVar "lookup") (EBinOp "++" (EBinOp "++" (ELit (LString "refs/heads/")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "")))) (EVar "refs")) (EApp (EApp (EVar "lookup") (EBinOp "++" (EBinOp "++" (ELit (LString "refs/tags/")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "")))) (EVar "refs"))) (arm (PTuple (PCon "Some" (PVar "branch")) (PCon "Some" (PVar "tag"))) () (EIf (EBinOp "==" (EVar "branch") (EVar "tag")) (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "branch")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` is both a branch ("))) (EApp (EVar "$core.display") (EVar "branch"))) (ELit (LString ") and a tag ("))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ") of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "; write the commit you mean in full")))))) (arm (PTuple (PCon "Some" (PVar "branch")) (PCon "None")) () (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "branch"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "tag"))) () (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "tag"))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownRef") (EVar "url")) (EVar "ref"))))))
(DTypeSig false "isQualified" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isQualified" ((PVar "ref")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "refs/heads/"))) (EVar "ref")) (EApp (EApp (EVar "startsWith") (ELit (LString "refs/tags/"))) (EVar "ref"))))
(DTypeSig false "unknownRef" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unknownRef" ((PVar "url") (PVar "ref")) (EIf (EApp (EVar "isHexName") (EVar "ref")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` names no branch or tag of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "; a commit is written in full, as 40 lowercase hex digits"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` is not HEAD, a branch (refs/heads/"))) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString ") or a tag (refs/tags/"))) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString ") of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "")))))
(DTypeSig false "isHexName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isHexName" ((PVar "s")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EApp (EApp (EVar "all") (EVar "isHexDigit")) (EApp (EVar "toChars") (EVar "s")))))
(DTypeSig false "commitOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "commitOf" ((PVar "url") (PVar "commit")) (EIf (EApp (EVar "isCommitId") (EVar "commit")) (EApp (EVar "Ok") (EVar "commit")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString " names `"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "`, which is not a 40-digit lowercase hex commit"))))))
(DTypeSig false "addCommit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))))
(DFunDef false "addCommit" ((PVar "stdlibDir") (PVar "dir") (PVar "url") (PVar "commit")) (EMatch (EApp (EApp (EVar "fetchEntry") (EVar "url")) (EVar "commit")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not fetch object ")) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "entry")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: ")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString " at "))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "readPackageName") (EVar "entry")) (arm (PCon "Some" (PVar "key")) () (EMatch (EApp (EVar "unusable") (EVar "key")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "byHand") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package's name `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (EVar "url")) (EVar "commit")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "write") (EVar "stdlibDir")) (EVar "dir")) (EVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "git+")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ""))))))) (arm (PCon "None") () (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "unnamed") (EVar "entry")) (EVar "url")) (EVar "commit"))))))))))
(DTypeSig false "unusable" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unusable" ((PVar "key")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EVar "key"))) (EVar "None") (EIf (EApp (EVar "isErr") (EApp (EVar "parseResult") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".x"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "is a reserved word of the language, so `import ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".x` cannot be written")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "byHand" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "byHand" ((PVar "why") (PVar "url") (PVar "commit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Nothing was written; add the line by hand under `[dependencies]`, with a name of your own choosing: <name> = \"git+"))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "\""))))
(DTypeSig false "unnamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "unnamed" ((PVar "entry") (PVar "url") (PVar "commit")) (EBlock (DoLet false false (PVar "why") (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "/medaka.toml")))) (EBlock (DoLet false false (PVar "refused") (EMatch (EApp (EVar "refusedName") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "readManifestAt") (EVar "entry")))) (arm (PCon "Some" (PTuple (PVar "n") (PVar "text"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ", `"))) (EApp (EVar "$core.display") (EApp (EVar "trimAscii") (EVar "text")))) (ELit (LString "`, is not read)")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "its medaka.toml has no `[package] name` line the reader reads")) (EApp (EVar "$core.display") (EVar "refused"))) (ELit (LString "; a `name` line must be `name = \"<name>\"`, in double quotes"))))) (ELit (LString "it has no medaka.toml")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package at ")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString " cannot be named: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Nothing was written; add the line by hand under `[dependencies]`, naming the package as its code is imported: <name> = \"git+"))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "\""))))))
(DTypeSig false "refusedName" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "refusedName" ((PVar "ls")) (EApp (EApp (EVar "findMap") (EVar "refusedLine")) (EApp (EApp (EApp (EVar "linesOfKey") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "package"))))) (ELit (LString "name"))) (EVar "ls"))))
(DTypeSig false "refusedLine" (TyFun (TyCon "ManifestLine") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "refusedLine" ((PCon "RefusedLine" (PVar "n") (PVar "text") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "text"))))
(DFunDef false "refusedLine" (PWild) (EVar "None"))
(DTypeSig false "write" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))))
(DFunDef false "write" ((PVar "stdlibDir") (PVar "dir") (PVar "key") (PVar "value")) (EBlock (DoLet false false (PVar "file") (EApp (EVar "manifestOf") (EVar "dir"))) (DoLet false false (PVar "lock") (EApp (EVar "lockOf") (EVar "file"))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "lock")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "lockHeld") (EVar "file")) (EVar "lock")) (EVar "why")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "code") (EApp (EApp (EApp (EApp (EApp (EVar "edited") (EVar "stdlibDir")) (EVar "dir")) (EVar "file")) (EVar "key")) (EVar "value"))) (DoExpr (EApp (EVar "unlock") (EVar "lock"))) (DoExpr (EVar "code"))))))))
(DTypeSig false "manifestOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "manifestOf" ((PVar "dir")) (EApp (EVar "canonicalOrSelf") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))))
(DTypeSig false "lockOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lockOf" ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ".lock"))))
(DTypeSig false "heldLock" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "heldLock" ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EVar "manifestOf") (EVar "dir"))) (DoLet false false (PVar "lock") (EApp (EVar "lockOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "lock")) (EApp (EVar "Some") (EApp (EApp (EVar "staleLock") (EVar "file")) (EVar "lock"))) (EVar "None")))))
(DTypeSig false "lockHeld" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "lockHeld" ((PVar "file") (PVar "lock") (PVar "why")) (EIf (EApp (EVar "fileExists") (EVar "lock")) (EApp (EApp (EVar "staleLock") (EVar "file")) (EVar "lock")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not make the lock ")) (EApp (EVar "$core.display") (EVar "lock"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "why")))) (ELit (LString "")))))
(DTypeSig false "staleLock" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "staleLock" ((PVar "file") (PVar "lock")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "another medaka add is writing ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "; if none is running, remove "))) (EApp (EVar "$core.display") (EVar "lock"))) (ELit (LString " with rmdir "))) (EApp (EVar "$core.display") (EApp (EVar "shellWord") (EVar "lock")))) (ELit (LString ""))))
(DTypeSig false "shellWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shellWord" ((PVar "s")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString " "))) (EVar "s")) (EApp (EApp (EVar "contains") (ELit (LString "'"))) (EVar "s"))) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "'"))) (ELit (LString "'\\''"))) (EVar "s")))) (ELit (LString "'"))) (EVar "s")))
(DTypeSig false "unlock" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "unlock" ((PVar "lock")) (EMatch (EApp (EVar "removeDir") (EVar "lock")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: could not delete the lock ")) (EApp (EVar "$core.display") (EVar "lock"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "why")))) (ELit (LString "; delete it before the next medaka add")))))))
(DTypeSig false "edited" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))))))
(DFunDef false "edited" ((PVar "stdlibDir") (PVar "dir") (PVar "file") (PVar "key") (PVar "value")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not read ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "why")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "setDependencyLine") (EVar "text")) (ERecordCreate "NewDep" ((fa "ndName" (EVar "key")) (fa "ndValue" (EVar "value"))))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "faulted") (EVar "stdlibDir")) (EVar "dir")) (EVar "file")) (EVar "key")) (EVar "fault"))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" (PVar "edit")) () (EMatch (EFieldAccess (EVar "edit") "deChange") (arm (PCon "Unchanged") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` already is "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "; nothing written"))))) (DoExpr (EApp (EApp (EVar "runFetch") (EVar "stdlibDir")) (EListLit (EVar "dir")))))) (arm (PVar "change") () (EBlock (DoLet false false (PVar "wasClean") (EApp (EApp (EVar "clean") (EVar "stdlibDir")) (EVar "dir"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "replaceText") (EVar "file")) (EVar "text")) (EFieldAccess (EVar "edit") "deText")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EVar "why"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "judged") (EVar "stdlibDir")) (EVar "dir")) (EVar "file")) (EVar "text")) (EVar "edit")) (EVar "wasClean")) (arm (PCon "False") () (ELit (LInt 1))) (arm (PCon "True") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EApp (EApp (EApp (EVar "said") (EVar "key")) (EVar "value")) (EVar "file")) (EFieldAccess (EVar "edit") "deLine")) (EVar "change")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filled") (EVar "stdlibDir")) (EVar "dir")) (EVar "file")) (EVar "text")) (EVar "edit")) (EVar "wasClean")))))))))))))))))
(DTypeSig false "said" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "DepChange") (TyCon "String")))))))
(DFunDef false "said" ((PVar "key") (PVar "value") (PVar "file") (PVar "line") (PCon "Replaced" (PVar "old"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: replaced ")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString " for `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))
(DFunDef false "said" ((PVar "key") (PVar "value") (PVar "file") (PVar "line") PWild) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: added `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` = "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString " at "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))
(DTypeSig false "faulted" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEditFault") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "faulted" (PWild PWild (PVar "file") PWild (PCon "DuplicateKey" (PVar "ls"))) (EApp (EVar "complain") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a dependency is declared twice in ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " (lines "))) (EApp (EVar "$core.display") (EApp (EVar "unwords") (EApp (EApp (EVar "map") (EVar "intToString")) (EVar "ls"))))) (ELit (LString "): keep one")))))
(DFunDef false "faulted" (PWild PWild PWild PWild (PCon "BadValue")) (EApp (EVar "complain") (EApp (EVar "unwritable") (ELit (LString "the URL")))))
(DFunDef false "faulted" (PWild PWild PWild (PVar "key") (PCon "BadKey")) (EApp (EVar "complain") (EBinOp "++" (EBinOp "++" (ELit (LString "the package's name `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is not a dependency name (one import segment: a letter or `_`, then letters, digits and `_`; not `_` alone)")))))
(DFunDef false "faulted" (PWild PWild (PVar "file") (PVar "key") (PCon "TailAfterValue" (PVar "n") (PVar "t"))) (EApp (EVar "complain") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the line of `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " has text after its value (`"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`); delete it or correct the line, then run medaka add again")))))
(DFunDef false "faulted" ((PVar "stdlibDir") (PVar "dir") (PVar "file") PWild (PCon "ReaderFault")) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "faultsOf") (EVar "stdlibDir")) (EVar "dir")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EVar "e")))) (arm (PCon "None") () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " has a dependency line the reader refuses; `medaka check` names it"))))))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka add: nothing was written"))))))
(DTypeSig false "judgeEntry" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "judgeEntry" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELit (LString "/medaka.toml"))))
(DTypeSig false "faultsOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError"))))))
(DFunDef false "faultsOf" ((PVar "stdlibDir") (PVar "dir")) (EBlock (DoLet false false (PVar "entry") (EApp (EVar "judgeEntry") (EVar "dir"))) (DoExpr (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))))))
(DTypeSig false "clean" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "clean" ((PVar "stdlibDir") (PVar "dir")) (EMatch (EApp (EApp (EVar "faultsOf") (EVar "stdlibDir")) (EVar "dir")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") PWild)) () (EApp (EApp (EVar "all") (EVar "isNotFetched")) (EVar "errs"))) (arm (PCon "Some" PWild) () (EVar "False"))))
(DTypeSig false "judged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "judged" ((PVar "stdlibDir") (PVar "dir") (PVar "file") (PVar "before") (PVar "edit") (PVar "wasClean")) (EMatch (EApp (EApp (EVar "faultsOf") (EVar "stdlibDir")) (EVar "dir")) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) () (EIf (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "rejects") (EVar "wasClean")) (EApp (EVar "judgeEntry") (EVar "dir"))) (EFieldAccess (EVar "edit") "deLine"))) (EVar "errs")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "takenBack") (EVar "file")) (EVar "before")) (EVar "edit")) (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes")))) (DoExpr (EVar "False"))) (EVar "True"))) (arm PWild () (EVar "True"))))
(DTypeSig false "filled" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Int")))))))))
(DFunDef false "filled" ((PVar "stdlibDir") (PVar "dir") (PVar "file") (PVar "before") (PVar "edit") (PVar "wasClean")) (EBlock (DoLet false false (PVar "code") (EApp (EApp (EVar "runFetch") (EVar "stdlibDir")) (EListLit (EVar "dir")))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit (LInt 0)) (EMatch (EApp (EApp (EVar "faultsOf") (EVar "stdlibDir")) (EVar "dir")) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") PWild)) () (EIf (EApp (EApp (EVar "any") (EApp (EApp (EApp (EVar "rejects") (EVar "wasClean")) (EApp (EVar "judgeEntry") (EVar "dir"))) (EFieldAccess (EVar "edit") "deLine"))) (EVar "errs")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "restored") (EVar "file")) (EVar "before")) (EVar "edit"))) (DoExpr (ELit (LInt 1)))) (EVar "code"))) (arm PWild () (EVar "code")))))))
(DTypeSig false "rejects" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "PackageError") (TyCon "Bool"))))))
(DFunDef false "rejects" ((PVar "wasClean") (PVar "manifest") (PVar "n") (PVar "err")) (EBinOp "||" (EApp (EApp (EApp (EVar "atLine") (EVar "manifest")) (EVar "n")) (EVar "err")) (EBinOp "&&" (EVar "wasClean") (EApp (EVar "not") (EApp (EVar "isNotFetched") (EVar "err"))))))
(DTypeSig false "atLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "PackageError") (TyCon "Bool")))))
(DFunDef false "atLine" ((PVar "manifest") (PVar "n") (PVar "err")) (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "manifest") (EVar "n"))))) (EApp (EVar "sitesOf") (EVar "err"))))
(DTypeSig false "sitesOf" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "sitesOf" ((PCon "TwoRoots" (PVar "a") (PVar "b"))) (EListLit (EApp (EVar "siteOf") (EVar "a")) (EApp (EVar "siteOf") (EVar "b"))))
(DFunDef false "sitesOf" ((PCon "ShadowingName" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "MissingDirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "NotADirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "BadForm" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "NotFetched" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "NoCacheDirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "LeavesEntry" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "UnreadLine" (PVar "u"))) (EListLit (ETuple (EFieldAccess (EVar "u") "urManifest") (EFieldAccess (EVar "u") "urLine"))))
(DTypeSig false "siteOf" (TyFun (TyCon "DepLine") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "siteOf" ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "dlManifest") (EFieldAccess (EVar "l") "dlLine")))
(DTypeSig false "takenBack" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "takenBack" ((PVar "file") (PVar "before") (PVar "edit") (PVar "e")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EApp (EVar "withoutNotFetched") (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EVar "restored") (EVar "file")) (EVar "before")) (EVar "edit")))))
(DTypeSig false "restored" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "restored" ((PVar "file") (PVar "before") (PVar "edit")) (EMatch (EApp (EApp (EApp (EVar "replaceText") (EVar "file")) (EFieldAccess (EVar "edit") "deText")) (EVar "before")) (arm (PCon "Ok" PWild) () (EApp (EVar "ePutStrLn") (ELit (LString "medaka add: the line was rejected and has been taken back")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: the line was rejected, and could not be taken back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTypeSig false "withoutNotFetched" (TyFun (TyCon "LoadError") (TyCon "LoadError")))
(DFunDef false "withoutNotFetched" ((PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "err")) (EApp (EVar "not") (EApp (EVar "isNotFetched") (EVar "err"))))) (EVar "errs")) (arm (PList) () (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes"))) (arm (PVar "shown") () (EApp (EApp (EVar "LoadPackages") (EVar "shown")) (EVar "notes")))))
(DFunDef false "withoutNotFetched" ((PVar "e")) (EVar "e"))
(DTypeSig false "replaceText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceText" ((PVar "file") (PVar "seen") (PVar "text")) (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EApp (EApp (EVar "stageReplace") (EVar "file")) (EVar "seen")) (EVar "text"))))
(DTypeSig false "stageReplace" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "stageReplace" ((PVar "file") (PVar "seen") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileMode") (EVar "file"))) (ELam ((PVar "mode")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "createFileIn") (EApp (EVar "dirOf") (EVar "file")))) (ELam ((PVar "staged")) (EApp (EApp (EVar "tidy") (EVar "staged")) (EApp (EApp (EApp (EApp (EApp (EVar "staging") (EVar "file")) (EVar "seen")) (EVar "text")) (EVar "mode")) (EVar "staged"))))))))
(DTypeSig false "tidy" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "tidy" ((PVar "staged") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "dropFile") (EVar "staged"))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidy" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "staging" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "staging" ((PVar "file") (PVar "seen") (PVar "text") (PVar "mode") (PVar "staged")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EVar "mode")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fsync") (EVar "staged"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unchanged") (EVar "file")) (EVar "seen"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EApp (EVar "syncDir") (EApp (EVar "dirOf") (EVar "file")))))))))))))))))))))
(DTypeSig false "unchanged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "unchanged" ((PVar "file") (PVar "seen")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Ok" (PVar "now")) () (EIf (EBinOp "==" (EVar "now") (EVar "seen")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " changed while medaka add ran; nothing was written")))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not read ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " again: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTypeSig false "dropFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dropFile" ((PVar "path")) (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "syncDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "syncDir" ((PVar "dir")) (EMatch (EApp (EVar "fsync") (EVar "dir")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "loader") ((mem "LoadError" true) (mem "loadErrorMessage" false) (mem "packageFaultsOf" false) (mem "targetSearchRoots" false))))
(DUse false (UseGroup ("driver" "package_graph") ((mem "DepChange" true) (mem "DepEdit" true) (mem "DepEditFault" true) (mem "DepLine" true) (mem "NewDep" true) (mem "PackageError" true) (mem "Unread" true) (mem "allowedTransport" false) (mem "badValue" false) (mem "findManifestDir" false) (mem "isCommitId" false) (mem "isName" false) (mem "readPackageName" false) (mem "setDependencyLine" false))))
(DUse false (UseGroup ("frontend" "parser") ((mem "parseResult" false))))
(DUse false (UseGroup ("tools" "fetch_cmd") ((mem "fetchEntry" false) (mem "isNotFetched" false) (mem "remoteRefs" false) (mem "runFetch" false))))
(DUse false (UseGroup ("args") ((mem "ArgSpec" false) (mem "spec" false) (mem "withStrictDash" false))))
(DUse false (UseGroup ("list") ((mem "findMap" false) (mem "lookup" false))))
(DUse false (UseGroup ("string") ((mem "contains" false) (mem "indexOf" false) (mem "lastIndexOf" false) (mem "replaceAll" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "toChars" false) (mem "trimAscii" false) (mem "unwords" false))))
(DUse false (UseGroup ("support" "char") ((mem "isHexDigit" false))))
(DUse false (UseGroup ("support" "manifest") ((mem "ManifestLine" true) (mem "linesOfKey" false) (mem "readManifestAt" false))))
(DUse false (UseGroup ("support" "path") ((mem "canonicalOrSelf" false) (mem "dirOf" false) (mem "hostText" false))))
(DUse false (UseGroup ("temp") ((mem "createFileIn" false))))
(DTypeSig true "addHelpText" (TyCon "String"))
(DFunDef false "addHelpText" () (EApp (EVar "stringConcat") (EListLit (ELit (LString "medaka add — Pin a git dependency in the project's medaka.toml and fetch it\n\n")) (ELit (LString "Usage:\n  medaka add <url>[@<ref>]\n\n")) (ELit (LString "  <url>  an https://, ssh:// or file:// repository (a leading `git+` is accepted)\n")) (ELit (LString "  <ref>  HEAD (the default), a branch, a tag, refs/heads/<name>, refs/tags/<name>,\n")) (ELit (LString "         or a full 40-digit commit\n\n")) (ELit (LString "Writes `<name> = \"git+<url>#<commit>\"` under `[dependencies]` of the\n")) (ELit (LString "medaka.toml at or above the working directory, <name> being the package's own\n")) (ELit (LString "`[package] name`, and fetches the commit and what it needs, as `medaka fetch`\n")) (ELit (LString "does. A branch or tag is looked up in the repository and written as the commit\n")) (ELit (LString "it names; an annotated tag names the commit it tags. A ref written in full,\n")) (ELit (LString "refs/heads/<name> or refs/tags/<name>, names exactly that ref. The commit is\n")) (ELit (LString "fetched from <url> even when the cache holds it, so a URL that does not serve\n")) (ELit (LString "it is refused. A dependency already on that name is moved to the new commit.\n")) (ELit (LString "A package whose name is not a dependency name or is a reserved\n")) (ELit (LString "word is refused, and the line is left for you to write under a name you choose.\n\n")) (ELit (LString "While it writes and fills the cache, `add` holds the directory\n")) (ELit (LString "medaka.toml.lock beside the manifest; a second `add` is refused, before it\n")) (ELit (LString "touches the network, until it is given back. An `add` killed by a signal can\n")) (ELit (LString "leave that directory (remove it with rmdir) and a .fetch@... directory under\n")) (ELit (LString "the cache's pkg/ (both are safe to remove). The manifest is put back as it\n")) (ELit (LString "was when the project's graph finds a fault at the line, or when the project\n")) (ELit (LString "had no fault before and has one after, as the graph reads it once the cache\n")) (ELit (LString "is filled (a dependency not fetched yet is no fault).\n")) (ELit (LString "Exit 0 when the project has no fault left, else 1.\n\n")) (ELit (LString "Nothing a package contains runs: only https://, ssh:// and file:// sources\n")) (ELit (LString "reach git, no hook or submodule is used, and git never prompts.\n")))))
(DTypeSig true "addArgSpec" (TyCon "ArgSpec"))
(DFunDef false "addArgSpec" () (EApp (EVar "withStrictDash") (EApp (EApp (EVar "spec") (ELit (LString "add"))) (EListLit))))
(DTypeSig false "usageLine" (TyCon "String"))
(DFunDef false "usageLine" () (ELit (LString "Usage: medaka add <url>[@<ref>]")))
(DTypeSig true "runAdd" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "Int")))))
(DFunDef false "runAdd" ((PVar "stdlibDir") (PList (PVar "arg"))) (EMatch (EApp (EVar "splitArg") (EVar "arg")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EVar "why"))) (arm (PCon "Ok" (PTuple (PVar "url") (PVar "ref"))) () (EMatch (EApp (EVar "findManifestDir") (ELit (LString "."))) (arm (PCon "None") () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (ELit (LString "no medaka.toml in ")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (ELit (LString "."))))) (ELit (LString " or any directory above it; `medaka new <name>` makes a project, and `add` makes no manifest"))))) (arm (PCon "Some" (PVar "dir")) () (EMatch (EApp (EVar "heldLock") (EVar "dir")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "refuse") (EVar "why"))) (arm (PCon "None") () (EMatch (EApp (EApp (EVar "resolve") (EVar "url")) (EVar "ref")) (arm (PCon "Ok" (PVar "commit")) () (EApp (EApp (EApp (EApp (EVar "addCommit") (EVar "stdlibDir")) (EVar "dir")) (EVar "url")) (EVar "commit"))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EVar "why")))))))))))
(DFunDef false "runAdd" (PWild PWild) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EVar "usageLine"))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "refuse" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))
(DFunDef false "refuse" ((PVar "why")) (EBlock (DoExpr (EApp (EVar "complain") (EVar "why"))) (DoExpr (ELit (LInt 1)))))
(DTypeSig false "complain" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "complain" ((PVar "why")) (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))
(DTypeSig false "splitArg" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "splitArg" ((PVar "arg")) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "arg")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "arg"))) (ELit (LString "` starts with `-`: a repository URL is never an option")))) (EIf (EApp (EApp (EVar "contains") (ELit (LString "#"))) (EVar "arg")) (EApp (EVar "Err") (ELit (LString "a `#` in the argument: write the ref after `@`, as `<url>@<ref>`; the commit is looked up, never typed after `#`"))) (EIf (EVar "otherwise") (EApp (EVar "withoutGit") (EApp (EApp (EVar "optionOr") (EVar "arg")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "git+"))) (EVar "arg")))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "withoutGit" (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "withoutGit" ((PVar "bare")) (EIf (EApp (EVar "not") (EApp (EVar "allowedTransport") (EVar "bare"))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "bare"))) (ELit (LString "` is not an https://, ssh:// or file:// URL")))) (EIf (EVar "otherwise") (EApp (EVar "refOf") (EApp (EVar "cutRef") (EVar "bare"))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DTypeSig false "refOf" (TyFun (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))))
(DFunDef false "refOf" ((PTuple (PVar "url") PWild)) (EIf (EApp (EVar "badValue") (EVar "url")) (EApp (EVar "Err") (EApp (EVar "unwritable") (ELit (LString "the URL")))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "refOf" ((PTuple (PVar "url") (PCon "Some" (PLit (LString ""))))) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "an empty ref after `@` in `")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "@`")))))
(DFunDef false "refOf" ((PTuple PWild (PCon "Some" (PVar "ref")))) (EIf (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "ref")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "the ref `")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` starts with `-`: a ref is never an option")))) (EIf (EApp (EVar "badValue") (EVar "ref")) (EApp (EVar "Err") (EApp (EVar "unwritable") (ELit (LString "the ref")))) (EApp (EVar "$fallthrough") (ELit LUnit)))))
(DFunDef false "refOf" ((PVar "pair")) (EApp (EVar "Ok") (EVar "pair")))
(DTypeSig false "unwritable" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "unwritable" ((PVar "what")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString " cannot be written in a manifest line: it holds a quote, a backslash or a control character"))))
(DTypeSig false "cutRef" (TyFun (TyCon "String") (TyTuple (TyCon "String") (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "cutRef" ((PVar "s")) (EMatch (EApp (EApp (EVar "lastIndexOf") (ELit (LString "@"))) (EVar "s")) (arm (PCon "Some" (PVar "i")) () (EIf (EBinOp ">" (EVar "i") (EApp (EVar "authorityEnd") (EVar "s"))) (ETuple (EApp (EApp (EApp (EVar "stringSlice") (ELit (LInt 0))) (EVar "i")) (EVar "s")) (EApp (EVar "Some") (EApp (EApp (EApp (EVar "stringSlice") (EBinOp "+" (EVar "i") (ELit (LInt 1)))) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s")))) (ETuple (EVar "s") (EVar "None")))) (arm (PCon "None") () (ETuple (EVar "s") (EVar "None")))))
(DTypeSig false "authorityEnd" (TyFun (TyCon "String") (TyCon "Int")))
(DFunDef false "authorityEnd" ((PVar "s")) (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "://"))) (EVar "s")) (arm (PCon "None") () (EApp (EVar "stringLength") (EVar "s"))) (arm (PCon "Some" (PVar "i")) () (EBlock (DoLet false false (PVar "from") (EBinOp "+" (EVar "i") (ELit (LInt 3)))) (DoExpr (EMatch (EApp (EApp (EVar "indexOf") (ELit (LString "/"))) (EApp (EApp (EApp (EVar "stringSlice") (EVar "from")) (EApp (EVar "stringLength") (EVar "s"))) (EVar "s"))) (arm (PCon "Some" (PVar "j")) () (EBinOp "+" (EVar "from") (EVar "j"))) (arm (PCon "None") () (EApp (EVar "stringLength") (EVar "s")))))))))
(DTypeSig false "resolve" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "Option") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "resolve" (PWild (PCon "Some" (PVar "ref"))) (EIf (EApp (EVar "isCommitId") (EVar "ref")) (EApp (EVar "Ok") (EVar "ref")) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "resolve" ((PVar "url") (PVar "ref")) (EMatch (EApp (EVar "remoteRefs") (EVar "url")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not list the refs of ")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "refs")) () (EApp (EApp (EApp (EVar "resolveRef") (EVar "url")) (EApp (EApp (EVar "optionOr") (ELit (LString "HEAD"))) (EVar "ref"))) (EVar "refs")))))
(DTypeSig false "resolveRef" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "String"))) (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String"))))))
(DFunDef false "resolveRef" ((PVar "url") (PLit (LString "HEAD")) (PVar "refs")) (EMatch (EApp (EApp (EVar "lookup") (ELit (LString "HEAD"))) (EVar "refs")) (arm (PCon "Some" (PVar "commit")) () (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "commit"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString " advertises no HEAD; name a branch, a tag or a commit")))))))
(DFunDef false "resolveRef" ((PVar "url") (PVar "ref") (PVar "refs")) (EIf (EApp (EVar "isQualified") (EVar "ref")) (EMatch (EApp (EApp (EVar "lookup") (EVar "ref")) (EVar "refs")) (arm (PCon "Some" (PVar "commit")) () (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "commit"))) (arm (PCon "None") () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` names no ref of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "")))))) (EApp (EVar "$fallthrough") (ELit LUnit))))
(DFunDef false "resolveRef" ((PVar "url") (PVar "ref") (PVar "refs")) (EMatch (ETuple (EApp (EApp (EVar "lookup") (EBinOp "++" (EBinOp "++" (ELit (LString "refs/heads/")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "")))) (EVar "refs")) (EApp (EApp (EVar "lookup") (EBinOp "++" (EBinOp "++" (ELit (LString "refs/tags/")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "")))) (EVar "refs"))) (arm (PTuple (PCon "Some" (PVar "branch")) (PCon "Some" (PVar "tag"))) () (EIf (EBinOp "==" (EVar "branch") (EVar "tag")) (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "branch")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` is both a branch ("))) (EApp (EVar "$core.display") (EVar "branch"))) (ELit (LString ") and a tag ("))) (EApp (EVar "$core.display") (EVar "tag"))) (ELit (LString ") of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "; write the commit you mean in full")))))) (arm (PTuple (PCon "Some" (PVar "branch")) (PCon "None")) () (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "branch"))) (arm (PTuple (PCon "None") (PCon "Some" (PVar "tag"))) () (EApp (EApp (EVar "commitOf") (EVar "url")) (EVar "tag"))) (arm (PTuple (PCon "None") (PCon "None")) () (EApp (EVar "Err") (EApp (EApp (EVar "unknownRef") (EVar "url")) (EVar "ref"))))))
(DTypeSig false "isQualified" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isQualified" ((PVar "ref")) (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "refs/heads/"))) (EVar "ref")) (EApp (EApp (EVar "startsWith") (ELit (LString "refs/tags/"))) (EVar "ref"))))
(DTypeSig false "unknownRef" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "unknownRef" ((PVar "url") (PVar "ref")) (EIf (EApp (EVar "isHexName") (EVar "ref")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` names no branch or tag of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "; a commit is written in full, as 40 lowercase hex digits"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString "` is not HEAD, a branch (refs/heads/"))) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString ") or a tag (refs/tags/"))) (EApp (EVar "$core.display") (EVar "ref"))) (ELit (LString ") of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "")))))
(DTypeSig false "isHexName" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isHexName" ((PVar "s")) (EBinOp "&&" (EBinOp ">" (EApp (EVar "stringLength") (EVar "s")) (ELit (LInt 0))) (EApp (EApp (EDictApp "all") (EVar "isHexDigit")) (EApp (EVar "toChars") (EVar "s")))))
(DTypeSig false "commitOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "String")))))
(DFunDef false "commitOf" ((PVar "url") (PVar "commit")) (EIf (EApp (EVar "isCommitId") (EVar "commit")) (EApp (EVar "Ok") (EVar "commit")) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString " names `"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "`, which is not a 40-digit lowercase hex commit"))))))
(DTypeSig false "addCommit" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))))
(DFunDef false "addCommit" ((PVar "stdlibDir") (PVar "dir") (PVar "url") (PVar "commit")) (EMatch (EApp (EApp (EVar "fetchEntry") (EVar "url")) (EVar "commit")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not fetch object ")) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString " of "))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "entry")) () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: ")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString " at "))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ""))))) (DoExpr (EMatch (EApp (EVar "readPackageName") (EVar "entry")) (arm (PCon "Some" (PVar "key")) () (EMatch (EApp (EVar "unusable") (EVar "key")) (arm (PCon "Some" (PVar "why")) () (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "byHand") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package's name `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))) (EVar "url")) (EVar "commit")))) (arm (PCon "None") () (EApp (EApp (EApp (EApp (EVar "write") (EVar "stdlibDir")) (EVar "dir")) (EVar "key")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "git+")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString ""))))))) (arm (PCon "None") () (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "unnamed") (EVar "entry")) (EVar "url")) (EVar "commit"))))))))))
(DTypeSig false "unusable" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "unusable" ((PVar "key")) (EIf (EApp (EVar "not") (EApp (EVar "isName") (EVar "key"))) (EVar "None") (EIf (EApp (EVar "isErr") (EApp (EVar "parseResult") (EBinOp "++" (EBinOp "++" (ELit (LString "import ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".x"))))) (EApp (EVar "Some") (EBinOp "++" (EBinOp "++" (ELit (LString "is a reserved word of the language, so `import ")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString ".x` cannot be written")))) (EIf (EVar "otherwise") (EVar "None") (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig false "byHand" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String")))))
(DFunDef false "byHand" ((PVar "why") (PVar "url") (PVar "commit")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Nothing was written; add the line by hand under `[dependencies]`, with a name of your own choosing: <name> = \"git+"))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "\""))))
(DTypeSig false "unnamed" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "unnamed" ((PVar "entry") (PVar "url") (PVar "commit")) (EBlock (DoLet false false (PVar "why") (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "entry"))) (ELit (LString "/medaka.toml")))) (EBlock (DoLet false false (PVar "refused") (EMatch (EApp (EVar "refusedName") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EVar "readManifestAt") (EVar "entry")))) (arm (PCon "Some" (PTuple (PVar "n") (PVar "text"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString " (line ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString ", `"))) (EApp (EVar "$core.display") (EApp (EVar "trimAscii") (EVar "text")))) (ELit (LString "`, is not read)")))) (arm (PCon "None") () (ELit (LString ""))))) (DoExpr (EBinOp "++" (EBinOp "++" (ELit (LString "its medaka.toml has no `[package] name` line the reader reads")) (EApp (EVar "$core.display") (EVar "refused"))) (ELit (LString "; a `name` line must be `name = \"<name>\"`, in double quotes"))))) (ELit (LString "it has no medaka.toml")))) (DoExpr (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the package at ")) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString " cannot be named: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ". Nothing was written; add the line by hand under `[dependencies]`, naming the package as its code is imported: <name> = \"git+"))) (EApp (EVar "$core.display") (EVar "url"))) (ELit (LString "#"))) (EApp (EVar "$core.display") (EVar "commit"))) (ELit (LString "\""))))))
(DTypeSig false "refusedName" (TyFun (TyApp (TyCon "List") (TyCon "ManifestLine")) (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "refusedName" ((PVar "ls")) (EApp (EApp (EVar "findMap") (EVar "refusedLine")) (EApp (EApp (EApp (EVar "linesOfKey") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString "package"))))) (ELit (LString "name"))) (EVar "ls"))))
(DTypeSig false "refusedLine" (TyFun (TyCon "ManifestLine") (TyApp (TyCon "Option") (TyTuple (TyCon "Int") (TyCon "String")))))
(DFunDef false "refusedLine" ((PCon "RefusedLine" (PVar "n") (PVar "text") PWild PWild)) (EApp (EVar "Some") (ETuple (EVar "n") (EVar "text"))))
(DFunDef false "refusedLine" (PWild) (EVar "None"))
(DTypeSig false "write" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int")))))))
(DFunDef false "write" ((PVar "stdlibDir") (PVar "dir") (PVar "key") (PVar "value")) (EBlock (DoLet false false (PVar "file") (EApp (EVar "manifestOf") (EVar "dir"))) (DoLet false false (PVar "lock") (EApp (EVar "lockOf") (EVar "file"))) (DoExpr (EMatch (EApp (EVar "makeDir") (EVar "lock")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EApp (EApp (EApp (EVar "lockHeld") (EVar "file")) (EVar "lock")) (EVar "why")))) (arm (PCon "Ok" PWild) () (EBlock (DoLet false false (PVar "code") (EApp (EApp (EApp (EApp (EApp (EVar "edited") (EVar "stdlibDir")) (EVar "dir")) (EVar "file")) (EVar "key")) (EVar "value"))) (DoExpr (EApp (EVar "unlock") (EVar "lock"))) (DoExpr (EVar "code"))))))))
(DTypeSig false "manifestOf" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "manifestOf" ((PVar "dir")) (EApp (EVar "canonicalOrSelf") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))))
(DTypeSig false "lockOf" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "lockOf" ((PVar "file")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ".lock"))))
(DTypeSig false "heldLock" (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "String")))))
(DFunDef false "heldLock" ((PVar "dir")) (EBlock (DoLet false false (PVar "file") (EApp (EVar "manifestOf") (EVar "dir"))) (DoLet false false (PVar "lock") (EApp (EVar "lockOf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "fileExists") (EVar "lock")) (EApp (EVar "Some") (EApp (EApp (EVar "staleLock") (EVar "file")) (EVar "lock"))) (EVar "None")))))
(DTypeSig false "lockHeld" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))))
(DFunDef false "lockHeld" ((PVar "file") (PVar "lock") (PVar "why")) (EIf (EApp (EVar "fileExists") (EVar "lock")) (EApp (EApp (EVar "staleLock") (EVar "file")) (EVar "lock")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not make the lock ")) (EApp (EVar "$core.display") (EVar "lock"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "why")))) (ELit (LString "")))))
(DTypeSig false "staleLock" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "String"))))
(DFunDef false "staleLock" ((PVar "file") (PVar "lock")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "another medaka add is writing ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString "; if none is running, remove "))) (EApp (EVar "$core.display") (EVar "lock"))) (ELit (LString " with rmdir "))) (EApp (EVar "$core.display") (EApp (EVar "shellWord") (EVar "lock")))) (ELit (LString ""))))
(DTypeSig false "shellWord" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shellWord" ((PVar "s")) (EIf (EBinOp "||" (EApp (EApp (EVar "contains") (ELit (LString " "))) (EVar "s")) (EApp (EApp (EVar "contains") (ELit (LString "'"))) (EVar "s"))) (EBinOp "++" (EBinOp "++" (ELit (LString "'")) (EApp (EVar "$core.display") (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "'"))) (ELit (LString "'\\''"))) (EVar "s")))) (ELit (LString "'"))) (EVar "s")))
(DTypeSig false "unlock" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "unlock" ((PVar "lock")) (EMatch (EApp (EVar "removeDir") (EVar "lock")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: could not delete the lock ")) (EApp (EVar "$core.display") (EVar "lock"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "why")))) (ELit (LString "; delete it before the next medaka add")))))))
(DTypeSig false "edited" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Int"))))))))
(DFunDef false "edited" ((PVar "stdlibDir") (PVar "dir") (PVar "file") (PVar "key") (PVar "value")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not read ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EVar "hostText") (EVar "why")))) (ELit (LString ""))))) (arm (PCon "Ok" (PVar "text")) () (EMatch (EApp (EApp (EVar "setDependencyLine") (EVar "text")) (ERecordCreate "NewDep" ((fa "ndName" (EVar "key")) (fa "ndValue" (EVar "value"))))) (arm (PCon "Err" (PVar "fault")) () (EBlock (DoExpr (EApp (EApp (EApp (EApp (EApp (EVar "faulted") (EVar "stdlibDir")) (EVar "dir")) (EVar "file")) (EVar "key")) (EVar "fault"))) (DoExpr (ELit (LInt 1))))) (arm (PCon "Ok" (PVar "edit")) () (EMatch (EFieldAccess (EVar "edit") "deChange") (arm (PCon "Unchanged") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` already is "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString "; nothing written"))))) (DoExpr (EApp (EApp (EVar "runFetch") (EVar "stdlibDir")) (EListLit (EVar "dir")))))) (arm (PVar "change") () (EBlock (DoLet false false (PVar "wasClean") (EApp (EApp (EVar "clean") (EVar "stdlibDir")) (EVar "dir"))) (DoExpr (EMatch (EApp (EApp (EApp (EVar "replaceText") (EVar "file")) (EVar "text")) (EFieldAccess (EVar "edit") "deText")) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "refuse") (EVar "why"))) (arm (PCon "Ok" PWild) () (EMatch (EApp (EApp (EApp (EApp (EApp (EApp (EVar "judged") (EVar "stdlibDir")) (EVar "dir")) (EVar "file")) (EVar "text")) (EVar "edit")) (EVar "wasClean")) (arm (PCon "False") () (ELit (LInt 1))) (arm (PCon "True") () (EBlock (DoExpr (EApp (EVar "putStrLn") (EApp (EApp (EApp (EApp (EApp (EVar "said") (EVar "key")) (EVar "value")) (EVar "file")) (EFieldAccess (EVar "edit") "deLine")) (EVar "change")))) (DoExpr (EApp (EApp (EApp (EApp (EApp (EApp (EVar "filled") (EVar "stdlibDir")) (EVar "dir")) (EVar "file")) (EVar "text")) (EVar "edit")) (EVar "wasClean")))))))))))))))))
(DTypeSig false "said" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "DepChange") (TyCon "String")))))))
(DFunDef false "said" ((PVar "key") (PVar "value") (PVar "file") (PVar "line") (PCon "Replaced" (PVar "old"))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: replaced ")) (EApp (EVar "$core.display") (EVar "old"))) (ELit (LString " with "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString " for `"))) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` at "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))
(DFunDef false "said" ((PVar "key") (PVar "value") (PVar "file") (PVar "line") PWild) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: added `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` = "))) (EApp (EVar "$core.display") (EVar "value"))) (ELit (LString " at "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "line")))) (ELit (LString ""))))
(DTypeSig false "faulted" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEditFault") (TyEffect ("IO") None (TyCon "Unit"))))))))
(DFunDef false "faulted" (PWild PWild (PVar "file") PWild (PCon "DuplicateKey" (PVar "ls"))) (EApp (EVar "complain") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "a dependency is declared twice in ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " (lines "))) (EApp (EVar "$core.display") (EApp (EVar "unwords") (EApp (EApp (EMethodRef "map") (EVar "intToString")) (EVar "ls"))))) (ELit (LString "): keep one")))))
(DFunDef false "faulted" (PWild PWild PWild PWild (PCon "BadValue")) (EApp (EVar "complain") (EApp (EVar "unwritable") (ELit (LString "the URL")))))
(DFunDef false "faulted" (PWild PWild PWild (PVar "key") (PCon "BadKey")) (EApp (EVar "complain") (EBinOp "++" (EBinOp "++" (ELit (LString "the package's name `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` is not a dependency name (one import segment: a letter or `_`, then letters, digits and `_`; not `_` alone)")))))
(DFunDef false "faulted" (PWild PWild (PVar "file") (PVar "key") (PCon "TailAfterValue" (PVar "n") (PVar "t"))) (EApp (EVar "complain") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the line of `")) (EApp (EVar "$core.display") (EVar "key"))) (ELit (LString "` in "))) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString ":"))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " has text after its value (`"))) (EApp (EVar "$core.display") (EVar "t"))) (ELit (LString "`); delete it or correct the line, then run medaka add again")))))
(DFunDef false "faulted" ((PVar "stdlibDir") (PVar "dir") (PVar "file") PWild (PCon "ReaderFault")) (EBlock (DoExpr (EMatch (EApp (EApp (EVar "faultsOf") (EVar "stdlibDir")) (EVar "dir")) (arm (PCon "Some" (PVar "e")) () (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EVar "e")))) (arm (PCon "None") () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " has a dependency line the reader refuses; `medaka check` names it"))))))) (DoExpr (EApp (EVar "ePutStrLn") (ELit (LString "medaka add: nothing was written"))))))
(DTypeSig false "judgeEntry" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "judgeEntry" ((PVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EVar "dir")))) (ELit (LString "/medaka.toml"))))
(DTypeSig false "faultsOf" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "Option") (TyCon "LoadError"))))))
(DFunDef false "faultsOf" ((PVar "stdlibDir") (PVar "dir")) (EBlock (DoLet false false (PVar "entry") (EApp (EVar "judgeEntry") (EVar "dir"))) (DoExpr (EApp (EApp (EVar "packageFaultsOf") (EVar "entry")) (EApp (EApp (EVar "targetSearchRoots") (EVar "stdlibDir")) (EVar "entry"))))))
(DTypeSig false "clean" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "clean" ((PVar "stdlibDir") (PVar "dir")) (EMatch (EApp (EApp (EVar "faultsOf") (EVar "stdlibDir")) (EVar "dir")) (arm (PCon "None") () (EVar "True")) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") PWild)) () (EApp (EApp (EDictApp "all") (EVar "isNotFetched")) (EVar "errs"))) (arm (PCon "Some" PWild) () (EVar "False"))))
(DTypeSig false "judged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Bool")))))))))
(DFunDef false "judged" ((PVar "stdlibDir") (PVar "dir") (PVar "file") (PVar "before") (PVar "edit") (PVar "wasClean")) (EMatch (EApp (EApp (EVar "faultsOf") (EVar "stdlibDir")) (EVar "dir")) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") (PVar "notes"))) () (EIf (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "rejects") (EVar "wasClean")) (EApp (EVar "judgeEntry") (EVar "dir"))) (EFieldAccess (EVar "edit") "deLine"))) (EVar "errs")) (EBlock (DoExpr (EApp (EApp (EApp (EApp (EVar "takenBack") (EVar "file")) (EVar "before")) (EVar "edit")) (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes")))) (DoExpr (EVar "False"))) (EVar "True"))) (arm PWild () (EVar "True"))))
(DTypeSig false "filled" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyFun (TyCon "Bool") (TyEffect ("IO") None (TyCon "Int")))))))))
(DFunDef false "filled" ((PVar "stdlibDir") (PVar "dir") (PVar "file") (PVar "before") (PVar "edit") (PVar "wasClean")) (EBlock (DoLet false false (PVar "code") (EApp (EApp (EVar "runFetch") (EVar "stdlibDir")) (EListLit (EVar "dir")))) (DoExpr (EIf (EBinOp "==" (EVar "code") (ELit (LInt 0))) (ELit (LInt 0)) (EMatch (EApp (EApp (EVar "faultsOf") (EVar "stdlibDir")) (EVar "dir")) (arm (PCon "Some" (PCon "LoadPackages" (PVar "errs") PWild)) () (EIf (EApp (EApp (EDictApp "any") (EApp (EApp (EApp (EVar "rejects") (EVar "wasClean")) (EApp (EVar "judgeEntry") (EVar "dir"))) (EFieldAccess (EVar "edit") "deLine"))) (EVar "errs")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "restored") (EVar "file")) (EVar "before")) (EVar "edit"))) (DoExpr (ELit (LInt 1)))) (EVar "code"))) (arm PWild () (EVar "code")))))))
(DTypeSig false "rejects" (TyFun (TyCon "Bool") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "PackageError") (TyCon "Bool"))))))
(DFunDef false "rejects" ((PVar "wasClean") (PVar "manifest") (PVar "n") (PVar "err")) (EBinOp "||" (EApp (EApp (EApp (EVar "atLine") (EVar "manifest")) (EVar "n")) (EVar "err")) (EBinOp "&&" (EVar "wasClean") (EApp (EVar "not") (EApp (EVar "isNotFetched") (EVar "err"))))))
(DTypeSig false "atLine" (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "PackageError") (TyCon "Bool")))))
(DFunDef false "atLine" ((PVar "manifest") (PVar "n") (PVar "err")) (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ETuple (EVar "manifest") (EVar "n"))))) (EApp (EVar "sitesOf") (EVar "err"))))
(DTypeSig false "sitesOf" (TyFun (TyCon "PackageError") (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyCon "Int")))))
(DFunDef false "sitesOf" ((PCon "TwoRoots" (PVar "a") (PVar "b"))) (EListLit (EApp (EVar "siteOf") (EVar "a")) (EApp (EVar "siteOf") (EVar "b"))))
(DFunDef false "sitesOf" ((PCon "ShadowingName" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "MissingDirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "NotADirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "BadForm" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "NotFetched" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "NoCacheDirectory" (PVar "l"))) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "LeavesEntry" (PVar "l") PWild)) (EListLit (EApp (EVar "siteOf") (EVar "l"))))
(DFunDef false "sitesOf" ((PCon "UnreadLine" (PVar "u"))) (EListLit (ETuple (EFieldAccess (EVar "u") "urManifest") (EFieldAccess (EVar "u") "urLine"))))
(DTypeSig false "siteOf" (TyFun (TyCon "DepLine") (TyTuple (TyCon "String") (TyCon "Int"))))
(DFunDef false "siteOf" ((PVar "l")) (ETuple (EFieldAccess (EVar "l") "dlManifest") (EFieldAccess (EVar "l") "dlLine")))
(DTypeSig false "takenBack" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyFun (TyCon "LoadError") (TyEffect ("IO") None (TyCon "Unit")))))))
(DFunDef false "takenBack" ((PVar "file") (PVar "before") (PVar "edit") (PVar "e")) (EBlock (DoExpr (EApp (EVar "ePutStrLn") (EApp (EVar "loadErrorMessage") (EApp (EVar "withoutNotFetched") (EVar "e"))))) (DoExpr (EApp (EApp (EApp (EVar "restored") (EVar "file")) (EVar "before")) (EVar "edit")))))
(DTypeSig false "restored" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "DepEdit") (TyEffect ("IO") None (TyCon "Unit"))))))
(DFunDef false "restored" ((PVar "file") (PVar "before") (PVar "edit")) (EMatch (EApp (EApp (EApp (EVar "replaceText") (EVar "file")) (EFieldAccess (EVar "edit") "deText")) (EVar "before")) (arm (PCon "Ok" PWild) () (EApp (EVar "ePutStrLn") (ELit (LString "medaka add: the line was rejected and has been taken back")))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "ePutStrLn") (EBinOp "++" (EBinOp "++" (ELit (LString "medaka add: the line was rejected, and could not be taken back: ")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTypeSig false "withoutNotFetched" (TyFun (TyCon "LoadError") (TyCon "LoadError")))
(DFunDef false "withoutNotFetched" ((PCon "LoadPackages" (PVar "errs") (PVar "notes"))) (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "err")) (EApp (EVar "not") (EApp (EVar "isNotFetched") (EVar "err"))))) (EVar "errs")) (arm (PList) () (EApp (EApp (EVar "LoadPackages") (EVar "errs")) (EVar "notes"))) (arm (PVar "shown") () (EApp (EApp (EVar "LoadPackages") (EVar "shown")) (EVar "notes")))))
(DFunDef false "withoutNotFetched" ((PVar "e")) (EVar "e"))
(DTypeSig false "replaceText" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "replaceText" ((PVar "file") (PVar "seen") (PVar "text")) (EApp (EApp (EVar "mapErr") (EVar "hostText")) (EApp (EApp (EApp (EVar "stageReplace") (EVar "file")) (EVar "seen")) (EVar "text"))))
(DTypeSig false "stageReplace" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))
(DFunDef false "stageReplace" ((PVar "file") (PVar "seen") (PVar "text")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fileMode") (EVar "file"))) (ELam ((PVar "mode")) (EApp (EApp (EVar "$core.andThen") (EApp (EVar "createFileIn") (EApp (EVar "dirOf") (EVar "file")))) (ELam ((PVar "staged")) (EApp (EApp (EVar "tidy") (EVar "staged")) (EApp (EApp (EApp (EApp (EApp (EVar "staging") (EVar "file")) (EVar "seen")) (EVar "text")) (EVar "mode")) (EVar "staged"))))))))
(DTypeSig false "tidy" (TyFun (TyCon "String") (TyFun (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "tidy" ((PVar "staged") (PCon "Err" (PVar "why"))) (EBlock (DoExpr (EApp (EVar "dropFile") (EVar "staged"))) (DoExpr (EApp (EVar "Err") (EVar "why")))))
(DFunDef false "tidy" (PWild (PVar "done")) (EVar "done"))
(DTypeSig false "staging" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit")))))))))
(DFunDef false "staging" ((PVar "file") (PVar "seen") (PVar "text") (PVar "mode") (PVar "staged")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "writeFileMode") (EVar "staged")) (EVar "mode")) (EVar "text"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EVar "fsync") (EVar "staged"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "unchanged") (EVar "file")) (EVar "seen"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "rename") (EVar "staged")) (EVar "file"))) (ELam ((PVar "$do$x")) (EMatch (EVar "$do$x") (arm (PLit LUnit) () (EApp (EVar "Ok") (EApp (EVar "syncDir") (EApp (EVar "dirOf") (EVar "file")))))))))))))))))))))
(DTypeSig false "unchanged" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Unit"))))))
(DFunDef false "unchanged" ((PVar "file") (PVar "seen")) (EMatch (EApp (EVar "readFile") (EVar "file")) (arm (PCon "Ok" (PVar "now")) () (EIf (EBinOp "==" (EVar "now") (EVar "seen")) (EApp (EVar "Ok") (ELit LUnit)) (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " changed while medaka add ran; nothing was written")))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "could not read ")) (EApp (EVar "$core.display") (EVar "file"))) (ELit (LString " again: "))) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString "")))))))
(DTypeSig false "dropFile" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "dropFile" ((PVar "path")) (EMatch (EApp (EVar "removeFile") (EVar "path")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
(DTypeSig false "syncDir" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Unit"))))
(DFunDef false "syncDir" ((PVar "dir")) (EMatch (EApp (EVar "fsync") (EVar "dir")) (arm (PCon "Ok" PWild) () (ELit LUnit)) (arm (PCon "Err" PWild) () (ELit LUnit))))
