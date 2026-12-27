# META
source_lines=899
stages=DESUGAR,MARK
# SOURCE
-- compiler/tools/mcp_changed.mdk — the check of a change: some files, with every file of
-- their project that depends on them, in one answer.
--
-- A file under a project's manifest, or of the library, is checked with its dependents
-- (`tools.change_check`).  A file with no manifest above it is a program of its own:
-- the caller checks it alone, and with it the files with no manifest above them that
-- read it through their imports.
--
-- The checks the files asked for need are always made.  Each further one, which reaches
-- more of their dependents, is started only within the caller's seconds, and the answer
-- says how many are left: a snapshot keeps what its checks found, so the same call goes
-- on from there.
--
-- An error is reported wherever it is.  A warning is reported in the files asked for,
-- and counted elsewhere, since a change does not make the warnings of a file it leaves
-- as it was.

import driver.diagnostics.{diagIsError}
import hash_map.{get as hmGet, insertInPlace as hmSet, new as hmNew}
import json.{Json(..), jArray, jObject}
import char.{isAlphaNumAscii}
import list.{head, reverse, sort, take, unique}
import path.{normalize}
import string.{
  chars, contains, endsWith, join, replaceAll, split, splitOnce, startsWith,
  stripPrefix, stripSuffix, trim
}
import support.cli_targets.{collectMdkFiles}
import support.path.{baseOf, canonicalOrSelf, dirOf}
import support.util.{gitAsksOnly}
import tools.agent_symbols.{
  Coverage(..), Session, Source(..), coverageOf, isCurrent, openSnapshot,
  pathInSnapshot, projectSources, rootOf, snapshotRoot, sourceText
}
import tools.change_check.{
  ScopeCheck(..), Toolchain(..), checkScope, packageReaders, reachingPackages
}
import tools.diagnostic_delta.{Finding(..), mistakes}
import tools.import_hints.{withImportHints}
import tools.mcp_edits.{findingFiles, profileText}
import tools.mcp_summary.{counted, fileLines, items}

-- The `.mdk` files under the directory [dir] that differ from the commit [since], or
-- that git does not track and does not ignore.  A file that was deleted is not one.
export
changedFiles : String -> String -> <IO> Result String (List String)
changedFiles dir since = map (change => change.chFiles) (changedSince dir since)

-- What differs from a commit.  [chFiles] are the `.mdk` files that differ or are
-- new.  [chManifests] are the manifests (`medaka.toml`) that differ, are new or
-- are gone: a manifest decides the target and the dependencies of every file of
-- its project, so a change to one is a change to them all, and with it gone the
-- files it held are another project's or programs of their own.  [chAdded] are
-- the manifests among them that are new: one takes the files under it out of
-- the project above.
--
-- The other fields are the paths that no longer stand for what they did, so
-- that an import which read a module through one reads another now, or none.
-- [chGone] are those that are gone: a file, a directory, a link.  [chLinks] are
-- the links that changed and those that reach a changed path, and [chOutside]
-- those among them that lead out of the repository, where nothing was
-- compared.  [chRepos] are the git repositories of their own, a submodule or
-- one nested and untracked, that differ: git says no more of one than that, so
-- every `.mdk` file under it is among [chFiles].  [chNames] are the names an
-- import of a module behind one of these paths has to write, and
-- [chImporters] the files under the directory whose imports write one.
public export data Change = Change {
  chFiles : List String,
  chManifests : List String,
  chAdded : List String,
  chGone : List String,
  chLinks : List String,
  chOutside : List String,
  chRepos : List String,
  chNames : List String,
  chImporters : List String,
} deriving (Eq, Debug)

-- Whether [change] holds nothing.
export
nothingChanged : Change -> Bool
nothingChanged change = all isEmpty [
  change.chFiles,
  change.chManifests,
  change.chGone,
  change.chLinks,
  change.chRepos,
]

-- What differs from the commit [since] under the directory [dir], and the
-- manifest above it that governs it.
export
changedSince : String -> String -> <IO> Result String Change
changedSince dir since =
  if startsWith "-" since || trim since == "" then
    Err "`since` names a commit, such as `HEAD` or `origin/main`"
  else do
    -- Without `--no-renames` a path that was renamed is listed under its new
    -- name alone, and the name it left is not seen to be gone.
    tracked <- gitNames dir [
      "diff", "--name-only", "--no-renames", "--relative", "-z", since, "--"
    ]
    others <- gitNames dir ["ls-files", "--others", "--exclude-standard", "-z"]
    added <- gitNames dir [
      "diff",
      "--name-only",
      "--no-renames",
      "--diff-filter=A",
      "--relative",
      "-z",
      since,
      "--",
    ]
    top <- gitNames dir ["rev-parse", "--show-toplevel"]
    let above = canonicalOrSelf (trim (optionOr "." (head top)))
    let under = if dir == "." then identity else path => "\{dir}/\{path}"
    -- git names a repository of its own as a directory: a submodule by its
    -- path, one nested and untracked with a `/` after it.
    let named = map (name => under (optionOr name (stripSuffix "/" name)))
    let listed = unique (sort (named (tracked ++ others)))
    reaching <- linksReaching dir since above
    let changedLinks = filter isLink listed
    let inside link = isDirectory link && isUnder above (canonicalOrSelf link)
    let outside =
      filter
        (link => isDirectory link && not (isUnder above (canonicalOrSelf link)))
        changedLinks
    let repos = filter (path => isDirectory path && not (isLink path)) listed
    -- A link to a directory that changed stands for other files than it did,
    -- which did not change themselves.  One that leads out of the repository
    -- is not entered: nothing bounds what it holds.
    let opened = flatMap collectMdkFiles (repos ++ filter inside changedLinks)
    let paths = unique (sort (listed ++ flatMap snd reaching ++ opened))
    let sources = filter (endsWith ".mdk") paths
    let links = unique (sort (changedLinks ++ map fst reaching))
    let gone = filter (path => importable path && isGone path) paths
    let fresh =
      unique
        (sort (filter fileExists (filter isManifest (named (added ++ others)))))
    let names =
      unique
        (sort
          (filterMap importName (gone ++ links ++ repos ++ map dirAt fresh)))
    -- The manifests that name such a path as it was: a dependency by its
    -- directory reads another package now, or none.
    let directories = filter (path => not (endsWith ".mdk" path)) gone
    naming <- manifestsNaming
      dir
      (filterMap importName (directories ++ links ++ repos))
    importers <- importersOf dir names
    Ok Change {
      chFiles = filter fileExists sources,
      chManifests =
        unique (sort (filter isManifest paths ++ naming))
          ++ manifestAbove dir since,
      chAdded = fresh,
      chGone = gone,
      chLinks = links,
      chOutside = outside,
      chRepos = repos,
      chNames = names,
      chImporters = importers,
    }

isDirectory : String -> <IO> Bool
isDirectory path = isOk (listDir path)

isLink : String -> <IO> Bool
isLink path = isSymlink path == Ok True

-- Whether nothing is at [path], not a link either.
isGone : String -> <IO> Bool
isGone path =
  not (fileExists path) && not (isDirectory path) && not (isLink path)

-- Whether [path] is, or is under, the directory [above].
isUnder : String -> String -> Bool
isUnder above path = path == above || startsWith "\{above}/" path

-- Whether a module can be read at [path] or through it: a source file, or a
-- name with no extension, which a directory, a link or a submodule has.
importable : String -> Bool
importable path = endsWith ".mdk" path || not (contains "." (baseOf path))

-- The name an import of a module at [path], or behind it, has to write: the
-- last segment of the path without `.mdk`.  None when no import can write it.
importName : String -> Option String
importName path =
  let name = moduleStem path
  if name /= "" && all (c => isAlphaNumAscii c || c == '_') (chars name) then
    Some name
  else
    None

-- The files under [dir] that git tracks, or neither tracks nor ignores, whose
-- imports write one of [names] as a segment of a module's name.  Those in a
-- directory whose name starts with a dot are left out, as a project's are.
importersOf : String -> List String -> <IO> Result String (List String)
importersOf _ [] = Ok []
importersOf dir names =
  map
    (filter (path => not (inDotDirectory path)))
    (gitMatches dir ["-E", "-e", importPattern names, "--", "*.mdk"])

-- The lines that write an import of a module with one of [names] as a segment.
importPattern : List String -> String
importPattern names =
  "^[[:space:]]*import[[:space:]]+([A-Za-z0-9_]+[.])*(\{join "|" names})([.[:space:]{]|$)"

inDotDirectory : String -> Bool
inDotDirectory path = any (startsWith ".") (split "/" path)

-- The files under [dir] that [keep] admits and that read one of the files
-- [targets] through an import, or read a file that does.  A file with no
-- manifest above it resolves an import from its own directory, or from the
-- directory of the program that reached it, which is above its own: so a line
-- `import a.b` in a file reads [target] when `a/b.mdk` ends the target's path
-- and what is before it is the file's directory or above it.
export
readersOf : String -> (String -> <IO> Bool) -> List String -> <IO> List String
readersOf dir keep targets =
  let seen = hmNew ()
  each (target => hmSet (canonicalOrSelf target) () seen) targets
  let fresh file =
    let real = canonicalOrSelf file
    if isSome (hmGet real seen) then
      False
    else
      hmSet real () seen
      True
  let admit file = keep file && fresh file
  let go steps from =
    if steps == 0 || isEmpty from then
      []
    else
      let found = filter admit (importing dir from)
      found ++ go (steps - 1) found
  go readerSteps targets

-- How many imports a search for readers follows from a changed file.
readerSteps : Int
readerSteps = 8

-- The files under [dir] with an import that reads one of [targets].
importing : String -> List String -> <IO> List String
importing dir targets =
  let reals = map canonicalOrSelf targets
  match unique (sort (filterMap importName targets))
    [] => []
    names =>
      let under = if dir == "." then identity else path => "\{dir}/\{path}"
      let asked =
        gitAsksOnly
          ++ ["-C", dir, "grep", "--untracked", "-z", "-E", "-e"]
          ++ [importPattern names, "--", "*.mdk"]
      match runCommand "git" asked
        Ok (0, out, _) =>
          unique
            (sort
              (filterMap
                (line => match splitOnce "\0" line
                  Some (file, text) if not (inDotDirectory file)
                    && any (reads (under file) text) reals => Some (under file)
                  _ => None)
                (split "\n" out)))
        _ => []

-- Whether the import line [text] of [file] reads the file at the real path
-- [target].
reads : String -> String -> String -> <IO> Bool
reads file text target =
  let from = canonicalOrSelf (dirAt file)
  any
    (segments => match stripSuffix "/\{join "/" segments}.mdk" target
      Some above => isUnder above from
      None => False)
    (spelled text)

-- The modules an import line can name: `import a.b` reads the module `a.b`, or
-- the name `b` of the module `a`.
spelled : String -> List (List String)
spelled text =
  let rest = trim (optionOr "" (stripPrefix "import" (trim text)))
  let token = optionOr "" (head (split " " (replaceAll "{" " " rest)))
  match filter (/= "") (split "." token)
    [] => []
    [one] => [[one]]
    segments => [segments, take (length segments - 1) segments]

-- The manifests under [dir] that hold one of [names] as a segment of a path
-- in quotes, as a dependency's directory is written.
manifestsNaming : String -> List String -> <IO> Result String (List String)
manifestsNaming _ [] = Ok []
manifestsNaming dir names =
  let pattern = "\"([^\"]*/)?(\{join "|" names})(/[^\"]*)?\""
  gitMatches dir ["-E", "-e", pattern, "--", "medaka.toml", "*/medaka.toml"]

-- The change that is the files [files] and the manifests [manifests], and no
-- path that is gone or stands for something else.
export
changeOf : List String -> List String -> Change
changeOf files manifests = Change {
  chFiles = files,
  chManifests = manifests,
  chAdded = [],
  chGone = [],
  chLinks = [],
  chOutside = [],
  chRepos = [],
  chNames = [],
  chImporters = [],
}

-- The files under [dir] that `git grep` finds for [args], tracked or not.
gitMatches : String -> List String -> <IO> Result String (List String)
gitMatches dir args =
  let under = if dir == "." then identity else path => "\{dir}/\{path}"
  let asked =
    gitAsksOnly ++ ["-C", dir, "grep", "--untracked", "-l", "-z"] ++ args
  match runCommand "git" asked
    Ok (0, out, _) => Ok (map under (filter (/= "") (split "\0" out)))
    -- Status 1 is no match.
    Ok (1, _, _) => Ok []
    Ok (_, _, err) => Err "git could not search the imports (\{firstLine err})"
    Err why => Err "git could not be run (\{why})"

-- The links git tracks under [dir] that reach a changed path of the
-- repository at [above], each with the paths through it that changed: the
-- link when it stands for the path or for something under it, and the path
-- through it when it stands for a directory above the path.  The changed paths
-- are the whole repository's: a link can lead out of [dir].
linksReaching : String ->
  String ->
  String ->
  <IO> Result String (List (String, List String))
linksReaching dir since above = do
  entries <- gitNames dir ["ls-files", "-s", "-z"]
  let under = if dir == "." then identity else path => "\{dir}/\{path}"
  let links = map under (filterMap linkEntry entries)
  if isEmpty links then
    Ok []
  else do
    tracked <- gitNames dir [
      "diff", "--name-only", "--no-renames", "-z", since, "--"
    ]
    others <- gitNames dir [
      "ls-files", "--others", "--exclude-standard", "-z", "--full-name", "--",
      ":/"
    ]
    let place name = "\{above}/\{optionOr name (stripSuffix "/" name)}"
    let changed = map (name => realOrWritten (place name)) (tracked ++ others)
    Ok (flatMap (reachedBy changed) links)

-- The path of a `git ls-files -s` entry that is a link (mode 120000).
linkEntry : String -> Option String
linkEntry entry = match split "\t" entry
  [about, path] if startsWith "120000 " about => Some path
  _ => None

-- The real path of [path], or the path as written, tidied, when nothing is
-- there to resolve.
realOrWritten : String -> <IO> String
realOrWritten path = resultOrElse (_ => normalize path) (canonicalizePath path)

-- What [link] stands for: its real path, or for a link that leads nowhere the
-- path its text names.
standsFor : String -> <IO> String
standsFor link = match (canonicalizePath link, readLink link)
  (Ok real, _) => real
  (_, Ok text) if startsWith "/" text => normalize text
  (_, Ok text) => normalize "\{canonicalOrSelf (dirAt link)}/\{text}"
  _ => link

-- [link] with the paths through it that changed, when one of the real paths
-- [changed] is what it stands for, is under that, or is above it.
reachedBy : List String -> String -> <IO> List (String, List String)
reachedBy changed link =
  let target = standsFor link
  let through =
    flatMap
      (path =>
        if path == target || startsWith "\{path}/" target then
          [link]
        else match stripPrefix "\{target}/" path
          Some rest => ["\{link}/\{rest}"]
          None => [])
      changed
  if isEmpty through then [] else [(link, unique (sort through))]

-- The manifest above [dir] that governs it, when it differs from [since], is new
-- or is gone.  The nearest decides: one further up is another project's, and with
-- a manifest in [dir] itself none above governs it.
manifestAbove : String -> String -> <IO> List String
manifestAbove dir since =
  if fileExists "\{dir}/medaka.toml" then
    []
  else match (runCommand
    "git"
    (gitAsksOnly ++ ["-C", dir, "rev-parse", "--show-cdup"]))
    Ok (0, up, _) =>
      nearestAbove since (dirAbove dir) (count (== "..") (split "/" (trim up)))
    _ => []

nearestAbove : String -> String -> Int -> <IO> List String
nearestAbove since up levels =
  if levels <= 0 then
    []
  else
    let manifest = "\{up}/medaka.toml"
    let differs = gitNames up [
      "diff", "--name-only", "--relative", "-z", since, "--", "medaka.toml"
    ]
    let untracked = gitNames up [
      "ls-files", "--others", "--exclude-standard", "-z", "--", "medaka.toml"
    ]
    match (differs, untracked)
      (Ok [], Ok []) if fileExists manifest => []
      (Ok [], Ok []) => nearestAbove since (dirAbove up) (levels - 1)
      (Ok _, Ok _) => [manifest]
      _ => []

isManifest : String -> Bool
isManifest path = path == "medaka.toml" || endsWith "/medaka.toml" path

gitNames : String -> List String -> <IO> Result String (List String)
gitNames dir args = match runCommand "git" (gitAsksOnly ++ ["-C", dir] ++ args)
  Ok (0, out, _) => Ok (filter (/= "") (split "\0" out))
  Ok (_, _, err) if contains "ot a git repository" err =>
    Err "the working directory is not in a git repository"
  Ok (_, _, err) =>
    Err "git could not say which files changed (\{firstLine err})"
  Err why => Err "git could not be run (\{why})"

firstLine : String -> String
firstLine text = match split "\n" (trim text)
  first :: _ => first
  [] => ""

-- What a check of files with their dependents says.  [cdFiles] are the
-- `{"file", "diagnostics"}` entries to report, [cdLines] the answer's text for the
-- projects, and [cdProjects] a member for each.  [cdAlone] are the files that are
-- programs of their own, which no check here read.
public export data Changed = Changed {
  cdFiles : List Json,
  cdLines : List String,
  cdProjects : List Json,
  cdErrors : Int,
  cdAlone : List String,
}

mostNamed : Int
mostNamed = 20

-- The check of the files of [change], each with the files of its project that
-- depend on it, and of every file of a project whose manifest is one of its
-- manifests; where a manifest is gone and no project is above it, of each file
-- under its directory as a program of its own.  A file that imports a module that
-- is gone is checked as a changed file is, and so are the files under [dir]
-- with no manifest above them that read a changed file with none.  The checks
-- of dependents load about [limit] files in all, and with [within] none that
-- the files do not need is started after that many seconds.
export
checkWithDependents : Session ->
  Toolchain ->
  Int ->
  Option Int ->
  String ->
  Change ->
  <IO> Changed
checkWithDependents session toolchain limit within dir change =
  let files = change.chFiles
  let manifests = change.chManifests
  let stdlibDir = toolchain.tcStdlibDir
  let started = monotonicSec ()
  let mayStart () = match within
    Some seconds => monotonicSec () - started < intToFloat seconds
    None => True
  let roots = hmNew ()
  let order = Ref []
  let alone = Ref []
  let standing = hmNew ()
  let standAlone =
    file =>
      let real = canonicalOrSelf file
      if isNone (hmGet real standing) then
        hmSet real () standing
        alone := file :: !alone
  let listed = hmNew ()
  let changedIn =
    root file =>
      let real = canonicalOrSelf file
      if isNone (hmGet real listed) then
        hmSet real () listed
        if isNone (hmGet root roots) then order := root :: !order
        hmSet root (file :: optionOr [] (hmGet root roots)) roots
  each
    (file =>
      let root = rootOf stdlibDir file
      if isProject stdlibDir root then changedIn root file else standAlone file)
    files
  -- A path that is gone, or that stands for something else now, changes what
  -- an import reads without changing the file that writes it.  The files whose
  -- imports name one are checked as changed files.
  each
    (file =>
      let root = rootOf stdlibDir file
      if isProject stdlibDir root then changedIn root file else standAlone file)
    change.chImporters
  -- A project's files are found by what depends on them.  A file with no
  -- manifest above it has no project to say so: its readers are found by
  -- their imports.
  let outsideProjects file = not (isProject stdlibDir (rootOf stdlibDir file))
  let readers = readersOf dir outsideProjects (reverse !alone)
  each standAlone readers
  let readerLines = match length readers
    0 => []
    1 => [
      "The 1 file with no manifest above it that reads a changed file through its imports is checked alone as well.",
    ]
    n => [
      "The \{intToString n} files with no manifest above them that read a changed file through their imports are checked alone as well.",
    ]
  let pathLines =
    map (path => "\{path} is gone.") change.chGone
      ++ map
        (link =>
          if any (== link) change.chOutside then
            "\{link} is a link that leads out of the repository: what it leads to was not compared."
          else
            "\{link} is a link, and what it stands for differs.")
        change.chLinks
      ++ map
        (repo =>
          "\{repo} is a git repository of its own, and differs: every .mdk file under it is taken as changed.")
        change.chRepos
  let importerLines = match (change.chNames, length change.chImporters)
    ([], _) => []
    (names, 0) => [
      "No file under the working directory writes an import that names \{quoted names}.",
    ]
    (names, 1) => [
      "The 1 file under the working directory whose imports name \{quoted names} is checked as a changed file.",
    ]
    (names, n) => [
      "The \{intToString n} files under the working directory whose imports name \{quoted names} are checked as changed files.",
    ]
  let governed = hmNew ()
  let govern =
    root =>
      hmSet (canonicalOrSelf root) () governed
      if isNone (hmGet root roots) then
        order := root :: !order
        hmSet root [] roots
  -- A new manifest takes the files under it out of the project above, whose
  -- imports of them no longer resolve.
  let addedLines =
    flatMap
      (manifest =>
        let above = rootOf stdlibDir (dirAbove (dirAt manifest))
        if isProject stdlibDir above then
          govern above
          [
            "\{manifest} is new: the files under it left the project at \{above}, so every file of that project is checked.",
          ]
        else
          [])
      change.chAdded
  each
    (manifest =>
      let root = rootOf stdlibDir (dirAt manifest)
      if isProject stdlibDir root then
        govern root
      else
        -- A file under a manifest of its own further down is that project's
        -- still, and that project did not change.  The directory can be gone
        -- with its manifest.
        match listDir (dirAt manifest)
          Ok _ =>
            each
              (file =>
                if not (isProject stdlibDir (rootOf stdlibDir file)) then
                  standAlone file)
              (collectMdkFiles (dirAt manifest))
          Err _ => ())
    manifests
  let changedRoots = reverse !order
  let changed = hmNew ()
  each (root => hmSet (canonicalOrSelf root) () changed) changedRoots
  -- A project that reads a changed one has its files that import the changed
  -- package checked as well.  The projects looked at are the working directory's
  -- and the one each changed project lies inside.
  let around = hmNew ()
  let readingRoots = Ref []
  each
    (place =>
      let home = rootOf stdlibDir place
      let real = canonicalOrSelf home
      if isNone (hmGet real around) && isProject stdlibDir home then
        hmSet real Reading { rdPackages = [], rdFiles = [] } around
        match reachingPackages home changed
          [] => ()
          packages =>
            let snap = openSnapshot session stdlibDir home
            match packageReaders snap packages
              [] => ()
              files =>
                hmSet
                  real
                  Reading { rdPackages = packages, rdFiles = files }
                  around
                if isNone (hmGet real changed) then
                  readingRoots := home :: !readingRoots)
    ("." :: map dirAbove changedRoots)
  let reports =
    map
      (root =>
        projectReport
          session
          toolchain
          limit
          (within, mayStart)
          root
          (optionOr
            Reading { rdPackages = [], rdFiles = [] }
            (hmGet (canonicalOrSelf root) around))
          (isSome (hmGet (canonicalOrSelf root) governed))
          (reverse (optionOr [] (hmGet root roots))))
      (changedRoots ++ reverse !readingRoots)
  let several = length reports > 1
  Changed {
    cdFiles = flatMap (r => r.prFiles) reports,
    cdLines =
      pathLines
        ++ addedLines
        ++ importerLines
        ++ readerLines
        ++ flatMap
          (r => if several then "In \{r.prRoot}:" :: r.prLines else r.prLines)
          reports,
    cdProjects = map (r => r.prJson) reports,
    cdErrors = sum (map (r => r.prErrors) reports),
    cdAlone = reverse !alone ++ flatMap (r => r.prOutside) reports,
  }

-- [names] as an answer writes them: the first few, each in backticks.
quoted : List String -> String
quoted names =
  let more = length names - mostNamed
  join ", " (map (name => "`\{name}`") (take mostNamed names))
    ++ (if more > 0 then " and \{intToString more} more" else "")

-- The last segment of the module the file [path] is.
moduleStem : String -> String
moduleStem path =
  let name = baseOf path
  optionOr name (stripSuffix ".mdk" name)

-- The directory that holds the file [path].
dirAt : String -> String
dirAt path = match dirOf path
  "" => "."
  dir => dir

-- The directory that holds the directory [dir].
dirAbove : String -> String
dirAbove dir
  | dir == "." = ".."
  | endsWith ".." dir = "\{dir}/.."
  | otherwise = match dirOf (optionOr dir (stripSuffix "/" dir))
    "" => "/"
    above => above

-- Whether [file] is in a project: under a manifest, or in the library.
export
inProject : String -> String -> <IO> Bool
inProject stdlibDir file = isProject stdlibDir (rootOf stdlibDir file)

isProject : String -> String -> <IO> Bool
isProject stdlibDir root =
  fileExists "\{root}/medaka.toml"
    || canonicalOrSelf root == canonicalOrSelf stdlibDir

-- What a project reads of the changed ones: the packages it reads them through,
-- and its files that import one.
data Reading = Reading { rdPackages : List String, rdFiles : List String }

data ProjectReport = ProjectReport {
  prRoot : String,
  prFiles : List Json,
  prLines : List String,
  prJson : Json,
  prErrors : Int,
  -- the files asked for that the project's snapshot does not hold
  prOutside : List String,
}

projectReport : Session ->
  Toolchain ->
  Int ->
  (Option Int, Unit -> <IO> Bool) ->
  String ->
  Reading ->
  Bool ->
  List String ->
  <IO> ProjectReport
projectReport session toolchain limit (within, mayStart) root reading manifestChanged files =
  let stdlibDir = toolchain.tcStdlibDir
  let snap = openSnapshot session stdlibDir (optionOr root (head files))
  let held = filterMap (pathInSnapshot snap) files
  let outside = filter (f => isNone (pathInSnapshot snap f)) files
  let named = hmNew ()
  each (p => hmSet p () named) held
  let fresh p =
    if isSome (hmGet p named) then
      False
    else
      hmSet p () named
      True
  -- Every other file of a project whose manifest changed: the manifest decides
  -- the target and the dependencies each is checked under.
  let underManifest =
    if manifestChanged then
      filter fresh (map (s => s.scPath) (projectSources snap))
    else
      []
  let importing = filter fresh reading.rdFiles
  let subjects = held ++ underManifest ++ importing
  let scoped = checkScope toolchain snap limit mayStart subjects
  let check = { scoped | skFindings = withImportHints snap scoped.skFindings }
  let asked = hmNew ()
  each (p => hmSet p () asked) held
  let isAsked f = isSome (hmGet f.fdFile asked)
  let errors = filter (f => diagIsError f.fdDiag) check.skFindings
  let warnings =
    filter (f => not (diagIsError f.fdDiag) && isAsked f) check.skFindings
  let leftOut = mistakes check.skFindings - mistakes errors - mistakes warnings
  let reader path = match sourceText snap path
    Some text => text
    None => optionOr "" (sourceText snap "./\{path}")
  let entries =
    findingFiles
      reader
      (map
        (f => { f | fdFile = shown f.fdFile })
        (filter (f => diagIsError f.fdDiag || isAsked f) check.skFindings))
  let tests = filter (endsWith "_test.mdk") (subjects ++ check.skDependents)
  let found = match (mistakes errors, mistakes warnings)
    (0, 0) => "no errors"
    (e, 0) => counted e "error"
    (0, w) => "no errors, \{counted w "warning"}"
    (e, w) => "\{counted e "error"}, \{counted w "warning"}"
  let missed = hmNew ()
  each (p => hmSet p () missed) check.skUnchecked
  let reached = count (p => isNone (hmGet p missed)) check.skDependents
  let dependents = match length check.skDependents
    0 => "which no other file of the project depends on"
    1 if reached == 1 =>
      "and the 1 file that depends on \{themOrIt (length subjects)}"
    n if reached == n =>
      "and the \{intToString n} files that depend on \{themOrIt (length subjects)}"
    n =>
      "and \{intToString reached} of the \{counted n "file"} that depend on \{themOrIt (length subjects)}"
  let importers = match length importing
    1 => "the 1 file that imports \{reachedPackages reading.rdPackages}"
    n =>
      "the \{intToString n} files that import \{reachedPackages reading.rdPackages}"
  let comma =
    if isEmpty importing || not (isEmpty check.skDependents) then "" else ","
  let ofProject = match (length underManifest, isEmpty held)
    (0, _) => []
    (1, True) => ["the 1 file of the project, whose `medaka.toml` changed"]
    (n, True) =>
      ["the \{intToString n} files of the project, whose `medaka.toml` changed"]
    (1, False) =>
      ["the 1 other file of the project, whose `medaka.toml` changed"]
    (n, False) => [
      "the \{intToString n} other files of the project, whose `medaka.toml` changed",
    ]
  let subject =
    join
      ", "
      ((if isEmpty held && not (isEmpty underManifest && isEmpty importing) then
          []
        else
          [counted (length held) "file"])
        ++ ofProject
        ++ (if isEmpty importing then [] else [importers]))
  -- Every file of a project whose manifest changed is checked for itself, so
  -- none is left to depend on them.
  let others = if manifestChanged then "" else "\{comma} \{dependents}"
  let ran = check.skMade
  let left = check.skWaiting + check.skLeft
  let seconds = if check.skWaiting > 0 then within else None
  let notChecked = match (left, seconds)
    (0, _) => "the checks made did not read them"
    (_, Some s) =>
      "that takes \{counted left "more check"} of a program; this call made \{intToString ran} and started no other after \{intToString s} s, and the same call goes on from here while no file changes"
    _ =>
      "that takes \{counted left "more check"} of a program; this call made \{intToString ran}, and a larger `limit` makes more"
  let headline =
    "Checked \{subject}\{others}, with this compiler\{profileText check.skProfile}: \{found}."
  let stale =
    if isCurrent stdlibDir snap then
      []
    else
      ["A file of the project changed while this ran: call again."]
  let said = hmNew ()
  each (f => hmSet (shown f.fdFile) () said) check.skFindings
  let unread =
    filter (p => isNone (hmGet (shown p) said)) (coverageOf snap).cvUnparsed
  ProjectReport {
    prRoot = snapshotRoot snap,
    prFiles = items "files" (jObject [("files", entries)]),
    prLines =
      listed
          "INCOMPLETE: these files depend on the change and were NOT checked (\{notChecked})"
          check.skUnchecked
        ++ listed
          "INCOMPLETE: these files of the project do not parse, so whether they depend on the change is not known, and no check read them"
          unread
        ++ (headline
          :: flatMap fileLines (items "files" (jObject [("files", entries)])))
        ++ (if leftOut == 0 then
          []
        else
          [
            "\{counted leftOut "warning"} in files that were not asked about \{wasOrWere leftOut} left out.",
          ])
        ++ listed
          "These programs were checked as modules only, so their `main` was not judged (the same call goes on from here)"
          check.skAsModules
        ++ listed
          "The types of these files were not checked, because a name in them or in a file they import does not resolve"
          check.skUntyped
        ++ listed "Tests that reach these files" tests
        ++ stale,
    prJson =
      jObject
        ([
            ("root", JString (snapshotRoot snap)),
            ("files", names held),
          ]
          ++ (if manifestChanged then [("manifestChanged", JBool True)] else [])
          ++ (if isEmpty importing then
            []
          else
            [
              ("reachedPackages", jArray (map JString reading.rdPackages)),
              ("importers", names importing),
            ])
          ++ [
            ("dependentCount", JInt (length check.skDependents)),
            ("entries", names check.skEntries),
            ("checkedTogether", JInt check.skJoint),
            ("asModulesOnly", names check.skAsModules),
            ("unchecked", names check.skUnchecked),
            ("checksMade", JInt ran),
            ("checksLeft", JInt left),
            ("stoppedAfterSeconds", option JNull JInt seconds),
            ("untyped", names check.skUntyped),
            ("tests", names tests),
            ("warningsLeftOut", JInt leftOut),
            ("profile", option JNull JString check.skProfile),
          ]),
    prErrors = length errors,
    prOutside = outside,
  }

-- "a package the change reaches (`d`)", of one or several: the package may be
-- the changed project or one that depends on it.
reachedPackages : List String -> String
reachedPackages [one] = "a package the change reaches (`\{one}`)"
reachedPackages several =
  "packages the change reaches (\{join ", " (map (p => "`\{p}`") several)})"

themOrIt : Int -> String
themOrIt 1 = "it"
themOrIt _ = "them"

wasOrWere : Int -> String
wasOrWere 1 = "was"
wasOrWere _ = "were"

names : List String -> Json
names xs = jArray (map (path => JString (shown path)) xs)

-- A path as the caller writes it: a project at the working directory holds its
-- files as `./a.mdk`.
shown : String -> String
shown path = optionOr path (stripPrefix "./" path)

listed : String -> List String -> List String
listed _ [] = []
listed what given =
  let paths = map shown given
  let more = match length paths - mostNamed
    n if n > 0 => " and \{intToString n} more"
    _ => ""
  ["\{what}: \{join ", " (take mostNamed paths)}\{more}"]
# DESUGAR
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "diagIsError" false))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "reverse" false) (mem "sort" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "replaceAll" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "collectMdkFiles" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Source" true) (mem "coverageOf" false) (mem "isCurrent" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "rootOf" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ScopeCheck" true) (mem "Toolchain" true) (mem "checkScope" false) (mem "packageReaders" false) (mem "reachingPackages" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "import_hints") ((mem "withImportHints" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "findingFiles" false) (mem "profileText" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "fileLines" false) (mem "items" false))))
(DTypeSig true "changedFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "changedFiles" ((PVar "dir") (PVar "since")) (EApp (EApp (EVar "map") (ELam ((PVar "change")) (EFieldAccess (EVar "change") "chFiles"))) (EApp (EApp (EVar "changedSince") (EVar "dir")) (EVar "since"))))
(DData Public "Change" () ((variant "Change" (ConNamed (field "chFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "chManifests" (TyApp (TyCon "List") (TyCon "String"))) (field "chAdded" (TyApp (TyCon "List") (TyCon "String"))) (field "chGone" (TyApp (TyCon "List") (TyCon "String"))) (field "chLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "chOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "chRepos" (TyApp (TyCon "List") (TyCon "String"))) (field "chNames" (TyApp (TyCon "List") (TyCon "String"))) (field "chImporters" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Change")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chAdded" (PVar "$der$a2")) (rf "chGone" (PVar "$der$a3")) (rf "chLinks" (PVar "$der$a4")) (rf "chOutside" (PVar "$der$a5")) (rf "chRepos" (PVar "$der$a6")) (rf "chNames" (PVar "$der$a7")) (rf "chImporters" (PVar "$der$a8"))) false) (PRec "Change" ((rf "chFiles" (PVar "$der$b0")) (rf "chManifests" (PVar "$der$b1")) (rf "chAdded" (PVar "$der$b2")) (rf "chGone" (PVar "$der$b3")) (rf "chLinks" (PVar "$der$b4")) (rf "chOutside" (PVar "$der$b5")) (rf "chRepos" (PVar "$der$b6")) (rf "chNames" (PVar "$der$b7")) (rf "chImporters" (PVar "$der$b8"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))))))))
(DImpl true "Debug" ((TyCon "Change")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chAdded" (PVar "$der$a2")) (rf "chGone" (PVar "$der$a3")) (rf "chLinks" (PVar "$der$a4")) (rf "chOutside" (PVar "$der$a5")) (rf "chRepos" (PVar "$der$a6")) (rf "chNames" (PVar "$der$a7")) (rf "chImporters" (PVar "$der$a8"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Change {")) (ELit (LString " chFiles = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", chManifests = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", chAdded = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", chGone = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", chLinks = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", chOutside = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", chRepos = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", chNames = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", chImporters = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString " }"))))))))
(DTypeSig true "nothingChanged" (TyFun (TyCon "Change") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "change")) (EApp (EApp (EVar "all") (EVar "isEmpty")) (EListLit (EFieldAccess (EVar "change") "chFiles") (EFieldAccess (EVar "change") "chManifests") (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chLinks") (EFieldAccess (EVar "change") "chRepos"))))
(DTypeSig true "changedSince" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Change"))))))
(DFunDef false "changedSince" ((PVar "dir") (PVar "since")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "since")) (EBinOp "==" (EApp (EVar "trim") (EVar "since")) (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "`since` names a commit, such as `HEAD` or `origin/main`"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--"))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))) (ELam ((PVar "others")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "--diff-filter=A")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--"))))) (ELam ((PVar "added")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))) (ELet false (PVar "named") (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EVar "under") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name")))))) (ELet false (PVar "listed") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EVar "named") (EBinOp "++" (EVar "tracked") (EVar "others"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "linksReaching") (EVar "dir")) (EVar "since")) (EVar "above"))) (ELam ((PVar "reaching")) (ELet false (PVar "changedLinks") (EApp (EApp (EVar "filter") (EVar "isLink")) (EVar "listed")) (ELet false (PVar "inside") (ELam ((PVar "link")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "link")) (EApp (EApp (EVar "isUnder") (EVar "above")) (EApp (EVar "canonicalOrSelf") (EVar "link"))))) (ELet false (PVar "outside") (EApp (EApp (EVar "filter") (ELam ((PVar "link")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "above")) (EApp (EVar "canonicalOrSelf") (EVar "link"))))))) (EVar "changedLinks")) (ELet false (PVar "repos") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))))) (EVar "listed")) (ELet false (PVar "opened") (EApp (EApp (EVar "flatMap") (EVar "collectMdkFiles")) (EBinOp "++" (EVar "repos") (EApp (EApp (EVar "filter") (EVar "inside")) (EVar "changedLinks")))) (ELet false (PVar "paths") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "listed") (EApp (EApp (EVar "flatMap") (EVar "snd")) (EVar "reaching"))) (EVar "opened")))) (ELet false (PVar "sources") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "paths")) (ELet false (PVar "links") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "changedLinks") (EApp (EApp (EVar "map") (EVar "fst")) (EVar "reaching"))))) (ELet false (PVar "gone") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "importable") (EVar "path")) (EApp (EVar "isGone") (EVar "path"))))) (EVar "paths")) (ELet false (PVar "fresh") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filter") (EVar "fileExists")) (EApp (EApp (EVar "filter") (EVar "isManifest")) (EApp (EVar "named") (EBinOp "++" (EVar "added") (EVar "others"))))))) (ELet false (PVar "names") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filterMap") (EVar "importName")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "gone") (EVar "links")) (EVar "repos")) (EApp (EApp (EVar "map") (EVar "dirAt")) (EVar "fresh")))))) (ELet false (PVar "directories") (EApp (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path"))))) (EVar "gone")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "manifestsNaming") (EVar "dir")) (EApp (EApp (EVar "filterMap") (EVar "importName")) (EBinOp "++" (EBinOp "++" (EVar "directories") (EVar "links")) (EVar "repos"))))) (ELam ((PVar "naming")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "importersOf") (EVar "dir")) (EVar "names"))) (ELam ((PVar "importers")) (EApp (EVar "Ok") (ERecordCreate "Change" ((fa "chFiles" (EApp (EApp (EVar "filter") (EVar "fileExists")) (EVar "sources"))) (fa "chManifests" (EBinOp "++" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EVar "filter") (EVar "isManifest")) (EVar "paths")) (EVar "naming")))) (EApp (EApp (EVar "manifestAbove") (EVar "dir")) (EVar "since")))) (fa "chAdded" (EVar "fresh")) (fa "chGone" (EVar "gone")) (fa "chLinks" (EVar "links")) (fa "chOutside" (EVar "outside")) (fa "chRepos" (EVar "repos")) (fa "chNames" (EVar "names")) (fa "chImporters" (EVar "importers")))))))))))))))))))))))))))))))))))))
(DTypeSig false "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "path"))))
(DTypeSig false "isLink" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLink" ((PVar "path")) (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))))
(DTypeSig false "isGone" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isGone" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))))
(DTypeSig false "isUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isUnder" ((PVar "above") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "above")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "importable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "importable" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EApp (EVar "baseOf") (EVar "path"))))))
(DTypeSig false "importName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importName" ((PVar "path")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "moduleStem") (EVar "path"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EApp (EVar "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EApp (EVar "chars") (EVar "name")))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))))
(DTypeSig false "importersOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importersOf" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "importersOf" ((PVar "dir") (PVar "names")) (EApp (EApp (EVar "map") (EApp (EVar "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EVar "inDotDirectory") (EVar "path")))))) (EApp (EApp (EVar "gitMatches") (EVar "dir")) (EListLit (ELit (LString "-E")) (ELit (LString "-e")) (EApp (EVar "importPattern") (EVar "names")) (ELit (LString "--")) (ELit (LString "*.mdk"))))))
(DTypeSig false "importPattern" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "importPattern" ((PVar "names")) (EBinOp "++" (EBinOp "++" (ELit (LString "^[[:space:]]*import[[:space:]]+([A-Za-z0-9_]+[.])*(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "|"))) (EVar "names")))) (ELit (LString ")([.[:space:]{]|$)"))))
(DTypeSig false "inDotDirectory" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inDotDirectory" ((PVar "path")) (EApp (EApp (EVar "any") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))
(DTypeSig true "readersOf" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readersOf" ((PVar "dir") (PVar "keep") (PVar "targets")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (ELit LUnit)) (EVar "seen")))) (EVar "targets"))) (DoLet false true (PVar "fresh") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "True")))))))) (DoLet false true (PVar "admit") (ELam ((PVar "file")) (EBinOp "&&" (EApp (EVar "keep") (EVar "file")) (EApp (EVar "fresh") (EVar "file"))))) (DoLet false true (PVar "go") (ELam ((PVar "steps")) (ELam ((PVar "from")) (EIf (EBinOp "||" (EBinOp "==" (EVar "steps") (ELit (LInt 0))) (EApp (EVar "isEmpty") (EVar "from"))) (EListLit) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EVar "filter") (EVar "admit")) (EApp (EApp (EVar "importing") (EVar "dir")) (EVar "from")))) (DoExpr (EBinOp "++" (EVar "found") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "steps") (ELit (LInt 1)))) (EVar "found"))))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "readerSteps")) (EVar "targets")))))
(DTypeSig false "readerSteps" (TyCon "Int"))
(DFunDef false "readerSteps" () (ELit (LInt 8)))
(DTypeSig false "importing" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "importing" ((PVar "dir") (PVar "targets")) (EBlock (DoLet false false (PVar "reals") (EApp (EApp (EVar "map") (EVar "canonicalOrSelf")) (EVar "targets"))) (DoExpr (EMatch (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filterMap") (EVar "importName")) (EVar "targets")))) (arm (PList) () (EListLit)) (arm (PVar "names") () (EBlock (DoLet false false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))) (DoLet false false (PVar "asked") (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "grep")) (ELit (LString "--untracked")) (ELit (LString "-z")) (ELit (LString "-E")) (ELit (LString "-e")))) (EListLit (EApp (EVar "importPattern") (EVar "names")) (ELit (LString "--")) (ELit (LString "*.mdk"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EVar "filterMap") (ELam ((PVar "line")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "\0"))) (EVar "line")) (arm (PCon "Some" (PTuple (PVar "file") (PVar "text"))) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "inDotDirectory") (EVar "file"))) (EApp (EApp (EVar "any") (EApp (EApp (EVar "reads") (EApp (EVar "under") (EVar "file"))) (EVar "text"))) (EVar "reals"))))) (EApp (EVar "Some") (EApp (EVar "under") (EVar "file")))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "out")))))) (arm PWild () (EListLit))))))))))
(DTypeSig false "reads" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "reads" ((PVar "file") (PVar "text") (PVar "target")) (EBlock (DoLet false false (PVar "from") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "file")))) (DoExpr (EApp (EApp (EVar "any") (ELam ((PVar "segments")) (EMatch (EApp (EApp (EVar "stripSuffix") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments")))) (ELit (LString ".mdk")))) (EVar "target")) (arm (PCon "Some" (PVar "above")) () (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "from"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "spelled") (EVar "text"))))))
(DTypeSig false "spelled" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "spelled" ((PVar "text")) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "stripPrefix") (ELit (LString "import"))) (EApp (EVar "trim") (EVar "text")))))) (DoLet false false (PVar "token") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "{"))) (ELit (LString " "))) (EVar "rest")))))) (DoExpr (EMatch (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "token"))) (arm (PList) () (EListLit)) (arm (PList (PVar "one")) () (EListLit (EListLit (EVar "one")))) (arm (PVar "segments") () (EListLit (EVar "segments") (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EVar "length") (EVar "segments")) (ELit (LInt 1)))) (EVar "segments"))))))))
(DTypeSig false "manifestsNaming" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "manifestsNaming" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "manifestsNaming" ((PVar "dir") (PVar "names")) (EBlock (DoLet false false (PVar "pattern") (EBinOp "++" (EBinOp "++" (ELit (LString "\"([^\"]*/)?(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "|"))) (EVar "names")))) (ELit (LString ")(/[^\"]*)?\"")))) (DoExpr (EApp (EApp (EVar "gitMatches") (EVar "dir")) (EListLit (ELit (LString "-E")) (ELit (LString "-e")) (EVar "pattern") (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml")))))))
(DTypeSig true "changeOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Change"))))
(DFunDef false "changeOf" ((PVar "files") (PVar "manifests")) (ERecordCreate "Change" ((fa "chFiles" (EVar "files")) (fa "chManifests" (EVar "manifests")) (fa "chAdded" (EListLit)) (fa "chGone" (EListLit)) (fa "chLinks" (EListLit)) (fa "chOutside" (EListLit)) (fa "chRepos" (EListLit)) (fa "chNames" (EListLit)) (fa "chImporters" (EListLit)))))
(DTypeSig false "gitMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitMatches" ((PVar "dir") (PVar "args")) (EBlock (DoLet false false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))) (DoLet false false (PVar "asked") (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "grep")) (ELit (LString "--untracked")) (ELit (LString "-l")) (ELit (LString "-z")))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "map") (EVar "under")) (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out")))))) (arm (PCon "Ok" (PTuple (PLit (LInt 1)) PWild PWild)) () (EApp (EVar "Ok") (EListLit))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not search the imports (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))))
(DTypeSig false "linksReaching" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "linksReaching" ((PVar "dir") (PVar "since") (PVar "above")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "-s")) (ELit (LString "-z"))))) (ELam ((PVar "entries")) (ELet false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))) (ELet false (PVar "links") (EApp (EApp (EVar "map") (EVar "under")) (EApp (EApp (EVar "filterMap") (EVar "linkEntry")) (EVar "entries"))) (EIf (EApp (EVar "isEmpty") (EVar "links")) (EApp (EVar "Ok") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--"))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--full-name")) (ELit (LString "--")) (ELit (LString ":/"))))) (ELam ((PVar "others")) (ELet false (PVar "place") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name"))))) (ELit (LString "")))) (ELet false (PVar "changed") (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EApp (EVar "realOrWritten") (EApp (EVar "place") (EVar "name"))))) (EBinOp "++" (EVar "tracked") (EVar "others"))) (EApp (EVar "Ok") (EApp (EApp (EVar "flatMap") (EApp (EVar "reachedBy") (EVar "changed"))) (EVar "links")))))))))))))))
(DTypeSig false "linkEntry" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "linkEntry" ((PVar "entry")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "entry")) (arm (PList (PVar "about") (PVar "path")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "120000 "))) (EVar "about")))) (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig false "realOrWritten" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realOrWritten" ((PVar "path")) (EApp (EApp (EVar "resultOrElse") (ELam (PWild) (EApp (EVar "normalize") (EVar "path")))) (EApp (EVar "canonicalizePath") (EVar "path"))))
(DTypeSig false "standsFor" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "standsFor" ((PVar "link")) (EMatch (ETuple (EApp (EVar "canonicalizePath") (EVar "link")) (EApp (EVar "readLink") (EVar "link"))) (arm (PTuple (PCon "Ok" (PVar "real")) PWild) () (EVar "real")) (arm (PTuple PWild (PCon "Ok" (PVar "text"))) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "text")))) (EApp (EVar "normalize") (EVar "text"))) (arm (PTuple PWild (PCon "Ok" (PVar "text"))) () (EApp (EVar "normalize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "link"))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (arm PWild () (EVar "link"))))
(DTypeSig false "reachedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "reachedBy" ((PVar "changed") (PVar "link")) (EBlock (DoLet false false (PVar "target") (EApp (EVar "standsFor") (EVar "link"))) (DoLet false false (PVar "through") (EApp (EApp (EVar "flatMap") (ELam ((PVar "path")) (EIf (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "target")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/")))) (EVar "target"))) (EListLit (EVar "link")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "/")))) (EVar "path")) (arm (PCon "Some" (PVar "rest")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))))) (EVar "changed"))) (DoExpr (EIf (EApp (EVar "isEmpty") (EVar "through")) (EListLit) (EListLit (ETuple (EVar "link") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "through")))))))))
(DTypeSig false "manifestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "manifestAbove" ((PVar "dir") (PVar "since")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EListLit) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "rev-parse")) (ELit (LString "--show-cdup"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "up") PWild)) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EVar "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EApp (EVar "trim") (EVar "up")))))) (arm PWild () (EListLit)))))
(DTypeSig false "nearestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nearestAbove" ((PVar "since") (PVar "up") (PVar "levels")) (EIf (EBinOp "<=" (EVar "levels") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/medaka.toml")))) (DoLet false false (PVar "differs") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoLet false false (PVar "untracked") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoExpr (EMatch (ETuple (EVar "differs") (EVar "untracked")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) ((GBool (EApp (EVar "fileExists") (EVar "manifest")))) (EListLit)) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "up"))) (EBinOp "-" (EVar "levels") (ELit (LInt 1))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EListLit (EVar "manifest"))) (arm PWild () (EListLit)))))))
(DTypeSig false "isManifest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isManifest" ((PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString "medaka.toml"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "path"))))
(DTypeSig false "gitNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitNames" ((PVar "dir") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir"))) (EVar "args"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EVar "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "ot a git repository"))) (EVar "err")))) (EApp (EVar "Err") (ELit (LString "the working directory is not in a git repository")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files changed (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "trim") (EVar "text"))) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
(DData Public "Changed" () ((variant "Changed" (ConNamed (field "cdFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdLines" (TyApp (TyCon "List") (TyCon "String"))) (field "cdProjects" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdErrors" (TyCon "Int")) (field "cdAlone" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mostNamed" (TyCon "Int"))
(DFunDef false "mostNamed" () (ELit (LInt 20)))
(DTypeSig true "checkWithDependents" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "Changed")))))))))
(DFunDef false "checkWithDependents" ((PVar "session") (PVar "toolchain") (PVar "limit") (PVar "within") (PVar "dir") (PVar "change")) (EBlock (DoLet false false (PVar "files") (EFieldAccess (EVar "change") "chFiles")) (DoLet false false (PVar "manifests") (EFieldAccess (EVar "change") "chManifests")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PVar "started") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false true (PVar "mayStart") (ELam ((PLit LUnit)) (EMatch (EVar "within") (arm (PCon "Some" (PVar "seconds")) () (EBinOp "<" (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "started")) (EApp (EVar "intToFloat") (EVar "seconds")))) (arm (PCon "None") () (EVar "True"))))) (DoLet false false (PVar "roots") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "alone") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "standing") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "standAlone") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "standing"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "standing"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "alone")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "alone")))))) (ELit LUnit)))))) (DoLet false false (PVar "listed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "changedIn") (ELam ((PVar "root") (PVar "file")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "listed"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "listed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))))) (EVar "roots")))) (ELit LUnit)))))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (EVar "files"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (EFieldAccess (EVar "change") "chImporters"))) (DoLet false true (PVar "outsideProjects") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))))) (DoLet false false (PVar "readers") (EApp (EApp (EApp (EVar "readersOf") (EVar "dir")) (EVar "outsideProjects")) (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))))) (DoExpr (EApp (EApp (EVar "each") (EVar "standAlone")) (EVar "readers"))) (DoLet false false (PVar "readerLines") (EMatch (EApp (EVar "length") (EVar "readers")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "The 1 file with no manifest above it that reads a changed file through its imports is checked alone as well.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "The ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files with no manifest above them that read a changed file through their imports are checked alone as well."))))))) (DoLet false false (PVar "pathLines") (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is gone."))))) (EFieldAccess (EVar "change") "chGone")) (EApp (EApp (EVar "map") (ELam ((PVar "link")) (EIf (EApp (EApp (EVar "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link that leads out of the repository: what it leads to was not compared."))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link, and what it stands for differs.")))))) (EFieldAccess (EVar "change") "chLinks"))) (EApp (EApp (EVar "map") (ELam ((PVar "repo")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString " is a git repository of its own, and differs: every .mdk file under it is taken as changed."))))) (EFieldAccess (EVar "change") "chRepos")))) (DoLet false false (PVar "importerLines") (EMatch (ETuple (EFieldAccess (EVar "change") "chNames") (EApp (EVar "length") (EFieldAccess (EVar "change") "chImporters"))) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple (PVar "names") (PLit (LInt 0))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "No file under the working directory writes an import that names ")) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString "."))))) (arm (PTuple (PVar "names") (PLit (LInt 1))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "The 1 file under the working directory whose imports name ")) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " is checked as a changed file."))))) (arm (PTuple (PVar "names") (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files under the working directory whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " are checked as changed files."))))))) (DoLet false false (PVar "governed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "govern") (ELam ((PVar "root")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "governed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EListLit)) (EVar "roots")))) (ELit LUnit)))))) (DoLet false false (PVar "addedLines") (EApp (EApp (EVar "flatMap") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "above") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAbove") (EApp (EVar "dirAt") (EVar "manifest"))))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "above")) (EBlock (DoExpr (EApp (EVar "govern") (EVar "above"))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " is new: the files under it left the project at "))) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString ", so every file of that project is checked.")))))) (EListLit)))))) (EFieldAccess (EVar "change") "chAdded"))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EVar "govern") (EVar "root")) (EMatch (EApp (EVar "listDir") (EApp (EVar "dirAt") (EVar "manifest"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EVar "each") (ELam ((PVar "file")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))) (EApp (EVar "standAlone") (EVar "file")) (ELit LUnit)))) (EApp (EVar "collectMdkFiles") (EApp (EVar "dirAt") (EVar "manifest"))))) (arm (PCon "Err" PWild) () (ELit LUnit)))))))) (EVar "manifests"))) (DoLet false false (PVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "order")))) (DoLet false false (PVar "changed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "changed")))) (EVar "changedRoots"))) (DoLet false false (PVar "around") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readingRoots") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "place")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "place"))) (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "home"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around"))) (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "home"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EVar "around"))) (DoExpr (EMatch (EApp (EApp (EVar "reachingPackages") (EVar "home")) (EVar "changed")) (arm (PList) () (ELit LUnit)) (arm (PVar "packages") () (EBlock (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "home"))) (DoExpr (EMatch (EApp (EApp (EVar "packageReaders") (EVar "snap")) (EVar "packages")) (arm (PList) () (ELit LUnit)) (arm (PVar "files") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EVar "packages")) (fa "rdFiles" (EVar "files"))))) (EVar "around"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "changed"))) (EApp (EApp (EVar "$setRef") (EVar "readingRoots")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "readingRoots")))) (ELit LUnit)))))))))))) (ELit LUnit)))))) (EBinOp "::" (ELit (LString ".")) (EApp (EApp (EVar "map") (EVar "dirAbove")) (EVar "changedRoots"))))) (DoLet false false (PVar "reports") (EApp (EApp (EVar "map") (ELam ((PVar "root")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectReport") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (ETuple (EVar "within") (EVar "mayStart"))) (EVar "root")) (EApp (EApp (EVar "optionOr") (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EVar "around")))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EVar "governed")))) (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))))))) (EBinOp "++" (EVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "readingRoots")))))) (DoLet false false (PVar "several") (EBinOp ">" (EApp (EVar "length") (EVar "reports")) (ELit (LInt 1)))) (DoExpr (ERecordCreate "Changed" ((fa "cdFiles" (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prFiles"))) (EVar "reports"))) (fa "cdLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "pathLines") (EVar "addedLines")) (EVar "importerLines")) (EVar "readerLines")) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EIf (EVar "several") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "In ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString ":"))) (EFieldAccess (EVar "r") "prLines")) (EFieldAccess (EVar "r") "prLines")))) (EVar "reports")))) (fa "cdProjects" (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prJson"))) (EVar "reports"))) (fa "cdErrors" (EApp (EVar "sum") (EApp (EApp (EVar "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prErrors"))) (EVar "reports")))) (fa "cdAlone" (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EApp (EApp (EVar "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")))))))))
(DTypeSig false "quoted" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "quoted" ((PVar "names")) (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EVar "length") (EVar "names")) (EVar "mostNamed"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "names")))) (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))))))
(DTypeSig false "moduleStem" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleStem" ((PVar "path")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "baseOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "name"))))))
(DTypeSig false "dirAt" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirAt" ((PVar "path")) (EMatch (EApp (EVar "dirOf") (EVar "path")) (arm (PLit (LString "")) () (ELit (LString "."))) (arm (PVar "dir") () (EVar "dir"))))
(DTypeSig false "dirAbove" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirAbove" ((PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (ELit (LString "..")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".."))) (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.."))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "dirOf") (EApp (EApp (EVar "optionOr") (EVar "dir")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "dir")))) (arm (PLit (LString "")) () (ELit (LString "/"))) (arm (PVar "above") () (EVar "above"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "inProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "inProject" ((PVar "stdlibDir") (PVar "file")) (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))))
(DTypeSig false "isProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isProject" ((PVar "stdlibDir") (PVar "root")) (EBinOp "||" (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml")))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "root")) (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir")))))
(DData Private "Reading" () ((variant "Reading" (ConNamed (field "rdPackages" (TyApp (TyCon "List") (TyCon "String"))) (field "rdFiles" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "ProjectReport" () ((variant "ProjectReport" (ConNamed (field "prRoot" (TyCon "String")) (field "prFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "prLines" (TyApp (TyCon "List") (TyCon "String"))) (field "prJson" (TyCon "Json")) (field "prErrors" (TyCon "Int")) (field "prOutside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "projectReport" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool")))) (TyFun (TyCon "String") (TyFun (TyCon "Reading") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ProjectReport")))))))))))
(DFunDef false "projectReport" ((PVar "session") (PVar "toolchain") (PVar "limit") (PTuple (PVar "within") (PVar "mayStart")) (PVar "root") (PVar "reading") (PVar "manifestChanged") (PVar "files")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "optionOr") (EVar "root")) (EApp (EVar "head") (EVar "files"))))) (DoLet false false (PVar "held") (EApp (EApp (EVar "filterMap") (EApp (EVar "pathInSnapshot") (EVar "snap"))) (EVar "files"))) (DoLet false false (PVar "outside") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "isNone") (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "f"))))) (EVar "files"))) (DoLet false false (PVar "named") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "named")))) (EVar "held"))) (DoLet false true (PVar "fresh") (ELam ((PVar "p")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "named"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "named"))) (DoExpr (EVar "True")))))) (DoLet false false (PVar "underManifest") (EIf (EVar "manifestChanged") (EApp (EApp (EVar "filter") (EVar "fresh")) (EApp (EApp (EVar "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap")))) (EListLit))) (DoLet false false (PVar "importing") (EApp (EApp (EVar "filter") (EVar "fresh")) (EFieldAccess (EVar "reading") "rdFiles"))) (DoLet false false (PVar "subjects") (EBinOp "++" (EBinOp "++" (EVar "held") (EVar "underManifest")) (EVar "importing"))) (DoLet false false (PVar "scoped") (EApp (EApp (EApp (EApp (EApp (EVar "checkScope") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EVar "mayStart")) (EVar "subjects"))) (DoLet false false (PVar "check") (ERecordUpdate (EVar "scoped") ((fa "skFindings" (EApp (EApp (EVar "withImportHints") (EVar "snap")) (EFieldAccess (EVar "scoped") "skFindings")))))) (DoLet false false (PVar "asked") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "asked")))) (EVar "held"))) (DoLet false true (PVar "isAsked") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "asked"))))) (DoLet false false (PVar "errors") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "warnings") (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag"))) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "leftOut") (EBinOp "-" (EBinOp "-" (EApp (EVar "mistakes") (EFieldAccess (EVar "check") "skFindings")) (EApp (EVar "mistakes") (EVar "errors"))) (EApp (EVar "mistakes") (EVar "warnings")))) (DoLet false true (PVar "reader") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "findingFiles") (EVar "reader")) (EApp (EApp (EVar "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdFile" (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))))))) (EApp (EApp (EVar "filter") (ELam ((PVar "f")) (EBinOp "||" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))))) (DoLet false false (PVar "tests") (EApp (EApp (EVar "filter") (EApp (EVar "endsWith") (ELit (LString "_test.mdk")))) (EBinOp "++" (EVar "subjects") (EFieldAccess (EVar "check") "skDependents")))) (DoLet false false (PVar "found") (EMatch (ETuple (EApp (EVar "mistakes") (EVar "errors")) (EApp (EVar "mistakes") (EVar "warnings"))) (arm (PTuple (PLit (LInt 0)) (PLit (LInt 0))) () (ELit (LString "no errors"))) (arm (PTuple (PVar "e") (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) (PVar "w")) () (EBinOp "++" (EBinOp "++" (ELit (LString "no errors, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "e") (PVar "w")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "missed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "missed")))) (EFieldAccess (EVar "check") "skUnchecked"))) (DoLet false false (PVar "reached") (EApp (EApp (EVar "count") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "missed"))))) (EFieldAccess (EVar "check") "skDependents"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EVar "length") (EFieldAccess (EVar "check") "skDependents")) (arm (PLit (LInt 0)) () (ELit (LString "which no other file of the project depends on"))) (arm (PLit (LInt 1)) ((GBool (EBinOp "==" (EVar "reached") (ELit (LInt 1))))) (EBinOp "++" (EBinOp "++" (ELit (LString "and the 1 file that depends on ")) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") ((GBool (EBinOp "==" (EVar "reached") (EVar "n")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "reached")))) (ELit (LString " of the "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "file"))))) (ELit (LString " that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EVar "length") (EVar "subjects"))))) (ELit (LString "")))))) (DoLet false false (PVar "importers") (EMatch (EApp (EVar "length") (EVar "importing")) (arm (PLit (LInt 1)) () (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file that imports ")) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that import "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))))) (DoLet false false (PVar "comma") (EIf (EBinOp "||" (EApp (EVar "isEmpty") (EVar "importing")) (EApp (EVar "not") (EApp (EVar "isEmpty") (EFieldAccess (EVar "check") "skDependents")))) (ELit (LString "")) (ELit (LString ",")))) (DoLet false false (PVar "ofProject") (EMatch (ETuple (EApp (EVar "length") (EVar "underManifest")) (EApp (EVar "isEmpty") (EVar "held"))) (arm (PTuple (PLit (LInt 0)) PWild) () (EListLit)) (arm (PTuple (PLit (LInt 1)) (PCon "True")) () (EListLit (ELit (LString "the 1 file of the project, whose `medaka.toml` changed")))) (arm (PTuple (PVar "n") (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files of the project, whose `medaka.toml` changed"))))) (arm (PTuple (PLit (LInt 1)) (PCon "False")) () (EListLit (ELit (LString "the 1 other file of the project, whose `medaka.toml` changed")))) (arm (PTuple (PVar "n") (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " other files of the project, whose `medaka.toml` changed"))))))) (DoLet false false (PVar "subject") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "held")) (EApp (EVar "not") (EBinOp "&&" (EApp (EVar "isEmpty") (EVar "underManifest")) (EApp (EVar "isEmpty") (EVar "importing"))))) (EListLit) (EListLit (EApp (EApp (EVar "counted") (EApp (EVar "length") (EVar "held"))) (ELit (LString "file"))))) (EVar "ofProject")) (EIf (EApp (EVar "isEmpty") (EVar "importing")) (EListLit) (EListLit (EVar "importers")))))) (DoLet false false (PVar "others") (EIf (EVar "manifestChanged") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "comma"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "dependents"))) (ELit (LString ""))))) (DoLet false false (PVar "ran") (EFieldAccess (EVar "check") "skMade")) (DoLet false false (PVar "left") (EBinOp "+" (EFieldAccess (EVar "check") "skWaiting") (EFieldAccess (EVar "check") "skLeft"))) (DoLet false false (PVar "seconds") (EIf (EBinOp ">" (EFieldAccess (EVar "check") "skWaiting") (ELit (LInt 0))) (EVar "within") (EVar "None"))) (DoLet false false (PVar "notChecked") (EMatch (ETuple (EVar "left") (EVar "seconds")) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "the checks made did not read them"))) (arm (PTuple PWild (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " and started no other after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "s")))) (ELit (LString " s, and the same call goes on from here while no file changes")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString ", and a larger `limit` makes more")))))) (DoLet false false (PVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", with this compiler"))) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "skProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ".")))) (DoLet false false (PVar "stale") (EIf (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap")) (EListLit) (EListLit (ELit (LString "A file of the project changed while this ran: call again."))))) (DoLet false false (PVar "said") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EVar "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))) (ELit LUnit)) (EVar "said")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "unread") (EApp (EApp (EVar "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "shown") (EVar "p"))) (EVar "said"))))) (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvUnparsed"))) (DoExpr (ERecordCreate "ProjectReport" ((fa "prRoot" (EApp (EVar "snapshotRoot") (EVar "snap"))) (fa "prFiles" (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))) (fa "prLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "listed") (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files depend on the change and were NOT checked (")) (EApp (EVar "$core.display") (EVar "notChecked"))) (ELit (LString ")")))) (EFieldAccess (EVar "check") "skUnchecked")) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these files of the project do not parse, so whether they depend on the change is not known, and no check read them"))) (EVar "unread"))) (EBinOp "::" (EVar "headline") (EApp (EApp (EVar "flatMap") (EVar "fileLines")) (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))))) (EIf (EBinOp "==" (EVar "leftOut") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "leftOut")) (ELit (LString "warning"))))) (ELit (LString " in files that were not asked about "))) (EApp (EVar "$core.display") (EApp (EVar "wasOrWere") (EVar "leftOut")))) (ELit (LString " left out.")))))) (EApp (EApp (EVar "listed") (ELit (LString "These programs were checked as modules only, so their `main` was not judged (the same call goes on from here)"))) (EFieldAccess (EVar "check") "skAsModules"))) (EApp (EApp (EVar "listed") (ELit (LString "The types of these files were not checked, because a name in them or in a file they import does not resolve"))) (EFieldAccess (EVar "check") "skUntyped"))) (EApp (EApp (EVar "listed") (ELit (LString "Tests that reach these files"))) (EVar "tests"))) (EVar "stale"))) (fa "prJson" (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "root")) (EApp (EVar "JString") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "held")))) (EIf (EVar "manifestChanged") (EListLit (ETuple (ELit (LString "manifestChanged")) (EApp (EVar "JBool") (EVar "True")))) (EListLit))) (EIf (EApp (EVar "isEmpty") (EVar "importing")) (EListLit) (EListLit (ETuple (ELit (LString "reachedPackages")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (EVar "JString")) (EFieldAccess (EVar "reading") "rdPackages")))) (ETuple (ELit (LString "importers")) (EApp (EVar "names") (EVar "importing")))))) (EListLit (ETuple (ELit (LString "dependentCount")) (EApp (EVar "JInt") (EApp (EVar "length") (EFieldAccess (EVar "check") "skDependents")))) (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skEntries"))) (ETuple (ELit (LString "checkedTogether")) (EApp (EVar "JInt") (EFieldAccess (EVar "check") "skJoint"))) (ETuple (ELit (LString "asModulesOnly")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skAsModules"))) (ETuple (ELit (LString "unchecked")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUnchecked"))) (ETuple (ELit (LString "checksMade")) (EApp (EVar "JInt") (EVar "ran"))) (ETuple (ELit (LString "checksLeft")) (EApp (EVar "JInt") (EVar "left"))) (ETuple (ELit (LString "stoppedAfterSeconds")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JInt")) (EVar "seconds"))) (ETuple (ELit (LString "untyped")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUntyped"))) (ETuple (ELit (LString "tests")) (EApp (EVar "names") (EVar "tests"))) (ETuple (ELit (LString "warningsLeftOut")) (EApp (EVar "JInt") (EVar "leftOut"))) (ETuple (ELit (LString "profile")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JString")) (EFieldAccess (EVar "check") "skProfile"))))))) (fa "prErrors" (EApp (EVar "length") (EVar "errors"))) (fa "prOutside" (EVar "outside")))))))
(DTypeSig false "reachedPackages" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "reachedPackages" ((PList (PVar "one"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a package the change reaches (`")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "`)"))))
(DFunDef false "reachedPackages" ((PVar "several")) (EBinOp "++" (EBinOp "++" (ELit (LString "packages the change reaches (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "`"))))) (EVar "several"))))) (ELit (LString ")"))))
(DTypeSig false "themOrIt" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "themOrIt" ((PLit (LInt 1))) (ELit (LString "it")))
(DFunDef false "themOrIt" (PWild) (ELit (LString "them")))
(DTypeSig false "wasOrWere" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "wasOrWere" ((PLit (LInt 1))) (ELit (LString "was")))
(DFunDef false "wasOrWere" (PWild) (ELit (LString "were")))
(DTypeSig false "names" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json")))
(DFunDef false "names" ((PVar "xs")) (EApp (EVar "jArray") (EApp (EApp (EVar "map") (ELam ((PVar "path")) (EApp (EVar "JString") (EApp (EVar "shown") (EVar "path"))))) (EVar "xs"))))
(DTypeSig false "shown" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shown" ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "path"))))
(DTypeSig false "listed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "listed" (PWild (PList)) (EListLit))
(DFunDef false "listed" ((PVar "what") (PVar "given")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EVar "map") (EVar "shown")) (EVar "given"))) (DoLet false false (PVar "more") (EMatch (EBinOp "-" (EApp (EVar "length") (EVar "paths")) (EVar "mostNamed")) (arm (PVar "n") ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString "")))))))
# MARK
(DUse false (UseAlias ("core") "$core"))
(DUse false (UseGroup ("driver" "diagnostics") ((mem "diagIsError" false))))
(DUse false (UseGroup ("hash_map") ((mem "get" false "hmGet") (mem "insertInPlace" false "hmSet") (mem "new" false "hmNew"))))
(DUse false (UseGroup ("json") ((mem "Json" true) (mem "jArray" false) (mem "jObject" false))))
(DUse false (UseGroup ("char") ((mem "isAlphaNumAscii" false))))
(DUse false (UseGroup ("list") ((mem "head" false) (mem "reverse" false) (mem "sort" false) (mem "take" false) (mem "unique" false))))
(DUse false (UseGroup ("path") ((mem "normalize" false))))
(DUse false (UseGroup ("string") ((mem "chars" false) (mem "contains" false) (mem "endsWith" false) (mem "join" false) (mem "replaceAll" false) (mem "split" false) (mem "splitOnce" false) (mem "startsWith" false) (mem "stripPrefix" false) (mem "stripSuffix" false) (mem "trim" false))))
(DUse false (UseGroup ("support" "cli_targets") ((mem "collectMdkFiles" false))))
(DUse false (UseGroup ("support" "path") ((mem "baseOf" false) (mem "canonicalOrSelf" false) (mem "dirOf" false))))
(DUse false (UseGroup ("support" "util") ((mem "gitAsksOnly" false))))
(DUse false (UseGroup ("tools" "agent_symbols") ((mem "Coverage" true) (mem "Session" false) (mem "Source" true) (mem "coverageOf" false) (mem "isCurrent" false) (mem "openSnapshot" false) (mem "pathInSnapshot" false) (mem "projectSources" false) (mem "rootOf" false) (mem "snapshotRoot" false) (mem "sourceText" false))))
(DUse false (UseGroup ("tools" "change_check") ((mem "ScopeCheck" true) (mem "Toolchain" true) (mem "checkScope" false) (mem "packageReaders" false) (mem "reachingPackages" false))))
(DUse false (UseGroup ("tools" "diagnostic_delta") ((mem "Finding" true) (mem "mistakes" false))))
(DUse false (UseGroup ("tools" "import_hints") ((mem "withImportHints" false))))
(DUse false (UseGroup ("tools" "mcp_edits") ((mem "findingFiles" false) (mem "profileText" false))))
(DUse false (UseGroup ("tools" "mcp_summary") ((mem "counted" false) (mem "fileLines" false) (mem "items" false))))
(DTypeSig true "changedFiles" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "changedFiles" ((PVar "dir") (PVar "since")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "change")) (EFieldAccess (EVar "change") "chFiles"))) (EApp (EApp (EVar "changedSince") (EVar "dir")) (EVar "since"))))
(DData Public "Change" () ((variant "Change" (ConNamed (field "chFiles" (TyApp (TyCon "List") (TyCon "String"))) (field "chManifests" (TyApp (TyCon "List") (TyCon "String"))) (field "chAdded" (TyApp (TyCon "List") (TyCon "String"))) (field "chGone" (TyApp (TyCon "List") (TyCon "String"))) (field "chLinks" (TyApp (TyCon "List") (TyCon "String"))) (field "chOutside" (TyApp (TyCon "List") (TyCon "String"))) (field "chRepos" (TyApp (TyCon "List") (TyCon "String"))) (field "chNames" (TyApp (TyCon "List") (TyCon "String"))) (field "chImporters" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DImpl true "Eq" ((TyCon "Change")) () ((im "eq" ((PVar "$der$x") (PVar "$der$y")) (EMatch (ETuple (EVar "$der$x") (EVar "$der$y")) (arm (PTuple (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chAdded" (PVar "$der$a2")) (rf "chGone" (PVar "$der$a3")) (rf "chLinks" (PVar "$der$a4")) (rf "chOutside" (PVar "$der$a5")) (rf "chRepos" (PVar "$der$a6")) (rf "chNames" (PVar "$der$a7")) (rf "chImporters" (PVar "$der$a8"))) false) (PRec "Change" ((rf "chFiles" (PVar "$der$b0")) (rf "chManifests" (PVar "$der$b1")) (rf "chAdded" (PVar "$der$b2")) (rf "chGone" (PVar "$der$b3")) (rf "chLinks" (PVar "$der$b4")) (rf "chOutside" (PVar "$der$b5")) (rf "chRepos" (PVar "$der$b6")) (rf "chNames" (PVar "$der$b7")) (rf "chImporters" (PVar "$der$b8"))) false)) () (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EBinOp "&&" (EApp (EApp (EVar "$core.eq") (EVar "$der$a0")) (EVar "$der$b0")) (EApp (EApp (EVar "$core.eq") (EVar "$der$a1")) (EVar "$der$b1"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a2")) (EVar "$der$b2"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a3")) (EVar "$der$b3"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a4")) (EVar "$der$b4"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a5")) (EVar "$der$b5"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a6")) (EVar "$der$b6"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a7")) (EVar "$der$b7"))) (EApp (EApp (EVar "$core.eq") (EVar "$der$a8")) (EVar "$der$b8"))))))))
(DImpl true "Debug" ((TyCon "Change")) () ((im "debug" ((PVar "$der$x")) (EMatch (EVar "$der$x") (arm (PRec "Change" ((rf "chFiles" (PVar "$der$a0")) (rf "chManifests" (PVar "$der$a1")) (rf "chAdded" (PVar "$der$a2")) (rf "chGone" (PVar "$der$a3")) (rf "chLinks" (PVar "$der$a4")) (rf "chOutside" (PVar "$der$a5")) (rf "chRepos" (PVar "$der$a6")) (rf "chNames" (PVar "$der$a7")) (rf "chImporters" (PVar "$der$a8"))) false) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Change {")) (ELit (LString " chFiles = "))) (EApp (EVar "$core.debug") (EVar "$der$a0"))) (ELit (LString ", chManifests = "))) (EApp (EVar "$core.debug") (EVar "$der$a1"))) (ELit (LString ", chAdded = "))) (EApp (EVar "$core.debug") (EVar "$der$a2"))) (ELit (LString ", chGone = "))) (EApp (EVar "$core.debug") (EVar "$der$a3"))) (ELit (LString ", chLinks = "))) (EApp (EVar "$core.debug") (EVar "$der$a4"))) (ELit (LString ", chOutside = "))) (EApp (EVar "$core.debug") (EVar "$der$a5"))) (ELit (LString ", chRepos = "))) (EApp (EVar "$core.debug") (EVar "$der$a6"))) (ELit (LString ", chNames = "))) (EApp (EVar "$core.debug") (EVar "$der$a7"))) (ELit (LString ", chImporters = "))) (EApp (EVar "$core.debug") (EVar "$der$a8"))) (ELit (LString " }"))))))))
(DTypeSig true "nothingChanged" (TyFun (TyCon "Change") (TyCon "Bool")))
(DFunDef false "nothingChanged" ((PVar "change")) (EApp (EApp (EDictApp "all") (EMethodRef "isEmpty")) (EListLit (EFieldAccess (EVar "change") "chFiles") (EFieldAccess (EVar "change") "chManifests") (EFieldAccess (EVar "change") "chGone") (EFieldAccess (EVar "change") "chLinks") (EFieldAccess (EVar "change") "chRepos"))))
(DTypeSig true "changedSince" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyCon "Change"))))))
(DFunDef false "changedSince" ((PVar "dir") (PVar "since")) (EIf (EBinOp "||" (EApp (EApp (EVar "startsWith") (ELit (LString "-"))) (EVar "since")) (EBinOp "==" (EApp (EVar "trim") (EVar "since")) (ELit (LString "")))) (EApp (EVar "Err") (ELit (LString "`since` names a commit, such as `HEAD` or `origin/main`"))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--"))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z"))))) (ELam ((PVar "others")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "--diff-filter=A")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--"))))) (ELam ((PVar "added")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "rev-parse")) (ELit (LString "--show-toplevel"))))) (ELam ((PVar "top")) (ELet false (PVar "above") (EApp (EVar "canonicalOrSelf") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString "."))) (EApp (EVar "head") (EVar "top"))))) (ELet false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))) (ELet false (PVar "named") (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EVar "under") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name")))))) (ELet false (PVar "listed") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EVar "named") (EBinOp "++" (EVar "tracked") (EVar "others"))))) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EApp (EVar "linksReaching") (EVar "dir")) (EVar "since")) (EVar "above"))) (ELam ((PVar "reaching")) (ELet false (PVar "changedLinks") (EApp (EApp (EMethodRef "filter") (EVar "isLink")) (EVar "listed")) (ELet false (PVar "inside") (ELam ((PVar "link")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "link")) (EApp (EApp (EVar "isUnder") (EVar "above")) (EApp (EVar "canonicalOrSelf") (EVar "link"))))) (ELet false (PVar "outside") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "link")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "link")) (EApp (EVar "not") (EApp (EApp (EVar "isUnder") (EVar "above")) (EApp (EVar "canonicalOrSelf") (EVar "link"))))))) (EVar "changedLinks")) (ELet false (PVar "repos") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "isDirectory") (EVar "path")) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))))) (EVar "listed")) (ELet false (PVar "opened") (EApp (EApp (EDictApp "flatMap") (EVar "collectMdkFiles")) (EBinOp "++" (EVar "repos") (EApp (EApp (EMethodRef "filter") (EVar "inside")) (EVar "changedLinks")))) (ELet false (PVar "paths") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EBinOp "++" (EVar "listed") (EApp (EApp (EDictApp "flatMap") (EVar "snd")) (EVar "reaching"))) (EVar "opened")))) (ELet false (PVar "sources") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString ".mdk")))) (EVar "paths")) (ELet false (PVar "links") (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EVar "changedLinks") (EApp (EApp (EMethodRef "map") (EVar "fst")) (EVar "reaching"))))) (ELet false (PVar "gone") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EBinOp "&&" (EApp (EVar "importable") (EVar "path")) (EApp (EVar "isGone") (EVar "path"))))) (EVar "paths")) (ELet false (PVar "fresh") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EApp (EVar "named") (EBinOp "++" (EVar "added") (EVar "others"))))))) (ELet false (PVar "names") (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filterMap") (EVar "importName")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "gone") (EVar "links")) (EVar "repos")) (EApp (EApp (EMethodRef "map") (EVar "dirAt")) (EVar "fresh")))))) (ELet false (PVar "directories") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path"))))) (EVar "gone")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "manifestsNaming") (EVar "dir")) (EApp (EApp (EMethodRef "filterMap") (EVar "importName")) (EBinOp "++" (EBinOp "++" (EVar "directories") (EVar "links")) (EVar "repos"))))) (ELam ((PVar "naming")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "importersOf") (EVar "dir")) (EVar "names"))) (ELam ((PVar "importers")) (EApp (EVar "Ok") (ERecordCreate "Change" ((fa "chFiles" (EApp (EApp (EMethodRef "filter") (EVar "fileExists")) (EVar "sources"))) (fa "chManifests" (EBinOp "++" (EApp (EVar "unique") (EApp (EVar "sort") (EBinOp "++" (EApp (EApp (EMethodRef "filter") (EVar "isManifest")) (EVar "paths")) (EVar "naming")))) (EApp (EApp (EVar "manifestAbove") (EVar "dir")) (EVar "since")))) (fa "chAdded" (EVar "fresh")) (fa "chGone" (EVar "gone")) (fa "chLinks" (EVar "links")) (fa "chOutside" (EVar "outside")) (fa "chRepos" (EVar "repos")) (fa "chNames" (EVar "names")) (fa "chImporters" (EVar "importers")))))))))))))))))))))))))))))))))))))
(DTypeSig false "isDirectory" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isDirectory" ((PVar "path")) (EApp (EVar "isOk") (EApp (EVar "listDir") (EVar "path"))))
(DTypeSig false "isLink" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isLink" ((PVar "path")) (EBinOp "==" (EApp (EVar "isSymlink") (EVar "path")) (EApp (EVar "Ok") (EVar "True"))))
(DTypeSig false "isGone" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))
(DFunDef false "isGone" ((PVar "path")) (EBinOp "&&" (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "fileExists") (EVar "path"))) (EApp (EVar "not") (EApp (EVar "isDirectory") (EVar "path")))) (EApp (EVar "not") (EApp (EVar "isLink") (EVar "path")))))
(DTypeSig false "isUnder" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyCon "Bool"))))
(DFunDef false "isUnder" ((PVar "above") (PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "above")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/")))) (EVar "path"))))
(DTypeSig false "importable" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "importable" ((PVar "path")) (EBinOp "||" (EApp (EApp (EVar "endsWith") (ELit (LString ".mdk"))) (EVar "path")) (EApp (EVar "not") (EApp (EApp (EVar "contains") (ELit (LString "."))) (EApp (EVar "baseOf") (EVar "path"))))))
(DTypeSig false "importName" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "importName" ((PVar "path")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "moduleStem") (EVar "path"))) (DoExpr (EIf (EBinOp "&&" (EBinOp "/=" (EVar "name") (ELit (LString ""))) (EApp (EApp (EDictApp "all") (ELam ((PVar "c")) (EBinOp "||" (EApp (EVar "isAlphaNumAscii") (EVar "c")) (EBinOp "==" (EVar "c") (ELit (LChar "_")))))) (EApp (EVar "chars") (EVar "name")))) (EApp (EVar "Some") (EVar "name")) (EVar "None")))))
(DTypeSig false "importersOf" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "importersOf" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "importersOf" ((PVar "dir") (PVar "names")) (EApp (EApp (EMethodRef "map") (EApp (EMethodRef "filter") (ELam ((PVar "path")) (EApp (EVar "not") (EApp (EVar "inDotDirectory") (EVar "path")))))) (EApp (EApp (EVar "gitMatches") (EVar "dir")) (EListLit (ELit (LString "-E")) (ELit (LString "-e")) (EApp (EVar "importPattern") (EVar "names")) (ELit (LString "--")) (ELit (LString "*.mdk"))))))
(DTypeSig false "importPattern" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "importPattern" ((PVar "names")) (EBinOp "++" (EBinOp "++" (ELit (LString "^[[:space:]]*import[[:space:]]+([A-Za-z0-9_]+[.])*(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "|"))) (EVar "names")))) (ELit (LString ")([.[:space:]{]|$)"))))
(DTypeSig false "inDotDirectory" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "inDotDirectory" ((PVar "path")) (EApp (EApp (EDictApp "any") (EApp (EVar "startsWith") (ELit (LString ".")))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EVar "path"))))
(DTypeSig true "readersOf" (TyFun (TyCon "String") (TyFun (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "readersOf" ((PVar "dir") (PVar "keep") (PVar "targets")) (EBlock (DoLet false false (PVar "seen") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "target")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "target"))) (ELit LUnit)) (EVar "seen")))) (EVar "targets"))) (DoLet false true (PVar "fresh") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "seen"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "seen"))) (DoExpr (EVar "True")))))))) (DoLet false true (PVar "admit") (ELam ((PVar "file")) (EBinOp "&&" (EApp (EVar "keep") (EVar "file")) (EApp (EVar "fresh") (EVar "file"))))) (DoLet false true (PVar "go") (ELam ((PVar "steps")) (ELam ((PVar "from")) (EIf (EBinOp "||" (EBinOp "==" (EVar "steps") (ELit (LInt 0))) (EApp (EMethodRef "isEmpty") (EVar "from"))) (EListLit) (EBlock (DoLet false false (PVar "found") (EApp (EApp (EMethodRef "filter") (EVar "admit")) (EApp (EApp (EVar "importing") (EVar "dir")) (EVar "from")))) (DoExpr (EBinOp "++" (EVar "found") (EApp (EApp (EVar "go") (EBinOp "-" (EVar "steps") (ELit (LInt 1)))) (EVar "found"))))))))) (DoExpr (EApp (EApp (EVar "go") (EVar "readerSteps")) (EVar "targets")))))
(DTypeSig false "readerSteps" (TyCon "Int"))
(DFunDef false "readerSteps" () (ELit (LInt 8)))
(DTypeSig false "importing" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "importing" ((PVar "dir") (PVar "targets")) (EBlock (DoLet false false (PVar "reals") (EApp (EApp (EMethodRef "map") (EVar "canonicalOrSelf")) (EVar "targets"))) (DoExpr (EMatch (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filterMap") (EVar "importName")) (EVar "targets")))) (arm (PList) () (EListLit)) (arm (PVar "names") () (EBlock (DoLet false false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))) (DoLet false false (PVar "asked") (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "grep")) (ELit (LString "--untracked")) (ELit (LString "-z")) (ELit (LString "-E")) (ELit (LString "-e")))) (EListLit (EApp (EVar "importPattern") (EVar "names")) (ELit (LString "--")) (ELit (LString "*.mdk"))))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "unique") (EApp (EVar "sort") (EApp (EApp (EMethodRef "filterMap") (ELam ((PVar "line")) (EMatch (EApp (EApp (EVar "splitOnce") (ELit (LString "\0"))) (EVar "line")) (arm (PCon "Some" (PTuple (PVar "file") (PVar "text"))) ((GBool (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "inDotDirectory") (EVar "file"))) (EApp (EApp (EDictApp "any") (EApp (EApp (EVar "reads") (EApp (EVar "under") (EVar "file"))) (EVar "text"))) (EVar "reals"))))) (EApp (EVar "Some") (EApp (EVar "under") (EVar "file")))) (arm PWild () (EVar "None"))))) (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EVar "out")))))) (arm PWild () (EListLit))))))))))
(DTypeSig false "reads" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool"))))))
(DFunDef false "reads" ((PVar "file") (PVar "text") (PVar "target")) (EBlock (DoLet false false (PVar "from") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "file")))) (DoExpr (EApp (EApp (EDictApp "any") (ELam ((PVar "segments")) (EMatch (EApp (EApp (EVar "stripSuffix") (EBinOp "++" (EBinOp "++" (ELit (LString "/")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "/"))) (EVar "segments")))) (ELit (LString ".mdk")))) (EVar "target")) (arm (PCon "Some" (PVar "above")) () (EApp (EApp (EVar "isUnder") (EVar "above")) (EVar "from"))) (arm (PCon "None") () (EVar "False"))))) (EApp (EVar "spelled") (EVar "text"))))))
(DTypeSig false "spelled" (TyFun (TyCon "String") (TyApp (TyCon "List") (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "spelled" ((PVar "text")) (EBlock (DoLet false false (PVar "rest") (EApp (EVar "trim") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "stripPrefix") (ELit (LString "import"))) (EApp (EVar "trim") (EVar "text")))))) (DoLet false false (PVar "token") (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EVar "head") (EApp (EApp (EVar "split") (ELit (LString " "))) (EApp (EApp (EApp (EVar "replaceAll") (ELit (LString "{"))) (ELit (LString " "))) (EVar "rest")))))) (DoExpr (EMatch (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "."))) (EVar "token"))) (arm (PList) () (EListLit)) (arm (PList (PVar "one")) () (EListLit (EListLit (EVar "one")))) (arm (PVar "segments") () (EListLit (EVar "segments") (EApp (EApp (EVar "take") (EBinOp "-" (EApp (EMethodRef "length") (EVar "segments")) (ELit (LInt 1)))) (EVar "segments"))))))))
(DTypeSig false "manifestsNaming" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "manifestsNaming" (PWild (PList)) (EApp (EVar "Ok") (EListLit)))
(DFunDef false "manifestsNaming" ((PVar "dir") (PVar "names")) (EBlock (DoLet false false (PVar "pattern") (EBinOp "++" (EBinOp "++" (ELit (LString "\"([^\"]*/)?(")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString "|"))) (EVar "names")))) (ELit (LString ")(/[^\"]*)?\"")))) (DoExpr (EApp (EApp (EVar "gitMatches") (EVar "dir")) (EListLit (ELit (LString "-E")) (ELit (LString "-e")) (EVar "pattern") (ELit (LString "--")) (ELit (LString "medaka.toml")) (ELit (LString "*/medaka.toml")))))))
(DTypeSig true "changeOf" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Change"))))
(DFunDef false "changeOf" ((PVar "files") (PVar "manifests")) (ERecordCreate "Change" ((fa "chFiles" (EVar "files")) (fa "chManifests" (EVar "manifests")) (fa "chAdded" (EListLit)) (fa "chGone" (EListLit)) (fa "chLinks" (EListLit)) (fa "chOutside" (EListLit)) (fa "chRepos" (EListLit)) (fa "chNames" (EListLit)) (fa "chImporters" (EListLit)))))
(DTypeSig false "gitMatches" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitMatches" ((PVar "dir") (PVar "args")) (EBlock (DoLet false false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "")))))) (DoLet false false (PVar "asked") (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "grep")) (ELit (LString "--untracked")) (ELit (LString "-l")) (ELit (LString "-z")))) (EVar "args"))) (DoExpr (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EVar "asked")) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "map") (EVar "under")) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out")))))) (arm (PCon "Ok" (PTuple (PLit (LInt 1)) PWild PWild)) () (EApp (EVar "Ok") (EListLit))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not search the imports (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))))
(DTypeSig false "linksReaching" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))))
(DFunDef false "linksReaching" ((PVar "dir") (PVar "since") (PVar "above")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "-s")) (ELit (LString "-z"))))) (ELam ((PVar "entries")) (ELet false (PVar "under") (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (EVar "identity") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))) (ELet false (PVar "links") (EApp (EApp (EMethodRef "map") (EVar "under")) (EApp (EApp (EMethodRef "filterMap") (EVar "linkEntry")) (EVar "entries"))) (EIf (EApp (EMethodRef "isEmpty") (EVar "links")) (EApp (EVar "Ok") (EListLit)) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--no-renames")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--"))))) (ELam ((PVar "tracked")) (EApp (EApp (EVar "$core.andThen") (EApp (EApp (EVar "gitNames") (EVar "dir")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--full-name")) (ELit (LString "--")) (ELit (LString ":/"))))) (ELam ((PVar "others")) (ELet false (PVar "place") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "name"))))) (ELit (LString "")))) (ELet false (PVar "changed") (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EApp (EVar "realOrWritten") (EApp (EVar "place") (EVar "name"))))) (EBinOp "++" (EVar "tracked") (EVar "others"))) (EApp (EVar "Ok") (EApp (EApp (EDictApp "flatMap") (EApp (EVar "reachedBy") (EVar "changed"))) (EVar "links")))))))))))))))
(DTypeSig false "linkEntry" (TyFun (TyCon "String") (TyApp (TyCon "Option") (TyCon "String"))))
(DFunDef false "linkEntry" ((PVar "entry")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\t"))) (EVar "entry")) (arm (PList (PVar "about") (PVar "path")) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "120000 "))) (EVar "about")))) (EApp (EVar "Some") (EVar "path"))) (arm PWild () (EVar "None"))))
(DTypeSig false "realOrWritten" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "realOrWritten" ((PVar "path")) (EApp (EApp (EVar "resultOrElse") (ELam (PWild) (EApp (EVar "normalize") (EVar "path")))) (EApp (EVar "canonicalizePath") (EVar "path"))))
(DTypeSig false "standsFor" (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "String"))))
(DFunDef false "standsFor" ((PVar "link")) (EMatch (ETuple (EApp (EVar "canonicalizePath") (EVar "link")) (EApp (EVar "readLink") (EVar "link"))) (arm (PTuple (PCon "Ok" (PVar "real")) PWild) () (EVar "real")) (arm (PTuple PWild (PCon "Ok" (PVar "text"))) ((GBool (EApp (EApp (EVar "startsWith") (ELit (LString "/"))) (EVar "text")))) (EApp (EVar "normalize") (EVar "text"))) (arm (PTuple PWild (PCon "Ok" (PVar "text"))) () (EApp (EVar "normalize") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EVar "canonicalOrSelf") (EApp (EVar "dirAt") (EVar "link"))))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "text"))) (ELit (LString ""))))) (arm PWild () (EVar "link"))))
(DTypeSig false "reachedBy" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyTuple (TyCon "String") (TyApp (TyCon "List") (TyCon "String"))))))))
(DFunDef false "reachedBy" ((PVar "changed") (PVar "link")) (EBlock (DoLet false false (PVar "target") (EApp (EVar "standsFor") (EVar "link"))) (DoLet false false (PVar "through") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "path")) (EIf (EBinOp "||" (EBinOp "==" (EVar "path") (EVar "target")) (EApp (EApp (EVar "startsWith") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString "/")))) (EVar "target"))) (EListLit (EVar "link")) (EMatch (EApp (EApp (EVar "stripPrefix") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "target"))) (ELit (LString "/")))) (EVar "path")) (arm (PCon "Some" (PVar "rest")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString "/"))) (EApp (EVar "$core.display") (EVar "rest"))) (ELit (LString ""))))) (arm (PCon "None") () (EListLit)))))) (EVar "changed"))) (DoExpr (EIf (EApp (EMethodRef "isEmpty") (EVar "through")) (EListLit) (EListLit (ETuple (EVar "link") (EApp (EVar "unique") (EApp (EVar "sort") (EVar "through")))))))))
(DTypeSig false "manifestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String"))))))
(DFunDef false "manifestAbove" ((PVar "dir") (PVar "since")) (EIf (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/medaka.toml")))) (EListLit) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir") (ELit (LString "rev-parse")) (ELit (LString "--show-cdup"))))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "up") PWild)) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "dir"))) (EApp (EApp (EDictApp "count") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (ELit (LString ".."))))) (EApp (EApp (EVar "split") (ELit (LString "/"))) (EApp (EVar "trim") (EVar "up")))))) (arm PWild () (EListLit)))))
(DTypeSig false "nearestAbove" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyFun (TyCon "Int") (TyEffect ("IO") None (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "nearestAbove" ((PVar "since") (PVar "up") (PVar "levels")) (EIf (EBinOp "<=" (EVar "levels") (ELit (LInt 0))) (EListLit) (EBlock (DoLet false false (PVar "manifest") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "up"))) (ELit (LString "/medaka.toml")))) (DoLet false false (PVar "differs") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "diff")) (ELit (LString "--name-only")) (ELit (LString "--relative")) (ELit (LString "-z")) (EVar "since") (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoLet false false (PVar "untracked") (EApp (EApp (EVar "gitNames") (EVar "up")) (EListLit (ELit (LString "ls-files")) (ELit (LString "--others")) (ELit (LString "--exclude-standard")) (ELit (LString "-z")) (ELit (LString "--")) (ELit (LString "medaka.toml"))))) (DoExpr (EMatch (ETuple (EVar "differs") (EVar "untracked")) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) ((GBool (EApp (EVar "fileExists") (EVar "manifest")))) (EListLit)) (arm (PTuple (PCon "Ok" (PList)) (PCon "Ok" (PList))) () (EApp (EApp (EApp (EVar "nearestAbove") (EVar "since")) (EApp (EVar "dirAbove") (EVar "up"))) (EBinOp "-" (EVar "levels") (ELit (LInt 1))))) (arm (PTuple (PCon "Ok" PWild) (PCon "Ok" PWild)) () (EListLit (EVar "manifest"))) (arm PWild () (EListLit)))))))
(DTypeSig false "isManifest" (TyFun (TyCon "String") (TyCon "Bool")))
(DFunDef false "isManifest" ((PVar "path")) (EBinOp "||" (EBinOp "==" (EVar "path") (ELit (LString "medaka.toml"))) (EApp (EApp (EVar "endsWith") (ELit (LString "/medaka.toml"))) (EVar "path"))))
(DTypeSig false "gitNames" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyApp (TyApp (TyCon "Result") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))))
(DFunDef false "gitNames" ((PVar "dir") (PVar "args")) (EMatch (EApp (EApp (EVar "runCommand") (ELit (LString "git"))) (EBinOp "++" (EBinOp "++" (EVar "gitAsksOnly") (EListLit (ELit (LString "-C")) (EVar "dir"))) (EVar "args"))) (arm (PCon "Ok" (PTuple (PLit (LInt 0)) (PVar "out") PWild)) () (EApp (EVar "Ok") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "$sec$s")) (EBinOp "/=" (EVar "$sec$s") (ELit (LString ""))))) (EApp (EApp (EVar "split") (ELit (LString "\0"))) (EVar "out"))))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) ((GBool (EApp (EApp (EVar "contains") (ELit (LString "ot a git repository"))) (EVar "err")))) (EApp (EVar "Err") (ELit (LString "the working directory is not in a git repository")))) (arm (PCon "Ok" (PTuple PWild PWild (PVar "err"))) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not say which files changed (")) (EApp (EVar "$core.display") (EApp (EVar "firstLine") (EVar "err")))) (ELit (LString ")"))))) (arm (PCon "Err" (PVar "why")) () (EApp (EVar "Err") (EBinOp "++" (EBinOp "++" (ELit (LString "git could not be run (")) (EApp (EVar "$core.display") (EVar "why"))) (ELit (LString ")")))))))
(DTypeSig false "firstLine" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "firstLine" ((PVar "text")) (EMatch (EApp (EApp (EVar "split") (ELit (LString "\n"))) (EApp (EVar "trim") (EVar "text"))) (arm (PCons (PVar "first") PWild) () (EVar "first")) (arm (PList) () (ELit (LString "")))))
(DData Public "Changed" () ((variant "Changed" (ConNamed (field "cdFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdLines" (TyApp (TyCon "List") (TyCon "String"))) (field "cdProjects" (TyApp (TyCon "List") (TyCon "Json"))) (field "cdErrors" (TyCon "Int")) (field "cdAlone" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "mostNamed" (TyCon "Int"))
(DFunDef false "mostNamed" () (ELit (LInt 20)))
(DTypeSig true "checkWithDependents" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Int") (TyFun (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "String") (TyFun (TyCon "Change") (TyEffect ("IO") None (TyCon "Changed")))))))))
(DFunDef false "checkWithDependents" ((PVar "session") (PVar "toolchain") (PVar "limit") (PVar "within") (PVar "dir") (PVar "change")) (EBlock (DoLet false false (PVar "files") (EFieldAccess (EVar "change") "chFiles")) (DoLet false false (PVar "manifests") (EFieldAccess (EVar "change") "chManifests")) (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PVar "started") (EApp (EVar "monotonicSec") (ELit LUnit))) (DoLet false true (PVar "mayStart") (ELam ((PLit LUnit)) (EMatch (EVar "within") (arm (PCon "Some" (PVar "seconds")) () (EBinOp "<" (EBinOp "-" (EApp (EVar "monotonicSec") (ELit LUnit)) (EVar "started")) (EApp (EVar "intToFloat") (EVar "seconds")))) (arm (PCon "None") () (EVar "True"))))) (DoLet false false (PVar "roots") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "order") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "alone") (EApp (EVar "Ref") (EListLit))) (DoLet false false (PVar "standing") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "standAlone") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "standing"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "standing"))) (DoExpr (EApp (EApp (EVar "$setRef") (EVar "alone")) (EBinOp "::" (EVar "file") (EUnOp "!" (EVar "alone")))))) (ELit LUnit)))))) (DoLet false false (PVar "listed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "changedIn") (ELam ((PVar "root") (PVar "file")) (EBlock (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "file"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "listed"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ELit LUnit)) (EVar "listed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order")))) (ELit LUnit))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EBinOp "::" (EVar "file") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))))) (EVar "roots")))) (ELit LUnit)))))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (EVar "files"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EApp (EVar "changedIn") (EVar "root")) (EVar "file")) (EApp (EVar "standAlone") (EVar "file"))))))) (EFieldAccess (EVar "change") "chImporters"))) (DoLet false true (PVar "outsideProjects") (ELam ((PVar "file")) (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))))) (DoLet false false (PVar "readers") (EApp (EApp (EApp (EVar "readersOf") (EVar "dir")) (EVar "outsideProjects")) (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))))) (DoExpr (EApp (EApp (EDictApp "each") (EVar "standAlone")) (EVar "readers"))) (DoLet false false (PVar "readerLines") (EMatch (EApp (EMethodRef "length") (EVar "readers")) (arm (PLit (LInt 0)) () (EListLit)) (arm (PLit (LInt 1)) () (EListLit (ELit (LString "The 1 file with no manifest above it that reads a changed file through its imports is checked alone as well.")))) (arm (PVar "n") () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "The ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files with no manifest above them that read a changed file through their imports are checked alone as well."))))))) (DoLet false false (PVar "pathLines") (EBinOp "++" (EBinOp "++" (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString " is gone."))))) (EFieldAccess (EVar "change") "chGone")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "link")) (EIf (EApp (EApp (EDictApp "any") (ELam ((PVar "$sec$s")) (EBinOp "==" (EVar "$sec$s") (EVar "link")))) (EFieldAccess (EVar "change") "chOutside")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link that leads out of the repository: what it leads to was not compared."))) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "link"))) (ELit (LString " is a link, and what it stands for differs.")))))) (EFieldAccess (EVar "change") "chLinks"))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "repo")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "repo"))) (ELit (LString " is a git repository of its own, and differs: every .mdk file under it is taken as changed."))))) (EFieldAccess (EVar "change") "chRepos")))) (DoLet false false (PVar "importerLines") (EMatch (ETuple (EFieldAccess (EVar "change") "chNames") (EApp (EMethodRef "length") (EFieldAccess (EVar "change") "chImporters"))) (arm (PTuple (PList) PWild) () (EListLit)) (arm (PTuple (PVar "names") (PLit (LInt 0))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "No file under the working directory writes an import that names ")) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString "."))))) (arm (PTuple (PVar "names") (PLit (LInt 1))) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "The 1 file under the working directory whose imports name ")) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " is checked as a changed file."))))) (arm (PTuple (PVar "names") (PVar "n")) () (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "The ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files under the working directory whose imports name "))) (EApp (EVar "$core.display") (EApp (EVar "quoted") (EVar "names")))) (ELit (LString " are checked as changed files."))))))) (DoLet false false (PVar "governed") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "govern") (ELam ((PVar "root")) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "governed"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))) (EBlock (DoExpr (EApp (EApp (EVar "$setRef") (EVar "order")) (EBinOp "::" (EVar "root") (EUnOp "!" (EVar "order"))))) (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "root")) (EListLit)) (EVar "roots")))) (ELit LUnit)))))) (DoLet false false (PVar "addedLines") (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "above") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAbove") (EApp (EVar "dirAt") (EVar "manifest"))))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "above")) (EBlock (DoExpr (EApp (EVar "govern") (EVar "above"))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "manifest"))) (ELit (LString " is new: the files under it left the project at "))) (EApp (EVar "$core.display") (EVar "above"))) (ELit (LString ", so every file of that project is checked.")))))) (EListLit)))))) (EFieldAccess (EVar "change") "chAdded"))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "manifest")) (EBlock (DoLet false false (PVar "root") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EApp (EVar "dirAt") (EVar "manifest")))) (DoExpr (EIf (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "root")) (EApp (EVar "govern") (EVar "root")) (EMatch (EApp (EVar "listDir") (EApp (EVar "dirAt") (EVar "manifest"))) (arm (PCon "Ok" PWild) () (EApp (EApp (EDictApp "each") (ELam ((PVar "file")) (EIf (EApp (EVar "not") (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file")))) (EApp (EVar "standAlone") (EVar "file")) (ELit LUnit)))) (EApp (EVar "collectMdkFiles") (EApp (EVar "dirAt") (EVar "manifest"))))) (arm (PCon "Err" PWild) () (ELit LUnit)))))))) (EVar "manifests"))) (DoLet false false (PVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "order")))) (DoLet false false (PVar "changed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "root")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (ELit LUnit)) (EVar "changed")))) (EVar "changedRoots"))) (DoLet false false (PVar "around") (EApp (EVar "hmNew") (ELit LUnit))) (DoLet false false (PVar "readingRoots") (EApp (EVar "Ref") (EListLit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "place")) (EBlock (DoLet false false (PVar "home") (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "place"))) (DoLet false false (PVar "real") (EApp (EVar "canonicalOrSelf") (EVar "home"))) (DoExpr (EIf (EBinOp "&&" (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "around"))) (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EVar "home"))) (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EVar "around"))) (DoExpr (EMatch (EApp (EApp (EVar "reachingPackages") (EVar "home")) (EVar "changed")) (arm (PList) () (ELit LUnit)) (arm (PVar "packages") () (EBlock (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EVar "home"))) (DoExpr (EMatch (EApp (EApp (EVar "packageReaders") (EVar "snap")) (EVar "packages")) (arm (PList) () (ELit LUnit)) (arm (PVar "files") () (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "real")) (ERecordCreate "Reading" ((fa "rdPackages" (EVar "packages")) (fa "rdFiles" (EVar "files"))))) (EVar "around"))) (DoExpr (EIf (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "real")) (EVar "changed"))) (EApp (EApp (EVar "$setRef") (EVar "readingRoots")) (EBinOp "::" (EVar "home") (EUnOp "!" (EVar "readingRoots")))) (ELit LUnit)))))))))))) (ELit LUnit)))))) (EBinOp "::" (ELit (LString ".")) (EApp (EApp (EMethodRef "map") (EVar "dirAbove")) (EVar "changedRoots"))))) (DoLet false false (PVar "reports") (EApp (EApp (EMethodRef "map") (ELam ((PVar "root")) (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EApp (EVar "projectReport") (EVar "session")) (EVar "toolchain")) (EVar "limit")) (ETuple (EVar "within") (EVar "mayStart"))) (EVar "root")) (EApp (EApp (EVar "optionOr") (ERecordCreate "Reading" ((fa "rdPackages" (EListLit)) (fa "rdFiles" (EListLit))))) (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EVar "around")))) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EApp (EVar "canonicalOrSelf") (EVar "root"))) (EVar "governed")))) (EApp (EVar "reverse") (EApp (EApp (EVar "optionOr") (EListLit)) (EApp (EApp (EVar "hmGet") (EVar "root")) (EVar "roots"))))))) (EBinOp "++" (EVar "changedRoots") (EApp (EVar "reverse") (EUnOp "!" (EVar "readingRoots")))))) (DoLet false false (PVar "several") (EBinOp ">" (EApp (EMethodRef "length") (EVar "reports")) (ELit (LInt 1)))) (DoExpr (ERecordCreate "Changed" ((fa "cdFiles" (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prFiles"))) (EVar "reports"))) (fa "cdLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EVar "pathLines") (EVar "addedLines")) (EVar "importerLines")) (EVar "readerLines")) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EIf (EVar "several") (EBinOp "::" (EBinOp "++" (EBinOp "++" (ELit (LString "In ")) (EApp (EVar "$core.display") (EFieldAccess (EVar "r") "prRoot"))) (ELit (LString ":"))) (EFieldAccess (EVar "r") "prLines")) (EFieldAccess (EVar "r") "prLines")))) (EVar "reports")))) (fa "cdProjects" (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prJson"))) (EVar "reports"))) (fa "cdErrors" (EApp (EDictApp "sum") (EApp (EApp (EMethodRef "map") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prErrors"))) (EVar "reports")))) (fa "cdAlone" (EBinOp "++" (EApp (EVar "reverse") (EUnOp "!" (EVar "alone"))) (EApp (EApp (EDictApp "flatMap") (ELam ((PVar "r")) (EFieldAccess (EVar "r") "prOutside"))) (EVar "reports")))))))))
(DTypeSig false "quoted" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "quoted" ((PVar "names")) (EBlock (DoLet false false (PVar "more") (EBinOp "-" (EApp (EMethodRef "length") (EVar "names")) (EVar "mostNamed"))) (DoExpr (EBinOp "++" (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "name")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "name"))) (ELit (LString "`"))))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "names")))) (EIf (EBinOp ">" (EVar "more") (ELit (LInt 0))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "more")))) (ELit (LString " more"))) (ELit (LString "")))))))
(DTypeSig false "moduleStem" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "moduleStem" ((PVar "path")) (EBlock (DoLet false false (PVar "name") (EApp (EVar "baseOf") (EVar "path"))) (DoExpr (EApp (EApp (EVar "optionOr") (EVar "name")) (EApp (EApp (EVar "stripSuffix") (ELit (LString ".mdk"))) (EVar "name"))))))
(DTypeSig false "dirAt" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirAt" ((PVar "path")) (EMatch (EApp (EVar "dirOf") (EVar "path")) (arm (PLit (LString "")) () (ELit (LString "."))) (arm (PVar "dir") () (EVar "dir"))))
(DTypeSig false "dirAbove" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "dirAbove" ((PVar "dir")) (EIf (EBinOp "==" (EVar "dir") (ELit (LString "."))) (ELit (LString "..")) (EIf (EApp (EApp (EVar "endsWith") (ELit (LString ".."))) (EVar "dir")) (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "dir"))) (ELit (LString "/.."))) (EIf (EVar "otherwise") (EMatch (EApp (EVar "dirOf") (EApp (EApp (EVar "optionOr") (EVar "dir")) (EApp (EApp (EVar "stripSuffix") (ELit (LString "/"))) (EVar "dir")))) (arm (PLit (LString "")) () (ELit (LString "/"))) (arm (PVar "above") () (EVar "above"))) (EApp (EVar "$fallthrough") (ELit LUnit))))))
(DTypeSig true "inProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "inProject" ((PVar "stdlibDir") (PVar "file")) (EApp (EApp (EVar "isProject") (EVar "stdlibDir")) (EApp (EApp (EVar "rootOf") (EVar "stdlibDir")) (EVar "file"))))
(DTypeSig false "isProject" (TyFun (TyCon "String") (TyFun (TyCon "String") (TyEffect ("IO") None (TyCon "Bool")))))
(DFunDef false "isProject" ((PVar "stdlibDir") (PVar "root")) (EBinOp "||" (EApp (EVar "fileExists") (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "root"))) (ELit (LString "/medaka.toml")))) (EBinOp "==" (EApp (EVar "canonicalOrSelf") (EVar "root")) (EApp (EVar "canonicalOrSelf") (EVar "stdlibDir")))))
(DData Private "Reading" () ((variant "Reading" (ConNamed (field "rdPackages" (TyApp (TyCon "List") (TyCon "String"))) (field "rdFiles" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DData Private "ProjectReport" () ((variant "ProjectReport" (ConNamed (field "prRoot" (TyCon "String")) (field "prFiles" (TyApp (TyCon "List") (TyCon "Json"))) (field "prLines" (TyApp (TyCon "List") (TyCon "String"))) (field "prJson" (TyCon "Json")) (field "prErrors" (TyCon "Int")) (field "prOutside" (TyApp (TyCon "List") (TyCon "String")))))) ())
(DTypeSig false "projectReport" (TyFun (TyCon "Session") (TyFun (TyCon "Toolchain") (TyFun (TyCon "Int") (TyFun (TyTuple (TyApp (TyCon "Option") (TyCon "Int")) (TyFun (TyCon "Unit") (TyEffect ("IO") None (TyCon "Bool")))) (TyFun (TyCon "String") (TyFun (TyCon "Reading") (TyFun (TyCon "Bool") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyEffect ("IO") None (TyCon "ProjectReport")))))))))))
(DFunDef false "projectReport" ((PVar "session") (PVar "toolchain") (PVar "limit") (PTuple (PVar "within") (PVar "mayStart")) (PVar "root") (PVar "reading") (PVar "manifestChanged") (PVar "files")) (EBlock (DoLet false false (PVar "stdlibDir") (EFieldAccess (EVar "toolchain") "tcStdlibDir")) (DoLet false false (PVar "snap") (EApp (EApp (EApp (EVar "openSnapshot") (EVar "session")) (EVar "stdlibDir")) (EApp (EApp (EVar "optionOr") (EVar "root")) (EApp (EVar "head") (EVar "files"))))) (DoLet false false (PVar "held") (EApp (EApp (EMethodRef "filterMap") (EApp (EVar "pathInSnapshot") (EVar "snap"))) (EVar "files"))) (DoLet false false (PVar "outside") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "isNone") (EApp (EApp (EVar "pathInSnapshot") (EVar "snap")) (EVar "f"))))) (EVar "files"))) (DoLet false false (PVar "named") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "named")))) (EVar "held"))) (DoLet false true (PVar "fresh") (ELam ((PVar "p")) (EIf (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "named"))) (EVar "False") (EBlock (DoExpr (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "named"))) (DoExpr (EVar "True")))))) (DoLet false false (PVar "underManifest") (EIf (EVar "manifestChanged") (EApp (EApp (EMethodRef "filter") (EVar "fresh")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "s")) (EFieldAccess (EVar "s") "scPath"))) (EApp (EVar "projectSources") (EVar "snap")))) (EListLit))) (DoLet false false (PVar "importing") (EApp (EApp (EMethodRef "filter") (EVar "fresh")) (EFieldAccess (EVar "reading") "rdFiles"))) (DoLet false false (PVar "subjects") (EBinOp "++" (EBinOp "++" (EVar "held") (EVar "underManifest")) (EVar "importing"))) (DoLet false false (PVar "scoped") (EApp (EApp (EApp (EApp (EApp (EVar "checkScope") (EVar "toolchain")) (EVar "snap")) (EVar "limit")) (EVar "mayStart")) (EVar "subjects"))) (DoLet false false (PVar "check") (ERecordUpdate (EVar "scoped") ((fa "skFindings" (EApp (EApp (EVar "withImportHints") (EVar "snap")) (EFieldAccess (EVar "scoped") "skFindings")))))) (DoLet false false (PVar "asked") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "asked")))) (EVar "held"))) (DoLet false true (PVar "isAsked") (ELam ((PVar "f")) (EApp (EVar "isSome") (EApp (EApp (EVar "hmGet") (EFieldAccess (EVar "f") "fdFile")) (EVar "asked"))))) (DoLet false false (PVar "errors") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "warnings") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "&&" (EApp (EVar "not") (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag"))) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "leftOut") (EBinOp "-" (EBinOp "-" (EApp (EVar "mistakes") (EFieldAccess (EVar "check") "skFindings")) (EApp (EVar "mistakes") (EVar "errors"))) (EApp (EVar "mistakes") (EVar "warnings")))) (DoLet false true (PVar "reader") (ELam ((PVar "path")) (EMatch (EApp (EApp (EVar "sourceText") (EVar "snap")) (EVar "path")) (arm (PCon "Some" (PVar "text")) () (EVar "text")) (arm (PCon "None") () (EApp (EApp (EVar "optionOr") (ELit (LString ""))) (EApp (EApp (EVar "sourceText") (EVar "snap")) (EBinOp "++" (EBinOp "++" (ELit (LString "./")) (EApp (EVar "$core.display") (EVar "path"))) (ELit (LString ""))))))))) (DoLet false false (PVar "entries") (EApp (EApp (EVar "findingFiles") (EVar "reader")) (EApp (EApp (EMethodRef "map") (ELam ((PVar "f")) (ERecordUpdate (EVar "f") ((fa "fdFile" (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))))))) (EApp (EApp (EMethodRef "filter") (ELam ((PVar "f")) (EBinOp "||" (EApp (EVar "diagIsError") (EFieldAccess (EVar "f") "fdDiag")) (EApp (EVar "isAsked") (EVar "f"))))) (EFieldAccess (EVar "check") "skFindings"))))) (DoLet false false (PVar "tests") (EApp (EApp (EMethodRef "filter") (EApp (EVar "endsWith") (ELit (LString "_test.mdk")))) (EBinOp "++" (EVar "subjects") (EFieldAccess (EVar "check") "skDependents")))) (DoLet false false (PVar "found") (EMatch (ETuple (EApp (EVar "mistakes") (EVar "errors")) (EApp (EVar "mistakes") (EVar "warnings"))) (arm (PTuple (PLit (LInt 0)) (PLit (LInt 0))) () (ELit (LString "no errors"))) (arm (PTuple (PVar "e") (PLit (LInt 0))) () (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error")))) (arm (PTuple (PLit (LInt 0)) (PVar "w")) () (EBinOp "++" (EBinOp "++" (ELit (LString "no errors, ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))) (arm (PTuple (PVar "e") (PVar "w")) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "e")) (ELit (LString "error"))))) (ELit (LString ", "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "w")) (ELit (LString "warning"))))) (ELit (LString "")))))) (DoLet false false (PVar "missed") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "p")) (EApp (EApp (EApp (EVar "hmSet") (EVar "p")) (ELit LUnit)) (EVar "missed")))) (EFieldAccess (EVar "check") "skUnchecked"))) (DoLet false false (PVar "reached") (EApp (EApp (EDictApp "count") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EVar "p")) (EVar "missed"))))) (EFieldAccess (EVar "check") "skDependents"))) (DoLet false false (PVar "dependents") (EMatch (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "skDependents")) (arm (PLit (LInt 0)) () (ELit (LString "which no other file of the project depends on"))) (arm (PLit (LInt 1)) ((GBool (EBinOp "==" (EVar "reached") (ELit (LInt 1))))) (EBinOp "++" (EBinOp "++" (ELit (LString "and the 1 file that depends on ")) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") ((GBool (EBinOp "==" (EVar "reached") (EVar "n")))) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "reached")))) (ELit (LString " of the "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "n")) (ELit (LString "file"))))) (ELit (LString " that depend on "))) (EApp (EVar "$core.display") (EApp (EVar "themOrIt") (EApp (EMethodRef "length") (EVar "subjects"))))) (ELit (LString "")))))) (DoLet false false (PVar "importers") (EMatch (EApp (EMethodRef "length") (EVar "importing")) (arm (PLit (LInt 1)) () (EBinOp "++" (EBinOp "++" (ELit (LString "the 1 file that imports ")) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))) (arm (PVar "n") () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files that import "))) (EApp (EVar "$core.display") (EApp (EVar "reachedPackages") (EFieldAccess (EVar "reading") "rdPackages")))) (ELit (LString "")))))) (DoLet false false (PVar "comma") (EIf (EBinOp "||" (EApp (EMethodRef "isEmpty") (EVar "importing")) (EApp (EVar "not") (EApp (EMethodRef "isEmpty") (EFieldAccess (EVar "check") "skDependents")))) (ELit (LString "")) (ELit (LString ",")))) (DoLet false false (PVar "ofProject") (EMatch (ETuple (EApp (EMethodRef "length") (EVar "underManifest")) (EApp (EMethodRef "isEmpty") (EVar "held"))) (arm (PTuple (PLit (LInt 0)) PWild) () (EListLit)) (arm (PTuple (PLit (LInt 1)) (PCon "True")) () (EListLit (ELit (LString "the 1 file of the project, whose `medaka.toml` changed")))) (arm (PTuple (PVar "n") (PCon "True")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " files of the project, whose `medaka.toml` changed"))))) (arm (PTuple (PLit (LInt 1)) (PCon "False")) () (EListLit (ELit (LString "the 1 other file of the project, whose `medaka.toml` changed")))) (arm (PTuple (PVar "n") (PCon "False")) () (EListLit (EBinOp "++" (EBinOp "++" (ELit (LString "the ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " other files of the project, whose `medaka.toml` changed"))))))) (DoLet false false (PVar "subject") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EBinOp "++" (EBinOp "++" (EIf (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "held")) (EApp (EVar "not") (EBinOp "&&" (EApp (EMethodRef "isEmpty") (EVar "underManifest")) (EApp (EMethodRef "isEmpty") (EVar "importing"))))) (EListLit) (EListLit (EApp (EApp (EVar "counted") (EApp (EMethodRef "length") (EVar "held"))) (ELit (LString "file"))))) (EVar "ofProject")) (EIf (EApp (EMethodRef "isEmpty") (EVar "importing")) (EListLit) (EListLit (EVar "importers")))))) (DoLet false false (PVar "others") (EIf (EVar "manifestChanged") (ELit (LString "")) (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "comma"))) (ELit (LString " "))) (EApp (EVar "$core.display") (EVar "dependents"))) (ELit (LString ""))))) (DoLet false false (PVar "ran") (EFieldAccess (EVar "check") "skMade")) (DoLet false false (PVar "left") (EBinOp "+" (EFieldAccess (EVar "check") "skWaiting") (EFieldAccess (EVar "check") "skLeft"))) (DoLet false false (PVar "seconds") (EIf (EBinOp ">" (EFieldAccess (EVar "check") "skWaiting") (ELit (LInt 0))) (EVar "within") (EVar "None"))) (DoLet false false (PVar "notChecked") (EMatch (ETuple (EVar "left") (EVar "seconds")) (arm (PTuple (PLit (LInt 0)) PWild) () (ELit (LString "the checks made did not read them"))) (arm (PTuple PWild (PCon "Some" (PVar "s"))) () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString " and started no other after "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "s")))) (ELit (LString " s, and the same call goes on from here while no file changes")))) (arm PWild () (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "that takes ")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "left")) (ELit (LString "more check"))))) (ELit (LString " of a program; this call made "))) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "ran")))) (ELit (LString ", and a larger `limit` makes more")))))) (DoLet false false (PVar "headline") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "Checked ")) (EApp (EVar "$core.display") (EVar "subject"))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "others"))) (ELit (LString ", with this compiler"))) (EApp (EVar "$core.display") (EApp (EVar "profileText") (EFieldAccess (EVar "check") "skProfile")))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EVar "found"))) (ELit (LString ".")))) (DoLet false false (PVar "stale") (EIf (EApp (EApp (EVar "isCurrent") (EVar "stdlibDir")) (EVar "snap")) (EListLit) (EListLit (ELit (LString "A file of the project changed while this ran: call again."))))) (DoLet false false (PVar "said") (EApp (EVar "hmNew") (ELit LUnit))) (DoExpr (EApp (EApp (EDictApp "each") (ELam ((PVar "f")) (EApp (EApp (EApp (EVar "hmSet") (EApp (EVar "shown") (EFieldAccess (EVar "f") "fdFile"))) (ELit LUnit)) (EVar "said")))) (EFieldAccess (EVar "check") "skFindings"))) (DoLet false false (PVar "unread") (EApp (EApp (EMethodRef "filter") (ELam ((PVar "p")) (EApp (EVar "isNone") (EApp (EApp (EVar "hmGet") (EApp (EVar "shown") (EVar "p"))) (EVar "said"))))) (EFieldAccess (EApp (EVar "coverageOf") (EVar "snap")) "cvUnparsed"))) (DoExpr (ERecordCreate "ProjectReport" ((fa "prRoot" (EApp (EVar "snapshotRoot") (EVar "snap"))) (fa "prFiles" (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))) (fa "prLines" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EApp (EApp (EVar "listed") (EBinOp "++" (EBinOp "++" (ELit (LString "INCOMPLETE: these files depend on the change and were NOT checked (")) (EApp (EVar "$core.display") (EVar "notChecked"))) (ELit (LString ")")))) (EFieldAccess (EVar "check") "skUnchecked")) (EApp (EApp (EVar "listed") (ELit (LString "INCOMPLETE: these files of the project do not parse, so whether they depend on the change is not known, and no check read them"))) (EVar "unread"))) (EBinOp "::" (EVar "headline") (EApp (EApp (EDictApp "flatMap") (EVar "fileLines")) (EApp (EApp (EVar "items") (ELit (LString "files"))) (EApp (EVar "jObject") (EListLit (ETuple (ELit (LString "files")) (EVar "entries")))))))) (EIf (EBinOp "==" (EVar "leftOut") (ELit (LInt 0))) (EListLit) (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EApp (EApp (EVar "counted") (EVar "leftOut")) (ELit (LString "warning"))))) (ELit (LString " in files that were not asked about "))) (EApp (EVar "$core.display") (EApp (EVar "wasOrWere") (EVar "leftOut")))) (ELit (LString " left out.")))))) (EApp (EApp (EVar "listed") (ELit (LString "These programs were checked as modules only, so their `main` was not judged (the same call goes on from here)"))) (EFieldAccess (EVar "check") "skAsModules"))) (EApp (EApp (EVar "listed") (ELit (LString "The types of these files were not checked, because a name in them or in a file they import does not resolve"))) (EFieldAccess (EVar "check") "skUntyped"))) (EApp (EApp (EVar "listed") (ELit (LString "Tests that reach these files"))) (EVar "tests"))) (EVar "stale"))) (fa "prJson" (EApp (EVar "jObject") (EBinOp "++" (EBinOp "++" (EBinOp "++" (EListLit (ETuple (ELit (LString "root")) (EApp (EVar "JString") (EApp (EVar "snapshotRoot") (EVar "snap")))) (ETuple (ELit (LString "files")) (EApp (EVar "names") (EVar "held")))) (EIf (EVar "manifestChanged") (EListLit (ETuple (ELit (LString "manifestChanged")) (EApp (EVar "JBool") (EVar "True")))) (EListLit))) (EIf (EApp (EMethodRef "isEmpty") (EVar "importing")) (EListLit) (EListLit (ETuple (ELit (LString "reachedPackages")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (EVar "JString")) (EFieldAccess (EVar "reading") "rdPackages")))) (ETuple (ELit (LString "importers")) (EApp (EVar "names") (EVar "importing")))))) (EListLit (ETuple (ELit (LString "dependentCount")) (EApp (EVar "JInt") (EApp (EMethodRef "length") (EFieldAccess (EVar "check") "skDependents")))) (ETuple (ELit (LString "entries")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skEntries"))) (ETuple (ELit (LString "checkedTogether")) (EApp (EVar "JInt") (EFieldAccess (EVar "check") "skJoint"))) (ETuple (ELit (LString "asModulesOnly")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skAsModules"))) (ETuple (ELit (LString "unchecked")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUnchecked"))) (ETuple (ELit (LString "checksMade")) (EApp (EVar "JInt") (EVar "ran"))) (ETuple (ELit (LString "checksLeft")) (EApp (EVar "JInt") (EVar "left"))) (ETuple (ELit (LString "stoppedAfterSeconds")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JInt")) (EVar "seconds"))) (ETuple (ELit (LString "untyped")) (EApp (EVar "names") (EFieldAccess (EVar "check") "skUntyped"))) (ETuple (ELit (LString "tests")) (EApp (EVar "names") (EVar "tests"))) (ETuple (ELit (LString "warningsLeftOut")) (EApp (EVar "JInt") (EVar "leftOut"))) (ETuple (ELit (LString "profile")) (EApp (EApp (EApp (EVar "option") (EVar "JNull")) (EVar "JString")) (EFieldAccess (EVar "check") "skProfile"))))))) (fa "prErrors" (EApp (EMethodRef "length") (EVar "errors"))) (fa "prOutside" (EVar "outside")))))))
(DTypeSig false "reachedPackages" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "String")))
(DFunDef false "reachedPackages" ((PList (PVar "one"))) (EBinOp "++" (EBinOp "++" (ELit (LString "a package the change reaches (`")) (EApp (EVar "$core.display") (EVar "one"))) (ELit (LString "`)"))))
(DFunDef false "reachedPackages" ((PVar "several")) (EBinOp "++" (EBinOp "++" (ELit (LString "packages the change reaches (")) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EMethodRef "map") (ELam ((PVar "p")) (EBinOp "++" (EBinOp "++" (ELit (LString "`")) (EApp (EVar "$core.display") (EVar "p"))) (ELit (LString "`"))))) (EVar "several"))))) (ELit (LString ")"))))
(DTypeSig false "themOrIt" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "themOrIt" ((PLit (LInt 1))) (ELit (LString "it")))
(DFunDef false "themOrIt" (PWild) (ELit (LString "them")))
(DTypeSig false "wasOrWere" (TyFun (TyCon "Int") (TyCon "String")))
(DFunDef false "wasOrWere" ((PLit (LInt 1))) (ELit (LString "was")))
(DFunDef false "wasOrWere" (PWild) (ELit (LString "were")))
(DTypeSig false "names" (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyCon "Json")))
(DFunDef false "names" ((PVar "xs")) (EApp (EVar "jArray") (EApp (EApp (EMethodRef "map") (ELam ((PVar "path")) (EApp (EVar "JString") (EApp (EVar "shown") (EVar "path"))))) (EVar "xs"))))
(DTypeSig false "shown" (TyFun (TyCon "String") (TyCon "String")))
(DFunDef false "shown" ((PVar "path")) (EApp (EApp (EVar "optionOr") (EVar "path")) (EApp (EApp (EVar "stripPrefix") (ELit (LString "./"))) (EVar "path"))))
(DTypeSig false "listed" (TyFun (TyCon "String") (TyFun (TyApp (TyCon "List") (TyCon "String")) (TyApp (TyCon "List") (TyCon "String")))))
(DFunDef false "listed" (PWild (PList)) (EListLit))
(DFunDef false "listed" ((PVar "what") (PVar "given")) (EBlock (DoLet false false (PVar "paths") (EApp (EApp (EMethodRef "map") (EVar "shown")) (EVar "given"))) (DoLet false false (PVar "more") (EMatch (EBinOp "-" (EApp (EMethodRef "length") (EVar "paths")) (EVar "mostNamed")) (arm (PVar "n") ((GBool (EBinOp ">" (EVar "n") (ELit (LInt 0))))) (EBinOp "++" (EBinOp "++" (ELit (LString " and ")) (EApp (EVar "$core.display") (EApp (EVar "intToString") (EVar "n")))) (ELit (LString " more")))) (arm PWild () (ELit (LString ""))))) (DoExpr (EListLit (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (EBinOp "++" (ELit (LString "")) (EApp (EVar "$core.display") (EVar "what"))) (ELit (LString ": "))) (EApp (EVar "$core.display") (EApp (EApp (EVar "join") (ELit (LString ", "))) (EApp (EApp (EVar "take") (EVar "mostNamed")) (EVar "paths"))))) (ELit (LString ""))) (EApp (EVar "$core.display") (EVar "more"))) (ELit (LString "")))))))
